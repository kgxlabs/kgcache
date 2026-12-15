const std = @import("std");
const testing = std.testing;
const logging = @import("../logger.zig");
const store = @import("../store.zig");
const TestNetwork = @import("test_network.zig");
const ConnectionManager = @import("manager.zig");
const transport = @import("transport.zig");
const ClientWorker = @import("worker.zig");
const connection_testing = @import("testing.zig");

fn init(allocator: std.mem.Allocator, io: std.Io, data_store: *store.Store, manager_transport: ?transport.Interface) !ConnectionManager {
    return ConnectionManager.init(.{ .with_runtime_config = .{
        .params = .{
            .io = io,
            .allocator = allocator,
            .logger = logging.NoopLogger.logger(),
            .data_store = data_store,
            .failure_handler = .{ .context = data_store, .notify = connection_testing.unexpectedWorkerFailure },
            .connection_buffer_size = 1024,
        },
        .options = .{ .capacity_settings = connection_testing.managerSettings(1024), .transport = manager_transport },
    } });
}

test "partial pool startup failure rolls back new workers and preserves the existing pool" {
    const Spawner = struct {
        fn spawn(worker: *ClientWorker) std.Thread.SpawnError!std.Thread {
            if (worker.id() == 2) return error.ThreadQuotaExceeded;
            return std.Thread.spawn(.{}, ClientWorker.threadMain, .{worker});
        }
    };
    var mock = store.MockStore.init();
    var data_store = mock.store();
    var manager = try init(testing.allocator, testing.io, &data_store, null);
    defer manager.deinit() catch unreachable;
    manager._spawn_worker = Spawner.spawn;
    try manager.start(1);
    const first = manager._workers.items[0];
    try testing.expectError(error.ThreadQuotaExceeded, manager.start(2));
    try testing.expectEqual(1, manager._workers.items.len);
    try testing.expectEqual(first, manager._workers.items[0]);
    try testing.expectEqual(1, manager._worker_selector._workers.items.len);
    try testing.expectEqual(1, manager._next_connection_id);
    try manager.start(1);
    const client = try connection_testing.connect(&manager);
    defer client.close(testing.io);
    try connection_testing.send(client, "*1\r\n$4\r\nPING\r\n");
    try connection_testing.expectReply(client, "+PONG\r\n");
}

test "pool startup releases resources on every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, startPool, .{});
}

test "failed registration wake signals supervision and drains the accepted connection" {
    const Poller = @import("poller.zig");
    const Recorder = struct {
        mutex: std.Io.Mutex = .init,
        worker_id: ?ClientWorker.WorkerId = null,
        err: ?anyerror = null,

        fn notify(context: *anyopaque, worker_id: ClientWorker.WorkerId, err: anyerror) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.mutex.lockUncancelable(testing.io);
            defer self.mutex.unlock(testing.io);
            self.worker_id = worker_id;
            self.err = err;
        }
    };
    const Spawner = struct {
        var vtable: Poller.Interface.VTable = undefined;
        var native_vtable: *const Poller.Interface.VTable = undefined;

        fn spawn(worker: *ClientWorker) std.Thread.SpawnError!std.Thread {
            native_vtable = worker._poller.vtable;
            vtable = native_vtable.*;
            vtable.wake = failWake;
            worker._poller.vtable = &vtable;
            return std.Thread.spawn(.{}, ClientWorker.threadMain, .{worker});
        }

        fn failWake(_: *anyopaque) !void {
            return error.TestWakeFailed;
        }
    };
    var mock = store.MockStore.init();
    var data_store = mock.store();
    var logger = logging.TestLogger.init();
    var recorder: Recorder = .{};
    var manager = try init(testing.allocator, testing.io, &data_store, null);
    defer manager.deinit() catch unreachable;
    manager._logger = logger.logger();
    manager._failure_handler = .{ .context = &recorder, .notify = Recorder.notify };
    manager._spawn_worker = Spawner.spawn;
    try manager.start(1);
    const worker = manager._workers.items[0];
    defer {
        worker.requestStop() catch {};
        worker.join();
        worker._poller.vtable = Spawner.native_vtable;
    }

    const client = try connection_testing.connect(&manager);
    defer client.close(testing.io);
    worker.join();
    try testing.expectEqual(error.TestWakeFailed, recorder.err.?);
    try testing.expectEqual(worker.id(), recorder.worker_id.?);
    try testing.expectEqual(0, worker._sessions.count());
    try testing.expectEqual(0, manager._budget.?._connections_used);
    try testing.expectEqual(0, manager._budget.?._buffer_bytes_used);
    try testing.expectEqual(1, logger.recordedEvents().len);
    try testing.expectEqual(error.TestWakeFailed, logger.recordedEvents()[0].source.?);
}

