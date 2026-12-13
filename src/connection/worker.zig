const std = @import("std");
const time = @import("../time.zig");
const store = @import("../store.zig");
const logging = @import("../logger.zig");
const ClientSession = @import("session.zig");
const ClientRegistry = @import("client_registry.zig");
const Poller = @import("poller.zig");
const CapacityCalculator = @import("capacity.zig");
const Admission = @import("admission.zig");
const transport = @import("transport.zig");
const ReadyQueue = @import("ready_queue.zig");
const ServerBudget = @import("server_budget.zig");

const ClientWorker = @This();

pub const PendingSession = Admission.PendingSession;
pub const SessionId = ClientSession.SessionId;
pub const WorkerId = u16;
// Errors preserve caller ownership. InvalidRegistrationState is not a refusal.
pub const RegisterError = Admission.EnqueueError;
pub const DeinitError = error{ WorkerNotJoined, WorkerSessionsNotDrained, AdmissionNotDrained };
pub const LocalEndpointFn = *const fn (std.Io, std.Io.net.Socket.Handle) anyerror!std.Io.net.IpAddress;
pub const SpawnWorkerFn = *const fn (*ClientWorker) std.Thread.SpawnError!std.Thread;

// The context is borrowed until the worker has joined and registration has ended.
// The callback must be thread-safe and must not join or destroy workers.
pub const FailureHandler = struct {
    context: *anyopaque,
    notify: *const fn (*anyopaque, WorkerId, anyerror) void,
};

pub const Scheduling = struct {
    setup_attempts_per_pass: usize,
    process_calls_per_pass: usize,
    session_processing_budget: ClientSession.ProcessingBudget,

    pub fn validate(self: Scheduling) !void {
        if (self.setup_attempts_per_pass == 0 or self.process_calls_per_pass == 0) return error.InvalidSchedulingBudget;

        const budget = self.session_processing_budget;
        if (budget.max_commands == 0 or budget.max_read_bytes == 0 or budget.max_write_bytes == 0) return error.InvalidSchedulingBudget;
        if (budget.max_duration_ns.toNanoseconds() <= 0) return error.InvalidSchedulingBudget;
    }
};

pub const InitConfig = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    logger: logging.Logger,
    store: *store.Store,
    registry: *ClientRegistry,
    failure_handler: FailureHandler,
    buffer_size: usize,
    worker_id: WorkerId,
    capacity: CapacityCalculator.Config,
    admission: Admission.Limits,
    scheduling: Scheduling,
    local_endpoint: LocalEndpointFn,
    spawn_worker: ?SpawnWorkerFn = null,
    transport: ?transport.Interface = null,
};

const OwnedConnection = union(enum) {
    pending: *?PendingSession,
    session: *ClientSession,
};

const OwnedResources = struct {
    stream: std.Io.net.Stream,
    server_reservation: ServerBudget.Reservation,
    worker_buffer_charge: usize,
};

_io: std.Io,
_allocator: std.mem.Allocator,
_logger: logging.Logger,
_store: *store.Store,
_registry: *ClientRegistry,
_failure_handler: FailureHandler,
_worker_id: WorkerId,
_capacity: CapacityCalculator,
_admission: Admission,
_ready: ReadyQueue = .{},
_sessions: std.AutoHashMap(SessionId, *ClientSession),
_poller: Poller.Interface,
// Worker methods manage the handle. The manager owns the worker's lifetime.
_thread: ?std.Thread = null,
_spawn_worker: SpawnWorkerFn,
_started: std.Io.Event = .unset,
_buffer_size: usize,
_scheduling: Scheduling,
_local_endpoint: LocalEndpointFn,
_transport: transport.Interface,
_event_buffer: Poller.Interface.EventBuffer = undefined,

pub fn init(config: InitConfig) !ClientWorker {
    try config.scheduling.validate();

    const worker_transport = config.transport orelse try transport.init();
    const capacity = try CapacityCalculator.init(config.io, config.capacity, std.Io.Clock.awake.now(config.io));
    var poller = try Poller.init(config.allocator);
    errdefer poller.deinit();

    const admission = try Admission.init(config.io, config.allocator, config.admission);

    return .{
        ._io = config.io,
        ._allocator = config.allocator,
        ._logger = config.logger,
        ._store = config.store,
        ._registry = config.registry,
        ._failure_handler = config.failure_handler,
        ._worker_id = config.worker_id,
        ._capacity = capacity,
        ._admission = admission,
        ._sessions = .init(config.allocator),
        ._poller = poller,
        ._buffer_size = config.buffer_size,
        ._scheduling = config.scheduling,
        ._local_endpoint = config.local_endpoint,
        ._transport = worker_transport,
        ._spawn_worker = config.spawn_worker orelse spawnWorkerThread,
    };
}

// The thread must be joined and sessions drained before releasing resources.
// Rejection leaves all resources owned by this worker.
pub fn deinit(self: *ClientWorker) DeinitError!void {
    if (self._thread != null) return error.WorkerNotJoined;

    if (self._sessions.count() != 0) return error.WorkerSessionsNotDrained;

    try self._admission.deinit();
    self._sessions.deinit();
    self._poller.deinit();
}

