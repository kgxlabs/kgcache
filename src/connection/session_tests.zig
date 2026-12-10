const std = @import("std");
const ClientSession = @import("session.zig");
const ClientRegistry = @import("client_registry.zig");
const store = @import("../store.zig");
const logging = @import("../logger.zig");

test "buffer allocation failure is reported once without closing the borrowed stream" {
    const CloseRecorder = struct {
        calls: usize = 0,

        fn close(userdata: ?*anyopaque, handles: []const std.Io.net.Socket.Handle) void {
            const self: *@This() = @ptrCast(@alignCast(userdata));
            self.calls += handles.len;
        }
    };

    var close_recorder: CloseRecorder = .{};
    var io_vtable = std.testing.io.vtable.*;
    io_vtable.netClose = CloseRecorder.close;
    const io: std.Io = .{
        .userdata = &close_recorder,
        .vtable = &io_vtable,
    };

    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = 0,
    });
    var test_logger = logging.TestLogger.init();
    var unused_store: store.Store = undefined;

    var registry = ClientRegistry.init(io, std.testing.allocator);
    defer registry.deinit();
    try std.testing.expectError(error.OutOfMemory, ClientSession.init(.{
        .io = io,
        .logger = test_logger.logger(),
        .stream = .{ .socket = .{ .handle = 1, .address = .{ .ip4 = .loopback(40000) } } },
        .local_endpoint = .{ .ip4 = .loopback(6379) },
        .id = 1,
        .registry = &registry,
        .store = &unused_store,
        .allocator = failing_allocator.allocator(),
        .buffer_size = 1024,
    }));

    const events = test_logger.recordedEvents();
    try std.testing.expectEqual(1, events.len);
    try std.testing.expectEqual(logging.TestLogger.Event.Kind.err, events[0].kind);
    try std.testing.expectEqual(error.OutOfMemory, events[0].source.?);
    try std.testing.expectEqual(0, close_recorder.calls);
}
