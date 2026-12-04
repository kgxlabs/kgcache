const std = @import("std");
const Lock = @import("../lock.zig");
const CapacityCalculator = @import("capacity.zig");
const ServerBudget = @import("server_budget.zig");

const Admission = @This();

pub const Lifecycle = enum { not_started, running, stopping, failed, closed };

pub const Limits = struct {
    queue_limit: usize,
    connection_limit: usize,
    unfinished_setup_limit: usize,
    buffer_limit_bytes: usize,
    initial_buffer_bytes: usize,

    pub fn validate(self: Limits) error{InvalidAdmissionLimits}!void {
        _ = self;
        @panic("Admission.Limits.validate is not implemented");
    }
};

pub const PendingSession = struct {
    id: u64,
    stream: std.Io.net.Stream,
    enqueued_at_ns: std.Io.Timestamp,
    server_reservation: ServerBudget.Reservation,
    worker_buffer_charge: usize,
};

pub const EnqueueError = CapacityCalculator.AdmissionError || error{InvalidRegistrationState};

_allocator: std.mem.Allocator,
_lock: Lock,
_limits: Limits,
_lifecycle: Lifecycle = .not_started,
_pending: []PendingSession,
_head: usize = 0,
_len: usize = 0,
_initializing: usize = 0,
_owned: usize = 0,
_reserved_buffer_bytes: usize = 0,

pub fn init(io: std.Io, allocator: std.mem.Allocator, limits: Limits) !Admission {
    try limits.validate();
    return .{
        ._allocator = allocator,
        ._lock = Lock.init(io),
        ._limits = limits,
        ._pending = try allocator.alloc(PendingSession, limits.queue_limit),
    };
}

// Call after all owned connections have been settled and the thread has joined.
pub fn deinit(self: *Admission) void {
    _ = self;
    @panic("Admission.deinit is not implemented");
}

pub fn snapshot(self: *Admission) CapacityCalculator.AdmissionView {
    var tx = self._lock.beginUncancelable();
    defer tx.end();
    return self.readAdmissionView(&tx);
}

fn readAdmissionView(self: *const Admission, tx: *const Lock.Tx) CapacityCalculator.AdmissionView {
    _ = tx;
    return .{
        .accepting = self._lifecycle == .running,
        .queued = self._len,
        .oldest_enqueued_at_ns = if (self._len == 0) null else self._pending[self._head].enqueued_at_ns,
        .initializing = self._initializing,
        .owned = self._owned,
        .reserved_buffer_bytes = self._reserved_buffer_bytes,
        .queue_limit = self._limits.queue_limit,
        .connection_limit = self._limits.connection_limit,
        .unfinished_setup_limit = self._limits.unfinished_setup_limit,
        .buffer_limit_bytes = self._limits.buffer_limit_bytes,
        .initial_buffer_bytes = self._limits.initial_buffer_bytes,
    };
}

// Recheck CapacityCalculator.checkHardLimits under the queue/count lock.
// Success consumes pending. Rejection leaves pending and all counts unchanged.
pub fn enqueue(self: *Admission, pending: *?PendingSession, now_ns: std.Io.Timestamp) EnqueueError!void {
    const entry = pending.* orelse return error.InvalidRegistrationState;

    var tx = self._lock.beginUncancelable();
    defer tx.end();

    if (CapacityCalculator.checkHardLimits(self.readAdmissionView(&tx))) |err| return err;

    self.commitEnqueue(&tx, entry, now_ns);
    pending.* = null;
}

// No allocation or callback. Commit the entry and resource counts together.
fn commitEnqueue(self: *Admission, _: *const Lock.Tx, entry: PendingSession, now_ns: std.Io.Timestamp) void {
    // enqueue checked all limits while holding this same lock.
    const until_wrap = self._pending.len - self._head;
    const tail = if (self._len < until_wrap) self._head + self._len else self._len - until_wrap;
    var committed = entry;

    committed.enqueued_at_ns = now_ns;
    committed.worker_buffer_charge = self._limits.initial_buffer_bytes;
    self._pending[tail] = committed;
    self._len += 1;
    self._owned += 1;
    self._reserved_buffer_bytes += committed.worker_buffer_charge;
}

