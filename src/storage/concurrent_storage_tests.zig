const std = @import("std");
const storage_module = @import("../storage.zig");
const object = @import("../object.zig");
const time = @import("../time.zig");
const testing = std.testing;
const ConcurrentStorage = storage_module.ConcurrentStorage;
const Storage = storage_module.Interface;

test "concurrent storage keeps the canonical key across overwrites and TTL changes" {
    for ([_]usize{ 1, 3 }) |shard_count| {
        var map = try ConcurrentStorage.init(testing.io, testing.allocator, shard_count);
        const storage = map.storage();
        defer storage.deinit();

        var caller_key = [_]u8{ 'a', 0, 'b' };
        const key = "a\x00b";
        const future = std.math.maxInt(i64);
        {
            var tx = try storage.begin(&caller_key);
            defer tx.end();
            _ = try storage.put(&tx, &caller_key, .{ .string = "one" }, .{ .expires_at = future });
        }

        caller_key[0] = 'x';
        var tx = try storage.begin(key);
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
        _ = try storage.setExp(&tx, key, future);
        try storage.clearExp(&tx, key);
        try testing.expect(try storage.getExp(&tx, key) == null);
        _ = try storage.setExp(&tx, key, future);
        try testing.expectEqual(future, (try storage.setExp(&tx, key, null)).expires_at);
        _ = try storage.setExp(&tx, key, 0);
        try testing.expect(try storage.get(&tx, key) == null);
        try testing.expectError(error.KeyNotFound, storage.setExp(&tx, key, future));
    }
}

test "shard maintenance and snapshots see the right expiration records" {
    var map = try ConcurrentStorage.init(testing.io, testing.allocator, 4);
    const storage = map.storage();
    defer storage.deinit();
    try testing.expectError(error.InvalidShard, storage.beginShard(4));

    const keys = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" };
    var counts = [_]usize{0} ** 4;
    for (keys) |key| {
        var tx = try storage.begin(key);
        defer tx.end();
        _ = try storage.put(&tx, key, .{ .string = key }, .{ .expires_at = 0 });
        counts[storage.shardIndex(key)] += 1;
    }

    {
        var tx = try storage.beginAll();
        defer tx.end();
        _ = try storage.put(&tx, "live", .{ .string = "value" }, .{ .expires_at = null });
        try testing.expectEqual(keys.len + 1, try storage.size(&tx));
        const sampled = (try storage.sampleExpirableKey(&tx)).?;
        defer testing.allocator.free(sampled);
        try testing.expect(try storage.getExp(&tx, sampled) != null);

        const Visit = struct {
            fn check(ctx: *anyopaque, key: []const u8, value: object.Object, deadline: ?time.UnixMs) !void {
                const count: *usize = @ptrCast(@alignCast(ctx));
                try testing.expectEqualStrings("live", key);
                try testing.expectEqualStrings("value", value.string);
                try testing.expect(deadline == null);
                count.* += 1;
            }
        };

        var visited: usize = 0;
        try storage.forEach(&tx, &visited, Visit.check);
        try testing.expectEqual(1, visited);
    }

    for (counts, 0..) |count, index| {
        var tx = try storage.beginShard(index);
        defer tx.end();
        try testing.expectEqual(count, try storage.getExpirableCount(&tx));
        for (0..count) |_| {
            const removed = (try storage.tryExpireRandom(&tx)).?;
            defer testing.allocator.free(removed);
            try testing.expect(try storage.get(&tx, removed) == null);
        }

        try testing.expect(try storage.tryExpireRandom(&tx) == null);
    }

    var all = try storage.beginAll();
    defer all.end();
    try testing.expectEqual(1, try storage.size(&all));
    try testing.expectEqual(0, try storage.getExpirableCount(&all));
}

