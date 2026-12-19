const std = @import("std");
const protocol = @import("protocol.zig");
const Reply = protocol.Reply;
const commander = @import("commander.zig");
const Commander = commander.Commander;
const Definition = @import("commander/definition.zig").Definition;
const store = @import("store.zig");
const MockStore = @import("store/mock_store.zig");
const init = commander.init;

test "command handlers receive their client's state and connection identity" {
    const testing = std.testing;
    const IdentityCommand = struct {
        expected_state: *Commander.ClientState,

        fn execute(ptr: *anyopaque, _: std.Io, _: *store.Store, state: *Commander.ClientState) anyerror!Commander.Result {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            try testing.expect(state == self.expected_state);
            return Commander.Result.borrowed(.{ .integer = @intCast(try state.connectionId()) });
        }

        fn deinit(_: *anyopaque) void {}

        const vtable: Commander.VTable = .{ .execute = execute, .deinit = deinit };
    };
    const connection_testing = @import("connection/testing.zig");
    const ClientRegistry = @import("connection/client_registry.zig");
    var registry = ClientRegistry.init(testing.io, testing.allocator);
    defer registry.deinit();
    var mock = MockStore.init();
    var data_store = mock.store();

    for ([_]u64{ 1, 2 }) |id| {
        var state = connection_testing.initLiveClient(&registry, id);
        defer state.deinit();
        var implementation: IdentityCommand = .{ .expected_state = &state };
        const command: Commander = .{ .ptr = &implementation, .vtable = &IdentityCommand.vtable };
        defer command.deinit();
        var result = try command.execute(testing.io, &data_store, &state);
        defer result.deinit();
        try testing.expectEqual(@as(i64, @intCast(id)), result.value.integer);
        try testing.expectEqual(@as(u32, 0), state.dbIndex());
        try testing.expectEqual(protocol.Resp.Version.resp2, state.resp().version());
    }
    const detached = Commander.ClientState.init(.detached);
    try testing.expectError(error.MissingConnectionContext, detached.connectionId());
}

test "reject unknown command" {
    for ([_][]const u8{ "UNKNOWN", "AUTH", "" }) |name| {
        try std.testing.expectError(error.UnknownCommand, init(std.testing.allocator, .{ .name = name, .arguments = &.{} }));
    }
}

test "bound commands keep static canonical names after caller input and handlers are released" {
    const registry = @import("commander/registry.zig");
    for (registry.all()) |*root| {
        if (root.kind != .namespace) try expectBoundNameLifetime(root, root);
        for (root.subcommands) |*child| try expectBoundNameLifetime(root, child);
    }
}

fn expectBoundNameLifetime(root: *const Definition, selected: *const Definition) !void {
    const testing = std.testing;
    const registry = @import("commander/registry.zig");
    const is_child = selected != root;
    const name = try testing.allocator.dupe(u8, root.name);
    defer testing.allocator.free(name);
    for (name) |*byte| byte.* = std.ascii.toUpper(byte.*);
    const selector = try testing.allocator.dupe(u8, if (is_child) selected.name[root.name.len + 1 ..] else "");
    defer testing.allocator.free(selector);
    for (selector) |*byte| byte.* = std.ascii.toUpper(byte.*);
    const arguments = try testing.allocator.alloc([]const u8, selected.arity.minimum);
    defer testing.allocator.free(arguments);
    for (arguments) |*argument| argument.* = "value";
    if (arguments.len > 0) arguments[0] = if (is_child) selector else "key";
    const frame: protocol.CommandFrame = .{ .name = name, .arguments = arguments };
    try testing.expect(try registry.resolve(frame) == selected);

    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, init(failing.allocator(), frame));
    try testing.expectEqual(@as(usize, 0), failing.allocations);
    try testing.expectEqual(failing.allocations, failing.deallocations);
    try testing.expect(try registry.resolve(frame) == selected);

    const command = try init(testing.allocator, frame);
    const canonical_name = command.canonical_name;
    @memset(name, 'x');
    @memset(selector, 'x');
    command.deinit();
    try testing.expectEqualStrings(selected.name, canonical_name);
    try testing.expect(canonical_name.ptr == selected.name.ptr);
}

fn executeWithMockStore(keyword: []const u8, arguments: []const []const u8, mock_store: *MockStore) anyerror!Commander.Result {
    var data_store = mock_store.store();
    var client_state = Commander.ClientState.init(.detached);
    defer client_state.deinit();
    return executeWithStore(keyword, arguments, &data_store, &client_state);
}

fn executeWithStore(keyword: []const u8, arguments: []const []const u8, data_store: *store.Store, client_state: *Commander.ClientState) anyerror!Commander.Result {
    return executeWithAllocator(std.testing.allocator, keyword, arguments, data_store, client_state);
}

fn executeWithAllocator(allocator: std.mem.Allocator, keyword: []const u8, arguments: []const []const u8, data_store: *store.Store, client_state: *Commander.ClientState) anyerror!Commander.Result {
    const command = try init(allocator, .{ .name = keyword, .arguments = arguments });
    defer command.deinit();
    return command.execute(std.testing.io, data_store, client_state);
}

test "GET and SET GET replies survive replacement and output failures without leaking" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, replyLifetime, .{});
}

