const std = @import("std");
const ClientState = @import("client_state.zig");
pub const Registry = @import("client_registry.zig");

pub fn init(registry: *Registry, id: u64) ClientState {
    return ClientState.init(.{ .live = .{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .registry = registry,
        .metadata = .{
            .id = id,
            .peer_endpoint = .{ .ip4 = .loopback(40000) },
            .local_endpoint = .{ .ip4 = .loopback(6379) },
            .descriptor = 7,
            .registered_at = .fromNanoseconds(10_500_000_000),
        },
    } });
}
