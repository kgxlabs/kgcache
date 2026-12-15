const std = @import("std");
const ClientWorker = @import("worker.zig");
const ClientRegistry = @import("client_registry.zig");
const WorkerSelector = @import("worker_selector.zig");
const CapacityCalculator = @import("capacity.zig");
const Admission = @import("admission.zig");
const ServerBudget = @import("server_budget.zig");
const Lock = @import("../lock.zig");
const socket_metadata = @import("socket_metadata.zig");
const transport = @import("transport.zig");
const logging = @import("../logger.zig");
const store = @import("../store.zig");

const ConnectionManager = @This();

pub const SpawnWorkerFn = ClientWorker.SpawnWorkerFn;
pub const LocalEndpointFn = ClientWorker.LocalEndpointFn;
pub const WorkerId = ClientWorker.WorkerId;
pub const FailureHandler = ClientWorker.FailureHandler;

pub const CapacitySettings = struct {
    calculator: CapacityCalculator.Config,
    worker_limits: Admission.Limits,
    server_limits: ServerBudget.Limits,
    scheduling: ClientWorker.Scheduling,

    // Reject if there are any invalid settings
    pub fn validate(self: CapacitySettings, connection_buffer_size: usize) !void {
        try self.calculator.validate();
        try self.worker_limits.validate();
        try self.server_limits.validate();
        try self.scheduling.validate();
        try self.validateRelationships(connection_buffer_size);
    }

    fn validateRelationships(self: CapacitySettings, connection_buffer_size: usize) error{InvalidCapacitySettings}!void {
        const session = @import("session.zig");
        if (self.worker_limits.initial_buffer_bytes != session.initialBufferCapacity(connection_buffer_size) or
            self.worker_limits.initial_buffer_bytes > self.server_limits.max_buffer_bytes) return error.InvalidCapacitySettings;
    }
};

pub const Options = struct {
    local_endpoint: LocalEndpointFn = socket_metadata.localEndpoint,
    spawn_worker: ?SpawnWorkerFn = null,
    capacity_settings: ?CapacitySettings = null,
    transport: ?transport.Interface = null,
};

pub const InitParams = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    logger: logging.Logger,
    data_store: *store.Store,
    failure_handler: FailureHandler,
    connection_buffer_size: usize,
};

pub const InitConfig = union(enum) {
    default: InitParams,
    with_runtime_config: struct {
        params: InitParams,
        options: Options,
    },
};

pub const AdmissionOutcome = union(enum) {
    accepted,
    refused: RefusalReason,
};

pub const RefusalReason = enum { max_clients, buffer_limit, no_worker_capacity };

pub const RefusalCounters = struct {
    pub const Counts = std.EnumArray(RefusalReason, u64);

    counts: std.EnumArray(RefusalReason, std.atomic.Value(u64)) = .initFill(.init(0)),

    pub fn record(self: *RefusalCounters, reason: RefusalReason) void {
        _ = self.counts.getPtr(reason).fetchAdd(1, .monotonic);
    }

    pub fn take(self: *RefusalCounters) Counts {
        var counts: Counts = undefined;
        for (std.enums.values(RefusalReason)) |reason| {
            counts.set(reason, self.counts.getPtr(reason).swap(0, .monotonic));
        }

        return counts;
    }
};

_io: std.Io,
_allocator: std.mem.Allocator,
_logger: logging.Logger,
_store: *store.Store,
// Activated once at start, at this manager's stable address.
_budget: ?ServerBudget = null,
_capacity_settings: ?CapacitySettings,
_lock: Lock,
_registry: ClientRegistry,
_failure_handler: FailureHandler,
_workers: std.ArrayList(*ClientWorker) = .empty,
_worker_selector: WorkerSelector.LinearScan,
_registry_released: bool = false,
_next_connection_id: ClientWorker.SessionId = 1,
_connection_buffer_size: usize,
_stopping: std.atomic.Value(bool) = .init(false),
_spawn_worker: ?SpawnWorkerFn,
_local_endpoint: LocalEndpointFn,
_transport: transport.Interface,

pub fn init(config: InitConfig) !ConnectionManager {
    const params, const options = switch (config) {
        .default => |params| .{ params, Options{} },
        .with_runtime_config => |custom| .{ custom.params, custom.options },
    };
    return .{
        ._io = params.io,
        ._allocator = params.allocator,
        ._logger = params.logger,
        ._store = params.data_store,
        ._capacity_settings = options.capacity_settings,
        ._connection_buffer_size = params.connection_buffer_size,
        ._lock = Lock.init(params.io),
        ._registry = ClientRegistry.init(params.io, params.allocator),
        ._failure_handler = params.failure_handler,
        ._worker_selector = WorkerSelector.LinearScan.init(params.io, params.allocator),
        ._spawn_worker = options.spawn_worker,
        ._local_endpoint = options.local_endpoint,
        ._transport = options.transport orelse try transport.init(),
    };
}

