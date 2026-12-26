const std = @import("std");
const storage = @import("storage.zig");
const store = @import("store.zig");
const persistence = @import("persistence.zig");
const PersistenceState = @import("persistence_state.zig");
const Manifest = @import("persistence/manifest.zig");
const Config = @import("config.zig");
const cron = @import("cron.zig");
const connection = @import("connection.zig");
const transport = @import("connection/transport.zig");
const ConnectionManager = connection.ConnectionManager;
const settings = connection.settings;
const time = @import("time.zig");
const logging = @import("logger.zig");
const persistence_drain = @import("persistence/drain.zig");
const lifecycle = @import("lifecycle.zig");
const LifecycleHooks = lifecycle.LifecycleHooks;
const Lock = @import("lock.zig");

const Server = @This();

pub const Options = struct {
    lifecycle_hooks: ?LifecycleHooks = null,
};

pub const StopReason = enum {
    clean_signal,
    cleanup,
};

const RunOutcome = union(enum) {
    accept: anyerror!void,
    worker_failure: anyerror!void,
};

_io: std.Io,
_allocator: std.mem.Allocator,
_config: Config,
// Owned here and borrowed by the snapshot backend until persistence is drained.
_snapshot_path: []u8,
// Borrowed from the caller. Server does not own or release the logger implementation.
_logger: logging.Logger,
// The hook value is copied. Its context remains owned by the caller.
_lifecycle_hooks: ?LifecycleHooks,

_persistence_state: PersistenceState,
_kgc: persistence.KgcPersistence,
_aof: ?persistence.AofPersistence,

_storage_backends: []storage.ServerStorage,
_notifier_storages: []storage.NotifierStorage,
_data_storages: []storage.Interface,
_mem_store: store.MemoryStore,
_store: store.Store,
_connection_manager: ConnectionManager,
_refusal_counters: ConnectionManager.RefusalCounters,
// Retained through manager cleanup, including callbacks from draining workers.
_worker_failure_lock: Lock,
_worker_failure_event: std.Io.Event = .unset,
_worker_failure: ?anyerror = null,

_listener: ?std.Io.net.Server = null,
_cron_stop_requested: std.atomic.Value(bool) = .init(false),
_cron_thread: ?std.Thread = null,

