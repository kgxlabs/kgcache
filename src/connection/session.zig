const std = @import("std");
const protocol = @import("../protocol.zig");
const request_decoder = protocol.request_decoder;
const commander = @import("../commander.zig");
const ClientRegistry = @import("client_registry.zig");
const ClientState = @import("client_state.zig");
const store = @import("../store.zig");
const logging = @import("../logger.zig");
const ServerBudget = @import("server_budget.zig");
const socket_metadata = @import("socket_metadata.zig");
const transport = @import("transport.zig");
const Admission = @import("admission.zig");

const ClientSession = @This();

pub const CreateError = std.mem.Allocator.Error;
pub const PublishError = ClientRegistry.RegisterError;

_io: std.Io,
_allocator: std.mem.Allocator,
_data_store: *store.Store,
_logger: logging.Logger,
_stream: std.Io.net.Stream,
_state: ClientState,
_buffer: InputBuffer,
_registry: *ClientRegistry,
_lifecycle: Lifecycle = .starting,
// Setup moves these charges only after all fallible publication succeeds.
_server_reservation: ?ServerBudget.Reservation = null,
_worker_buffer_charge: usize = 0,
_ready: ReadyState = .{},
_admission: ?*Admission = null,
_transport: transport.Interface,
_pending: []u8 = &.{},
_sent: usize = 0,
_needs_input: bool = true,
_read_blocked: bool = false,
_write_blocked: bool = false,
_close_after_reply: bool = false,
_watch: WatchOptions = .{ .read = true, .write = false },

pub const max_reply_bytes: usize = 1024 * 1024;

pub fn initialBufferCapacity(size: usize) usize {
    return @min(size, request_decoder.network_limits.max_frame_bytes);
}

pub const SessionId = u64;

pub const ReadySignals = struct {
    readable: bool = false,
    writable: bool = false,
    read_closed: bool = false,
    has_error: bool = false,
    local_work: bool = false,
};

pub const ReadyState = struct {
    previous: ?*ClientSession = null,
    next: ?*ClientSession = null,
    since_ns: ?std.Io.Timestamp = null,
    signals: ReadySignals = .{},
};

pub const ProcessingBudget = struct {
    max_commands: usize,
    max_read_bytes: usize,
    max_write_bytes: usize,
    max_duration_ns: std.Io.Duration,
};

pub const WatchOptions = struct {
    read: bool,
    write: bool,
};

// runnable: there is still work to process now, but the budget is used up.
// waiting: we need read or write readiness to continue. Return for now so
// the worker can process other sessions without blocking the event loop.
// closed: this session is finished. Close it and release its resources.
pub const ProcessingOutcome = union(enum) {
    runnable: ReadySignals,
    waiting: WatchOptions,
    closed,
};

pub const Lifecycle = enum {
    starting,
    running,
    stopping,
    finished,
};

pub const InitConfig = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    store: *store.Store,
    logger: logging.Logger,
    id: SessionId,
    stream: std.Io.net.Stream,
    registry: *ClientRegistry,
    buffer_size: usize,
    transport: ?transport.Interface = null,
    local_endpoint: ?std.Io.net.IpAddress = null,
};

pub fn init(config: InitConfig) !ClientSession {
    const session_transport = config.transport orelse try transport.init();
    const local_endpoint = config.local_endpoint orelse try socket_metadata.localEndpoint(config.io, config.stream.socket.handle);
    const buffer = InputBuffer.init(config.allocator, config.buffer_size) catch |err| {
        config.logger.err("connection: failed to allocate buffer", err, @errorReturnTrace());
        return err;
    };

    const state = ClientState.init(.{ .live = .{
        .io = config.io,
        .allocator = config.allocator,
        .registry = config.registry,
        .metadata = .{
            .id = config.id,
            .peer_endpoint = config.stream.socket.address,
            .local_endpoint = local_endpoint,
            .descriptor = config.stream.socket.handle,
            .registered_at = std.Io.Clock.awake.now(config.io),
        },
    } });

    return .{
        ._io = config.io,
        ._transport = session_transport,
        ._allocator = config.allocator,
        ._data_store = config.store,
        ._logger = config.logger,
        ._stream = config.stream,
        ._state = state,
        ._buffer = buffer,
        ._registry = config.registry,
    };
}

