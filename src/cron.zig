const std = @import("std");
const storage = @import("storage.zig");
const store = @import("store.zig");
const persistence = @import("persistence.zig");
const PersistenceState = @import("persistence_state.zig");
const Config = @import("config.zig");
const expiration = @import("expiration.zig");
const time = @import("time.zig");
const Lock = @import("lock.zig");
const logging = @import("logger.zig");
const ConnectionManager = @import("connection/manager.zig");

const refusal_summary_interval: std.Io.Duration = .fromSeconds(60);

pub fn run(
    io: std.Io,
    logger: logging.Logger,
    allocator: std.mem.Allocator,
    data_storages: []const storage.Interface,
    persistence_state: *PersistenceState,
    data_store: *store.Store,
    maybe_aof: ?persistence.JournalPersistence,
    config: Config,
    refusal_counters: *ConnectionManager.RefusalCounters,
    stop_requested: *const std.atomic.Value(bool),
) void {
    const round_duration = std.Io.Duration.fromMilliseconds(config.cron_interval_ms);
    var next_refusal_summary = std.Io.Clock.awake.now(io).addDuration(refusal_summary_interval);
    var start: usize = 0;

    while (!stop_requested.load(.acquire)) {
        io.sleep(round_duration, .awake) catch |err| {
            if (err == error.Canceled and stop_requested.load(.acquire)) return;
            logger.err("cron: sleep failed", err, @errorReturnTrace());
            return;
        };

        if (stop_requested.load(.acquire)) return;

        reportRefusalsIfDue(logger, refusal_counters, std.Io.Clock.awake.now(io), &next_refusal_summary);

        const next_start = expiration.runRound(io, allocator, data_storages, start, config) catch |err| {
            logger.err("cron: expiration round failed", err, @errorReturnTrace());
            continue;
        };
        // on success of exp round, advance to next db
        start = next_start;

        // clean up forked child processes if any
        {
            var state_tx = persistence_state.begin() catch |err| {
                if (err == error.Canceled and stop_requested.load(.acquire)) return;
                logger.err("cron: failed to begin KGC completion session", err, @errorReturnTrace());
                return;
            };
            defer state_tx.end();

            const completed_save = persistence_state.reapKgc(time.nowMs(io));
            _ = finishKgcIfCompleted(io, logger, persistence_state, completed_save) catch |err| {
                logger.err("cron: failed to account for completed background save", err, @errorReturnTrace());
            };
        }

        // clean up forked child processes and register for auto rewrite
        if (maybe_aof) |aof| {
            flushAofIfDue(io, logger, aof);
            const aof_result = blk: {
                var state_tx = persistence_state.begin() catch |err| {
                    if (err == error.Canceled and stop_requested.load(.acquire)) return;
                    logger.err("cron: failed to begin AOF completion session", err, @errorReturnTrace());
                    return;
                };
                defer state_tx.end();
                break :blk persistence_state.reapAof();
            };
            finishAofIfCompleted(logger, persistence_state, aof, aof_result);
        }

        const pending_dispatch = dispatchPendingWork(logger, persistence_state, data_store, maybe_aof != null);

        if (!pending_dispatch.aof) {
            if (maybe_aof) |aof| triggerRewriteIfDue(logger, aof, data_store, config);
        }

        if (!pending_dispatch.kgc) {
            triggerSaveIfDue(logger, data_store, persistence_state, time.nowMs(io), config);
        }
    }
}

fn reportRefusalsIfDue(
    logger: logging.Logger,
    counters: *ConnectionManager.RefusalCounters,
    now: std.Io.Timestamp,
    next_summary: *std.Io.Timestamp,
) void {
    if (now.nanoseconds < next_summary.nanoseconds) return;

    next_summary.* = now.addDuration(refusal_summary_interval);

    const counts = counters.take();
    const max_clients = counts.get(.max_clients);
    const buffer_limit = counts.get(.buffer_limit);
    const no_worker_capacity = counts.get(.no_worker_capacity);

    if (max_clients == 0 and buffer_limit == 0 and no_worker_capacity == 0) return;

    var buffer: [160]u8 = undefined;
    const message = std.fmt.bufPrint(
        &buffer,
        "cron: connection refusals max_clients={d} buffer_limit={d} no_worker_capacity={d}",
        .{ max_clients, buffer_limit, no_worker_capacity },
    ) catch unreachable;

    logger.warn(message);
}

/// Must be called while holding a PersistenceState session so another save
/// cannot capture a snapshot change count before this completion is accounted for.
fn finishKgcIfCompleted(
    io: std.Io,
    logger: logging.Logger,
    persistence_state: *PersistenceState,
    result: PersistenceState.KgcReapResult,
) !bool {
    if (result.report_error) |err| {
        logger.err("cron: KGC background child failed", err, @errorReturnTrace());
    } else if (result.status == .failed) {
        logger.err("cron: KGC background child failed", error.BackgroundSaveFailed, null);
    }
    if (result.status == .running) return false;
    // NOTE: this placement is intentional. We will only set in_progress => false only for completion(failed/succeeded)
    defer persistence_state.finishKgc();

    if (result.status == .succeeded) {
        try persistence_state.markSaved(result.saved_change_count.?, time.nowMs(io));
    }
    return true;
}

fn flushAofIfDue(io: std.Io, logger: logging.Logger, aof: persistence.JournalPersistence) void {
    var tx = aof.begin() catch |err| {
        logger.err("cron: failed to begin AOF flush session", err, @errorReturnTrace());
        return;
    };
    defer tx.end();

    aof.flush(time.nowMs(io), .{}) catch |err| {
        logger.err("cron: failed to flush AOF", err, @errorReturnTrace());
    };
}

fn finishAofIfCompleted(
    logger: logging.Logger,
    persistence_state: *PersistenceState,
    aof: persistence.JournalPersistence,
    reap_result: PersistenceState.AofReapResult,
) void {
    const failure: ?anyerror = if (reap_result.report_error) |err| err else if (reap_result.status == .failed) error.AofRewriteFailed else null;
    if (failure) |err| {
        const should_report = if (reap_result.status == .running) true else blk: {
            var state_tx = persistence_state.beginUncancelable();
            defer state_tx.end();
            break :blk persistence_state.claimAofFailureReport();
        };
        if (should_report) logger.err("cron: AOF background child failed", err, null);
    }
    if (reap_result.status == .running) return;

    var tx = aof.begin() catch |err| {
        logger.err("cron: failed to begin AOF rewrite completion session", err, @errorReturnTrace());
        return;
    };
    defer tx.end();

    aof.finishRewrite(reap_result.status) catch |err| {
        logger.err("cron: failed to finish AOF rewrite", err, @errorReturnTrace());
        return;
    };
    var state_tx = persistence_state.beginUncancelable();
    defer state_tx.end();
    persistence_state.finishAof();
}

