const std = @import("std");
const Storage = @import("interface.zig");
const entry = @import("../entry.zig");
const object = @import("../object.zig");
const time = @import("../time.zig");
const helpers = @import("../helpers.zig");

pub fn ConcurrentMap(comptime Backend: type) type {
    return struct {
        const Self = @This();
        const Shards = std.MultiArrayList(struct { mutex: std.Io.Mutex, backend: Backend });

        io: std.Io,
        allocator: std.mem.Allocator,
        shards: Shards.Slice,

        pub fn init(io: std.Io, allocator: std.mem.Allocator, shard_count: usize) !Self {
            const max_shards = std.math.maxInt(usize) / Shards.capacityInBytes(1);
            if (shard_count == 0 or shard_count > max_shards) return error.InvalidShardCount;

            var shards = try Shards.initCapacity(allocator, shard_count);
            for (0..shard_count) |_| {
                shards.appendAssumeCapacity(.{ .mutex = .init, .backend = .{} });
            }

            return .{ .io = io, .allocator = allocator, .shards = shards.toOwnedSlice() };
        }

        pub fn storage(self: *Self) Storage {
            return .{ .ptr = self, .vtable = &vtable, ._io = self.io, .shard_count = self.shards.len };
        }

        const vtable: Storage.VTable = .{
            .acquire = acquire,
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

        fn acquire(ptr: *anyopaque, scope: Storage.Scope) anyerror!ShardLockGuard {
            const self = from(ptr);
            return ShardLockGuard.acquire(self.io, self.allocator, self.shards.items(.mutex), scope);
        }

        fn checkGuard(self: *Self, tx: *const ShardLockGuard) error{TransactionMismatch}!void {
            const mutexes = self.shards.items(.mutex);
            if (tx.mutexes.ptr != mutexes.ptr or tx.mutexes.len != mutexes.len or tx.held_count == 0)
                return error.TransactionMismatch;
        }

        fn backendFor(self: *Self, tx: *const ShardLockGuard, key: []const u8) !*Backend {
            try self.checkGuard(tx);
            const index = self.storage().shardIndex(key);
            if (!tx.contains(index)) return error.TransactionMismatch;

            return &self.shards.items(.backend)[index];
        }

        fn get(ptr: *anyopaque, tx: *const ShardLockGuard, key: []const u8) anyerror!?entry.Object {
            const self = from(ptr);
            const backend = try self.backendFor(tx, key);
            return backend.get(self.allocator, self.io, key);
        }

        fn put(ptr: *anyopaque, tx: *const ShardLockGuard, key: []const u8, value: object.Object, options: Storage.PutOptions) anyerror!entry.Object {
            const self = from(ptr);
            const backend = try self.backendFor(tx, key);
            return backend.put(self.allocator, key, value, options);
        }

        fn remove(ptr: *anyopaque, tx: *const ShardLockGuard, key: []const u8) anyerror!void {
            const self = from(ptr);
            const backend = try self.backendFor(tx, key);
            backend.remove(self.allocator, key);
        }

        fn removeIfExpired(ptr: *anyopaque, tx: *const ShardLockGuard, key: []const u8) anyerror!bool {
            const self = from(ptr);
            const backend = try self.backendFor(tx, key);
            return backend.removeIfExpired(self.allocator, self.io, key);
        }

        fn getExp(ptr: *anyopaque, tx: *const ShardLockGuard, key: []const u8) anyerror!?entry.ObjectExpiration {
            const backend = try from(ptr).backendFor(tx, key);
            return backend.getExp(key);
        }

        fn setExp(ptr: *anyopaque, tx: *const ShardLockGuard, key: []const u8, expires_at: ?time.UnixMs) anyerror!entry.ObjectExpiration {
            const self = from(ptr);
            const backend = try self.backendFor(tx, key);
            return backend.setExp(self.allocator, key, expires_at);
        }

        fn clearExp(ptr: *anyopaque, tx: *const ShardLockGuard, key: []const u8) anyerror!void {
            const backend = try from(ptr).backendFor(tx, key);
            backend.clearExp(key);
        }

        fn getExpirableCount(ptr: *anyopaque, tx: *const ShardLockGuard) Storage.CountError!u32 {
            const self = from(ptr);
            return std.math.cast(u32, try self.expirationCount(tx)) orelse error.Overflow;
        }

        fn expirationCount(self: *Self, tx: *const ShardLockGuard) error{TransactionMismatch}!usize {
            try self.checkGuard(tx);
            const backends = self.shards.items(.backend);
            var total: usize = 0;
            for (0..tx.held_count) |i| total += backends[tx.shardAt(i)].expirationCount();

            return total;
        }

        fn sampleExpirableKey(ptr: *anyopaque, tx: *const ShardLockGuard) anyerror!?[]const u8 {
            const self = from(ptr);
            const total = try self.expirationCount(tx);
            if (total == 0) return null;

            // One uniform rank also handles all-shard callers with unequal TTL populations.
            var rank = helpers.random(self.io, 0, total - 1);
            const backends = self.shards.items(.backend);
            for (0..tx.held_count) |i| {
                const backend = &backends[tx.shardAt(i)];
                const count = backend.expirationCount();
                if (rank < count) return try self.allocator.dupe(u8, backend.keyAtRank(rank));

                rank -= count;
            }

            unreachable;
        }

        fn tryExpireRandom(ptr: *anyopaque, tx: *const ShardLockGuard) anyerror!?[]const u8 {
            const self = from(ptr);
            const key = try sampleExpirableKey(ptr, tx) orelse return null;
            errdefer self.allocator.free(key);

            if (try removeIfExpired(ptr, tx, key)) return key;

            self.allocator.free(key);
            return null;
        }

        fn allBackends(self: *Self, tx: *const ShardLockGuard) error{TransactionMismatch}![]Backend {
            try self.checkGuard(tx);
            if (tx.held_count != self.shards.len) return error.TransactionMismatch;
            return self.shards.items(.backend);
        }

        fn size(ptr: *anyopaque, tx: *const ShardLockGuard) Storage.CountError!u32 {
            const self = from(ptr);
            const backends = try self.allBackends(tx);

            var total: usize = 0;
            for (backends) |*backend| total += backend.size();
            return std.math.cast(u32, total) orelse error.Overflow;
        }

        fn forEach(ptr: *anyopaque, tx: *const ShardLockGuard, ctx: *anyopaque, visit: Storage.Visitor) anyerror!void {
            const self = from(ptr);
            const backends = try self.allBackends(tx);
            for (backends) |*backend| try backend.forEach(self.io, ctx, visit);
        }

        fn deinit(ptr: *anyopaque) void {
            const self = from(ptr);
            for (self.shards.items(.backend)) |*backend| backend.deinit(self.allocator);
            self.shards.deinit(self.allocator);
        }
    };
}

pub const ShardLockGuard = struct {
    const Allocator = std.mem.Allocator;

    pub const Scope = union(enum) {
        shards: []const usize,
        all,
    };

    io: std.Io,
    allocator: Allocator,
    mutexes: []std.Io.Mutex,
    // With no ID list, the held locks form a range starting at first_shard.
    first_shard: usize = 0,
    shard_ids: std.ArrayList(usize) = .empty,
    held_count: usize = 0,

    pub fn acquire(io: std.Io, allocator: Allocator, mutexes: []std.Io.Mutex, scope: Scope) !ShardLockGuard {
        var guard: ShardLockGuard = .{ .io = io, .allocator = allocator, .mutexes = mutexes };
        errdefer guard.end();

        const count = switch (scope) {
            .shards => |ids| try guard.prepareShards(ids),
            .all => mutexes.len,
        };

        for (0..count) |i| {
            try mutexes[guard.shardAt(i)].lock(io);
            guard.held_count += 1;
        }

        return guard;
    }

    fn prepareShards(self: *ShardLockGuard, ids: []const usize) !usize {
        if (ids.len == 0) return error.EmptyShardSet;
        for (ids) |id| {
            if (id >= self.mutexes.len) return error.InvalidShard;
        }

        if (std.mem.allEqual(usize, ids, ids[0])) {
            self.first_shard = ids[0];
            return 1;
        }

        const sorted = try self.allocator.dupe(usize, ids);
        self.shard_ids = .fromOwnedSlice(sorted);
        std.mem.sortUnstable(usize, sorted, {}, std.sort.asc(usize));
        var unique: usize = 1;
        for (sorted[1..]) |id| {
            if (id == sorted[unique - 1]) continue;
            sorted[unique] = id;
            unique += 1;
        }

        self.shard_ids.items.len = unique;
        return unique;
    }

    pub fn shardAt(self: *const ShardLockGuard, i: usize) usize {
        if (self.shard_ids.items.len == 0) return self.first_shard + i;
        return self.shard_ids.items[i];
    }

    pub fn contains(self: *const ShardLockGuard, id: usize) bool {
        if (self.shard_ids.items.len == 0) {
            return id >= self.first_shard and id - self.first_shard < self.held_count;
        }

        const held = self.shard_ids.items[0..self.held_count];
        return std.sort.binarySearch(usize, held, id, compareIds) != null;
    }

    fn compareIds(lhs: usize, rhs: usize) std.math.Order {
        return std.math.order(lhs, rhs);
    }

    pub fn end(self: *ShardLockGuard) void {
        while (self.held_count > 0) {
            self.held_count -= 1;
            self.mutexes[self.shardAt(self.held_count)].unlock(self.io);
        }

        self.shard_ids.clearAndFree(self.allocator);
    }
};