// Registration and destruction are serialized by the server lifecycle.
pub fn deinit(self: *ConnectionManager) !void {
    if (self.isClosed()) return;
    self._stopping.store(true, .release);
    var first_error: ?anyerror = null;
    self.destroyWorkersFrom(0) catch |err| {
        // Remaining workers still borrow the registry, budget, and store.
        if (self._workers.items.len != 0) return err;
        first_error = err;
    };
    self._workers.deinit(self._allocator);
    self._workers = .empty;
    self._worker_selector.selector().deinit();
    self._registry.deinit();
    self._registry_released = true;
    self._budget = null;
    if (first_error) |err| return err;
}

// Closed means every worker and manager-owned cleanup resource was released.
pub fn isClosed(self: *const ConnectionManager) bool {
    return self._registry_released;
}

pub fn start(self: *ConnectionManager, thread_count: u16) !void {
    const previous_worker_count = self._workers.items.len;
    if (thread_count == 0 or thread_count > WorkerSelector.Interface.max_workers - previous_worker_count) {
        return error.InvalidWorkerCount;
    }

    if (self._stopping.load(.acquire)) return error.ManagerStopping;

    const settings = self._capacity_settings orelse return error.CapacityNotConfigured;
    try settings.validate(self._connection_buffer_size);

    if (self._budget == null) self._budget = ServerBudget.init(self._io, settings.server_limits);
    const selector = self._worker_selector.selector();
    try self._workers.ensureUnusedCapacity(self._allocator, thread_count);

    errdefer {
        self.destroyWorkersFrom(previous_worker_count) catch |err| {
            if (self._workers.items.len > previous_worker_count) self._stopping.store(true, .release);
            self._logger.err("connection manager: failed to roll back worker startup", err, @errorReturnTrace());
        };
    }

    for (0..thread_count) |_| {
        const worker_id: WorkerSelector.Interface.WorkerId = @intCast(self._workers.items.len);
        const worker = try self.createWorker(worker_id, settings);
        // Keep ownership visible even when registration, startup, or cleanup fails.
        self._workers.appendAssumeCapacity(worker);

        try selector.addWorker(.{
            .id = worker_id,
            .ptr = worker,
            .assess_capacity = readCapacityAssessment,
        });
        try worker.start();
    }
}

// Reserve only the slot. Active clients can use the buffer budget while accept waits.
pub fn reserveClientSlot(self: *ConnectionManager) ?ServerBudget.Reservation {
    const budget = if (self._budget) |*active| active else return null;
    return switch (budget.reserveNewSession(0)) {
        .reserved => |slot| slot,
        .refused => null,
    };
}

// Consumes the stream and any reserved slot on every return.
pub fn register(self: *ConnectionManager, stream: std.Io.net.Stream, reserved_slot: ?ServerBudget.Reservation) !AdmissionOutcome {
    errdefer stream.close(self._io);
    var slot = reserved_slot;

    if (self._stopping.load(.acquire) or self._budget == null) {
        if (slot) |*reservation| try reservation.release();
        return self.refuse(stream, .no_worker_capacity);
    }

    // A client may have disconnected while accept was waiting.
    var reservation = slot orelse self.reserveClientSlot() orelse return self.refuse(stream, .max_clients);
    if (!reservation.tryReserveBuffer(self._capacity_settings.?.worker_limits.initial_buffer_bytes)) {
        try reservation.release();
        return self.refuse(stream, .buffer_limit);
    }

    const assigned = self.assignWorker(stream, reservation) catch |err| {
        reservation.release() catch |release_err| {
            self._logger.err("connection manager: failed to release server reservation", release_err, @errorReturnTrace());
        };
        return err;
    };
    if (assigned) return .accepted;

    try reservation.release();
    return self.refuse(stream, .no_worker_capacity);
}

fn refuse(self: *ConnectionManager, stream: std.Io.net.Stream, reason: RefusalReason) AdmissionOutcome {
    const reply: []const u8 = switch (reason) {
        .max_clients => "-ERR max number of clients reached\r\n",
        .buffer_limit, .no_worker_capacity => "-ERR server at capacity\r\n",
    };
    // A short write or a busy socket must not delay the next accept.
    _ = self._transport.sendOnce(stream.socket.handle, reply) catch {};
    stream.close(self._io);
    return .{ .refused = reason };
}