const PendingDispatch = struct {
    kgc: bool = false,
    aof: bool = false,
};

fn dispatchPendingWork(logger: logging.Logger, persistence_state: *PersistenceState, data_store: *store.Store, has_aof: bool) PendingDispatch {
    const ready = blk: {
        var state_tx = persistence_state.begin() catch |err| {
            logger.err("cron: failed to check pending work", err, @errorReturnTrace());
            return .{};
        };
        defer state_tx.end();
        break :blk PendingDispatch{
            .kgc = persistence_state.canDispatchPendingKgc(),
            .aof = has_aof and persistence_state.canDispatchPendingAof(),
        };
    };

    if (ready.kgc) {
        _ = data_store.dispatchPendingBgsave() catch |err| {
            logger.err("cron: failed to dispatch pending background save", err, @errorReturnTrace());
        };
    }
    if (ready.aof) {
        _ = data_store.dispatchPendingAofRewrite() catch |err| {
            logger.err("cron: failed to dispatch pending AOF rewrite", err, @errorReturnTrace());
        };
    }

    return ready;
}

fn triggerSaveIfDue(
    logger: logging.Logger,
    data_store: *store.Store,
    persistence_state: *PersistenceState,
    now_ms: time.UnixMs,
    config: Config,
) void {
    if (!persistence_state.dueForSave(now_ms, config.save_rules)) return;

    {
        var state_tx = persistence_state.begin() catch |err| {
            logger.err("cron: failed to begin background save cooldown check", err, @errorReturnTrace());
            return;
        };
        defer state_tx.end();
        if (!persistence_state.bgsaveCooldownElapsed(now_ms, config.bgsave_retry_delay_ms)) {
            return;
        }
    }

    // A failed trigger attempt should not crash the cron loop -- it'll just get
    // re-evaluated next tick.
    _ = data_store.bgsave(.automatic) catch |err| {
        switch (err) {
            error.SaveAlreadyInProgress => {},
            else => {
                logger.err("cron: failed to trigger automatic background save", err, @errorReturnTrace());

                var state_tx = persistence_state.begin() catch |recovery_err| {
                    logger.err("cron: failed to begin background save cooldown recovery", recovery_err, @errorReturnTrace());
                    return;
                };
                defer state_tx.end();
                persistence_state.startBgsaveCooldown(now_ms);
                return;
            },
        }
        return;
    };
}

fn triggerRewriteIfDue(
    logger: logging.Logger,
    aof: persistence.JournalPersistence,
    data_store: *store.Store,
    config: Config,
) void {
    {
        var tx = aof.begin() catch |err| {
            logger.err("cron: failed to begin AOF rewrite due check", err, @errorReturnTrace());
            return;
        };
        defer tx.end();

        const due = aof.dueForRewrite(config) catch |err| {
            logger.err("cron: failed to check AOF rewrite eligibility", err, @errorReturnTrace());
            return;
        };

        if (!due) return;
    }

    _ = data_store.bgrewriteaof(.automatic) catch |err| {
        if (err == error.RewriteAlreadyInProgress) return;
        logger.err("cron: failed to trigger automatic AOF rewrite", err, @errorReturnTrace());
        return;
    };
}

// One write through the real Store: DefaultStorage wrapped by NotifierStorage
// (same wiring as Server.create), so `data_store.set()` reaches
// `persistence_state.recordChange()` exactly the way a real client write would,
// rather than the test poking persistence state directly.
fn writeOneKey(data_store: *store.Store) !void {
    _ = try data_store.set(.{
        .key = "foo",
        .value = "bar",
        .condition = null,
        .expires_at = null,
        .keepttl = false,
        .response = null,
    }, 0);
}

const FinishRewriteJournal = struct {
    lock: Lock,
    calls: usize = 0,
    last_result: ?PersistenceState.ReapResult = null,
    fail: bool = false,
    flush_calls: usize = 0,
    last_flush_ms: ?i64 = null,
    fail_flush: bool = false,
    resolution: persistence.JournalPersistence.RewriteResolution = .none,

    fn init(io: std.Io) FinishRewriteJournal {
        return .{ .lock = Lock.init(io) };
    }

    const vtable: persistence.JournalPersistence.VTable = .{
        .prepareRecord = prepareRecord,
        .flush = flush,
        .bgRewrite = bgRewrite,
        .dispatchPendingRewrite = dispatchPendingRewrite,
        .dueForRewrite = dueForRewrite,
        .finishRewrite = finishRewrite,
        .getRewriteResolution = getRewriteResolution,
        .beginLoading = beginLoading,
        .endLoading = endLoading,
        .reconcile = reconcile,
        .deinit = deinit,
    };

    fn journal(self: *FinishRewriteJournal) persistence.JournalPersistence {
        return .{ .ptr = self, .vtable = &vtable, ._lock = &self.lock };
    }

    fn publishRecord(_: *anyopaque, _: persistence.JournalPersistence.WriteEvent) void {}
    fn prepareRecord(ptr: *anyopaque, event: persistence.JournalPersistence.WriteEvent) anyerror!persistence.JournalPersistence.Record {
        return persistence.JournalPersistence.Record.init(ptr, event, publishRecord, abortRecord);
    }
    fn abortRecord(_: *anyopaque, _: persistence.JournalPersistence.WriteEvent) void {}
    fn flush(ptr: *anyopaque, now_ms: i64, _: persistence.JournalPersistence.FlushOptions) anyerror!void {
        const self: *FinishRewriteJournal = @ptrCast(@alignCast(ptr));
        self.flush_calls += 1;
        self.last_flush_ms = now_ms;
        if (self.fail_flush) return error.TestFlushSource;
    }
    fn bgRewrite(_: *anyopaque, _: []const storage.Interface.AllTx, _: store.Store.TriggerOrigin) anyerror!PersistenceState.BackgroundStartOutcome {
        return .started;
    }
    fn dispatchPendingRewrite(_: *anyopaque, _: []const storage.Interface.AllTx) anyerror!bool {
        return false;
    }
    fn dueForRewrite(_: *anyopaque, _: Config) anyerror!bool {
        return false;
    }

    fn finishRewrite(ptr: *anyopaque, result: PersistenceState.ReapResult) anyerror!void {
        const self: *FinishRewriteJournal = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        self.last_result = result;
        if (self.fail) return error.TestRewriteCompletion;
        self.resolution = .settled;
    }

    fn getRewriteResolution(ptr: *anyopaque) persistence.JournalPersistence.RewriteResolution {
        const self: *FinishRewriteJournal = @ptrCast(@alignCast(ptr));
        return self.resolution;
    }

    fn beginLoading(_: *anyopaque) void {}
    fn endLoading(_: *anyopaque) void {}
    fn reconcile(_: *anyopaque, _: std.Io, _: std.mem.Allocator, _: std.Io.Dir, _: []const u8, _: ?persistence.AofManifest.Manifest) anyerror!void {}
    fn deinit(_: *anyopaque) anyerror!void {}
};

