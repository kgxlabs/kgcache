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
    return self.snapshotLocked();
}

fn snapshotLocked(self: *const Admission) CapacityCalculator.AdmissionView {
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

    if (CapacityCalculator.checkHardLimits(self.snapshotLocked())) |err| return err;

    self.commitEnqueue(entry, now_ns);
    pending.* = null;
}

// No allocation or callback. Commit the entry and resource counts together.
fn commitEnqueue(self: *Admission, entry: PendingSession, now_ns: std.Io.Timestamp) void {
    _ = .{ self, entry, now_ns };
    @panic("Admission.commitEnqueue is not implemented");
}

// Queue removal and initializing increment must happen in the same transaction.
pub fn takeForSetup(self: *Admission) ?PendingSession {
    _ = self;
    @panic("Admission.takeForSetup is not implemented");
}

pub fn releaseSetupSlot(self: *Admission) void {
    var tx = self._lock.beginUncancelable();
    defer tx.end();

    std.debug.assert(self._initializing > 0);
    self._initializing -= 1;
}

// Shutdown removal does not start setup or increase initializing.
pub fn takeForClose(self: *Admission) ?PendingSession {
    _ = self;
    @panic("Admission.takeForClose is not implemented");
}

pub fn releaseOwned(self: *Admission, buffer_bytes: usize) void {
    _ = .{ self, buffer_bytes };
    @panic("Admission.releaseOwned is not implemented");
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

// Return false if stop or failure won before startup completed.
pub fn markRunning(self: *Admission) bool {
    _ = self;
    @panic("Admission.markRunning is not implemented");
}

pub fn requestStop(self: *Admission) void {
    var tx = self._lock.beginUncancelable();
    defer tx.end();

    switch (self._lifecycle) {
        .not_started, .running => self._lifecycle = .stopping,
        .stopping, .failed, .closed => {},
    }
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
