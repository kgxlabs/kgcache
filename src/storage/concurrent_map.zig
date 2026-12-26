const std = @import("std");
const Storage = @import("interface.zig");
const entry = @import("../entry.zig");
const object = @import("../object.zig");
const time = @import("../time.zig");
const helpers = @import("../helpers.zig");

pub fn ConcurrentMap(comptime ShardStorage: type) type {
    return struct {
        const Self = @This();
        const Shards = std.MultiArrayList(struct { mutex: std.Io.Mutex, storage: ShardStorage });

        io: std.Io,
        allocator: std.mem.Allocator,
        shards: Shards.Slice,

        pub fn init(io: std.Io, allocator: std.mem.Allocator, shard_count: usize) !Self {
            const max_shards = std.math.maxInt(usize) / Shards.capacityInBytes(1);
            if (shard_count == 0 or shard_count > max_shards) return error.InvalidShardCount;

            var shards = try Shards.initCapacity(allocator, shard_count);
            for (0..shard_count) |_| {
                shards.appendAssumeCapacity(.{ .mutex = .init, .storage = .{} });
            }

            return .{ .io = io, .allocator = allocator, .shards = shards.toOwnedSlice() };
        }

        pub fn storage(self: *Self) Storage {
            return .{ .ptr = self, .vtable = &vtable, ._io = self.io, ._allocator = self.allocator, .shard_count = self.shards.len };
        }

        const vtable: Storage.VTable = .{
            .acquire = acquire,
            .release = release,
            .shardIndex = shardIndex,
            .get = get,
            .put = put,
            .remove = remove,
            .removeIfExpired = removeIfExpired,
            .getExp = getExp,
            .setExp = setExp,
            .clearExp = clearExp,
            .getExpirableCount = getExpirableCount,
            .sampleExpirableKey = sampleExpirableKey,
            .tryExpireRandom = tryExpireRandom,
            .size = size,
            .forEach = forEach,
            .deinit = deinit,
        };

        fn from(ptr: *anyopaque) *Self {
            return @ptrCast(@alignCast(ptr));
        }

        fn shardIndex(ptr: *anyopaque, key: []const u8) usize {
            const count = from(ptr).shards.len;
            if (count == 1) return 0;
            // Use a different seed from the data map's bucket hash.
            return @intCast(std.hash.Wyhash.hash(1, key) % count);
        }

        const Selection = struct {
            first: usize = 0,
            len: usize,
            ids: []const usize = &.{},

            fn at(self: Selection, i: usize) usize {
                if (self.ids.len == 0) return self.first + i;
                return self.ids[i];
            }
        };

        fn select(self: *Self, scope: Storage.Scope) Selection {
            return switch (scope) {
                .key => |key| .{ .first = shardIndex(self, key), .len = 1 },
                .shards => |ids| .{ .ids = ids, .len = ids.len },
                .all => .{ .len = self.shards.len },
            };
        }

        fn acquire(ptr: *anyopaque, scope: Storage.Scope) anyerror!void {
            const self = from(ptr);
            const selection = self.select(scope);
            const mutexes = self.shards.items(.mutex);
            for (0..selection.len) |i| {
                mutexes[selection.at(i)].lock(self.io) catch |err| {
                    self.unlock(selection, i);
                    return err;
                };
            }
        }

        fn release(ptr: *anyopaque, scope: Storage.Scope) void {
            const self = from(ptr);
            const selection = self.select(scope);
            self.unlock(selection, selection.len);
        }

        fn unlock(self: *Self, selection: Selection, count: usize) void {
            const mutexes = self.shards.items(.mutex);
            var remaining = count;
            while (remaining > 0) {
                remaining -= 1;
                mutexes[selection.at(remaining)].unlock(self.io);
            }
        }

        fn storageForKey(self: *Self, key: []const u8) *ShardStorage {
            return &self.shards.items(.storage)[shardIndex(self, key)];
        }

        fn get(ptr: *anyopaque, key: []const u8) anyerror!?entry.Object {
            const self = from(ptr);
            const shard = self.storageForKey(key);
            return shard.get(self.allocator, self.io, key);
        }

        fn put(ptr: *anyopaque, key: []const u8, value: object.Object, options: Storage.PutOptions) anyerror!entry.Object {
            const self = from(ptr);
            const shard = self.storageForKey(key);
            return shard.put(self.allocator, key, value, options);
        }

        fn remove(ptr: *anyopaque, key: []const u8) anyerror!void {
            const self = from(ptr);
            const shard = self.storageForKey(key);
            shard.remove(self.allocator, key);
        }

        fn removeIfExpired(ptr: *anyopaque, key: []const u8) anyerror!bool {
            const self = from(ptr);
            const shard = self.storageForKey(key);
            return shard.removeIfExpired(self.allocator, self.io, key);
        }

        fn getExp(ptr: *anyopaque, key: []const u8) anyerror!?entry.ObjectExpiration {
            const shard = from(ptr).storageForKey(key);
            return shard.getExp(key);
        }

        fn setExp(ptr: *anyopaque, key: []const u8, expires_at: ?time.UnixMs) anyerror!entry.ObjectExpiration {
            const self = from(ptr);
            const shard = self.storageForKey(key);
            return shard.setExp(self.allocator, key, expires_at);
        }

        fn clearExp(ptr: *anyopaque, key: []const u8) anyerror!void {
            const shard = from(ptr).storageForKey(key);
            shard.clearExp(key);
        }

        fn getExpirableCount(ptr: *anyopaque, scope: Storage.Scope) Storage.CountError!u32 {
            const self = from(ptr);
            return std.math.cast(u32, self.expirationCount(self.select(scope))) orelse error.Overflow;
        }

        fn expirationCount(self: *Self, selection: Selection) usize {
            const shard_storages = self.shards.items(.storage);
            var total: usize = 0;
            for (0..selection.len) |i| total += shard_storages[selection.at(i)].expirationCount();

            return total;
        }

        fn sampleExpirableKey(ptr: *anyopaque, scope: Storage.Scope) anyerror!?[]const u8 {
            const self = from(ptr);
            const selection = self.select(scope);
            const total = self.expirationCount(selection);
            if (total == 0) return null;

            // One uniform rank also handles all-shard callers with unequal TTL populations.
            const rank = helpers.random(self.io, 0, total - 1);
            return try self.allocator.dupe(u8, self.keyAtRank(selection, rank));
        }

        fn keyAtRank(self: *Self, selection: Selection, index: usize) []const u8 {
            var rank = index;
            const shard_storages = self.shards.items(.storage);
            for (0..selection.len) |i| {
                const shard = &shard_storages[selection.at(i)];
                const count = shard.expirationCount();
                if (rank < count) return shard.keyAtRank(rank);

                rank -= count;
            }

            unreachable;
        }

        fn tryExpireRandom(ptr: *anyopaque, scope: Storage.Scope) anyerror!?[]const u8 {
            const self = from(ptr);
            const key = try sampleExpirableKey(ptr, scope) orelse return null;
            errdefer self.allocator.free(key);

            if (try removeIfExpired(ptr, key)) return key;

            self.allocator.free(key);
            return null;
        }

        fn size(ptr: *anyopaque) Storage.CountError!u32 {
            const self = from(ptr);
            const shard_storages = self.shards.items(.storage);

            var total: usize = 0;
            for (shard_storages) |*shard| total += shard.size();
            return std.math.cast(u32, total) orelse error.Overflow;
        }

        fn forEach(ptr: *anyopaque, ctx: *anyopaque, visit: Storage.Visitor) anyerror!void {
            const self = from(ptr);
            const shard_storages = self.shards.items(.storage);
            for (shard_storages) |*shard| try shard.forEach(self.io, ctx, visit);
        }

        fn deinit(ptr: *anyopaque) void {
            const self = from(ptr);
            for (self.shards.items(.storage)) |*shard| shard.deinit(self.allocator);
            self.shards.deinit(self.allocator);
        }
    };
}