fn replyLifetime(allocator: std.mem.Allocator) !void {
    const testing = std.testing;
    const DefaultStorage = @import("storage/default_storage.zig");
    const PersistenceState = @import("persistence_state.zig");
    const persistence = @import("persistence.zig");
    var backend = DefaultStorage.init(testing.io, allocator);
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var kgc = try persistence.KgcPersistence.init(testing.io, allocator, &persistence_state, "reply-lifetime.kgc");
    var memory_store = store.MemoryStore.init(allocator, &.{backend.storage()}, kgc.snapshot(), null);
    var data_store = memory_store.store();
    defer data_store.deinit();
    var state = Commander.ClientState.init(.detached);
    defer state.deinit();

    var initial = try executeWithAllocator(allocator, "SET", &.{ "key", "\x00\r\n" }, &data_store, &state);
    defer initial.deinit();
    var get = try executeWithAllocator(allocator, "GET", &.{"key"}, &data_store, &state);
    defer get.deinit();
    var previous = try executeWithAllocator(allocator, "SET", &.{ "key", "second", "GET" }, &data_store, &state);
    defer previous.deinit();
    var replacement = try executeWithAllocator(allocator, "SET", &.{ "key", "third" }, &data_store, &state);
    defer replacement.deinit();

    for ([_]protocol.Resp{ protocol.Resp2.resp(), protocol.Resp3.resp() }) |selected| {
        for ([_]Reply{ get.value, previous.value }) |reply| {
            var small_buffer: [1]u8 = undefined;
            var failing_writer = std.Io.Writer.fixed(&small_buffer);
            try testing.expectError(error.WriteFailed, selected.writeReply(&failing_writer, reply));
            var buffer: [32]u8 = undefined;
            var writer = std.Io.Writer.fixed(&buffer);
            try selected.writeReply(&writer, reply);
            try writer.flush();
            try testing.expectEqualStrings("$3\r\n\x00\r\n\r\n", writer.buffered());
        }
    }
}

test "one owned verbatim Result survives output failures through flush" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, verbatimResultLifetime, .{});
}

fn verbatimResultLifetime(allocator: std.mem.Allocator) !void {
    const testing = std.testing;
    var source = [_]u8{ 'x', '\n' };
    var result = owned: {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer {
            arena.deinit();
            allocator.destroy(arena);
        }
        const text = try arena.allocator().dupe(u8, &source);
        break :owned Commander.Result.inArena(.{ .verbatim = text }, arena);
    };
    defer result.deinit();
    @memset(&source, 'z');
    try testing.expect(result.owned_arena != null);
    try testing.expectEqualStrings("x\n", result.value.verbatim);

    for ([_]protocol.Resp{ protocol.Resp2.resp(), protocol.Resp3.resp() }) |selected| {
        var small_buffer: [1]u8 = undefined;
        var failing_writer = std.Io.Writer.fixed(&small_buffer);
        try testing.expectError(error.WriteFailed, selected.writeReply(&failing_writer, result.value));

        var buffer: [32]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try selected.writeReply(&writer, result.value);
        try writer.flush();
        const expected = if (selected.version() == .resp2) "$2\r\nx\n\r\n" else "=6\r\ntxt:x\n\r\n";
        try testing.expectEqualStrings(expected, writer.buffered());
        try testing.expect(result.owned_arena != null);
        try testing.expectEqualStrings("x\n", result.value.verbatim);
    }
}

fn expectArray(value: Reply) ![]const Reply {
    return switch (value) {
        .array => |items| items,
        else => error.TestUnexpectedResult,
    };
}

fn expectBulk(value: Reply, expected: []const u8) !void {
    switch (value) {
        .blob_string => |text| try std.testing.expectEqualStrings(expected, text),
        else => return error.TestUnexpectedResult,
    }
}

fn expectBulkArray(value: Reply, expected: []const []const u8) !void {
    const items = try expectArray(value);
    try std.testing.expectEqual(expected.len, items.len);
    for (items, expected) |item, text| try expectBulk(item, text);
}

test "commands reject invalid argument counts" {
    const testing = std.testing;
    const arguments = [_][]const u8{
        "key",
        "extra",
    };
    const cases = .{
        .{ "BGREWRITEAOF", 1 },
        .{ "BGSAVE", 2 },
        .{ "DBSIZE", 1 },
        .{ "DEL", 0 },
        .{ "ECHO", 0 },
        .{ "ECHO", 2 },
        .{ "GET", 0 },
        .{ "GET", 2 },
        .{ "PING", 2 },
        .{ "SAVE", 1 },
        .{ "SELECT", 0 },
        .{ "SELECT", 2 },
        .{ "SET", 0 },
        .{ "SET", 1 },
    };

    inline for (cases) |case| {
        var mock_store = MockStore.init();
        try testing.expectError(error.WrongNumberArguments, executeWithMockStore(case[0], arguments[0..case[1]], &mock_store));
    }
}

test "invalid argument counts do not start persistence" {
    const testing = std.testing;
    const arguments = [_][]const u8{
        "one",
        "two",
    };
    const cases = .{
        .{ "BGREWRITEAOF", 1 },
        .{ "BGSAVE", 2 },
        .{ "SAVE", 1 },
    };

    inline for (cases) |case| {
        var mock_store = MockStore.init();
        try testing.expectError(error.WrongNumberArguments, executeWithMockStore(case[0], arguments[0..case[1]], &mock_store));
        try testing.expectEqual(@as(usize, 0), mock_store.save_calls);
        try testing.expectEqual(@as(usize, 0), mock_store.bgsave_calls);
        try testing.expectEqual(@as(usize, 0), mock_store.bgrewriteaof_calls);
    }
}

test "ping returns PONG or the supplied message" {
    const testing = std.testing;
    var mock_store = MockStore.init();

    var empty_result = try executeWithMockStore("PING", &.{}, &mock_store);
    defer empty_result.deinit();
    try testing.expectEqualStrings("PONG", empty_result.value.simple_string);

    var message_result = try executeWithMockStore("PING", &.{"hello"}, &mock_store);
    defer message_result.deinit();
    try testing.expectEqualStrings("hello", message_result.value.blob_string);
}

test "command names are case-insensitive" {
    const testing = std.testing;
    var mock_store = MockStore.init();

    var result = try executeWithMockStore("pInG", &.{}, &mock_store);
    defer result.deinit();

    try testing.expectEqualStrings("PONG", result.value.simple_string);
}

