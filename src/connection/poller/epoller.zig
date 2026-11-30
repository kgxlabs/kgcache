const std = @import("std");
const time = @import("../../time.zig");
const Poller = @import("interface.zig");
const WaitInterrupt = @import("wait_interrupt.zig");
const native = @import("native.zig");

const EPoller = @This();
const linux = std.os.linux;

_allocator: std.mem.Allocator,
_epoll_fd: std.posix.fd_t,
_wake_fd: std.posix.fd_t,
_interrupt: WaitInterrupt,

pub fn init(allocator: std.mem.Allocator) !*EPoller {
    // crete an epoll instance and close the descriptor if the process itself got replaced.
    const epoll_fd = try native.check(std.c.epoll_create1(linux.EPOLL.CLOEXEC));
    errdefer _ = std.c.close(epoll_fd);
    // create a single file descriptor which holds the increment int
    const wake_fd = try native.check(std.c.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC));
    errdefer _ = std.c.close(wake_fd);
    // TODO: figure out if this needs to be generic or concrete or needs refactor
    const interrupt = try WaitInterrupt.init();
    errdefer interrupt.deinit();

    for ([_]std.posix.fd_t{ wake_fd, interrupt.reader }) |fd| {
        // event to tell if the descriptor is readable without having to wait
        var event: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .fd = fd } };
        // save it to kernel
        _ = try native.check(std.c.epoll_ctl(epoll_fd, linux.EPOLL.CTL_ADD, fd, &event));
    }

    const self = try allocator.create(EPoller);
    self.* = .{
        ._allocator = allocator,
        ._epoll_fd = epoll_fd,
        ._wake_fd = wake_fd,
        ._interrupt = interrupt,
    };
    return self;
}

pub fn deinit(ptr: *anyopaque) void {
    const self: *EPoller = @ptrCast(@alignCast(ptr));
    _ = std.c.close(self._epoll_fd);
    _ = std.c.close(self._wake_fd);
    self._interrupt.deinit();
    self._allocator.destroy(self);
}

pub fn poller(self: *EPoller) Poller {
    return .{ .ptr = self, .vtable = &vtable };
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
    var events: [1]linux.epoll_event = undefined;
    const rc = std.c.epoll_wait(self._epoll_fd, &events, events.len, timeout);

    // if times out return empty slice
    if (std.posix.errno(rc) == .INTR) return buffer[0..0];
    if (try native.check(rc) == 0) return buffer[0..0];

    // Consume normal wakes. The interrupt socket stays readable through shutdown.
    if (events[0].data.fd == self._wake_fd) {
        var count: u64 = undefined;
        while (true) {
            const n = std.c.read(self._wake_fd, std.mem.asBytes(&count), @sizeOf(u64));
            if (std.posix.errno(n) == .INTR) continue;
            _ = try native.check(@intCast(n));
            break;
        }
    }

    buffer[0] = .worker_notified;
    return buffer[0..1];
}

fn interruptWait(ptr: *anyopaque) void {
    const self: *EPoller = @ptrCast(@alignCast(ptr));
    self._interrupt.signal();
}

const vtable: Poller.VTable = .{
    .add = native.add,
    .modify = native.modify,
    .remove = native.remove,
    .wait = wait,
    .wake = wake,
    .interruptWait = interruptWait,
    .deinit = deinit,
};
