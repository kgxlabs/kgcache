const std = @import("std");
const builtin = @import("builtin");
const Interface = @import("interface.zig");
const posix = std.posix;

const max_transfer_bytes: usize = switch (builtin.os.tag) {
    .linux => 0x7fff_f000,
    .macos => std.math.maxInt(i32),
    else => std.math.maxInt(isize),
};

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

    const count = std.c.writev(fd, &vectors, @intCast(vector_count));
    if (count == 0) return error.WriteZero;

    return switch (posix.errno(count)) {
        .SUCCESS => @intCast(count),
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
};

fn read(_: ?*anyopaque, fd: std.Io.net.Socket.Handle, destination: []u8) Interface.ReadError!usize {
    return readSome(fd, destination);
}

fn write(_: ?*anyopaque, fd: std.Io.net.Socket.Handle, segments: []const []const u8, max_bytes: usize) Interface.WriteError!usize {
    return writeSome(fd, segments, max_bytes);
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
