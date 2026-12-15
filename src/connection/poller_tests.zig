const std = @import("std");
const builtin = @import("builtin");
const Poller = @import("poller.zig");
const native = @import("poller/native.zig");
const testing = std.testing;
const posix = std.posix;

const SocketPair = struct {
    server: posix.fd_t,
    peer: posix.fd_t,

    fn init() !SocketPair {
        var pair: [2]posix.fd_t = undefined;
        _ = try native.check(std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &pair));
        const self: SocketPair = .{ .server = pair[0], .peer = pair[1] };
        errdefer self.deinit();
        try native.setNonblocking(self.peer);
        return self;
    }

    fn deinit(self: SocketPair) void {
        _ = std.c.close(self.server);
        _ = std.c.close(self.peer);
    }

    fn stream(self: SocketPair) std.Io.net.Stream {
        return .{ .socket = .{ .handle = self.server, .address = .{ .ip4 = .loopback(0) } } };
    }
};

fn send(fd: posix.fd_t, bytes: []const u8) !void {
    const count = std.c.write(fd, bytes.ptr, bytes.len);
    _ = try native.check(@intCast(count));
    try testing.expectEqual(bytes.len, @as(usize, @intCast(count)));
}

fn receive(fd: posix.fd_t, bytes: []u8) !usize {
    return @intCast(try native.check(@intCast(std.c.read(fd, bytes.ptr, bytes.len))));
}

fn readyFor(events: []const Poller.Interface.Event, token: u64) !Poller.Interface.Event.SocketReady {
    var found = false;
    var result: Poller.Interface.Event.SocketReady = .{ .token = token };
    for (events) |event| switch (event) {
        .worker_notified => {},
        .socket_ready => |ready| {
            if (ready.token != token) continue;
            found = true;
            result.readable = result.readable or ready.readable;
            result.writable = result.writable or ready.writable;
            result.read_closed = result.read_closed or ready.read_closed;
            result.has_error = result.has_error or ready.has_error;
        },
    };
    try testing.expect(found);
    return result;
}

test "poller reports buffered input repeatedly until it is consumed" {
    var poller = try Poller.init(testing.allocator);
    defer poller.deinit();
    const pair = try SocketPair.init();
    defer pair.deinit();
    const token = (@as(u64, 1) << 40) | 7;
    try send(pair.peer, "abcdef");
    try poller.add(pair.stream(), token, .{ .read = true, .write = false });
    defer poller.remove(pair.stream()) catch {};

    const flags = try native.check(std.c.fcntl(pair.server, posix.F.GETFL));
    const options: posix.O = @bitCast(@as(u32, @intCast(flags)));
    try testing.expect(options.NONBLOCK);
    var events: Poller.Interface.EventBuffer = undefined;
    var ready = try readyFor(try poller.wait(&events, 1000), token);
    try testing.expect(ready.readable);
    try testing.expect(!ready.writable and !ready.read_closed and !ready.has_error);

    var input: [6]u8 = undefined;
    try testing.expectEqual(2, try receive(pair.server, input[0..2]));
    ready = try readyFor(try poller.wait(&events, 0), token);
    try testing.expect(ready.readable);
    try testing.expectEqual(4, try receive(pair.server, input[2..]));
    try testing.expectEqualStrings("abcdef", &input);
    try testing.expectEqual(0, (try poller.wait(&events, 0)).len);

    try send(pair.server, "reply");
    try testing.expectEqual(5, try receive(pair.peer, input[0..5]));
    try testing.expectEqualStrings("reply", input[0..5]);
}

test "poller modifies interests without losing tokens or buffered readiness" {
    var poller = try Poller.init(testing.allocator);
    defer poller.deinit();
    const pair = try SocketPair.init();
    defer pair.deinit();
    const token: u64 = std.math.maxInt(i64);
    try poller.add(pair.stream(), token, .{ .read = false, .write = false });
    try send(pair.peer, "x");
    var events: Poller.Interface.EventBuffer = undefined;
    try testing.expectEqual(0, (try poller.wait(&events, 0)).len);

    try poller.modify(pair.stream(), .{ .read = true, .write = false });
    var ready = try readyFor(try poller.wait(&events, 1000), token);
    try testing.expect(ready.readable and !ready.writable);
    try poller.modify(pair.stream(), .{ .read = false, .write = true });
    ready = try readyFor(try poller.wait(&events, 1000), token);
    try testing.expect(!ready.readable and ready.writable);
    try poller.modify(pair.stream(), .{ .read = false, .write = false });
    try testing.expectEqual(0, (try poller.wait(&events, 0)).len);
    try poller.modify(pair.stream(), .{ .read = true, .write = true });
    ready = try readyFor(try poller.wait(&events, 1000), token);
    try testing.expect(ready.readable and ready.writable);

    try poller.remove(pair.stream());
    try testing.expectEqual(0, (try poller.wait(&events, 0)).len);
    try testing.expectError(error.EventNotRegistered, poller.modify(pair.stream(), .{ .read = true, .write = false }));
    try testing.expectError(error.EventNotRegistered, poller.remove(pair.stream()));
    try poller.add(pair.stream(), 99, .{ .read = true, .write = false });
    defer poller.remove(pair.stream()) catch {};
    _ = try readyFor(try poller.wait(&events, 1000), 99);
}

