const std = @import("std");
const Storage = @import("interface.zig");
const entry = @import("../entry.zig");
const object = @import("../object.zig");
const time = @import("../time.zig");
const helpers = @import("../helpers.zig");

const DefaultStorage = @This();

// Each entry stores an expiration-list index even when it is `null`; see
// `entry.Object.exp_index`. On this 64-bit target the value is 32 bytes. This
// is only the map value: `StringHashMap` also stores the key slice, metadata,
// and unused capacity required by its load factor.
// NOTE: Inline values are safe, but resize or rehash can invalidate getPtr() pointers.
const EntryObjectMap = std.StringHashMap(entry.Object);

// An expiration record is exactly 24 bytes on this 64-bit target: a 16-byte
// key slice (pointer + length) and an 8-byte millisecond timestamp. `ArrayList`
// allocates by capacity, so unused reserved slots consume the same 24 bytes.
// Only keys with an expiration need an entry in this list.
const Expirables = std.ArrayList(entry.ObjectExpiration);

_allocator: std.mem.Allocator,
_io: std.Io,
_mutex: std.Io.Mutex = .init,
_entry_map: EntryObjectMap,
_expirables: Expirables,

const vtable: Storage.VTable = .{
    .acquire = acquire,
    .get = get,
    .put = put,
    .remove = remove,
    .getExp = getExp,
    .setExp = setExp,
    .clearExp = clearExp,
    .removeIfExpired = removeIfExpired,
    .getExpirableCount = getExpirableCount,
    .sampleExpirableKey = sampleExpirableKey,
    .tryExpireRandom = tryExpireRandom,
    .deinit = deinit,
    .size = size,
    .forEach = forEach,
};

pub fn storage(self: *DefaultStorage) Storage {
    return .{
        .ptr = self,
        .vtable = &vtable,
        ._io = self._io,
    };
}

pub fn init(
    io: std.Io,
    allocator: std.mem.Allocator,
) DefaultStorage {
    return .{
        ._allocator = allocator,
        ._io = io,
        ._entry_map = EntryObjectMap.init(allocator),
        ._expirables = .empty,
    };
}

pub fn acquire(ptr: *anyopaque, scope: Storage.Scope) anyerror!Storage.ShardLockGuard {
    const self: *DefaultStorage = @ptrCast(@alignCast(ptr));
    if (scope == .shard and scope.shard != 0) return error.InvalidShard;
    return Storage.ShardLockGuard.acquire(self._io, (&self._mutex)[0..1], 0, 1);
}

pub fn deinit(ptr: *anyopaque) void {
    const self: *DefaultStorage = @ptrCast(@alignCast(ptr));
    var iterator = self._entry_map.iterator();

    while (iterator.next()) |item| {
        self._allocator.free(item.key_ptr.*);

        switch (item.value_ptr.value) {
            .string => |value| self._allocator.free(value),
            // TODO: Free all the variants
        }
    }
    self._entry_map.deinit();

    // NOTE: `key` field is owned by the `_entry_map` and will be freed by `_entry_map` . No need to double free it here.
    // `expires_at` is a plain value so no manual memory allocation happened. So no need to free it also.
    self._expirables.deinit(self._allocator);
    return;
}

// NOTE: `get` can silently remove `key` as a side effect (lazy expiration,
// below), but that removal is not observable from this function's return
// value alone. Any future wrapper that needs to observe every mutation
// (e.g. a persistence layer notifying KGC/AOF listeners) must not call this
// `get` directly for that purpose: it should route through the
// already-observable `removeIfExpired` first, then delegate the plain
// lookup to this `get`, so the lazy-expiration delete goes through the same
// notification path a `DEL` would.
pub fn get(ptr: *anyopaque, tx: *const Storage.ShardLockGuard, key: []const u8) anyerror!?entry.Object {
    const self: *DefaultStorage = @ptrCast(@alignCast(ptr));

    const is_removed = removeByKey(self, tx, key, .expired_only);
    if (is_removed) {
        return null;
    }

    const value = self._entry_map.get(key) orelse return null;

    return value;
}