test "canceling ordered database and shard acquisition releases the acquired prefix" {
    var vtable = testing.io.vtable.*;
    vtable.futexWait = cancelWait;
    const io: std.Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    try testing.expectError(error.InvalidShardCount, ConcurrentStorage.init(io, testing.allocator, 0));
    try testing.expectError(error.InvalidShardCount, ConcurrentStorage.init(io, testing.allocator, std.math.maxInt(usize)));
    var first = try ConcurrentStorage.init(io, testing.allocator, 2);
    var second = try ConcurrentStorage.init(io, testing.allocator, 3);
    const dbs = [_]Storage{ first.storage(), second.storage() };
    defer dbs[0].deinit();
    defer dbs[1].deinit();

    {
        var busy = try dbs[1].beginShard(2);
        defer busy.end();
        try testing.expectError(error.Canceled, Storage.beginAllDatabases(testing.allocator, &dbs));
        try testing.expectError(error.Canceled, dbs[1].beginShards(&.{ 2, 0, 2 }));
        var prefix = try dbs[1].beginShard(0);
        defer prefix.end();

        var earlier = try dbs[0].beginAll();
        defer earlier.end();
        var free = try dbs[1].beginShard(1);
        defer free.end();
        try testing.expectError(error.TransactionMismatch, dbs[1].vtable.getExpirableCount(dbs[1].ptr, &earlier._lock_tx));
    }

    {
        var key_tx = try dbs[1].begin("key");
        defer key_tx.end();
        const other_shard = (dbs[1].shardIndex("key") + 1) % dbs[1].shard_count;
        var other = try dbs[1].beginShard(other_shard);
        defer other.end();
        try testing.expectError(error.TransactionMismatch, dbs[1].vtable.get(dbs[1].ptr, &other._lock_tx, "key"));
    }

    const all = try Storage.beginAllDatabases(testing.allocator, &dbs);
    Storage.endAllDatabases(testing.allocator, all);
}

test "shard storage preserves values and TTL membership on allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, putWithAllocationFailure, .{false});
    try testing.checkAllAllocationFailures(testing.allocator, putWithAllocationFailure, .{true});
}

fn putWithAllocationFailure(allocator: std.mem.Allocator, overwrite: bool) !void {
    var map = try ConcurrentStorage.init(testing.io, allocator, 1);
    const storage = map.storage();
    defer storage.deinit();
    var all = try storage.beginAll();
    defer all.end();

    if (overwrite) {
        _ = try storage.put(&all, "key", .{ .string = "old" }, .{ .expires_at = null });
    }

    _ = storage.put(&all, "key", .{ .string = "new" }, .{ .expires_at = std.math.maxInt(i64) }) catch |err| {
        try testing.expectEqual(@intFromBool(overwrite), try storage.size(&all));
        try testing.expectEqual(0, try storage.getExpirableCount(&all));
        if (overwrite) {
            try testing.expectEqualStrings("old", (try storage.get(&all, "key")).?.value.string);
        }

        return err;
    };

    try testing.expectEqualStrings("new", (try storage.get(&all, "key")).?.value.string);
    try testing.expectEqual(1, try storage.getExpirableCount(&all));
}

fn cancelWait(_: ?*anyopaque, _: *const u32, _: u32, _: std.Io.Timeout) std.Io.Cancelable!void {
    return error.Canceled;
}

fn keyForShard(storage: Storage, shard: usize) ![1]u8 {
    for (0..256) |i| {
        const key = [1]u8{@intCast(i)};
        if (storage.shardIndex(&key) == shard) return key;
    }

    return error.TestUnexpectedResult;
}