pub fn start(self: *ClientWorker) !void {
    if (self._thread != null or self._admission.lifecycle() != .not_started) {
        return error.InvalidWorkerState;
    }
    self._thread = try self._spawn_worker(self);

    errdefer {
        self.requestStop() catch |err| {
            self._logger.err("worker: failed to stop after startup failure", err, @errorReturnTrace());
        };
        self.join();
    }

    try self.awaitRunning();
}

fn awaitRunning(self: *ClientWorker) !void {
    try self._started.wait(self._io);
    if (self._admission.lifecycle() != .running) return error.WorkerStartupFailed;
}

pub fn join(self: *ClientWorker) void {
    if (self._thread) |thread| {
        thread.join();
        self._thread = null;
    }
}

pub fn id(self: *const ClientWorker) WorkerId {
    return self._worker_id;
}

// Thread-safe assessment. Also used by the final registration recheck.
pub fn assessCapacity(self: *ClientWorker, now_ns: std.Io.Timestamp) CapacityCalculator.Assessment {
    const view = self._admission.snapshot();
    return self._capacity.evaluate(view, now_ns);
}

// Errors keep caller ownership. Success consumes pending before waking.
pub fn register(self: *ClientWorker, pending: *?PendingSession) RegisterError!void {
    if (pending.* == null) return error.InvalidRegistrationState;

    switch (self.assessCapacity(std.Io.Clock.awake.now(self._io))) {
        .refused => |err| return err,
        .allowed => {},
    }

    try self._admission.enqueue(pending, std.Io.Clock.awake.now(self._io));
    self._poller.wake() catch |err| {
        self.reportFatalWorkerFailure(err, @errorReturnTrace());
    };
}

pub fn closeAdmission(self: *ClientWorker) void {
    self._admission.requestStop();
}

pub fn requestStop(self: *ClientWorker) !void {
    self._admission.requestStop();
    if (self._thread == null) return;

    // worker might be blocked in wait. If there is no timeout or no new events, it will be blocked indefinitely.
    // That's why we need to wake it up immediately now
    self._poller.wake() catch |err| {
        self.interruptFailedWait();
        return err;
    };
}

fn spawnWorkerThread(self: *ClientWorker) std.Thread.SpawnError!std.Thread {
    return std.Thread.spawn(.{}, threadMain, .{self});
}

// Entry for default and injected spawners. Report failures at the worker boundary.
pub fn threadMain(self: *ClientWorker) void {
    self.run() catch |err| self.reportFatalWorkerFailure(err, @errorReturnTrace());
}

pub fn run(self: *ClientWorker) !void {
    defer self._started.set(self._io);
    defer self.finishRun();
    errdefer self._admission.markFailed();

    if (!self._admission.markRunning()) return;
    self._started.set(self._io);

    while (self._admission.lifecycle() == .running) {
        const now_ns = std.Io.Clock.awake.now(self._io);
        self._capacity.recordSchedulerCheckpoint(now_ns);
        self._capacity.updateRecovery(now_ns);

        // decide how long poller will wait
        const timeout_ms = self.nextPollTimeout(now_ns);
        if (timeout_ms == null or timeout_ms.? > 0) {
            self._capacity.setPhase(.waiting, std.Io.Clock.awake.now(self._io));
        }

        const wait_result = self._poller.wait(&self._event_buffer, timeout_ms);
        const resumed_at_ns = std.Io.Clock.awake.now(self._io);
        self._capacity.setPhase(.processing, resumed_at_ns);
        self._capacity.recordSchedulerCheckpoint(resumed_at_ns);

        const events = try wait_result;
        // get already prepared sessions
        self.recordReadyEvents(events, resumed_at_ns);

        if (self._admission.lifecycle() != .running) break;
        // prepare sessions for next iteration
        try self.processPendingWithinBudget();
        // process ready sessions
        try self.processReadyWithinBudget();
    }
}

fn nextPollTimeout(self: *ClientWorker, now_ns: std.Io.Timestamp) ?time.DurationMs {
    // if there are already work ready to be proccessed, do not wait and process them immediately.
    if (self._admission.snapshot().queued != 0 or !self._ready.isEmpty()) return 0;

    return timeoutUntil(self._capacity.nextUpdateAt(now_ns), now_ns);
}

// Round positive durations up to milliseconds and clamp to DurationMs range.
fn timeoutUntil(next_check_ns: ?std.Io.Timestamp, now_ns: std.Io.Timestamp) ?time.DurationMs {
    const deadline = next_check_ns orelse return null;
    const remaining_ns = @as(i128, deadline.toNanoseconds()) - now_ns.toNanoseconds();
    if (remaining_ns <= 0) return 0;

    const timeout_ms = std.math.divCeil(i128, remaining_ns, std.time.ns_per_ms) catch unreachable;
    return @intCast(@min(timeout_ms, std.math.maxInt(time.DurationMs)));
}