pub fn put(ptr: *anyopaque, tx: *const Storage.ShardLockGuard, key: []const u8, value: object.Object, options: Storage.PutOptions) anyerror!entry.Object {
    const self: *DefaultStorage = @ptrCast(@alignCast(ptr));
    const string_value = switch (value) {
        .string => |string| string,
    };

    if (self._entry_map.getPtr(key)) |existing| {
        const owned_value = try self._allocator.dupe(u8, string_value);
        errdefer self._allocator.free(owned_value);

        const old_value = existing.value;

        // no expiration set and no existing expiration
        // only update if keepttl is false
        if (options.expires_at == null and existing.exp_index != null and !options.keepttl) {
            swapRemoveExpiration(self, tx, existing);
            existing.exp_index = null;
        }

        //NOTE: we dont need to handle expiration set and existing expiration since it is invalid option stacking and
        //it should be handled at the set commander validation layer

        // update if expiration set and existing expiration
        if (options.expires_at != null and existing.exp_index != null) {
            const last_index = self._expirables.items.len - 1;
            if (existing.exp_index.? > last_index) {
                unreachable;
            }

            self._expirables.items[existing.exp_index.?].expires_at = options.expires_at.?;
        }

        // Append new if expiration set but no existing expiration
        if (options.expires_at != null and existing.exp_index == null) {
            const stored_key_ptr = self._entry_map.getKeyPtr(key) orelse unreachable;
            const stored_key = stored_key_ptr.*;

            try self._expirables.append(self._allocator, .{
                .key = stored_key,
                .expires_at = options.expires_at.?,
            });

            const index = self._expirables.items.len - 1;
            existing.exp_index = index;
        }

        // TODO: Handle all types
        // NOTE: Setting map only after all the fallible work to make sure that allocation failure does not cause corruption on existing value.
        existing.value = .{ .string = owned_value };

        self._allocator.free(old_value.string);
        return existing.*;
    }

    const owned_key = try self._allocator.dupe(u8, key);
    errdefer self._allocator.free(owned_key);

    const owned_value = try self._allocator.dupe(u8, string_value);
    errdefer self._allocator.free(owned_value);

    var entry_object: entry.Object = .{
        .value = .{ .string = owned_value },
        .exp_index = null,
    };

    if (options.expires_at) |expires_ms| {
        try self._expirables.append(self._allocator, .{ .key = owned_key, .expires_at = expires_ms });
        errdefer _ = self._expirables.pop();

        const index = self._expirables.items.len - 1;
        entry_object.exp_index = index;
    }

    try self._entry_map.put(owned_key, entry_object);

    return entry_object;
}

pub fn remove(ptr: *anyopaque, tx: *const Storage.ShardLockGuard, key: []const u8) anyerror!void {
    const self: *DefaultStorage = @ptrCast(@alignCast(ptr));
    _ = removeByKey(self, tx, key, .unconditional);
    return;
}

pub fn removeIfExpired(ptr: *anyopaque, tx: *const Storage.ShardLockGuard, key: []const u8) anyerror!bool {
    const self: *DefaultStorage = @ptrCast(@alignCast(ptr));
    return removeByKey(self, tx, key, .expired_only);
}

pub fn getExp(ptr: *anyopaque, _: *const Storage.ShardLockGuard, key: []const u8) anyerror!?entry.ObjectExpiration {
    const self: *DefaultStorage = @ptrCast(@alignCast(ptr));
    const existing = self._entry_map.get(key) orelse return null;
    const index = existing.exp_index orelse return null;
    return self._expirables.items[index];
}

pub fn setExp(_: *anyopaque, _: *const Storage.ShardLockGuard, _: []const u8, _: ?time.UnixMs) anyerror!entry.ObjectExpiration {
    return entry.ObjectExpiration{
        .key = "foo",
        .expires_at = 1785000509089,
    };
}

pub fn tryExpireRandom(ptr: *anyopaque, tx: *const Storage.ShardLockGuard) anyerror!?[]const u8 {
    const self: *DefaultStorage = @ptrCast(@alignCast(ptr));
    const owned_key = try sampleExpirableKey(ptr, tx) orelse return null;
    errdefer self._allocator.free(owned_key);

    const was_removed = self.removeByKey(tx, owned_key, .expired_only);
    if (!was_removed) {
        self._allocator.free(owned_key);
        return null;
    }

    return owned_key;
}

pub fn sampleExpirableKey(ptr: *anyopaque, _: *const Storage.ShardLockGuard) anyerror!?[]const u8 {
    const self: *DefaultStorage = @ptrCast(@alignCast(ptr));
    if (self._expirables.items.len == 0) {
        return null;
    }

    const last_index = self._expirables.items.len - 1;
    const random_index = helpers.random(self._io, 0, last_index);

    // This could be unnecessary since random could actually guaranteed valid number between min and max
    // TODO: Remove this if we are sure to trust random
    if (random_index > last_index) {
        return error.InvalidIndex;
    }

    return try self._allocator.dupe(u8, self._expirables.items[random_index].key);
}

pub fn getExpirableCount(ptr: *anyopaque, _: *const Storage.ShardLockGuard) Storage.CountError!u32 {
    const self: *DefaultStorage = @ptrCast(@alignCast(ptr));
    return @intCast(self._expirables.items.len);
}

pub fn clearExp(_: *anyopaque, _: *const Storage.ShardLockGuard, _: []const u8) anyerror!void {
    return;
}

