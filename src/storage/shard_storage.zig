const std = @import("std");
const Storage = @import("interface.zig");
const object = @import("../object.zig");
const entry = @import("../entry.zig");
const time = @import("../time.zig");

pub fn ShardStorage(comptime Index: type) type {
    return struct {
        const Self = @This();

        // The data map owns the key bytes and values. The TTL index borrows each stored key.
        data: std.StringHashMapUnmanaged(object.Object) = .empty,
        ttl_index: Index = .{},

        pub fn size(self: *const Self) usize {
            return self.data.count();
        }

        pub fn expirationCount(self: *const Self) usize {
            return self.ttl_index.count();
        }

        pub fn keyAtRank(self: *const Self, rank: usize) []const u8 {
            return self.ttl_index.keyAtRank(rank);
        }

        fn deadline(self: *const Self, key: []const u8) ?time.UnixMs {
            if (self.expirationCount() == 0) return null;
            return self.ttl_index.get(key);
        }

        pub fn getExp(self: *const Self, key: []const u8) ?entry.ObjectExpiration {
            const expires_at = self.deadline(key) orelse return null;
            return .{ .key = self.data.getKey(key).?, .expires_at = expires_at };
        }

        pub fn get(self: *Self, allocator: std.mem.Allocator, io: std.Io, key: []const u8) ?entry.Object {
            const value = self.data.get(key) orelse return null;
            if (self.removeIfExpired(allocator, io, key)) return null;

            return .{ .value = value, .exp_index = null };
        }

        // Reserve before publishing either entry. Failure may leave extra capacity.
        pub fn put(self: *Self, allocator: std.mem.Allocator, key: []const u8, value: object.Object, options: Storage.PutOptions) !entry.Object {
            var owned = try object.Owned.clone(allocator, value);
            errdefer owned.deinit();

            const existing = self.data.getEntry(key);
            const canonical_key = if (existing) |item| item.key_ptr.* else try allocator.dupe(u8, key);
            errdefer if (existing == null) allocator.free(canonical_key);

            if (existing == null) {
                try self.data.ensureUnusedCapacity(allocator, 1);
            }

            if (options.expires_at) |expires_at| {
                if (self.deadline(canonical_key) == null) try self.ttl_index.reserveOne(allocator);
                self.ttl_index.putAssumeCapacity(canonical_key, expires_at);
            } else if (!options.keepttl) {
                self.ttl_index.remove(canonical_key);
            }

            if (existing) |item| {
                var old: object.Owned = .{ .allocator = allocator, .value = item.value_ptr.* };
                item.value_ptr.* = owned.value;
                old.deinit();
            } else {
                self.data.putAssumeCapacityNoClobber(canonical_key, owned.value);
            }

            return .{ .value = owned.value, .exp_index = null };
        }

        pub fn setExp(self: *Self, allocator: std.mem.Allocator, key: []const u8, expires_at: ?time.UnixMs) !entry.ObjectExpiration {
            const canonical_key = self.data.getKey(key) orelse return error.KeyNotFound;
            const previous = self.deadline(canonical_key);
            if (expires_at) |new_deadline| {
                if (previous == null) try self.ttl_index.reserveOne(allocator);
                self.ttl_index.putAssumeCapacity(canonical_key, new_deadline);
                return .{ .key = canonical_key, .expires_at = new_deadline };
            }

            const removed = previous orelse return error.NoExpiration;
            self.clearExp(canonical_key);
            return .{ .key = canonical_key, .expires_at = removed };
        }

        pub fn clearExp(self: *Self, key: []const u8) void {
            self.ttl_index.remove(key);
        }

        pub fn remove(self: *Self, allocator: std.mem.Allocator, key: []const u8) void {
            self.clearExp(key);
            const removed = self.data.fetchRemove(key) orelse return;
            var owned: object.Owned = .{ .allocator = allocator, .value = removed.value };
            owned.deinit();
            allocator.free(removed.key);
        }

        pub fn removeIfExpired(self: *Self, allocator: std.mem.Allocator, io: std.Io, key: []const u8) bool {
            const expires_at = self.deadline(key) orelse return false;
            if (!time.isPastTime(io, expires_at)) return false;
            self.remove(allocator, key);
            return true;
        }

        // Visitor arguments borrow storage. Mutating the shard invalidates the iterator.
        pub fn forEach(self: *const Self, io: std.Io, ctx: *anyopaque, visit: Storage.Visitor) !void {
            var it = self.data.iterator();
            while (it.next()) |item| {
                const expires_at = self.deadline(item.key_ptr.*);
                if (expires_at) |ts| {
                    if (time.isPastTime(io, ts)) continue;
                }

                try visit(ctx, item.key_ptr.*, item.value_ptr.*, expires_at);
            }
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.ttl_index.deinit(allocator);
            var it = self.data.iterator();
            while (it.next()) |item| {
                var owned: object.Owned = .{ .allocator = allocator, .value = item.value_ptr.* };
                owned.deinit();
                allocator.free(item.key_ptr.*);
            }

            self.data.deinit(allocator);
        }
    };
}

pub const TtlIndex = struct {
    entries: std.array_hash_map.String(time.UnixMs) = .empty,

    pub fn count(self: *const TtlIndex) usize {
        return self.entries.count();
    }

    pub fn get(self: *const TtlIndex, key: []const u8) ?time.UnixMs {
        return self.entries.get(key);
    }

    pub fn reserveOne(self: *TtlIndex, allocator: std.mem.Allocator) !void {
        try self.entries.ensureUnusedCapacity(allocator, 1);
    }

    pub fn putAssumeCapacity(self: *TtlIndex, canonical_key: []const u8, deadline: time.UnixMs) void {
        self.entries.putAssumeCapacity(canonical_key, deadline);
    }

    pub fn remove(self: *TtlIndex, key: []const u8) void {
        _ = self.entries.swapRemove(key);
    }

    // A dense index maps each rank to exactly one live TTL key.
    pub fn keyAtRank(self: *const TtlIndex, rank: usize) []const u8 {
        return self.entries.keys()[rank];
    }

    pub fn deinit(self: *TtlIndex, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
    }
};