test "each rank selects one TTL key across shards after growth and reuse" {
    const ShardStorage = @import("shard_storage.zig");
    const testing = std.testing;
    var map = try ConcurrentMap(ShardStorage).init(testing.io, testing.allocator, 4);
    const store = map.storage();
    defer store.deinit();

    var tx = try store.beginAll();
    defer tx.end();

    const limits = [4]usize{ 1, 0, 4, 40 };
    var counts = [4]usize{ 0, 0, 0, 0 };
    var expected = [_]bool{false} ** 256;
    for (0..256) |i| {
        const key = [1]u8{@intCast(i)};
        const shard = store.shardIndex(&key);
        if (counts[shard] == limits[shard]) continue;
        _ = try store.put(&tx, &key, .{ .string = &key }, .{ .expires_at = 0 });
        counts[shard] += 1;
        expected[i] = shard != 2;
    }
    try testing.expectEqual(limits, counts);

    for (&expected, 0..) |*member, i| {
        if (!member.*) continue;
        const key = [1]u8{@intCast(i)};
        if (store.shardIndex(&key) != 3) continue;
        switch (i % 4) {
            0 => try store.clearExp(&tx, &key),
            1 => try store.remove(&tx, &key),
            2 => {
                try store.remove(&tx, &key);
                _ = try store.put(&tx, &key, .{ .string = "new" }, .{ .expires_at = 0 });
            },
            else => {},
        }
        member.* = i % 4 >= 2;
    }

    const selection = map.select(.{ .shards = &.{ 0, 1, 3 } });
    for (0..map.expirationCount(selection)) |rank| {
        const key = map.keyAtRank(selection, rank);
        try testing.expectEqual(1, key.len);
        try testing.expect(expected[key[0]]);
        expected[key[0]] = false;
    }
    try testing.expect(std.mem.indexOfScalar(bool, &expected, true) == null);
}