fn startPool(allocator: std.mem.Allocator) !void {
    var mock = store.MockStore.init();
    var data_store = mock.store();
    var manager = try init(allocator, testing.io, &data_store, null);
    defer manager.deinit() catch unreachable;
    try manager.start(2);
}

test "taking refusal counts starts a fresh count for each reason" {
    const Counts = ConnectionManager.RefusalCounters.Counts;
    var counters: ConnectionManager.RefusalCounters = .{};
    counters.record(.max_clients);
    counters.record(.buffer_limit);
    counters.record(.buffer_limit);
    counters.record(.no_worker_capacity);
    try testing.expectEqual(Counts.init(.{
        .max_clients = 1,
        .buffer_limit = 2,
        .no_worker_capacity = 1,
    }), counters.take());
    try testing.expectEqual(Counts.initFill(0), counters.take());
}

test "registration refusal and ID exhaustion close streams and return server reservations" {
    const Sender = struct {
        network: *TestNetwork,
        manager: *ConnectionManager,
        calls: usize = 0,

        fn sendOnce(ptr: ?*anyopaque, fd: std.Io.net.Socket.Handle, bytes: []const u8) transport.WriteError!usize {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.calls += 1;
            testing.expectEqualStrings("-ERR server at capacity\r\n", bytes) catch unreachable;
            testing.expectEqual(@as(usize, @intCast(fd - 1)), self.network.close_calls.load(.acquire)) catch unreachable;
            if (self.manager._budget) |*budget| {
                testing.expectEqual(0, budget._connections_used) catch unreachable;
                testing.expectEqual(0, budget._buffer_bytes_used) catch unreachable;
            }

            return switch (self.calls) {
                1 => 1,
                2 => error.WouldBlock,
                3 => error.Interrupted,
                else => unreachable,
            };
        }
    };
    var network = TestNetwork.init(testing.io, 0);
    var mock = store.MockStore.init();
    var data_store = mock.store();
    var manager: ConnectionManager = undefined;
    var sender: Sender = .{ .network = &network, .manager = &manager };
    var vtable = (try transport.init()).vtable.*;
    vtable.sendOnce = Sender.sendOnce;
    manager = try init(testing.allocator, network.io(), &data_store, .{ .ptr = &sender, .vtable = &vtable });
    defer manager.deinit() catch unreachable;
    const Outcome = ConnectionManager.AdmissionOutcome;
    try testing.expectEqual(Outcome{ .refused = .no_worker_capacity }, try manager.register(TestNetwork.stream(1), null));
    try testing.expectEqual(1, sender.calls);
    try testing.expectEqual(1, network.close_calls.load(.acquire));
    try manager.start(1);
    manager._workers.items[0].closeAdmission();
    manager._next_connection_id = std.math.maxInt(i64);
    try testing.expectEqual(Outcome{ .refused = .no_worker_capacity }, try manager.register(TestNetwork.stream(2), null));
    try testing.expectEqual(2, sender.calls);
    try testing.expectEqual(2, network.close_calls.load(.acquire));
    for (3..5) |handle| {
        try testing.expectError(error.ConnectionIdExhausted, manager.register(TestNetwork.stream(handle), null));
    }
    try testing.expectEqual(@as(u64, std.math.maxInt(i64)) + 1, manager._next_connection_id);
    try testing.expectEqual(0, manager._budget.?._connections_used);
    try testing.expectEqual(0, manager._budget.?._buffer_bytes_used);
    try testing.expectEqual(4, network.close_calls.load(.acquire));
    try testing.expectEqual(2, sender.calls);
    try manager.deinit();
    try testing.expectEqual(Outcome{ .refused = .no_worker_capacity }, try manager.register(TestNetwork.stream(5), null));
    try testing.expectEqual(3, sender.calls);
    try testing.expectEqual(5, network.close_calls.load(.acquire));
}