// Unregister before calling. Stream and reservations belong to the caller.
pub fn deinit(self: *ClientSession) void {
    self._allocator.free(self._pending);
    self._state.deinit();
    self._buffer.deinit(self._allocator);
    self.* = undefined;
}

// An error is terminal. A later call cannot dispatch the same frame again.
pub fn process(self: *ClientSession, signals: ReadySignals, budget: ProcessingBudget) !ProcessingOutcome {
    if (self._server_reservation == null or self._admission == null) return error.InvalidSessionOwnership;

    errdefer self._lifecycle = .finished;
    if (signals.readable or signals.read_closed or signals.has_error) self._read_blocked = false;
    if (signals.writable or signals.has_error) self._write_blocked = false;

    const started = std.Io.Clock.awake.now(self._io);
    var remaining = budget;
    var attempted = false;
    while (self._lifecycle != .finished) {
        if (self._admission) |admission| {
            if (admission.lifecycle() != .running) break;
        }

        const action: enum { write, decode, read } = if (self._pending.len != 0) .write else if (self._needs_input) .read else .decode;
        if (action != .write and self._close_after_reply) break;
        if (action == .write and self._write_blocked) return .{ .waiting = .{ .read = false, .write = true } };
        if (action == .read and self._read_blocked) return .{ .waiting = .{ .read = true, .write = false } };

        const allowance = switch (action) {
            .write => remaining.max_write_bytes,
            .decode => remaining.max_commands,
            .read => remaining.max_read_bytes,
        };

        if (allowance == 0) return .{ .runnable = .{ .local_work = true } };
        // Give even a very short positive turn one attempt. Check between attempts.
        if (attempted) {
            const elapsed = @as(i128, std.Io.Clock.awake.now(self._io).nanoseconds) - started.nanoseconds;
            if (elapsed >= budget.max_duration_ns.toNanoseconds()) return .{ .runnable = .{ .local_work = true } };
        }
        attempted = true;

        const result = switch (action) {
            .write => self.flushSome(&remaining.max_write_bytes),
            .read => self.receiveSome(&remaining.max_read_bytes),
            .decode => {
                if (try self.decodeFrame()) remaining.max_commands -= 1;
                continue;
            },
        };

        result catch |err| switch (err) {
            error.Interrupted => continue,
            error.WouldBlock => switch (action) {
                .write => self._write_blocked = true,
                .read => self._read_blocked = true,
                .decode => unreachable,
            },
            error.ConnectionResetByPeer, error.SocketUnconnected => break,
            else => return err,
        };
    }

    self._lifecycle = .finished;
    return .closed;
}

fn flushSome(self: *ClientSession, allowance: *usize) !void {
    const unsent = self._pending[self._sent..];
    const limit = @min(unsent.len, allowance.*);
    const fd = self._stream.socket.handle;
    const count = try self._transport.write(fd, &.{unsent}, limit);

    if (count == 0) return error.WriteZero;
    if (count > limit) return error.InvalidWriteCount;

    self._state.recordWrite(self._io, count);
    self._sent += count;
    allowance.* -= count;

    // all pending bytes has been sent at this point
    if (self._sent == self._pending.len) self.freeReply();
}

fn receiveSome(self: *ClientSession, allowance: *usize) !void {
    const space = self.readSpace() catch |err| {
        if (err == error.FrameTooLarge) return self.terminalReply(parseErrorResponse(error.FrameTooLarge));

        self._logger.err("connection: input buffer growth failed", err, @errorReturnTrace());
        return self.terminalReply(internal_error_message);
    };

    const destination = space[0..@min(space.len, allowance.*)];
    const fd = self._stream.socket.handle;
    const count = try self._transport.read(fd, destination);
    // Reads only run after all complete frames and their replies drain.
    // Confirmed EOF discards any trailing incomplete frame.
    if (count == 0) {
        self._lifecycle = .finished;
        return;
    }

    if (count > destination.len) return error.InvalidReadCount;

    self._state.recordRead(self._io, count);
    self._buffer.write_pos += count;
    allowance.* -= count;
    self._needs_input = false;
}

