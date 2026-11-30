const std = @import("std");
const time = @import("../../time.zig");
const ClientSession = @import("../session.zig");

const Poller = @This();

ptr: *anyopaque,
vtable: *const VTable,

pub const WatchOptions = struct {
    read: bool,
    write: bool,
};

pub const EventBuffer = [64]Event;
pub const Event = union(enum) {
    worker_notified,
    socket_ready: SocketReady,

    pub const SocketReady = struct {
        token: u64,
        readable: bool = false,
        writable: bool = false,
        // The read side reported closure. Buffered data may still remain.
        read_closed: bool = false,
        // The socket reported an error that needs handling.
        has_error: bool = false,
    };
};

pub const VTable = struct {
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
    // Release a current or future wait even if wake failed. Safe to call more than once.
    interruptWait: *const fn (*anyopaque) void,
    // Release all backend-owned descriptors after the worker has joined.
    deinit: *const fn (*anyopaque) void,
};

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

pub fn interruptWait(self: *Poller) void {
    self.vtable.interruptWait(self.ptr);
}

pub fn deinit(self: *Poller) void {
    self.vtable.deinit(self.ptr);
}