test "poller resumes write notifications after the peer drains a full send buffer" {
    var poller = try Poller.init(testing.allocator);
    defer poller.deinit();
    const pair = try SocketPair.init();
    defer pair.deinit();
    const capacity: c_int = 4096;
    try posix.setsockopt(pair.server, posix.SOL.SOCKET, posix.SO.SNDBUF, std.mem.asBytes(&capacity));
    try poller.add(pair.stream(), 1, .{ .read = true, .write = false });
    defer poller.remove(pair.stream()) catch {};
    const output: [1024]u8 = @splat('x');
    var sent: usize = 0;
    while (sent < 16 * 1024 * 1024) {
        const rc = std.c.write(pair.server, &output, output.len);
        if (posix.errno(rc) == .AGAIN) break;
        sent += @intCast(try native.check(@intCast(rc)));
    }
    try testing.expect(sent > 0 and sent < 16 * 1024 * 1024);
    try poller.modify(pair.stream(), .{ .read = false, .write = true });
    var events: Poller.Interface.EventBuffer = undefined;
    try testing.expectEqual(0, (try poller.wait(&events, 0)).len);

    var input: [4096]u8 = undefined;
    var received: usize = 0;
    while (received < sent) received += try receive(pair.peer, &input);
    const ready = try readyFor(try poller.wait(&events, 1000), 1);
    try testing.expect(ready.writable and !ready.has_error);
    try poller.modify(pair.stream(), .{ .read = true, .write = false });
    try testing.expectEqual(0, (try poller.wait(&events, 0)).len);
}

test "poller reports peer read closure without discarding buffered input" {
    var poller = try Poller.init(testing.allocator);
    defer poller.deinit();
    const pair = try SocketPair.init();
    defer pair.deinit();
    try poller.add(pair.stream(), 1, .{ .read = true, .write = false });
    defer poller.remove(pair.stream()) catch {};
    try send(pair.peer, "tail");
    _ = try native.check(std.c.shutdown(pair.peer, posix.SHUT.WR));
    var events: Poller.Interface.EventBuffer = undefined;
    var ready = try readyFor(try poller.wait(&events, 1000), 1);
    try testing.expect(ready.readable and ready.read_closed and !ready.has_error);
    var input: [4]u8 = undefined;
    try testing.expectEqual(4, try receive(pair.server, &input));
    try testing.expectEqualStrings("tail", &input);
    ready = try readyFor(try poller.wait(&events, 0), 1);
    try testing.expect(ready.read_closed);
    try testing.expectEqual(0, try receive(pair.server, &input));
}

test "poller distinguishes session tokens from wake descriptors and coalesces notifications" {
    var poller = try Poller.init(testing.allocator);
    defer poller.deinit();
    const pair = try SocketPair.init();
    defer pair.deinit();
    const token: u64 = if (builtin.os.tag == .linux) blk: {
        const backend: *Poller.EPoller = @ptrCast(@alignCast(poller.ptr));
        break :blk @intCast(backend._wake_fd);
    } else 1;
    try poller.add(pair.stream(), token, .{ .read = true, .write = false });
    defer poller.remove(pair.stream()) catch {};
    try send(pair.peer, "x");
    try poller.wake();
    poller.interruptWait();
    var buffer: Poller.Interface.EventBuffer = undefined;
    const events = try poller.wait(&buffer, 1000);
    _ = try readyFor(events, token);
    var notifications: usize = 0;
    for (events) |event| {
        if (event == .worker_notified) notifications += 1;
    }
    try testing.expectEqual(1, notifications);
}

