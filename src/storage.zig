const std = @import("std");
pub const Interface = @import("storage/interface.zig");
pub const DefaultStorage = @import("storage/default_storage.zig");
pub const NotifierStorage = @import("storage/notifier_storage.zig");
const concurrent_map = @import("storage/concurrent_map.zig");
const ShardStorage = @import("storage/shard_storage.zig");

pub const ConcurrentStorage = concurrent_map.ConcurrentMap(ShardStorage);

pub const ServerStorage = ConcurrentStorage;

pub fn init(io: std.Io, allocator: std.mem.Allocator, shard_count: usize) !ServerStorage {
    if (ServerStorage == DefaultStorage) {
        if (shard_count != 1) return error.DefaultStorageRequiresOneShard;
        return DefaultStorage.init(io, allocator);
    }

    return ServerStorage.init(io, allocator, shard_count);
}