test "SET accepts lowercase and mixed-case options without changing key or value bytes" {
    const testing = std.testing;
    const cases = [_][]const []const u8{
        &.{"nx"},
        &.{"nX"},
        &.{"xx"},
        &.{"Xx"},
        &.{ "ex", "2" },
        &.{ "eX", "2" },
        &.{ "px", "1500" },
        &.{ "Px", "1500" },
        &.{ "exat", "2000000000" },
        &.{ "eXaT", "2000000000" },
        &.{ "pxat", "2000000000000" },
        &.{ "PxAt", "2000000000000" },
        &.{"keepttl"},
        &.{"KeepTtl"},
        &.{"get"},
        &.{"gEt"},
        &.{ "nX", "gEt", "pX", "1500" },
    };
    for (cases) |options| {
        var mock = MockStore.init();
        var arguments: [7][]const u8 = undefined;
        arguments[0] = "MiXeD\x00key";
        arguments[1] = "BiNaRy\xffvalue";
        @memcpy(arguments[2 .. options.len + 2], options);
        var result = try executeWithMockStore("SET", arguments[0 .. options.len + 2], &mock);
        defer result.deinit();

        try testing.expectEqual(@as(usize, 1), mock.set_calls);
        try testing.expectEqualStrings(arguments[0], mock.last_set_key.?);
        try testing.expectEqualStrings(arguments[1], mock.last_set_value.?);
        var returns_previous = false;
        for (options) |option| {
            if (std.ascii.eqlIgnoreCase(option, "GET")) returns_previous = true;
        }
        if (returns_previous) {
            try testing.expect(result.value.null_value == .bulk_string);
        } else {
            try testing.expectEqualStrings("OK", result.value.simple_string);
        }
    }
}

test "invalid SET options preserve existing values and expiration and do not create keys" {
    const testing = std.testing;
    const DefaultStorage = @import("storage/default_storage.zig");
    const PersistenceState = @import("persistence_state.zig");
    const persistence = @import("persistence.zig");
    const time = @import("time.zig");

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    const storage = backend.storage();
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var kgc = try persistence.KgcPersistence.init(testing.io, testing.allocator, &persistence_state, "set-options.kgc");
    var memory_store = store.MemoryStore.init(testing.allocator, &.{storage}, kgc.snapshot(), null);
    var data_store = memory_store.store();
    defer data_store.deinit();
    var client_state = Commander.ClientState.init(.detached);
    defer client_state.deinit();

    const original_expiry = time.nowMs(testing.io) + 60_000;
    const expiry_argument = try std.fmt.allocPrint(testing.allocator, "{d}", .{original_expiry});
    defer testing.allocator.free(expiry_argument);
    var initial_result = try executeWithStore("SET", &.{
        "key",  "original",
        "PXAT", expiry_argument,
    }, &data_store, &client_state);
    defer initial_result.deinit();
    try testing.expectEqualStrings("OK", initial_result.value.simple_string);

    const cases = [_]struct { options: []const []const u8, expected_error: Commander.Error }{
        .{ .options = &.{"UNKNOWN"}, .expected_error = error.Syntax },
        .{ .options = &.{"bad\x00\r\noption"}, .expected_error = error.Syntax },
        .{ .options = &.{ "NX", "NX" }, .expected_error = error.Syntax },
        .{ .options = &.{ "XX", "XX" }, .expected_error = error.Syntax },
        .{ .options = &.{ "NX", "XX" }, .expected_error = error.Syntax },
        .{ .options = &.{ "nx", "NX" }, .expected_error = error.Syntax },
        .{ .options = &.{ "nX", "xX" }, .expected_error = error.Syntax },
        .{ .options = &.{ "XX", "NX" }, .expected_error = error.Syntax },
        .{ .options = &.{ "GET", "GET" }, .expected_error = error.Syntax },
        .{ .options = &.{ "get", "gEt" }, .expected_error = error.Syntax },
        .{ .options = &.{ "EX", "60", "PX", "60000" }, .expected_error = error.Syntax },
        .{ .options = &.{ "EX", "60", "KEEPTTL" }, .expected_error = error.Syntax },
        .{ .options = &.{ "KEEPTTL", "EX", "60" }, .expected_error = error.Syntax },
        .{ .options = &.{ "KeepTtl", "eX", "60" }, .expected_error = error.Syntax },
        .{ .options = &.{ "KEEPTTL", "KEEPTTL" }, .expected_error = error.Syntax },
        .{ .options = &.{"EX"}, .expected_error = error.UnsupportedOption },
        .{ .options = &.{"PX"}, .expected_error = error.UnsupportedOption },
        .{ .options = &.{"EXAT"}, .expected_error = error.UnsupportedOption },
        .{ .options = &.{"PXAT"}, .expected_error = error.UnsupportedOption },
        .{ .options = &.{ "GET", "EX" }, .expected_error = error.UnsupportedOption },
        .{ .options = &.{ "EX", "0" }, .expected_error = error.UnsupportedOption },
        .{ .options = &.{ "PX", "-1" }, .expected_error = error.UnsupportedOption },
        .{ .options = &.{ "EXAT", "0" }, .expected_error = error.UnsupportedOption },
        .{ .options = &.{ "PXAT", "-1" }, .expected_error = error.UnsupportedOption },
        .{ .options = &.{ "EX", "" }, .expected_error = error.UnsupportedOption },
        .{ .options = &.{ "PX", "not-a-number" }, .expected_error = error.UnsupportedOption },
        .{ .options = &.{ "EX", "9223372036854775808" }, .expected_error = error.UnsupportedOption },
        .{ .options = &.{ "EX", "9223372036854775807" }, .expected_error = error.UnsupportedOption },
        .{ .options = &.{ "PX", "9223372036854775807" }, .expected_error = error.UnsupportedOption },
        .{ .options = &.{ "EXAT", "9223372036854775807" }, .expected_error = error.UnsupportedOption },
    };

    for (cases) |case| {
        for ([_][]const u8{ "key", "missing" }) |key| {
            const arguments = try testing.allocator.alloc([]const u8, case.options.len + 2);
            defer testing.allocator.free(arguments);
            arguments[0] = key;
            arguments[1] = "replacement";
            for (case.options, 2..) |option, index| arguments[index] = option;

            try testing.expectError(case.expected_error, executeWithStore("SET", arguments, &data_store, &client_state));

            var current_value = try data_store.get("key", 0) orelse return error.TestUnexpectedResult;
            defer current_value.deinit();
            try testing.expectEqualStrings("original", current_value.value.string);
            var missing_value = try data_store.get("missing", 0);
            defer if (missing_value) |*value| value.deinit();
            try testing.expect(missing_value == null);

            var tx = try storage.beginAll();
            defer tx.end();
            const expiration = try storage.getExpAt(&tx, "key") orelse return error.TestUnexpectedResult;
            try testing.expectEqual(original_expiry, expiration.expires_at);
            try testing.expect(try storage.getExpAt(&tx, "missing") == null);
        }
    }
}

