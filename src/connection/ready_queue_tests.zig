const std = @import("std");
const ClientSession = @import("session.zig");
const ReadyQueue = @import("ready_queue.zig");
const testing = std.testing;

test "ready queue merges signals while preserving FIFO order and wait time" {
    var queue: ReadyQueue = .{};
    var first: ClientSession = undefined;
    var second: ClientSession = undefined;
    first._ready = .{};
    second._ready = .{};
    try testing.expect(queue.isEmpty());
    try testing.expectEqual(null, try queue.pop());
    try testing.expectEqual(null, queue.oldestTimestamp());

    queue.push(&first, .{ .readable = true }, at(1));
    queue.push(&second, .{ .writable = true }, at(2));
    queue.push(&first, .{ .writable = true, .read_closed = true, .has_error = true, .local_work = true }, at(3));
    try testing.expectEqual(at(1), queue.oldestTimestamp().?);
    const ready = (try queue.pop()).?;
    try testing.expectEqual(&first, ready.session);
    try testing.expectEqual(at(1), ready.ready_since_ns);
    try testing.expectEqualDeep(ClientSession.ReadySignals{
        .readable = true,
        .writable = true,
        .read_closed = true,
        .has_error = true,
        .local_work = true,
    }, ready.signals);
    try testing.expectEqualDeep(ClientSession.ReadyState{}, first._ready);
    try testing.expectEqual(at(2), queue.oldestTimestamp().?);

    queue.push(&first, .{ .local_work = true }, at(4));
    try testing.expectEqual(&second, (try queue.pop()).?.session);
    const continuation = (try queue.pop()).?;
    try testing.expectEqual(&first, continuation.session);
    try testing.expectEqual(at(4), continuation.ready_since_ns);
    try testing.expectEqualDeep(ClientSession.ReadySignals{ .local_work = true }, continuation.signals);
    try testing.expect(queue.isEmpty());
    try testing.expectEqual(null, queue.oldestTimestamp());
}

test "ready queue removes head middle tail and already removed sessions" {
    var queue: ReadyQueue = .{};
    var sessions: [4]ClientSession = undefined;
    for (&sessions, 0..) |*session, i| {
        session._ready = .{};
        queue.push(session, .{ .readable = true }, at(@intCast(i)));
    }
    try queue.remove(&sessions[1]);
    try queue.remove(&sessions[1]);
    try testing.expectEqualDeep(ClientSession.ReadyState{}, sessions[1]._ready);
    try queue.remove(&sessions[3]);
    try queue.remove(&sessions[0]);
    try testing.expectEqual(at(2), queue.oldestTimestamp().?);
    try testing.expectEqual(&sessions[2], (try queue.pop()).?.session);
    try testing.expect(queue.isEmpty());
    queue.push(&sessions[1], .{ .writable = true }, at(10));
    try queue.remove(&sessions[1]);
    try testing.expect(queue.isEmpty());
    try testing.expectEqual(null, queue._tail);
}

fn at(ns: i96) std.Io.Timestamp {
    return .fromNanoseconds(ns);
}
