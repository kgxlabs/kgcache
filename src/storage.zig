pub const Interface = @import("storage/interface.zig");
pub const DefaultStorage = @import("storage/default_storage.zig");
pub const NotifierStorage = @import("storage/notifier_storage.zig");
const concurrent_map = @import("storage/concurrent_map.zig");
const shard_storage = @import("storage/shard_storage.zig");

pub const ComparisonStorage = concurrent_map.ConcurrentMap(shard_storage.ShardStorage(shard_storage.TtlIndex));
