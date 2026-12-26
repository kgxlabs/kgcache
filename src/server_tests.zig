const std = @import("std");
const connection_testing = @import("connection/testing.zig");
const storage = @import("storage.zig");
const store = @import("store.zig");
const object = @import("object.zig");
const Request = @import("commander/request.zig");
const persistence = @import("persistence.zig");
const PersistenceState = @import("persistence_state.zig");
const Manifest = @import("persistence/manifest.zig");
const Config = @import("config.zig");
const time = @import("time.zig");
const logging = @import("logger.zig");
const Server = @import("server.zig");

const BlockingStore = struct {
    inner: store.Store,
    io: std.Io,
    command_entered: std.Io.Event = .unset,
    release_command: std.Io.Event = .unset,
    deinit_called: std.atomic.Value(bool) = .init(false),

    fn interface(self: *BlockingStore) store.Store {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = store.Store.VTable{
        .get = get,
        .set = set,
        .remove = remove,
        .dbsize = dbsize,
        .numDatabases = numDatabases,
        .save = save,
        .bgsave = bgsave,
        .bgrewriteaof = bgrewriteaof,
        .dispatchPendingBgsave = dispatchPendingBgsave,
        .dispatchPendingAofRewrite = dispatchPendingAofRewrite,
        .deinit = deinit,
    };

    fn get(ptr: *anyopaque, key: []const u8, db_index: u32) anyerror!?object.Owned {
        const self: *BlockingStore = @ptrCast(@alignCast(ptr));
        return self.inner.get(key, db_index);
    }

    fn set(ptr: *anyopaque, request: Request.SetRequest, db_index: u32) anyerror!store.Store.SetResult {
        const self: *BlockingStore = @ptrCast(@alignCast(ptr));
        return self.inner.set(request, db_index);
    }

    fn remove(ptr: *anyopaque, key: []const u8, db_index: u32) anyerror!store.Store.RemoveResult {
        const self: *BlockingStore = @ptrCast(@alignCast(ptr));
        return self.inner.remove(key, db_index);
    }

    fn dbsize(ptr: *anyopaque, db_index: u32) anyerror!u32 {
        const self: *BlockingStore = @ptrCast(@alignCast(ptr));
        self.command_entered.set(self.io);
        self.release_command.waitUncancelable(self.io);
        return self.inner.dbsize(db_index);
    }

    fn numDatabases(ptr: *anyopaque) u32 {
        const self: *BlockingStore = @ptrCast(@alignCast(ptr));
        return self.inner.numDatabases();
    }

    fn save(ptr: *anyopaque) anyerror!void {
        const self: *BlockingStore = @ptrCast(@alignCast(ptr));
        return self.inner.save();
    }

    fn bgsave(ptr: *anyopaque, origin: store.Store.TriggerOrigin) anyerror!PersistenceState.BackgroundStartOutcome {
        const self: *BlockingStore = @ptrCast(@alignCast(ptr));
        return self.inner.bgsave(origin);
    }

    fn bgrewriteaof(ptr: *anyopaque, origin: store.Store.TriggerOrigin) anyerror!PersistenceState.BackgroundStartOutcome {
        const self: *BlockingStore = @ptrCast(@alignCast(ptr));
        return self.inner.bgrewriteaof(origin);
    }

    fn dispatchPendingBgsave(ptr: *anyopaque) anyerror!bool {
        const self: *BlockingStore = @ptrCast(@alignCast(ptr));
        return self.inner.dispatchPendingBgsave();
    }

    fn dispatchPendingAofRewrite(ptr: *anyopaque) anyerror!bool {
        const self: *BlockingStore = @ptrCast(@alignCast(ptr));
        return self.inner.dispatchPendingAofRewrite();
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *BlockingStore = @ptrCast(@alignCast(ptr));
        self.deinit_called.store(true, .release);
        self.inner.deinit();
    }
};

test "create builds the full object graph and destroy leaks nothing" {
    const testing = std.testing;

    const server = try Server.create(testing.io, testing.allocator, Config.default(), logging.NoopLogger.logger(), .{});
    try server.destroy(.cleanup);
}

test "server applies the configured shard count to every database" {
    const testing = std.testing;
    const config: Config = .{ .num_databases = 2, .shards_per_db = 3 };
    const result = Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{});
    if (storage.ServerStorage == storage.DefaultStorage) {
        return testing.expectError(error.DefaultStorageRequiresOneShard, result);
    }

    const server = try result;
    defer server.destroy(.cleanup) catch unreachable;
    try testing.expectEqual(config.num_databases, server._data_storages.len);
    for (server._data_storages) |db| try testing.expectEqual(config.shards_per_db, db.shard_count);
}

