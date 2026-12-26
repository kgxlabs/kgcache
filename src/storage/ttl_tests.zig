const std = @import("std");
const storage_module = @import("../storage.zig");
const Storage = storage_module.Interface;
const testing = std.testing;

test "storage backends preserve the canonical key and agree on TTL changes" {
    var default = storage_module.DefaultStorage.init(testing.io, testing.allocator);
    defer default.storage().deinit();
    try checkTtlChanges(default.storage());

    for ([_]usize{ 1, 3 }) |shard_count| {
        var map = try storage_module.ConcurrentStorage.init(testing.io, testing.allocator, shard_count);
        defer map.storage().deinit();
        try checkTtlChanges(map.storage());
    }
}

fn checkTtlChanges(storage: Storage) !void {
    var caller_key = [_]u8{ 'a', 0, 'b' };
    const key = "a\x00b";
    const future = std.math.maxInt(i64);
    {
        var tx = try storage.begin(&caller_key);
        defer tx.end();
        _ = try storage.put(&tx, &caller_key, .{ .string = "one" }, .{ .expires_at = future });
    }

    caller_key[0] = 'x';
    var tx = try storage.beginAll();
    defer tx.end();
    const original = (try storage.getExp(&tx, key)).?;
    try testing.expectEqualSlices(u8, key, original.key);

    _ = try storage.put(&tx, key, .{ .string = "two" }, .{ .keepttl = true, .expires_at = null });
    try testing.expectEqualStrings("two", (try storage.get(&tx, key)).?.value.string);
    const kept = (try storage.getExp(&tx, key)).?;
    try testing.expectEqual(future, kept.expires_at);
    try testing.expectEqual(original.key.ptr, kept.key.ptr);

    _ = try storage.put(&tx, key, .{ .string = "three" }, .{ .expires_at = null });
    try testing.expect(try storage.getExp(&tx, key) == null);
    try testing.expectError(error.NoExpiration, storage.setExp(&tx, key, null));
    const added = try storage.setExp(&tx, key, future - 1);
    try testing.expectEqual(original.key.ptr, added.key.ptr);
    _ = try storage.setExp(&tx, key, future);
    try testing.expectEqual(future, (try storage.getExp(&tx, key)).?.expires_at);
    try storage.clearExp(&tx, key);
    try testing.expect(try storage.getExp(&tx, key) == null);
    _ = try storage.setExp(&tx, key, future);
    try testing.expectEqual(future, (try storage.setExp(&tx, key, null)).expires_at);
    _ = try storage.setExp(&tx, key, 0);
    try testing.expect(try storage.get(&tx, key) == null);
    try testing.expectError(error.KeyNotFound, storage.setExp(&tx, key, future));
    try storage.clearExp(&tx, key);

    try testing.expect(try storage.sampleExpirableKey(&tx) == null);
    _ = try storage.put(&tx, key, .{ .string = "live" }, .{ .expires_at = future });
    const sampled = (try storage.sampleExpirableKey(&tx)).?;
    defer testing.allocator.free(sampled);
    try testing.expect(try storage.tryExpireRandom(&tx) == null);
    _ = try storage.put(&tx, key, .{ .string = "expired" }, .{ .expires_at = 0 });
    const removed = (try storage.tryExpireRandom(&tx)).?;
    defer testing.allocator.free(removed);
    try testing.expectEqualStrings(key, sampled);
    try testing.expectEqualStrings(key, removed);
    try testing.expect(try storage.get(&tx, key) == null);
    try testing.expectEqual(0, try storage.getExpirableCount(&tx));
}

test "failed puts preserve the stored value and TTL membership" {
    for ([_]bool{ false, true }) |overwrite| {
        try testing.checkAllAllocationFailures(testing.allocator, putWithAllocationFailure, .{overwrite});
    }
}

fn putWithAllocationFailure(allocator: std.mem.Allocator, overwrite: bool) !void {
    var default = storage_module.DefaultStorage.init(testing.io, allocator);
    defer default.storage().deinit();
    try checkFailedPut(default.storage(), overwrite);

    var map = try storage_module.ConcurrentStorage.init(testing.io, allocator, 1);
    defer map.storage().deinit();
    try checkFailedPut(map.storage(), overwrite);
}

fn checkFailedPut(storage: Storage, overwrite: bool) !void {
    var all = try storage.beginAll();
    defer all.end();

    const deadline = std.math.maxInt(i64);
    const count: usize = if (overwrite) 1 else 32;
    for (0..count) |i| {
        const key = [1]u8{@intCast(i)};
        if (overwrite) {
            _ = try storage.put(&all, &key, .{ .string = "old" }, .{ .expires_at = null });
        }

        _ = storage.put(&all, &key, .{ .string = &key }, .{ .expires_at = deadline }) catch |err| {
            try testing.expectEqual(i + @intFromBool(overwrite), try storage.size(&all));
            try testing.expectEqual(i, try storage.getExpirableCount(&all));
            try testing.expect(try storage.getExp(&all, &key) == null);
            if (overwrite) {
                try testing.expectEqualStrings("old", (try storage.get(&all, &key)).?.value.string);
            } else {
                try testing.expect(try storage.get(&all, &key) == null);
            }

            for (0..i) |j| {
                const previous = [1]u8{@intCast(j)};
                const exp = (try storage.getExp(&all, &previous)).?;
                try testing.expectEqualStrings(&previous, exp.key);
                try testing.expectEqual(deadline, exp.expires_at);
                try testing.expectEqualStrings(&previous, (try storage.get(&all, &previous)).?.value.string);
            }
            return err;
        };
        try testing.expectEqualStrings(&key, (try storage.get(&all, &key)).?.value.string);
    }

    try testing.expectEqual(count, try storage.getExpirableCount(&all));
}
