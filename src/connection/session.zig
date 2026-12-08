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
    local_endpoint: ?std.Io.net.IpAddress = null,
};

pub fn init(config: InitConfig) !ClientSession {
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
    self._state.deinit();
    self._buffer.deinit(self._allocator);
    self.* = undefined;
}

// Nonblocking worker service. Preserve partial input/output and command order.
// The existing blocking serve method is not used by the fixed-worker scheduler.
pub fn process(self: *ClientSession, signals: ReadySignals, budget: ProcessingBudget) anyerror!ProcessingOutcome {
    const buffer = &self._buffer;
    const client_state = self.clientState();

    // TODO: implement algorithm from budget params
    const within_budget = true;
    // TODO: figure out how to inject this
    const stop_requested = false;

    while (within_budget) {
        if (stop_requested) return;

        if (buffer.read_pos == buffer.write_pos) {
            buffer.read_pos = 0;
            buffer.write_pos = 0;
        }
        buffer.assertValid();

        if (buffer.write_pos == buffer.bytes.len and buffer.read_pos > 0) {
            // The previous frame scopes have released all input borrowers.
            const pending_len = buffer.write_pos - buffer.read_pos;
            @memmove(buffer.bytes[0..pending_len], buffer.bytes[buffer.read_pos..buffer.write_pos]);
            buffer.read_pos = 0;
            buffer.write_pos = pending_len;
            buffer.assertValid();
        }

        var connection_writer: ConnectionWriter = .{
            .io = self._io,
            .descriptor = self._stream.socket.handle,
            .client_state = client_state,
        };

        if (buffer.write_pos == buffer.bytes.len) {
            buffer.grow(self._allocator) catch |err| {
                if (err == error.OutOfMemory) {
                    self._logger.err("connection: input buffer growth failed", err, @errorReturnTrace());
                    _ = writeResponse(self._logger, client_state.resp(), &connection_writer, .{ .error_reply = internal_error_message }, stop_requested);
                } else {
                    _ = writeResponse(self._logger, client_state.resp(), &connection_writer, .{ .error_reply = parseErrorResponse(err) }, stop_requested);
                }
                return;
            };
        }
    }
}