test "snapshot and AOF persistence use relative and absolute dir" {
    const testing = std.testing;
    for ([_]bool{ false, true }) |absolute_dir| {
        for ([_]bool{ false, true }) |append_only| {
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            const relative_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer testing.allocator.free(relative_dir);
            var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const absolute_len = try tmp.dir.realPath(testing.io, &path_buffer);
            const config: Config = .{
                .dir = if (absolute_dir) path_buffer[0..absolute_len] else relative_dir,
                .dbfilename = if (absolute_dir) "custom.kgc" else "dump.kgc",
                .append_only = append_only,
                .append_dirname = "history",
                .append_filename = "journal.aof",
                .append_fsync = .always,
                .num_databases = 1,
            };

            {
                const server = try Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{});
                defer server.destroy(.cleanup) catch unreachable;
                _ = try server._store.set(.{
                    .key = "persistent",
                    .value = "snapshot-value",
                    .condition = null,
                    .expires_at = null,
                    .keepttl = false,
                    .response = null,
                }, 0);
                try server._store.save();
                if (append_only) {
                    _ = try server._store.set(.{
                        .key = "persistent",
                        .value = "aof-value",
                        .condition = null,
                        .expires_at = null,
                        .keepttl = false,
                        .response = null,
                    }, 0);
                }
            }

            try tmp.dir.access(testing.io, config.dbfilename, .{});
            if (append_only) {
                try tmp.dir.access(testing.io, "history/journal.aof.manifest", .{});
                try tmp.dir.access(testing.io, "history/journal.aof.1.incr", .{});
                try tmp.dir.writeFile(testing.io, .{
                    .sub_path = "history/journal.aof.99.base",
                    .data = "interrupted rewrite",
                });
            } else {
                try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "history", .{}));
            }

            const restarted = try Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{});
            defer restarted.destroy(.cleanup) catch unreachable;
            var loaded = try restarted._store.get("persistent", 0) orelse return error.TestUnexpectedResult;
            defer loaded.deinit();
            try testing.expectEqualStrings(if (append_only) "aof-value" else "snapshot-value", loaded.value.string);
            if (append_only) {
                try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "history/journal.aof.99.base", .{}));
            }
        }
    }
}

test "create rejects a missing persistence directory without creating it" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const missing_dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/missing", .{tmp.sub_path});
    defer testing.allocator.free(missing_dir);

    for ([_]bool{ false, true }) |append_only| {
        try testing.expectError(error.FileNotFound, Server.create(
            testing.io,
            testing.allocator,
            .{ .dir = missing_dir, .append_only = append_only },
            logging.NoopLogger.logger(),
            .{},
        ));
        try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "missing", .{}));
    }
}

test "startup requires new file access only for configured persistence writes" {
    const testing = std.testing;
    const Denied = struct {
        fn create(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, options: std.Io.Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
            std.debug.assert(options.exclusive);
            return error.AccessDenied;
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.dirCreateFile = Denied.create;
    const io: std.Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    const configs = [_]Config{
        .{ .append_only = true, .shutdown_save = false },
        .{ .shutdown_save = true },
        .{ .shutdown_save = false, .save_rules = &.{.{ .seconds = 60, .changes = 1 }} },
    };
    for (configs) |config| {
        try testing.expectError(error.AccessDenied, Server.create(io, testing.allocator, config, logging.NoopLogger.logger(), .{}));
    }
    const server = try Server.create(io, testing.allocator, .{ .shutdown_save = false }, logging.NoopLogger.logger(), .{});
    try server.destroy(.cleanup);
}

test "startup removes its exclusive directory probe without changing existing data" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "existing", .data = "preserved" });
    const server = try Server.create(testing.io, testing.allocator, .{ .dir = path }, logging.NoopLogger.logger(), .{});
    try server.destroy(.cleanup);
    var iterator = tmp.dir.iterate();
    const entry = (try iterator.next(testing.io)).?;
    try testing.expectEqualStrings("existing", entry.name);
    try testing.expectEqual(@as(?std.Io.Dir.Entry, null), try iterator.next(testing.io));
    const contents = try tmp.dir.readFileAlloc(testing.io, "existing", testing.allocator, .limited(100));
    defer testing.allocator.free(contents);
    try testing.expectEqualStrings("preserved", contents);
}

