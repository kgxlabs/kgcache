const std = @import("std");
const Lock = @import("../lock.zig");

const ServerBudget = @This();

pub const Limits = struct {
    max_connections: usize,
    max_buffer_bytes: usize,

    pub fn validate(self: Limits) error{InvalidServerBudgetLimits}!void {
        if (self.max_connections == 0 or self.max_buffer_bytes == 0) return error.InvalidServerBudgetLimits;
    }
};

_lock: Lock,
_limits: Limits,
_connections_used: usize = 0,
_buffer_bytes_used: usize = 0,

// The caller must validate limits before initialization.
pub fn init(io: std.Io, limits: Limits) ServerBudget {
    return .{ ._lock = Lock.init(io), ._limits = limits };
}

pub const RefusalReason = enum { max_clients, buffer_limit };

pub const ReserveOutcome = union(enum) {
    reserved: Reservation,
    refused: RefusalReason,
};

pub fn reserveNewSession(self: *ServerBudget, initial_buffer_bytes: usize) ReserveOutcome {
    var tx = self._lock.beginUncancelable();
    defer tx.end();

    if (self._connections_used >= self._limits.max_connections) return .{ .refused = .max_clients };
    if (initial_buffer_bytes > self._limits.max_buffer_bytes - self._buffer_bytes_used) return .{ .refused = .buffer_limit };

    self._connections_used += 1;
    self._buffer_bytes_used += initial_buffer_bytes;
    return .{ .reserved = .{ .budget = self, .buffer_bytes = initial_buffer_bytes } };
}

// Move with the connection. Do not use copies as independent reservations.
// The budget must outlive every outstanding token.
pub const Reservation = struct {
    budget: *ServerBudget,
    buffer_bytes: usize,

    pub fn tryReserveBuffer(self: *Reservation, bytes: usize) bool {
        var tx = self.budget._lock.beginUncancelable();
        defer tx.end();

        if (bytes > self.budget._limits.max_buffer_bytes - self.budget._buffer_bytes_used) return false;

        self.budget._buffer_bytes_used += bytes;
        self.buffer_bytes += bytes;
        return true;
    }

    pub fn releaseBuffer(self: *Reservation, bytes: usize) error{InvalidBufferRelease}!void {
        var tx = self.budget._lock.beginUncancelable();
        defer tx.end();

        if (bytes > self.buffer_bytes or self.buffer_bytes > self.budget._buffer_bytes_used) return error.InvalidBufferRelease;
        self.budget._buffer_bytes_used -= bytes;
        self.buffer_bytes -= bytes;
    }

    // Return the connection slot and remaining allowance exactly once.
    pub fn release(self: *Reservation) error{InvalidReservationRelease}!void {
        var tx = self.budget._lock.beginUncancelable();
        defer tx.end();

        if (self.budget._connections_used == 0 or self.buffer_bytes > self.budget._buffer_bytes_used) return error.InvalidReservationRelease;
        self.budget._connections_used -= 1;
        self.budget._buffer_bytes_used -= self.buffer_bytes;
        self.* = undefined;
    }
};

test "server budget limits must be positive" {
    const testing = std.testing;
    for ([_]Limits{
        .{ .max_connections = 0, .max_buffer_bytes = 0 },
        .{ .max_connections = 0, .max_buffer_bytes = 1 },
        .{ .max_connections = 1, .max_buffer_bytes = 0 },
    }) |limits| {
        try testing.expectError(error.InvalidServerBudgetLimits, limits.validate());
    }
    try (Limits{ .max_connections = 1, .max_buffer_bytes = 1 }).validate();
    try (Limits{ .max_connections = std.math.maxInt(usize), .max_buffer_bytes = std.math.maxInt(usize) }).validate();
}

test "server budget refuses sessions atomically and reuses released capacity" {
    const testing = std.testing;
    var budget = ServerBudget.init(testing.io, .{ .max_connections = 2, .max_buffer_bytes = 10 });
    var first = budget.reserveNewSession(6).reserved;
    try testing.expectEqual(ReserveOutcome{ .refused = .buffer_limit }, budget.reserveNewSession(5));
    var second = budget.reserveNewSession(4).reserved;
    try testing.expectEqual(ReserveOutcome{ .refused = .max_clients }, budget.reserveNewSession(0));
    try testing.expectEqual(ReserveOutcome{ .refused = .max_clients }, budget.reserveNewSession(1));
    try testing.expect(!first.tryReserveBuffer(1));
    try testing.expectEqual(6, first.buffer_bytes);

    try first.releaseBuffer(2);
    try testing.expect(second.tryReserveBuffer(2));
    try testing.expectEqual(6, second.buffer_bytes);
    try first.release();
    var replacement = budget.reserveNewSession(4).reserved;
    try testing.expect(!replacement.tryReserveBuffer(1));
    try second.release();
    try replacement.release();

    var full = budget.reserveNewSession(10).reserved;
    var empty = budget.reserveNewSession(0).reserved;
    try testing.expect(empty.tryReserveBuffer(0));
    try empty.releaseBuffer(0);
    try full.releaseBuffer(10);
    try testing.expect(empty.tryReserveBuffer(10));
    try full.release();
    try empty.release();
    try testing.expectEqual(0, budget._connections_used);
    try testing.expectEqual(0, budget._buffer_bytes_used);
}

test "server budget checks buffer requests without overflow" {
    const testing = std.testing;
    const maximum = std.math.maxInt(usize);
    var budget = ServerBudget.init(testing.io, .{ .max_connections = 2, .max_buffer_bytes = maximum });
    var first = budget.reserveNewSession(1).reserved;
    try testing.expectEqual(ReserveOutcome{ .refused = .buffer_limit }, budget.reserveNewSession(maximum));
    try testing.expect(!first.tryReserveBuffer(maximum));
    try testing.expect(first.tryReserveBuffer(maximum - 1));
    try testing.expectEqual(maximum, first.buffer_bytes);
    try testing.expect(!first.tryReserveBuffer(1));
    try first.release();
    var full = budget.reserveNewSession(maximum).reserved;
    try full.release();
    try testing.expectEqual(0, budget._buffer_bytes_used);
}

test "invalid budget releases leave accounting unchanged" {
    const testing = std.testing;
    var budget = ServerBudget.init(testing.io, .{ .max_connections = 1, .max_buffer_bytes = 10 });
    var reservation = budget.reserveNewSession(5).reserved;
    try testing.expectError(error.InvalidBufferRelease, reservation.releaseBuffer(6));
    try testing.expectEqual(5, reservation.buffer_bytes);
    try testing.expectEqual(5, budget._buffer_bytes_used);
    try testing.expectEqual(1, budget._connections_used);

    // Simulate inconsistent accounting to check both release guards.
    budget._buffer_bytes_used = 4;
    try testing.expectError(error.InvalidBufferRelease, reservation.releaseBuffer(1));
    try testing.expectError(error.InvalidReservationRelease, reservation.release());
    try testing.expectEqual(5, reservation.buffer_bytes);
    try testing.expectEqual(4, budget._buffer_bytes_used);
    try testing.expectEqual(1, budget._connections_used);

    budget._buffer_bytes_used = 5;
    budget._connections_used = 0;
    try testing.expectError(error.InvalidReservationRelease, reservation.release());
    try testing.expectEqual(5, reservation.buffer_bytes);
    try testing.expectEqual(5, budget._buffer_bytes_used);
    try testing.expectEqual(0, budget._connections_used);
    budget._connections_used = 1;
    try reservation.release();
}
