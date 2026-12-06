const std = @import("std");
const time = @import("../../time.zig");
const Poller = @import("interface.zig");
const native = @import("native.zig");

const KqueuePoller = @This();
const c = std.c;

const Registration = struct {
    token: u64,
    options: Poller.WatchOptions,
};

_allocator: std.mem.Allocator,
_kqueue_fd: std.posix.fd_t,
// NOTE: We need to save both token and options because
// read and write are separate filters and partial failtures can happen and we need to roll back if that happens.
// So we need to know what is the previous state
_registrations: std.AutoHashMap(std.posix.fd_t, Registration),

// User event identifiers are separate from socket descriptors.
const wake_event: c.Kevent = .{
    .ident = 1,
    .filter = c.EVFILT.USER,
    .flags = 0,
    .fflags = 0,
    .data = 0,
    .udata = native.wake_token,
};

pub fn init(allocator: std.mem.Allocator, interrupt_reader: std.posix.fd_t) !*KqueuePoller {
    const kqueue_fd = try native.check(c.kqueue());
    errdefer _ = c.close(kqueue_fd);
    try native.setCloseOnExec(kqueue_fd);

    var wake_change = wake_event;
    wake_change.flags = c.EV.ADD | c.EV.CLEAR;
    // Watch for a normal wake or EOF on the interrupt reader when the writer shuts down.
    const changes = [_]c.Kevent{ wake_change, .{
        .ident = @intCast(interrupt_reader),
        .filter = c.EVFILT.READ,
        .flags = c.EV.ADD,
        .fflags = 0,
        .data = 0,
        .udata = native.interrupt_token,
    } };
    try submitChanges(kqueue_fd, &changes);

    const self = try allocator.create(KqueuePoller);
    self.* = .{
        ._allocator = allocator,
        ._kqueue_fd = kqueue_fd,
        ._registrations = .init(allocator),
    };
    return self;
}

pub fn deinit(ptr: *anyopaque) void {
    const self: *KqueuePoller = @ptrCast(@alignCast(ptr));
    _ = c.close(self._kqueue_fd);
    self._registrations.deinit();
    self._allocator.destroy(self);
}

fn add(ptr: *anyopaque, socket: std.Io.net.Stream, token: u64, options: Poller.WatchOptions) !void {
    const self: *KqueuePoller = @ptrCast(@alignCast(ptr));
    try native.validateToken(token);

    const fd = socket.socket.handle;
    const entry = try self._registrations.getOrPut(fd);
    if (entry.found_existing) return error.EventAlreadyRegistered;

    errdefer _ = self._registrations.remove(fd);
    entry.value_ptr.* = .{ .token = token, .options = options };

    try native.setNonblocking(fd);
    try self.setFilters(fd, token, options, null, submitChanges);
}

fn modify(ptr: *anyopaque, socket: std.Io.net.Stream, options: Poller.WatchOptions) !void {
    const self: *KqueuePoller = @ptrCast(@alignCast(ptr));
    const fd = socket.socket.handle;
    const registration = self._registrations.getPtr(fd) orelse return error.EventNotRegistered;

    try self.setFilters(fd, registration.token, options, registration.options, submitChanges);
    registration.options = options;
}

fn remove(ptr: *anyopaque, socket: std.Io.net.Stream) !void {
    const self: *KqueuePoller = @ptrCast(@alignCast(ptr));
    const fd = socket.socket.handle;
    const registration = self._registrations.fetchRemove(fd) orelse return error.EventNotRegistered;
    var first_error: ?anyerror = null;

    for ([_]i16{ c.EVFILT.READ, c.EVFILT.WRITE }) |filter| {
        const change = socketChange(fd, registration.value.token, filter, c.EV.DELETE);
        submitChanges(self._kqueue_fd, &.{change}) catch |err| {
            if (err != error.EventNotRegistered and first_error == null) first_error = err;
        };
    }

    if (first_error) |err| return err;
}

