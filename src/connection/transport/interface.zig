const std = @import("std");
const Transport = @This();
const Handle = std.Io.net.Socket.Handle;

ptr: ?*anyopaque = null,
vtable: *const VTable,

pub const SocketError = std.Io.UnexpectedError || error{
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
pub const WriteError = SocketError || error{ WriteZero, NotSocket };

// Each call borrows the socket and buffers for one I/O attempt.
// Session reads and writes require a nonblocking socket.
pub const VTable = struct {
    read: *const fn (?*anyopaque, Handle, []u8) ReadError!usize,
    write: *const fn (?*anyopaque, Handle, []const []const u8, usize) WriteError!usize,
    sendOnce: *const fn (?*anyopaque, Handle, []const u8) WriteError!usize,
};

// The destination must be nonempty. Zero means EOF.
pub fn read(self: *const Transport, fd: Handle, destination: []u8) ReadError!usize {
    return self.vtable.read(self.ptr, fd, destination);
}

// Write an ordered prefix within max_bytes. A zero-byte write returns WriteZero.
// The budget must be positive and at least one segment must be nonempty.
pub fn write(self: *const Transport, fd: Handle, segments: []const []const u8, max_bytes: usize) WriteError!usize {
    return self.vtable.write(self.ptr, fd, segments, max_bytes);
}

// Borrow the socket exclusively for one nonblocking send of a nonempty slice.
// A backend can temporarily change a blocking socket's mode for this call.
pub fn sendOnce(self: *const Transport, fd: Handle, bytes: []const u8) WriteError!usize {
    return self.vtable.sendOnce(self.ptr, fd, bytes);
}