pub fn releaseSetupSlot(self: *Admission) void {
    var tx = self._lock.beginUncancelable();
    defer tx.end();

    std.debug.assert(self._initializing > 0);
    self._initializing -= 1;
}

// Shutdown removal does not start setup or increase initializing.
pub fn takeForClose(self: *Admission) ?PendingSession {
    var tx = self._lock.beginUncancelable();
    defer tx.end();
    return self.popPending(&tx);
}

// Queue removal and initializing increment must happen in the same transaction.
pub fn takeForSetup(self: *Admission) ?PendingSession {
    var tx = self._lock.beginUncancelable();
    defer tx.end();

    if (self._lifecycle != .running) return null;
    const entry = self.popPending(&tx) orelse return null;
    self._initializing += 1;
    return entry;
}

fn popPending(self: *Admission, tx: *const Lock.Tx) ?PendingSession {
    _ = tx;
    if (self._len == 0) return null;

    const entry = self._pending[self._head];
    self._pending[self._head] = undefined;
    self._head = (self._head + 1) % self._pending.len;
    self._len -= 1;
    return entry;
}

// The caller removes queue/setup membership before releasing ownership.
// Rejection leaves both resource counts unchanged.
pub fn recordConnectionClosed(self: *Admission, buffer_bytes: usize) error{InvalidOwnedRelease}!void {
    var tx = self._lock.beginUncancelable();
    defer tx.end();

    if (self._owned == 0 or buffer_bytes > self._reserved_buffer_bytes) return error.InvalidOwnedRelease;

    self._owned -= 1;
    self._reserved_buffer_bytes -= buffer_bytes;
}

pub fn tryReserveBuffer(self: *Admission, bytes: usize) bool {
    _ = .{ self, bytes };
    @panic("Admission.tryReserveBuffer is not implemented");
}

pub fn releaseBuffer(self: *Admission, bytes: usize) void {
    _ = .{ self, bytes };
    @panic("Admission.releaseBuffer is not implemented");
}

pub fn lifecycle(self: *Admission) Lifecycle {
    _ = self;
    @panic("Admission.lifecycle is not implemented");
}

pub fn requestStop(self: *Admission) void {
    var tx = self._lock.beginUncancelable();
    defer tx.end();

    switch (self._lifecycle) {
        .not_started, .running => self._lifecycle = .stopping,
        .stopping, .failed, .closed => {},
    }
}

// Return false if stop or failure won before startup completed.
pub fn markRunning(self: *Admission) bool {
    _ = self;
    @panic("Admission.markRunning is not implemented");
}

// Preserve a closed state. Repeated failure reports must not reopen admission.
pub fn markFailed(self: *Admission) void {
    _ = self;
    @panic("Admission.markFailed is not implemented");
}

pub fn markClosed(self: *Admission) void {
    _ = self;
    @panic("Admission.markClosed is not implemented");
}

test "setup and shutdown take pending sessions in FIFO order across a ring wrap" {
    const TestNetwork = @import("test_network.zig");
    var budget = ServerBudget.init(std.testing.io, .{ .max_connections = 2, .max_buffer_bytes = 2 });
    var pending: [2]PendingSession = undefined;
    var admission: Admission = .{
        ._allocator = std.testing.allocator,
        ._lock = Lock.init(std.testing.io),
        ._limits = .{ .queue_limit = 2, .connection_limit = 2, .unfinished_setup_limit = 2, .buffer_limit_bytes = 2, .initial_buffer_bytes = 1 },
        ._lifecycle = .running,
        ._pending = &pending,
    };
    try std.testing.expect(admission.takeForSetup() == null);
    try std.testing.expectEqual(0, admission.snapshot().initializing);

    for (&pending, [_]usize{ 2, 1 }) |*entry, id| {
        entry.* = .{
            .id = id,
            .stream = TestNetwork.stream(id),
            .enqueued_at_ns = .fromNanoseconds(id),
            .server_reservation = .{ .budget = &budget, .buffer_bytes = 1 },
            .worker_buffer_charge = 1,
        };
    }
    const first = pending[1];
    const second = pending[0];
    admission._head = 1;
    admission._len = 2;
    admission._owned = 2;
    admission._reserved_buffer_bytes = 2;
    var expected = admission.snapshot();

    try std.testing.expectEqual(first, admission.takeForSetup().?);
    expected.queued = 1;
    expected.initializing = 1;
    expected.oldest_enqueued_at_ns = second.enqueued_at_ns;
    try std.testing.expectEqualDeep(expected, admission.snapshot());

    admission.requestStop();
    try std.testing.expect(admission.takeForSetup() == null);
    try std.testing.expectEqual(second, admission.takeForClose().?);
    try std.testing.expect(admission.takeForClose() == null);
    expected.accepting = false;
    expected.queued = 0;
    expected.oldest_enqueued_at_ns = null;
    try std.testing.expectEqualDeep(expected, admission.snapshot());
}