test "server budget refusal preserves the active session" {
    const Case = struct { reason: ConnectionManager.RefusalReason, reply: []const u8 };
    for ([_]Case{
        .{ .reason = .max_clients, .reply = "-ERR max number of clients reached\r\n" },
        .{ .reason = .buffer_limit, .reply = "-ERR server at capacity\r\n" },
    }) |case| {
        var mock = store.MockStore.init();
        var data_store = mock.store();
        var manager = try init(testing.allocator, testing.io, &data_store, null);
        defer manager.deinit() catch unreachable;
        const limits = &manager._capacity_settings.?.server_limits;
        switch (case.reason) {
            .max_clients => limits.max_connections = 1,
            .buffer_limit => limits.max_buffer_bytes = 2 * manager._capacity_settings.?.worker_limits.initial_buffer_bytes - 1,
            .no_worker_capacity => unreachable,
        }
        try manager.start(1);
        const client = try connection_testing.connect(&manager);
        defer client.close(testing.io);
        try connection_testing.send(client, "*1\r\n$4\r\nPING\r\n");
        try connection_testing.expectReply(client, "+PONG\r\n");
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try address.listen(testing.io, .{ .reuse_address = true });
        defer listener.deinit(testing.io);
        const refused = try listener.socket.address.connect(testing.io, .{ .mode = .stream });
        defer refused.close(testing.io);
        try testing.expectEqual(ConnectionManager.AdmissionOutcome{ .refused = case.reason }, try manager.register(try listener.accept(testing.io), null));
        try connection_testing.expectReply(refused, case.reply);
        var buffer: [1]u8 = undefined;
        const message = try refused.socket.receiveTimeout(testing.io, &buffer, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });
        try testing.expectEqual(0, message.data.len);
        try connection_testing.send(client, "*1\r\n$4\r\nPING\r\n");
        try connection_testing.expectReply(client, "+PONG\r\n");
    }
}

test "one worker serves another session during backpressure and joins on shutdown" {
    const DefaultStorage = @import("../storage/default_storage.zig");
    const PersistenceState = @import("../persistence_state.zig");
    const persistence = @import("../persistence.zig");
    const Shutdown = struct {
        manager: *ConnectionManager,
        done: std.Io.Event = .unset,
        result: anyerror!void = error.Unexpected,

        fn run(self: *@This()) void {
            self.result = self.manager.deinit();
            self.done.set(testing.io);
        }
    };

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var kgc = try persistence.KgcPersistence.init(testing.io, testing.allocator, &persistence_state, "connection-blocked-writer.kgc");
    var memory_store = store.MemoryStore.init(testing.allocator, &.{backend.storage()}, kgc.snapshot(), null);
    var data_store = memory_store.store();
    defer data_store.deinit();
    const value = try testing.allocator.alloc(u8, 512 * 1024);
    defer testing.allocator.free(value);
    @memset(value, 'x');
    _ = try data_store.set(.{ .key = "fruit", .value = value, .condition = null, .expires_at = null, .response = null }, 0);

    var test_logger = logging.TestLogger.init();
    var manager = try ConnectionManager.init(.{ .default = .{
        .io = testing.io,
        .allocator = testing.allocator,
        .logger = test_logger.logger(),
        .data_store = &data_store,
        .failure_handler = .{ .context = &data_store, .notify = connection_testing.unexpectedWorkerFailure },
        .connection_buffer_size = 128,
    } });
    manager._capacity_settings = connection_testing.managerSettings(128);
    var stopped = false;
    defer if (!stopped) manager.deinit() catch {};
    try manager.start(1);

    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(testing.io, .{ .reuse_address = true });
    defer listener.deinit(testing.io);
    const client = try listener.socket.address.connect(testing.io, .{ .mode = .stream });
    var client_open = true;
    defer if (client_open) client.close(testing.io);
    const receive_capacity: c_int = 4096;
    try std.posix.setsockopt(client.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVBUF, std.mem.asBytes(&receive_capacity));
    const server_stream = try listener.accept(testing.io);
    const send_capacity: c_int = 4096;
    std.posix.setsockopt(server_stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDBUF, std.mem.asBytes(&send_capacity)) catch |err| {
        server_stream.close(testing.io);
        return err;
    };
    try testing.expectEqual(ConnectionManager.AdmissionOutcome.accepted, try manager.register(server_stream, null));

    const observer = try listener.socket.address.connect(testing.io, .{ .mode = .stream });
    defer observer.close(testing.io);
    try testing.expectEqual(ConnectionManager.AdmissionOutcome.accepted, try manager.register(try listener.accept(testing.io), null));

    var request_writer = client.writer(testing.io, &.{});
    try request_writer.interface.writeAll("*2\r\n$3\r\nGET\r\n$5\r\nfruit\r\n*2\r\n$3\r\nDEL\r\n$5\r\nfruit\r\n");
    try request_writer.interface.flush();

    // Read only the header. The 512 KiB body cannot fit in these socket buffers.
    var header: ["$524288\r\n".len]u8 = undefined;
    var received: usize = 0;
    const read_deadline: std.Io.Timeout = .{ .deadline = .fromNow(testing.io, .{ .raw = .fromSeconds(3), .clock = .awake }) };
    while (received < header.len) {
        const message = try client.socket.receiveTimeout(testing.io, header[received..], read_deadline);
        if (message.data.len == 0) return error.PrematureReplyEnd;
        received += message.data.len;
    }
    try testing.expectEqualStrings("$524288\r\n", &header);

    // Another connection still acquires storage and finishes its reply.
    var observer_writer = observer.writer(testing.io, &.{});
    try observer_writer.interface.writeAll("*1\r\n$6\r\nDBSIZE\r\n");
    try observer_writer.interface.flush();
    var observer_reply: [4]u8 = undefined;
    received = 0;
    while (received < observer_reply.len) {
        const message = try observer.socket.receiveTimeout(testing.io, observer_reply[received..], read_deadline);
        if (message.data.len == 0) return error.PrematureReplyEnd;
        received += message.data.len;
    }
    try testing.expectEqualStrings(":1\r\n", &observer_reply);

    var shutdown: Shutdown = .{ .manager = &manager };
    const thread = try std.Thread.spawn(.{}, Shutdown.run, .{&shutdown});
    const finished_in_time = finished: {
        shutdown.done.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch {
            // Release a stuck writer so a regression fails without hanging the suite.
            client.close(testing.io);
            client_open = false;
            break :finished false;
        };
        break :finished true;
    };
    thread.join();
    stopped = true;
    try testing.expect(finished_in_time);
    try shutdown.result;
    try manager.deinit();

    try testing.expectEqual(1, try data_store.dbsize(0));
    try testing.expectEqual(0, test_logger.recordedEvents().len);
}

