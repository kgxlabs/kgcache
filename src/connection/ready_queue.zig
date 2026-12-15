const std = @import("std");
const ClientSession = @import("session.zig");

const ReadyQueue = @This();

pub const ReadySession = struct {
    session: *ClientSession,
    ready_since_ns: std.Io.Timestamp,
    signals: ClientSession.ReadySignals,
};

_head: ?*ClientSession = null,
_tail: ?*ClientSession = null,

// Worker-only. Merge duplicates and preserve the original queued timestamp.
pub fn push(self: *ReadyQueue, session: *ClientSession, signals: ClientSession.ReadySignals, now_ns: std.Io.Timestamp) void {
    const ready = &session._ready;
    ready.signals.readable = ready.signals.readable or signals.readable;
    ready.signals.writable = ready.signals.writable or signals.writable;
    ready.signals.read_closed = ready.signals.read_closed or signals.read_closed;
    ready.signals.has_error = ready.signals.has_error or signals.has_error;
    ready.signals.local_work = ready.signals.local_work or signals.local_work;
    if (ready.since_ns != null) return;

    ready.since_ns = now_ns;
    ready.previous = self._tail;
    ready.next = null;
    if (self._tail) |tail| {
        tail._ready.next = session;
    } else {
        self._head = session;
    }
    self._tail = session;
}

// Unlink and capture signals before processing.
// Assign a new timestamp when the session is queued again.
pub fn pop(self: *ReadyQueue) !?ReadySession {
    const session = self._head orelse return null;
    const ready: ReadySession = .{
        .session = session,
        .ready_since_ns = session._ready.since_ns.?,
        .signals = session._ready.signals,
    };
    try self.remove(session);
    return ready;
}

// Validate endpoints before changing links. Errors leave the queue unchanged.
pub fn remove(self: *ReadyQueue, session: *ClientSession) !void {
    const ready = &session._ready;
    if (ready.since_ns == null) return;

    if (ready.previous == null and self._head != session) return error.InvalidReadyQueueState;
    if (ready.next == null and self._tail != session) return error.InvalidReadyQueueState;

    if (ready.previous) |previous| {
        previous._ready.next = ready.next;
    } else {
        self._head = ready.next;
    }

    if (ready.next) |next| {
        next._ready.previous = ready.previous;
    } else {
        self._tail = ready.previous;
    }
    ready.* = .{};
}

pub fn oldestTimestamp(self: *const ReadyQueue) ?std.Io.Timestamp {
    const session = self._head orelse return null;
    return session._ready.since_ns;
}

pub fn isEmpty(self: *const ReadyQueue) bool {
    return self._head == null;
}
