const std = @import("std");

// Both calls borrow a nonblocking TCP socket and buffers for one syscall.
// WouldBlock means wait for readiness in that direction. Interrupted means
// zero progress. The session checks stop state and budget before retrying.
const SocketError = std.posix.UnexpectedError || error{
    WouldBlock,
    Interrupted,
    ConnectionResetByPeer,
    SocketUnconnected,
    Timeout,
    SystemResources,
    NetworkDown,
    NetworkUnreachable,
    HostUnreachable,
    BadFileDescriptor,
    InvalidArgument,
};

pub const ReadError = SocketError || error{NotSocket};
pub const WriteError = SocketError || error{WriteZero};

// Attempt one recv with flags 0. The caller supplies a nonempty slice of free
// input space within its remaining read budget. Clamp to the platform limit.
// A positive count gives the length of the received prefix. Zero means EOF.
pub fn readSome(fd: std.Io.net.Socket.Handle, destination: []u8) ReadError!usize {
    _ = fd;
    _ = destination;
    @panic("transport.readSome is not implemented");
}

// Attempt one writev. The application must establish SIGPIPE protection first.
// Require a positive budget and at least one nonempty segment. Skip empty
// segments and submit an ordered prefix within max_bytes and the platform's
// byte and vector limits. The prefix may end partway through a segment.
// The session advances its cursor by the returned count. Zero from writev
// is WriteZero.
pub fn writeSome(fd: std.Io.net.Socket.Handle, segments: []const []const u8, max_bytes: usize) WriteError!usize {
    _ = fd;
    _ = segments;
    _ = max_bytes;
    @panic("transport.writeSome is not implemented");
}

// Sessions can replace both attempts with a scripted transport.
pub const Interface = struct {
    ptr: ?*anyopaque = null,
    vtable: *const VTable = &native_vtable,

    pub const VTable = struct {
        read: *const fn (?*anyopaque, std.Io.net.Socket.Handle, []u8) ReadError!usize,
        write: *const fn (?*anyopaque, std.Io.net.Socket.Handle, []const []const u8, usize) WriteError!usize,
    };

    pub fn read(self: *const Interface, fd: std.Io.net.Socket.Handle, destination: []u8) ReadError!usize {
        return self.vtable.read(self.ptr, fd, destination);
    }

    pub fn write(self: *const Interface, fd: std.Io.net.Socket.Handle, segments: []const []const u8, max_bytes: usize) WriteError!usize {
        return self.vtable.write(self.ptr, fd, segments, max_bytes);
    }
};

const native_vtable: Interface.VTable = .{
    .read = nativeRead,
    .write = nativeWrite,
};

fn nativeRead(_: ?*anyopaque, fd: std.Io.net.Socket.Handle, destination: []u8) ReadError!usize {
    return readSome(fd, destination);
}

fn nativeWrite(_: ?*anyopaque, fd: std.Io.net.Socket.Handle, segments: []const []const u8, max_bytes: usize) WriteError!usize {
    return writeSome(fd, segments, max_bytes);
}
