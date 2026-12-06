const std = @import("std");
const builtin = @import("builtin");
const time = @import("../../time.zig");
const ClientSession = @import("../session.zig");
const native = @import("native.zig");

const Poller = @This();
const posix = std.posix;

ptr: *anyopaque,
vtable: *const VTable,
fallback_wake: FallbackWake,

pub const WatchOptions = struct {
    read: bool,
    write: bool,
};

// TODO: bechmark different values to see which is more efficient https://github.com/kgxlabs/kgcache/issues/288
pub const event_capacity = 64;
pub const EventBuffer = [event_capacity]Event;
pub const Event = union(enum) {
    worker_notified,
    socket_ready: SocketReady,

    pub const SocketReady = struct {
        token: u64,
        // Readiness reported by the poller for this event.
        readable: bool = false,
        writable: bool = false,
        // The read side reported closure. Buffered data may still remain.
        read_closed: bool = false,
        // The socket reported an error that needs handling.
        has_error: bool = false,
    };
};

pub const VTable = struct {
    // Socket operations run on the owning worker. add rolls back partial watches on failure.
    add: *const fn (*anyopaque, std.Io.net.Stream, ClientSession.SessionId, WatchOptions) anyerror!void,
    modify: *const fn (*anyopaque, std.Io.net.Stream, WatchOptions) anyerror!void,
    remove: *const fn (*anyopaque, std.Io.net.Stream) anyerror!void,
    // timeout_ms: 0 checks immediately, 1000 waits up to one second, null waits indefinitely.
    // NOTE: The array has room for 64 event records. The poller does not need to wait until all 64 slots are filled.
    // If count is 3, only these entries contain returned results: events[0], events[1], events[2]
    // Those results might mean: Session 9001 can be read. Session 9002 can be written. A worker notification arrived.
    wait: *const fn (*anyopaque, *EventBuffer, ?time.DurationMs) anyerror![]Event,
    // NOTE: If the worker is waiting, the notification makes its wait return.
    // If the notification arrives before it starts waiting, the notification must remain pending until consumed.
    // On Linux, wake() writes 1 to the internal eventfd.
    // On macOS, wake() triggers the internal user event.
    wake: *const fn (*anyopaque) anyerror!void,
    // Release all backend-owned descriptors after the worker has joined.
    deinit: *const fn (*anyopaque) void,
};

pub fn init(comptime Backend: type, allocator: std.mem.Allocator) !Poller {
    const fallback_wake = try FallbackWake.init();
    errdefer fallback_wake.deinit();

    // The backend borrows the reader for the lifetime of its registration.
    const backend = try Backend.init(allocator, fallback_wake.reader);
    return .{ .ptr = backend, .vtable = &Backend.vtable, .fallback_wake = fallback_wake };
}

pub fn add(self: *Poller, socket: std.Io.net.Stream, token: ClientSession.SessionId, watch_options: WatchOptions) !void {
    return self.vtable.add(self.ptr, socket, token, watch_options);
}

pub fn modify(self: *Poller, socket: std.Io.net.Stream, watch_options: WatchOptions) !void {
    return self.vtable.modify(self.ptr, socket, watch_options);
}

pub fn remove(self: *Poller, socket: std.Io.net.Stream) !void {
    return self.vtable.remove(self.ptr, socket);
}

pub fn wait(self: *Poller, event_buffer: *EventBuffer, timeout_ms: ?time.DurationMs) ![]Event {
    return self.vtable.wait(self.ptr, event_buffer, timeout_ms);
}

pub fn wake(self: *Poller) !void {
    return self.vtable.wake(self.ptr);
}

// Release current and future waits even if wake failed. Safe to call more than once.
pub fn interruptWait(self: *Poller) void {
    self.fallback_wake.signal();
}

pub fn deinit(self: *Poller) void {
    self.vtable.deinit(self.ptr);
    self.fallback_wake.deinit();
}

const FallbackWake = struct {
    reader: posix.fd_t,
    writer: posix.fd_t,

    fn init() !FallbackWake {
        var pair: [2]posix.fd_t = undefined;
        const flags = posix.SOCK.STREAM | if (builtin.os.tag == .linux) posix.SOCK.CLOEXEC else 0;
        _ = try native.check(std.c.socketpair(posix.AF.UNIX, flags, 0, &pair));
        const fallback_wake: FallbackWake = .{ .reader = pair[0], .writer = pair[1] };
        errdefer fallback_wake.deinit();
        if (builtin.os.tag != .linux) {
            for (pair) |fd| try native.setCloseOnExec(fd);
        }
        return fallback_wake;
    }

    fn signal(self: FallbackWake) void {
        // EOF stays readable even if the worker enters wait after this call.
        while (true) switch (posix.errno(std.c.shutdown(self.writer, posix.SHUT.WR))) {
            .SUCCESS, .NOTCONN => return,
            .INTR => continue,
            // Both ends stay open until the worker has joined.
            else => unreachable,
        };
    }

    fn deinit(self: FallbackWake) void {
        _ = std.c.close(self.reader);
        _ = std.c.close(self.writer);
    }
};