fn processPendingWithinBudget(self: *ClientWorker) !void {
    for (0..self._scheduling.setup_attempts_per_pass) |_| {
        if (self._admission.lifecycle() != .running) break;

        var pending: ?PendingSession = self._admission.takeForSetup() orelse break;
        const started_at_ns = std.Io.Clock.awake.now(self._io);
        self._capacity.recordSchedulerCheckpoint(started_at_ns);

        const result = self.setupSession(&pending);
        const finished_at_ns = std.Io.Clock.awake.now(self._io);
        const elapsed_ns = started_at_ns.durationTo(finished_at_ns);
        const release_result = self._admission.releaseSetupSlot();
        self._capacity.recordSetupDuration(elapsed_ns, finished_at_ns);

        _ = result catch |err| {
            self.closeConnection(.{ .pending = &pending }) catch |close_err| {
                self.reportFatalWorkerFailure(close_err, @errorReturnTrace());
                return;
            };

            self._logger.err("connection: session setup failed", err, @errorReturnTrace());
            try release_result;
            continue;
        };

        try release_result;
    }
}

// Success publishes the live lookup/poller/registry before consuming pending.
// Failure rolls back partial setup and leaves stream and charges in pending.
fn setupSession(self: *ClientWorker, pending: *?PendingSession) anyerror!*ClientSession {
    const entry = pending.* orelse return error.InvalidSessionSetupState;
    const session = try self.createSession(entry);
    pending.* = null;
    return session;
}

// Success transfers entry's stream and charges into the published session.
// Failure rolls back partial setup and leaves entry's resources with the caller.
fn createSession(self: *ClientWorker, entry: PendingSession) anyerror!*ClientSession {
    if (self._sessions.contains(entry.id)) return error.DuplicateConnectionId;

    const capacity = ClientSession.initialBufferCapacity(self._buffer_size);
    if (entry.worker_buffer_charge != capacity or entry.server_reservation.buffer_bytes != capacity) return error.InvalidBufferReservation;

    const local_endpoint = try self._local_endpoint(self._io, entry.stream.socket.handle);
    const session = try self._allocator.create(ClientSession);
    errdefer self._allocator.destroy(session);

    session.* = try ClientSession.init(.{
        .io = self._io,
        .allocator = self._allocator,
        .store = self._store,
        .logger = self._logger,
        .id = entry.id,
        .stream = entry.stream,
        .registry = self._registry,
        .buffer_size = self._buffer_size,
        .local_endpoint = local_endpoint,
        .transport = self._transport,
    });
    errdefer session.deinit();

    // insert while asserting id does not already exists in the hashmap
    try self._sessions.putNoClobber(entry.id, session);
    errdefer _ = self._sessions.remove(entry.id);

    try self._poller.add(entry.stream, entry.id, .{ .read = true, .write = false });
    errdefer self._poller.remove(entry.stream) catch |err| {
        self._logger.err("connection: failed to roll back socket watch", err, @errorReturnTrace());
    };

    try self._registry.register(session.clientState());

    // No fallible work remains. The caller can now consume its pending entry.
    session._admission = &self._admission;
    session._server_reservation = entry.server_reservation;
    session._worker_buffer_charge = entry.worker_buffer_charge;
    session._lifecycle = .running;
    return session;
}

fn recordReadyEvents(self: *ClientWorker, events: []const Poller.Interface.Event, now_ns: std.Io.Timestamp) void {
    for (events) |event| {
        switch (event) {
            // it's purpose is to say wake up and check the state. it is already done at poller.wait.
            .worker_notified => {},
            .socket_ready => |ready| {
                const session = self._sessions.get(ready.token) orelse continue;
                self._ready.push(session, .{
                    .readable = ready.readable,
                    .writable = ready.writable,
                    .read_closed = ready.read_closed,
                    .has_error = ready.has_error,
                }, now_ns);
            },
        }
    }

    self.recordReadyQueueTiming(null, now_ns);
}

fn processReadyWithinBudget(self: *ClientWorker) !void {
    for (0..self._scheduling.process_calls_per_pass) |_| {
        if (self._admission.lifecycle() != .running) break;

        const ready_session = try self._ready.pop() orelse break;
        const now_ns = std.Io.Clock.awake.now(self._io);
        const served_wait_ns = ready_session.ready_since_ns.durationTo(now_ns);
        self.recordReadyQueueTiming(served_wait_ns, now_ns);
        self._capacity.recordSchedulerCheckpoint(now_ns);

        const outcome = ready_session.session.process(ready_session.signals, self._scheduling.session_processing_budget) catch |err| {
            self.closeConnection(.{ .session = ready_session.session }) catch |close_err| {
                self.reportFatalWorkerFailure(close_err, @errorReturnTrace());
                return;
            };
            self._logger.err("connection: session processing failed", err, @errorReturnTrace());
            continue;
        };

        switch (outcome) {
            .runnable, .waiting => {
                // Only a blocked write needs level-triggered write notifications.
                const options = if (outcome == .waiting) outcome.waiting else ClientSession.WatchOptions{ .read = true, .write = false };
                self.waitForReadiness(ready_session.session, options) catch |err| {
                    try self.closeConnection(.{ .session = ready_session.session });
                    self._logger.err("connection: failed to update socket watch options", err, @errorReturnTrace());
                    continue;
                };
                if (outcome == .runnable) self.scheduleContinuation(ready_session.session, outcome.runnable);
            },
            .closed => self.closeConnection(.{ .session = ready_session.session }) catch |err| {
                self.reportFatalWorkerFailure(err, @errorReturnTrace());
                return;
            },
        }
    }
}

