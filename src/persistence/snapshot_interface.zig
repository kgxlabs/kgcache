const Storage = @import("../storage/interface.zig");
const Store = @import("../store/interface.zig");
const PersistenceState = @import("../persistence_state.zig");

const SnapshotPersistence = @This();

ptr: *anyopaque,
vtable: *const VTable,

pub const Error = error{SaveAlreadyInProgress};

pub const VTable = struct {
    save: *const fn (*anyopaque, sessions: []const Storage.AllTx) anyerror!void,
    bgsave: *const fn (*anyopaque, sessions: []const Storage.AllTx, origin: Store.TriggerOrigin) anyerror!PersistenceState.BackgroundStartOutcome,
    dispatchPendingSave: *const fn (*anyopaque, sessions: []const Storage.AllTx) anyerror!bool,
    load: *const fn (*anyopaque, storages: []const Storage) anyerror!void,
};

pub fn save(self: SnapshotPersistence, sessions: []const Storage.AllTx) anyerror!void {
    return self.vtable.save(self.ptr, sessions);
}

pub fn bgsave(self: SnapshotPersistence, sessions: []const Storage.AllTx, origin: Store.TriggerOrigin) anyerror!PersistenceState.BackgroundStartOutcome {
    return self.vtable.bgsave(self.ptr, sessions, origin);
}

pub fn dispatchPendingSave(self: SnapshotPersistence, sessions: []const Storage.AllTx) anyerror!bool {
    return self.vtable.dispatchPendingSave(self.ptr, sessions);
}

pub fn load(self: SnapshotPersistence, storages: []const Storage) anyerror!void {
    return self.vtable.load(self.ptr, storages);
}
