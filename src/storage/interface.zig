const std = @import("std");
const entry = @import("../entry.zig");
const object = @import("../object.zig");
const time = @import("../time.zig");

const Storage = @This();

ptr: *anyopaque,
vtable: *const VTable,
_io: std.Io,
_allocator: std.mem.Allocator,
shard_count: usize = 1,

pub const CountError = error{ TransactionMismatch, Overflow };

pub const Scope = union(enum) {
    key: []const u8,
    // Sorted, unique IDs owned by the transaction.
    shards: []const usize,
    all,
};

pub const PutOptions = struct {
    expires_at: ?time.UnixMs,
    keepttl: bool = false,
};
pub const RemovalMode = enum {
    expired_only,
    unconditional,
};

pub const Visitor = *const fn (*anyopaque, []const u8, object.Object, ?time.UnixMs) anyerror!void;

// Data operations run under the scope acquired by the caller.
pub const VTable = struct {
    acquire: *const fn (*anyopaque, Scope) anyerror!void,
    release: *const fn (*anyopaque, Scope) void,
    shardIndex: *const fn (*anyopaque, []const u8) usize = singleShardIndex,
    get: *const fn (*anyopaque, []const u8) anyerror!?entry.Object,
    put: *const fn (*anyopaque, []const u8, object.Object, PutOptions) anyerror!entry.Object,
    // NOTE: remove and removeIfExpired are basically the same.
    // Only difference is intent. The reason we split two functions is
    // because we want to have a bool return for `removeIfExpired` so that the client can utilize that to make subsequent decision
    // and we dont want to pollute `remove`.
    // TODO: Refactor this if we find a better solution
    remove: *const fn (*anyopaque, []const u8) anyerror!void,
    removeIfExpired: *const fn (*anyopaque, []const u8) anyerror!bool,
    getExp: *const fn (*anyopaque, []const u8) anyerror!?entry.ObjectExpiration,
    setExp: *const fn (*anyopaque, []const u8, ?time.UnixMs) anyerror!entry.ObjectExpiration,
    getExpirableCount: *const fn (*anyopaque, Scope) CountError!u32,
    sampleExpirableKey: *const fn (*anyopaque, Scope) anyerror!?[]const u8,
    tryExpireRandom: *const fn (*anyopaque, Scope) anyerror!?[]const u8,
    clearExp: *const fn (*anyopaque, []const u8) anyerror!void,
    size: *const fn (*anyopaque) CountError!u32,
    forEach: *const fn (*anyopaque, *anyopaque, Visitor) anyerror!void,
    deinit: *const fn (*anyopaque) void,
};

fn singleShardIndex(_: *anyopaque, _: []const u8) usize {
    return 0;
}

pub fn shardIndex(self: Storage, key: []const u8) usize {
    return self.vtable.shardIndex(self.ptr, key);
}

// Keep the key alive and unchanged until end(). Copy borrowed values before ending the transaction.
pub fn begin(self: Storage, key: []const u8) !KeyTx {
    try self.vtable.acquire(self.ptr, .{ .key = key });
    return .{ ._owner = self, ._key = key };
}

pub fn beginShard(self: Storage, shard: usize) !ShardTx {
    return self.beginShards(&.{shard});
}

// IDs can be unsorted or repeated. The transaction owns its selection until end().
pub fn beginShards(self: Storage, ids: []const usize) !ShardTx {
    if (ids.len == 0) return error.EmptyShardSet;

    for (ids) |id| {
        if (id >= self.shard_count) return error.InvalidShard;
    }

    var tx: ShardTx = .{ ._owner = self, ._first = ids[0] };
    errdefer tx._ids.deinit(self._allocator);

    if (!std.mem.allEqual(usize, ids, ids[0])) {
        const sorted = try self._allocator.dupe(usize, ids);
        tx._ids = .fromOwnedSlice(sorted);
        // Making sure we always lock in the same order
        std.mem.sortUnstable(usize, sorted, {}, std.sort.asc(usize));
        var unique: usize = 1;
        for (sorted[1..]) |id| {
            if (id == sorted[unique - 1]) continue;
            sorted[unique] = id;
            unique += 1;
        }
        tx._ids.items.len = unique;
    }

    try self.vtable.acquire(self.ptr, .{ .shards = tx.ids() });
    return tx;
}

pub const ShardTx = struct {
    _owner: Storage,
    _active: bool = true,
    _first: usize,
    _ids: std.ArrayList(usize) = .empty,

    fn ids(self: *const ShardTx) []const usize {
        if (self._ids.items.len == 0) return (&self._first)[0..1];
        return self._ids.items;
    }

    fn contains(self: *const ShardTx, id: usize) bool {
        return std.sort.binarySearch(usize, self.ids(), id, compareIds) != null;
    }

    fn compareIds(lhs: usize, rhs: usize) std.math.Order {
        return std.math.order(lhs, rhs);
    }

    pub fn end(self: *ShardTx) void {
        if (!self._active) return;

        self._owner.vtable.release(self._owner.ptr, .{ .shards = self.ids() });
        self._ids.deinit(self._owner._allocator);
        self._active = false;
    }
};

pub fn beginAll(self: Storage) !AllTx {
    try self.vtable.acquire(self.ptr, .all);
    return .{ ._owner = self };
}

