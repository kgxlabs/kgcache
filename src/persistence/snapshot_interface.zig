const Storage = @import("../storage/interface.zig");
const Store = @import("../store/interface.zig");
const PersistenceState = @import("../persistence_state.zig");

const SnapshotPersistence = @This();

ptr: *anyopaque,
vtable: *const VTable,

pub const Error = error{SaveAlreadyInProgress};

pub const VTable = struct {
    save: *const fn (*anyopaque, storage_txs: []const Storage.AllTx) anyerror!void,
    bgsave: *const fn (*anyopaque, storage_txs: []const Storage.AllTx, origin: Store.TriggerOrigin) anyerror!PersistenceState.BackgroundStartOutcome,
    dispatchPendingSave: *const fn (*anyopaque, storage_txs: []const Storage.AllTx) anyerror!bool,
    load: *const fn (*anyopaque, storages: []const Storage) anyerror!void,
};

pub fn save(self: SnapshotPersistence, storage_txs: []const Storage.AllTx) anyerror!void {
    return self.vtable.save(self.ptr, storage_txs);
}

pub fn bgsave(self: SnapshotPersistence, storage_txs: []const Storage.AllTx, origin: Store.TriggerOrigin) anyerror!PersistenceState.BackgroundStartOutcome {
    return self.vtable.bgsave(self.ptr, storage_txs, origin);
}

pub fn dispatchPendingSave(self: SnapshotPersistence, storage_txs: []const Storage.AllTx) anyerror!bool {
    return self.vtable.dispatchPendingSave(self.ptr, storage_txs);
}

pub fn load(self: SnapshotPersistence, storages: []const Storage) anyerror!void {
    return self.vtable.load(self.ptr, storages);
}
