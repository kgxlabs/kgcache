const std = @import("std");
const entry = @import("../entry.zig");
const object = @import("../object.zig");
const time = @import("../time.zig");
const concurrent_map = @import("concurrent_map.zig");

const Storage = @This();

ptr: *anyopaque,
vtable: *const VTable,
_io: std.Io,
shard_count: usize = 1,

pub const CountError = error{ TransactionMismatch, Overflow };

pub const ShardLockGuard = concurrent_map.ShardLockGuard;
pub const Scope = ShardLockGuard.Scope;

pub const PutOptions = struct {
    expires_at: ?time.UnixMs,
    keepttl: bool = false,
};
pub const RemovalMode = enum {
    expired_only,
    unconditional,
};

pub const Visitor = *const fn (*anyopaque, []const u8, object.Object, ?time.UnixMs) anyerror!void;

pub const VTable = struct {
    get: *const fn (*anyopaque, *const ShardLockGuard, []const u8) anyerror!?entry.Object,
    put: *const fn (*anyopaque, *const ShardLockGuard, []const u8, object.Object, PutOptions) anyerror!entry.Object,
    // NOTE: remove and removeIfExpired are basically the same.
    // Only difference is intent. The reason we split two functions is
    // because we want to have a bool return for `removeIfExpired` so that the client can utilize that to make subsequent decision
    // and we dont want to pollute `remove`.
    // TODO: Refactor this if we find a better solution
    remove: *const fn (*anyopaque, *const ShardLockGuard, []const u8) anyerror!void,
    removeIfExpired: *const fn (*anyopaque, *const ShardLockGuard, []const u8) anyerror!bool,
    getExp: *const fn (*anyopaque, *const ShardLockGuard, []const u8) anyerror!?entry.ObjectExpiration,
    setExp: *const fn (*anyopaque, *const ShardLockGuard, []const u8, ?time.UnixMs) anyerror!entry.ObjectExpiration,
    getExpirableCount: *const fn (*anyopaque, *const ShardLockGuard) CountError!u32,
    sampleExpirableKey: *const fn (*anyopaque, *const ShardLockGuard) anyerror!?[]const u8,
    tryExpireRandom: *const fn (*anyopaque, *const ShardLockGuard) anyerror!?[]const u8,
    clearExp: *const fn (*anyopaque, *const ShardLockGuard, []const u8) anyerror!void,
    size: *const fn (*anyopaque, *const ShardLockGuard) CountError!u32,
    acquire: *const fn (*anyopaque, Scope) anyerror!ShardLockGuard,
    forEach: *const fn (*anyopaque, *const ShardLockGuard, *anyopaque, Visitor) anyerror!void,
    deinit: *const fn (*anyopaque) void,
};

pub fn shardIndex(self: Storage, key: []const u8) usize {
    if (self.shard_count == 1) return 0;
    // Use a different seed from the data map's bucket hash.
    return @intCast(std.hash.Wyhash.hash(1, key) % self.shard_count);
}

// Keep the key alive and unchanged until end(). Copy borrowed values before ending the transaction.
pub fn begin(self: Storage, key: []const u8) !KeyTx {
    return .{
        ._owner = self,
        ._key = key,
        ._lock_tx = try self.vtable.acquire(self.ptr, .{ .shards = &.{self.shardIndex(key)} }),
    };
}

pub fn beginShard(self: Storage, shard: usize) !ShardTx {
    return self.beginShards(&.{shard});
}

// IDs can be unsorted or repeated. The transaction owns its selection until end().
pub fn beginShards(self: Storage, ids: []const usize) !ShardTx {
    return .{ ._owner = self, ._lock_tx = try self.vtable.acquire(self.ptr, .{ .shards = ids }) };
}

pub const ShardTx = struct {
    _owner: Storage,
    _lock_tx: ShardLockGuard,

    pub fn end(self: *ShardTx) void {
        self._lock_tx.end();
    }
};

pub fn beginAll(self: Storage) !AllTx {
    return .{ ._owner = self, ._lock_tx = try self.vtable.acquire(self.ptr, .all) };
}

// Shutdown only, after every storage user has stopped.
pub fn deinit(self: Storage) void {
    self.vtable.deinit(self.ptr);
}