fn waitForReadiness(self: *ClientWorker, session: *ClientSession, options: ClientSession.WatchOptions) !void {
    if (!options.read and !options.write) return error.NoReadinessInterest;

    if (std.meta.eql(session._watch, options)) return;
    try self._poller.modify(session.stream(), .{ .read = options.read, .write = options.write });
    session._watch = options;
}

fn scheduleContinuation(self: *ClientWorker, session: *ClientSession, signals: ClientSession.ReadySignals) void {
    const now_ns = std.Io.Clock.awake.now(self._io);
    var next_signals = signals;
    next_signals.local_work = true;
    self._ready.push(session, next_signals, now_ns);
    // not served yet. just put it back to ready queue and update the timing
    self.recordReadyQueueTiming(null, now_ns);
}

// The oldest ready timestamp tracks when the oldest waiting session became ready.
// served_wait_ns is the wait duration for the session just picked to run.
// Each processing call gives a new wait sample. Pass null when no session was picked.
fn recordReadyQueueTiming(self: *ClientWorker, served_wait_ns: ?std.Io.Duration, now_ns: std.Io.Timestamp) void {
    self._capacity.recordReadyQueueTiming(
        self._ready.oldestTimestamp(),
        served_wait_ns,
        now_ns,
    );
}

fn finishRun(self: *ClientWorker) void {
    self._admission.requestStop();
    self.closeAllOwned() catch |err| {
        self.reportFatalWorkerFailure(err, @errorReturnTrace());
        return;
    };
    self._admission.markClosed();
}

fn closeAllOwned(self: *ClientWorker) !void {
    while (self._admission.takeForClose()) |entry| {
        var pending: ?PendingSession = entry;
        try self.closeConnection(.{ .pending = &pending });
    }
    while (self._sessions.count() != 0) {
        var iterator = self._sessions.valueIterator();
        const session = iterator.next().?.*;
        try self.closeConnection(.{ .session = session });
    }
}

fn closeConnection(self: *ClientWorker, connection: OwnedConnection) !void {
    var resources: OwnedResources = switch (connection) {
        .pending => |pending| blk: {
            const entry = pending.* orelse return;
            pending.* = null;
            break :blk .{
                .stream = entry.stream,
                .server_reservation = entry.server_reservation,
                .worker_buffer_charge = entry.worker_buffer_charge,
            };
        },
        .session => |session| try self.detachSession(session),
    };

    // Return the server reservation even if worker accounting rejects release.
    defer resources.server_reservation.release() catch |err| {
        self._logger.err("connection: failed to release server reservation", err, @errorReturnTrace());
    };
    resources.stream.close(self._io);
    try self._admission.recordConnectionClosed(resources.worker_buffer_charge);
}

fn detachSession(self: *ClientWorker, session: *ClientSession) !OwnedResources {
    const reservation = session._server_reservation orelse return error.InvalidSessionOwnership;
    const session_id = try session._state.connectionId();
    const registered = self._sessions.get(session_id) orelse return error.InvalidSessionOwnership;
    if (registered != session or session._registry != self._registry) return error.InvalidSessionOwnership;

    const resources: OwnedResources = .{
        .stream = session.stream(),
        .server_reservation = reservation,
        .worker_buffer_charge = session._worker_buffer_charge,
    };

    try self._ready.remove(session);
    self.recordReadyQueueTiming(null, std.Io.Clock.awake.now(self._io));

    // Stale poll events must no longer resolve to this session.
    _ = self._sessions.remove(session_id);
    self._poller.remove(resources.stream) catch |err| {
        // closeConnection still closes the stream and returns its resource charges.
        self._logger.err("connection: failed to remove socket watch", err, @errorReturnTrace());
    };
    self._registry.unregister(session_id);

    session._server_reservation = null;
    session._worker_buffer_charge = 0;
    session.deinit();
    self._allocator.destroy(session);

    return resources;
}

fn reportFatalWorkerFailure(self: *ClientWorker, err: anyerror, trace: ?*std.builtin.StackTrace) void {
    self._admission.markFailed();
    self.publishFatalFailure(err, trace);
}

// Must signal server supervision and reliably unblock failed backend waits.
// The trace is borrowed only for this call. Never retain its pointer.
fn publishFatalFailure(self: *ClientWorker, err: anyerror, trace: ?*std.builtin.StackTrace) void {
    // Do not depend on the backend wake operation that may have just failed.
    self.interruptFailedWait();
    self._failure_handler.notify(self._failure_handler.context, self._worker_id, err);

    var buffer: [64]u8 = undefined;
    const message = std.fmt.bufPrint(&buffer, "worker {d}: fatal failure", .{self._worker_id}) catch unreachable;
    self._logger.err(message, err, trace);
}

fn interruptFailedWait(self: *ClientWorker) void {
    self._poller.interruptWait();
}

