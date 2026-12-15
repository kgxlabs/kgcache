const std = @import("std");
const application = @import("application");
const posix = std.posix;
const testing = std.testing;
const Logger = application.logging.Logger;

fn pipeAction() posix.Sigaction {
    var action: posix.Sigaction = undefined;
    posix.sigaction(.PIPE, null, &action);
    return action;
}

fn runInDirectory(dir: [:0]const u8, logger: Logger, options: application.Options) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const args = [_][*:0]const u8{ "kgcache", "--dir", dir.ptr, "--databases", "1" };
    try application.run(.{
        .minimal = .{ .args = .{ .vector = &args }, .environ = .empty },
        .arena = &arena,
        .gpa = testing.allocator,
        .io = testing.io,
        .environ_map = undefined,
        .preopens = undefined,
    }, logger, options);
}

test "SIGPIPE is ignored during server creation and the previous action survives creation failure" {
    const Observer = struct {
        saw_ignored: bool = false,

        fn log(_: *anyopaque, _: Logger.Level, _: []const u8) void {}

        fn err(ptr: *anyopaque, message: []const u8, _: anyerror, _: Logger.ErrorTrace) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (std.mem.eql(u8, message, "server: cannot prepare persistence directory")) {
                self.saw_ignored = pipeAction().handler.handler == posix.SIG.IGN;
            }
        }

        fn previousHandler(_: posix.SIG) callconv(.c) void {}
    };
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, .INT);
    const previous: posix.Sigaction = .{
        .handler = .{ .handler = Observer.previousHandler },
        .mask = mask,
        .flags = posix.SA.RESTART,
    };
    var runtime_action: posix.Sigaction = undefined;
    posix.sigaction(.PIPE, &previous, &runtime_action);
    defer posix.sigaction(.PIPE, &runtime_action, null);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const missing = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/missing", .{tmp.sub_path}, 0);
    defer testing.allocator.free(missing);
    var observer: Observer = .{};
    const logger: Logger = .{ .ptr = &observer, .vtable = &.{ .log = Observer.log, .err = Observer.err } };
    try testing.expectError(error.FileNotFound, runInDirectory(missing, logger, .{}));
    try testing.expect(observer.saw_ignored);
    const restored = pipeAction();
    try testing.expectEqual(previous.handler.handler, restored.handler.handler);
    try testing.expect(posix.sigismember(&restored.mask, .INT));
    try testing.expect(restored.flags & posix.SA.RESTART != 0);
}

test "SIGPIPE protection survives a broken socket write during cleanup and restores the runtime handler" {
    const Probe = struct {
        write_result: anyerror!void = error.DrainHookSkipped,

        fn configure(_: *anyopaque, _: *application.Server) !void {
            try testing.expectEqual(posix.SIG.IGN, pipeAction().handler.handler);
            return error.TestSetupFailure;
        }

        fn draining(ptr: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.write_result = checkBrokenWrite();
        }
    };
    const runtime_action = pipeAction();
    var pipe_mask = posix.sigemptyset();
    posix.sigaddset(&pipe_mask, .PIPE);
    var previous_mask: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.UNBLOCK, &pipe_mask, &previous_mask);
    defer posix.sigprocmask(posix.SIG.SETMASK, &previous_mask, null);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path}, 0);
    defer testing.allocator.free(dir);
    var probe: Probe = .{};
    try testing.expectError(error.TestSetupFailure, runInDirectory(dir, application.logging.NoopLogger.logger(), .{
        .configure_server = .{ .context = &probe, .configure = Probe.configure },
        .lifecycle_hooks = .{ .context = &probe, .on_persistence_draining = Probe.draining },
    }));
    try probe.write_result;
    try testing.expectEqual(runtime_action.handler.handler, pipeAction().handler.handler);
}

fn checkBrokenWrite() !void {
    var sockets: [2]posix.fd_t = undefined;
    if (std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &sockets) != 0) return error.SocketPairFailed;
    defer _ = std.c.close(sockets[0]);
    if (std.c.close(sockets[1]) != 0) return error.CloseFailed;
    const data = [_]posix.iovec_const{.{ .base = "x", .len = 1 }};
    const rc = std.c.writev(sockets[0], &data, data.len);
    try testing.expectEqual(posix.E.PIPE, posix.errno(rc));
    try testing.expectEqual(posix.SIG.IGN, pipeAction().handler.handler);
}