test "cron warns once per nonempty refusal interval with counts by reason" {
    const testing = std.testing;
    var logger = logging.TestLogger.init();
    var counters: ConnectionManager.RefusalCounters = .{};
    const start = std.Io.Timestamp.zero;
    var next_summary = start.addDuration(.fromSeconds(60));

    counters.record(.max_clients);
    counters.record(.buffer_limit);
    counters.record(.no_worker_capacity);
    counters.record(.buffer_limit);
    reportRefusalsIfDue(logger.logger(), &counters, start.addDuration(.fromSeconds(59)), &next_summary);
    try testing.expectEqual(0, logger.recordedEvents().len);

    reportRefusalsIfDue(logger.logger(), &counters, start.addDuration(.fromSeconds(60)), &next_summary);
    try testing.expectEqual(1, logger.recordedEvents().len);
    const first = logger.recordedEvents()[0];
    try testing.expectEqual(logging.Logger.Level.warn, first.level.?);
    try testing.expectEqualStrings("cron: connection refusals max_clients=1 buffer_limit=2 no_worker_capacity=1", first.message());

    reportRefusalsIfDue(logger.logger(), &counters, start.addDuration(.fromSeconds(120)), &next_summary);
    try testing.expectEqual(1, logger.recordedEvents().len);

    counters.record(.no_worker_capacity);
    reportRefusalsIfDue(logger.logger(), &counters, start.addDuration(.fromSeconds(121)), &next_summary);
    try testing.expectEqual(1, logger.recordedEvents().len);
    reportRefusalsIfDue(logger.logger(), &counters, start.addDuration(.fromSeconds(182)), &next_summary);
    try testing.expectEqual(2, logger.recordedEvents().len);
    const second = logger.recordedEvents()[1];
    try testing.expectEqual(logging.Logger.Level.warn, second.level.?);
    try testing.expectEqualStrings("cron: connection refusals max_clients=0 buffer_limit=0 no_worker_capacity=1", second.message());
}

test "cron flushes the AOF and swallows flush errors" {
    const testing = std.testing;
    var backend = FinishRewriteJournal.init(testing.io);

    flushAofIfDue(testing.io, logging.NoopLogger.logger(), backend.journal());
    try testing.expectEqual(@as(usize, 1), backend.flush_calls);
    try testing.expect(backend.last_flush_ms != null);

    backend.fail_flush = true;
    const devnull = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY });
    if (devnull < 0) return error.OpenDevNullFailed;
    defer _ = std.c.close(devnull);

    const saved_stderr = std.c.dup(std.posix.STDERR_FILENO);
    if (saved_stderr < 0) return error.DupFailed;
    defer {
        _ = std.c.dup2(saved_stderr, std.posix.STDERR_FILENO);
        _ = std.c.close(saved_stderr);
    }
    _ = std.c.dup2(devnull, std.posix.STDERR_FILENO);

    flushAofIfDue(testing.io, logging.NoopLogger.logger(), backend.journal());
    try testing.expectEqual(@as(usize, 2), backend.flush_calls);
}

test "everysec cron flush drains buffered commands" {
    const testing = std.testing;
    const cwd = std.Io.Dir.cwd();
    const dirname = "scratch-cron-flush-everysec";
    cwd.deleteTree(testing.io, dirname) catch {};
    defer cwd.deleteTree(testing.io, dirname) catch {};

    var state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    const config: Config = .{
        .append_dirname = dirname,
        .append_fsync = .everysec,
    };
    var backend = try persistence.AofPersistence.init(testing.io, testing.allocator, &state, config);
    defer backend.journal().deinit() catch {};

    const journal = backend.journal();
    {
        var tx = try journal.begin();
        defer tx.end();
        try journal.onWrite(.{ .remove = .{ .db_index = 0, .key = "foo" } });
    }
    flushAofIfDue(testing.io, logging.NoopLogger.logger(), backend.journal());

    var dir = try cwd.openDir(testing.io, dirname, .{});
    defer dir.close(testing.io);
    const contents = try dir.readFileAlloc(testing.io, "appendonly.aof.1.incr", testing.allocator, .unlimited);
    defer testing.allocator.free(contents);
    try testing.expect(std.mem.indexOf(u8, contents, "DEL") != null);
}

test "no cron flush drains buffered commands" {
    const testing = std.testing;
    const cwd = std.Io.Dir.cwd();
    const dirname = "scratch-cron-flush-no";
    cwd.deleteTree(testing.io, dirname) catch {};
    defer cwd.deleteTree(testing.io, dirname) catch {};

    var state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    const config: Config = .{
        .append_dirname = dirname,
        .append_fsync = .no,
    };
    var backend = try persistence.AofPersistence.init(testing.io, testing.allocator, &state, config);
    defer backend.journal().deinit() catch {};

    const journal = backend.journal();
    {
        var tx = try journal.begin();
        defer tx.end();
        try journal.onWrite(.{ .remove = .{ .db_index = 0, .key = "foo" } });
    }
    flushAofIfDue(testing.io, logging.NoopLogger.logger(), backend.journal());

    var dir = try cwd.openDir(testing.io, dirname, .{});
    defer dir.close(testing.io);
    const contents = try dir.readFileAlloc(testing.io, "appendonly.aof.1.incr", testing.allocator, .unlimited);
    defer testing.allocator.free(contents);
    try testing.expect(std.mem.indexOf(u8, contents, "DEL") != null);
}

test "cron forwards failed AOF completion and ignores a running child" {
    const testing = std.testing;
    var backend = FinishRewriteJournal.init(testing.io);
    var state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    const journal = backend.journal();

    finishAofIfCompleted(logging.NoopLogger.logger(), &state, journal, .{ .status = .running });
    try testing.expectEqual(@as(usize, 0), backend.calls);

    finishAofIfCompleted(logging.NoopLogger.logger(), &state, journal, .{ .status = .failed });
    try testing.expectEqual(@as(usize, 1), backend.calls);
    try testing.expectEqual(PersistenceState.ReapResult.failed, backend.last_result.?);
}

