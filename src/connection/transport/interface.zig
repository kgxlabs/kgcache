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
pub const WriteError = SocketError || error{WriteZero};

// Each call borrows the nonblocking socket and buffers for one I/O attempt.
// WouldBlock requests readiness. Interrupted returns control to the session.
pub const VTable = struct {
    read: *const fn (?*anyopaque, Handle, []u8) ReadError!usize,
    write: *const fn (?*anyopaque, Handle, []const []const u8, usize) WriteError!usize,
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