test "create validates persistence names supplied directly in Config" {
    const testing = std.testing;
    for ([_]Config{
        .{ .dir = "" },
        .{ .dbfilename = "../dump.kgc" },
        .{ .dbfilename = "dump.rdb" },
        .{ .append_dirname = "../aof" },
    }) |config| {
        try testing.expectError(error.InvalidValue, Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{}));
    }
}

test "server destroy keeps Store alive until a connection command finishes" {
    const testing = std.testing;
    const server = try Server.create(testing.io, testing.allocator, Config.default(), logging.NoopLogger.logger(), .{});
    var server_destroyed = false;
    defer if (!server_destroyed) server.destroy(.cleanup) catch unreachable;

    var blocking_store: BlockingStore = .{ .inner = server._store, .io = testing.io };
    server._store = blocking_store.interface();
    defer blocking_store.release_command.set(testing.io);

    try server._connection_manager.start(1);
    const worker = server._connection_manager._workers.items[0];
    const client = try connection_testing.connect(&server._connection_manager);
    defer client.close(testing.io);
    try connection_testing.send(client, "*1\r\n$6\r\nDBSIZE\r\n");
    try blocking_store.command_entered.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });

    const DestroyContext = struct {
        server: *Server,
        result: ?anyerror = null,

        fn run(self: *@This()) void {
            self.server.destroy(.cleanup) catch |err| {
                self.result = err;
            };
        }
    };
    var destroy_context: DestroyContext = .{ .server = server };
    const destroy_thread = try std.Thread.spawn(.{}, DestroyContext.run, .{&destroy_context});

    const deadline = std.Io.Clock.awake.now(testing.io).addDuration(.fromSeconds(3));
    var stop_observed = false;
    while (std.Io.Clock.awake.now(testing.io).nanoseconds < deadline.nanoseconds) {
        if (worker._admission.lifecycle() == .stopping) {
            stop_observed = true;
            break;
        }
        std.Io.sleep(testing.io, .fromMilliseconds(1), .awake) catch break;
    }
    const store_was_alive_during_command = !blocking_store.deinit_called.load(.acquire);
    blocking_store.release_command.set(testing.io);
    destroy_thread.join();
    server_destroyed = true;

    try testing.expect(stop_observed);
    try testing.expect(store_was_alive_during_command);
    try testing.expect(blocking_store.deinit_called.load(.acquire));
    try testing.expectEqual(null, destroy_context.result);
}

fn writeKgcSnapshotWithFooBar(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !void {
    var backend = storage.DefaultStorage.init(io, allocator);
    var backend_storage = backend.storage();
    defer backend_storage.deinit();

    var persistence_state = PersistenceState.init(io, .{ .mutual_exclusive = false });
    var kgc_backend = try persistence.KgcPersistence.init(io, allocator, &persistence_state, path);
    var tx = try backend_storage.beginAll();
    defer tx.end();
    _ = try backend_storage.put(&tx, "foo", .{ .string = "bar" }, .{ .expires_at = null });
    try kgc_backend.snapshot().save(&.{tx});
}

test "create with appendonly off builds no aof backend and creates no append directory" {
    const testing = std.testing;
    const cwd = std.Io.Dir.cwd();
    const dirname = "scratch-server-appendonly-off-no-dir";

    cwd.deleteTree(testing.io, dirname) catch {};
    defer cwd.deleteTree(testing.io, dirname) catch {};

    var config = Config.default();
    config.append_dirname = dirname;

    const server = try Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{});
    try testing.expect(server._aof == null);
    try server.destroy(.cleanup);

    try testing.expectError(error.FileNotFound, cwd.openDir(testing.io, dirname, .{}));
}

