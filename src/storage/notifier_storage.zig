// NOTE: ============================================================================
// AOF WRITE SAFETY RULES
// ============================================================================
// AOF-backed changes must follow one flow:
// 1. The AOF record must be prepared before storage changes.
// 2. The record must be aborted if the storage change fails.
// 3. The record must be published after the storage change succeeds.
// Preparation must reserve everything needed by publish.
// A failed flush must keep the published record for retry.
// ============================================================================

const std = @import("std");
const persistence = @import("../persistence.zig");
const Storage = @import("interface.zig");
const entry = @import("../entry.zig");
const object = @import("../object.zig");
const time = @import("../time.zig");
const helpers = @import("../helpers.zig");
const PersistenceState = @import("../persistence_state.zig");
const Config = @import("../config.zig");
const DefaultStorage = @import("default_storage.zig");
const Lock = @import("../lock.zig");
const Store = @import("../store/interface.zig");

const NotifierStorage = @This();

_io: std.Io,
_allocator: std.mem.Allocator,
_inner: Storage,
// AOF is optional: write-log notifications are only sent if a journal backend is configured.
// KGC snapshotting is not routed through here: it needs a `Storage` handle to enumerate
// every key, not a per-write hook, so it lives at the `Store` level instead (see MemoryStore).
_aof: ?persistence.JournalPersistence,
// Shared across every db's NotifierStorage: the dirty count is process-wide, not per-database.
_persistence_state: *PersistenceState,
_db_index: u32,

const vtable: Storage.VTable = .{
    .acquire = acquire,
    .release = release,
    .shardIndex = shardIndex,
    .get = get,
    .put = put,
    .remove = remove,
    .getExp = getExp,
    .setExp = setExp,
    .clearExp = clearExp,
    .removeIfExpired = removeIfExpired,
    .getExpirableCount = getExpirableCount,
    .sampleExpirableKey = sampleExpirableKey,
    .tryExpireRandom = tryExpireRandom,
    .deinit = deinit,
    .size = size,
    .forEach = forEach,
};

pub fn storage(self: *NotifierStorage) Storage {
    return .{
        .ptr = self,
        .vtable = &vtable,
        ._io = self._inner._io,
        ._allocator = self._inner._allocator,
        .shard_count = self._inner.shard_count,
    };
}

pub fn init(
    io: std.Io,
    allocator: std.mem.Allocator,
    inner: Storage,
    aof: ?persistence.JournalPersistence,
    persistence_state: *PersistenceState,
    db_index: u32,
) NotifierStorage {
    return .{
        ._io = io,
        ._allocator = allocator,
        ._inner = inner,
        ._aof = aof,
        ._persistence_state = persistence_state,
        ._db_index = db_index,
    };
}

pub fn acquire(ptr: *anyopaque, scope: Storage.Scope) anyerror!void {
    const self: *NotifierStorage = @ptrCast(@alignCast(ptr));
    return self._inner.vtable.acquire(self._inner.ptr, scope);
}

pub fn release(ptr: *anyopaque, scope: Storage.Scope) void {
    const self: *NotifierStorage = @ptrCast(@alignCast(ptr));
    self._inner.vtable.release(self._inner.ptr, scope);
}

pub fn shardIndex(ptr: *anyopaque, key: []const u8) usize {
    const self: *NotifierStorage = @ptrCast(@alignCast(ptr));
    return self._inner.shardIndex(key);
}

// TODO: Figure out do we need to clean up our own or not here
pub fn deinit(ptr: *anyopaque) void {
    const self: *NotifierStorage = @ptrCast(@alignCast(ptr));
    return self._inner.deinit();
}

pub fn get(ptr: *anyopaque, key: []const u8) anyerror!?entry.Object {
    const self: *NotifierStorage = @ptrCast(@alignCast(ptr));
    if (self._aof) |aof| {
        const maybe_exp = try self._inner.vtable.getExp(self._inner.ptr, key);
        if (maybe_exp) |exp| {
            if (time.isPastTime(self._inner._io, exp.expires_at)) {
                var aof_tx = try aof.begin();
                defer aof_tx.end();

                var record = try aof.prepareRecord(.{
                    .remove = .{ .db_index = self._db_index, .key = key },
                });
                errdefer record.abort();

                const is_removed = try self._inner.vtable.removeIfExpired(self._inner.ptr, key);
                if (is_removed) {
                    self._persistence_state.recordChange();
                    record.publish();
                    try aof.flush(time.nowMs(self._io), .{ .mode = .if_required });
                    return null;
                }

                record.abort();
            }
        }

        return self._inner.vtable.get(self._inner.ptr, key);
    }

    const is_removed = try self._inner.vtable.removeIfExpired(self._inner.ptr, key);
    if (is_removed) self._persistence_state.recordChange();

    return self._inner.vtable.get(self._inner.ptr, key);
}

