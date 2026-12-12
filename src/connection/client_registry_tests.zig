const std = @import("std");
const testing = std.testing;
const ClientRegistry = @import("client_registry.zig");
const ClientState = @import("client_state.zig");
const protocol = @import("../protocol.zig");
const connection_testing = @import("testing.zig");

test "live snapshots own reports after label replacement and client destruction" {
    var snapshots = captured: {
        var registry = ClientRegistry.init(testing.io, testing.allocator);
        defer registry.deinit();
        var first = connection_testing.initLiveClient(&registry, 1);
        defer first.deinit();
        var second = connection_testing.initLiveClient(&registry, 2);
        defer second.deinit();
        try registry.register(&first);
        defer registry.unregister(1);
        try registry.register(&second);
        defer registry.unregister(2);
        first.selectDb(2);
        first.selectResp(protocol.Resp3.resp());
        first.recordDispatch("client|list");
        try first.setLibraryInfo(.lib_name, "First");
        try second.setLibraryInfo(.lib_name, "Second");
        try second.setLibraryInfo(.lib_ver, "V2");
        var owned = try first.snapshotLive(testing.io, testing.allocator);
        errdefer owned.deinit();
        try expectUnlocked(&registry, &.{ &first, &second });
        try first.setLibraryInfo(.lib_name, "Replaced");
        try second.setLibraryInfo(.lib_name, "");
        break :captured owned;
    };
    defer snapshots.deinit();
    try testing.expectEqual(2, snapshots.items.len);
    for (snapshots.items) |snapshot| {
        switch (snapshot.id) {
            1 => {
                try testing.expectEqual(2, snapshot.report.values.db_index);
                try testing.expectEqual(protocol.Resp.Version.resp3, snapshot.report.values.resp);
                try testing.expectEqualStrings("client|list", snapshot.report.values.last_command);
                try testing.expectEqual(1, snapshot.report.values.total_cmds);
                try testing.expectEqualStrings("First", snapshot.report.values.lib_name);
            },
            2 => {
                try testing.expectEqualStrings("Second", snapshot.report.values.lib_name);
                try testing.expectEqualStrings("V2", snapshot.report.values.lib_ver);
            },
            else => return error.UnexpectedClientId,
        }
    }
}

test "registry rejects detached and duplicate clients and excludes unregistered clients" {
    var registry = ClientRegistry.init(testing.io, testing.allocator);
    defer registry.deinit();
    var first = connection_testing.initLiveClient(&registry, 1);
    defer first.deinit();
    var duplicate = connection_testing.initLiveClient(&registry, 1);
    defer duplicate.deinit();
    var detached = ClientState.init(.detached);
    defer detached.deinit();
    try testing.expectError(error.MissingConnectionContext, registry.register(&detached));
    try registry.register(&first);
    try first.setLibraryInfo(.lib_name, "original");
    try testing.expectError(error.DuplicateConnectionId, registry.register(&duplicate));
    var before = try registry.snapshotLive(testing.io, testing.allocator);
    defer before.deinit();
    try testing.expectEqual(1, before.items.len);
    try testing.expectEqualStrings("original", before.items[0].report.values.lib_name);
    registry.unregister(1);
    var after = try registry.snapshotLive(testing.io, testing.allocator);
    defer after.deinit();
    try testing.expectEqual(0, after.items.len);
}

test "live snapshots release partial rows and all locks on every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, snapshotAllocation, .{});
}

fn snapshotAllocation(allocator: std.mem.Allocator) !void {
    var registry = ClientRegistry.init(testing.io, testing.allocator);
    defer registry.deinit();
    var first = connection_testing.initLiveClient(&registry, 1);
    defer first.deinit();
    var second = connection_testing.initLiveClient(&registry, 2);
    defer second.deinit();
    try registry.register(&first);
    defer registry.unregister(1);
    try registry.register(&second);
    defer registry.unregister(2);
    try first.setLibraryInfo(.lib_name, "First");
    try second.setLibraryInfo(.lib_name, "Second");
    defer expectUnlocked(&registry, &.{ &first, &second }) catch unreachable;
    var snapshots = try first.snapshotLive(testing.io, allocator);
    defer snapshots.deinit();
    try testing.expectEqual(2, snapshots.items.len);
}