// TODO: re-implement for worker progress and backpressure
fn handleConnection(self: *ClientSession, stop_requested: *const std.atomic.Value(bool)) !void {
    const buffer = &self._buffer;
    const client_state = self.clientState();

    while (true) {
        if (stop_requested.load(.acquire)) return;

        if (buffer.read_pos == buffer.write_pos) {
            buffer.read_pos = 0;
            buffer.write_pos = 0;
        }
        buffer.assertValid();

        if (buffer.write_pos == buffer.bytes.len and buffer.read_pos > 0) {
            // The previous frame scopes have released all input borrowers.
            const pending_len = buffer.write_pos - buffer.read_pos;
            @memmove(buffer.bytes[0..pending_len], buffer.bytes[buffer.read_pos..buffer.write_pos]);
            buffer.read_pos = 0;
            buffer.write_pos = pending_len;
            buffer.assertValid();
        }

        var connection_writer: ConnectionWriter = .{
            .io = self._io,
            .descriptor = self._stream.socket.handle,
            .client_state = client_state,
        };

        if (buffer.write_pos == buffer.bytes.len) {
            buffer.grow(self._allocator) catch |err| {
                if (err == error.OutOfMemory) {
                    self._logger.err("connection: input buffer growth failed", err, @errorReturnTrace());
                    _ = writeResponse(self._logger, client_state.resp(), &connection_writer, .{ .error_reply = internal_error_message }, stop_requested);
                } else {
                    _ = writeResponse(self._logger, client_state.resp(), &connection_writer, .{ .error_reply = parseErrorResponse(err) }, stop_requested);
                }
                return;
            };
        }

        var data = [_][]u8{buffer.bytes[buffer.write_pos..]};
        const bytes_read = self._io.vtable.netRead(self._io.userdata, self._stream.socket.handle, &data) catch |err| {
            if (stop_requested.load(.acquire)) return;
            switch (err) {
                error.ConnectionResetByPeer => return,
                else => return err,
            }
        };

        if (bytes_read == 0) return;
        // record successfully read bytes
        client_state.recordRead(self._io, bytes_read);

        buffer.write_pos = std.math.add(usize, buffer.write_pos, bytes_read) catch return error.LengthOverflow;
        buffer.assertValid();

        pending: while (buffer.read_pos < buffer.write_pos) {
            if (stop_requested.load(.acquire)) return;

            const consumed = request: {
                var gpa: std.heap.DebugAllocator(.{}) = .init;
                defer _ = gpa.deinit();

                const allocator = gpa.allocator();
                const outcome = request_decoder.decode(
                    buffer.bytes[buffer.read_pos..buffer.write_pos],
                    allocator,
                    request_decoder.network_limits,
                ) catch |err| {
                    if (err == error.OutOfMemory) {
                        self._logger.err("connection: request parsing failed", err, @errorReturnTrace());
                        _ = writeResponse(
                            self._logger,
                            client_state.resp(),
                            &connection_writer,
                            .{ .error_reply = internal_error_message },
                            stop_requested,
                        );
                    } else {
                        _ = writeResponse(
                            self._logger,
                            client_state.resp(),
                            &connection_writer,
                            .{ .error_reply = parseErrorResponse(err) },
                            stop_requested,
                        );
                    }
                    return;
                };

                var decoded = switch (outcome) {
                    .complete => |complete| complete,
                    .incomplete => break :pending,
                };
                defer decoded.deinit(allocator);

                const successful = handleCompleteFrame(
                    self._io,
                    self._logger,
                    &connection_writer,
                    self._data_store,
                    client_state,
                    allocator,
                    decoded.frame,
                    stop_requested,
                );
                if (!successful) return;

                break :request decoded.consumed;
            };

            buffer.read_pos = std.math.add(usize, buffer.read_pos, consumed) catch return error.LengthOverflow;
            buffer.assertValid();
        }
    }
}

pub fn stream(self: *const ClientSession) std.Io.net.Stream {
    return self._stream;
}

pub fn serve(self: *ClientSession, stop_requested: *const std.atomic.Value(bool)) void {
    if (stop_requested.load(.acquire)) return;

    self.handleConnection(stop_requested) catch |err| {
        self._logger.err("connection: request handling failed", err, @errorReturnTrace());
    };
}

pub fn clientState(self: *ClientSession) *ClientState {
    return &self._state;
}

fn handleCompleteFrame(
    io: std.Io,
    logger: logging.Logger,
    writer: *ConnectionWriter,
    data_store: *store.Store,
    client_state: *ClientState,
    allocator: std.mem.Allocator,
    frame: protocol.CommandFrame,
    stop_requested: *const std.atomic.Value(bool),
) bool {
    const command = commander.init(allocator, frame) catch |err| {
        const message = initErrorResponse(err) orelse {
            logger.err("connection: command initialization failed", err, @errorReturnTrace());
            _ = writeResponse(logger, client_state.resp(), writer, .{ .error_reply = internal_error_message }, stop_requested);
            return false;
        };

        return writeResponse(logger, client_state.resp(), writer, .{ .error_reply = message }, stop_requested);
    };
    defer command.deinit();

    // record command count
    client_state.recordDispatch(command.canonical_name);

    var result = command.execute(io, data_store, client_state) catch |err| {
        if (executeErrorResponse(err)) |message| {
            return writeResponse(logger, client_state.resp(), writer, .{ .error_reply = message }, stop_requested);
        }

        logger.err("connection: command execution failed", err, @errorReturnTrace());
        _ = writeResponse(logger, client_state.resp(), writer, .{ .error_reply = internal_error_message }, stop_requested);

        return false;
    };
    defer result.deinit();

    return writeResponse(logger, client_state.resp(), writer, result.value, stop_requested);
}