// Builds the whole object graph on the heap and returns a stable `*Server`.
// This must return `*Server`, never `Server` by value: `_kgc`, `_aof`,
// `_mem_store` (via `_kgc`/`_data_storages`), and `_connection_manager`
// capture pointers back into `self`'s own fields. Returning `Server` by value
// would copy those fields to a new address while the captured pointers kept
// pointing at this function's now-dead stack frame, causing silent memory
// corruption. Heap allocation gives `self` a permanent address before any
// self-referential field is built.
pub fn create(io: std.Io, allocator: std.mem.Allocator, config: Config, logger: logging.Logger, options: Options) !*Server {
    if (config.max_fd_backoff_ms == 0) return error.InvalidValue;
    const capacity_settings = try settings.general(config);
    const self = try allocator.create(Server);
    errdefer allocator.destroy(self);

    const snapshot_path = try config.resolveSnapshotPath(allocator);
    errdefer allocator.free(snapshot_path);
    validatePersistenceDirectory(io, config) catch |err| {
        logger.err("server: cannot prepare persistence directory", err, @errorReturnTrace());
        return err;
    };

    const num_databases = config.num_databases;

    self._io = io;
    self._allocator = allocator;
    self._config = config;
    self._snapshot_path = snapshot_path;
    self._logger = logger;
    self._lifecycle_hooks = options.lifecycle_hooks;
    self._listener = null;
    self._refusal_counters = .{};
    self._cron_stop_requested = .init(false);
    self._cron_thread = null;
    self._aof = null;
    self._worker_failure_lock = .init(io);
    self._worker_failure_event = .unset;
    self._worker_failure = null;

    self._storage_backends = try allocator.alloc(storage.ServerStorage, num_databases);
    var initialized: usize = 0;
    errdefer {
        for (self._storage_backends[0..initialized]) |*backend| backend.storage().deinit();
        allocator.free(self._storage_backends);
    }

    for (self._storage_backends) |*backend| {
        backend.* = try storage.init(io, allocator, config.shards_per_db);
        initialized += 1;
    }

    self._persistence_state = PersistenceState.init(io, .{ .mutual_exclusive = config.exclusive_bg_persistence });

    self._kgc = try persistence.KgcPersistence.init(io, allocator, &self._persistence_state, snapshot_path);
    self._kgc._logger = logger;

    if (config.append_only) {
        self._aof = try persistence.AofPersistence.init(io, allocator, &self._persistence_state, config);
        self._aof.?._logger = logger;
    }
    errdefer if (self._aof) |*aof| aof.journal().deinit() catch |err| {
        logger.err("server: failed to close AOF after startup failure", err, @errorReturnTrace());
    };

    const kgc_snapshot = self._kgc.snapshot();
    const maybe_aof_journal: ?persistence.JournalPersistence = if (self._aof) |*aof| aof.journal() else null;

    // Load against the raw storages if aof is not enabled, before they're wrapped for AOF
    // notification below. This block and the wrapping below it must not be
    // reordered.
    // AOF is history and snapshot is a state, applying both would double-apply . So they are mutaully exclusive
    if (!config.append_only) {
        const raw_storages = try allocator.alloc(storage.Interface, num_databases);
        defer allocator.free(raw_storages);
        for (0..num_databases) |i| raw_storages[i] = self._storage_backends[i].storage();
        try kgc_snapshot.load(raw_storages);
    }

    self._notifier_storages = try allocator.alloc(storage.NotifierStorage, num_databases);
    errdefer allocator.free(self._notifier_storages);

    self._data_storages = try allocator.alloc(storage.Interface, num_databases);
    errdefer allocator.free(self._data_storages);

    for (0..num_databases) |i| {
        self._notifier_storages[i] = storage.NotifierStorage.init(
            io,
            allocator,
            self._storage_backends[i].storage(),
            maybe_aof_journal,
            &self._persistence_state,
            @intCast(i),
        );
        self._data_storages[i] = self._notifier_storages[i].storage();
    }

    self._mem_store = store.MemoryStore.init(
        allocator,
        self._data_storages,
        kgc_snapshot,
        maybe_aof_journal,
    );
    self._store = self._mem_store.store();
    self._connection_manager = try ConnectionManager.init(.{ .with_runtime_config = .{
        .params = .{
            .io = io,
            .allocator = allocator,
            .logger = logger,
            .data_store = &self._store,
            .failure_handler = .{ .context = self, .notify = reportWorkerFailure },
            .connection_buffer_size = config.connection_buffer_size,
        },
        .options = .{ .capacity_settings = capacity_settings },
    } });
    errdefer self._connection_manager.deinit() catch |err| {
        logger.err("server: failed to deinitialize connection manager after startup failure", err, @errorReturnTrace());
    };

    // start aof replay
    if (config.append_only) {
        try loadAof(self, io, allocator);
        // clean up files related to interrupted rewrite from previous rewrite run
        // this needs to be after successfully loading aof. couple of leftovers files from previous failed rewrite costs basically nothing
        try cleanupFailedAof(self, io, allocator, config);
    }

    return self;
}

fn validatePersistenceDirectory(io: std.Io, config: Config) !void {
    const dir = try std.Io.Dir.cwd().openDir(io, config.dir, .{});
    defer dir.close(io);
    if (!config.append_only and config.save_rules.len == 0 and !config.shutdown_save) return;

    // Existing AOF files may be writable while their parent blocks new files.
    // Probe a fresh name without touching persistence data or changing ownership.
    var random: [12]u8 = undefined;
    std.Io.random(io, &random);
    var name_buffer: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, ".kgcache-write-check-{s}", .{std.fmt.bytesToHex(random, .lower)});
    const file = try dir.createFile(io, name, .{ .exclusive = true });
    defer file.close(io);
    try dir.deleteFile(io, name);
}

// The listener is bound here rather than in `create` so `create` can be
// exercised in tests without touching the network.
pub fn run(self: *Server) !void {
    const address = try std.Io.net.IpAddress.parseIp4(self._config.bind_address, self._config.port);

    self._listener = try address.listen(self._io, .{
        .reuse_address = self._config.reuse_address,
    });
    defer self._listener.?.deinit(self._io);

    try self.startCron();
    defer self.stopCron();

    try self._connection_manager.start(self._config.threads);

    var log_buffer: [96]u8 = undefined;
    const started_message = std.fmt.bufPrint(
        &log_buffer,
        "server: started and listening on {f}",
        // better to use socket address than hand-assembling config.bind_address + config.port
        .{self._listener.?.socket.address},
    ) catch unreachable;
    self._logger.info(started_message);

    if (self._lifecycle_hooks) |hooks| {
        try hooks.notifyReady(self._listener.?.socket.address);
    }

    // This will shutdown the server if a failure occurs in a worker meaning it will shutdown all healthy workers too.
    // TODO: investigate the recovery paths (and how other people handle this scenarios) tracked here: https://github.com/kgxlabs/kgcache/issues/290
    var results: [2]RunOutcome = undefined;
    var select = std.Io.Select(RunOutcome).init(self._io, &results);
    defer select.cancelDiscard();

    try select.concurrent(.worker_failure, waitForWorkerFailure, .{self});
    try select.concurrent(.accept, acceptConnections, .{self});

    // Cancel and join the accept task before closing its listener.
    return switch (try select.await()) {
        .accept, .worker_failure => |result| result,
    };
}

