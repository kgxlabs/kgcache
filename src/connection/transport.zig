const builtin = @import("builtin");

pub const Interface = @import("transport/interface.zig");
const Posix = @import("transport/posix.zig");

const native_backend: ?type = switch (builtin.os.tag) {
    .linux, .macos => Posix,
    else => null,
};

pub const ReadError = Interface.ReadError;
pub const WriteError = Interface.WriteError;
const Backend = native_backend orelse @compileError("native transport is only implemented for Linux and macOS");
pub const enableTcpNoDelay = Backend.enableTcpNoDelay;
pub const readSome = Backend.readSome;
pub const writeSome = Backend.writeSome;

pub fn init() error{UnsupportedPlatform}!Interface {
    if (native_backend == null) return error.UnsupportedPlatform;

    return .{ .vtable = &Backend.vtable };
}

test {
    _ = init() catch return error.SkipZigTest;
}
