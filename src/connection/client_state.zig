const std = @import("std");
const protocol = @import("../protocol.zig");
const ClientRegistry = @import("client_registry.zig");
const ConnectionReport = @import("report.zig");
const ConnectionContext = @import("context.zig");

const ClientState = @This();

pub const ConnectionError = error{MissingConnectionContext};
pub const Error = std.mem.Allocator.Error || ConnectionError;

_db_index: u32 = 0,
_resp: protocol.Resp = protocol.Resp2.resp(),
_live_connection: ?LiveConnection = null,

const LiveConnection = struct {
    metadata: Metadata,
    registry: *ClientRegistry,
    report: ConnectionReport,
};

pub const Metadata = struct {
    id: u64,
    peer_endpoint: std.Io.net.IpAddress,
    local_endpoint: std.Io.net.IpAddress,
    descriptor: std.Io.net.Socket.Handle,
    registered_at: std.Io.Timestamp,
};

pub const LiveConfig = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    registry: *ClientRegistry,
    metadata: Metadata,
};

// Detached holds command state only. Live also tracks a network connection.
pub const InitConfig = union(enum) {
    detached,
    live: LiveConfig,
};

pub fn init(config: InitConfig) ClientState {
    return switch (config) {
        .detached => .{},
        .live => |live| .{ ._live_connection = .{
            .metadata = live.metadata,
            .registry = live.registry,
            .report = ConnectionReport.init(live.io, live.allocator, live.metadata.registered_at),
        } },
    };
}

// The registry must stop borrowing this state before it is freed.
pub fn deinit(self: *ClientState) void {
    if (self._live_connection) |*live| live.report.deinit();
    self.* = undefined;
}

pub fn dbIndex(self: *const ClientState) u32 {
    return self._db_index;
}

pub fn resp(self: *const ClientState) protocol.Resp {
    return self._resp;
}

pub fn selectDb(self: *ClientState, index: u32) void {
    self._db_index = index;
    self.recordSelection();
}

pub fn selectResp(self: *ClientState, selected: protocol.Resp) void {
    self._resp = selected;
    self.recordSelection();
}

fn recordSelection(self: *ClientState) void {
    if (self._live_connection) |*live| live.report.recordDbAndProto(self.dbIndex(), self.resp().version());
}

pub fn connectionId(self: *const ClientState) ConnectionError!u64 {
    if (self._live_connection) |*live| return live.metadata.id;
    return error.MissingConnectionContext;
}

pub const Snapshot = ConnectionContext.Snapshot;
pub const LiveSnapshots = ConnectionContext.LiveSnapshots;

pub fn snapshotCurrent(self: *ClientState, io: std.Io, allocator: std.mem.Allocator) Error!Snapshot {
    const live = if (self._live_connection) |*live| live else return error.MissingConnectionContext;
    return snapshot(live, io, allocator);
}

pub fn snapshotLive(self: *const ClientState, io: std.Io, allocator: std.mem.Allocator) Error!LiveSnapshots {
    const live = if (self._live_connection) |*live| live else return error.MissingConnectionContext;
    return live.registry.snapshotLive(io, allocator);
}

pub fn setLibraryInfo(self: *ClientState, attribute: ConnectionReport.LibraryAttribute, value: []const u8) Error!void {
    const live = if (self._live_connection) |*live| live else return error.MissingConnectionContext;
    try live.report.setLibraryInfo(attribute, value);
}

pub fn recordRead(self: *ClientState, io: std.Io, count: u64) void {
    if (count == 0) return;
    if (self._live_connection) |*live| live.report.recordRead(count, std.Io.Clock.awake.now(io));
}

pub fn recordWrite(self: *ClientState, io: std.Io, count: u64) void {
    if (count == 0) return;
    if (self._live_connection) |*live| live.report.recordWrite(count, std.Io.Clock.awake.now(io));
}

pub fn recordDispatch(self: *ClientState, name: []const u8) void {
    if (self._live_connection) |*live| live.report.recordDispatch(name);
}

fn snapshot(live: *LiveConnection, io: std.Io, allocator: std.mem.Allocator) std.mem.Allocator.Error!Snapshot {
    const metadata = live.metadata;
    return .{
        .id = metadata.id,
        .descriptor = metadata.descriptor,
        .peer_endpoint = metadata.peer_endpoint,
        .local_endpoint = metadata.local_endpoint,
        .registered_at = metadata.registered_at,
        .sampled_at = std.Io.Clock.awake.now(io),
        .report = try live.report.snapshot(allocator),
    };
}

test "client state starts in RESP2 and keeps protocol selection per client" {
    const testing = std.testing;
    var first = ClientState.init(.detached);
    const second = ClientState.init(.detached);
    try testing.expectEqual(protocol.Resp.Version.resp2, first.resp().version());
    try testing.expectEqual(protocol.Resp.Version.resp2, second.resp().version());

    first.selectResp(protocol.Resp3.resp());
    try testing.expectEqual(protocol.Resp.Version.resp3, first.resp().version());
    try testing.expectEqual(protocol.Resp.Version.resp2, second.resp().version());
    var buffer: [32]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try first.resp().writeReply(&writer, .{ .null_value = .bulk_string });
    try writer.flush();
    try testing.expectEqualStrings("_\r\n", writer.buffered());
    writer = std.Io.Writer.fixed(&buffer);
    try second.resp().writeReply(&writer, .{ .null_value = .bulk_string });
    try writer.flush();
    try testing.expectEqualStrings("$-1\r\n", writer.buffered());
}
