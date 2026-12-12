const std = @import("std");
const ClientState = @import("client_state.zig");
const Lock = @import("../lock.zig");

const ClientRegistry = @This();
_lock: Lock,
// Borrows client pointers. Sessions unregister before freeing their clients.
_clients: std.AutoHashMap(u64, *ClientState),

pub const RegisterError = std.mem.Allocator.Error || ClientState.ConnectionError || error{
    DuplicateConnectionId,
};

pub const SnapshotError = std.mem.Allocator.Error;

pub fn init(
    io: std.Io,
    allocator: std.mem.Allocator,
) ClientRegistry {
    return .{
        ._lock = Lock.init(io),
        ._clients = .init(allocator),
    };
}

pub fn register(
    self: *ClientRegistry,
    client: *ClientState,
) RegisterError!void {
    const id = try client.connectionId();
    var tx = self._lock.beginUncancelable();
    defer tx.end();

    const entry = try self._clients.getOrPut(id);
    if (entry.found_existing) return error.DuplicateConnectionId;

    entry.value_ptr.* = client;
}

pub fn unregister(
    self: *ClientRegistry,
    id: u64,
) void {
    var tx = self._lock.beginUncancelable();
    defer tx.end();
    _ = self._clients.remove(id);
}

pub fn snapshotLive(
    self: *ClientRegistry,
    io: std.Io,
    allocator: std.mem.Allocator,
) SnapshotError!ClientState.LiveSnapshots {
    var tx = self._lock.beginUncancelable();
    defer tx.end();

    const items = try allocator.alloc(ClientState.Snapshot, self._clients.count());
    errdefer allocator.free(items);

    var copied: usize = 0;
    errdefer for (items[0..copied]) |*item| item.deinit();

    var clients = self._clients.valueIterator();
    while (clients.next()) |client| {
        items[copied] = client.*.snapshotCurrent(io, allocator) catch |err| switch (err) {
            error.MissingConnectionContext => unreachable, // register requires a live client
            error.OutOfMemory => return error.OutOfMemory,
        };
        copied += 1;
    }

    return .{ .items = items, .allocator = allocator };
}

// Call after all users have stopped. Client allocations belong to sessions.
pub fn deinit(self: *ClientRegistry) void {
    self._clients.deinit();
    self.* = undefined;
}