pub fn put(ptr: *anyopaque, key: []const u8, value: object.Object, options: Storage.PutOptions) anyerror!entry.Object {
    const self: *NotifierStorage = @ptrCast(@alignCast(ptr));

    if (self._aof) |aof| {
        // Use the explicit expiration, or preserve the current one for KEEPTTL.
        const expires_at: ?time.UnixMs = if (options.expires_at) |exp|
            exp
        else if (options.keepttl) blk: {
            const maybe_exp = try self._inner.vtable.getExp(self._inner.ptr, key);
            break :blk if (maybe_exp) |exp| exp.expires_at else null;
        } else null;

        var aof_tx = try aof.begin();
        defer aof_tx.end();

        var record = try aof.prepareRecord(.{ .put = .{
            .db_index = self._db_index,
            .key = key,
            .value = value,
            .expires_at = expires_at,
        } });
        errdefer record.abort();

        const result = try self._inner.vtable.put(self._inner.ptr, key, value, options);
        self._persistence_state.recordChange();
        record.publish();
        try aof.flush(time.nowMs(self._io), .{ .mode = .if_required });
        return result;
    }

    const result = try self._inner.vtable.put(self._inner.ptr, key, value, options);
    self._persistence_state.recordChange();
    return result;
}

// remove returns void meaning it cannot say if anything was actually deleted.
// DEL for a missing key gets journaled too. DEL on missing key is idempotent on replay. We have to accept this
// TODO: make report whether or not if removed something or not.
pub fn remove(ptr: *anyopaque, key: []const u8) anyerror!void {
    const self: *NotifierStorage = @ptrCast(@alignCast(ptr));

    if (self._aof) |aof| {
        var aof_tx = try aof.begin();
        defer aof_tx.end();

        var record = try aof.prepareRecord(.{
            .remove = .{ .db_index = self._db_index, .key = key },
        });
        errdefer record.abort();

        try self._inner.vtable.remove(self._inner.ptr, key);
        self._persistence_state.recordChange();
        record.publish();
        try aof.flush(time.nowMs(self._io), .{ .mode = .if_required });
        return;
    }

    try self._inner.vtable.remove(self._inner.ptr, key);
    self._persistence_state.recordChange();
}

pub fn removeIfExpired(ptr: *anyopaque, key: []const u8) anyerror!bool {
    const self: *NotifierStorage = @ptrCast(@alignCast(ptr));
    return self._inner.vtable.removeIfExpired(self._inner.ptr, key);
}

pub fn getExp(ptr: *anyopaque, key: []const u8) anyerror!?entry.ObjectExpiration {
    const self: *NotifierStorage = @ptrCast(@alignCast(ptr));
    return self._inner.vtable.getExp(self._inner.ptr, key);
}

// TODO: setExp doesn't journal. Harmless today since no command reaches this
// without also writing a value; EXPIRE/PERSIST/GETEX will need to journal
// from here once they exist.
pub fn setExp(ptr: *anyopaque, key: []const u8, exp: ?time.UnixMs) anyerror!entry.ObjectExpiration {
    const self: *NotifierStorage = @ptrCast(@alignCast(ptr));
    return self._inner.vtable.setExp(self._inner.ptr, key, exp);
}