test "create with appendonly on opens the append directory and destroy leaves no leaks" {
    const testing = std.testing;
    const cwd = std.Io.Dir.cwd();
    const dirname = "scratch-server-appendonly-on-opens-dir";

    cwd.deleteTree(testing.io, dirname) catch {};
    defer cwd.deleteTree(testing.io, dirname) catch {};

    var config = Config.default();
    config.append_only = true;
    config.append_dirname = dirname;

    const server = try Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{});
    try testing.expect(server._aof != null);

    var dir = try cwd.openDir(testing.io, dirname, .{});
    dir.close(testing.io);

    try server.destroy(.cleanup);
}

test "destroy releases server state after AOF close failure" {
    const testing = std.testing;
    const cwd = std.Io.Dir.cwd();
    const dirname = "scratch-server-aof-close-failure";

    cwd.deleteTree(testing.io, dirname) catch {};
    defer cwd.deleteTree(testing.io, dirname) catch {};

    var config = Config.default();
    config.append_only = true;
    config.append_dirname = dirname;

    const server = try Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{});
    const aof = &server._aof.?;
    const file = aof._file orelse return error.TestUnexpectedResult;
    file.close(testing.io);
    aof._file = null;

    try testing.expectError(error.MissingLiveAofFile, server.destroy(.cleanup));
}

test "create with appendonly on does not load the kgc snapshot" {
    const testing = std.testing;
    const cwd = std.Io.Dir.cwd();
    const dirname = "scratch-server-appendonly-on-skips-kgc";
    const snapshot_path = "scratch-server-appendonly-on-skips-kgc.kgc";

    cwd.deleteTree(testing.io, dirname) catch {};
    defer cwd.deleteTree(testing.io, dirname) catch {};
    defer cwd.deleteFile(testing.io, snapshot_path) catch {};

    try writeKgcSnapshotWithFooBar(testing.io, testing.allocator, snapshot_path);

    var config = Config.default();
    config.append_only = true;
    config.append_dirname = dirname;
    config.dbfilename = snapshot_path;

    const server = try Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{});
    defer server.destroy(.cleanup) catch unreachable;

    const loaded = try server._store.get("foo", 0);
    try testing.expect(loaded == null);
}

test "create with appendonly off still loads the kgc snapshot" {
    const testing = std.testing;
    const cwd = std.Io.Dir.cwd();
    const snapshot_path = "scratch-server-appendonly-off-loads-kgc.kgc";

    defer cwd.deleteFile(testing.io, snapshot_path) catch {};

    try writeKgcSnapshotWithFooBar(testing.io, testing.allocator, snapshot_path);

    var config = Config.default();
    config.dbfilename = snapshot_path;

    const server = try Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{});
    defer server.destroy(.cleanup) catch unreachable;

    var loaded = try server._store.get("foo", 0) orelse return error.TestUnexpectedResult;
    defer loaded.deinit();
    switch (loaded.value) {
        .string => |str| try testing.expectEqualStrings("bar", str),
    }
}

fn writeReplayFixture(io: std.Io, dirname: []const u8, contents: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDir(io, dirname, .default_dir);
    var dir = try cwd.openDir(io, dirname, .{});
    defer dir.close(io);

    try dir.writeFile(io, .{
        .sub_path = "appendonly.aof.manifest",
        .data = "file appendonly.aof.1.incr seq 1 type i\n",
    });
    try dir.writeFile(io, .{
        .sub_path = "appendonly.aof.1.incr",
        .data = contents,
    });
}