fn reportWorkerFailure(context: *anyopaque, _: ConnectionManager.WorkerId, err: anyerror) void {
    const self: *Server = @ptrCast(@alignCast(context));
    {
        var tx = self._worker_failure_lock.beginUncancelable();
        defer tx.end();
        if (self._worker_failure == null) self._worker_failure = err;
    }
    self._worker_failure_event.set(self._io);
}

// Cancellation lets normal shutdown join this task without a worker failure.
fn waitForWorkerFailure(self: *Server) anyerror!void {
    try self._worker_failure_event.wait(self._io);
    var tx = self._worker_failure_lock.beginUncancelable();
    defer tx.end();

    return self._worker_failure.?;
}

fn acceptConnections(self: *Server) anyerror!void {
    const max_delay_ms = self._config.max_fd_backoff_ms;
    var retry_delay_ms: u32 = 0;

    while (true) {
        var slot = self._connection_manager.reserveClientSlot();
        const stream = self._listener.?.accept(self._io) catch |err| {
            if (slot) |*reservation| try reservation.release();

            switch (err) {
                error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => {
                    if (retry_delay_ms == 0) {
                        self._logger.warn(switch (err) {
                            error.ProcessFdQuotaExceeded => "server: accept paused at the process file descriptor limit",
                            else => "server: accept paused at the system file descriptor limit",
                        });
                        retry_delay_ms = @min(50, max_delay_ms);
                    } else {
                        retry_delay_ms = @min(retry_delay_ms *| 2, max_delay_ms);
                    }

                    try self._io.sleep(.fromMilliseconds(retry_delay_ms), .awake);
                    continue;
                },
                else => return err,
            }
        };

        if (retry_delay_ms != 0) {
            self._logger.info("server: accept recovered from file descriptor exhaustion");
            retry_delay_ms = 0;
        }

        transport.enableTcpNoDelay(stream.socket.handle) catch |err| {
            stream.close(self._io);
            self._logger.err("server: failed to enable TCP_NODELAY on incoming connection", err, @errorReturnTrace());
            if (slot) |*reservation| try reservation.release();
            continue;
        };

        const admission_outcome = self._connection_manager.register(stream, slot) catch |err| {
            self._logger.err(
                "server: failed to register incoming connection",
                err,
                @errorReturnTrace(),
            );
            continue;
        };

        switch (admission_outcome) {
            .accepted => {},
            .refused => |reason| self._refusal_counters.record(reason),
        }
    }
}

// Unwinds `create` in reverse. `_store.deinit()` chains through
// `MemoryStore.deinit` -> `NotifierStorage.deinit` -> the storage backend,
// so the storage backends must not be deinitialized separately here.
// Returns the first cleanup source after releasing safe resources. An
// unresolved child keeps persistence resources alive.
pub fn destroy(self: *Server, reason: StopReason) anyerror!void {
    // This has been called already in Server.run defer clean up and this is called again here.
    // This is intentional and no-op. This is to make sure we dont release cron related resources without stopping cron thread.
    self.stopCron();

    var cleanup_error: ?anyerror = null;
    self._connection_manager.deinit() catch |err| {
        if (!self._connection_manager.isClosed()) return err;
        cleanup_error = err;
    };

    var shutdown_context = persistence_drain.Context.init(self._io, .{
        .grace_ms = self._config.persistence_shutdown_grace_ms,
    });
    const journal: ?persistence.JournalPersistence = if (self._aof) |*aof| aof.journal() else null;
    if (self._lifecycle_hooks) |hooks| hooks.notifyPersistenceDraining();

    var drain_result = shutdown_context.run(self._io, self._logger, &self._persistence_state, journal);
    if (cleanup_error == null) cleanup_error = drain_result.err;

    const should_save_snapshot =
        drain_result.status == .complete and
        reason == .clean_signal and
        self._aof == null and
        self._config.shutdown_save and
        self._persistence_state.captureSnapshotChangeCount() > 0;

    if (should_save_snapshot) final_save: {
        // TODO: refactor this behind a shutdown interface: https://github.com/kgxlabs/kgcache/issues/231
        self._kgc.saveOnShutdown(self._data_storages, shutdown_context.workDeadlineMs()) catch |err| {
            self._logger.err("server: final snapshot failed to start", err, @errorReturnTrace());
            if (cleanup_error == null) cleanup_error = err;
            break :final_save;
        };

        drain_result = shutdown_context.run(self._io, self._logger, &self._persistence_state, journal);
        if (cleanup_error == null) cleanup_error = drain_result.err;
    }

    switch (drain_result.status) {
        .complete => {},
        .children_unresolved => return cleanup_error orelse error.PersistenceChildrenUnresolved,
        .aof_unresolved => return cleanup_error orelse error.AofRewriteUnsettled,
    }

    if (self._aof) |*aof| {
        aof.journal().deinit() catch |err| {
            if (cleanup_error == null) cleanup_error = err;
        };
    }

    self._store.deinit();

    self._allocator.free(self._data_storages);
    self._allocator.free(self._notifier_storages);
    self._allocator.free(self._storage_backends);
    self._allocator.free(self._snapshot_path);
    self._allocator.destroy(self);

    if (cleanup_error) |err| return err;
}