test "COMMAND binds its bare handler and separate child factories" {
    const testing = std.testing;
    const registry = @import("commander/registry.zig");
    const Factory = @import("commander/definition.zig").Factory;
    const cases = [_]struct { arguments: []const []const u8, name: []const u8, factory: Factory }{
        .{ .arguments = &.{}, .name = "command", .factory = @import("commander/command/command.zig").init },
        .{ .arguments = &.{"cOuNt"}, .name = "command|count", .factory = @import("commander/command/command_count.zig").init },
        .{ .arguments = &.{"lIsT"}, .name = "command|list", .factory = @import("commander/command/command_list.zig").init },
        .{ .arguments = &.{"iNfO"}, .name = "command|info", .factory = @import("commander/command/command_info.zig").init },
        .{ .arguments = &.{ "gEtKeYs", "GET", "key" }, .name = "command|getkeys", .factory = @import("commander/command/command_getkeys.zig").init },
        .{ .arguments = &.{ "gEtKeYsAnDfLaGs", "GET", "key" }, .name = "command|getkeysandflags", .factory = @import("commander/command/command_getkeysandflags.zig").init },
    };
    try testing.expectEqual(@import("commander/definition.zig").Kind.group, registry.find("command").?.kind);
    var vtables: [cases.len]*const Commander.VTable = undefined;
    for (cases, 0..) |case, index| {
        const frame: protocol.CommandFrame = .{ .name = "cOmMaNd", .arguments = case.arguments };
        const selected = registry.findMetadata(case.name).?;
        try testing.expect(try registry.resolve(frame) == selected);
        try testing.expect(selected.factory.? == case.factory);

        var single = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
        {
            const command = try init(single.allocator(), frame);
            defer command.deinit();
            try testing.expectEqual(@as(usize, 1), single.allocations);
            try testing.expect(command.canonical_name.ptr == selected.name.ptr);
            try testing.expectEqualStrings(case.name, command.canonical_name);
            vtables[index] = command.vtable;
        }
        try testing.expectEqual(single.allocations, single.deallocations);
        for (vtables[0..index]) |previous| try testing.expect(previous != vtables[index]);
    }
}

test "COMMAND rejects unknown children and structural counts before allocating" {
    const testing = std.testing;
    const cases = [_]struct { arguments: []const []const u8, err: Commander.Error }{
        .{ .arguments = &.{"UNKNOWN"}, .err = error.UnsupportedOption },
        .{ .arguments = &.{ "UNKNOWN", "extra" }, .err = error.UnsupportedOption },
        .{ .arguments = &.{""}, .err = error.UnsupportedOption },
        .{ .arguments = &.{"DOCS"}, .err = error.UnsupportedOption },
        .{ .arguments = &.{"HELP"}, .err = error.UnsupportedOption },
        .{ .arguments = &.{"COUNT\x00"}, .err = error.UnsupportedOption },
        .{ .arguments = &.{ "cOuNt", "extra" }, .err = error.WrongNumberArguments },
        .{ .arguments = &.{"GETKEYS"}, .err = error.WrongNumberArguments },
        .{ .arguments = &.{"GETKEYSANDFLAGS"}, .err = error.WrongNumberArguments },
    };
    for (cases) |case| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
        try testing.expectError(case.err, init(failing.allocator(), .{ .name = "cOmMaNd", .arguments = case.arguments }));
        try testing.expectEqual(@as(usize, 0), failing.allocations);
    }
    try testing.expectError(error.UnknownCommand, init(testing.allocator, .{ .name = "command|count", .arguments = &.{} }));
}

test "COMMAND, COUNT, and LIST describe the available commands" {
    const testing = std.testing;
    var mock_store = MockStore.init();

    var all = try executeWithMockStore("COMMAND", &.{}, &mock_store);
    defer all.deinit();
    const details = try expectArray(all.value);
    try testing.expectEqual(@as(usize, 13), details.len);

    var count = try executeWithMockStore("COMMAND", &.{"cOuNt"}, &mock_store);
    defer count.deinit();
    try testing.expectEqual(@as(i64, @intCast(details.len)), count.value.integer);

    var info_all = try executeWithMockStore("COMMAND", &.{"INFO"}, &mock_store);
    defer info_all.deinit();
    try testing.expectEqual(details.len, (try expectArray(info_all.value)).len);

    var list = try executeWithMockStore("COMMAND", &.{"LIST"}, &mock_store);
    defer list.deinit();
    const names = try expectArray(list.value);
    try testing.expectEqual(details.len, names.len);

    var found_get = false;
    var found_command = false;
    for (details) |detail| {
        const fields = try expectArray(detail);
        try testing.expectEqual(@as(usize, 10), fields.len);
        if (std.mem.eql(u8, fields[0].blob_string, "get")) found_get = true;
    }
    for (names) |name| {
        if (std.mem.eql(u8, name.blob_string, "command")) found_command = true;
    }
    try testing.expect(found_get);
    try testing.expect(found_command);
}

test "COMMAND LIST filters names by pattern and ACL category" {
    const testing = std.testing;
    var mock_store = MockStore.init();

    var pattern = try executeWithMockStore("COMMAND", &.{
        "LIST",    "FILTERBY",
        "PATTERN", "g?t",
    }, &mock_store);
    defer pattern.deinit();
    try expectBulkArray(pattern.value, &.{"get"});

    var prefix = try executeWithMockStore("COMMAND", &.{
        "LIST",    "FILTERBY",
        "PATTERN", "g*",
    }, &mock_store);
    defer prefix.deinit();
    try expectBulkArray(prefix.value, &.{"get"});

    var no_match = try executeWithMockStore("COMMAND", &.{
        "LIST",    "FILTERBY",
        "PATTERN", "absent*",
    }, &mock_store);
    defer no_match.deinit();
    try testing.expectEqual(@as(usize, 0), (try expectArray(no_match.value)).len);

    var category = try executeWithMockStore("COMMAND", &.{
        "LIST",   "FILTERBY",
        "ACLCAT", "@READ",
    }, &mock_store);
    defer category.deinit();
    try expectBulkArray(category.value, &.{ "dbsize", "get" });

    var command_names = try executeWithMockStore("COMMAND", &.{ "LIST", "FILTERBY", "PATTERN", "command*" }, &mock_store);
    defer command_names.deinit();
    try expectBulkArray(command_names.value, &.{"command"});

    var child_names = try executeWithMockStore("COMMAND", &.{ "LIST", "FILTERBY", "PATTERN", "command|*" }, &mock_store);
    defer child_names.deinit();
    try expectBulkArray(child_names.value, &.{});
}

