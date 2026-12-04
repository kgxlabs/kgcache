const std = @import("std");
const Poller = @import("interface.zig");

pub fn check(rc: c_int) !c_int {
    if (rc >= 0) return rc;
    return switch (std.posix.errno(rc)) {
        .BADF => error.BadFileDescriptor,
        .NOENT => error.EventNotRegistered,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM, .NOSPC => error.SystemResources,
        else => |err| std.posix.unexpectedErrno(err),
    };
}

pub fn setCloseOnExec(fd: std.posix.fd_t) !void {
    _ = try check(std.c.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)));
}

// The native backends currently support worker notifications only.
pub fn add(_: *anyopaque, _: std.Io.net.Stream, _: u64, _: Poller.WatchOptions) !void {
    return error.SocketWatchesNotImplemented;
}

pub fn modify(_: *anyopaque, _: std.Io.net.Stream, _: Poller.WatchOptions) !void {
    return error.SocketWatchesNotImplemented;
}

pub fn remove(_: *anyopaque, _: std.Io.net.Stream) !void {
    return error.SocketWatchesNotImplemented;
}