test "worker readiness ignores stale tokens and merges live session events" {
    var worker: ClientWorker = undefined;
    worker._sessions = .init(std.testing.allocator);
    defer worker._sessions.deinit();
    worker._ready = .{};
    worker._capacity._lock = .init(std.testing.io);
    var session: ClientSession = undefined;
    session._ready = .{};
    try worker._sessions.put(2, &session);

    const events: []const Poller.Interface.Event = &.{
        .worker_notified,
        .{ .socket_ready = .{ .token = 1, .readable = true } },
        .{ .socket_ready = .{ .token = 2, .readable = true } },
        .{ .socket_ready = .{ .token = 2, .writable = true, .read_closed = true, .has_error = true } },
    };
    worker.recordReadyEvents(events, .zero);
    try std.testing.expectEqual(std.Io.Timestamp.zero, worker._capacity._state.oldest_ready_since_ns.?);
    const ready = (try worker._ready.pop()).?;
    try std.testing.expectEqual(&session, ready.session);
    try std.testing.expect(ready.signals.readable and ready.signals.writable);
    try std.testing.expect(ready.signals.read_closed and ready.signals.has_error);
    try std.testing.expect(worker._ready.isEmpty());

    _ = worker._sessions.remove(2);
    worker.recordReadyEvents(events, .zero);
    try std.testing.expect(worker._ready.isEmpty());
    try std.testing.expectEqual(null, worker._capacity._state.oldest_ready_since_ns);
}

test "worker readiness rejects waiting without a resume source" {
    var worker: ClientWorker = undefined;
    var session: ClientSession = undefined;
    try std.testing.expectError(error.NoReadinessInterest, worker.waitForReadiness(&session, .{ .read = false, .write = false }));
}

test "timeoutUntil rounds future deadlines up and clamps to the poller timeout range" {
    const now = std.Io.Timestamp.fromNanoseconds(123);
    try std.testing.expectEqual(null, timeoutUntil(null, now));
    try std.testing.expectEqual(0, timeoutUntil(now, now).?);
    try std.testing.expectEqual(0, timeoutUntil(.zero, now).?);
    try std.testing.expectEqual(1, timeoutUntil(now.addDuration(.fromNanoseconds(1)), now).?);
    try std.testing.expectEqual(1, timeoutUntil(now.addDuration(.fromMilliseconds(1)), now).?);
    try std.testing.expectEqual(2, timeoutUntil(now.addDuration(.fromNanoseconds(std.time.ns_per_ms + 1)), now).?);

    const max_ms = std.math.maxInt(time.DurationMs);
    const max_deadline = now.addDuration(.fromMilliseconds(max_ms));
    try std.testing.expectEqual(max_ms, timeoutUntil(max_deadline, now).?);
    try std.testing.expectEqual(max_ms, timeoutUntil(max_deadline.addDuration(.fromNanoseconds(1)), now).?);

    const first = std.Io.Timestamp.fromNanoseconds(std.math.minInt(i96));
    const last = std.Io.Timestamp.fromNanoseconds(std.math.maxInt(i96));
    try std.testing.expectEqual(max_ms, timeoutUntil(last, first).?);
    try std.testing.expectEqual(0, timeoutUntil(first, last).?);
}

test "requestStop interrupts the native wait and returns the original wake error" {
    const Waiter = struct {
        waiting: std.Io.Event = .unset,
        notified: bool = false,

        fn run(self: *@This(), poller: *Poller.Interface) void {
            var buffer: Poller.Interface.EventBuffer = undefined;
            self.waiting.set(std.testing.io);
            const events = poller.wait(&buffer, 2000) catch return;
            self.notified = events.len == 1 and events[0] == .worker_notified;
        }

        fn failWake(_: *anyopaque) !void {
            return error.TestWakeFailed;
        }
    };

    var worker: ClientWorker = undefined;
    worker._admission._lock = .init(std.testing.io);
    worker._admission._lifecycle = .running;
    worker._poller = try Poller.init(std.testing.allocator);
    defer worker._poller.deinit();
    var vtable = worker._poller.vtable.*;
    vtable.wake = Waiter.failWake;
    worker._poller.vtable = &vtable;

    var waiter: Waiter = .{};
    worker._thread = try std.Thread.spawn(.{}, Waiter.run, .{ &waiter, &worker._poller });
    defer worker.join();
    waiter.waiting.waitUncancelable(std.testing.io);
    try std.testing.expectError(error.TestWakeFailed, worker.requestStop());
    worker.join();
    try std.testing.expect(waiter.notified);
}

test "deinit refuses an unjoined worker thread before accessing resources" {
    const FinishedThread = struct {
        fn run() void {}
    };

    // Only the thread is initialized. Rejection must not access other resources.
    var worker: ClientWorker = undefined;
    worker._thread = try std.Thread.spawn(.{}, FinishedThread.run, .{});
    defer worker.join();

    try std.testing.expectError(error.WorkerNotJoined, worker.deinit());
    try std.testing.expect(worker._thread != null);
}