pub fn forEach(ptr: *anyopaque, _: *const Storage.ShardLockGuard, ctx: *anyopaque, visit: Storage.Visitor) anyerror!void {
    const self: *DefaultStorage = @ptrCast(@alignCast(ptr));

    var iterator = self._entry_map.iterator();
    while (iterator.next()) |item| {
        const entry_object = item.value_ptr.*;

        var exp: ?time.UnixMs = null;
        if (entry_object.exp_index) |exp_index| {
            const expires_at = self._expirables.items[exp_index].expires_at;

            // A key past its TTL is logically already gone even if lazy
            // expiration hasn't physically evicted it yet -- `get` would
            // return `null` for it, so a snapshot shouldn't write it either.
            // Eviction itself stays the job of the normal expire paths; we
            // just skip it here rather than remove it.
            if (time.isPastTime(self._io, expires_at)) continue;

            exp = expires_at;
        }

        try visit(ctx, item.key_ptr.*, entry_object.value, exp);
    }
}

pub fn size(ptr: *anyopaque, _: *const Storage.ShardLockGuard) Storage.CountError!u32 {
    const self: *DefaultStorage = @ptrCast(@alignCast(ptr));
    return @intCast(self._entry_map.count());
}

// TODO: The only reason we return bool from this function is to support get method
// Find a way to support get method without exposing bool
fn removeByKey(self: *DefaultStorage, tx: *const Storage.ShardLockGuard, key: []const u8, mode: Storage.RemovalMode) bool {
    const entry_object = self._entry_map.getPtr(key) orelse return false;

    if (mode == .expired_only) {
        const exp_index = entry_object.exp_index orelse return false;
        if (exp_index >= self._expirables.items.len) unreachable;

        const expirable = self._expirables.items[exp_index];
        if (!time.isPastTime(self._io, expirable.expires_at)) return false;
    }

    swapRemoveExpiration(self, tx, entry_object);

    const removed = self._entry_map.fetchRemove(key) orelse unreachable;
    self._allocator.free(removed.key);

    switch (removed.value.value) {
        .string => |str| self._allocator.free(str),
    }

    return true;
}

// Move the last item to index and overwrite it and then pop the last item hole
// NOTE: This is not a actual swap but rather make the hole and pop it
fn swapRemoveExpiration(self: *DefaultStorage, _: *const Storage.ShardLockGuard, entry_object: *entry.Object) void {
    const index = entry_object.exp_index orelse return;
    const last_index = self._expirables.items.len - 1;

    // If we have invalid index, that means our bookkeeping is broken
    if (index < 0 or index > last_index) unreachable;

    if (index != last_index) {
        const moved = self._expirables.items[last_index];
        self._expirables.items[index] = moved;

        const moved_entry = self._entry_map.getPtr(moved.key) orelse unreachable;
        moved_entry.exp_index = index;
    }

    _ = self._expirables.pop();
    entry_object.exp_index = null;
}

test "tryExpireRandom returns null when no entries have an expiration" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var backend_storage = backend.storage();
    defer backend_storage.deinit();

    var tx = try backend_storage.beginAll();
    defer tx.end();

    try testing.expect(try backend_storage.tryExpireRandom(&tx) == null);
}

test "tryExpireRandom returns an owned copy of the removed key" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var backend_storage = backend.storage();
    defer backend_storage.deinit();

    var tx = try backend_storage.beginAll();
    defer tx.end();

    _ = try backend_storage.putAt(&tx, "expiring", .{ .string = "value" }, .{
        .expires_at = time.nowMs(testing.io) - 1,
    });

    const removed_key = try backend_storage.tryExpireRandom(&tx) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(removed_key);

    try testing.expectEqualStrings("expiring", removed_key);
    try testing.expectEqual(0, try backend_storage.size(&tx));
}

test "size counts all stored entries, not just expirable ones" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var backend_storage = backend.storage();
    defer backend_storage.deinit();

    var tx = try backend_storage.beginAll();
    defer tx.end();

    _ = try backend_storage.putAt(&tx, "persistent", .{ .string = "value" }, .{ .expires_at = null });
    _ = try backend_storage.putAt(&tx, "expiring", .{ .string = "value" }, .{
        .expires_at = time.nowMs(testing.io) + 1_000,
    });

    try testing.expectEqual(2, try backend_storage.size(&tx));
}

test "unconditional removal deletes a persistent entry" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var backend_storage = backend.storage();
    defer backend_storage.deinit();

    var tx = try backend_storage.beginAll();
    defer tx.end();

    _ = try backend_storage.putAt(&tx, "persistent", .{ .string = "value" }, .{ .expires_at = null });
    try backend_storage.removeAt(&tx, "persistent");

    try testing.expect(try backend_storage.getAt(&tx, "persistent") == null);
    try testing.expectEqual(0, try backend_storage.size(&tx));
    try testing.expectEqual(0, try backend_storage.getExpirableCount(&tx));
}