test "cron swallows finishRewrite errors" {
    const testing = std.testing;
    var backend = FinishRewriteJournal.init(testing.io);
    var state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    backend.fail = true;

    const devnull = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY });
    if (devnull < 0) return error.OpenDevNullFailed;
    defer _ = std.c.close(devnull);

    const saved_stderr = std.c.dup(std.posix.STDERR_FILENO);
    if (saved_stderr < 0) return error.DupFailed;
    defer {
        _ = std.c.dup2(saved_stderr, std.posix.STDERR_FILENO);
        _ = std.c.close(saved_stderr);
    }
    _ = std.c.dup2(devnull, std.posix.STDERR_FILENO);

    finishAofIfCompleted(logging.NoopLogger.logger(), &state, backend.journal(), .{ .status = .succeeded });

    try testing.expectEqual(@as(usize, 1), backend.calls);
    try testing.expectEqual(PersistenceState.ReapResult.succeeded, backend.last_result.?);
}

test "cron dispatches one pending save after either AOF result and retries a failed launch" {
    const testing = std.testing;
    const Fork = struct {
        var calls: usize = 0;
        fn run() anyerror!std.posix.pid_t {
            calls += 1;
            if (calls == 1) return error.SystemResources;
            return 123;
        }
    };
    const Wait = struct {
        var status: u32 = 0;
        fn run(_: std.posix.pid_t) anyerror!?u32 {
            return status;
        }
    };

    for ([_]u32{ 0, 256 }) |child_status| {
        Fork.calls = 0;
        Wait.status = child_status;
        var state = PersistenceState.init(testing.io, .{
            .mutual_exclusive = true,
            .process = .{ .wait_pid = Wait.run },
        });
        var journal_backend = FinishRewriteJournal.init(testing.io);
        var kgc_backend = try persistence.KgcPersistence.init(testing.io, testing.allocator, &state, "unused-pending-save.kgc");
        kgc_backend._fork = Fork.run;
        var memory_store = store.MemoryStore.init(testing.allocator, &.{}, kgc_backend.snapshot(), null);
        var data_store = memory_store.store();
        defer data_store.deinit();

        {
            var tx = try state.begin();
            defer tx.end();
            try testing.expectEqual(PersistenceState.StartDecision.started, state.tryStartAof(.immediate));
            state.setInFlightAofRewrite(.{ .pid = 11, .base_seq = 1, .origin = .manual });
            try testing.expect(!state.claimPendingKgc());
        }

        try testing.expectEqual(PersistenceState.BackgroundStartOutcome.scheduled, try data_store.bgsave(.manual));
        try testing.expectEqual(PersistenceState.BackgroundStartOutcome.scheduled, try data_store.bgsave(.manual));
        try testing.expectEqual(@as(usize, 0), Fork.calls);

        const completed = blk: {
            var tx = try state.begin();
            defer tx.end();
            break :blk state.reapAof();
        };
        try testing.expectEqual(if (child_status == 0) PersistenceState.ReapResult.succeeded else .failed, completed.status);
        finishAofIfCompleted(logging.NoopLogger.logger(), &state, journal_backend.journal(), completed);
        try testing.expectEqual(@as(usize, 1), journal_backend.calls);

        _ = dispatchPendingWork(logging.NoopLogger.logger(), &state, &data_store, false);
        try testing.expectEqual(@as(usize, 1), Fork.calls);
        {
            var tx = try state.begin();
            defer tx.end();
            try testing.expect(!state.kgcInProgress());
            try testing.expect(state.canDispatchPendingKgc());
        }

        _ = dispatchPendingWork(logging.NoopLogger.logger(), &state, &data_store, false);
        try testing.expectEqual(@as(usize, 2), Fork.calls);
        {
            var tx = try state.begin();
            defer tx.end();
            try testing.expect(state.kgcInProgress());
            try testing.expectEqual(PersistenceState.StartDecision.busy, state.tryStartKgc(.schedule));
        }
        _ = dispatchPendingWork(logging.NoopLogger.logger(), &state, &data_store, false);
        try testing.expectEqual(@as(usize, 2), Fork.calls);

        {
            var tx = try state.begin();
            defer tx.end();
            const save_result = state.reapKgc(time.nowMs(testing.io));
            try testing.expectEqual(completed.status, save_result.status);
            _ = try finishKgcIfCompleted(testing.io, logging.NoopLogger.logger(), &state, save_result);
        }
    }
}

test "cron dispatches one pending AOF rewrite after a save and retries a failed launch" {
    const testing = std.testing;
    const Fork = struct {
        var calls: usize = 0;
        fn run() anyerror!std.posix.pid_t {
            calls += 1;
            if (calls == 1) return error.SystemResources;
            return 123;
        }
    };
    const Wait = struct {
        fn run(_: std.posix.pid_t) anyerror!?u32 {
            return 256;
        }
    };
    const dirname = "scratch-cron-pending-aof";
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(testing.io, dirname) catch {};
    defer cwd.deleteTree(testing.io, dirname) catch {};

    Fork.calls = 0;
    var state = PersistenceState.init(testing.io, .{
        .mutual_exclusive = true,
        .process = .{ .wait_pid = Wait.run },
    });
    var kgc_backend = try persistence.KgcPersistence.init(testing.io, testing.allocator, &state, "unused-pending-save.kgc");
    var aof_backend = try persistence.AofPersistence.init(testing.io, testing.allocator, &state, .{
        .append_only = true,
        .append_dirname = dirname,
    });
    aof_backend._fork = Fork.run;
    const journal = aof_backend.journal();
    defer journal.deinit() catch {};
    var memory_store = store.MemoryStore.init(testing.allocator, &.{}, kgc_backend.snapshot(), journal);
    var data_store = memory_store.store();
    defer data_store.deinit();

    {
        var tx = try state.begin();
        defer tx.end();
        try testing.expectEqual(PersistenceState.StartDecision.started, state.tryStartKgc(.immediate));
        state.setInFlightKgcSave(.{ .pid = 11, .captured_change_count = 0, .origin = .manual });
        try testing.expect(!state.claimPendingAof());
    }

    const initial_incr_seq = aof_backend._incr_seq;
    const initial_file_offset = aof_backend._file_offset;
    try testing.expectEqual(PersistenceState.BackgroundStartOutcome.scheduled, try data_store.bgrewriteaof(.manual));
    try testing.expectEqual(PersistenceState.BackgroundStartOutcome.scheduled, try data_store.bgrewriteaof(.manual));
    try testing.expectEqual(@as(usize, 0), Fork.calls);
    try testing.expectEqual(initial_incr_seq, aof_backend._incr_seq);
    try testing.expectEqual(initial_file_offset, aof_backend._file_offset);
    try testing.expect(aof_backend._last_rewrite_attempt_ms == null);

    {
        var tx = try state.begin();
        defer tx.end();
        const completed = state.reapKgc(time.nowMs(testing.io));
        try testing.expectEqual(PersistenceState.ReapResult.failed, completed.status);
        _ = try finishKgcIfCompleted(testing.io, logging.NoopLogger.logger(), &state, completed);
    }

    _ = dispatchPendingWork(logging.NoopLogger.logger(), &state, &data_store, true);
    try testing.expectEqual(@as(usize, 1), Fork.calls);
    {
        var tx = try state.begin();
        defer tx.end();
        try testing.expect(!state.aofInProgress());
        try testing.expect(state.canDispatchPendingAof());
    }

    _ = dispatchPendingWork(logging.NoopLogger.logger(), &state, &data_store, true);
    try testing.expectEqual(@as(usize, 2), Fork.calls);
    {
        var tx = try state.begin();
        defer tx.end();
        try testing.expect(state.aofInProgress());
        try testing.expectEqual(PersistenceState.StartDecision.busy, state.tryStartAof(.schedule));
    }
    _ = dispatchPendingWork(logging.NoopLogger.logger(), &state, &data_store, true);
    try testing.expectEqual(@as(usize, 2), Fork.calls);
}

