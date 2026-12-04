const std = @import("std");
const time = @import("../time.zig");
const store = @import("../store.zig");
const logging = @import("../logger.zig");
const ClientSession = @import("session.zig");
const ClientRegistry = @import("client_registry.zig");
const Poller = @import("poller.zig");
const CapacityCalculator = @import("capacity.zig");
const Admission = @import("admission.zig");
const ReadyQueue = @import("ready_queue.zig");
const ServerBudget = @import("server_budget.zig");

const ClientWorker = @This();

pub const PendingSession = Admission.PendingSession;
pub const SessionId = ClientSession.SessionId;
pub const WorkerId = u16;
// Errors preserve caller ownership. InvalidRegistrationState is not a refusal.
pub const RegisterError = Admission.EnqueueError;
pub const DeinitError = error{ WorkerNotJoined, WorkerSessionsNotDrained };
pub const LocalEndpointFn = *const fn (std.Io, std.Io.net.Socket.Handle) anyerror!std.Io.net.IpAddress;
pub const SpawnWorkerFn = *const fn (*ClientWorker) std.Thread.SpawnError!std.Thread;

pub const Scheduling = struct {
    setup_attempts_per_pass: usize,
    process_calls_per_pass: usize,
    session_processing_budget: ClientSession.ProcessingBudget,

    pub fn validate(self: Scheduling) error{InvalidSchedulingBudget}!void {
        _ = self;
        @panic("ClientWorker.Scheduling.validate is not implemented");
    }
};

pub const InitConfig = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    logger: logging.Logger,
    store: *store.Store,
    registry: *ClientRegistry,
    buffer_size: usize,
    worker_id: WorkerId,
    capacity: CapacityCalculator.Config,
    admission: Admission.Limits,
    scheduling: Scheduling,
    local_endpoint: LocalEndpointFn,
    spawn_worker: ?SpawnWorkerFn = null,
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
_event_buffer: Poller.Interface.EventBuffer = undefined,

pub fn init(config: InitConfig) !ClientWorker {
    try config.scheduling.validate();
    const capacity = try CapacityCalculator.init(config.io, config.capacity, std.Io.Clock.awake.now(config.io));
    var admission = try Admission.init(config.io, config.allocator, config.admission);
    errdefer admission.deinit();
    const poller = try Poller.init(config.allocator);

    return .{
        ._io = config.io,
        ._allocator = config.allocator,
        ._logger = config.logger,
        ._store = config.store,
        ._registry = config.registry,
        ._worker_id = config.worker_id,
        ._capacity = capacity,
        ._admission = admission,
        ._sessions = .init(config.allocator),
        ._poller = poller,
        ._buffer_size = config.buffer_size,
        ._scheduling = config.scheduling,
        ._local_endpoint = config.local_endpoint,
        ._spawn_worker = config.spawn_worker orelse spawnWorkerThread,
    };
}

