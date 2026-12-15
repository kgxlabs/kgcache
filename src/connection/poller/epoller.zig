const std = @import("std");
const time = @import("../../time.zig");
const Poller = @import("interface.zig");
const native = @import("native.zig");

const EPoller = @This();
const linux = std.os.linux;

_allocator: std.mem.Allocator,
_epoll_fd: std.posix.fd_t,
_wake_fd: std.posix.fd_t,
_tokens: std.AutoHashMap(std.posix.fd_t, u64),

pub fn init(allocator: std.mem.Allocator, interrupt_reader: std.posix.fd_t) !*EPoller {
    const epoll_fd = try native.check(std.c.epoll_create1(linux.EPOLL.CLOEXEC));
    errdefer _ = std.c.close(epoll_fd);
    const wake_fd = try native.check(std.c.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC));
    errdefer _ = std.c.close(wake_fd);

    for ([_]std.posix.fd_t{ wake_fd, interrupt_reader }, [_]u64{ native.wake_token, native.interrupt_token }) |fd, token| {
        var event: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .u64 = token } };
        try updateRegistration(epoll_fd, linux.EPOLL.CTL_ADD, fd, &event);
    }

    const self = try allocator.create(EPoller);
    self.* = .{
        ._allocator = allocator,
        ._epoll_fd = epoll_fd,
        ._wake_fd = wake_fd,
        ._tokens = .init(allocator),
    };
    return self;
}

pub fn deinit(ptr: *anyopaque) void {
    const self: *EPoller = @ptrCast(@alignCast(ptr));
    _ = std.c.close(self._epoll_fd);
    _ = std.c.close(self._wake_fd);
    self._tokens.deinit();
    self._allocator.destroy(self);
}

fn add(ptr: *anyopaque, socket: std.Io.net.Stream, token: u64, options: Poller.WatchOptions) !void {
    const self: *EPoller = @ptrCast(@alignCast(ptr));
    try native.validateToken(token);

    const fd = socket.socket.handle;
    const entry = try self._tokens.getOrPut(fd);

    if (entry.found_existing) return error.EventAlreadyRegistered;

    errdefer _ = self._tokens.remove(fd);
    entry.value_ptr.* = token;

    try native.setNonblocking(fd);
    var event = socketEvent(token, options);
    try updateRegistration(self._epoll_fd, linux.EPOLL.CTL_ADD, fd, &event);
}

fn modify(ptr: *anyopaque, socket: std.Io.net.Stream, options: Poller.WatchOptions) !void {
    const self: *EPoller = @ptrCast(@alignCast(ptr));
    const fd = socket.socket.handle;
    const token = self._tokens.get(fd) orelse return error.EventNotRegistered;
    var event = socketEvent(token, options);
    try updateRegistration(self._epoll_fd, linux.EPOLL.CTL_MOD, fd, &event);
}

fn remove(ptr: *anyopaque, socket: std.Io.net.Stream) !void {
    const self: *EPoller = @ptrCast(@alignCast(ptr));
    const fd = socket.socket.handle;
    if (!self._tokens.remove(fd)) return error.EventNotRegistered;

    try updateRegistration(self._epoll_fd, linux.EPOLL.CTL_DEL, fd, null);
}

fn socketEvent(token: u64, options: Poller.WatchOptions) linux.epoll_event {
    var events: u32 = 0;
    if (options.read) {
        events |= linux.EPOLL.IN | linux.EPOLL.RDHUP;
    }
    if (options.write) {
        events |= linux.EPOLL.OUT;
    }

    return .{
        .events = events,
        .data = .{ .u64 = token },
    };
}

fn updateRegistration(fd: std.posix.fd_t, operation: u32, socket_fd: std.posix.fd_t, event: ?*linux.epoll_event) !void {
    while (true) {
        const rc = std.c.epoll_ctl(fd, @intCast(operation), socket_fd, event);
        if (std.posix.errno(rc) == .INTR) continue;

        _ = try native.check(rc);
        return;
    }
}

fn wake(ptr: *anyopaque) !void {
    const self: *EPoller = @ptrCast(@alignCast(ptr));
    const increment: u64 = 1;

    while (true) {
        const rc = std.c.write(self._wake_fd, std.mem.asBytes(&increment), @sizeOf(u64));
        if (std.posix.errno(rc) == .INTR) continue;
        if (std.posix.errno(rc) == .AGAIN) return;

        _ = try native.check(@intCast(rc));
        return;
    }
}

fn wait(ptr: *anyopaque, buffer: *Poller.EventBuffer, timeout_ms: ?time.DurationMs) ![]Poller.Event {
    const self: *EPoller = @ptrCast(@alignCast(ptr));
    const timeout: c_int = if (timeout_ms) |ms| @intCast(@min(ms, std.math.maxInt(c_int))) else -1;
    var events: [Poller.event_capacity]linux.epoll_event = undefined;
    const rc = std.c.epoll_wait(self._epoll_fd, &events, events.len, timeout);

    if (std.posix.errno(rc) == .INTR) return buffer[0..0];

    const count: usize = @intCast(try native.check(rc));
    var written: usize = 0;
    var notified = false;

    for (events[0..count]) |event| {
        const token = event.data.u64;

        if (token == native.wake_token or token == native.interrupt_token) {
            if (token == native.wake_token) try self.consumeWake();

            if (notified) continue;

            notified = true;
            buffer[written] = .worker_notified;
        } else {
            buffer[written] = .{
                .socket_ready = .{
                    .token = token,
                    .readable = event.events & linux.EPOLL.IN != 0,
                    .writable = event.events & linux.EPOLL.OUT != 0,
                    .read_closed = event.events & (linux.EPOLL.RDHUP | linux.EPOLL.HUP) != 0,
                    // A full hangup also wakes a blocked writer. RDHUP only wakes reads.
                    .has_error = event.events & (linux.EPOLL.ERR | linux.EPOLL.HUP) != 0,
                },
            };
        }

        written += 1;
    }

    return buffer[0..written];
}

fn consumeWake(self: *EPoller) !void {
    var count: u64 = undefined;
    while (true) {
        const rc = std.c.read(self._wake_fd, std.mem.asBytes(&count), @sizeOf(u64));

        if (std.posix.errno(rc) == .INTR) continue;

        if (std.posix.errno(rc) == .AGAIN) return;

        _ = try native.check(@intCast(rc));
        return;
    }
}

pub const vtable: Poller.VTable = .{
    .add = add,
    .modify = modify,
    .remove = remove,
    .wait = wait,
    .wake = wake,
    .deinit = deinit,
};