test "COMMAND INFO reports command metadata and unknown names" {
    const testing = std.testing;
    var mock_store = MockStore.init();

    var result = try executeWithMockStore("COMMAND", &.{
        "INFO",    "gEt",
        "missing", "DEL",
    }, &mock_store);
    defer result.deinit();

    const commands = try expectArray(result.value);
    try testing.expectEqual(@as(usize, 3), commands.len);
    const get = try expectArray(commands[0]);
    try testing.expectEqual(@as(usize, 10), get.len);
    try expectBulk(get[0], "get");
    try testing.expectEqual(@as(i64, 2), get[1].integer);
    try expectBulkArray(get[2], &.{ "readonly", "fast" });
    try testing.expectEqual(@as(i64, 1), get[3].integer);
    try testing.expectEqual(@as(i64, 1), get[4].integer);
    try testing.expectEqual(@as(i64, 1), get[5].integer);
    try expectBulkArray(get[6], &.{ "@read", "@string", "@fast" });
    const specs = try expectArray(get[8]);
    try testing.expectEqual(@as(usize, 1), specs.len);
    const key_spec = try expectArray(specs[0]);
    try testing.expectEqual(@as(usize, 6), key_spec.len);
    try expectBulk(key_spec[0], "flags");
    try expectBulkArray(key_spec[1], &.{ "RO", "access" });
    try expectBulk(key_spec[2], "begin_search");
    try expectBulk(key_spec[4], "find_keys");
    try testing.expect(commands[1] == .null_value and commands[1].null_value == .array);

    const del = try expectArray(commands[2]);
    try expectBulk(del[0], "del");
    try testing.expectEqual(@as(i64, -2), del[1].integer);
    try testing.expectEqual(@as(i64, -1), del[4].integer);

    var writer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer writer.deinit();
    try protocol.Resp2.resp().writeReply(&writer.writer, result.value);
    try testing.expect(std.mem.indexOf(u8, writer.written(), "*-1\r\n") != null);
}

test "COMMAND reports HELLO arity and connection metadata" {
    const testing = std.testing;
    var mock = MockStore.init();
    var result = try executeWithMockStore("COMMAND", &.{ "INFO", "hElLo" }, &mock);
    defer result.deinit();
    const commands = try expectArray(result.value);
    try testing.expectEqual(1, commands.len);
    const fields = try expectArray(commands[0]);
    try testing.expectEqual(10, fields.len);
    try expectBulk(fields[0], "hello");
    try testing.expectEqual(@as(i64, -1), fields[1].integer);
    try expectBulkArray(fields[2], &.{"fast"});
    for (fields[3..6]) |field| try testing.expectEqual(@as(i64, 0), field.integer);
    try expectBulkArray(fields[6], &.{ "@connection", "@fast" });
    for (fields[7..10]) |field| try testing.expectEqual(0, (try expectArray(field)).len);

    var list = try executeWithMockStore("COMMAND", &.{ "LIST", "FILTERBY", "ACLCAT", "connection" }, &mock);
    defer list.deinit();
    try expectBulkArray(list.value, &.{ "client", "command", "echo", "hello", "ping", "select" });
}

test "COMMAND reports CLIENT and supported subcommand metadata" {
    const testing = std.testing;
    var mock = MockStore.init();
    var result = try executeWithMockStore("COMMAND", &.{ "INFO", "cLiEnT" }, &mock);
    defer result.deinit();
    const commands = try expectArray(result.value);
    try testing.expectEqual(1, commands.len);
    const fields = try expectArray(commands[0]);
    try testing.expectEqual(10, fields.len);
    try expectBulk(fields[0], "client");
    try testing.expectEqual(@as(i64, -2), fields[1].integer);
    try expectBulkArray(fields[2], &.{});
    for (fields[3..6]) |field| try testing.expectEqual(@as(i64, 0), field.integer);
    try expectBulkArray(fields[6], &.{ "@connection", "@slow" });
    for (fields[7..9]) |field| try testing.expectEqual(0, (try expectArray(field)).len);
    const subcommands = try expectArray(fields[9]);
    try testing.expectEqual(3, subcommands.len);
    const info = try expectArray(subcommands[0]);
    try expectBulk(info[0], "client|info");
    try testing.expectEqual(@as(i64, 2), info[1].integer);
    try expectBulkArray(info[2], &.{"fast"});
    try expectBulkArray(info[6], &.{ "@connection", "@fast" });
    const setinfo = try expectArray(subcommands[1]);
    try expectBulk(setinfo[0], "client|setinfo");
    try testing.expectEqual(@as(i64, 4), setinfo[1].integer);
    try expectBulkArray(setinfo[2], &.{});
    try expectBulkArray(setinfo[6], &.{ "@connection", "@slow" });
    const list = try expectArray(subcommands[2]);
    try expectBulk(list[0], "client|list");
    try testing.expectEqual(@as(i64, 2), list[1].integer);
    try expectBulkArray(list[2], &.{"admin"});
    try expectBulkArray(list[6], &.{ "@admin", "@connection", "@slow", "@dangerous" });
    for (subcommands) |subcommand| {
        const child = try expectArray(subcommand);
        for (child[3..6]) |field| try testing.expectEqual(@as(i64, 0), field.integer);
        for (child[7..10]) |field| try testing.expectEqual(0, (try expectArray(field)).len);
    }
    var direct = try executeWithMockStore("COMMAND", &.{ "INFO", "cLiEnT|sEtInFo", "cLiEnT|lIsT", "client|missing" }, &mock);
    defer direct.deinit();
    const direct_commands = try expectArray(direct.value);
    try expectBulk((try expectArray(direct_commands[0]))[0], "client|setinfo");
    try expectBulk((try expectArray(direct_commands[1]))[0], "client|list");
    try testing.expect(direct_commands[2] == .null_value);
}

