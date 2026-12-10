// TODO: Refactor: This file could become a dumping ground
// research what is the idiomatic Zig way of doing this type of stuff
const std = @import("std");
const commander = @import("../commander.zig");
const CommandFrame = @import("../protocol/command_frame.zig");
const store = @import("../store.zig");
const connection = @import("../connection.zig");
const ClientState = connection.ClientState;
const DefaultStorage = @import("../storage/default_storage.zig");
const persistence = @import("../persistence.zig");
const PersistenceState = @import("../persistence_state.zig");

pub fn executeWithMemoryStore(command: commander.Commander) anyerror!commander.Commander.Result {
    const testing = std.testing;
    defer command.deinit();

    var default_storage = DefaultStorage.init(testing.io, testing.allocator);
    // The literal path has the required extension, so init cannot fail.
    var persistence_state = PersistenceState.init(testing.io, .{ .mutual_exclusive = false });
    var kgc_backend = persistence.KgcPersistence.init(testing.io, testing.allocator, &persistence_state, "test.kgc") catch unreachable;
    var memory_store = store.MemoryStore.init(testing.allocator, &.{default_storage.storage()}, kgc_backend.snapshot(), null);
    var data_store = memory_store.store();
    defer data_store.deinit();
    var client_state = ClientState.init(.detached);
    defer client_state.deinit();

    return command.execute(testing.io, &data_store, &client_state);
}

pub fn initCommand(allocator: std.mem.Allocator, frame: CommandFrame) commander.Error!commander.Commander {
    return commander.init(allocator, frame);
}
