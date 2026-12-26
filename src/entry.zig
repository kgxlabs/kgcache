const object = @import("object.zig");
const time = @import("time.zig");

pub const ObjectExpiration = struct {
    // Borrows the stored key.
    key: []const u8,
    expires_at: time.UnixMs,
};

pub const Object = struct {
    value: object.Object,
};