test "poller reports a TCP reset as a socket error" {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(testing.io, .{ .reuse_address = true });
    defer listener.deinit(testing.io);
    const peer = try listener.socket.address.connect(testing.io, .{ .mode = .stream });
    var peer_open = true;
    defer if (peer_open) peer.close(testing.io);
    const stream = try listener.accept(testing.io);
    defer stream.close(testing.io);
    var poller = try Poller.init(testing.allocator);
    defer poller.deinit();
    try poller.add(stream, 1, .{ .read = true, .write = false });
    defer poller.remove(stream) catch {};
    const linger: posix.linger = .{ .onoff = 1, .linger = 0 };
    try posix.setsockopt(peer.socket.handle, posix.SOL.SOCKET, posix.SO.LINGER, std.mem.asBytes(&linger));
    peer.close(testing.io);
    peer_open = false;

    var events: Poller.Interface.EventBuffer = undefined;
    const ready = try readyFor(try poller.wait(&events, 1000), 1);
    try testing.expect(ready.has_error);
    try testing.expect(ready.read_closed);
}

test "poller returns batches and eventually reports more sockets than the event buffer holds" {
    var poller = try Poller.init(testing.allocator);
    defer poller.deinit();
    var pairs: [Poller.Interface.event_capacity + 5]SocketPair = undefined;
    var initialized: usize = 0;
    defer for (pairs[0..initialized]) |pair| pair.deinit();
    for (&pairs, 0..) |*pair, i| {
        pair.* = try SocketPair.init();
        initialized += 1;
        try poller.add(pair.stream(), i + 1, .{ .read = true, .write = false });
        try send(pair.peer, "x");
    }
    try poller.wake();
    var seen: [pairs.len]bool = @splat(false);
    var count: usize = 0;
    var notified = false;
    var buffer: Poller.Interface.EventBuffer = undefined;
    for (0..4) |pass| {
        const events = try poller.wait(&buffer, 1000);
        if (pass == 0) try testing.expect(events.len > 1);
        for (events) |event| switch (event) {
            .worker_notified => notified = true,
            .socket_ready => |ready| {
                try testing.expect(ready.token >= 1 and ready.token <= pairs.len);
                const i: usize = @intCast(ready.token - 1);
                try testing.expect(!seen[i]);
                seen[i] = true;
                count += 1;
                var input: [1]u8 = undefined;
                try testing.expectEqual(1, try receive(pairs[i].server, &input));
            },
        };
        if (count == pairs.len and notified) break;
    }
    try testing.expectEqual(pairs.len, count);
    try testing.expect(notified);
}

test "poller rejects invalid tokens and duplicate watches without changing existing interests" {
    var poller = try Poller.init(testing.allocator);
    defer poller.deinit();
    const pair = try SocketPair.init();
    defer pair.deinit();
    for ([_]u64{ 0, @as(u64, std.math.maxInt(i64)) + 1, std.math.maxInt(u64) }) |token| {
        try testing.expectError(error.InvalidSessionToken, poller.add(pair.stream(), token, .{ .read = true, .write = false }));
    }
    try poller.add(pair.stream(), 1, .{ .read = true, .write = false });
    defer poller.remove(pair.stream()) catch {};
    try testing.expectError(error.EventAlreadyRegistered, poller.add(pair.stream(), 2, .{ .read = false, .write = true }));
    var events: Poller.Interface.EventBuffer = undefined;
    try testing.expectEqual(0, (try poller.wait(&events, 0)).len);
    try send(pair.peer, "x");
    _ = try readyFor(try poller.wait(&events, 1000), 1);

    var invalid = pair.stream();
    invalid.socket.handle = -1;
    try testing.expectError(error.BadFileDescriptor, poller.add(invalid, 3, .{ .read = true, .write = false }));
    try testing.expectError(error.EventNotRegistered, poller.remove(invalid));
}

test "poller cleans up after every initialization and registration allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, allocationCase, .{});
}

fn allocationCase(allocator: std.mem.Allocator) !void {
    var poller = try Poller.init(allocator);
    defer poller.deinit();
    const pair = try SocketPair.init();
    defer pair.deinit();
    try poller.add(pair.stream(), 1, .{ .read = true, .write = false });
    try poller.remove(pair.stream());
}

test "full peer hangup wakes a session waiting only for writes" {
    var poller = try Poller.init(testing.allocator);
    defer poller.deinit();
    const pair = try SocketPair.init();
    defer _ = std.c.close(pair.server);
    var peer_open = true;
    defer if (peer_open) {
        _ = std.c.close(pair.peer);
    };
    try poller.add(pair.stream(), 1, .{ .read = false, .write = true });
    defer poller.remove(pair.stream()) catch {};
    _ = std.c.close(pair.peer);
    peer_open = false;
    var events: Poller.Interface.EventBuffer = undefined;
    const ready = try readyFor(try poller.wait(&events, 1000), 1);
    try testing.expect(ready.has_error);
}