test "COMMAND metadata includes its children in root replies and full-name lookup" {
    const testing = std.testing;
    const names = [_][]const u8{ "command|count", "command|list", "command|info", "command|getkeys", "command|getkeysandflags" };
    const arities = [_]i64{ 2, -2, -2, -3, -3 };
    var mock = MockStore.init();
    const requests = [_][]const []const u8{ &.{}, &.{"INFO"}, &.{ "INFO", "cOmMaNd" } };
    for (requests) |arguments| {
        var result = try executeWithMockStore("COMMAND", arguments, &mock);
        defer result.deinit();
        const roots = try expectArray(result.value);
        try testing.expectEqual(@as(usize, if (arguments.len == 2) 1 else 13), roots.len);
        const fields = try expectArray(roots[if (arguments.len == 2) 0 else 3]);
        try testing.expectEqual(@as(usize, 10), fields.len);
        try expectBulk(fields[0], "command");
        try testing.expectEqual(@as(i64, -1), fields[1].integer);
        try expectBulkArray(fields[2], &.{"fast"});
        try expectBulkArray(fields[6], &.{ "@connection", "@fast" });
        const children = try expectArray(fields[9]);
        try testing.expectEqual(names.len, children.len);
        for (children, names, arities) |child, name, arity| {
            try expectCommandChildMetadata(child, name, arity);
        }
    }

    var direct = try executeWithMockStore("cOmMaNd", &.{
        "iNfO", "cOmMaNd|cOuNt", "command|list", "command|info", "command|getkeys", "command|getkeysandflags", "command|missing",
    }, &mock);
    defer direct.deinit();
    const children = try expectArray(direct.value);
    try testing.expectEqual(names.len + 1, children.len);
    for (children[0..names.len], names, arities) |child, name, arity| {
        try expectCommandChildMetadata(child, name, arity);
    }
    try testing.expect(children[names.len] == .null_value and children[names.len].null_value == .array);
}

fn expectCommandChildMetadata(value: Reply, name: []const u8, arity: i64) !void {
    const testing = std.testing;
    const fields = try expectArray(value);
    try testing.expectEqual(@as(usize, 10), fields.len);
    try expectBulk(fields[0], name);
    try testing.expectEqual(arity, fields[1].integer);
    try expectBulkArray(fields[2], &.{"fast"});
    for (fields[3..6]) |field| try testing.expectEqual(@as(i64, 0), field.integer);
    try expectBulkArray(fields[6], &.{ "@connection", "@fast" });
    for (fields[7..10]) |field| try testing.expectEqual(@as(usize, 0), (try expectArray(field)).len);
}

test "COMMAND reply allocation failures clean up every handler and arena" {
    const cases = [_][]const []const u8{
        &.{},
        &.{"COUNT"},
        &.{"LIST"},
        &.{ "LIST", "FILTERBY", "PATTERN", "g*" },
        &.{ "LIST", "FILTERBY", "ACLCAT", "@read" },
        &.{"INFO"},
        &.{ "INFO", "command", "command|count", "get", "missing" },
        &.{ "GETKEYS", "DEL", "first", "second" },
        &.{ "GETKEYSANDFLAGS", "SET", "key", "value", "GET" },
        &.{ "GETKEYSANDFLAGS", "GET", "key" },
        &.{ "GETKEYSANDFLAGS", "DEL", "first", "second" },
    };
    for (cases) |arguments| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, commandReplyLifetime, .{arguments});
    }
}

fn commandReplyLifetime(allocator: std.mem.Allocator, arguments: []const []const u8) !void {
    const testing = std.testing;
    var mock = MockStore.init();
    var data_store = mock.store();
    var state = Commander.ClientState.init(.detached);
    defer state.deinit();
    var result = result: {
        const command = try init(allocator, .{ .name = "COMMAND", .arguments = arguments });
        defer command.deinit();
        break :result try command.execute(testing.io, &data_store, &state);
    };
    defer result.deinit();
    for ([_]protocol.Resp{ protocol.Resp2.resp(), protocol.Resp3.resp() }) |selected| {
        var buffer: [1]u8 = undefined;
        var failing_writer = std.Io.Writer.fixed(&buffer);
        try testing.expectError(error.WriteFailed, selected.writeReply(&failing_writer, result.value));
        var writer: std.Io.Writer.Allocating = .init(testing.allocator);
        defer writer.deinit();
        try selected.writeReply(&writer.writer, result.value);
        try writer.writer.flush();
        try testing.expect(writer.written().len > 1);
    }
}

test "COMMAND GETKEYS extracts keys without changing them" {
    var mock_store = MockStore.init();

    var get = try executeWithMockStore("COMMAND", &.{
        "GETKEYS", "gEt", "one",
    }, &mock_store);
    defer get.deinit();
    try expectBulkArray(get.value, &.{"one"});

    var set = try executeWithMockStore("COMMAND", &.{
        "GETKEYS", "SET",
        "two",     "value",
        "GET",
    }, &mock_store);
    defer set.deinit();
    try expectBulkArray(set.value, &.{"two"});

    var del = try executeWithMockStore("COMMAND", &.{
        "GETKEYS", "DEL",
        "first",   "second",
        "third",
    }, &mock_store);
    defer del.deinit();
    try expectBulkArray(del.value, &.{ "first", "second", "third" });

    try std.testing.expectEqual(@as(usize, 0), mock_store.get_calls);
    try std.testing.expectEqual(@as(usize, 0), mock_store.set_calls);
    try std.testing.expectEqual(@as(usize, 0), mock_store.remove_calls);
}