test "deinit preserves undrained worker sessions" {
    var worker: ClientWorker = undefined;
    worker._thread = null;
    worker._sessions = .init(std.testing.allocator);
    defer worker._sessions.deinit();
    var session: ClientSession = undefined;
    try worker._sessions.put(1, &session);

    try std.testing.expectError(error.WorkerSessionsNotDrained, worker.deinit());
    try std.testing.expectEqual(@as(usize, 1), worker._sessions.count());
    try std.testing.expectEqual(&session, worker._sessions.get(1).?);
}

test "deinit preserves worker resources until admission is drained" {
    var worker: ClientWorker = undefined;
    worker._thread = null;
    worker._sessions = .init(std.testing.allocator);
    defer worker._sessions.deinit();
    worker._poller = try Poller.init(std.testing.allocator);
    defer worker._poller.deinit();
    worker._admission = try Admission.init(std.testing.io, std.testing.allocator, .{
        .queue_limit = 1,
        .connection_limit = 1,
        .unfinished_setup_limit = 1,
        .buffer_limit_bytes = 1,
        .initial_buffer_bytes = 1,
    });
    defer worker._admission.deinit() catch unreachable;

    const pending = worker._admission._pending;
    inline for (.{ "_len", "_owned", "_initializing", "_reserved_buffer_bytes" }) |field| {
        @field(worker._admission, field) = 1;
        defer @field(worker._admission, field) = 0;

        try std.testing.expectError(error.AdmissionNotDrained, worker.deinit());
        try std.testing.expectEqual(1, @field(worker._admission, field));
        try std.testing.expectEqual(pending.ptr, worker._admission._pending.ptr);
        try std.testing.expectEqual(pending.len, worker._admission._pending.len);

        var session: ClientSession = undefined;
        try worker._sessions.put(1, &session);
        try std.testing.expectEqual(&session, worker._sessions.get(1).?);
        try std.testing.expect(worker._sessions.remove(1));

        try worker._poller.wake();
        var events: Poller.Interface.EventBuffer = undefined;
        try std.testing.expectEqualSlices(Poller.Interface.Event, &.{.worker_notified}, try worker._poller.wait(&events, 0));
    }
}

test "detachSession rejects a session without a reservation before changing ownership" {
    var worker: ClientWorker = undefined;
    worker._sessions = .init(std.testing.allocator);
    defer worker._sessions.deinit();
    var session: ClientSession = undefined;
    session._server_reservation = null;
    session._worker_buffer_charge = 7;
    try worker._sessions.put(1, &session);

    try std.testing.expectError(error.InvalidSessionOwnership, worker.detachSession(&session));
    try std.testing.expectEqual(&session, worker._sessions.get(1).?);
    try std.testing.expectEqual(1, worker._sessions.count());
    try std.testing.expectEqual(7, session._worker_buffer_charge);
    try std.testing.expectEqual(null, session._server_reservation);
}

test "Scheduling.validate requires positive budgets for every kind of work" {
    const valid: Scheduling = .{
        .setup_attempts_per_pass = 1,
        .process_calls_per_pass = 1,
        .session_processing_budget = .{
            .max_commands = 1,
            .max_read_bytes = 1,
            .max_write_bytes = 1,
            .max_duration_ns = .fromNanoseconds(1),
        },
    };
    try valid.validate();

    inline for (.{ "setup_attempts_per_pass", "process_calls_per_pass" }) |field| {
        var invalid = valid;
        @field(invalid, field) = 0;
        try std.testing.expectError(error.InvalidSchedulingBudget, invalid.validate());
    }
    inline for (.{ "max_commands", "max_read_bytes", "max_write_bytes" }) |field| {
        var invalid = valid;
        @field(invalid.session_processing_budget, field) = 0;
        try std.testing.expectError(error.InvalidSchedulingBudget, invalid.validate());
    }
    for ([_]i96{ 0, -1, std.math.minInt(i96) }) |nanoseconds| {
        var invalid = valid;
        invalid.session_processing_budget.max_duration_ns = .fromNanoseconds(nanoseconds);
        try std.testing.expectError(error.InvalidSchedulingBudget, invalid.validate());
    }
}

test "Scheduling.validate accepts maximum positive budgets without arithmetic overflow" {
    const scheduling: Scheduling = .{
        .setup_attempts_per_pass = std.math.maxInt(usize),
        .process_calls_per_pass = std.math.maxInt(usize),
        .session_processing_budget = .{
            .max_commands = std.math.maxInt(usize),
            .max_read_bytes = std.math.maxInt(usize),
            .max_write_bytes = std.math.maxInt(usize),
            .max_duration_ns = .fromNanoseconds(std.math.maxInt(i96)),
        },
    };
    try scheduling.validate();
}

test "createSession publishes stable session storage and rolls back setup failures" {
    for (std.enums.values(SessionSetupTest.Case)) |case| {
        try SessionSetupTest.run(std.testing.allocator, case);
    }
}

test "createSession preserves caller resources on every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, SessionSetupTest.run, .{SessionSetupTest.Case.success});
}

