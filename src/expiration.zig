const std = @import("std");
const storage = @import("storage.zig");
const persistence = @import("persistence.zig");
const time = @import("time.zig");
const Config = @import("config.zig");

// Visits every db once per round, starting from `start` (which rotates every
// round so a chronically-busy db can't perpetually starve the others), under
// a single time budget shared across the whole round rather than a budget per db.
// Once the round's budget is spent, the round bails out immediately
// wherever it is; whatever wasn't reached gets first priority next round via
// rotation. Returns the `start` to use for the next round.
pub fn runRound(
    io: std.Io,
    allocator: std.mem.Allocator,
    data_storages: []const storage.Interface,
    start: usize,
    config: Config,
) !usize {
    const budget_ms = config.active_expire_budget_ms;
    const batch_size = config.active_expire_batch_size;
    const threshold = config.active_expire_threshold_percent;

    const round_start_ms = time.nowMs(io);

    round: for (0..data_storages.len) |offset| {
        const db_storage = data_storages[(start + offset) % data_storages.len];

        {
            var tx = try db_storage.beginAll();
            defer tx.end();

            if (try db_storage.getExpirableCount(&tx) == 0) {
                continue :round;
            }
        }

        // batch starts
        batch: while (true) {
            var expired_count: i8 = 0;

            for (0..@intCast(batch_size)) |_| {
                const is_removed = try expireRandom(allocator, db_storage);
                if (is_removed) {
                    expired_count += 1;
                }

                // bail the whole round if it took more than the shared budget
                if (time.nowMs(io) - round_start_ms >= budget_ms) {
                    break :round;
                }
            }

            // When batch size is reached, >= 25% expired => immediately start next batch on this db.
            const expired_percentage = @divTrunc(@as(i32, expired_count) * 100, batch_size);
            if (expired_percentage >= threshold) {
                continue :batch;
            }

            break :batch;
        }
    }

    return (start + 1) % data_storages.len;
}

// NOTE: We are releasing lock on when err and when the transaction succeeded so that we dont starve the main threads
fn expireRandom(allocator: std.mem.Allocator, data_storage: storage.Interface) !bool {
    var tx = try data_storage.beginAll();
    errdefer tx.end();

    const removed_key = try data_storage.tryExpireRandom(&tx);
    tx.end();

    if (removed_key) |key| {
        allocator.free(key);
        return true;
    }

    return false;
}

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

    const next_start = try runRound(testing.io, testing.allocator, &data_storages, 0, Config.default());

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
    try testing.expectEqual(1, next_start);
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
    _ = try runRound(testing.io, testing.allocator, &data_storages, 0, config);

    var tx = try data_storages[0].beginAll();
    defer tx.end();
    try testing.expectEqual(0, try data_storages[0].getExpirableCount(&tx));
}