fn loadAof(self: *Server, io: std.Io, allocator: std.mem.Allocator) !void {
    const aof = if (self._aof) |*backend| backend else unreachable;

    const journal = aof.journal();
    journal.beginLoading();
    defer journal.endLoading();

    const stats = try persistence.AofLoader.replay(io, allocator, &self._store, self._config, self._logger);

    aof.finishLoading(stats.base_size, stats.incr_bytes, stats.file_offset);

    // Replay uses the normal storage path, which increments the dirty count.
    // These changes are already stored in the AOF, so startup begins clean.
    var state_tx = self._persistence_state.beginUncancelable();
    defer state_tx.end();
    try self._persistence_state.markSaved(
        self._persistence_state.captureSnapshotChangeCount(),
        time.nowMs(io),
    );
}

fn cleanupFailedAof(self: *Server, io: std.Io, allocator: std.mem.Allocator, config: Config) !void {
    const aof = if (self._aof) |*backend| backend else unreachable;
    const journal = aof.journal();

    const cwd = std.Io.Dir.cwd();
    // open in iterate mode
    var dir = try cwd.openDir(io, aof._directory_path, .{ .iterate = true });
    defer dir.close(io);

    const manifest_name = try Manifest.manifestName(allocator, config.append_filename);
    defer allocator.free(manifest_name);

    const manifest = try Manifest.read(io, allocator, dir, manifest_name);
    defer if (manifest) |live_manifest| live_manifest.deinit(allocator);

    try journal.reconcile(io, allocator, dir, config.append_filename, manifest);
}

fn startCron(self: *Server) !void {
    std.debug.assert(self._cron_thread == null);
    self._cron_stop_requested.store(false, .release);

    const aof_journal: ?persistence.JournalPersistence = if (self._aof) |*aof| aof.journal() else null;
    self._cron_thread = try std.Thread.spawn(.{}, cron.run, .{
        self._io,
        self._logger,
        self._allocator,
        self._data_storages,
        &self._persistence_state,
        &self._store,
        aof_journal,
        self._config,
        &self._refusal_counters,
        &self._cron_stop_requested,
    });
}

fn stopCron(self: *Server) void {
    const thread = self._cron_thread orelse return;
    self._cron_stop_requested.store(true, .release);
    thread.join();
    self._cron_thread = null;
}

test "server owns and joins the cron thread" {
    const testing = std.testing;
    var config = Config.default();
    config.cron_interval_ms = 1;

    const server = try Server.create(testing.io, testing.allocator, config, logging.NoopLogger.logger(), .{});
    defer server.destroy(.cleanup) catch unreachable;

    try server.startCron();
    try testing.expect(server._cron_thread != null);

    server.stopCron();
    try testing.expect(server._cron_thread == null);
    try testing.expect(server._cron_stop_requested.load(.acquire));
}