pub fn tryExpireRandom(ptr: *anyopaque, scope: Storage.Scope) anyerror!?[]const u8 {
    const self: *NotifierStorage = @ptrCast(@alignCast(ptr));

    if (self._aof) |aof| {
        const maybe_key = try self._inner.vtable.sampleExpirableKey(self._inner.ptr, scope);
        const key = maybe_key orelse return null;
        errdefer self._allocator.free(key);

        var aof_tx = try aof.begin();
        defer aof_tx.end();

        var record = try aof.prepareRecord(.{
            .remove = .{
                .key = key,
                .db_index = self._db_index,
            },
        });
        errdefer record.abort();

        const is_removed = try self._inner.vtable.removeIfExpired(self._inner.ptr, key);
        if (!is_removed) {
            record.abort();
            self._allocator.free(key);
            return null;
        }

        self._persistence_state.recordChange();
        record.publish();
        try aof.flush(time.nowMs(self._io), .{ .mode = .if_required });
        return key;
    }

    const maybe_key = try self._inner.vtable.tryExpireRandom(self._inner.ptr, scope);
    if (maybe_key != null) self._persistence_state.recordChange();

    return maybe_key;
}

pub fn getExpirableCount(ptr: *anyopaque, scope: Storage.Scope) Storage.CountError!u32 {
    const self: *NotifierStorage = @ptrCast(@alignCast(ptr));
    return self._inner.vtable.getExpirableCount(self._inner.ptr, scope);
}

pub fn sampleExpirableKey(ptr: *anyopaque, scope: Storage.Scope) anyerror!?[]const u8 {
    const self: *NotifierStorage = @ptrCast(@alignCast(ptr));
    return self._inner.vtable.sampleExpirableKey(self._inner.ptr, scope);
}

// TODO: same gap as setExp. PERSIST will need to journal from here.
pub fn clearExp(ptr: *anyopaque, key: []const u8) anyerror!void {
    const self: *NotifierStorage = @ptrCast(@alignCast(ptr));
    return self._inner.vtable.clearExp(self._inner.ptr, key);
}

pub fn size(ptr: *anyopaque) Storage.CountError!u32 {
    const self: *NotifierStorage = @ptrCast(@alignCast(ptr));
    return self._inner.vtable.size(self._inner.ptr);
}

pub fn forEach(ptr: *anyopaque, ctx: *anyopaque, visit: Storage.Visitor) anyerror!void {
    const self: *NotifierStorage = @ptrCast(@alignCast(ptr));
    return self._inner.vtable.forEach(self._inner.ptr, ctx, visit);
}

test "storage rejects transactions from another database or its notifier" {
    const testing = std.testing;
    var backend = DefaultStorage.init(testing.io, testing.allocator);
    const inner = backend.storage();
    var state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var notifier = NotifierStorage.init(testing.io, testing.allocator, inner, null, &state, 0);
    const wrapped = notifier.storage();
    defer wrapped.deinit();

    {
        var tx = try wrapped.begin("key");
        defer tx.end();

        try testing.expectError(error.TransactionMismatch, inner.put(&tx, "key", .{ .string = "value" }, .{ .expires_at = null }));
        try testing.expectError(error.TransactionMismatch, wrapped.put(&tx, "other-key", .{ .string = "value" }, .{ .expires_at = null }));
        try testing.expect(try wrapped.get(&tx, "key") == null);
    }

    {
        var tx = try wrapped.beginShard(0);
        defer tx.end();
        try testing.expectError(error.TransactionMismatch, inner.get(&tx, "key"));
        try testing.expectError(error.TransactionMismatch, inner.getExpirableCount(&tx));
    }

    var tx = try inner.beginAll();
    defer tx.end();
    try testing.expectError(error.TransactionMismatch, wrapped.size(&tx));

    var other_backend = DefaultStorage.init(testing.io, testing.allocator);
    const other = other_backend.storage();
    defer other.deinit();
    try testing.expectError(error.TransactionMismatch, other.size(&tx));
}

test "put increments the persistence change count" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var notifier = NotifierStorage.init(testing.io, testing.allocator, backend.storage(), null, &persistence_state, 0);
    var wrapped = notifier.storage();
    defer wrapped.deinit();

    var tx = try wrapped.begin("foo");
    defer tx.end();

    _ = try wrapped.put(&tx, "foo", .{ .string = "bar" }, .{ .expires_at = null });

    try testing.expectEqual(1, persistence_state.captureSnapshotChangeCount());
}

test "remove increments the persistence change count" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var notifier = NotifierStorage.init(testing.io, testing.allocator, backend.storage(), null, &persistence_state, 0);
    var wrapped = notifier.storage();
    defer wrapped.deinit();

    var tx = try wrapped.begin("foo");
    defer tx.end();

    _ = try wrapped.put(&tx, "foo", .{ .string = "bar" }, .{ .expires_at = null });
    try wrapped.remove(&tx, "foo");

    try testing.expectEqual(2, persistence_state.captureSnapshotChangeCount());
}

