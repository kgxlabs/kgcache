const std = @import("std");
const ProcessResource = @This();

ptr: ?*anyopaque = null,
vtable: *const VTable,

pub const Resource = enum { open_files };

pub const Limits = struct {
    pub const unlimited: u64 = std.math.maxInt(u64);

    soft: u64,
    hard: u64,
    platform_ceiling: ?u64 = null,
};

pub const ReadError = std.posix.GetrlimitError || error{
    PermissionDenied,
    SystemResources,
    UnknownName,
    InvalidPlatformCeiling,
};

pub const RaiseError = std.posix.SetrlimitError || error{HardLimitChanged};

pub const VTable = struct {
    readLimits: *const fn (?*anyopaque, Resource) ReadError!Limits,
    raiseSoftLimit: *const fn (?*anyopaque, Resource, u64, u64) RaiseError!void,
};

pub fn readLimits(self: ProcessResource, resource: Resource) ReadError!Limits {
    return self.vtable.readLimits(self.ptr, resource);
}

// Pass a finite target and the hard limit from readLimits. A soft limit
// already at or above target needs no change.
pub fn raiseSoftLimit(self: ProcessResource, resource: Resource, target: u64, existing_hard: u64) RaiseError!void {
    if (target == Limits.unlimited or target > existing_hard) return error.LimitTooBig;

    return self.vtable.raiseSoftLimit(self.ptr, resource, target, existing_hard);
}

test "a process resource accepts a fake and forwards the original hard limit" {
    const Fake = struct {
        target: ?u64 = null,
        hard: ?u64 = null,

        fn read(_: ?*anyopaque, _: Resource) ReadError!Limits {
            return .{ .soft = 64, .hard = Limits.unlimited, .platform_ceiling = 256 };
        }

        fn raise(ptr: ?*anyopaque, _: Resource, target: u64, hard: u64) RaiseError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            self.* = .{ .target = target, .hard = hard };
            return error.PermissionDenied;
        }
    };
    var fake: Fake = .{};
    const adapter: ProcessResource = .{ .ptr = &fake, .vtable = &.{ .readLimits = Fake.read, .raiseSoftLimit = Fake.raise } };
    const limits = try adapter.readLimits(.open_files);
    try std.testing.expectEqual(64, limits.soft);
    try std.testing.expectEqual(256, limits.platform_ceiling.?);
    try std.testing.expectError(error.LimitTooBig, adapter.raiseSoftLimit(.open_files, 129, 128));
    try std.testing.expectError(error.LimitTooBig, adapter.raiseSoftLimit(.open_files, Limits.unlimited, limits.hard));
    try std.testing.expectEqual(null, fake.target);
    try std.testing.expectError(error.PermissionDenied, adapter.raiseSoftLimit(.open_files, 128, limits.hard));
    try std.testing.expectEqual(128, fake.target.?);
    try std.testing.expectEqual(Limits.unlimited, fake.hard.?);
}
