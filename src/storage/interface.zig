const std = @import("std");
const entry = @import("../entry.zig");
const object = @import("../object.zig");
const time = @import("../time.zig");

const Storage = @This();

ptr: *anyopaque,
vtable: *const VTable,
_io: std.Io,
shard_count: usize = 1,

pub const CountError = error{ TransactionMismatch, Overflow };

pub const Scope = union(enum) {
    key: []const u8,
    shard: usize,
    all,
};

// The mutex slice stays at a fixed address for the storage lifetime.
pub const ShardLockGuard = struct {
    io: std.Io,
    first: usize,
    mutexes: []std.Io.Mutex,

    pub fn acquire(io: std.Io, mutexes: []std.Io.Mutex, first: usize, count: usize) std.Io.Cancelable!ShardLockGuard {
        const requested = mutexes[first..][0..count];
        var held: ShardLockGuard = .{ .io = io, .first = first, .mutexes = requested[0..0] };
        errdefer held.end();

        for (requested, 0..) |*mutex, i| {
            try mutex.lock(io);
            held.mutexes = requested[0 .. i + 1];
        }

        return held;
    }

    pub fn end(self: *ShardLockGuard) void {
        while (self.mutexes.len > 0) {
            const last = self.mutexes.len - 1;
            self.mutexes[last].unlock(self.io);
            self.mutexes.len = last;
        }
    }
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

// Keep the key alive and unchanged until end(). Copy borrowed values before ending the transaction.
pub fn begin(self: Storage, key: []const u8) !KeyTx {
    return .{ ._owner = self, ._key = key, ._lock_tx = try self.vtable.acquire(self.ptr, .{ .key = key }) };
}

pub fn beginMaintenance(self: Storage, shard: usize) !MaintenanceTx {
    if (shard >= self.shard_count) return error.InvalidShard;
    return .{ ._owner = self, ._lock_tx = try self.vtable.acquire(self.ptr, .{ .shard = shard }) };
}

pub const MaintenanceTx = struct {
    _owner: Storage,
    _lock_tx: ShardLockGuard,

    pub fn count(self: *const MaintenanceTx) CountError!u32 {
        return self._owner.vtable.getExpirableCount(self._owner.ptr, &self._lock_tx);
    }

    // The caller owns the returned key.
    pub fn tryExpireRandom(self: *const MaintenanceTx) !?[]const u8 {
        return self._owner.vtable.tryExpireRandom(self._owner.ptr, &self._lock_tx);
    }

    pub fn end(self: *MaintenanceTx) void {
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

fn checkOwner(self: Storage, owner: Storage) error{TransactionMismatch}!void {
    if (self.ptr != owner.ptr or self.vtable != owner.vtable) return error.TransactionMismatch;
}

pub fn get(self: Storage, tx: *const KeyTx) anyerror!?entry.Object {
    try self.checkOwner(tx._owner);
    return self.vtable.get(self.ptr, &tx._lock_tx, tx._key);
}

pub fn put(self: Storage, tx: *const KeyTx, value: object.Object, options: PutOptions) anyerror!entry.Object {
    try self.checkOwner(tx._owner);
    return self.vtable.put(self.ptr, &tx._lock_tx, tx._key, value, options);
}

pub fn remove(self: Storage, tx: *const KeyTx) anyerror!void {
    try self.checkOwner(tx._owner);
    return self.vtable.remove(self.ptr, &tx._lock_tx, tx._key);
}

pub fn removeIfExpired(self: Storage, tx: *const KeyTx) anyerror!bool {
    try self.checkOwner(tx._owner);
    return self.vtable.removeIfExpired(self.ptr, &tx._lock_tx, tx._key);
}

pub fn getExp(self: Storage, tx: *const KeyTx) anyerror!?entry.ObjectExpiration {
    try self.checkOwner(tx._owner);
    return self.vtable.getExp(self.ptr, &tx._lock_tx, tx._key);
}

pub fn setExp(self: Storage, tx: *const KeyTx, expires_at: ?time.UnixMs) anyerror!entry.ObjectExpiration {
    try self.checkOwner(tx._owner);
    return self.vtable.setExp(self.ptr, &tx._lock_tx, tx._key, expires_at);
}

pub fn clearExp(self: Storage, tx: *const KeyTx) anyerror!void {
    try self.checkOwner(tx._owner);
    return self.vtable.clearExp(self.ptr, &tx._lock_tx, tx._key);
}

pub fn getExpirableCount(self: Storage, tx: *const AllTx) CountError!u32 {
    try self.checkOwner(tx._owner);
    return self.vtable.getExpirableCount(self.ptr, &tx._lock_tx);
}

// Free the returned key with the storage allocator.
pub fn sampleExpirableKey(self: Storage, tx: *const AllTx) anyerror!?[]const u8 {
    try self.checkOwner(tx._owner);
    return self.vtable.sampleExpirableKey(self.ptr, &tx._lock_tx);
}

// Free the returned key with the storage allocator.
pub fn tryExpireRandom(self: Storage, tx: *const AllTx) anyerror!?[]const u8 {
    try self.checkOwner(tx._owner);
    return self.vtable.tryExpireRandom(self.ptr, &tx._lock_tx);
}

pub fn size(self: Storage, tx: *const AllTx) CountError!u32 {
    try self.checkOwner(tx._owner);
    return self.vtable.size(self.ptr, &tx._lock_tx);
}

pub fn forEach(self: Storage, tx: *const AllTx, ctx: *anyopaque, visit: Visitor) anyerror!void {
    try self.checkOwner(tx._owner);
    return self.vtable.forEach(self.ptr, &tx._lock_tx, ctx, visit);
}

pub fn getAt(self: Storage, tx: *const AllTx, key: []const u8) anyerror!?entry.Object {
    try self.checkOwner(tx._owner);
    return self.vtable.get(self.ptr, &tx._lock_tx, key);
}

pub fn putAt(self: Storage, tx: *const AllTx, key: []const u8, value: object.Object, options: PutOptions) anyerror!entry.Object {
    try self.checkOwner(tx._owner);
    return self.vtable.put(self.ptr, &tx._lock_tx, key, value, options);
}

pub fn removeAt(self: Storage, tx: *const AllTx, key: []const u8) anyerror!void {
    try self.checkOwner(tx._owner);
    return self.vtable.remove(self.ptr, &tx._lock_tx, key);
}

pub fn getExpAt(self: Storage, tx: *const AllTx, key: []const u8) anyerror!?entry.ObjectExpiration {
    try self.checkOwner(tx._owner);
    return self.vtable.getExp(self.ptr, &tx._lock_tx, key);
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