test "a lazy-expiration removal during get increments the persistence change count" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var notifier = NotifierStorage.init(testing.io, testing.allocator, backend.storage(), null, &persistence_state, 0);
    var wrapped = notifier.storage();
    defer wrapped.deinit();

    var tx = try wrapped.begin("expired");
    defer tx.end();

    _ = try wrapped.put(&tx, "expired", .{ .string = "value" }, .{
        .expires_at = time.nowMs(testing.io) - 1,
    });
    try testing.expectEqual(1, persistence_state.captureSnapshotChangeCount());

    try testing.expect(try wrapped.get(&tx, "expired") == null);

    try testing.expectEqual(2, persistence_state.captureSnapshotChangeCount());
}

const FailingJournal = struct {
    lock: Lock,

    fn init(io: std.Io) FailingJournal {
        return .{ .lock = Lock.init(io) };
    }

    const journal_vtable: persistence.JournalPersistence.VTable = .{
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
        .deinit = journalDeinit,
    };

    fn journal(self: *FailingJournal) persistence.JournalPersistence {
        return .{ .ptr = self, .vtable = &journal_vtable, ._lock = &self.lock };
    }

    fn prepareRecord(_: *anyopaque, _: persistence.JournalPersistence.WriteEvent) anyerror!persistence.JournalPersistence.Record {
        return error.TestPrepareRecord;
    }

    fn flush(_: *anyopaque, _: i64, _: persistence.JournalPersistence.FlushOptions) anyerror!void {}
    fn bgRewrite(_: *anyopaque, _: []const Storage.AllTx, _: Store.TriggerOrigin) anyerror!PersistenceState.BackgroundStartOutcome {
        return .started;
    }
    fn dispatchPendingRewrite(_: *anyopaque, _: []const Storage.AllTx) anyerror!bool {
        return false;
    }
    fn dueForRewrite(_: *anyopaque, _: Config) anyerror!bool {
        return false;
    }
    fn finishRewrite(_: *anyopaque, _: PersistenceState.ReapResult) anyerror!void {}
    fn getRewriteResolution(_: *anyopaque) persistence.JournalPersistence.RewriteResolution {
        return .none;
    }
    fn beginLoading(_: *anyopaque) void {}
    fn endLoading(_: *anyopaque) void {}
    fn reconcile(_: *anyopaque, _: std.Io, _: std.mem.Allocator, _: std.Io.Dir, _: []const u8, _: ?persistence.AofManifest.Manifest) anyerror!void {}
    fn journalDeinit(_: *anyopaque) anyerror!void {}
};

test "a journal that fails to record a write fails the put" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var failing_journal = FailingJournal.init(testing.io);
    var notifier = NotifierStorage.init(
        testing.io,
        testing.allocator,
        backend.storage(),
        failing_journal.journal(),
        &persistence_state,
        0,
    );
    var wrapped = notifier.storage();
    defer wrapped.deinit();

    var tx = try wrapped.begin("foo");
    defer tx.end();

    try testing.expectError(error.TestPrepareRecord, wrapped.put(&tx, "foo", .{ .string = "bar" }, .{ .expires_at = null }));
    try testing.expect(try wrapped.get(&tx, "foo") == null);
    try testing.expectEqual(0, persistence_state.captureSnapshotChangeCount());
}

test "a journal preparation failure leaves a removed key unchanged" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var inner = backend.storage();
    {
        var tx = try inner.begin("foo");
        defer tx.end();
        _ = try inner.put(&tx, "foo", .{ .string = "bar" }, .{ .expires_at = null });
    }

    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var failing_journal = FailingJournal.init(testing.io);
    var notifier = NotifierStorage.init(testing.io, testing.allocator, inner, failing_journal.journal(), &persistence_state, 0);
    var wrapped = notifier.storage();
    defer wrapped.deinit();

    var tx = try wrapped.begin("foo");
    defer tx.end();

    try testing.expectError(error.TestPrepareRecord, wrapped.remove(&tx, "foo"));
    try testing.expect((try wrapped.get(&tx, "foo")) != null);
    try testing.expectEqual(0, persistence_state.captureSnapshotChangeCount());
}