test "replay does not append to the file it is replaying" {
    const testing = std.testing;
    const cwd = std.Io.Dir.cwd();
    const dirname = "scratch-server-aof-replay-no-append";
    const command = "*3\r\n$3\r\nSET\r\n$3\r\nkey\r\n$5\r\nvalue\r\n";

    cwd.deleteTree(testing.io, dirname) catch {};
    defer cwd.deleteTree(testing.io, dirname) catch {};
    try writeReplayFixture(testing.io, dirname, command);

    var config = Config.default();
    config.append_only = true;
    config.append_dirname = dirname;

    const server = try Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{});
    defer server.destroy(.cleanup) catch unreachable;

    var dir = try cwd.openDir(testing.io, dirname, .{});
    defer dir.close(testing.io);
    const file = try dir.openFile(testing.io, "appendonly.aof.1.incr", .{});
    defer file.close(testing.io);
    try testing.expectEqual(@as(u64, command.len), try file.length(testing.io));
}

test "replay leaves the dirty count at zero" {
    const testing = std.testing;
    const cwd = std.Io.Dir.cwd();
    const dirname = "scratch-server-aof-replay-clean";

    cwd.deleteTree(testing.io, dirname) catch {};
    defer cwd.deleteTree(testing.io, dirname) catch {};
    try writeReplayFixture(
        testing.io,
        dirname,
        "*3\r\n$3\r\nSET\r\n$3\r\nkey\r\n$5\r\nvalue\r\n",
    );

    var config = Config.default();
    config.append_only = true;
    config.append_dirname = dirname;

    const server = try Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{});
    defer server.destroy(.cleanup) catch unreachable;

    try testing.expectEqual(0, server._persistence_state.captureSnapshotChangeCount());
}

test "failed AOF replay frees loaded entries and leaves orphaned files untouched" {
    const testing = std.testing;
    const cwd = std.Io.Dir.cwd();
    const dirname = "scratch-server-aof-failed-replay-keeps-orphans";

    cwd.deleteTree(testing.io, dirname) catch {};
    defer cwd.deleteTree(testing.io, dirname) catch {};
    try writeReplayFixture(
        testing.io,
        dirname,
        "*3\r\n$3\r\nSET\r\n$3\r\nkey\r\n$5\r\nvalue\r\n" ++
            "*1\r\n$7\r\nUNKNOWN\r\n",
    );

    var dir = try cwd.openDir(testing.io, dirname, .{});
    defer dir.close(testing.io);
    try dir.writeFile(testing.io, .{
        .sub_path = "appendonly.aof.2.base",
        .data = "rewrite evidence",
    });

    var config = Config.default();
    config.append_only = true;
    config.append_dirname = dirname;

    try testing.expectError(
        error.UnknownCommand,
        Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{}),
    );
    try dir.access(testing.io, "appendonly.aof.2.base", .{});
}

test "malformed AOF headers and terminators fail startup without tail repair" {
    const testing = std.testing;
    const cwd = std.Io.Dir.cwd();
    const dirname = "scratch-server-aof-malformed-input";
    cwd.deleteTree(testing.io, dirname) catch {};
    defer cwd.deleteTree(testing.io, dirname) catch {};
    try writeReplayFixture(testing.io, dirname, "");

    var dir = try cwd.openDir(testing.io, dirname, .{});
    defer dir.close(testing.io);
    var config = Config.default();
    config.append_only = true;
    config.append_dirname = dirname;
    config.aof_load_truncated = true;

    const good = "*3\r\n$3\r\nSET\r\n$3\r\nkey\r\n$5\r\nvalue\r\n";
    const invalid = [_]struct { bytes: []const u8, err: anyerror }{
        .{ .bytes = "*x", .err = error.InvalidArrayLength },
        .{ .bytes = "*0\r\n", .err = error.EmptyArray },
        .{ .bytes = "*-1\r\n", .err = error.InvalidArrayLength },
        .{ .bytes = "*1\rX", .err = error.InvalidLineEnding },
        .{ .bytes = "*1\r\n$-", .err = error.InvalidBulkLength },
        .{ .bytes = "*1\r\n$x", .err = error.InvalidBulkLength },
        .{ .bytes = "*1\r\n$9223372036854775808", .err = error.LengthOverflow },
        .{ .bytes = "*1\r\n:", .err = error.ExpectedBulkString },
        .{ .bytes = "*1\r\n$1\r\nxX", .err = error.InvalidBulkTerminator },
    };
    for (invalid) |item| {
        for ([_][]const u8{ "", good }) |prefix| {
            for ([_][]const u8{ "", good }) |suffix| {
                var buffer: [256]u8 = undefined;
                const contents = try std.fmt.bufPrint(&buffer, "{s}{s}{s}", .{ prefix, item.bytes, suffix });
                try dir.writeFile(testing.io, .{ .sub_path = "appendonly.aof.1.incr", .data = contents });
                var logger = logging.TestLogger.init();

                try testing.expectError(item.err, Server.create(testing.io, testing.allocator, config, logger.logger(), .{}));
                const preserved = try dir.readFileAlloc(testing.io, "appendonly.aof.1.incr", testing.allocator, .unlimited);
                defer testing.allocator.free(preserved);
                try testing.expectEqualStrings(contents, preserved);
                for (logger.recordedEvents()) |event| {
                    try testing.expect(!std.mem.startsWith(u8, event.message(), "AOF recovery:"));
                }
            }
        }
    }
}