test "triggerRewriteIfDue starts a rewrite when the rule is met" {
    const testing = std.testing;
    const cwd = std.Io.Dir.cwd();
    const dirname = "scratch-cron-aof-trigger";

    cwd.deleteTree(testing.io, dirname) catch {};
    defer cwd.deleteTree(testing.io, dirname) catch {};

    var state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    const config: Config = .{
        .append_only = true,
        .append_dirname = dirname,
        .auto_aof_rewrite_min_size = 0,
    };
    var backend = try persistence.AofPersistence.init(testing.io, testing.allocator, &state, config);
    defer backend.journal().deinit() catch {};
    const journal = backend.journal();
    var kgc_backend = try persistence.KgcPersistence.init(testing.io, testing.allocator, &state, "test.kgc");
    var memory_store = store.MemoryStore.init(testing.allocator, &.{}, kgc_backend.snapshot(), journal);
    var data_store = memory_store.store();
    defer data_store.deinit();

    triggerRewriteIfDue(logging.NoopLogger.logger(), journal, &data_store, config);

    {
        var state_tx = try state.begin();
        defer state_tx.end();
        try testing.expect(state.aofInProgress());
    }

    var result: PersistenceState.ReapResult = .running;
    var tries: usize = 0;
    while (result == .running) {
        var state_tx = try state.begin();
        result = state.reapAof().status;
        state_tx.end();
        tries += 1;
        if (tries > 10_000) return error.ChildNeverReaped;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    var tx = try journal.begin();
    defer tx.end();
    try journal.finishRewrite(result);
}

test "triggerRewriteIfDue does nothing when a rewrite is already running" {
    const testing = std.testing;
    const cwd = std.Io.Dir.cwd();
    const dirname = "scratch-cron-aof-running";

    cwd.deleteTree(testing.io, dirname) catch {};
    defer cwd.deleteTree(testing.io, dirname) catch {};

    var state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    const config: Config = .{
        .append_only = true,
        .append_dirname = dirname,
        .auto_aof_rewrite_min_size = 0,
    };
    var backend = try persistence.AofPersistence.init(testing.io, testing.allocator, &state, config);
    defer backend.journal().deinit() catch {};
    var mock_store = store.MockStore.init();
    var data_store = mock_store.store();

    {
        var state_tx = try state.begin();
        defer state_tx.end();
        try testing.expectEqual(PersistenceState.StartDecision.started, state.tryStartAof(.immediate));
    }
    defer {
        var state_tx = state.begin() catch unreachable;
        defer state_tx.end();
        state.finishAof();
    }

    triggerRewriteIfDue(logging.NoopLogger.logger(), backend.journal(), &data_store, config);

    var state_tx = try state.begin();
    defer state_tx.end();
    try testing.expectEqual(PersistenceState.ReapResult.running, state.reapAof().status);
}

test "a failed rewrite is not retried immediately and wait for delay" {
    const testing = std.testing;
    const cwd = std.Io.Dir.cwd();
    const dirname = "scratch-cron-aof-backoff";

    cwd.deleteTree(testing.io, dirname) catch {};
    defer cwd.deleteTree(testing.io, dirname) catch {};

    var state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    const config: Config = .{
        .append_only = true,
        .append_dirname = dirname,
        .auto_aof_rewrite_min_size = 0,
    };
    var backend = try persistence.AofPersistence.init(testing.io, testing.allocator, &state, config);
    defer backend.journal().deinit() catch {};
    backend._last_rewrite_attempt_ms = time.nowMs(testing.io);
    var mock_store = store.MockStore.init();
    var data_store = mock_store.store();

    triggerRewriteIfDue(logging.NoopLogger.logger(), backend.journal(), &data_store, config);

    var state_tx = try state.begin();
    defer state_tx.end();
    try testing.expect(!state.aofInProgress());
    try testing.expectEqual(PersistenceState.ReapResult.running, state.reapAof().status);
}

test "a completed background save preserves changes made after its snapshot change count" {
    const testing = std.testing;
    const DefaultStorage = @import("storage/default_storage.zig");
    const NotifierStorage = @import("storage/notifier_storage.zig");
    const persistence_module = @import("persistence.zig");

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var notifier = NotifierStorage.init(testing.io, testing.allocator, backend.storage(), null, &persistence_state, 0);
    const notified_storage = notifier.storage();

    var kgc_backend = try persistence_module.KgcPersistence.init(testing.io, testing.allocator, &persistence_state, "scratch-cron-reap-reset.kgc");
    var memory_store = store.MemoryStore.init(testing.allocator, &.{notified_storage}, kgc_backend.snapshot(), null);
    var data_store = memory_store.store();
    defer data_store.deinit();

    try writeOneKey(&data_store);
    try testing.expect(persistence_state.captureSnapshotChangeCount() > 0);

    _ = try data_store.bgsave(.manual);

    // This write happens after the child captured its snapshot change count.
    try writeOneKey(&data_store);

    // the parent returns immediately -- reapKgc() hasn't been called yet at
    // this point, so the dirty count from the write above must still stand.
    {
        var state_tx = try persistence_state.begin();
        defer state_tx.end();
        try testing.expect(persistence_state.kgcInProgress());
    }
    try testing.expect(persistence_state.captureSnapshotChangeCount() > 0);

    // Same check run()'s loop body does after reapKgc(): only reset once a
    // child has actually been observed to exit, not at bgsave()'s call site.
    const reap_ms = time.nowMs(testing.io);
    var reap_result: PersistenceState.KgcReapResult = .{ .status = .running };
    var tries: usize = 0;
    while (reap_result.status == .running) {
        var state_tx = try persistence_state.begin();
        reap_result = persistence_state.reapKgc(reap_ms);
        _ = try finishKgcIfCompleted(testing.io, logging.NoopLogger.logger(), &persistence_state, reap_result);
        state_tx.end();
        tries += 1;
        if (tries > 10_000) return error.ChildNeverReaped;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }

    try testing.expectEqual(1, persistence_state.captureSnapshotChangeCount());
}

test "a failed background save leaves changes dirty" {
    const testing = std.testing;

    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    persistence_state.recordChange();

    {
        var state_tx = try persistence_state.begin();
        defer state_tx.end();
        try testing.expectEqual(PersistenceState.StartDecision.started, persistence_state.tryStartKgc(.immediate));
    }

    const rc = std.posix.system.fork();
    const pid: std.posix.pid_t = switch (std.posix.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => |err| return std.posix.unexpectedErrno(err),
    };

    if (pid == 0) {
        _ = std.c.close(std.posix.STDIN_FILENO);
        _ = std.c.close(std.posix.STDOUT_FILENO);
        std.c._exit(7);
    }
    {
        var state_tx = try persistence_state.begin();
        defer state_tx.end();
        persistence_state.setInFlightKgcSave(.{
            .pid = pid,
            .captured_change_count = persistence_state.captureSnapshotChangeCount(),
            .origin = .automatic,
        });
    }

    const failure_ms = time.nowMs(testing.io);
    var reap_result: PersistenceState.KgcReapResult = .{ .status = .running };
    var tries: usize = 0;
    while (reap_result.status == .running) {
        var state_tx = try persistence_state.begin();
        reap_result = persistence_state.reapKgc(failure_ms);
        _ = try finishKgcIfCompleted(testing.io, logging.NoopLogger.logger(), &persistence_state, reap_result);
        state_tx.end();
        tries += 1;
        if (tries > 10_000) return error.ChildNeverReaped;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(error.ChildExitedAbnormally, reap_result.report_error.?);

    try testing.expectEqual(1, persistence_state.captureSnapshotChangeCount());
    {
        var state_tx = try persistence_state.begin();
        defer state_tx.end();
        try testing.expect(!persistence_state.bgsaveCooldownElapsed(failure_ms, 5000));
    }
}

test "triggerSaveIfDue starts a background save once writes through the real store meet the configured rule" {
    const testing = std.testing;
    const DefaultStorage = @import("storage/default_storage.zig");
    const NotifierStorage = @import("storage/notifier_storage.zig");
    const persistence_module = @import("persistence.zig");

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var notifier = NotifierStorage.init(testing.io, testing.allocator, backend.storage(), null, &persistence_state, 0);
    const notified_storage = notifier.storage();

    var kgc_backend = try persistence_module.KgcPersistence.init(testing.io, testing.allocator, &persistence_state, "scratch-cron-trigger.kgc");
    var memory_store = store.MemoryStore.init(testing.allocator, &.{notified_storage}, kgc_backend.snapshot(), null);
    var data_store = memory_store.store();
    defer data_store.deinit();

    try writeOneKey(&data_store);

    const config: Config = .{ .save_rules = &.{.{ .seconds = 0, .changes = 1 }} };

    triggerSaveIfDue(logging.NoopLogger.logger(), &data_store, &persistence_state, time.nowMs(testing.io), config);

    // the parent returns immediately -- the flag being set proves the
    // rule match actually reached bgsave() rather than being a no-op.
    {
        var state_tx = try persistence_state.begin();
        defer state_tx.end();
        try testing.expect(persistence_state.kgcInProgress());
    }

    const reap_ms = time.nowMs(testing.io);
    var reap_result: PersistenceState.KgcReapResult = .{ .status = .running };
    var tries: usize = 0;
    while (reap_result.status == .running) {
        var state_tx = try persistence_state.begin();
        reap_result = persistence_state.reapKgc(reap_ms);
        _ = try finishKgcIfCompleted(testing.io, logging.NoopLogger.logger(), &persistence_state, reap_result);
        state_tx.end();
        tries += 1;
        if (tries > 10_000) return error.ChildNeverReaped;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
}

test "triggerSaveIfDue does nothing when writes through the real store don't meet the configured rule" {
    const testing = std.testing;
    const DefaultStorage = @import("storage/default_storage.zig");
    const NotifierStorage = @import("storage/notifier_storage.zig");
    const persistence_module = @import("persistence.zig");

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var notifier = NotifierStorage.init(testing.io, testing.allocator, backend.storage(), null, &persistence_state, 0);
    const notified_storage = notifier.storage();

    var kgc_backend = try persistence_module.KgcPersistence.init(testing.io, testing.allocator, &persistence_state, "scratch-cron-no-trigger.kgc");
    var memory_store = store.MemoryStore.init(
        testing.allocator,
        &.{notified_storage},
        kgc_backend.snapshot(),
        null,
    );
    var data_store = memory_store.store();
    defer data_store.deinit();

    // one write recorded, but the rule needs a lot more than that.
    try writeOneKey(&data_store);

    const config: Config = .{ .save_rules = &.{.{ .seconds = 300, .changes = 100 }} };

    triggerSaveIfDue(logging.NoopLogger.logger(), &data_store, &persistence_state, time.nowMs(testing.io), config);

    var state_tx = try persistence_state.begin();
    defer state_tx.end();
    try testing.expect(!persistence_state.kgcInProgress());
}

test "triggerSaveIfDue does nothing when no save rules are configured" {
    const testing = std.testing;
    const DefaultStorage = @import("storage/default_storage.zig");
    const NotifierStorage = @import("storage/notifier_storage.zig");
    const persistence_module = @import("persistence.zig");

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var notifier = NotifierStorage.init(testing.io, testing.allocator, backend.storage(), null, &persistence_state, 0);
    const notified_storage = notifier.storage();

    var kgc_backend = try persistence_module.KgcPersistence.init(testing.io, testing.allocator, &persistence_state, "scratch-cron-no-rules.kgc");
    var memory_store = store.MemoryStore.init(
        testing.allocator,
        &.{notified_storage},
        kgc_backend.snapshot(),
        null,
    );
    var data_store = memory_store.store();
    defer data_store.deinit();

    try writeOneKey(&data_store);

    triggerSaveIfDue(logging.NoopLogger.logger(), &data_store, &persistence_state, time.nowMs(testing.io), Config.default());

    var state_tx = try persistence_state.begin();
    defer state_tx.end();
    try testing.expect(!persistence_state.kgcInProgress());
}

test "triggerSaveIfDue waits after an automatic save start failure" {
    const testing = std.testing;
    var test_logger = logging.TestLogger.init();
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    persistence_state.recordChange();
    var mock_store = store.MockStore.init();
    mock_store.bgsave_result = error.TestBackgroundStart;
    var data_store = mock_store.store();
    const config: Config = .{
        .save_rules = &.{.{ .seconds = 0, .changes = 1 }},
        .bgsave_retry_delay_ms = 5000,
    };

    const now_ms = time.nowMs(testing.io);
    triggerSaveIfDue(test_logger.logger(), &data_store, &persistence_state, now_ms, config);
    triggerSaveIfDue(test_logger.logger(), &data_store, &persistence_state, now_ms, config);

    try testing.expectEqual(@as(usize, 1), mock_store.bgsave_calls);
    const events = test_logger.recordedEvents();
    try testing.expectEqual(1, events.len);
    try testing.expectEqual(error.TestBackgroundStart, events[0].source.?);
}

test "triggerSaveIfDue does not start cooldown for a busy save" {
    const testing = std.testing;
    var test_logger = logging.TestLogger.init();
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    persistence_state.recordChange();
    var mock_store = store.MockStore.init();
    mock_store.bgsave_result = error.SaveAlreadyInProgress;
    var data_store = mock_store.store();
    const config: Config = .{
        .save_rules = &.{.{ .seconds = 0, .changes = 1 }},
        .bgsave_retry_delay_ms = 5000,
    };

    const now_ms = time.nowMs(testing.io);
    triggerSaveIfDue(test_logger.logger(), &data_store, &persistence_state, now_ms, config);
    mock_store.bgsave_result = .started;
    triggerSaveIfDue(test_logger.logger(), &data_store, &persistence_state, now_ms, config);

    try testing.expectEqual(@as(usize, 2), mock_store.bgsave_calls);
    try testing.expectEqual(0, test_logger.recordedEvents().len);
}

test "triggerSaveIfDue retries at the cooldown boundary without another write" {
    const testing = std.testing;
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    persistence_state.recordChange();
    const failure_ms = time.nowMs(testing.io);
    {
        var state_tx = try persistence_state.begin();
        defer state_tx.end();
        persistence_state.startBgsaveCooldown(failure_ms);
    }

    var mock_store = store.MockStore.init();
    var data_store = mock_store.store();
    const config: Config = .{
        .save_rules = &.{.{ .seconds = 0, .changes = 1 }},
        .bgsave_retry_delay_ms = 5000,
    };

    triggerSaveIfDue(logging.NoopLogger.logger(), &data_store, &persistence_state, failure_ms + 4999, config);
    try testing.expectEqual(@as(usize, 0), mock_store.bgsave_calls);

    triggerSaveIfDue(logging.NoopLogger.logger(), &data_store, &persistence_state, failure_ms + 5000, config);
    try testing.expectEqual(@as(usize, 1), mock_store.bgsave_calls);
}

test "cron reports KGC child failures once with generic or wait errors" {
    const testing = std.testing;
    const Wait = struct {
        var bits: ?u32 = null;
        var failure: ?anyerror = null;
        fn run(_: std.posix.pid_t) anyerror!?u32 {
            if (failure) |err| return err;
            return bits;
        }
    };
    const Case = struct { bits: ?u32, wait_error: ?anyerror = null, expected: ?anyerror = null };
    for ([_]Case{
        .{ .bits = null },
        .{ .bits = 0 },
        .{ .bits = 256, .expected = error.BackgroundSaveFailed },
        .{ .bits = 1792, .expected = error.ChildExitedAbnormally },
        .{ .bits = 9, .expected = error.ChildTerminatedAbnormally },
        .{ .bits = null, .wait_error = error.NoChildProcess, .expected = error.NoChildProcess },
        .{ .bits = null, .wait_error = error.Unexpected, .expected = error.Unexpected },
    }) |case| {
        Wait.bits = case.bits;
        Wait.failure = case.wait_error;
        var state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false, .process = .{ .wait_pid = Wait.run } });
        var logger = logging.TestLogger.init();
        var tx = try state.begin();
        defer tx.end();
        _ = state.tryStartKgc(.immediate);
        state.recordChange();
        state.recordChange();
        state.setInFlightKgcSave(.{ .pid = 123, .captured_change_count = 1, .origin = .automatic });
        const result = state.reapKgc(time.nowMs(testing.io));
        _ = try finishKgcIfCompleted(testing.io, logger.logger(), &state, result);
        if (case.expected) |expected| {
            try testing.expectEqual(1, logger.recordedEvents().len);
            const event = logger.recordedEvents()[0];
            try testing.expectEqual(expected, event.source.?);
            if (expected == error.BackgroundSaveFailed) try testing.expect(!event.has_trace);
        } else {
            try testing.expectEqual(0, logger.recordedEvents().len);
        }
        try testing.expectEqual(@as(u64, if (result.status == .succeeded) 1 else 2), state._change_count.load(.acquire));
        if (result.status != .running) {
            const count = logger.recordedEvents().len;
            _ = try finishKgcIfCompleted(testing.io, logger.logger(), &state, state.reapKgc(time.nowMs(testing.io)));
            try testing.expectEqual(count, logger.recordedEvents().len);
            try testing.expect(!state.kgcInProgress());
        }
    }
}

test "cron reports AOF child failures with generic or wait errors" {
    const testing = std.testing;
    const Wait = struct {
        var bits: ?u32 = null;
        var failure: ?anyerror = null;
        fn run(_: std.posix.pid_t) anyerror!?u32 {
            if (failure) |err| return err;
            return bits;
        }
    };
    const Case = struct { bits: ?u32, wait_error: ?anyerror = null, expected: ?anyerror = null };
    for ([_]Case{
        .{ .bits = null },
        .{ .bits = 0 },
        .{ .bits = 256, .expected = error.AofRewriteFailed },
        .{ .bits = 1792, .expected = error.ChildExitedAbnormally },
        .{ .bits = 9, .expected = error.ChildTerminatedAbnormally },
        .{ .bits = null, .wait_error = error.NoChildProcess, .expected = error.NoChildProcess },
        .{ .bits = null, .wait_error = error.Unexpected, .expected = error.Unexpected },
    }) |case| {
        Wait.bits = case.bits;
        Wait.failure = case.wait_error;
        var state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false, .process = .{ .wait_pid = Wait.run } });
        var backend = FinishRewriteJournal.init(testing.io);
        var logger = logging.TestLogger.init();
        const result = blk: {
            var tx = try state.begin();
            defer tx.end();
            _ = state.tryStartAof(.immediate);
            state.setInFlightAofRewrite(.{ .pid = 123, .base_seq = 2, .origin = .manual });
            break :blk state.reapAof();
        };
        finishAofIfCompleted(logger.logger(), &state, backend.journal(), result);
        try testing.expectEqual(@as(usize, if (result.status == .running) 0 else 1), backend.calls);
        if (case.expected) |expected| {
            try testing.expectEqual(1, logger.recordedEvents().len);
            const event = logger.recordedEvents()[0];
            try testing.expectEqual(expected, event.source.?);
            try testing.expect(!event.has_trace);
        } else {
            try testing.expectEqual(0, logger.recordedEvents().len);
        }
    }
}

