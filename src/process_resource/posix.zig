const std = @import("std");
const builtin = @import("builtin");
const Interface = @import("interface.zig");
const posix = std.posix;

pub const vtable: Interface.VTable = .{
    .readLimits = readLimits,
    .raiseSoftLimit = raiseSoftLimit,
};

fn nativeResource(resource: Interface.Resource) posix.rlimit_resource {
    return switch (resource) {
        .open_files => .NOFILE,
    };
}

fn limitValue(value: posix.rlim_t) u64 {
    return if (value == posix.RLIM.INFINITY) Interface.Limits.unlimited else value;
}

fn readLimits(_: ?*anyopaque, resource: Interface.Resource) Interface.ReadError!Interface.Limits {
    const limits = try posix.getrlimit(nativeResource(resource));

    return .{
        .soft = limitValue(limits.cur),
        .hard = limitValue(limits.max),
        .platform_ceiling = switch (resource) {
            .open_files => if (builtin.os.tag == .macos) try maxFilesPerProcess() else null,
        },
    };
}

fn maxFilesPerProcess() Interface.ReadError!u64 {
    var count: c_int = undefined;
    var size: usize = @sizeOf(c_int);
    switch (posix.errno(std.c.sysctlbyname("kern.maxfilesperproc", &count, &size, null, 0))) {
        .SUCCESS => {},
        .PERM, .ACCES => return error.PermissionDenied,
        .NOMEM => return error.SystemResources,
        .NOENT => return error.UnknownName,
        else => |err| return posix.unexpectedErrno(err),
    }

    if (size != @sizeOf(c_int) or count < 0) return error.InvalidPlatformCeiling;

    return @intCast(count);
}

fn raiseSoftLimit(_: ?*anyopaque, resource: Interface.Resource, target: u64, existing_hard: u64) Interface.RaiseError!void {
    const id = nativeResource(resource);
    const current = try posix.getrlimit(id);

    if (limitValue(current.max) != existing_hard) return error.HardLimitChanged;
    if (target <= limitValue(current.cur)) return;
    if (target >= posix.RLIM.INFINITY) return error.LimitTooBig;

    try posix.setrlimit(id, .{ .cur = target, .max = current.max });
}