test "COMMAND GETKEYSANDFLAGS reports access for each key" {
    var mock_store = MockStore.init();

    var get = try executeWithMockStore("COMMAND", &.{
        "GETKEYSANDFLAGS", "GET", "one",
    }, &mock_store);
    defer get.deinit();
    const get_keys = try expectArray(get.value);
    try std.testing.expectEqual(@as(usize, 1), get_keys.len);
    const get_pair = try expectArray(get_keys[0]);
    try std.testing.expectEqual(@as(usize, 2), get_pair.len);
    try expectBulk(get_pair[0], "one");
    try expectBulkArray(get_pair[1], &.{ "RO", "access" });

    var set = try executeWithMockStore("COMMAND", &.{
        "GETKEYSANDFLAGS", "SET",
        "two",             "value",
    }, &mock_store);
    defer set.deinit();
    const set_pair = try expectArray((try expectArray(set.value))[0]);
    try expectBulkArray(set_pair[1], &.{ "OW", "update" });

    var set_get = try executeWithMockStore("COMMAND", &.{
        "GETKEYSANDFLAGS", "SET",
        "two",             "value",
        "GET",
    }, &mock_store);
    defer set_get.deinit();
    const set_get_pair = try expectArray((try expectArray(set_get.value))[0]);
    try expectBulkArray(set_get_pair[1], &.{ "RW", "access", "update" });

    var value_get = try executeWithMockStore("COMMAND", &.{
        "GETKEYSANDFLAGS", "sEt", "value-key", "GET",
    }, &mock_store);
    defer value_get.deinit();
    const value_get_pair = try expectArray((try expectArray(value_get.value))[0]);
    try expectBulk(value_get_pair[0], "value-key");
    try expectBulkArray(value_get_pair[1], &.{ "OW", "update" });

    var del = try executeWithMockStore("COMMAND", &.{
        "GETKEYSANDFLAGS", "DEL",
        "first",           "second",
    }, &mock_store);
    defer del.deinit();
    const del_keys = try expectArray(del.value);
    try std.testing.expectEqual(@as(usize, 2), del_keys.len);
    for (del_keys, [_][]const u8{ "first", "second" }) |entry, key| {
        const pair = try expectArray(entry);
        try expectBulk(pair[0], key);
        try expectBulkArray(pair[1], &.{ "RM", "delete" });
    }
}

test "COMMAND key helpers resolve CLIENT children before checking for keys" {
    const testing = std.testing;
    const cases = [_]struct { target: []const []const u8, err: anyerror }{
        .{ .target = &.{"CLIENT"}, .err = error.WrongNumberArguments },
        .{ .target = &.{ "CLIENT", "UNKNOWN" }, .err = error.UnsupportedOption },
        .{ .target = &.{ "CLIENT", "UNKNOWN", "extra" }, .err = error.UnsupportedOption },
        .{ .target = &.{ "CLIENT", "" }, .err = error.UnsupportedOption },
        .{ .target = &.{ "CLIENT", "INFO", "extra" }, .err = error.WrongNumberArguments },
        .{ .target = &.{ "CLIENT", "LIST", "extra" }, .err = error.WrongNumberArguments },
        .{ .target = &.{ "CLIENT", "SETINFO" }, .err = error.WrongNumberArguments },
        .{ .target = &.{ "CLIENT", "SETINFO", "LIB-NAME" }, .err = error.WrongNumberArguments },
        .{ .target = &.{ "cLiEnT", "iNfO" }, .err = error.Syntax },
        .{ .target = &.{ "CLIENT", "LIST" }, .err = error.Syntax },
        .{ .target = &.{ "CLIENT", "sEtInFo", "LIB-NAME", "value" }, .err = error.Syntax },
        .{ .target = &.{ "CLIENT", "SETINFO", "UNKNOWN", "value" }, .err = error.Syntax },
        .{ .target = &.{"client|info"}, .err = error.UnknownCommand },
        .{ .target = &.{"UNKNOWN"}, .err = error.UnknownCommand },
    };
    var mock = MockStore.init();
    for ([_][]const u8{ "GETKEYS", "GETKEYSANDFLAGS" }) |helper| {
        for (cases) |case| {
            var arguments: [5][]const u8 = undefined;
            arguments[0] = helper;
            @memcpy(arguments[1..][0..case.target.len], case.target);
            try testing.expectError(case.err, executeWithMockStore("COMMAND", arguments[0 .. case.target.len + 1], &mock));
        }
    }
}

test "COMMAND key helpers resolve COMMAND targets without executing their handlers" {
    const testing = std.testing;
    const cases = [_]struct { target: []const []const u8, err: Commander.Error }{
        .{ .target = &.{"COMMAND"}, .err = error.Syntax },
        .{ .target = &.{ "COMMAND", "cOuNt" }, .err = error.Syntax },
        .{ .target = &.{ "COMMAND", "COUNT", "extra" }, .err = error.WrongNumberArguments },
        .{ .target = &.{ "COMMAND", "LIST", "bad" }, .err = error.Syntax },
        .{ .target = &.{ "COMMAND", "INFO" }, .err = error.Syntax },
        .{ .target = &.{ "COMMAND", "GETKEYS" }, .err = error.WrongNumberArguments },
        .{ .target = &.{ "COMMAND", "GETKEYSANDFLAGS" }, .err = error.WrongNumberArguments },
        .{ .target = &.{ "COMMAND", "GETKEYS", "GET" }, .err = error.Syntax },
        .{ .target = &.{ "COMMAND", "GETKEYSANDFLAGS", "MISSING" }, .err = error.Syntax },
        .{ .target = &.{ "COMMAND", "UNKNOWN" }, .err = error.UnsupportedOption },
        .{ .target = &.{"command|count"}, .err = error.UnknownCommand },
    };
    var mock = MockStore.init();
    for ([_][]const u8{ "GETKEYS", "GETKEYSANDFLAGS" }) |helper| {
        for (cases) |case| {
            var arguments: [5][]const u8 = undefined;
            arguments[0] = helper;
            @memcpy(arguments[1..][0..case.target.len], case.target);
            try testing.expectError(case.err, executeWithMockStore("COMMAND", arguments[0 .. case.target.len + 1], &mock));
        }
    }
}