const ConnectionWriter = struct {
    io: std.Io,
    descriptor: std.Io.net.Socket.Handle,
    client_state: *ClientState,
    interface: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },
    err: ?std.Io.net.Stream.Writer.Error = null,

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *ConnectionWriter = @alignCast(@fieldParentPtr("interface", writer));
        const count = self.io.vtable.netWrite(self.io.userdata, self.descriptor, writer.buffered(), data, splat) catch |err| {
            self.err = err;
            return error.WriteFailed;
        };

        self.client_state.recordWrite(self.io, count);

        return writer.consume(count);
    }
};

const InputBuffer = struct {
    bytes: []u8,
    read_pos: usize = 0,
    write_pos: usize = 0,

    fn init(allocator: std.mem.Allocator, capacity: usize) std.mem.Allocator.Error!InputBuffer {
        return .{ .bytes = try allocator.alloc(u8, @min(capacity, request_decoder.network_limits.max_frame_bytes)) };
    }

    fn grow(self: *InputBuffer, allocator: std.mem.Allocator) (std.mem.Allocator.Error || error{FrameTooLarge})!void {
        self.assertValid();
        const max_capacity = request_decoder.network_limits.max_frame_bytes;
        if (self.bytes.len >= max_capacity) return error.FrameTooLarge;

        const doubled = std.math.mul(usize, @max(self.bytes.len, 1), 2) catch max_capacity;
        const new_capacity = @min(doubled, max_capacity);
        self.bytes = try allocator.realloc(self.bytes, new_capacity);
        self.assertValid();
    }

    fn deinit(self: *InputBuffer, allocator: std.mem.Allocator) void {
        self.assertValid();
        allocator.free(self.bytes);
        self.* = undefined;
    }

    fn assertValid(self: *const InputBuffer) void {
        std.debug.assert(self.read_pos <= self.write_pos);
        std.debug.assert(self.write_pos <= self.bytes.len);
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

fn writeResponse(
    logger: logging.Logger,
    selected: protocol.Resp,
    writer: *ConnectionWriter,
    value: protocol.Reply,
    stop_requested: *const std.atomic.Value(bool),
) bool {
    selected.writeReply(&writer.interface, value) catch |err| {
        if (err == error.InvalidLineText or err == error.LengthOverflow) {
            logger.err("connection: response encoding failed", err, @errorReturnTrace());

            selected.writeReply(&writer.interface, .{ .error_reply = internal_error_message }) catch |write_err| {
                reportWriteFailure(logger, writer.err orelse write_err, @errorReturnTrace(), stop_requested);
                return false;
            };

            writer.interface.flush() catch |flush_err| {
                reportWriteFailure(logger, writer.err orelse flush_err, @errorReturnTrace(), stop_requested);
                return false;
            };

            return false;
        }

        reportWriteFailure(logger, writer.err orelse err, @errorReturnTrace(), stop_requested);

        return false;
    };

    writer.interface.flush() catch |err| {
        reportWriteFailure(logger, writer.err orelse err, @errorReturnTrace(), stop_requested);

        return false;
    };

    return true;
}

fn reportWriteFailure(
    logger: logging.Logger,
    source: anyerror,
    trace: logging.Logger.ErrorTrace,
    stop_requested: *const std.atomic.Value(bool),
) void {
    if (stop_requested.load(.acquire)) return;
    switch (source) {
        // The stream writer reports a socket broken pipe as SocketUnconnected.
        error.ConnectionResetByPeer, error.SocketUnconnected => return,
        else => logger.err("connection: response write failed", source, trace),
    }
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

test "handler creation failures preserve the previous session dispatch" {
    const session_tests = @import("session_tests.zig");
    try session_tests.checkHandlerCreationFailures(ConnectionWriter, handleCompleteFrame);
}