test "removing an expiration keeps the moved entry index valid" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var backend_storage = backend.storage();
    defer backend_storage.deinit();

    var tx = try backend_storage.beginAll();
    defer tx.end();

    const expires_at = time.nowMs(testing.io) + 60_000;
    _ = try backend_storage.putAt(&tx, "first", .{ .string = "one" }, .{ .expires_at = expires_at });
    _ = try backend_storage.putAt(&tx, "second", .{ .string = "two" }, .{ .expires_at = expires_at });

    try backend_storage.removeAt(&tx, "first");
    _ = try backend_storage.putAt(&tx, "second", .{ .string = "updated" }, .{ .expires_at = expires_at + 1 });

    const second = try backend_storage.getAt(&tx, "second") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("updated", second.value.string);
    try testing.expectEqual(1, try backend_storage.size(&tx));
    try testing.expectEqual(1, try backend_storage.getExpirableCount(&tx));
}

test "expired entries are removed when read and no longer counted" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var backend_storage = backend.storage();
    defer backend_storage.deinit();

    var tx = try backend_storage.beginAll();
    defer tx.end();

    _ = try backend_storage.putAt(&tx, "expired", .{ .string = "value" }, .{
        .expires_at = time.nowMs(testing.io) - 1,
    });

    try testing.expect(try backend_storage.getAt(&tx, "expired") == null);
    try testing.expectEqual(0, try backend_storage.size(&tx));
    try testing.expectEqual(0, try backend_storage.getExpirableCount(&tx));
}

test "ending a storage session allows another session to begin" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var backend_storage = backend.storage();
    defer backend_storage.deinit();

    var first = try backend_storage.begin("key");
    _ = try backend_storage.put(&first, .{ .string = "value" }, .{ .expires_at = null });
    first.end();

    var second = try backend_storage.begin("key");
    const stored = try backend_storage.get(&second) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("value", stored.value.string);
    second.end();
}

test "forEach visits every stored entry with its value and expiration" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var backend_storage = backend.storage();
    defer backend_storage.deinit();

    var tx = try backend_storage.beginAll();
    defer tx.end();

    const expires_at = time.nowMs(testing.io) + 60_000;
    _ = try backend_storage.putAt(&tx, "persistent", .{ .string = "one" }, .{ .expires_at = null });
    _ = try backend_storage.putAt(&tx, "expiring", .{ .string = "two" }, .{ .expires_at = expires_at });

    var seen = std.StringHashMap(?time.UnixMs).init(testing.allocator);
    defer seen.deinit();

    try backend_storage.forEach(&tx, &seen, visitCollectExp);

    try testing.expectEqual(2, seen.count());
    try testing.expectEqual(null, seen.get("persistent").?);
    try testing.expectEqual(expires_at, seen.get("expiring").?);
}

test "forEach skips entries that are past their expiration" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var backend_storage = backend.storage();
    defer backend_storage.deinit();

    var tx = try backend_storage.beginAll();
    defer tx.end();

    _ = try backend_storage.putAt(&tx, "expired", .{ .string = "value" }, .{
        .expires_at = time.nowMs(testing.io) - 1,
    });
    _ = try backend_storage.putAt(&tx, "fresh", .{ .string = "value" }, .{ .expires_at = null });

    var seen = std.StringHashMap(?time.UnixMs).init(testing.allocator);
    defer seen.deinit();

    try backend_storage.forEach(&tx, &seen, visitCollectExp);

    try testing.expectEqual(1, seen.count());
    try testing.expect(seen.contains("fresh"));
    try testing.expect(!seen.contains("expired"));
}

fn visitCollectExp(ctx: *anyopaque, key: []const u8, _: object.Object, exp: ?time.UnixMs) anyerror!void {
    const seen: *std.StringHashMap(?time.UnixMs) = @ptrCast(@alignCast(ctx));
    try seen.put(key, exp);
}

test "active expiration releases its storage session on success" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var backend_storage = backend.storage();
    defer backend_storage.deinit();

    var put_tx = try backend_storage.begin("expiring");
    _ = try backend_storage.put(&put_tx, .{ .string = "value" }, .{
        .expires_at = time.nowMs(testing.io) - 1,
    });
    put_tx.end();

    var expiration_tx = try backend_storage.beginAll();
    if (try backend_storage.tryExpireRandom(&expiration_tx)) |key| testing.allocator.free(key);

    expiration_tx.end();

    var next_tx = try backend_storage.begin("expiring");
    try testing.expect(try backend_storage.get(&next_tx) == null);
    next_tx.end();
}