fn decodeFrame(self: *ClientSession) !bool {
    const buffer = &self._buffer;
    const outcome = request_decoder.decode(buffer.bytes[buffer.read_pos..buffer.write_pos], self._allocator, request_decoder.network_limits) catch |err| {
        if (err == error.OutOfMemory) {
            self._logger.err("connection: request parsing failed", err, @errorReturnTrace());
            try self.terminalReply(internal_error_message);
        } else {
            try self.terminalReply(parseErrorResponse(err));
        }
        return false;
    };

    var decoded = switch (outcome) {
        .incomplete => {
            self._needs_input = true;
            return false;
        },
        .complete => |frame| frame,
    };
    defer decoded.deinit(self._allocator);

    buffer.read_pos += decoded.consumed;
    self._needs_input = buffer.read_pos == buffer.write_pos;
    try self.executeFrame(self._allocator, decoded.frame);

    return true;
}

fn executeFrame(self: *ClientSession, allocator: std.mem.Allocator, frame: protocol.CommandFrame) !void {
    const command = commander.init(allocator, frame) catch |err| {
        if (initErrorResponse(err)) |message| return self.stageReply(.{ .error_reply = message });

        self._logger.err("connection: command initialization failed", err, @errorReturnTrace());
        return self.terminalReply(internal_error_message);
    };
    defer command.deinit();

    const state = &self._state;
    state.recordDispatch(command.canonical_name);

    var result = command.execute(self._io, self._data_store, state) catch |err| {
        if (executeErrorResponse(err)) |message| return self.stageReply(.{ .error_reply = message });

        self._logger.err("connection: command execution failed", err, @errorReturnTrace());
        return self.terminalReply(internal_error_message);
    };
    defer result.deinit();

    try self.stageReply(result.value);
}

fn terminalReply(self: *ClientSession, message: []const u8) !void {
    self._close_after_reply = true;
    try self.stageReply(.{ .error_reply = message });
}

test "command dispatch shares client state with reply encoding and live reports" {
    const testing = std.testing;
    const TestNetwork = @import("test_network.zig");
    var network = TestNetwork.init(testing.io, 0);
    const io = network.io();
    var registry = ClientRegistry.init(io, testing.allocator);
    defer registry.deinit();
    var mock = store.MockStore.init();
    mock.num_databases_result = 16;
    var data_store = mock.store();
    var session = try ClientSession.init(.{
        .io = io,
        .allocator = testing.allocator,
        .store = &data_store,
        .logger = logging.NoopLogger.logger(),
        .id = 42,
        .stream = TestNetwork.stream(1),
        .local_endpoint = .{ .ip4 = .loopback(6379) },
        .registry = &registry,
        .buffer_size = 64,
    });
    defer session.deinit();
    try registry.register(session.clientState());
    defer registry.unregister(42);

    const cases = [_]struct { frame: protocol.CommandFrame, prefix: []const u8 }{
        .{ .frame = .{ .name = "SELECT", .arguments = &.{"2"} }, .prefix = "+OK\r\n" },
        .{ .frame = .{ .name = "SET", .arguments = &.{ "key", "value" } }, .prefix = "+OK\r\n" },
        .{ .frame = .{ .name = "HELLO", .arguments = &.{"3"} }, .prefix = "%7\r\n" },
        .{ .frame = .{ .name = "GET", .arguments = &.{"missing"} }, .prefix = "_\r\n" },
        .{ .frame = .{ .name = "CLIENT", .arguments = &.{ "SETINFO", "LIB-NAME", "test-client" } }, .prefix = "+OK\r\n" },
        .{ .frame = .{ .name = "CLIENT", .arguments = &.{"INFO"} }, .prefix = "=" },
        .{ .frame = .{ .name = "CLIENT", .arguments = &.{"LIST"} }, .prefix = "=" },
    };
    for (cases) |case| {
        try session.executeFrame(testing.allocator, case.frame);
        defer session.freeReply();
        try testing.expect(std.mem.startsWith(u8, session._pending, case.prefix));
        if (std.mem.eql(u8, case.prefix, "=")) {
            try testing.expect(std.mem.indexOf(u8, session._pending, "id=42 ") != null);
            try testing.expect(std.mem.indexOf(u8, session._pending, "db=2 ") != null);
            try testing.expect(std.mem.indexOf(u8, session._pending, "resp=3 lib-name=test-client ") != null);
        }
    }
    try testing.expectEqual(2, mock.last_set_db.?);
    try testing.expectEqual(2, session.clientState().dbIndex());
    try testing.expectEqual(protocol.Resp.Version.resp3, session.clientState().resp().version());
    var snapshots = try registry.snapshotLive(io, testing.allocator);
    defer snapshots.deinit();
    try testing.expectEqual(1, snapshots.items.len);
    const report = snapshots.items[0].report.values;
    try testing.expectEqual(cases.len, report.total_cmds);
    try testing.expectEqualStrings("client|list", report.last_command);
}

