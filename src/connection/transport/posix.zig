const std = @import("std");
const builtin = @import("builtin");
const Interface = @import("interface.zig");
const posix = std.posix;

const max_transfer_bytes: usize = switch (builtin.os.tag) {
    .linux => 0x7fff_f000,
    .macos => std.math.maxInt(i32),
    else => std.math.maxInt(isize),
};

pub fn enableTcpNoDelay(fd: std.Io.net.Socket.Handle) posix.SetSockOptError!void {
    const enabled: c_int = 1;
    try posix.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.NODELAY, std.mem.asBytes(&enabled));
}

pub fn readSome(fd: std.Io.net.Socket.Handle, destination: []u8) Interface.ReadError!usize {
    if (destination.len == 0) return error.InvalidArgument;

    const count = std.c.recv(fd, destination.ptr, @min(destination.len, max_transfer_bytes), 0);
    return switch (posix.errno(count)) {
        .SUCCESS => @intCast(count),
        .NOTSOCK => error.NotSocket,
        else => |err| socketError(err),
    };
}

// The application installs SIGPIPE protection before workers start.
pub fn writeSome(fd: std.Io.net.Socket.Handle, segments: []const []const u8, max_bytes: usize) Interface.WriteError!usize {
    if (max_bytes == 0) return error.InvalidArgument;

    var vectors: [@min(8, posix.IOV_MAX)]posix.iovec_const = undefined;
    var vector_count: usize = 0;
    var remaining = @min(max_bytes, max_transfer_bytes);
    for (segments) |segment| {
        if (segment.len == 0) continue;

        const len = @min(segment.len, remaining);
        vectors[vector_count] = .{ .base = segment.ptr, .len = len };
        vector_count += 1;
        remaining -= len;
        if (remaining == 0 or vector_count == vectors.len) break;
    }

    if (vector_count == 0) return error.InvalidArgument;

    return writeResult(std.c.writev(fd, &vectors, @intCast(vector_count)));
}

fn sendOnce(_: ?*anyopaque, fd: std.Io.net.Socket.Handle, bytes: []const u8) Interface.WriteError!usize {
    if (bytes.len == 0) return error.InvalidArgument;
    // The listener can refuse a socket before a worker sets it nonblocking.
    // MSG_DONTWAIT applies to this send only. On Linux it is enough to get
    // WouldBlock when the send buffer is full.
    //
    // On macOS, sosendcheck uses MSG_DONTWAIT when taking the send-buffer
    // lock. It checks the socket's nonblocking state when waiting for space
    // in that buffer. With MSG_DONTWAIT alone, a full buffer can still stall
    // the listener. Set O_NONBLOCK for that path. It changes the socket mode
    // across calls, so restore the original flags after the send.
    // https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/uipc_socket.c
    const restore_flags = if (builtin.os.tag == .macos) try makeNonblockingForSend(fd) else null;
    // MSG_NOSIGNAL suppresses SIGPIPE if the peer has closed. The send can
    // still report EPIPE, regardless of the socket's blocking mode.
    const flags = posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL;
    const sent = writeResult(std.c.send(fd, bytes.ptr, @min(bytes.len, max_transfer_bytes), flags));

    if (restore_flags) |original| try setStatusFlags(fd, original);

    return sent;
}

fn makeNonblockingForSend(fd: posix.fd_t) Interface.SocketError!?c_int {
    const original = std.c.fcntl(fd, posix.F.GETFL);
    if (original < 0) return socketError(posix.errno(original));

    const nonblocking: c_int = @bitCast(@as(posix.O, .{ .NONBLOCK = true }));
    if (original & nonblocking != 0) return null;

    try setStatusFlags(fd, original | nonblocking);
    return original;
}

fn setStatusFlags(fd: posix.fd_t, flags: c_int) Interface.SocketError!void {
    const result = std.c.fcntl(fd, posix.F.SETFL, flags);
    if (result < 0) return socketError(posix.errno(result));
}