test "releaseSetupSlot frees one setup slot and preserves connection ownership" {
    var pending: [1]PendingSession = undefined;
    var admission: Admission = .{
        ._allocator = std.testing.allocator,
        ._lock = Lock.init(std.testing.io),
        ._limits = .{
            .queue_limit = 1,
            .connection_limit = 3,
            .unfinished_setup_limit = 2,
            .buffer_limit_bytes = 3,
            .initial_buffer_bytes = 1,
        },
        ._lifecycle = .running,
        ._pending = &pending,
        ._initializing = 2,
        ._owned = 2,
        ._reserved_buffer_bytes = 2,
    };
    var expected = admission.snapshot();
    try std.testing.expectEqual(error.UnfinishedSetupLimit, CapacityCalculator.checkHardLimits(expected).?);

    admission.releaseSetupSlot();
    expected.initializing = 1;
    const after = admission.snapshot();
    try std.testing.expectEqualDeep(expected, after);
    try std.testing.expectEqual(null, CapacityCalculator.checkHardLimits(after));
}

test "requestStop closes admission before or after startup and preserves terminal states" {
    var pending: [1]PendingSession = undefined;
    var admission: Admission = .{
        ._allocator = std.testing.allocator,
        ._lock = Lock.init(std.testing.io),
        ._limits = .{
            .queue_limit = 1,
            .connection_limit = 1,
            .unfinished_setup_limit = 1,
            .buffer_limit_bytes = 1,
            .initial_buffer_bytes = 1,
        },
        ._pending = &pending,
    };
    const cases = [_]struct { initial: Lifecycle, expected: Lifecycle }{
        .{ .initial = .not_started, .expected = .stopping },
        .{ .initial = .running, .expected = .stopping },
        .{ .initial = .stopping, .expected = .stopping },
        .{ .initial = .failed, .expected = .failed },
        .{ .initial = .closed, .expected = .closed },
    };
    for (cases) |case| {
        admission._lifecycle = case.initial;
        admission.requestStop();
        try std.testing.expectEqual(case.expected, admission._lifecycle);
        try std.testing.expect(!admission.snapshot().accepting);
    }
}