test "manifest without incrementals is repaired and server remains writable" {
    const testing = std.testing;
    const cwd = std.Io.Dir.cwd();
    const dirname = "scratch-server-aof-repair-no-incr";

    cwd.deleteTree(testing.io, dirname) catch {};
    defer cwd.deleteTree(testing.io, dirname) catch {};
    try cwd.createDir(testing.io, dirname, .default_dir);

    var dir = try cwd.openDir(testing.io, dirname, .{});
    defer dir.close(testing.io);
    try dir.writeFile(testing.io, .{
        .sub_path = "appendonly.aof.manifest",
        .data = "file appendonly.aof.2.base seq 2 type b\n",
    });
    try dir.writeFile(testing.io, .{
        .sub_path = "appendonly.aof.2.base",
        .data = "",
    });

    var config = Config.default();
    config.append_only = true;
    config.append_dirname = dirname;
    config.append_fsync = .always;

    const server = try Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{});
    defer server.destroy(.cleanup) catch unreachable;

    const repaired_manifest = try Manifest.read(
        testing.io,
        testing.allocator,
        dir,
        "appendonly.aof.manifest",
    ) orelse return error.TestUnexpectedResult;
    defer repaired_manifest.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), repaired_manifest.incrs.len);
    try testing.expectEqual(@as(u32, 3), repaired_manifest.incrs[0].seq);
    try testing.expectEqualStrings("appendonly.aof.3.incr", repaired_manifest.incrs[0].name);

    _ = try server._store.set(.{
        .key = "after-repair",
        .value = "writable",
        .condition = null,
        .expires_at = null,
        .keepttl = false,
        .response = null,
    }, 0);

    const live_file = try dir.openFile(testing.io, "appendonly.aof.3.incr", .{});
    defer live_file.close(testing.io);
    try testing.expect((try live_file.length(testing.io)) > 0);
}

test "writes survive a simulated restart" {
    const testing = std.testing;
    const cwd = std.Io.Dir.cwd();
    const dirname = "scratch-server-aof-restart";

    cwd.deleteTree(testing.io, dirname) catch {};
    defer cwd.deleteTree(testing.io, dirname) catch {};

    var config = Config.default();
    config.append_only = true;
    config.append_dirname = dirname;
    config.append_fsync = .always;

    const expires_at = time.nowMs(testing.io) + 60_000;
    {
        const first = try Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{});
        _ = try first._store.set(.{
            .key = "persistent",
            .value = "one",
            .condition = null,
            .expires_at = null,
            .keepttl = false,
            .response = null,
        }, 0);
        _ = try first._store.set(.{
            .key = "expiring",
            .value = "two",
            .condition = null,
            .expires_at = expires_at,
            .keepttl = false,
            .response = null,
        }, 1);
        try first.destroy(.cleanup);
    }

    const second = try Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{});
    defer second.destroy(.cleanup) catch unreachable;

    var persistent = try second._store.get("persistent", 0) orelse return error.TestUnexpectedResult;
    defer persistent.deinit();
    try testing.expectEqualStrings("one", persistent.value.string);
    var expiring = try second._store.get("expiring", 1) orelse return error.TestUnexpectedResult;
    defer expiring.deinit();
    try testing.expectEqualStrings("two", expiring.value.string);

    var tx = try second._data_storages[1].begin("expiring");
    defer tx.end();
    const expiration = try second._data_storages[1].getExp(&tx, "expiring") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(expires_at, expiration.expires_at);
}

