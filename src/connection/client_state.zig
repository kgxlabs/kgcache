const std = @import("std");
const protocol = @import("../protocol.zig");
const ClientRegistry = @import("client_registry.zig");
const ConnectionReport = @import("report.zig");
const ConnectionContext = @import("context.zig");
const LegacyClientState = @import("legacy_client_state.zig");

const ClientState = @This();

pub const ConnectionError = error{MissingConnectionContext};
pub const Error = std.mem.Allocator.Error || ConnectionError;

_commands: LegacyClientState = .{},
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
    return self._commands.db_index;
}

pub fn resp(self: *const ClientState) protocol.Resp {
    return self._commands.resp;
}

pub fn selectDb(self: *ClientState, index: u32) void {
    self._commands.db_index = index;
    self.recordSelection();
}

pub fn selectResp(self: *ClientState, selected: protocol.Resp) void {
    self._commands.resp = selected;
    self.recordSelection();
}

pub fn recordSelection(self: *ClientState) void {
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

// Existing command handlers borrow this context only during execute.
pub fn commandContext(self: *ClientState) ConnectionContext {
    const live = &self._live_connection.?;
    return ConnectionContext.init(live.metadata.id, live, &context_vtable);
}

fn connection(ptr: *anyopaque) *LiveConnection {
    return @ptrCast(@alignCast(ptr));
}

fn snapshot(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator) ConnectionContext.Error!Snapshot {
    const live = connection(ptr);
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

const context_vtable: ConnectionContext.VTable = .{
    .snapshot_current = snapshot,
    .snapshot_live = LiveContext.list,
    .set_library_info = LiveContext.setLibrary,
    .record_read = LiveContext.read,
    .record_write = LiveContext.write,
    .record_dispatch = LiveContext.dispatch,
    .record_db_and_proto = LiveContext.selection,
};

const LiveContext = struct {
    fn list(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator) ConnectionContext.Error!LiveSnapshots {
        return connection(ptr).registry.snapshotLive(io, allocator);
    }

    fn setLibrary(ptr: *anyopaque, attribute: ConnectionReport.LibraryAttribute, value: []const u8) ConnectionContext.Error!void {
        try connection(ptr).report.setLibraryInfo(attribute, value);
    }

    fn read(ptr: *anyopaque, count: u64, at: std.Io.Timestamp) void {
        connection(ptr).report.recordRead(count, at);
    }

    fn write(ptr: *anyopaque, count: u64, at: std.Io.Timestamp) void {
        connection(ptr).report.recordWrite(count, at);
    }

    fn dispatch(ptr: *anyopaque, name: []const u8) void {
        connection(ptr).report.recordDispatch(name);
    }

    fn selection(ptr: *anyopaque, index: u32, version: protocol.Resp.Version) void {
        connection(ptr).report.recordDbAndProto(index, version);
    }
};