test "a journal preparation failure leaves a lazy-expired key stored" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var inner = backend.storage();
    {
        var tx = try inner.begin("expired");
        defer tx.end();
        _ = try inner.put(&tx, "expired", .{ .string = "value" }, .{
            .expires_at = time.nowMs(testing.io) - 1,
        });
    }

    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var failing_journal = FailingJournal.init(testing.io);
    var notifier = NotifierStorage.init(testing.io, testing.allocator, inner, failing_journal.journal(), &persistence_state, 0);
    var wrapped = notifier.storage();
    defer wrapped.deinit();

    var tx = try wrapped.beginAll();
    defer tx.end();

    try testing.expectError(error.TestPrepareRecord, wrapped.get(&tx, "expired"));
    try testing.expectEqual(1, try wrapped.size(&tx));
    try testing.expectEqual(1, try wrapped.getExpirableCount(&tx));
    try testing.expectEqual(0, persistence_state.captureSnapshotChangeCount());
}

test "a journal preparation failure leaves an active-expiration key stored" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var inner = backend.storage();
    {
        var tx = try inner.begin("expired");
        defer tx.end();
        _ = try inner.put(&tx, "expired", .{ .string = "value" }, .{
            .expires_at = time.nowMs(testing.io) - 1,
        });
    }

    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var failing_journal = FailingJournal.init(testing.io);
    var notifier = NotifierStorage.init(testing.io, testing.allocator, inner, failing_journal.journal(), &persistence_state, 0);
    var wrapped = notifier.storage();
    defer wrapped.deinit();

    var tx = try wrapped.beginAll();
    defer tx.end();

    try testing.expectError(error.TestPrepareRecord, wrapped.tryExpireRandom(&tx));
    try testing.expectEqual(1, try wrapped.size(&tx));
    try testing.expectEqual(1, try wrapped.getExpirableCount(&tx));
    try testing.expectEqual(0, persistence_state.captureSnapshotChangeCount());
}

test "a journal preparation failure leaves a lazily expired key unchanged" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var inner = backend.storage();
    {
        var tx = try inner.begin("expired");
        defer tx.end();
        _ = try inner.put(&tx, "expired", .{ .string = "value" }, .{
            .expires_at = time.nowMs(testing.io) - 1,
        });
    }

    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var failing_journal = FailingJournal.init(testing.io);
    var notifier = NotifierStorage.init(testing.io, testing.allocator, inner, failing_journal.journal(), &persistence_state, 0);
    var wrapped = notifier.storage();
    defer wrapped.deinit();

    var tx = try wrapped.beginAll();
    defer tx.end();

    try testing.expectError(error.TestPrepareRecord, wrapped.get(&tx, "expired"));
    try testing.expectEqual(1, try wrapped.size(&tx));
    try testing.expectEqual(1, try wrapped.getExpirableCount(&tx));
    try testing.expectEqual(0, persistence_state.captureSnapshotChangeCount());
}

test "shard maintenance keeps the expired key when journal preparation fails" {
    const storage_module = @import("../storage.zig");
    const testing = std.testing;
    var backend = try storage_module.ConcurrentStorage.init(testing.io, testing.allocator, 3);
    const inner = backend.storage();
    var state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var journal = FailingJournal.init(testing.io);
    var notifier = NotifierStorage.init(testing.io, testing.allocator, inner, journal.journal(), &state, 0);
    const wrapped = notifier.storage();
    defer wrapped.deinit();

    {
        var tx = try inner.begin("expired");
        defer tx.end();
        _ = try inner.put(&tx, "expired", .{ .string = "value" }, .{ .expires_at = 0 });
    }

    try testing.expectEqual(inner.shard_count, wrapped.shard_count);
    var tx = try wrapped.beginShard(wrapped.shardIndex("expired"));
    defer tx.end();
    try testing.expectError(error.TestPrepareRecord, wrapped.tryExpireRandom(&tx));
    try testing.expectEqual(1, try wrapped.getExpirableCount(&tx));
    try testing.expectEqual(0, state.captureSnapshotChangeCount());
}

