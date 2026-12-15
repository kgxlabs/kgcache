const std = @import("std");
const builtin = @import("builtin");

pub const Interface = @import("poller/interface.zig");
pub const EPoller = @import("poller/epoller.zig");
pub const KqueuePoller = @import("poller/kqueuepoller.zig");

// Each worker owns the interrupt socket pair in addition to its native poller.
pub const descriptors_per_worker = 2 + switch (builtin.os.tag) {
    .linux => 2, // epoll and eventfd
    .macos => 1, // kqueue
    else => 0,
};

pub fn init(allocator: std.mem.Allocator) !Interface {
    return switch (builtin.os.tag) {
        .linux => Interface.init(EPoller, allocator),
        .macos => Interface.init(KqueuePoller, allocator),
        else => error.UnsupportedPlatform,
    };
}

pub fn deinit(poller: *Interface) void {
    poller.deinit();
}

test "native poller consumes a wake and keeps a shutdown interrupt pending" {
    var poller = try init(std.testing.allocator);
    defer poller.deinit();
    var events: Interface.EventBuffer = undefined;
    try std.testing.expectEqual(0, (try poller.wait(&events, 0)).len);

    try poller.wake();
    try poller.wake();
    try std.testing.expectEqualSlices(Interface.Event, &.{.worker_notified}, try poller.wait(&events, 0));
    try std.testing.expectEqual(0, (try poller.wait(&events, 0)).len);

    poller.interruptWait();
    poller.interruptWait();
    for (0..2) |_| {
        try std.testing.expectEqualSlices(Interface.Event, &.{.worker_notified}, try poller.wait(&events, 0));
    }
}
