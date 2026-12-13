const std = @import("std");
const testing = std.testing;
const Session = @import("session.zig");
const transport = @import("transport.zig");
const Admission = @import("admission.zig");
const ServerBudget = @import("server_budget.zig");
const ClientRegistry = @import("client_registry.zig");
const TestNetwork = @import("test_network.zig");
const logging = @import("../logger.zig");
const store = @import("../store.zig");

const budget: Session.ProcessingBudget = .{
    .max_commands = 8,
    .max_read_bytes = 4096,
    .max_write_bytes = 4096,
    .max_duration_ns = .fromMilliseconds(10),
};
const del = "*2\r\n$3\r\nDEL\r\n$1\r\nk\r\n";
const dbsize = "*1\r\n$6\r\nDBSIZE\r\n";
const read_only: Session.WatchOptions = .{ .read = true, .write = false };
const write_only: Session.WatchOptions = .{ .read = false, .write = true };

pub const Script = struct {
    reads: []const transport.ReadError![]const u8,
    writes: []const transport.WriteError!usize = &.{},
    read_step: usize = 0,
    offset: usize = 0,
    write_step: usize = 0,
    read_calls: usize = 0,
    write_calls: usize = 0,
    output: [128]u8 = undefined,
    sent: usize = 0,
    clock: ?*TestNetwork = null,
    stop_on_interrupt: ?*Admission = null,

    const vtable: transport.Interface.VTable = .{
        .read = read,
        .write = write,
        .sendOnce = sendOnce,
    };

    pub fn interface(self: *Script) transport.Interface {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn attempt(self: *Script) void {
        if (self.clock) |clock| clock.registration_time = clock.registration_time.?.addDuration(.fromNanoseconds(1));
    }

    fn read(ptr: ?*anyopaque, _: std.Io.net.Socket.Handle, destination: []u8) transport.ReadError!usize {
        const self: *Script = @ptrCast(@alignCast(ptr));
        std.debug.assert(destination.len > 0);
        self.attempt();
        self.read_calls += 1;
        if (self.read_step == self.reads.len) return error.WouldBlock;
        const bytes = self.reads[self.read_step] catch |err| {
            self.read_step += 1;
            if (err == error.Interrupted) {
                if (self.stop_on_interrupt) |admission| admission.requestStop();
            }
            return err;
        };
        const count = @min(destination.len, bytes.len - self.offset);
        @memcpy(destination[0..count], bytes[self.offset..][0..count]);
        self.offset += count;
        if (self.offset == bytes.len) {
            self.read_step += 1;
            self.offset = 0;
        }
        return count;
    }

    fn write(ptr: ?*anyopaque, _: std.Io.net.Socket.Handle, segments: []const []const u8, limit: usize) transport.WriteError!usize {
        const self: *Script = @ptrCast(@alignCast(ptr));
        self.attempt();
        self.write_calls += 1;
        std.debug.assert(segments.len == 1 and segments[0].len > 0 and limit > 0);
        var count = @min(segments[0].len, limit);
        if (self.write_step < self.writes.len) {
            const step = self.writes[self.write_step];
            self.write_step += 1;
            count = @min(count, try step);
        }
        @memcpy(self.output[self.sent..][0..count], segments[0][0..count]);
        self.sent += count;
        return count;
    }

    fn written(self: *const Script) []const u8 {
        return self.output[0..self.sent];
    }

    fn sendOnce(ptr: ?*anyopaque, fd: std.Io.net.Socket.Handle, bytes: []const u8) transport.WriteError!usize {
        if (bytes.len == 0) return error.InvalidArgument;
        return write(ptr, fd, &.{bytes}, bytes.len);
    }
};

const Fixture = struct {
    network: TestNetwork,
    server: ServerBudget,
    admission: Admission,
    registry: ClientRegistry,
    mock: store.MockStore,
    data_store: store.Store,
    client: Session,

    const Config = struct {
        input: usize = 64,
        server_limit: usize = 4096,
        worker_limit: usize = 4096,
        allocator: std.mem.Allocator = testing.allocator,
    };

    fn init(self: *Fixture, script: *Script, config: Config) !void {
        self.network = TestNetwork.init(testing.io, 0);
        self.network.registration_time = .zero;
        script.clock = &self.network;
        const io = self.network.io();
        self.server = ServerBudget.init(io, .{ .max_connections = 1, .max_buffer_bytes = config.server_limit });
        self.admission = try Admission.init(io, testing.allocator, .{
            .queue_limit = 1,
            .connection_limit = 1,
            .unfinished_setup_limit = 1,
            .buffer_limit_bytes = config.worker_limit,
            .initial_buffer_bytes = config.input,
        });
        errdefer self.admission.deinit() catch unreachable;
        try testing.expect(self.admission.markRunning());
        var reservation = self.server.reserveNewSession(config.input).reserved;
        errdefer reservation.release() catch unreachable;
        const stream = TestNetwork.stream(1);
        var pending: ?Admission.PendingSession = .{
            .id = 1,
            .stream = stream,
            .enqueued_at_ns = .zero,
            .server_reservation = reservation,
            .worker_buffer_charge = 0,
        };
        try self.admission.enqueue(&pending, .zero);
        const entry = self.admission.takeForSetup().?;
        defer self.admission.releaseSetupSlot() catch unreachable;
        errdefer self.admission.recordConnectionClosed(entry.worker_buffer_charge) catch unreachable;
        self.registry = ClientRegistry.init(io, testing.allocator);
        errdefer self.registry.deinit();
        self.mock = .{};
        self.data_store = self.mock.store();
        self.client = try Session.init(.{
            .io = io,
            .allocator = config.allocator,
            .store = &self.data_store,
            .id = 1,
            .logger = logging.NoopLogger.logger(),
            .stream = stream,
            .registry = &self.registry,
            .buffer_size = config.input,
            .local_endpoint = stream.socket.address,
            .transport = script.interface(),
        });
        self.client._server_reservation = entry.server_reservation;
        self.client._worker_buffer_charge = entry.worker_buffer_charge;
        self.client._admission = &self.admission;
    }

    fn expectCharge(self: *Fixture, bytes: usize) !void {
        try testing.expectEqual(bytes, self.client._worker_buffer_charge);
        try testing.expectEqual(bytes, self.admission.snapshot().reserved_buffer_bytes);
        try testing.expectEqual(bytes, self.client._server_reservation.?.buffer_bytes);
        try testing.expectEqual(bytes, self.server._buffer_bytes_used);
    }

    fn deinit(self: *Fixture) void {
        var reservation = self.client._server_reservation.?;
        const charge = self.client._worker_buffer_charge;
        self.client.deinit();
        self.registry.deinit();
        self.admission.recordConnectionClosed(charge) catch unreachable;
        self.admission.deinit() catch unreachable;
        reservation.release() catch unreachable;
        std.debug.assert(self.server._connections_used == 0 and self.server._buffer_bytes_used == 0);
    }
};

test "partial input, half-close, and write backpressure preserve command order" {
    var script: Script = .{
        .reads = &.{ del[0..5], error.WouldBlock, error.Interrupted, del[5..] ++ dbsize ++ "*1\r", "" },
        .writes = &.{ 2, error.WouldBlock, error.Interrupted, 1 },
    };
    var f: Fixture = undefined;
    try f.init(&script, .{ .input = 32 });
    defer f.deinit();
    try testing.expectEqual(read_only, (try f.client.process(.{ .readable = true }, budget)).waiting);
    try testing.expectEqual(0, f.mock.remove_calls);
    try testing.expectEqual(read_only, (try f.client.process(.{ .writable = true }, budget)).waiting);
    try testing.expectEqual(2, script.read_calls);

    try testing.expectEqual(write_only, (try f.client.process(.{ .read_closed = true }, budget)).waiting);
    try testing.expectEqualStrings(":0", script.written());
    try testing.expectEqual(1, f.mock.remove_calls);
    try testing.expectEqual(0, f.mock.dbsize_calls);
    try f.expectCharge(32 + ":0\r\n".len);
    const read_calls = script.read_calls;
    try testing.expectEqual(write_only, (try f.client.process(.{ .readable = true, .local_work = true }, budget)).waiting);
    try testing.expectEqual(read_calls, script.read_calls);
    try testing.expectEqual(2, script.write_calls);

    try testing.expect(try f.client.process(.{ .writable = true }, budget) == .closed);
    try testing.expectEqualStrings(":0\r\n:0\r\n", script.written());
    try testing.expectEqual(1, f.mock.remove_calls);
    try testing.expectEqual(1, f.mock.dbsize_calls);
    try testing.expectEqual(script.reads.len, script.read_step);
    try f.expectCharge(32);
}

test "command and byte budgets yield runnable until readiness is needed" {
    var script: Script = .{ .reads = &.{del ++ del ++ del} };
    var f: Fixture = undefined;
    try f.init(&script, .{ .input = 8 });
    defer f.deinit();
    var limits = budget;
    limits.max_read_bytes = 13;
    limits.max_write_bytes = 3;
    limits.max_commands = 1;
    var signals: Session.ReadySignals = .{ .readable = true };
    for (0..32) |_| {
        const sent = script.sent;
        const commands = f.mock.remove_calls;
        const report = &f.client._state._live_connection.?.report._values;
        const received = report.total_net_in;
        const outcome = try f.client.process(signals, limits);
        try testing.expect(report.total_net_in - received <= limits.max_read_bytes);
        try testing.expect(script.sent - sent <= limits.max_write_bytes);
        try testing.expect(f.mock.remove_calls - commands <= limits.max_commands);
        try testing.expectEqual(script.sent, report.total_net_out);
        try f.expectCharge(f.client._buffer.bytes.len + f.client._pending.len);
        switch (outcome) {
            .runnable => |next| signals = next,
            .waiting => |watch| {
                try testing.expectEqual(read_only, watch);
                break;
            },
            .closed => return error.UnexpectedClose,
        }
    } else return error.BusyLoop;
    try testing.expectEqual(3, f.mock.remove_calls);
    try testing.expectEqualStrings(":0\r\n:0\r\n:0\r\n", script.written());
    try testing.expect(f.client._buffer.bytes.len > 8);
}

test "interrupted reads and writes yield on duration and resume at the same cursor" {
    var script: Script = .{ .reads = &.{ error.Interrupted, dbsize, "" }, .writes = &.{ 1, error.Interrupted } };
    var f: Fixture = undefined;
    try f.init(&script, .{});
    defer f.deinit();
    var limits = budget;
    limits.max_duration_ns = .fromNanoseconds(1);
    var outcome = try f.client.process(.{ .readable = true }, limits);
    try testing.expect(outcome == .runnable);
    try testing.expectEqual(1, script.read_calls);
    for (0..8) |_| {
        if (outcome != .runnable) break;
        const calls = script.read_calls + script.write_calls;
        outcome = try f.client.process(outcome.runnable, limits);
        try testing.expect(script.read_calls + script.write_calls <= calls + 1);
    }
    try testing.expect(outcome == .closed);
    try testing.expectEqualStrings(":0\r\n", script.written());
    try testing.expectEqual(1, f.mock.dbsize_calls);
}

test "worker stop after interruption or blocked output closes without flushing" {
    for ([_]bool{ false, true }) |during_read| {
        var script: Script = .{
            .reads = if (during_read) &.{ error.Interrupted, del } else &.{del ++ dbsize},
            .writes = &.{ 1, error.WouldBlock },
        };
        var f: Fixture = undefined;
        try f.init(&script, .{});
        defer f.deinit();
        script.stop_on_interrupt = &f.admission;
        var outcome = try f.client.process(.{ .readable = true }, budget);
        if (!during_read) {
            try testing.expectEqual(write_only, outcome.waiting);
            f.admission.requestStop();
            outcome = try f.client.process(.{ .writable = true }, budget);
        }
        try testing.expect(outcome == .closed);
        try testing.expectEqual(@intFromBool(!during_read), f.mock.remove_calls);
        try testing.expectEqual(@intFromBool(!during_read), script.sent);
        try testing.expectEqual(0, f.mock.dbsize_calls);
    }
}

test "staging refuses server and worker limits without publishing or replaying a mutation" {
    for ([_]bool{ false, true }) |server_first| {
        var script: Script = .{ .reads = &.{del ++ dbsize} };
        var f: Fixture = undefined;
        try f.init(&script, .{ .input = 64, .server_limit = if (server_first) 67 else 4096, .worker_limit = if (server_first) 4096 else 67 });
        defer f.deinit();
        try testing.expectError(error.BufferLimit, f.client.process(.{ .readable = true }, budget));
        try testing.expect(try f.client.process(.{ .local_work = true }, budget) == .closed);
        try testing.expectEqual(1, f.mock.remove_calls);
        try testing.expectEqual(0, f.mock.dbsize_calls);
        try testing.expectEqual(0, script.write_calls);
        try f.expectCharge(64);
    }
}

test "staging allocation failure rolls back both charges after command execution" {
    var found_staging_failure = false;
    for (0..8) |fail_at| {
        var allocator = testing.FailingAllocator.init(testing.allocator, .{});
        var script: Script = .{ .reads = &.{del ++ dbsize} };
        var f: Fixture = undefined;
        try f.init(&script, .{ .allocator = allocator.allocator() });
        defer f.deinit();
        allocator.fail_index = allocator.alloc_index + fail_at;
        _ = f.client.process(.{ .readable = true }, budget) catch |err| {
            if (f.mock.remove_calls == 1 and script.sent == 0) {
                try testing.expectEqual(error.OutOfMemory, err);
                try f.expectCharge(64);
                try testing.expectEqual(0, f.client._pending.len);
                try testing.expect(try f.client.process(.{ .local_work = true }, budget) == .closed);
                try testing.expectEqual(1, f.mock.remove_calls);
                try testing.expectEqual(0, f.mock.dbsize_calls);
                found_staging_failure = true;
                break;
            }
        };
    }
    try testing.expect(found_staging_failure);
}

test "oversized owned reply closes without publishing bytes" {
    var script: Script = .{ .reads = &.{"*2\r\n$3\r\nGET\r\n$1\r\nk\r\n" ++ dbsize} };
    var f: Fixture = undefined;
    try f.init(&script, .{});
    defer f.deinit();
    const value = try testing.allocator.alloc(u8, Session.max_reply_bytes);
    @memset(value, 'a');
    f.mock.get_result = .{ .allocator = testing.allocator, .value = .{ .string = value } };
    try testing.expectError(error.ReplyTooLarge, f.client.process(.{ .readable = true }, budget));
    try testing.expectEqual(1, f.mock.get_calls);
    try testing.expectEqual(0, f.mock.dbsize_calls);
    try testing.expectEqual(0, script.write_calls);
    try f.expectCharge(64);
}

test "zero write and terminal transport failures stop before the next command" {
    for ([_]transport.WriteError!usize{ 0, error.WriteZero, error.NetworkDown, error.ConnectionResetByPeer }) |failure| {
        var script: Script = .{ .reads = &.{del ++ dbsize}, .writes = &.{ 1, failure } };
        var f: Fixture = undefined;
        try f.init(&script, .{});
        defer f.deinit();
        const outcome = f.client.process(.{ .readable = true }, budget);
        if (failure) |_| {
            try testing.expectError(error.WriteZero, outcome);
        } else |err| {
            if (err == error.ConnectionResetByPeer) {
                try testing.expect(try outcome == .closed);
            } else {
                try testing.expectError(err, outcome);
            }
        }
        try testing.expectEqual(1, script.sent);
        try testing.expectEqual(1, f.mock.remove_calls);
        try testing.expectEqual(0, f.mock.dbsize_calls);
    }
}

test "encoding failure discards a charged partial staging buffer" {
    const protocol = @import("../protocol.zig");
    const Encoder = struct {
        session: *Session,
        calls: usize = 0,
        staged_charge: usize = 0,

        fn writeInteger(ptr: *anyopaque, writer: *std.Io.Writer, _: i64) protocol.Resp.EncodeError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.calls += 1;
            try writer.writeAll(":0");
            if (self.calls == 2) {
                self.staged_charge = self.session._worker_buffer_charge;
                std.debug.assert(self.session._pending.len == 0);
                return error.InvalidLineText;
            }
            try writer.writeAll("\r\n");
        }
    };
    var script: Script = .{ .reads = &.{del ++ dbsize} };
    var f: Fixture = undefined;
    try f.init(&script, .{});
    defer f.deinit();
    var encoder: Encoder = .{ .session = &f.client };
    var vtable = protocol.Resp2.resp().vtable.*;
    vtable.writeInteger = Encoder.writeInteger;
    f.client.clientState().selectResp(.{ .ptr = &encoder, .vtable = &vtable });
    try testing.expectError(error.InvalidLineText, f.client.process(.{ .readable = true }, budget));
    try testing.expectEqual(68, encoder.staged_charge);
    try f.expectCharge(64);
    try testing.expect(try f.client.process(.{ .local_work = true }, budget) == .closed);
    try testing.expectEqual(1, f.mock.remove_calls);
    try testing.expectEqual(0, f.mock.dbsize_calls);
    try testing.expectEqual(0, script.write_calls);
}

test "copying a full input buffer reserves the overlap or drains a terminal error" {
    var allocator = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    var script: Script = .{
        .reads = &.{"*2\r\n$4\r\nECHO\r\n$40\r\n" ++ "a" ** 40 ++ "\r\n"},
        .writes = &.{ 2, error.WouldBlock },
    };
    var f: Fixture = undefined;
    try f.init(&script, .{ .input = 32, .worker_limit = 72, .allocator = allocator.allocator() });
    defer f.deinit();
    try testing.expectEqual(write_only, (try f.client.process(.{ .readable = true }, budget)).waiting);
    const response = "-ERR something went wrong\r\n";
    try f.expectCharge(32 + response.len);
    try testing.expect(try f.client.process(.{ .writable = true }, budget) == .closed);
    try testing.expectEqualStrings(response, script.written());
    try f.expectCharge(32);
}