const SessionSetupTest = struct {
    const TestNetwork = @import("test_network.zig");
    const ClientState = @import("client_state.zig");
    const Case = enum { success, metadata_failure, poller_failure, duplicate_session, duplicate_registry, rollback_failure };

    const Backend = struct {
        fail_add: bool = false,
        fail_remove: bool = false,
        added: usize = 0,
        removed: usize = 0,
        token: ?SessionId = null,
        watch: ?Poller.Interface.WatchOptions = null,

        fn add(ptr: *anyopaque, _: std.Io.net.Stream, token: SessionId, watch: Poller.Interface.WatchOptions) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.fail_add) return error.TestPollerAddFailed;
            self.added += 1;
            self.token = token;
            self.watch = watch;
        }

        fn modify(ptr: *anyopaque, _: std.Io.net.Stream, watch: Poller.Interface.WatchOptions) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.watch = watch;
        }

        fn wake(_: *anyopaque) !void {}

        fn remove(ptr: *anyopaque, _: std.Io.net.Stream) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.removed += 1;
            if (self.fail_remove) return error.TestPollerRemoveFailed;
        }
    };

    fn run(allocator: std.mem.Allocator, case: Case) !void {
        const testing = std.testing;
        var network = TestNetwork.init(testing.io, 0);
        if (case == .metadata_failure) network.local_endpoint_error = error.TestMetadataFailed;
        const io = network.io();
        var logger = logging.TestLogger.init();
        var registry = ClientRegistry.init(io, allocator);
        defer registry.deinit();
        var budget = ServerBudget.init(io, .{ .max_connections = 1, .max_buffer_bytes = 16 });
        var reservation = budget.reserveNewSession(16).reserved;
        var backend: Backend = .{ .fail_add = case == .poller_failure, .fail_remove = case == .rollback_failure };
        var poller_vtable: Poller.Interface.VTable = undefined;
        poller_vtable.add = Backend.add;
        poller_vtable.remove = Backend.remove;
        var data_store: store.Store = undefined;
        var worker: ClientWorker = undefined;
        worker._io = io;
        worker._allocator = allocator;
        worker._logger = logger.logger();
        worker._store = &data_store;
        worker._registry = &registry;
        worker._buffer_size = 16;
        worker._transport = try transport.init();
        worker._local_endpoint = TestNetwork.localEndpoint;
        worker._sessions = .init(allocator);
        defer worker._sessions.deinit();
        worker._poller = .{ .ptr = &backend, .vtable = &poller_vtable, .fallback_wake = undefined };
        var existing_session: ClientSession = undefined;
        var existing_client = ClientState.init(.detached);
        defer existing_client.deinit();
        const duplicate_registry = case == .duplicate_registry or case == .rollback_failure;
        if (duplicate_registry) try registry._clients.put(42, &existing_client);
        if (case == .duplicate_session) try worker._sessions.put(42, &existing_session);
        var pending: ?PendingSession = .{
            .id = 42,
            .stream = TestNetwork.stream(1),
            .enqueued_at_ns = .zero,
            .server_reservation = reservation,
            .worker_buffer_charge = 16,
        };
        const original = pending;
        const session = worker.setupSession(&pending) catch |err| {
            try testing.expectEqualDeep(original, pending);
            try testing.expectEqual(@as(usize, if (case == .duplicate_session) 1 else 0), worker._sessions.count());
            try testing.expectEqual(@as(usize, if (duplicate_registry) 1 else 0), registry._clients.count());
            if (duplicate_registry) try testing.expectEqual(&existing_client, registry._clients.get(42).?);
            if (case == .duplicate_session) try testing.expectEqual(&existing_session, worker._sessions.get(42).?);
            try testing.expectEqual(backend.added, backend.removed);
            try testing.expectEqual(0, network.close_calls.load(.monotonic));
            try testing.expectEqual(1, budget._connections_used);
            try testing.expectEqual(16, budget._buffer_bytes_used);
            try reservation.release();
            const expected: anyerror = switch (case) {
                .success => return err,
                .metadata_failure => error.TestMetadataFailed,
                .poller_failure => error.TestPollerAddFailed,
                .duplicate_session, .duplicate_registry, .rollback_failure => error.DuplicateConnectionId,
            };
            try testing.expectEqual(expected, err);
            if (case == .rollback_failure) {
                try testing.expectEqual(1, logger.recordedEvents().len);
                try testing.expectEqual(error.TestPollerRemoveFailed, logger.recordedEvents()[0].source.?);
            }
            return;
        };
        defer {
            registry.unregister(42);
            _ = worker._sessions.remove(42);
            session._server_reservation = null;
            session.deinit();
            allocator.destroy(session);
        }
        try testing.expectEqual(Case.success, case);
        try testing.expectEqual(null, pending);
        try testing.expectEqual(session, worker._sessions.get(42).?);
        try testing.expectEqual(session.clientState(), registry._clients.get(42).?);
        try testing.expectEqual(42, try session._state.connectionId());
        try testing.expectEqual(ClientSession.Lifecycle.running, session._lifecycle);
        try testing.expectEqualDeep(reservation, session._server_reservation.?);
        try testing.expectEqual(16, session._worker_buffer_charge);
        const metadata = session._state._live_connection.?.metadata;
        try testing.expectEqualDeep(original.?.stream.socket.address, metadata.peer_endpoint);
        try testing.expectEqualDeep(network.local_endpoint_value, metadata.local_endpoint);
        try testing.expectEqual(original.?.stream.socket.handle, metadata.descriptor);
        try testing.expectEqual(42, backend.token.?);
        try testing.expectEqualDeep(Poller.Interface.WatchOptions{ .read = true, .write = false }, backend.watch.?);
        try testing.expectEqual(1, backend.added);
        try testing.expectEqual(0, backend.removed);
        try testing.expectEqual(0, network.close_calls.load(.monotonic));
        try reservation.release();
    }
};