test "a sparse transaction owns its sorted IDs and leaves other shards available" {
    var vtable = testing.io.vtable.*;
    vtable.futexWait = cancelWait;
    const io: std.Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };

    var map = try ConcurrentStorage.init(io, testing.allocator, 4);
    const storage = map.storage();
    defer storage.deinit();

    var requested = [_]usize{ 3, 1, 3 };
    var tx = try storage.beginShards(&requested);
    defer tx.end();
    try testing.expectEqualSlices(usize, &.{ 3, 1, 3 }, &requested);
    @memset(&requested, 0);
    try testing.expectEqual(2, tx._lock_tx.held_count);
    try testing.expectEqual(1, tx._lock_tx.shardAt(0));
    try testing.expectEqual(3, tx._lock_tx.shardAt(1));

    try testing.expectError(error.Canceled, storage.beginShard(1));
    try testing.expectError(error.Canceled, storage.beginShard(3));
    var other = try storage.beginShard(2);
    defer other.end();

    const key1 = try keyForShard(storage, 1);
    const key2 = try keyForShard(storage, 2);
    const key3 = try keyForShard(storage, 3);
    _ = try storage.put(&other, &key2, .{ .string = "outside" }, .{ .expires_at = 0 });
    try testing.expectError(error.TransactionMismatch, storage.get(&tx, &key2));
    try testing.expectError(error.TransactionMismatch, storage.put(&tx, &key2, .{ .string = "wrong" }, .{ .expires_at = null }));
    try testing.expectError(error.TransactionMismatch, storage.remove(&tx, &key2));
    try testing.expectError(error.TransactionMismatch, storage.vtable.size(storage.ptr, &tx._lock_tx));

    for ([_][1]u8{ key1, key3 }) |key| {
        _ = try storage.put(&tx, &key, .{ .string = "inside" }, .{ .expires_at = null });
        try testing.expectEqualStrings("inside", (try storage.get(&tx, &key)).?.value.string);
        try storage.remove(&tx, &key);
        try testing.expect(try storage.get(&tx, &key) == null);
        _ = try storage.put(&tx, &key, .{ .string = "expired" }, .{ .expires_at = 0 });
    }

    try testing.expectEqual(2, try storage.getExpirableCount(&tx));
    for (0..2) |_| {
        const removed = (try storage.tryExpireRandom(&tx)).?;
        defer testing.allocator.free(removed);
        try testing.expect(std.mem.eql(u8, removed, &key1) or std.mem.eql(u8, removed, &key3));
    }

    try testing.expect(try storage.tryExpireRandom(&tx) == null);
    try testing.expectEqual(1, try storage.getExpirableCount(&other));
}

test "invalid subsets and allocation failure leave the shard locks available" {
    var vtable = testing.io.vtable.*;
    vtable.futexWait = cancelWait;
    const io: std.Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };

    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var map = try ConcurrentStorage.init(io, failing.allocator(), 4);
    const storage = map.storage();
    defer storage.deinit();
    failing.fail_index = failing.alloc_index;

    {
        var busy = try storage.beginShard(1);
        defer busy.end();
        try testing.expectError(error.EmptyShardSet, storage.beginShards(&.{}));
        try testing.expectError(error.InvalidShard, storage.beginShards(&.{ 1, 4 }));
        try testing.expectError(error.OutOfMemory, storage.beginShards(&.{ 1, 3 }));
    }

    {
        var key = try storage.begin("key");
        defer key.end();
    }

    {
        var duplicates = try storage.beginShards(&.{ 3, 3 });
        defer duplicates.end();
    }

    var all = try storage.beginAll();
    defer all.end();
    try testing.expectEqual(0, try storage.size(&all));
}

test "default storage supports shard zero and rejects other shard IDs" {
    var backend = storage_module.DefaultStorage.init(testing.io, testing.allocator);
    const storage = backend.storage();
    defer storage.deinit();

    try testing.expectError(error.InvalidShard, storage.beginShards(&.{ 0, 1 }));
    var tx = try storage.beginShards(&.{ 0, 0 });
    defer tx.end();
    _ = try storage.put(&tx, "key", .{ .string = "value" }, .{ .expires_at = null });
    try testing.expectEqualStrings("value", (try storage.get(&tx, "key")).?.value.string);
}