test "servers keep separate hook contexts through run failure and destroy" {
    const testing = std.testing;
    const Context = struct {
        server: *Server = undefined,
        ready_count: usize = 0,
        drain_count: usize = 0,

        fn ready(ptr: *anyopaque, address: std.Io.net.IpAddress) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.ready_count += 1;
            try testing.expect(address.getPort() != 0);
            try testing.expectEqual(self.server._config.threads, self.server._connection_manager._workers.items.len);
            for (self.server._connection_manager._workers.items) |worker| {
                try testing.expectEqual(.running, worker._admission.lifecycle());
            }
            return error.TestReadyFailure;
        }

        fn draining(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.drain_count += 1;
        }
    };
    var first: Context = .{};
    var second: Context = .{};
    const config: Config = .{ .port = 0 };
    const a = try Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{
        .lifecycle_hooks = .{ .context = &first, .on_ready = Context.ready, .on_persistence_draining = Context.draining },
    });
    var a_live = true;
    defer if (a_live) a.destroy(.cleanup) catch unreachable;
    const b = try Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{
        .lifecycle_hooks = .{ .context = &second, .on_ready = Context.ready, .on_persistence_draining = Context.draining },
    });
    var b_live = true;
    defer if (b_live) b.destroy(.cleanup) catch unreachable;
    first.server = a;
    second.server = b;
    try testing.expectError(error.TestReadyFailure, a.run());
    try testing.expectEqual(@as(usize, 1), first.ready_count);
    try testing.expectEqual(@as(usize, 0), second.ready_count);
    a_live = false;
    try a.destroy(.cleanup);
    try testing.expectEqual(@as(usize, 1), first.drain_count);
    try testing.expectEqual(@as(usize, 0), second.drain_count);
    try testing.expectError(error.TestReadyFailure, b.run());
    b_live = false;
    try b.destroy(.cleanup);
    try testing.expectEqual(@as(usize, 1), second.ready_count);
    try testing.expectEqual(@as(usize, 1), second.drain_count);
    try testing.expectEqual(@as(usize, 1), first.ready_count);
    try testing.expectEqual(@as(usize, 1), first.drain_count);
}

test "worker startup failure rolls back the pool without announcing readiness" {
    const testing = std.testing;
    const ClientWorker = @import("connection/worker.zig");
    const Context = struct {
        ready_count: usize = 0,

        fn ready(ptr: *anyopaque, _: std.Io.net.IpAddress) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.ready_count += 1;
        }

        fn spawn(worker: *ClientWorker) std.Thread.SpawnError!std.Thread {
            if (worker.id() == 1) return error.ThreadQuotaExceeded;
            return std.Thread.spawn(.{}, ClientWorker.threadMain, .{worker});
        }
    };
    var context: Context = .{};
    var logger = logging.TestLogger.init();
    const server = try Server.create(testing.io, testing.allocator, .{ .port = 0, .threads = 2 }, logger.logger(), .{
        .lifecycle_hooks = .{ .context = &context, .on_ready = Context.ready },
    });
    defer server.destroy(.cleanup) catch unreachable;
    server._connection_manager._spawn_worker = Context.spawn;
    try testing.expectError(error.ThreadQuotaExceeded, server.run());
    try testing.expectEqual(0, context.ready_count);
    try testing.expectEqual(0, server._connection_manager._workers.items.len);
    try testing.expectEqual(0, server._connection_manager._worker_selector._workers.items.len);
    try testing.expect(server._cron_thread == null);
    for (logger.recordedEvents()) |event| {
        try testing.expect(!std.mem.startsWith(u8, event.message(), "server: started"));
    }
}