test "a pooled worker reuses its thread while sessions keep unique IDs and actual endpoints" {
    const socket_metadata = @import("socket_metadata.zig");
    var mock = store.MockStore.init();
    var data_store = mock.store();
    var manager = try init(testing.allocator, testing.io, &data_store, null);
    defer manager.deinit() catch unreachable;
    try manager.start(1);
    const worker = manager._workers.items[0];
    const cases = [_]struct { wildcard: std.Io.net.IpAddress, loopback: std.Io.net.IpAddress }{
        .{ .wildcard = .{ .ip4 = .unspecified(0) }, .loopback = .{ .ip4 = .loopback(0) } },
        .{ .wildcard = .{ .ip6 = .unspecified(0) }, .loopback = .{ .ip6 = .loopback(0) } },
    };
    for (cases, 1..) |case, expected_id| {
        var listener = try case.wildcard.listen(testing.io, .{ .reuse_address = true });
        defer listener.deinit(testing.io);
        var target = case.loopback;
        target.setPort(listener.socket.address.getPort());
        {
            const client = try target.connect(testing.io, .{ .mode = .stream });
            defer client.close(testing.io);
            const peer = try socket_metadata.localEndpoint(testing.io, client.socket.handle);
            const before = std.Io.Clock.awake.now(testing.io);
            const accepted = try listener.accept(testing.io);
            try testing.expectEqual(ConnectionManager.AdmissionOutcome.accepted, try manager.register(accepted, null));
            try connection_testing.send(client, "*1\r\n$4\r\nPING\r\n");
            try connection_testing.expectReply(client, "+PONG\r\n");
            var snapshots = try manager._registry.snapshotLive(testing.io, testing.allocator);
            defer snapshots.deinit();
            try testing.expectEqual(1, snapshots.items.len);
            const snapshot = snapshots.items[0];
            try testing.expectEqual(expected_id, snapshot.id);
            try testing.expectEqual(accepted.socket.handle, snapshot.descriptor);
            try testing.expect(snapshot.peer_endpoint.eql(&peer));
            try testing.expect(snapshot.local_endpoint.eql(&target));
            try testing.expect(!snapshot.local_endpoint.eql(&listener.socket.address));
            try testing.expect(snapshot.registered_at.nanoseconds >= before.nanoseconds);
            try testing.expect(snapshot.registered_at.nanoseconds <= snapshot.sampled_at.nanoseconds);
        }
        const deadline = std.Io.Clock.awake.now(testing.io).addDuration(.fromSeconds(3));
        while (true) {
            var snapshots = try manager._registry.snapshotLive(testing.io, testing.allocator);
            defer snapshots.deinit();
            if (snapshots.items.len == 0) break;
            if (std.Io.Clock.awake.now(testing.io).nanoseconds >= deadline.nanoseconds) return error.SessionNotRemoved;
            try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
        }
        try testing.expectEqual(1, manager._workers.items.len);
        try testing.expectEqual(worker, manager._workers.items[0]);
    }
    try manager.deinit();
    try manager.deinit();
    try testing.expect(manager.isClosed());
}
