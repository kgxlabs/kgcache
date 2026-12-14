const std = @import("std");
const builtin = @import("builtin");
const Posix = @import("process_resource/posix.zig");

pub const Interface = @import("process_resource/interface.zig");

pub fn init() error{UnsupportedPlatform}!Interface {
    return switch (builtin.os.tag) {
        .linux, .macos => .{ .vtable = &Posix.vtable },
        else => error.UnsupportedPlatform,
    };
}

test "native process resource reads open file limits" {
    const resource = init() catch return error.SkipZigTest;
    const limits = try resource.readLimits(.open_files);
    try std.testing.expect(limits.soft <= limits.hard);

    switch (builtin.os.tag) {
        .macos => try std.testing.expect(limits.platform_ceiling != null),
        .linux => try std.testing.expectEqual(null, limits.platform_ceiling),
        else => unreachable,
    }
}