test "AOF failure is reported once across cron retries and shutdown" {
    const testing = std.testing;
    const drain = @import("persistence/drain.zig");
    const Wait = struct {
        var calls: usize = 0;
        fn run(_: std.posix.pid_t) anyerror!?u32 {
            calls += 1;
            return 256;
        }
    };
    Wait.calls = 0;
    var state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false, .process = .{ .wait_pid = Wait.run } });
    var backend = FinishRewriteJournal.init(testing.io);
    backend.fail = true;
    var logger = logging.TestLogger.init();
    {
        var tx = try state.begin();
        defer tx.end();
        _ = state.tryStartAof(.immediate);
        state.setInFlightAofRewrite(.{ .pid = 123, .base_seq = 2, .origin = .manual });
    }
    for (0..2) |_| {
        const result = blk: {
            var tx = try state.begin();
            defer tx.end();
            break :blk state.reapAof();
        };
        finishAofIfCompleted(logger.logger(), &state, backend.journal(), result);
    }
    try testing.expectEqual(1, Wait.calls);
    try testing.expectEqual(3, logger.recordedEvents().len);
    try testing.expectEqual(error.AofRewriteFailed, logger.recordedEvents()[0].source.?);
    try testing.expect(!logger.recordedEvents()[0].has_trace);
    for (logger.recordedEvents()[1..]) |event| try testing.expectEqual(error.TestRewriteCompletion, event.source.?);

    backend.fail = false;
    const result = drain.run(testing.io, logger.logger(), &state, backend.journal());
    try testing.expectEqual(drain.Status.complete, result.status);
    try testing.expectEqual(error.AofRewriteFailed, result.err.?);
    try testing.expectEqual(3, logger.recordedEvents().len);
    try testing.expectEqual(1, Wait.calls);
    try testing.expect(!state.aofInProgress());

    // A new operation owns a new report claim.
    {
        var tx = try state.begin();
        defer tx.end();
        _ = state.tryStartAof(.immediate);
        state.setInFlightAofRewrite(.{ .pid = 124, .base_seq = 4, .origin = .manual });
    }
    const next_result = drain.run(testing.io, logger.logger(), &state, backend.journal());
    try testing.expectEqual(error.AofRewriteFailed, next_result.err.?);
    try testing.expectEqual(5, logger.recordedEvents().len);
    try testing.expectEqual(error.AofRewriteFailed, logger.recordedEvents()[4].source.?);
    try testing.expectEqual(2, Wait.calls);
}