fn stageReply(self: *ClientSession, value: protocol.Reply) !void {
    if (self._pending.len != 0) return error.ReplyAlreadyPending;
    // Measure the same immutable result so staging needs one exact reservation.
    var scratch: [64]u8 = undefined;
    var counter = std.Io.Writer.Discarding.init(&scratch);
    const selected = self._state.resp();
    try selected.writeReply(&counter.writer, value);

    const length = counter.fullCount();

    // TODO: Define streaming or an explicit output-limit policy for valid large replies.
    // https://github.com/kgxlabs/kgcache/issues/292
    if (length > max_reply_bytes) return error.ReplyTooLarge;

    const size: usize = @intCast(length);
    try self.reserveBuffer(size);
    errdefer self.releaseBuffer(size);

    const bytes = try self._allocator.alloc(u8, size);
    errdefer self._allocator.free(bytes);
    var writer = std.Io.Writer.fixed(bytes);
    try selected.writeReply(&writer, value);

    if (writer.end != size) return error.ReplySizeMismatch;

    self._pending = bytes;
}

fn freeReply(self: *ClientSession) void {
    const size = self._pending.len;
    self._allocator.free(self._pending);
    self.releaseBuffer(size);
    self._pending = &.{};
    self._sent = 0;
}

fn reserveBuffer(self: *ClientSession, size: usize) error{BufferLimit}!void {
    const reservation = if (self._server_reservation) |*reservation| reservation else return;
    if (!reservation.tryReserveBuffer(size)) return error.BufferLimit;

    errdefer reservation.releaseBuffer(size) catch unreachable;

    if (!self._admission.?.tryReserveBuffer(size)) return error.BufferLimit;

    self._worker_buffer_charge += size;
}

fn releaseBuffer(self: *ClientSession, size: usize) void {
    const reservation = if (self._server_reservation) |*reservation| reservation else return;
    self._admission.?.releaseBuffer(size) catch |err| {
        self._lifecycle = .finished;
        self._admission.?.markFailed();
        self._logger.err("connection: failed to release worker buffer reservation", err, @errorReturnTrace());
        return;
    };
    self._worker_buffer_charge -= size;
    reservation.releaseBuffer(size) catch unreachable;
}

test "buffer release rejection stops the session and preserves remaining charges" {
    const testing = std.testing;
    var server = ServerBudget.init(testing.io, .{ .max_connections = 1, .max_buffer_bytes = 4 });
    var admission = try Admission.init(testing.io, testing.allocator, .{
        .queue_limit = 1,
        .connection_limit = 1,
        .unfinished_setup_limit = 1,
        .buffer_limit_bytes = 4,
        .initial_buffer_bytes = 4,
    });
    defer admission.deinit() catch unreachable;
    admission._reserved_buffer_bytes = 3;
    defer admission._reserved_buffer_bytes = 0;
    try testing.expect(admission.markRunning());
    var logger = logging.TestLogger.init();

    var session: ClientSession = undefined;
    session._server_reservation = server.reserveNewSession(4).reserved;
    defer session._server_reservation.?.release() catch unreachable;
    session._admission = &admission;
    session._worker_buffer_charge = 4;
    session._lifecycle = .running;
    session._logger = logger.logger();

    session.releaseBuffer(4);

    try testing.expectEqual(Lifecycle.finished, session._lifecycle);
    try testing.expectEqual(Admission.Lifecycle.failed, admission.lifecycle());
    try testing.expectEqual(3, admission.snapshot().reserved_buffer_bytes);
    try testing.expectEqual(4, session._worker_buffer_charge);
    try testing.expectEqual(4, session._server_reservation.?.buffer_bytes);
    try testing.expectEqual(4, server._buffer_bytes_used);
    const events = logger.recordedEvents();
    try testing.expectEqual(1, events.len);
    try testing.expectEqual(error.InvalidBufferRelease, events[0].source.?);
}