// A worker takes the stream and reservation together on successful enqueue.
fn assignWorker(self: *ConnectionManager, stream: std.Io.net.Stream, reservation: ServerBudget.Reservation) !bool {
    var pending: ?ClientWorker.PendingSession = .{
        .id = try self.nextConnectionId(),
        .stream = stream,
        .enqueued_at_ns = .zero,
        .server_reservation = reservation,
        .worker_buffer_charge = 0,
    };
    var selection = try self._worker_selector.selector().selection(std.Io.Clock.awake.now(self._io));

    while (selection.next()) |worker_id| {
        self._workers.items[worker_id].register(&pending) catch |err| switch (err) {
            error.InvalidRegistrationState => return err,
            else => continue,
        };

        if (pending != null) return error.InvalidRegistrationState;

        return true;
    }

    return false;
}

fn createWorker(self: *ConnectionManager, worker_id: WorkerSelector.Interface.WorkerId, settings: CapacitySettings) !*ClientWorker {
    const worker = try self._allocator.create(ClientWorker);
    errdefer self._allocator.destroy(worker);

    worker.* = try ClientWorker.init(.{
        .io = self._io,
        .allocator = self._allocator,
        .logger = self._logger,
        .store = self._store,
        .registry = &self._registry,
        .failure_handler = self._failure_handler,
        .buffer_size = self._connection_buffer_size,
        .worker_id = worker_id,
        .capacity = settings.calculator,
        .admission = settings.worker_limits,
        .scheduling = settings.scheduling,
        .local_endpoint = self._local_endpoint,
        .spawn_worker = self._spawn_worker,
    });

    return worker;
}

fn readCapacityAssessment(ptr: *anyopaque, now_ns: std.Io.Timestamp) CapacityCalculator.Assessment {
    const worker: *ClientWorker = @ptrCast(@alignCast(ptr));
    return worker.assessCapacity(now_ns);
}

// Stop and join the whole suffix before freeing any worker in it.
fn destroyWorkersFrom(self: *ConnectionManager, first_worker: usize) !void {
    const workers = self._workers.items[first_worker..];
    const selector = self._worker_selector.selector();
    var first_error: ?anyerror = null;
    for (workers) |worker| worker.closeAdmission();
    for (workers) |worker| selector.removeWorker(worker.id());
    for (workers) |worker| {
        worker.requestStop() catch |err| {
            if (first_error == null) first_error = err;
        };
    }
    for (workers) |worker| worker.join();
    try self.deinitJoinedWorkers(first_worker);
    if (first_error) |err| return err;
}

// A rejected cleanup leaves that worker and the remaining suffix in the pool.
fn deinitJoinedWorkers(self: *ConnectionManager, first_worker: usize) ClientWorker.DeinitError!void {
    while (self._workers.items.len > first_worker) {
        const worker = self._workers.items[self._workers.items.len - 1];
        try worker.deinit();
        _ = self._workers.pop();
        self._allocator.destroy(worker);
    }
}

fn nextConnectionId(self: *ConnectionManager) error{ConnectionIdExhausted}!ClientWorker.SessionId {
    if (self._next_connection_id > std.math.maxInt(i64)) return error.ConnectionIdExhausted;
    const current_id = self._next_connection_id;
    self._next_connection_id += 1;
    return current_id;
}

test "manager retains a worker when joined cleanup is rejected" {
    const testing = std.testing;
    const ClientSession = @import("session.zig");
    var manager: ConnectionManager = undefined;
    manager._allocator = testing.allocator;
    manager._workers = .empty;
    defer manager._workers.deinit(testing.allocator);

    const worker = try testing.allocator.create(ClientWorker);
    defer testing.allocator.destroy(worker);
    worker.* = undefined;
    worker._thread = null;
    worker._sessions = .init(testing.allocator);
    defer worker._sessions.deinit();
    var session: ClientSession = undefined;
    // The guard reads membership only. No session resource is accessed.
    try worker._sessions.put(1, &session);
    try manager._workers.append(testing.allocator, worker);

    try testing.expectError(error.WorkerSessionsNotDrained, manager.deinitJoinedWorkers(0));
    try testing.expectEqual(@as(usize, 1), manager._workers.items.len);
    try testing.expectEqual(worker, manager._workers.items[0]);
    try testing.expectEqual(@as(usize, 1), worker._sessions.count());
    try testing.expectEqual(&session, worker._sessions.get(1).?);
}