// Shutdown only, after every storage user has stopped.
pub fn deinit(self: Storage) void {
    self.vtable.deinit(self.ptr);
}

pub const KeyTx = struct {
    _owner: Storage,
    _key: []const u8,
    _active: bool = true,

    pub fn end(self: *KeyTx) void {
        if (!self._active) return;
        self._owner.vtable.release(self._owner.ptr, .{ .key = self._key });
        self._active = false;
    }
};

pub const AllTx = struct {
    _owner: Storage,
    _active: bool = true,

    pub fn owner(self: *const AllTx) Storage {
        return self._owner;
    }

    pub fn end(self: *AllTx) void {
        if (!self._active) return;
        self._owner.vtable.release(self._owner.ptr, .all);
        self._active = false;
    }
};

fn checkTransaction(self: Storage, tx: anytype) error{TransactionMismatch}!void {
    if (!tx._active or self.ptr != tx._owner.ptr or self.vtable != tx._owner.vtable)
        return error.TransactionMismatch;
}

fn checkKey(self: Storage, tx: anytype, key: []const u8) error{TransactionMismatch}!void {
    try self.checkTransaction(tx);
    switch (@TypeOf(tx.*)) {
        KeyTx => if (!std.mem.eql(u8, tx._key, key)) return error.TransactionMismatch,
        ShardTx => if (!tx.contains(self.shardIndex(key))) return error.TransactionMismatch,
        AllTx => {},
        else => @compileError("expected a storage transaction pointer"),
    }
}

fn expirationScope(self: Storage, tx: anytype) error{TransactionMismatch}!Scope {
    try self.checkTransaction(tx);
    return switch (@TypeOf(tx.*)) {
        ShardTx => .{ .shards = tx.ids() },
        AllTx => .all,
        else => @compileError("expiration sampling requires a shard or all-shard transaction"),
    };
}

pub fn get(self: Storage, tx: anytype, key: []const u8) anyerror!?entry.Object {
    try self.checkKey(tx, key);
    return self.vtable.get(self.ptr, key);
}

pub fn put(self: Storage, tx: anytype, key: []const u8, value: object.Object, options: PutOptions) anyerror!entry.Object {
    try self.checkKey(tx, key);
    return self.vtable.put(self.ptr, key, value, options);
}

pub fn remove(self: Storage, tx: anytype, key: []const u8) anyerror!void {
    try self.checkKey(tx, key);
    return self.vtable.remove(self.ptr, key);
}

pub fn removeIfExpired(self: Storage, tx: anytype, key: []const u8) anyerror!bool {
    try self.checkKey(tx, key);
    return self.vtable.removeIfExpired(self.ptr, key);
}

pub fn getExp(self: Storage, tx: anytype, key: []const u8) anyerror!?entry.ObjectExpiration {
    try self.checkKey(tx, key);
    return self.vtable.getExp(self.ptr, key);
}

pub fn setExp(self: Storage, tx: anytype, key: []const u8, expires_at: ?time.UnixMs) anyerror!entry.ObjectExpiration {
    try self.checkKey(tx, key);
    return self.vtable.setExp(self.ptr, key, expires_at);
}

pub fn clearExp(self: Storage, tx: anytype, key: []const u8) anyerror!void {
    try self.checkKey(tx, key);
    return self.vtable.clearExp(self.ptr, key);
}

pub fn getExpirableCount(self: Storage, tx: anytype) CountError!u32 {
    const scope = try self.expirationScope(tx);
    return self.vtable.getExpirableCount(self.ptr, scope);
}

// Free the returned key with the storage allocator.
pub fn sampleExpirableKey(self: Storage, tx: anytype) anyerror!?[]const u8 {
    const scope = try self.expirationScope(tx);
    return self.vtable.sampleExpirableKey(self.ptr, scope);
}

// Free the returned key with the storage allocator.
pub fn tryExpireRandom(self: Storage, tx: anytype) anyerror!?[]const u8 {
    const scope = try self.expirationScope(tx);
    return self.vtable.tryExpireRandom(self.ptr, scope);
}

pub fn size(self: Storage, tx: *const AllTx) CountError!u32 {
    try self.checkTransaction(tx);
    return self.vtable.size(self.ptr);
}

pub fn forEach(self: Storage, tx: *const AllTx, ctx: *anyopaque, visit: Visitor) anyerror!void {
    try self.checkTransaction(tx);
    return self.vtable.forEach(self.ptr, ctx, visit);
}

// Callers supply databases in ascending index order.
pub fn beginAllDatabases(allocator: std.mem.Allocator, storages: []const Storage) ![]AllTx {
    const storage_txs = try allocator.alloc(AllTx, storages.len);
    errdefer allocator.free(storage_txs);

    for (storages, 0..) |storage, i| {
        storage_txs[i] = storage.beginAll() catch |err| {
            endStorageTransactions(storage_txs[0..i]);
            return err;
        };
    }

    return storage_txs;
}

pub fn endAllDatabases(allocator: std.mem.Allocator, storage_txs: []AllTx) void {
    endStorageTransactions(storage_txs);
    allocator.free(storage_txs);
}

fn endStorageTransactions(storage_txs: []AllTx) void {
    var count = storage_txs.len;
    while (count > 0) {
        count -= 1;
        storage_txs[count].end();
    }
}