test "COMMAND key lookup does not allocate target handlers or run their factories" {
    const testing = std.testing;
    var mock = MockStore.init();
    var data_store = mock.store();
    var state = Commander.ClientState.init(.detached);
    defer state.deinit();
    const targets = [_][]const []const u8{ &.{ "CLIENT", "INFO" }, &.{ "COMMAND", "COUNT" }, &.{ "COMMAND", "LIST", "bad" } };
    for ([_][]const u8{ "GETKEYS", "GETKEYSANDFLAGS" }) |helper| {
        for (targets) |target| {
            var arguments: [4][]const u8 = undefined;
            arguments[0] = helper;
            @memcpy(arguments[1..][0..target.len], target);
            var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 2 });
            try testing.expectError(error.Syntax, executeWithAllocator(failing.allocator(), "COMMAND", arguments[0 .. target.len + 1], &data_store, &state));
            try testing.expectEqual(@as(usize, 2), failing.allocations);
            try testing.expectEqual(failing.allocations, failing.deallocations);
        }
    }
}

test "COMMAND rejects invalid forms" {
    const testing = std.testing;
    var mock_store = MockStore.init();

    try testing.expectError(
        error.UnsupportedOption,
        executeWithMockStore("COMMAND", &.{"UNKNOWN"}, &mock_store),
    );
    try testing.expectError(error.WrongNumberArguments, executeWithMockStore("COMMAND", &.{
        "COUNT", "extra",
    }, &mock_store));
    try testing.expectError(error.WrongNumberArguments, executeWithMockStore("COMMAND", &.{
        "LIST", "FILTERBY",
    }, &mock_store));
    try testing.expectError(error.WrongNumberArguments, executeWithMockStore("COMMAND", &.{ "LIST", "FILTERBY", "PATTERN" }, &mock_store));
    try testing.expectError(error.WrongNumberArguments, executeWithMockStore("COMMAND", &.{ "LIST", "FILTERBY", "PATTERN", "*", "extra" }, &mock_store));
    try testing.expectError(error.Syntax, executeWithMockStore("COMMAND", &.{ "LIST", "bad", "PATTERN", "*" }, &mock_store));
    try testing.expectError(error.Syntax, executeWithMockStore("COMMAND", &.{
        "LIST",   "FILTERBY",
        "ACLCAT", "@missing",
    }, &mock_store));
    try testing.expectError(error.UnsupportedOption, executeWithMockStore("COMMAND", &.{
        "LIST",   "FILTERBY",
        "MODULE", "module",
    }, &mock_store));
    try testing.expectError(error.WrongNumberArguments, executeWithMockStore("COMMAND", &.{
        "GETKEYS",
    }, &mock_store));
    try testing.expectError(error.UnknownCommand, executeWithMockStore("COMMAND", &.{
        "GETKEYS", "MISSING",
    }, &mock_store));
    try testing.expectError(error.WrongNumberArguments, executeWithMockStore("COMMAND", &.{
        "GETKEYS", "GET",
    }, &mock_store));
    try testing.expectError(error.Syntax, executeWithMockStore("COMMAND", &.{
        "GETKEYS", "PING",
    }, &mock_store));
}

test "supported command names keep their behavior" {
    const testing = std.testing;
    var mock_store = MockStore.init();

    mock_store.dbsize_result = 42;
    var dbsize_result = try executeWithMockStore("DBSIZE", &.{}, &mock_store);
    defer dbsize_result.deinit();
    try testing.expectEqual(@as(i64, 42), dbsize_result.value.integer);

    var del_result = try executeWithMockStore("DEL", &.{"key"}, &mock_store);
    defer del_result.deinit();
    try testing.expectEqual(@as(i64, 0), del_result.value.integer);

    var echo_result = try executeWithMockStore("ECHO", &.{"hello"}, &mock_store);
    defer echo_result.deinit();
    try testing.expectEqualStrings("hello", echo_result.value.blob_string);

    var get_result = try executeWithMockStore("GET", &.{"key"}, &mock_store);
    defer get_result.deinit();
    try testing.expect(get_result.value == .null_value and get_result.value.null_value == .bulk_string);

    var save_result = try executeWithMockStore("SAVE", &.{}, &mock_store);
    defer save_result.deinit();
    try testing.expectEqualStrings("OK", save_result.value.simple_string);

    var bgsave_result = try executeWithMockStore("BGSAVE", &.{}, &mock_store);
    defer bgsave_result.deinit();
    try testing.expectEqualStrings("Background saving started", bgsave_result.value.simple_string);

    mock_store.bgsave_result = .scheduled;
    var scheduled_bgsave_result = try executeWithMockStore("BGSAVE", &.{"sChEdUlE"}, &mock_store);
    defer scheduled_bgsave_result.deinit();
    try testing.expectEqualStrings("Background saving scheduled", scheduled_bgsave_result.value.simple_string);

    var rewrite_result = try executeWithMockStore("BGREWRITEAOF", &.{}, &mock_store);
    defer rewrite_result.deinit();
    try testing.expectEqualStrings("Background append only file rewriting started", rewrite_result.value.simple_string);

    var select_result = try executeWithMockStore("SELECT", &.{"0"}, &mock_store);
    defer select_result.deinit();
    try testing.expectEqualStrings("OK", select_result.value.simple_string);

    var set_result = try executeWithMockStore(
        "SET",
        &.{ "key", "value" },
        &mock_store,
    );
    defer set_result.deinit();
    try testing.expectEqualStrings("OK", set_result.value.simple_string);
}

test "BGSAVE rejects an invalid option before calling the store" {
    const testing = std.testing;
    var mock_store = MockStore.init();

    try testing.expectError(
        error.Syntax,
        executeWithMockStore("BGSAVE", &.{"NOW"}, &mock_store),
    );
    try testing.expectEqual(@as(usize, 0), mock_store.bgsave_calls);
}

test "BGREWRITEAOF reports a scheduled rewrite" {
    const testing = std.testing;
    var mock_store = MockStore.init();
    mock_store.bgrewriteaof_result = .scheduled;

    var result = try executeWithMockStore("BGREWRITEAOF", &.{}, &mock_store);
    defer result.deinit();

    try testing.expectEqualStrings("Background append only file rewriting scheduled", result.value.simple_string);
}