pub const KeyTx = struct {
    _owner: Storage,
    _key: []const u8,
    _lock_tx: ShardLockGuard,

    pub fn end(self: *KeyTx) void {
        self._lock_tx.end();
    }
};

pub const AllTx = struct {
    _owner: Storage,
    _lock_tx: ShardLockGuard,

    pub fn owner(self: *const AllTx) Storage {
        return self._owner;
    }

    pub fn end(self: *AllTx) void {
        self._lock_tx.end();
    }
};

fn checkTransaction(self: Storage, tx: anytype) error{TransactionMismatch}!void {
    if (self.ptr != tx._owner.ptr or self.vtable != tx._owner.vtable or tx._lock_tx.held_count == 0)
        return error.TransactionMismatch;
}

fn checkKey(self: Storage, tx: anytype, key: []const u8) error{TransactionMismatch}!void {
    try self.checkTransaction(tx);
    switch (@TypeOf(tx.*)) {
        KeyTx => if (!std.mem.eql(u8, tx._key, key)) return error.TransactionMismatch,
        ShardTx => if (!tx._lock_tx.contains(self.shardIndex(key))) return error.TransactionMismatch,
        AllTx => {},
        else => @compileError("expected a storage transaction pointer"),
    }
}

fn checkExpirationScope(self: Storage, tx: anytype) error{TransactionMismatch}!void {
    switch (@TypeOf(tx.*)) {
        ShardTx, AllTx => try self.checkTransaction(tx),
        else => @compileError("expiration sampling requires a shard or all-shard transaction"),
    }
}

pub fn get(self: Storage, tx: anytype, key: []const u8) anyerror!?entry.Object {
    try self.checkKey(tx, key);
    return self.vtable.get(self.ptr, &tx._lock_tx, key);
}

pub fn put(self: Storage, tx: anytype, key: []const u8, value: object.Object, options: PutOptions) anyerror!entry.Object {
    try self.checkKey(tx, key);
    return self.vtable.put(self.ptr, &tx._lock_tx, key, value, options);
}

pub fn remove(self: Storage, tx: anytype, key: []const u8) anyerror!void {
    try self.checkKey(tx, key);
    return self.vtable.remove(self.ptr, &tx._lock_tx, key);
}

pub fn removeIfExpired(self: Storage, tx: anytype, key: []const u8) anyerror!bool {
    try self.checkKey(tx, key);
    return self.vtable.removeIfExpired(self.ptr, &tx._lock_tx, key);
}

pub fn getExp(self: Storage, tx: anytype, key: []const u8) anyerror!?entry.ObjectExpiration {
    try self.checkKey(tx, key);
    return self.vtable.getExp(self.ptr, &tx._lock_tx, key);
}

pub fn setExp(self: Storage, tx: anytype, key: []const u8, expires_at: ?time.UnixMs) anyerror!entry.ObjectExpiration {
    try self.checkKey(tx, key);
    return self.vtable.setExp(self.ptr, &tx._lock_tx, key, expires_at);
}

pub fn clearExp(self: Storage, tx: anytype, key: []const u8) anyerror!void {
    try self.checkKey(tx, key);
    return self.vtable.clearExp(self.ptr, &tx._lock_tx, key);
}

pub fn getExpirableCount(self: Storage, tx: anytype) CountError!u32 {
    try self.checkExpirationScope(tx);
    return self.vtable.getExpirableCount(self.ptr, &tx._lock_tx);
}

// Free the returned key with the storage allocator.
pub fn sampleExpirableKey(self: Storage, tx: anytype) anyerror!?[]const u8 {
    try self.checkExpirationScope(tx);
    return self.vtable.sampleExpirableKey(self.ptr, &tx._lock_tx);
}

// Free the returned key with the storage allocator.
pub fn tryExpireRandom(self: Storage, tx: anytype) anyerror!?[]const u8 {
    try self.checkExpirationScope(tx);
    return self.vtable.tryExpireRandom(self.ptr, &tx._lock_tx);
}

pub fn size(self: Storage, tx: *const AllTx) CountError!u32 {
    try self.checkTransaction(tx);
    return self.vtable.size(self.ptr, &tx._lock_tx);
}

pub fn forEach(self: Storage, tx: *const AllTx, ctx: *anyopaque, visit: Visitor) anyerror!void {
    try self.checkTransaction(tx);
    return self.vtable.forEach(self.ptr, &tx._lock_tx, ctx, visit);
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