fn setFilters(
    self: *KqueuePoller,
    fd: std.posix.fd_t,
    token: u64,
    options: Poller.WatchOptions,
    previous: ?Poller.WatchOptions,
    comptime submit: fn (std.posix.fd_t, []const c.Kevent) anyerror!void,
) !void {
    const add_flag: u16 = if (previous == null) c.EV.ADD else 0;
    const read_change = socketChange(fd, token, c.EVFILT.READ, add_flag | interestFlag(options.read));
    const write_change = socketChange(fd, token, c.EVFILT.WRITE, add_flag | interestFlag(options.write));
    try submit(self._kqueue_fd, &.{read_change});

    submit(self._kqueue_fd, &.{write_change}) catch |err| {
        const rollback = socketChange(fd, token, c.EVFILT.READ, if (previous) |old| interestFlag(old.read) else c.EV.DELETE);
        try submit(self._kqueue_fd, &.{rollback});

        return err;
    };
}

fn interestFlag(enabled: bool) u16 {
    return if (enabled) c.EV.ENABLE else c.EV.DISABLE;
}

fn socketChange(fd: std.posix.fd_t, token: u64, filter: i16, flags: u16) c.Kevent {
    return .{
        .ident = @intCast(fd),
        .filter = filter,
        .flags = flags,
        .fflags = 0,
        .data = 0,
        .udata = @intCast(token),
    };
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

    var events: [Poller.event_capacity]c.Kevent = undefined;
    const rc = c.kevent(
        self._kqueue_fd,
        &.{},
        0,
        &events,
        events.len,
        if (timeout) |*ts| ts else null,
    );

    if (std.posix.errno(rc) == .INTR) return buffer[0..0];
    const count: usize = @intCast(try native.check(rc));
    var written: usize = 0;
    var notified = false;
    for (events[0..count]) |event| {
        const token: u64 = event.udata;
        if (token == native.wake_token or token == native.interrupt_token) {
            if (notified) continue;
            notified = true;
            buffer[written] = .worker_notified;
        } else {
            const read = event.filter == c.EVFILT.READ;
            const write = event.filter == c.EVFILT.WRITE;
            const eof = event.flags & c.EV.EOF != 0;
            buffer[written] = .{ .socket_ready = .{
                .token = token,
                .readable = read,
                .writable = write,
                .read_closed = read and eof,
                .has_error = event.flags & c.EV.ERROR != 0 or event.fflags != 0 or (write and eof),
            } };
        }
        written += 1;
    }
    return buffer[0..written];
}

pub const vtable: Poller.VTable = .{
    .add = add,
    .modify = modify,
    .remove = remove,
    .wait = wait,
    .wake = wake,
    .deinit = deinit,
};

test "kqueue poller rolls back a partial add or modify when the write filter fails" {
    const builtin = @import("builtin");
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const FailWrite = struct {
        fn submit(fd: std.posix.fd_t, changes: []const c.Kevent) !void {
            if (changes[0].filter == c.EVFILT.WRITE) return error.TestWriteFilterFailed;
            try submitChanges(fd, changes);
        }
    };

    var poller = try Poller.init(KqueuePoller, std.testing.allocator);
    defer poller.deinit();
    const self: *KqueuePoller = @ptrCast(@alignCast(poller.ptr));
    var pair: [2]std.posix.fd_t = undefined;
    _ = try native.check(c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair));
    defer for (pair) |fd| {
        _ = c.close(fd);
    };
    _ = try native.check(@intCast(c.write(pair[1], "x", 1)));
    try std.testing.expectError(error.TestWriteFilterFailed, self.setFilters(pair[0], 7, .{ .read = true, .write = true }, null, FailWrite.submit));
    var events: Poller.EventBuffer = undefined;
    try std.testing.expectEqual(0, (try poller.wait(&events, 0)).len);

    const stream: std.Io.net.Stream = .{ .socket = .{ .handle = pair[0], .address = .{ .ip4 = .loopback(0) } } };
    const original: Poller.WatchOptions = .{ .read = true, .write = false };
    try poller.add(stream, 7, original);
    defer poller.remove(stream) catch {};
    try std.testing.expectError(error.TestWriteFilterFailed, self.setFilters(pair[0], 7, .{ .read = false, .write = true }, original, FailWrite.submit));
    const ready = try poller.wait(&events, 1000);
    try std.testing.expectEqual(1, ready.len);
    try std.testing.expectEqualDeep(Poller.Event{ .socket_ready = .{ .token = 7, .readable = true } }, ready[0]);
}