fn expectUnlocked(registry: *ClientRegistry, clients: []const *ClientState) !void {
    var tx = registry._lock.tryBegin() orelse return error.RegistryLockStillHeld;
    tx.end();
    for (clients) |client| {
        tx = client._live_connection.?.report._lock.tryBegin() orelse return error.ReportLockStillHeld;
        tx.end();
    }
}

test "current snapshots retain connection metadata and labels after client destruction" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var snapshot = captured: {
        var registry = ClientRegistry.init(testing.io, testing.allocator);
        defer registry.deinit();
        var client = connection_testing.initLiveClient(&registry, 42);
        defer client.deinit();
        try client.setLibraryInfo(.lib_name, "test-library");
        client.selectDb(7);
        client.selectResp(protocol.Resp3.resp());
        client.recordRead(testing.io, 12);
        client.recordWrite(testing.io, 34);
        client.recordDispatch("client|info");
        break :captured try client.snapshotCurrent(testing.io, arena.allocator());
    };
    defer snapshot.deinit();
    try testing.expectEqual(42, snapshot.id);
    try testing.expectEqual(7, snapshot.descriptor);
    const peer: std.Io.net.IpAddress = .{ .ip4 = .loopback(40000) };
    const local: std.Io.net.IpAddress = .{ .ip4 = .loopback(6379) };
    try testing.expect(snapshot.peer_endpoint.eql(&peer));
    try testing.expect(snapshot.local_endpoint.eql(&local));
    try testing.expectEqual(std.Io.Timestamp.fromNanoseconds(10_500_000_000), snapshot.registered_at);
    try testing.expect(snapshot.sampled_at.nanoseconds >= snapshot.report.values.last_activity.nanoseconds);
    try testing.expectEqual(7, snapshot.report.values.db_index);
    try testing.expectEqual(protocol.Resp.Version.resp3, snapshot.report.values.resp);
    try testing.expectEqualStrings("test-library", snapshot.report.values.lib_name);
    try testing.expectEqualStrings("client|info", snapshot.report.values.last_command);
    try testing.expectEqual(12, snapshot.report.values.total_net_in);
    try testing.expectEqual(34, snapshot.report.values.total_net_out);
}

test "live snapshots remain owned while registry membership and labels change" {
    const Churn = struct {
        registry: *ClientRegistry,
        client: *ClientState,
        started: std.Io.Event = .unset,
        proceed: std.Io.Event = .unset,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.started.set(testing.io);
            self.proceed.waitUncancelable(testing.io);
            self.update() catch |err| {
                self.failure = err;
            };
        }

        fn update(self: *@This()) !void {
            for (0..100) |_| {
                var transient = connection_testing.initLiveClient(self.registry, 2);
                defer transient.deinit();
                try self.registry.register(&transient);
                defer self.registry.unregister(2);
                try self.client.setLibraryInfo(.lib_name, "LongerLibrary");
                try self.client.setLibraryInfo(.lib_name, "A");
            }
        }
    };
    var registry = ClientRegistry.init(testing.io, testing.allocator);
    defer registry.deinit();
    var client = connection_testing.initLiveClient(&registry, 1);
    defer client.deinit();
    try registry.register(&client);
    defer registry.unregister(1);
    try client.setLibraryInfo(.lib_name, "A");
    var churn: Churn = .{ .registry = &registry, .client = &client };
    const thread = try std.Thread.spawn(.{}, Churn.run, .{&churn});
    var joined = false;
    defer if (!joined) {
        churn.proceed.set(testing.io);
        thread.join();
    };
    churn.started.waitUncancelable(testing.io);
    var retained = try registry.snapshotLive(testing.io, testing.allocator);
    defer retained.deinit();
    churn.proceed.set(testing.io);
    for (0..100) |_| {
        var snapshots = try registry.snapshotLive(testing.io, testing.allocator);
        defer snapshots.deinit();
        try testing.expect(snapshots.items.len >= 1 and snapshots.items.len <= 2);
        var found = false;
        for (snapshots.items) |snapshot| {
            if (snapshot.id != 1) continue;
            found = true;
            const name = snapshot.report.values.lib_name;
            try testing.expect(std.mem.eql(u8, name, "A") or std.mem.eql(u8, name, "LongerLibrary"));
        }
        try testing.expect(found);
    }
    thread.join();
    joined = true;
    if (churn.failure) |err| return err;
    try testing.expectEqual(1, retained.items.len);
    try testing.expectEqualStrings("A", retained.items[0].report.values.lib_name);
}