test "shutdown reports child failures once and preserves abnormal exit errors" {
    const testing = std.testing;
    const drain = @import("persistence/drain.zig");
    const Wait = struct {
        var bits: u32 = 0;
        var failure: ?anyerror = null;
        fn run(_: std.posix.pid_t) anyerror!?u32 {
            if (failure) |err| return err;
            return bits;
        }
    };
    const Case = struct { bits: u32, wait_error: ?anyerror = null, expected: ?anyerror = null };
    for ([_]enum { kgc, aof }{ .kgc, .aof }) |operation| {
        for ([_]Case{
            .{ .bits = 0 },
            .{ .bits = 256, .expected = if (operation == .kgc) error.BackgroundSaveFailed else error.AofRewriteFailed },
            .{ .bits = 1792, .expected = error.ChildExitedAbnormally },
            .{ .bits = 9, .expected = error.ChildTerminatedAbnormally },
            .{ .bits = 0, .wait_error = error.NoChildProcess, .expected = error.NoChildProcess },
        }) |case| {
            Wait.bits = case.bits;
            Wait.failure = case.wait_error;
            var state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false, .process = .{ .wait_pid = Wait.run } });
            var backend = FinishRewriteJournal.init(testing.io);
            var logger = logging.TestLogger.init();
            {
                var tx = try state.begin();
                defer tx.end();
                if (operation == .kgc) {
                    _ = state.tryStartKgc(.immediate);
                    state.setInFlightKgcSave(.{ .pid = 123, .captured_change_count = 0, .origin = .manual });
                } else {
                    _ = state.tryStartAof(.immediate);
                    state.setInFlightAofRewrite(.{ .pid = 123, .base_seq = 2, .origin = .manual });
                }
            }
            const result = drain.run(testing.io, logger.logger(), &state, if (operation == .aof) backend.journal() else null);
            try testing.expectEqual(drain.Status.complete, result.status);
            try testing.expectEqual(case.expected, result.err);
            var error_count: usize = 0;
            for (logger.recordedEvents()) |event| {
                if (event.kind != .err) continue;
                error_count += 1;
                try testing.expectEqual(case.expected, event.source);
                try testing.expect(!event.has_trace);
            }
            try testing.expectEqual(@as(usize, if (case.expected == null) 0 else 1), error_count);
            try testing.expect(!state.kgcInProgress());
            try testing.expect(!state.aofInProgress());
        }
    }
}