test "enqueue commits ownership and buffer charges across a ring wrap" {
    const testing = std.testing;
    const TestNetwork = @import("test_network.zig");
    var budget = ServerBudget.init(testing.io, .{ .max_connections = 3, .max_buffer_bytes = 12 });
    var slots: [2]PendingSession = undefined;
    var admission: Admission = .{
        ._allocator = testing.allocator,
        ._lock = Lock.init(testing.io),
        ._limits = .{ .queue_limit = 2, .connection_limit = 3, .unfinished_setup_limit = 3, .buffer_limit_bytes = 12, .initial_buffer_bytes = 4 },
        ._lifecycle = .running,
        ._pending = &slots,
        ._head = 1,
    };
    for (0..2) |index| {
        var pending: ?PendingSession = .{
            .id = index + 1,
            .stream = TestNetwork.stream(index + 1),
            .enqueued_at_ns = .zero,
            .server_reservation = budget.reserveNewSession(4).?,
            .worker_buffer_charge = 0,
        };
        const original = pending.?;
        const now: std.Io.Timestamp = .fromNanoseconds(10 + index);
        try admission.enqueue(&pending, now);
        try testing.expectEqual(null, pending);
        var expected = original;
        expected.enqueued_at_ns = now;
        expected.worker_buffer_charge = 4;
        try testing.expectEqualDeep(expected, slots[1 - index]);
        const view = admission.snapshot();
        try testing.expectEqual(index + 1, view.queued);
        try testing.expectEqual(index + 1, view.owned);
        try testing.expectEqual((index + 1) * 4, view.reserved_buffer_bytes);
        try testing.expectEqual(0, view.initializing);
        try testing.expectEqual(std.Io.Timestamp.fromNanoseconds(10), view.oldest_enqueued_at_ns.?);
    }

    var rejected: ?PendingSession = .{
        .id = 3,
        .stream = TestNetwork.stream(3),
        .enqueued_at_ns = .zero,
        .server_reservation = budget.reserveNewSession(4).?,
        .worker_buffer_charge = 0,
    };
    const original = rejected;
    const before = admission.snapshot();
    try testing.expectError(error.IncomingQueueFull, admission.enqueue(&rejected, .fromNanoseconds(12)));
    try testing.expectEqualDeep(original, rejected);
    try testing.expectEqualDeep(before, admission.snapshot());
    try rejected.?.server_reservation.release();

    var first = admission.takeForSetup().?;
    var second = admission.takeForClose().?;
    try testing.expectEqual(1, first.id);
    try testing.expectEqual(2, second.id);
    try first.server_reservation.release();
    try second.server_reservation.release();
}

test "recordConnectionClosed returns connection and buffer capacity without changing setup state" {
    const testing = std.testing;
    var slots: [1]PendingSession = undefined;
    var admission: Admission = .{
        ._allocator = testing.allocator,
        ._lock = Lock.init(testing.io),
        ._limits = .{ .queue_limit = 1, .connection_limit = 3, .unfinished_setup_limit = 2, .buffer_limit_bytes = 8, .initial_buffer_bytes = 3 },
        ._lifecycle = .running,
        ._pending = &slots,
        ._owned = 3,
        ._initializing = 1,
        ._reserved_buffer_bytes = 8,
    };
    var expected = admission.snapshot();
    try testing.expectEqual(error.WorkerConnectionLimit, CapacityCalculator.checkHardLimits(expected).?);

    try admission.recordConnectionClosed(3);
    expected.owned = 2;
    expected.reserved_buffer_bytes = 5;
    try testing.expectEqualDeep(expected, admission.snapshot());
    try testing.expectEqual(null, CapacityCalculator.checkHardLimits(admission.snapshot()));

    try admission.recordConnectionClosed(0);
    expected.owned = 1;
    try testing.expectEqualDeep(expected, admission.snapshot());

    admission.releaseSetupSlot();
    try admission.recordConnectionClosed(5);
    expected.initializing = 0;
    expected.owned = 0;
    expected.reserved_buffer_bytes = 0;
    try testing.expectEqualDeep(expected, admission.snapshot());
}

test "recordConnectionClosed rejects invalid releases without changing accounting" {
    const testing = std.testing;
    var slots: [1]PendingSession = undefined;
    var admission: Admission = .{
        ._allocator = testing.allocator,
        ._lock = Lock.init(testing.io),
        ._limits = .{ .queue_limit = 1, .connection_limit = 1, .unfinished_setup_limit = 1, .buffer_limit_bytes = 5, .initial_buffer_bytes = 5 },
        ._lifecycle = .stopping,
        ._pending = &slots,
        ._owned = 1,
        ._reserved_buffer_bytes = 5,
    };
    const before = admission.snapshot();
    try testing.expectError(error.InvalidOwnedRelease, admission.recordConnectionClosed(6));
    try testing.expectEqualDeep(before, admission.snapshot());
    try testing.expectError(error.InvalidOwnedRelease, admission.recordConnectionClosed(std.math.maxInt(usize)));
    try testing.expectEqualDeep(before, admission.snapshot());

    try admission.recordConnectionClosed(5);
    const empty = admission.snapshot();
    try testing.expectError(error.InvalidOwnedRelease, admission.recordConnectionClosed(0));
    try testing.expectError(error.InvalidOwnedRelease, admission.recordConnectionClosed(1));
    try testing.expectEqualDeep(empty, admission.snapshot());
}