fn readSpace(self: *ClientSession) ![]u8 {
    const buffer = &self._buffer;
    // move the ready bytes to the front to give space for incoming data
    if (buffer.read_pos == buffer.write_pos or (buffer.write_pos == buffer.bytes.len and buffer.read_pos != 0)) {
        const tail = buffer.bytes[buffer.read_pos..buffer.write_pos];
        @memmove(buffer.bytes[0..tail.len], tail);
        buffer.write_pos = tail.len;
        buffer.read_pos = 0;
    }

    // grow buffer if we are already at the end
    if (buffer.write_pos == buffer.bytes.len) {
        const limit = request_decoder.network_limits.max_frame_bytes;
        if (buffer.bytes.len >= limit) return error.FrameTooLarge;

        const capacity = @min(@max(1, buffer.bytes.len * 2), limit);
        const growth = capacity - buffer.bytes.len;
        try self.reserveBuffer(growth);
        errdefer self.releaseBuffer(growth);

        if (self._allocator.remap(buffer.bytes, capacity)) |resized| {
            buffer.bytes = resized;
        } else {
            const previous = buffer.bytes;
            // Growth is already reserved. Also cover the old buffer until copying finishes.
            try self.reserveBuffer(previous.len);
            defer self.releaseBuffer(previous.len);

            const replacement = try self._allocator.alloc(u8, capacity);
            @memcpy(replacement[0..previous.len], previous);
            self._allocator.free(previous);
            buffer.bytes = replacement;
        }
    }

    return buffer.bytes[buffer.write_pos..];
}

pub fn stream(self: *const ClientSession) std.Io.net.Stream {
    return self._stream;
}

pub fn clientState(self: *ClientSession) *ClientState {
    return &self._state;
}

const InputBuffer = struct {
    bytes: []u8,
    read_pos: usize = 0,
    write_pos: usize = 0,

    fn init(allocator: std.mem.Allocator, size: usize) std.mem.Allocator.Error!InputBuffer {
        return .{ .bytes = try allocator.alloc(u8, initialBufferCapacity(size)) };
    }

    fn deinit(self: *InputBuffer, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
        self.* = undefined;
    }
};

const internal_error_message = "ERR something went wrong";

fn parseErrorResponse(err: request_decoder.DecodeError) []const u8 {
    return switch (err) {
        error.ExpectedArray, error.ExpectedBulkString => "ERR protocol error: invalid RESP type",
        error.EmptyArray, error.InvalidArrayLength => "ERR protocol error: malformed request",
        error.InvalidBulkLength, error.LengthOverflow => "ERR protocol error: malformed size",
        error.InvalidLineEnding, error.InvalidBulkTerminator => "ERR protocol error: malformed request",
        error.FrameTooLarge, error.TooManyElements, error.ArgumentTableTooLarge => "ERR protocol error: request limit exceeded",
        error.OutOfMemory => unreachable,
    };
}

fn initErrorResponse(err: commander.Error) ?[]const u8 {
    return switch (err) {
        error.UnknownCommand => "ERR unknown command",
        error.UnsupportedKeyword => "ERR unsupported command keyword",
        error.UnsupportedArgumentType => "ERR unsupported argument type",
        error.MalformedCommandRequest => "ERR malformed command request",
        error.WrongNumberArguments => "ERR wrong number of arguments",
        error.UnsupportedOption => "ERR unsupported option",
        else => null,
    };
}

fn executeErrorResponse(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.UnknownCommand => "ERR unknown command",
        error.UnsupportedKeyword => "ERR unsupported command keyword",
        error.UnsupportedArgumentType => "ERR unsupported argument type",
        error.MalformedCommandRequest => "ERR malformed command request",
        error.WrongNumberArguments => "ERR wrong number of arguments",
        error.DbIndexOutOfRange => "ERR DB index is out of range",
        error.UnsupportedOption => "ERR unsupported option",
        error.UnsupportedProtocolVersion => "NOPROTO unsupported protocol version",
        error.Syntax => "ERR syntax error",
        error.SaveAlreadyInProgress => "ERR save already in progress",
        error.RewriteAlreadyInProgress => "ERR rewrite already in progress",
        error.UnsupportedCondition => "ERR unsupported condition",
        error.JournalWriteBlocked => "ERR AOF write is blocked",
        error.AofDisabled => "ERR AOF is disabled",
        else => null,
    };
}