test "worker serves another session during backpressure and returns charges on stop" {
    const testing = std.testing;
    const TestNetwork = @import("test_network.zig");
    const process_tests = @import("session_process_tests.zig");
    const connection_testing = @import("testing.zig");
    const dbsize = "*1\r\n$6\r\nDBSIZE\r\n";
    var script: process_tests.Script = .{
        .reads = &.{ "*1\r\n$4\r\nPING\r\n" ++ dbsize, dbsize, "" },
        .writes = &.{ 2, error.WouldBlock, 4, 5, error.WouldBlock },
    };
    var network = TestNetwork.init(testing.io, 0);
    network.registration_time = .zero;
    const io = network.io();
    var registry = ClientRegistry.init(io, testing.allocator);
    defer registry.deinit();
    var mock = store.MockStore.init();
    var data_store = mock.store();
    var budget = ServerBudget.init(io, .{ .max_connections = 2, .max_buffer_bytes = 256 });
    var worker = try ClientWorker.init(.{
        .io = io,
        .allocator = testing.allocator,
        .logger = logging.NoopLogger.logger(),
        .store = &data_store,
        .registry = &registry,
        .failure_handler = .{ .context = &data_store, .notify = connection_testing.unexpectedWorkerFailure },
        .buffer_size = 64,
        .worker_id = 0,
        .local_endpoint = TestNetwork.localEndpoint,
        .capacity = connection_testing.capacityConfig(),
        .transport = script.interface(),
        .admission = .{ .connection_limit = 2, .queue_limit = 2, .unfinished_setup_limit = 2, .buffer_limit_bytes = 256, .initial_buffer_bytes = 64 },
        .scheduling = .{ .setup_attempts_per_pass = 2, .process_calls_per_pass = 1, .session_processing_budget = .{
            .max_commands = 4,
            .max_read_bytes = 256,
            .max_write_bytes = 5,
            .max_duration_ns = .fromMilliseconds(10),
        } },
    });
    defer worker.deinit() catch unreachable;
    const native_poller = worker._poller;
    defer worker._poller = native_poller;
    const Backend = SessionSetupTest.Backend;
    var backend: Backend = .{};
    var vtable = native_poller.vtable.*;
    vtable.add = Backend.add;
    vtable.modify = Backend.modify;
    vtable.remove = Backend.remove;
    vtable.wake = Backend.wake;
    worker._poller.ptr = &backend;
    worker._poller.vtable = &vtable;
    defer worker.finishRun();

    try testing.expect(worker._admission.markRunning());
    for (1..3) |id_| {
        var pending: ?PendingSession = .{
            .id = id_,
            .stream = TestNetwork.stream(id_),
            .server_reservation = budget.reserveNewSession(64).reserved,
            .worker_buffer_charge = 0,
            .enqueued_at_ns = .zero,
        };
        try worker.register(&pending);
    }
    try worker.processPendingWithinBudget();
    worker.recordReadyEvents(&.{
        .{ .socket_ready = .{ .token = 1, .readable = true } },
        .{ .socket_ready = .{ .token = 2, .readable = true } },
    }, .zero);
    try worker.processReadyWithinBudget();
    const Watch = Poller.Interface.WatchOptions;
    try testing.expectEqual(Watch{ .read = false, .write = true }, backend.watch.?);
    try testing.expectEqual(135, worker._admission.snapshot().reserved_buffer_bytes);
    try testing.expectEqual(0, mock.dbsize_calls);

    try worker.processReadyWithinBudget();
    try testing.expect(worker._ready.isEmpty());
    try testing.expectEqual(1, mock.dbsize_calls);
    try testing.expectEqual(1, budget._connections_used);
    try testing.expectEqual(71, budget._buffer_bytes_used);

    worker.recordReadyEvents(&.{.{ .socket_ready = .{ .token = 1, .writable = true } }}, .zero);
    try worker.processReadyWithinBudget();
    try testing.expect(!worker._ready.isEmpty());
    try testing.expectEqual(Watch{ .read = true, .write = false }, backend.watch.?);
    try worker.processReadyWithinBudget();
    try testing.expect(worker._ready.isEmpty());
    try testing.expectEqual(Watch{ .read = false, .write = true }, backend.watch.?);
    try testing.expectEqual(2, mock.dbsize_calls);

    worker.finishRun();
    try testing.expectEqual(0, budget._connections_used);
    try testing.expectEqual(0, budget._buffer_bytes_used);
    try testing.expectEqual(0, worker._admission.snapshot().reserved_buffer_bytes);
    try testing.expectEqual(0, registry._clients.count());
    try testing.expectEqual(2, backend.removed);
    try testing.expectEqual(2, network.close_calls.load(.acquire));
}
