const std = @import("std");

pub const wake_token: u64 = 0;
pub const interrupt_token: u64 = std.math.maxInt(u64);

pub fn validateToken(token: u64) !void {
    if (token == 0 or token > std.math.maxInt(i64)) return error.InvalidSessionToken;
}

// translate kernel error to Zig error types
pub fn check(rc: c_int) !c_int {
    if (rc >= 0) return rc;
    return switch (std.posix.errno(rc)) {
        .BADF => error.BadFileDescriptor,
        .NOENT => error.EventNotRegistered,
        .EXIST => error.EventAlreadyRegistered,
        .INVAL => error.InvalidArgument,
        .PERM => error.UnsupportedDescriptor,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM, .NOSPC => error.SystemResources,
        else => |err| std.posix.unexpectedErrno(err),
    };
}

pub fn setCloseOnExec(fd: std.posix.fd_t) !void {
    _ = try check(std.c.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)));
}

pub fn setNonblocking(fd: std.posix.fd_t) !void {
    const flags = while (true) {
        const rc = std.c.fcntl(fd, std.posix.F.GETFL);
        if (std.posix.errno(rc) == .INTR) continue;

        break try check(rc);
    };

    const nonblocking: c_int = @bitCast(@as(std.posix.O, .{ .NONBLOCK = true }));

    if (flags & nonblocking != 0) return;

    while (true) {
        const rc = std.c.fcntl(fd, std.posix.F.SETFL, flags | nonblocking);

        if (std.posix.errno(rc) == .INTR) continue;

        _ = try check(rc);
        return;
    }
}