test "server without hooks binds, starts cron, and cleans up after accept failure" {
    const testing = std.testing;
    const Accept = struct {
        var active: *@This() = undefined;

        server: *Server,
        listener: ?std.Io.net.Socket = null,
        cron_started: bool = false,

        fn fail(_: ?*anyopaque, _: std.Io.net.Socket.Handle, _: std.Io.net.Server.AcceptOptions) std.Io.net.Server.AcceptError!std.Io.net.Socket {
            active.listener = active.server._listener.?.socket;
            active.cron_started = active.server._cron_thread != null;
            return error.ConnectionAborted;
        }
    };
    const server = try Server.create(testing.io, testing.allocator, .{ .port = 0 }, logging.NoopLogger.logger(), .{});
    defer server.destroy(.cleanup) catch unreachable;
    var accept: Accept = .{ .server = server };
    Accept.active = &accept;
    var vtable = testing.io.vtable.*;
    vtable.netAccept = Accept.fail;
    server._io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    try testing.expectError(error.ConnectionAborted, server.run());
    const listener = accept.listener orelse return error.AcceptNotCalled;
    try testing.expect(listener.address.getPort() != 0);
    try testing.expect(accept.cron_started);
    try testing.expect(server._cron_thread == null);
    try testing.expectEqual(@as(c_int, -1), std.c.fcntl(listener.handle, std.posix.F.GETFD));
}

test "worker failure cancels an idle accept and returns its source error" {
    const testing = std.testing;
    const ClientWorker = @import("connection/worker.zig");
    const Poller = @import("connection/poller.zig");
    const Context = struct {
        var active: *@This() = undefined;

        accepting: std.Io.Event = .unset,
        poller_vtable: Poller.Interface.VTable = undefined,

        fn spawn(worker: *ClientWorker) std.Thread.SpawnError!std.Thread {
            active.poller_vtable = worker._poller.vtable.*;
            active.poller_vtable.wait = failWait;
            worker._poller.vtable = &active.poller_vtable;
            return std.Thread.spawn(.{}, ClientWorker.threadMain, .{worker});
        }

        fn failWait(_: *anyopaque, _: *Poller.Interface.EventBuffer, _: ?time.DurationMs) ![]Poller.Interface.Event {
            try active.accepting.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });
            return error.TestWorkerWaitFailed;
        }

        fn accept(userdata: ?*anyopaque, handle: std.Io.net.Socket.Handle, options: std.Io.net.Server.AcceptOptions) std.Io.net.Server.AcceptError!std.Io.net.Socket {
            active.accepting.set(testing.io);
            return testing.io.vtable.netAccept(userdata, handle, options);
        }

        fn timeout() anyerror!void {
            try std.Io.sleep(testing.io, .fromSeconds(5), .awake);
            return error.TestServerTimedOut;
        }
    };
    var context: Context = .{};
    Context.active = &context;
    var logger = logging.TestLogger.init();
    const server = try Server.create(testing.io, testing.allocator, .{ .port = 0, .threads = 1 }, logger.logger(), .{});
    defer server.destroy(.cleanup) catch unreachable;
    server._connection_manager._spawn_worker = Context.spawn;
    var vtable = testing.io.vtable.*;
    vtable.netAccept = Context.accept;
    server._io = .{ .userdata = testing.io.userdata, .vtable = &vtable };

    const Outcome = union(enum) { server: anyerror!void, timeout: anyerror!void };
    var results: [2]Outcome = undefined;
    var select = std.Io.Select(Outcome).init(testing.io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.server, Server.run, .{server});
    try select.concurrent(.timeout, Context.timeout, .{});
    switch (try select.await()) {
        .server => |result| try testing.expectError(error.TestWorkerWaitFailed, result),
        .timeout => |result| try result,
    }
    select.cancelDiscard();
    server._connection_manager._workers.items[0].join();
    try testing.expect(server._cron_thread == null);
    const listener = server._listener.?.socket;
    try testing.expectEqual(@as(c_int, -1), std.c.fcntl(listener.handle, std.posix.F.GETFD));
    var errors: usize = 0;
    for (logger.recordedEvents()) |event| {
        if (event.kind != .err) continue;
        errors += 1;
        try testing.expectEqual(error.TestWorkerWaitFailed, event.source.?);
        try testing.expect(event.has_trace);
    }
    try testing.expectEqual(1, errors);
}