// The thread must be joined and sessions drained before releasing resources.
// Rejection leaves all resources owned by this worker.
pub fn deinit(self: *ClientWorker) DeinitError!void {
    if (self._thread != null) return error.WorkerNotJoined;

    if (self._sessions.count() != 0) return error.WorkerSessionsNotDrained;

    self._sessions.deinit();
    self._poller.deinit();
    self._admission.deinit();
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
        self.recordReadyEvents(events, resumed_at_ns);

        if (self._admission.lifecycle() != .running) break;
        self.processPendingWithinBudget();
        self.processReadyWithinBudget();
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

fn processPendingWithinBudget(self: *ClientWorker) void {
    for (0..self._scheduling.setup_attempts_per_pass) |_| {
        if (self._admission.lifecycle() != .running) break;

        var pending: ?PendingSession = self._admission.takeForSetup() orelse break;
        const started_at_ns = std.Io.Clock.awake.now(self._io);
        self._capacity.recordSchedulerCheckpoint(started_at_ns);

        const result = self.setupSession(&pending);
        const finished_at_ns = std.Io.Clock.awake.now(self._io);
        const elapsed_ns = started_at_ns.durationTo(finished_at_ns);
        self._admission.releaseSetupSlot();
        self._capacity.recordSetupDuration(elapsed_ns, finished_at_ns);

        _ = result catch |err| {
            self.closeOwned(.{ .pending = &pending });
            self._logger.err("connection: session setup failed", err, @errorReturnTrace());
            continue;
        };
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
    _ = .{ self, entry };
    @panic("ClientWorker.createSession is not implemented");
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

    // ready queue is still empty at this point, so null serve time yet
    self.recordReadyQueueTiming(null, now_ns);
}

fn processReadyWithinBudget(self: *ClientWorker) void {
    for (0..self._scheduling.process_calls_per_pass) |_| {
        if (self._admission.lifecycle() != .running) break;

        const ready_session = self._ready.pop() orelse break;
        const now_ns = std.Io.Clock.awake.now(self._io);
        const served_wait_ns = ready_session.ready_since_ns.durationTo(now_ns);
        self.recordReadyQueueTiming(served_wait_ns, now_ns);
        self._capacity.recordSchedulerCheckpoint(now_ns);

        const outcome = ready_session.session.process(ready_session.signals, self._scheduling.session_processing_budget) catch |err| {
            self.closeOwned(.{ .session = ready_session.session });
            self._logger.err("connection: session processing failed", err, @errorReturnTrace());
            continue;
        };

        switch (outcome) {
            .runnable => |signals| self.scheduleContinuation(ready_session.session, signals),
            .waiting => |watch_options| self._poller.modify(ready_session.session.stream(), .{
                .read = watch_options.read,
                .write = watch_options.write,
            }) catch |err| {
                self.closeOwned(.{ .session = ready_session.session });
                self._logger.err("connection: failed to update socket watch options", err, @errorReturnTrace());
            },
            .closed => self.closeOwned(.{ .session = ready_session.session }),
        }
    }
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
    self.closeAllOwned();
    self._admission.markClosed();
}

fn closeAllOwned(self: *ClientWorker) void {
    while (self._admission.takeForClose()) |entry| {
        var pending: ?PendingSession = entry;
        self.closeOwned(.{ .pending = &pending });
    }
    while (self._sessions.count() != 0) {
        var iterator = self._sessions.valueIterator();
        const session = iterator.next().?.*;
        self.closeOwned(.{ .session = session });
    }
}

fn closeOwned(self: *ClientWorker, connection: OwnedConnection) void {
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
        .session => |session| blk: {
            self._ready.remove(session);
            self.recordReadyQueueTiming(null, std.Io.Clock.awake.now(self._io));
            break :blk self.detachSession(session);
        },
    };
    resources.stream.close(self._io);
    self._admission.releaseOwned(resources.worker_buffer_charge);
    resources.server_reservation.release() catch |err| {
        self._logger.err("connection: failed to release server reservation", err, @errorReturnTrace());
    };
}

// Invalidate lookup/poller/registry membership and free session-owned storage.
// Move stream and charges out before destroying the stable session allocation.
fn detachSession(self: *ClientWorker, session: *ClientSession) OwnedResources {
    _ = .{ self, session };
    @panic("ClientWorker.detachSession is not implemented");
}

fn reportFatalWorkerFailure(self: *ClientWorker, err: anyerror, trace: ?*std.builtin.StackTrace) void {
    self._admission.markFailed();
    self.publishFatalFailure(err, trace);
}

// Must signal server supervision and reliably unblock failed backend waits.
// The trace is borrowed only for this call. Never retain its pointer.
fn publishFatalFailure(self: *ClientWorker, err: anyerror, trace: ?*std.builtin.StackTrace) void {
    _ = .{ self, trace };
    _ = @errorName(err);
    @panic("ClientWorker.publishFatalFailure is not implemented");
}

fn interruptFailedWait(self: *ClientWorker) void {
    self._poller.interruptWait();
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
