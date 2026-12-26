const std = @import("std");
const storage = @import("storage.zig");
const time = @import("time.zig");
const Config = @import("config.zig");

pub const Cursor = struct {
    database: usize = 0,
    shard: usize = 0,

    fn advance(self: *Cursor, databases: []const storage.Interface) void {
        self.shard += 1;
        if (self.shard == databases[self.database].shard_count) {
            self.shard = 0;
            self.database = (self.database + 1) % databases.len;
        }
    }
};

pub fn runRound(
    io: std.Io,
    allocator: std.mem.Allocator,
    databases: []const storage.Interface,
    cursor: *Cursor,
    config: Config,
) !void {
    if (databases.len == 0) return;

    const start = cursor.*;
    const deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(config.active_expire_budget_ms));
    while (std.Io.Clock.awake.now(io).nanoseconds < deadline.nanoseconds) {
        const db = databases[cursor.database];
        const shard = cursor.shard;
        cursor.advance(databases);
        try expireShard(io, allocator, db, shard, deadline, config);

        if (std.meta.eql(cursor.*, start)) return;
    }
}

fn expireShard(
    io: std.Io,
    allocator: std.mem.Allocator,
    db: storage.Interface,
    shard: usize,
    deadline: std.Io.Timestamp,
    config: Config,
) !void {
    {
        var tx = try db.beginShard(shard);
        defer tx.end();

        if (try db.getExpirableCount(&tx) == 0) return;
    }

    const batch_size: usize = @intCast(config.active_expire_batch_size);
    while (true) {
        var expired: usize = 0;
        for (0..batch_size) |_| {
            if (std.Io.Clock.awake.now(io).nanoseconds >= deadline.nanoseconds) return;

            const removed = blk: {
                var tx = try db.beginShard(shard);
                defer tx.end();
                break :blk try db.tryExpireRandom(&tx);
            };

            if (removed) |key| {
                allocator.free(key);
                expired += 1;
            }
        }

        // Keep sampling this shard only if enough attempts removed expired keys.
        // This Redis's probablistic system design
        if (expired * 100 < batch_size * @as(usize, @intCast(config.active_expire_threshold_percent))) return;
    }
}

const TestClock = struct {
    ms: i64 = 0,
    step_ms: i64 = 0,
    vtable: std.Io.VTable = undefined,

    fn io(self: *TestClock) std.Io {
        self.vtable = std.testing.io.vtable.*;
        self.vtable.now = now;
        return .{ .userdata = self, .vtable = &self.vtable };
    }

    fn now(ctx: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        const self: *TestClock = @ptrCast(@alignCast(ctx));
        std.debug.assert(clock == .awake);
        defer self.ms += self.step_ms;
        return .{ .nanoseconds = @as(i96, self.ms) * std.time.ns_per_ms };
    }
};

test "runRound visits every db in a round, not just the first" {
    const testing = std.testing;

    var backend_zero = storage.DefaultStorage.init(testing.io, testing.allocator);
    defer backend_zero.storage().deinit();
    var backend_one = storage.DefaultStorage.init(testing.io, testing.allocator);
    defer backend_one.storage().deinit();

    const data_storages = [_]storage.Interface{ backend_zero.storage(), backend_one.storage() };

    {
        var tx = try data_storages[0].begin("expiring-zero");
        defer tx.end();
        _ = try data_storages[0].put(&tx, "expiring-zero", .{ .string = "value" }, .{
            .expires_at = time.nowMs(testing.io) - 1,
        });
    }
    {
        var tx = try data_storages[1].begin("expiring-one");
        defer tx.end();
        _ = try data_storages[1].put(&tx, "expiring-one", .{ .string = "value" }, .{
            .expires_at = time.nowMs(testing.io) - 1,
        });
    }

    var cursor: Cursor = .{};
    var clock: TestClock = .{};
    try runRound(clock.io(), testing.allocator, &data_storages, &cursor, Config.default());

    {
        var tx = try data_storages[0].beginAll();
        defer tx.end();
        try testing.expectEqual(0, try data_storages[0].getExpirableCount(&tx));
    }
    {
        var tx = try data_storages[1].beginAll();
        defer tx.end();
        try testing.expectEqual(0, try data_storages[1].getExpirableCount(&tx));
    }
    try testing.expectEqual(Cursor{}, cursor);
}

test "runRound expires multiple keys with the largest configured batch" {
    const testing = std.testing;

    var backend = storage.DefaultStorage.init(testing.io, testing.allocator);
    defer backend.storage().deinit();
    const data_storages = [_]storage.Interface{backend.storage()};

    {
        var tx = try data_storages[0].beginAll();
        defer tx.end();
        for ([_][]const u8{ "first", "second" }) |key| {
            _ = try data_storages[0].put(&tx, key, .{ .string = "value" }, .{
                .expires_at = time.nowMs(testing.io) - 1,
            });
        }
    }

    const config: Config = .{ .active_expire_batch_size = 127 };
    var cursor: Cursor = .{};
    var clock: TestClock = .{};
    try runRound(clock.io(), testing.allocator, &data_storages, &cursor, config);

    var tx = try data_storages[0].beginAll();
    defer tx.end();
    try testing.expectEqual(0, try data_storages[0].getExpirableCount(&tx));
}

test "cleanup resumes at the next shard after the shared budget expires" {
    const testing = std.testing;
    var clock: TestClock = .{ .step_ms = 1 };
    const budget_io = clock.io();

    var first = try storage.ConcurrentStorage.init(testing.io, testing.allocator, 1);
    defer first.storage().deinit();
    var second = try storage.ConcurrentStorage.init(testing.io, testing.allocator, 2);
    defer second.storage().deinit();
    const databases = [_]storage.Interface{ first.storage(), second.storage() };
    const db = databases[1];

    {
        var tx = try db.beginAll();
        defer tx.end();
        var populated = [_]bool{ false, false };
        for (0..256) |i| {
            const key = [_]u8{@intCast(i)};
            const shard = db.shardIndex(&key);
            if (populated[shard]) continue;
            _ = try db.put(&tx, &key, .{ .string = "" }, .{ .expires_at = 0 });
            populated[shard] = true;
        }

        try testing.expectEqual(2, try db.getExpirableCount(&tx));
    }

    var cursor: Cursor = .{};
    var config: Config = .{ .active_expire_budget_ms = 4, .active_expire_batch_size = 1 };
    try runRound(budget_io, testing.allocator, &databases, &cursor, config);
    try testing.expectEqual(Cursor{ .database = 1, .shard = 1 }, cursor);
    {
        var tx = try db.beginShard(0);
        defer tx.end();
        try testing.expectEqual(0, try db.getExpirableCount(&tx));
    }

    config.active_expire_budget_ms = 3;
    try runRound(budget_io, testing.allocator, &databases, &cursor, config);
    try testing.expectEqual(Cursor{}, cursor);
    {
        var tx = try db.beginAll();
        defer tx.end();
        try testing.expectEqual(0, try db.getExpirableCount(&tx));
    }

    config.active_expire_budget_ms = 2;
    try runRound(budget_io, testing.allocator, &databases, &cursor, config);
    try testing.expectEqual(Cursor{ .database = 1 }, cursor);
    config.active_expire_budget_ms = 127;
    try runRound(budget_io, testing.allocator, &databases, &cursor, config);
    try testing.expectEqual(Cursor{ .database = 1 }, cursor);
}