fn writeResult(count: isize) Interface.WriteError!usize {
    if (count == 0) return error.WriteZero;

    return switch (posix.errno(count)) {
        .SUCCESS => @intCast(count),
        .NOTSOCK => error.NotSocket,
        else => |err| socketError(err),
    };
}

fn socketError(err: posix.E) Interface.SocketError {
    return switch (err) {
        .AGAIN => error.WouldBlock,
        .INTR => error.Interrupted,
        .CONNRESET, .NETRESET => error.ConnectionResetByPeer,
        .NOTCONN, .PIPE => error.SocketUnconnected,
        .TIMEDOUT => error.Timeout,
        .NOBUFS, .NOMEM => error.SystemResources,
        .NETDOWN => error.NetworkDown,
        .NETUNREACH => error.NetworkUnreachable,
        .HOSTUNREACH => error.HostUnreachable,
        .BADF => error.BadFileDescriptor,
        .INVAL => error.InvalidArgument,
        else => posix.unexpectedErrno(err),
    };
}

pub const vtable: Interface.VTable = .{
    .read = read,
    .write = write,
    .sendOnce = sendOnce,
};

fn read(_: ?*anyopaque, fd: std.Io.net.Socket.Handle, destination: []u8) Interface.ReadError!usize {
    return readSome(fd, destination);
}

fn write(_: ?*anyopaque, fd: std.Io.net.Socket.Handle, segments: []const []const u8, max_bytes: usize) Interface.WriteError!usize {
    return writeSome(fd, segments, max_bytes);
}

test "sendOnce returns WouldBlock on a full blocking socket and preserves its flags" {
    const testing = std.testing;
    const native = @import("../poller/native.zig");
    const Probe = struct {
        done: std.Io.Event = .unset,
        result: Interface.WriteError!usize = undefined,

        fn run(self: *@This(), fd: posix.fd_t) void {
            defer self.done.set(testing.io);
            const transport: Interface = .{ .vtable = &vtable };
            const bytes: [4096]u8 = @splat('x');
            for (0..256) |_| {
                self.result = transport.sendOnce(fd, &bytes);
                _ = self.result catch return;
            }
        }
    };
    var pair: [2]posix.fd_t = undefined;
    _ = try native.check(std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &pair));
    defer _ = std.c.close(pair[0]);
    var thread: ?std.Thread = null;
    defer if (thread) |sender| sender.join();
    // Closing the peer lets the sender exit if the deadline catches a blocking send.
    defer _ = std.c.close(pair[1]);

    const original_flags = try native.check(std.c.fcntl(pair[0], posix.F.GETFL));
    const capacity: c_int = 4096;
    try posix.setsockopt(pair[0], posix.SOL.SOCKET, posix.SO.SNDBUF, std.mem.asBytes(&capacity));
    var probe: Probe = .{};
    thread = try std.Thread.spawn(.{}, Probe.run, .{ &probe, pair[0] });
    try probe.done.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });
    try testing.expectError(error.WouldBlock, probe.result);
    try testing.expectEqual(original_flags, try native.check(std.c.fcntl(pair[0], posix.F.GETFL)));
}

test "nonblocking transport writes a budgeted prefix across segments" {
    const poller_native = @import("../poller/native.zig");
    const testing = std.testing;
    const transport: Interface = .{ .vtable = &vtable };
    var pair: [2]posix.fd_t = undefined;
    _ = try poller_native.check(std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &pair));
    defer _ = std.c.close(pair[0]);
    defer _ = std.c.close(pair[1]);
    for (pair) |fd| try poller_native.setNonblocking(fd);

    var received: [6]u8 = undefined;
    try testing.expectError(error.WouldBlock, transport.read(pair[1], &received));
    try testing.expectEqual(4, try transport.write(pair[0], &.{ "ab", "", "cdef" }, 4));
    _ = try poller_native.check(std.c.shutdown(pair[0], posix.SHUT.WR));

    var used: usize = 0;
    while (used < received.len) {
        const count = try transport.read(pair[1], received[used..]);
        if (count == 0) break;
        used += count;
    }
    try testing.expectEqualStrings("abcd", received[0..used]);
}