test "ready hook failure returns the source error and stops cron before cleanup" {
    const testing = std.testing;
    const Observer = struct {
        server: ?*Server = null,
        address: ?std.Io.net.IpAddress = null,
        cron_running: bool = false,
        drain_count: usize = 0,

        fn ready(context: *anyopaque, address: std.Io.net.IpAddress) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.address = address;
            self.cron_running = self.server.?._cron_thread != null;
            return error.TestReadyFailure;
        }

        fn draining(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.drain_count += 1;
        }
    };
    var observer: Observer = .{};
    const server = try Server.create(testing.io, testing.allocator, .{
        .bind_address = "127.0.0.1",
        .port = 0,
        .cron_interval_ms = 1,
    }, logging.NoopLogger.logger(), .{
        .lifecycle_hooks = .{
            .context = &observer,
            .on_ready = Observer.ready,
            .on_persistence_draining = Observer.draining,
        },
    });
    var needs_destroy = true;
    defer if (needs_destroy) server.destroy(.cleanup) catch unreachable;
    observer.server = server;

    try testing.expectError(error.TestReadyFailure, server.run());
    try testing.expect(observer.cron_running);
    try testing.expect(observer.address.?.getPort() != 0);
    try testing.expect(server._cron_thread == null);
    try testing.expectEqual(@as(usize, 0), observer.drain_count);

    needs_destroy = false;
    try server.destroy(.cleanup);
    try testing.expectEqual(@as(usize, 1), observer.drain_count);
}

test "accept releases its slot during descriptor backoff and resets the delay on recovery" {
    try expectAcceptBackoff(Config.default().max_fd_backoff_ms, &.{ 50, 100, 200, 400, 800, 1000, 1000, 50 });
    try expectAcceptBackoff(125, &.{ 50, 100, 125, 125, 50 });
    try expectAcceptBackoff(20, &.{ 20, 20, 20 });
}

fn expectAcceptBackoff(max_delay_ms: u32, expected_delays: []const i64) !void {
    const testing = std.testing;
    const connection_testing = @import("connection/testing.zig");
    const Retry = struct {
        delays_ms: []const i64,
        server: *Server,
        sleeps: usize = 0,
        accepted_socket: ?std.Io.net.Socket = null,

        fn accept(userdata: ?*anyopaque, fd: std.Io.net.Socket.Handle, options: std.Io.net.Server.AcceptOptions) std.Io.net.Server.AcceptError!std.Io.net.Socket {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            if (self.accepted_socket != null) return error.ProcessFdQuotaExceeded;
            std.debug.assert(self.server._connection_manager._budget.?._connections_used == 1);
            if (self.sleeps < self.delays_ms.len - 1) return error.SystemFdQuotaExceeded;
            const socket = try testing.io.vtable.netAccept(testing.io.userdata, fd, options);
            self.accepted_socket = socket;
            return socket;
        }

        fn sleep(userdata: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            testing.expectEqual(.awake, timeout.duration.clock) catch unreachable;
            testing.expectEqual(self.delays_ms[self.sleeps], timeout.duration.raw.toMilliseconds()) catch unreachable;
            self.sleeps += 1;
            if (self.accepted_socket != null) return error.Canceled;
            std.debug.assert(self.server._connection_manager._budget.?._connections_used == 0);
        }
    };
    var logger = logging.TestLogger.init();
    const server = try Server.create(testing.io, testing.allocator, .{
        .threads = 1,
        .max_clients = 1,
        .max_fd_backoff_ms = max_delay_ms,
    }, logger.logger(), .{});
    defer server.destroy(.cleanup) catch unreachable;
    try server._connection_manager.start(1);
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    server._listener = try address.listen(testing.io, .{});
    defer server._listener.?.deinit(testing.io);
    const client = try server._listener.?.socket.address.connect(testing.io, .{ .mode = .stream });
    defer client.close(testing.io);
    var vtable = testing.io.vtable.*;
    vtable.netAccept = Retry.accept;
    vtable.sleep = Retry.sleep;
    var retry: Retry = .{ .server = server, .delays_ms = expected_delays };
    {
        server._io = .{ .userdata = &retry, .vtable = &vtable };
        defer server._io = testing.io;
        try testing.expectError(error.Canceled, server.acceptConnections());
    }
    try testing.expectEqual(expected_delays.len, retry.sleeps);
    try connection_testing.send(client, "*1\r\n$4\r\nPING\r\n");
    try connection_testing.expectReply(client, "+PONG\r\n");
    var no_delay: c_int = 0;
    var len: std.posix.socklen_t = @sizeOf(c_int);
    try testing.expectEqual(0, std.c.getsockopt(retry.accepted_socket.?.handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, &no_delay, &len));
    try testing.expect(no_delay != 0);
    try server._connection_manager.deinit();
    const events = logger.recordedEvents();
    try testing.expectEqual(3, events.len);
    try testing.expectEqualStrings("server: accept paused at the system file descriptor limit", events[0].message());
    try testing.expectEqualStrings("server: accept recovered from file descriptor exhaustion", events[1].message());
    try testing.expectEqualStrings("server: accept paused at the process file descriptor limit", events[2].message());
}