test "shard transactions reject outside writes before preparing a journal record" {
    const storage_module = @import("../storage.zig");
    const testing = std.testing;
    var backend = try storage_module.ConcurrentStorage.init(testing.io, testing.allocator, 3);
    var state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var journal = FailingJournal.init(testing.io);
    var notifier = NotifierStorage.init(testing.io, testing.allocator, backend.storage(), journal.journal(), &state, 0);
    const wrapped = notifier.storage();
    defer wrapped.deinit();

    const shard = wrapped.shardIndex("key");
    {
        var outside = try wrapped.beginShards(&.{ (shard + 1) % 3, (shard + 2) % 3 });
        defer outside.end();
        try testing.expectError(error.TransactionMismatch, wrapped.put(&outside, "key", .{ .string = "value" }, .{ .expires_at = null }));
        try testing.expectError(error.TransactionMismatch, wrapped.remove(&outside, "key"));
    }

    var inside = try wrapped.beginShards(&.{ shard, (shard + 1) % 3 });
    defer inside.end();
    try testing.expectError(error.TestPrepareRecord, wrapped.put(&inside, "key", .{ .string = "value" }, .{ .expires_at = null }));
    try testing.expect(try wrapped.get(&inside, "key") == null);
    try testing.expectEqual(0, state.captureSnapshotChangeCount());
}

test "a journal preparation failure leaves an actively expired key unchanged" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var inner = backend.storage();
    {
        var tx = try inner.begin("expired");
        defer tx.end();
        _ = try inner.put(&tx, "expired", .{ .string = "value" }, .{
            .expires_at = time.nowMs(testing.io) - 1,
        });
    }

    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var failing_journal = FailingJournal.init(testing.io);
    var notifier = NotifierStorage.init(testing.io, testing.allocator, inner, failing_journal.journal(), &persistence_state, 0);
    var wrapped = notifier.storage();
    defer wrapped.deinit();

    var tx = try wrapped.beginAll();
    defer tx.end();

    try testing.expectError(error.TestPrepareRecord, wrapped.tryExpireRandom(&tx));
    try testing.expectEqual(1, try wrapped.size(&tx));
    try testing.expectEqual(1, try wrapped.getExpirableCount(&tx));
    try testing.expectEqual(0, persistence_state.captureSnapshotChangeCount());
}

test "a read that finds no expired key does not increment the dirty count" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var notifier = NotifierStorage.init(
        testing.io,
        testing.allocator,
        backend.storage(),
        null,
        &persistence_state,
        0,
    );
    var wrapped = notifier.storage();
    defer wrapped.deinit();

    var tx = try wrapped.begin("foo");
    defer tx.end();

    _ = try wrapped.put(&tx, "foo", .{ .string = "bar" }, .{ .expires_at = null });
    try testing.expectEqual(1, persistence_state.captureSnapshotChangeCount());

    _ = try wrapped.get(&tx, "foo");

    try testing.expectEqual(1, persistence_state.captureSnapshotChangeCount());
}

