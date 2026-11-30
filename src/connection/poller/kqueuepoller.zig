const std = @import("std");
const time = @import("../../time.zig");
const Poller = @import("interface.zig");
const WaitInterrupt = @import("wait_interrupt.zig");
const native = @import("native.zig");

const KqueuePoller = @This();
const c = std.c;

_allocator: std.mem.Allocator,
_kqueue_fd: std.posix.fd_t,
_interrupt: WaitInterrupt,

// User event identifiers are separate from socket descriptors.
const wake_event: c.Kevent = .{
    // USER space event named 1
    .ident = 1,
    .filter = c.EVFILT.USER,
    .flags = 0,
    .fflags = 0,
    .data = 0,
    .udata = 0,
};

pub fn init(allocator: std.mem.Allocator) !*KqueuePoller {
    const kqueue_fd = try native.check(c.kqueue());
    errdefer _ = c.close(kqueue_fd);
    try native.setCloseOnExec(kqueue_fd);
    const interrupt = try WaitInterrupt.init();
    errdefer interrupt.deinit();

    var wake_change = wake_event;
    // this is normal wake which means "check for work". we need both ADD and CLEAR to clear the ADD.
    // Without CLEAR, that same wake could keep making wait() return even when there is no work left.
    wake_change.flags = c.EV.ADD | c.EV.CLEAR;
    // Watch for a normal wake or EOF on the interrupt reader when the writer shuts down.
    const changes = [_]c.Kevent{ wake_change, .{
        .ident = @intCast(interrupt.reader),
        .filter = c.EVFILT.READ,
        .flags = c.EV.ADD,
        .fflags = 0,
        .data = 0,
        .udata = 0,
    } };
    try submitChanges(kqueue_fd, &changes);

    const self = try allocator.create(KqueuePoller);
    self.* = .{
        ._allocator = allocator,
        ._kqueue_fd = kqueue_fd,
        ._interrupt = interrupt,
    };
    return self;
}

pub fn deinit(ptr: *anyopaque) void {
    const self: *KqueuePoller = @ptrCast(@alignCast(ptr));
    _ = c.close(self._kqueue_fd);
    self._interrupt.deinit();
    self._allocator.destroy(self);
}

pub fn poller(self: *KqueuePoller) Poller {
    return .{ .ptr = self, .vtable = &vtable };
}

fn wake(ptr: *anyopaque) !void {
    const self: *KqueuePoller = @ptrCast(@alignCast(ptr));
    var trigger = wake_event;
    trigger.fflags = c.NOTE.TRIGGER;
    try submitChanges(self._kqueue_fd, &.{trigger});
}

fn submitChanges(fd: std.posix.fd_t, changes: []const c.Kevent) !void {
    while (true) {
        const rc = c.kevent(
            fd,
            changes.ptr,
            @intCast(changes.len),
            &.{},
            0,
            null,
        );

        if (std.posix.errno(rc) == .INTR) continue;

        _ = try native.check(rc);
        return;
    }
}

fn wait(ptr: *anyopaque, buffer: *Poller.EventBuffer, timeout_ms: ?time.DurationMs) ![]Poller.Event {
    const self: *KqueuePoller = @ptrCast(@alignCast(ptr));
    const timeout: ?c.timespec = if (timeout_ms) |ms| .{
        .sec = @intCast(ms / std.time.ms_per_s),
        .nsec = @intCast((ms % std.time.ms_per_s) * std.time.ns_per_ms),
    } else null;

    var event: [1]c.Kevent = undefined;
    const rc = c.kevent(
        self._kqueue_fd,
        &.{},
        0,
        &event,
        event.len,
        if (timeout) |*ts| ts else null,
    );

    if (std.posix.errno(rc) == .INTR) return buffer[0..0];
    if (try native.check(rc) == 0) return buffer[0..0];

    buffer[0] = .worker_notified;
    return buffer[0..1];
}

fn interruptWait(ptr: *anyopaque) void {
    const self: *KqueuePoller = @ptrCast(@alignCast(ptr));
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
