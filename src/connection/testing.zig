const std = @import("std");
const Manager = @import("manager.zig");
const Session = @import("session.zig");
const CapacityCalculator = @import("capacity.zig");
const ClientState = @import("client_state.zig");
const ClientRegistry = @import("client_registry.zig");

pub fn unexpectedWorkerFailure(_: *anyopaque, worker_id: Manager.WorkerId, err: anyerror) void {
    std.debug.panic("worker {d}: unexpected failure: {s}", .{ worker_id, @errorName(err) });
}

pub fn initLiveClient(registry: *ClientRegistry, id: u64) ClientState {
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

pub fn capacityConfig() CapacityCalculator.Config {
    return .{
        .utilization_target = 0.8,
        .occupancy_tau_ns = .fromMilliseconds(100),
        .ready_target_ns = .fromMilliseconds(5),
        .ready_peak_tau_ns = .fromMilliseconds(100),
        .ready_close_limit_ns = .fromMilliseconds(20),
        .ready_reopen_limit_ns = .fromMilliseconds(10),
        .setup_wait_limit_ns = .fromMilliseconds(100),
        .uninterrupted_work_limit_ns = .fromMilliseconds(20),
        .setup_horizon_ns = .fromMilliseconds(100),
        .initial_setup_cost_ns = .fromMilliseconds(1),
        .setup_sample_weight = 0.1,
        .min_closed_time_ns = .fromMilliseconds(100),
        .recovery_window_ns = .fromMilliseconds(50),
    };
}

pub fn managerSettings(buffer_size: usize) Manager.CapacitySettings {
    return .{
        .calculator = capacityConfig(),
        .worker_limits = .{
            .queue_limit = 32,
            .connection_limit = 32,
            .unfinished_setup_limit = 32,
            .buffer_limit_bytes = 8 * 1024 * 1024,
            .initial_buffer_bytes = Session.initialBufferCapacity(buffer_size),
        },
        .server_limits = .{ .max_connections = 64, .max_buffer_bytes = 16 * 1024 * 1024 },
        .scheduling = .{
            .setup_attempts_per_pass = 8,
            .process_calls_per_pass = 8,
            .session_processing_budget = .{
                .max_commands = 16,
                .max_read_bytes = 64 * 1024,
                .max_write_bytes = 64 * 1024,
                .max_duration_ns = .fromMilliseconds(5),
            },
        },
    };
}

pub fn connect(manager: *Manager) !std.Io.net.Stream {
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    errdefer client.close(io);
    try std.testing.expectEqual(Manager.AdmissionOutcome.accepted, try manager.register(try listener.accept(io), null));
    return client;
}

pub fn send(client: std.Io.net.Stream, request: []const u8) !void {
    var writer = client.writer(std.testing.io, &.{});
    try writer.interface.writeAll(request);
    try writer.interface.flush();
}

pub fn expectReply(client: std.Io.net.Stream, expected: []const u8) !void {
    var buffer: [256]u8 = undefined;
    const deadline: std.Io.Timeout = .{ .deadline = .fromNow(std.testing.io, .{ .raw = .fromSeconds(3), .clock = .awake }) };
    var received: usize = 0;
    while (received < expected.len) {
        const message = try client.socket.receiveTimeout(std.testing.io, buffer[received..expected.len], deadline);
        if (message.data.len == 0) return error.PrematureReplyEnd;
        received += message.data.len;
    }
    try std.testing.expectEqualStrings(expected, buffer[0..received]);
}