const RecordingJournal = struct {
    lock: Lock,
    last_event: ?persistence.JournalPersistence.WriteEvent = null,
    publish_count: usize = 0,
    flush_count: usize = 0,
    abort_count: usize = 0,
    published_at_flush: usize = 0,
    last_flush_mode: ?persistence.JournalPersistence.FlushMode = null,
    fail_flush: bool = false,

    fn init(io: std.Io) RecordingJournal {
        return .{ .lock = Lock.init(io) };
    }

    const journal_vtable: persistence.JournalPersistence.VTable = .{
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
        .deinit = journalDeinit,
    };

    fn journal(self: *RecordingJournal) persistence.JournalPersistence {
        return .{ .ptr = self, .vtable = &journal_vtable, ._lock = &self.lock };
    }

    fn publishRecord(ptr: *anyopaque, event: persistence.JournalPersistence.WriteEvent) void {
        const self: *RecordingJournal = @ptrCast(@alignCast(ptr));
        self.last_event = event;
        self.publish_count += 1;
    }

    fn prepareRecord(ptr: *anyopaque, event: persistence.JournalPersistence.WriteEvent) anyerror!persistence.JournalPersistence.Record {
        return persistence.JournalPersistence.Record.init(ptr, event, publishRecord, abortRecord);
    }

    fn abortRecord(ptr: *anyopaque, _: persistence.JournalPersistence.WriteEvent) void {
        const self: *RecordingJournal = @ptrCast(@alignCast(ptr));
        self.abort_count += 1;
    }

    fn flush(ptr: *anyopaque, _: i64, options: persistence.JournalPersistence.FlushOptions) anyerror!void {
        const self: *RecordingJournal = @ptrCast(@alignCast(ptr));
        self.flush_count += 1;
        self.published_at_flush = self.publish_count;
        self.last_flush_mode = options.mode;
        if (self.fail_flush) return error.TestFlushSource;
    }
    fn bgRewrite(_: *anyopaque, _: []const Storage.AllTx, _: Store.TriggerOrigin) anyerror!PersistenceState.BackgroundStartOutcome {
        return .started;
    }
    fn dispatchPendingRewrite(_: *anyopaque, _: []const Storage.AllTx) anyerror!bool {
        return false;
    }
    fn dueForRewrite(_: *anyopaque, _: Config) anyerror!bool {
        return false;
    }
    fn finishRewrite(_: *anyopaque, _: PersistenceState.ReapResult) anyerror!void {}
    fn getRewriteResolution(_: *anyopaque) persistence.JournalPersistence.RewriteResolution {
        return .none;
    }
    fn beginLoading(_: *anyopaque) void {}
    fn endLoading(_: *anyopaque) void {}
    fn reconcile(_: *anyopaque, _: std.Io, _: std.mem.Allocator, _: std.Io.Dir, _: []const u8, _: ?persistence.AofManifest.Manifest) anyerror!void {}
    fn journalDeinit(_: *anyopaque) anyerror!void {}
};

test "mutations request a required flush after publication and stay applied on flush failure" {
    const testing = std.testing;
    const Mutation = enum {
        put,
        remove,
        lazy_expiration,
        active_expiration,

        fn apply(self: @This(), wrapped: Storage, tx: *const Storage.AllTx) !void {
            switch (self) {
                .put => _ = try wrapped.put(tx, "foo", .{ .string = "bar" }, .{ .expires_at = null }),
                .remove => try wrapped.remove(tx, "foo"),
                .lazy_expiration => try testing.expect(try wrapped.get(tx, "foo") == null),
                .active_expiration => {
                    const removed_key = try wrapped.tryExpireRandom(tx);
                    defer if (removed_key) |key| testing.allocator.free(key);
                    try testing.expect(removed_key != null);
                    try testing.expectEqualStrings("foo", removed_key.?);
                },
            }
        }
    };

    const mutations = [_]Mutation{ .put, .remove, .lazy_expiration, .active_expiration };
    for (mutations) |mutation| {
        for ([_]bool{ false, true }) |fail_flush| {
            var backend = DefaultStorage.init(testing.io, testing.allocator);
            const inner = backend.storage();
            var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
            var recording_journal = RecordingJournal.init(testing.io);
            recording_journal.fail_flush = fail_flush;
            var notifier = NotifierStorage.init(testing.io, testing.allocator, inner, recording_journal.journal(), &persistence_state, 0);
            const wrapped = notifier.storage();
            defer wrapped.deinit();

            const expires_at: ?time.UnixMs = switch (mutation) {
                .lazy_expiration, .active_expiration => time.nowMs(testing.io) - 1,
                .put, .remove => null,
            };
            {
                var seed = try inner.begin("foo");
                defer seed.end();
                _ = try inner.put(&seed, "foo", .{ .string = "old" }, .{ .expires_at = expires_at });
            }

            {
                var tx = try wrapped.beginAll();
                defer tx.end();

                if (fail_flush) {
                    try testing.expectError(error.TestFlushSource, mutation.apply(wrapped, &tx));
                } else {
                    try mutation.apply(wrapped, &tx);
                }
            }

            try testing.expectEqual(1, persistence_state.captureSnapshotChangeCount());
            try testing.expectEqual(1, recording_journal.publish_count);
            try testing.expectEqual(1, recording_journal.flush_count);
            try testing.expectEqual(1, recording_journal.published_at_flush);
            try testing.expectEqual(0, recording_journal.abort_count);
            try testing.expectEqual(.if_required, recording_journal.last_flush_mode.?);

            var stored_tx = try inner.beginAll();
            defer stored_tx.end();
            if (mutation == .put) {
                const stored = (try inner.get(&stored_tx, "foo")).?;
                try testing.expectEqualStrings("bar", stored.value.string);
            } else {
                try testing.expectEqual(0, try inner.size(&stored_tx));
                try testing.expectEqual(0, try inner.getExpirableCount(&stored_tx));
            }
        }
    }
}

test "KEEPTTL over an existing expiry journals the existing absolute expiry" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var recording_journal = RecordingJournal.init(testing.io);
    var notifier = NotifierStorage.init(
        testing.io,
        testing.allocator,
        backend.storage(),
        recording_journal.journal(),
        &persistence_state,
        0,
    );
    var wrapped = notifier.storage();
    defer wrapped.deinit();

    var tx = try wrapped.begin("k");
    defer tx.end();

    const expires_at = time.nowMs(testing.io) + 100_000;
    _ = try wrapped.put(&tx, "k", .{ .string = "v1" }, .{ .expires_at = expires_at });
    _ = try wrapped.put(&tx, "k", .{ .string = "v2" }, .{ .expires_at = null, .keepttl = true });

    switch (recording_journal.last_event.?) {
        .put => |put_event| try testing.expectEqual(expires_at, put_event.expires_at),
        else => return error.TestUnexpectedResult,
    }
}

test "remove journals a DEL" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var recording_journal = RecordingJournal.init(testing.io);
    var notifier = NotifierStorage.init(
        testing.io,
        testing.allocator,
        backend.storage(),
        recording_journal.journal(),
        &persistence_state,
        0,
    );
    var wrapped = notifier.storage();
    defer wrapped.deinit();

    var tx = try wrapped.begin("foo");
    defer tx.end();

    _ = try wrapped.put(&tx, "foo", .{ .string = "bar" }, .{ .expires_at = null });
    try wrapped.remove(&tx, "foo");

    switch (recording_journal.last_event.?) {
        .remove => |remove_event| try testing.expectEqualStrings("foo", remove_event.key),
        else => return error.TestUnexpectedResult,
    }
}

test "an active-expiration removal journals a DEL and increments the dirty count" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var recording_journal = RecordingJournal.init(testing.io);
    var notifier = NotifierStorage.init(
        testing.io,
        testing.allocator,
        backend.storage(),
        recording_journal.journal(),
        &persistence_state,
        0,
    );
    var wrapped = notifier.storage();
    defer wrapped.deinit();

    var tx = try wrapped.beginAll();
    defer tx.end();

    _ = try wrapped.put(&tx, "expired", .{ .string = "value" }, .{
        .expires_at = time.nowMs(testing.io) - 1,
    });
    try testing.expectEqual(1, persistence_state.captureSnapshotChangeCount());

    const removed_key = try wrapped.tryExpireRandom(&tx);
    try testing.expect(removed_key != null);
    defer testing.allocator.free(removed_key.?);

    try testing.expectEqual(2, persistence_state.captureSnapshotChangeCount());

    switch (recording_journal.last_event.?) {
        .remove => |remove_event| try testing.expectEqualStrings("expired", remove_event.key),
        else => return error.TestUnexpectedResult,
    }
}

test "reading and sampling a live key do not publish or flush another record" {
    const testing = std.testing;

    var backend = DefaultStorage.init(testing.io, testing.allocator);
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var recording_journal = RecordingJournal.init(testing.io);
    var notifier = NotifierStorage.init(
        testing.io,
        testing.allocator,
        backend.storage(),
        recording_journal.journal(),
        &persistence_state,
        0,
    );
    var wrapped = notifier.storage();
    defer wrapped.deinit();

    var tx = try wrapped.beginAll();
    defer tx.end();

    _ = try wrapped.put(&tx, "alive", .{ .string = "value" }, .{
        .expires_at = time.nowMs(testing.io) + 100_000,
    });
    try testing.expectEqual(1, persistence_state.captureSnapshotChangeCount());

    try testing.expect(try wrapped.get(&tx, "alive") != null);
    const removed_key = try wrapped.tryExpireRandom(&tx);
    try testing.expect(removed_key == null);

    try testing.expectEqual(1, persistence_state.captureSnapshotChangeCount());
    try testing.expectEqual(1, recording_journal.publish_count);
    try testing.expectEqual(1, recording_journal.flush_count);
    switch (recording_journal.last_event.?) {
        .put => {},
        .remove => return error.TestUnexpectedResult,
    }
}
