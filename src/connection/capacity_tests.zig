const std = @import("std");
const testing = std.testing;
const Lock = @import("../lock.zig");
const CapacityCalculator = @import("capacity.zig");

const open_view: CapacityCalculator.AdmissionView = .{
    .accepting = true,
    .queued = 0,
    .oldest_enqueued_at_ns = null,
    .initializing = 0,
    .owned = 0,
    .reserved_buffer_bytes = 0,
    .queue_limit = 8,
    .connection_limit = 8,
    .unfinished_setup_limit = 8,
    .buffer_limit_bytes = 8,
    .initial_buffer_bytes = 1,
};

test "capacity hard limits report the first refusal and allow an exact fit" {
    var view: CapacityCalculator.AdmissionView = .{
        .accepting = false,
        .queued = 2,
        .oldest_enqueued_at_ns = .zero,
        .initializing = 1,
        .owned = 4,
        .reserved_buffer_bytes = 12,
        .queue_limit = 2,
        .connection_limit = 4,
        .unfinished_setup_limit = 3,
        .buffer_limit_bytes = 15,
        .initial_buffer_bytes = 4,
    };
    const check = CapacityCalculator.checkHardLimits;
    try testing.expectEqual(error.WorkerNotAccepting, check(view).?);
    view.accepting = true;
    try testing.expectEqual(error.IncomingQueueFull, check(view).?);
    view.queue_limit += 1;
    try testing.expectEqual(error.WorkerConnectionLimit, check(view).?);
    view.connection_limit += 1;
    try testing.expectEqual(error.UnfinishedSetupLimit, check(view).?);
    view.unfinished_setup_limit += 1;
    try testing.expectEqual(error.WorkerBufferLimit, check(view).?);
    view.buffer_limit_bytes += 1;
    try testing.expectEqual(null, check(view));
}

test "capacity hard limits handle counts and buffer charges near usize max" {
    const max = std.math.maxInt(usize);
    var view: CapacityCalculator.AdmissionView = .{
        .accepting = true,
        .queued = 1,
        .oldest_enqueued_at_ns = .zero,
        .initializing = max,
        .owned = 1,
        .reserved_buffer_bytes = max - 1,
        .queue_limit = 2,
        .connection_limit = max,
        .unfinished_setup_limit = max,
        .buffer_limit_bytes = max,
        .initial_buffer_bytes = 2,
    };
    const check = CapacityCalculator.checkHardLimits;
    try testing.expectEqual(error.UnfinishedSetupLimit, check(view).?);
    view.initializing = 0;
    try testing.expectEqual(error.WorkerBufferLimit, check(view).?);
    view.initial_buffer_bytes = 1;
    try testing.expectEqual(null, check(view));
    view.initial_buffer_bytes = 0;
    view.buffer_limit_bytes = max - 2;
    try testing.expectEqual(error.WorkerBufferLimit, check(view).?);
}

test "capacity evaluation refuses at each load limit in priority order" {
    var capacity = fixture();
    capacity._state.oldest_ready_since_ns = at(80);
    capacity.recordSchedulerCheckpoint(at(80));
    var view = open_view;
    view.queued = 1;
    view.owned = 1;
    view.oldest_enqueued_at_ns = at(0);
    const now = at(100);

    try testing.expectEqual(error.ReadyDelayLimit, capacity.evaluate(view, now).refused);
    try expectRecovery(&capacity, false, null, null);
    capacity.updateRecovery(now);
    try testing.expectEqual(error.ReadyDelayLimit, capacity.evaluate(view, now).refused);
    capacity._state.oldest_ready_since_ns = null;
    try testing.expectEqual(error.AdmissionRecovering, capacity.evaluate(view, now).refused);
    try expectRecovery(&capacity, true, 200, null);

    capacity._state.recovery = .{};
    try testing.expectEqual(error.SetupWaitLimit, capacity.evaluate(view, now).refused);
    view.oldest_enqueued_at_ns = at(1);
    try testing.expectEqual(error.UninterruptedWorkLimit, capacity.evaluate(view, now).refused);
    capacity.recordSchedulerCheckpoint(at(81));
    try testing.expect(capacity.evaluate(view, now) == .allowed);
}

test "capacity evaluation scores occupancy, ready delay and setup work including the candidate" {
    var capacity = fixture();
    capacity._state.occupancy.base = 0.25;
    capacity._state.average_setup_ns = 2 * std.time.ns_per_ms;
    capacity.recordSchedulerCheckpoint(at(99));
    var view = open_view;
    view.queued = 2;
    view.oldest_enqueued_at_ns = at(90);
    view.initializing = 1;
    view.owned = 3;
    const now = at(100);
    const before = capacity._state;

    // Four setups at 2 ms each use 8 ms of the 80 ms setup budget.
    const setup_pressure = 0.1;
    const busy_occupancy = 1.0 - 0.75 / std.math.e;
    const busy_score = capacity.evaluate(view, now).allowed;
    try testing.expectApproxEqAbs(busy_occupancy / 0.8 + setup_pressure, busy_score, 1e-12);
    try testing.expectEqual(busy_score, capacity.evaluate(view, now).allowed);
    try testing.expectEqualDeep(before, capacity._state);

    capacity._state.occupancy.phase = .waiting;
    capacity.recordSchedulerCheckpoint(at(0));
    const idle_occupancy = 0.25 / std.math.e;
    try testing.expectApproxEqAbs(idle_occupancy / 0.8 + setup_pressure, capacity.evaluate(view, now).allowed, 1e-12);

    // A 10 ms ready wait is twice the 5 ms target and dominates occupancy.
    capacity._state.oldest_ready_since_ns = at(90);
    try testing.expectApproxEqAbs(2.0 + setup_pressure, capacity.evaluate(view, now).allowed, 1e-12);
}

test "capacity evaluation clamps future timestamps and keeps extreme scores finite" {
    var capacity = fixture();
    capacity._state.occupancy = .{ .phase = .processing, .base = 0.5, .since_ns = at(200) };
    capacity._state.oldest_ready_since_ns = at(200);
    capacity.recordSchedulerCheckpoint(at(200));
    var view = open_view;
    view.queued = 1;
    view.owned = 1;
    view.oldest_enqueued_at_ns = at(200);
    const now = at(100);

    const expected = 0.5 / 0.8 + 2.0 / 80.0;
    try testing.expectApproxEqAbs(expected, capacity.evaluate(view, now).allowed, 1e-12);
    capacity._config.utilization_target = std.math.floatTrueMin(f64);
    try testing.expectEqual(std.math.floatMax(f64), capacity.evaluate(view, now).allowed);
}

test "recordSetupDuration updates setup pressure and checks recovery at completion" {
    var capacity = fixture();
    capacity._config.setup_sample_weight = 0.25;
    capacity._state.occupancy.phase = .waiting;

    // A 5 ms sample moves the 1 ms estimate to 2 ms.
    capacity.recordSetupDuration(.fromMilliseconds(5), at(5));
    try testing.expectEqual(2 * std.time.ns_per_ms, capacity._state.average_setup_ns);
    try testing.expectApproxEqAbs(2.0 / 80.0, capacity.evaluate(open_view, at(5)).allowed, 1e-12);

    capacity.recordReadyQueueTiming(at(5), null, at(5));
    capacity.recordSetupDuration(.fromMilliseconds(10), at(25));
    try testing.expectEqual(4 * std.time.ns_per_ms, capacity._state.average_setup_ns);
    try expectRecovery(&capacity, true, 125, null);
}

test "recordSetupDuration counts a zero-duration attempt as one nanosecond" {
    var capacity = fixture();
    capacity._config.setup_sample_weight = 1;
    capacity.recordSetupDuration(.zero, at(0));
    try testing.expectEqual(1, capacity._state.average_setup_ns);
}

test "setPhase carries occupancy across transitions and preserves it on repeated reports" {
    var capacity = fixture();
    const initial = capacity._state.occupancy;
    capacity.recordReadyQueueTiming(at(0), null, at(0));
    capacity.setPhase(.processing, at(20));
    try testing.expectEqualDeep(initial, capacity._state.occupancy);
    try expectRecovery(&capacity, true, 120, null);

    capacity.recordReadyQueueTiming(null, null, at(100));
    capacity.recordSchedulerCheckpoint(at(99));
    capacity.setPhase(.waiting, at(100));
    const waiting = capacity._state.occupancy;
    const busy_fraction = 1.0 - 1.0 / std.math.e;
    try testing.expectEqual(.waiting, waiting.phase);
    try testing.expectEqual(at(100), waiting.since_ns);
    try testing.expectApproxEqAbs(busy_fraction, waiting.base, 1e-12);
    try expectRecovery(&capacity, true, 120, 100);

    capacity.setPhase(.waiting, at(150));
    try testing.expectEqualDeep(waiting, capacity._state.occupancy);
    try expectRecovery(&capacity, false, null, null);

    capacity.setPhase(.processing, at(200));
    const processing = capacity._state.occupancy;
    try testing.expectEqual(.processing, processing.phase);
    try testing.expectEqual(at(200), processing.since_ns);
    try testing.expectApproxEqAbs(busy_fraction / std.math.e, processing.base, 1e-12);
    try testing.expectEqual(at(99), capacity._state.last_scheduler_boundary_ns);
}

test "nextUpdateAt schedules idle recovery through peak decay and the healthy window" {
    var capacity = fixture();
    try testing.expectEqual(null, capacity.nextUpdateAt(at(100)));
    capacity.recordReadyQueueTiming(null, .fromMilliseconds(40), at(100));
    capacity.updateRecovery(at(100));
    try testing.expectEqual(at(200), capacity.nextUpdateAt(at(100)).?);

    capacity.updateRecovery(at(200));
    const before = capacity._state;
    const crossing = capacity.nextUpdateAt(at(200)).?;
    // The 40 ms peak falls below 10 ms just after 100 ms * ln(4) of decay.
    try testing.expectEqual(@as(i96, 238_629_437), crossing.toNanoseconds());
    try testing.expectEqualDeep(before, capacity._state);
    capacity.updateRecovery(crossing.subDuration(.fromNanoseconds(1)));
    try expectRecovery(&capacity, true, 200, null);
    capacity.updateRecovery(crossing);
    try testing.expectEqual(crossing, capacity._state.recovery.healthy_since_ns.?);

    const reopen_at = crossing.addDuration(.fromMilliseconds(50));
    try testing.expectEqual(reopen_at, capacity.nextUpdateAt(crossing).?);
    capacity.updateRecovery(reopen_at);
    try expectRecovery(&capacity, false, null, null);
    try testing.expectEqual(null, capacity.nextUpdateAt(reopen_at));
}

test "nextUpdateAt skips an elapsed healthy window while minimum closed time is pending" {
    var capacity = fixture();
    capacity.recordReadyQueueTiming(at(80), null, at(80));
    capacity.updateRecovery(at(100));
    capacity.recordReadyQueueTiming(null, null, at(130));
    try testing.expectEqual(at(130), capacity.nextUpdateAt(at(130)).?);
    capacity.updateRecovery(at(130));
    try testing.expectEqual(at(180), capacity.nextUpdateAt(at(130)).?);
    capacity.updateRecovery(at(180));
    try testing.expectEqual(at(200), capacity.nextUpdateAt(at(180)).?);
    capacity.updateRecovery(at(200));
    try testing.expectEqual(null, capacity.nextUpdateAt(at(200)));
}

test "nextUpdateAt waits for queued work and schedules decay at the exact reopen limit" {
    var capacity = fixture();
    capacity._config.min_closed_time_ns = .zero;
    capacity._config.recovery_window_ns = .zero;
    capacity.recordReadyQueueTiming(at(0), null, at(0));
    capacity.updateRecovery(at(20));
    try testing.expectEqual(null, capacity.nextUpdateAt(at(20)));

    capacity.recordReadyQueueTiming(null, .fromMilliseconds(10), at(20));
    const below_limit = at(20).addDuration(.fromNanoseconds(1));
    try testing.expectEqual(below_limit, capacity.nextUpdateAt(at(20)).?);
    capacity.updateRecovery(below_limit);
    try expectRecovery(&capacity, false, null, null);
}

test "nextUpdateAt saturates long deadlines at the last representable timestamp" {
    var capacity = fixture();
    capacity._config.ready_peak_tau_ns = .max;
    const last = std.Io.Timestamp.fromNanoseconds(std.math.maxInt(i96));
    const now = last.subDuration(.fromNanoseconds(1));
    capacity.recordReadyQueueTiming(null, .fromMilliseconds(40), now);
    capacity.updateRecovery(now);
    try testing.expectEqual(last, capacity.nextUpdateAt(now).?);
    capacity.updateRecovery(last);
    try testing.expectEqual(null, capacity.nextUpdateAt(last));
}

test "capacity scheduler checkpoint publishes progress without changing recovery or occupancy" {
    var capacity = fixture();
    capacity._state.recovery = .{
        .closed = true,
        .min_closed_until_ns = at(200),
        .healthy_since_ns = at(130),
    };
    const occupancy = capacity._state.occupancy;

    capacity.recordSchedulerCheckpoint(at(150));
    try testing.expectEqual(at(150), capacity._state.last_scheduler_boundary_ns);
    try testing.expectEqualDeep(occupancy, capacity._state.occupancy);
    try expectRecovery(&capacity, true, 200, 130);

    capacity.recordSchedulerCheckpoint(at(160));
    try testing.expectEqual(at(160), capacity._state.last_scheduler_boundary_ns);
}

test "capacity ready changes publish the queue head and track the largest decayed wait" {
    var capacity = fixture();
    capacity.recordReadyQueueTiming(at(60), null, at(60));
    try testing.expectEqual(at(60), capacity._state.oldest_ready_since_ns.?);

    capacity.recordReadyQueueTiming(at(70), .fromMilliseconds(40), at(100));
    try testing.expectEqual(at(70), capacity._state.oldest_ready_since_ns.?);
    const first_peak = capacity._state.recent_wait_peak;
    try testing.expectEqual(40 * std.time.ns_per_ms, first_peak.value_ns);
    try testing.expectEqual(at(100), first_peak.at_ns);

    capacity.recordReadyQueueTiming(null, null, at(150));
    try testing.expectEqual(null, capacity._state.oldest_ready_since_ns);
    try testing.expectEqualDeep(first_peak, capacity._state.recent_wait_peak);

    // The first peak decays to about 14.7 ms at 200 ms and 5.4 ms at 300 ms.
    capacity.recordReadyQueueTiming(null, .fromMilliseconds(10), at(200));
    try testing.expectEqualDeep(first_peak, capacity._state.recent_wait_peak);
    capacity.recordReadyQueueTiming(null, .fromMilliseconds(10), at(300));
    try testing.expectEqual(10 * std.time.ns_per_ms, capacity._state.recent_wait_peak.value_ns);
    try testing.expectEqual(at(300), capacity._state.recent_wait_peak.at_ns);
}

test "capacity recovery closes at the limit and does not extend the minimum closed time" {
    var capacity = fixture();
    capacity.updateRecovery(at(90));
    try expectRecovery(&capacity, false, null, null);

    capacity._state.oldest_ready_since_ns = at(80);
    capacity.updateRecovery(at(99));
    try expectRecovery(&capacity, false, null, null);

    capacity.updateRecovery(at(100));
    try expectRecovery(&capacity, true, 200, null);

    capacity.updateRecovery(at(150));
    try expectRecovery(&capacity, true, 200, null);
    capacity.updateRecovery(at(250));
    try expectRecovery(&capacity, true, 200, null);
}

test "capacity recovery waits for the minimum closed time after the healthy window passes" {
    var capacity = fixture();
    capacity._state.oldest_ready_since_ns = at(80);
    capacity.updateRecovery(at(100));
    try expectRecovery(&capacity, true, 200, null);

    capacity._state.oldest_ready_since_ns = null;
    capacity.updateRecovery(at(130));
    try expectRecovery(&capacity, true, 200, 130);
    capacity.updateRecovery(at(180));
    try expectRecovery(&capacity, true, 200, 130);
    capacity.updateRecovery(at(199));
    try expectRecovery(&capacity, true, 200, 130);
    capacity.updateRecovery(at(200));
    try expectRecovery(&capacity, false, null, null);

    // Another overload starts a new closure with a fresh deadline.
    capacity._state.oldest_ready_since_ns = at(200);
    capacity.updateRecovery(at(220));
    try expectRecovery(&capacity, true, 320, null);
}

test "capacity recovery restarts the healthy window at or above the reopen limit" {
    for ([_]i64{ 10, 12, 25 }) |delay_ms| {
        var capacity = fixture();
        capacity._state.oldest_ready_since_ns = at(80);
        capacity.updateRecovery(at(100));

        capacity._state.oldest_ready_since_ns = null;
        capacity.updateRecovery(at(130));
        try expectRecovery(&capacity, true, 200, 130);

        capacity._state.oldest_ready_since_ns = at(160 - delay_ms);
        capacity.updateRecovery(at(160));
        try expectRecovery(&capacity, true, 200, null);

        capacity._state.oldest_ready_since_ns = null;
        capacity.updateRecovery(at(190));
        try expectRecovery(&capacity, true, 200, 190);
        capacity.updateRecovery(at(200));
        try expectRecovery(&capacity, true, 200, 190);
        capacity.updateRecovery(at(239));
        try expectRecovery(&capacity, true, 200, 190);
        capacity.updateRecovery(at(240));
        try expectRecovery(&capacity, false, null, null);
    }
}

test "capacity recovery uses the decaying recent wait peak even with no ready head" {
    var capacity = fixture();
    capacity._state.recent_wait_peak = .{ .value_ns = 40 * std.time.ns_per_ms, .at_ns = at(100) };
    const peak = capacity._state.recent_wait_peak;
    capacity.updateRecovery(at(100));
    try expectRecovery(&capacity, true, 200, null);

    // After one time constant, the peak is about 14.7 ms, above the reopen limit.
    capacity.updateRecovery(at(200));
    try expectRecovery(&capacity, true, 200, null);
    // At 240 ms the peak is about 9.9 ms, so recovery can start.
    capacity.updateRecovery(at(240));
    try expectRecovery(&capacity, true, 200, 240);
    capacity.updateRecovery(at(289));
    try expectRecovery(&capacity, true, 200, 240);
    capacity.updateRecovery(at(290));
    try expectRecovery(&capacity, false, null, null);
    try testing.expectEqualDeep(peak, capacity._state.recent_wait_peak);
}

test "capacity recovery clamps future measurement ages to zero" {
    var capacity = fixture();
    capacity._state.oldest_ready_since_ns = at(200);
    capacity._state.recent_wait_peak = .{ .value_ns = 9 * std.time.ns_per_ms, .at_ns = at(200) };
    capacity.updateRecovery(at(100));
    try expectRecovery(&capacity, false, null, null);

    capacity._state.recent_wait_peak.value_ns = 20 * std.time.ns_per_ms;
    capacity.updateRecovery(at(100));
    try expectRecovery(&capacity, true, 200, null);
}

fn at(milliseconds: i64) std.Io.Timestamp {
    return .fromNanoseconds(std.Io.Duration.fromMilliseconds(milliseconds).toNanoseconds());
}

fn expectRecovery(capacity: *CapacityCalculator, closed: bool, min_closed_until_ms: ?i64, healthy_since_ms: ?i64) !void {
    var tx = capacity._lock.tryBegin() orelse return error.CapacityLockStillHeld;
    defer tx.end();
    const recovery = capacity._state.recovery;
    try testing.expectEqual(closed, recovery.closed);
    const min_closed_until: ?std.Io.Timestamp = if (min_closed_until_ms) |ms| at(ms) else null;
    const healthy_since: ?std.Io.Timestamp = if (healthy_since_ms) |ms| at(ms) else null;
    try testing.expectEqual(min_closed_until, recovery.min_closed_until_ns);
    try testing.expectEqual(healthy_since, recovery.healthy_since_ns);
}

pub fn fixture() CapacityCalculator {
    return .{
        ._config = .{
            .utilization_target = 0.8,
            .occupancy_tau_ns = .fromMilliseconds(100),
            .ready_target_ns = .fromMilliseconds(5),
            .ready_peak_tau_ns = .fromMilliseconds(100),
            .ready_close_limit_ns = .fromMilliseconds(20),
            .ready_reopen_limit_ns = .fromMilliseconds(10),
            .setup_wait_limit_ns = .fromMilliseconds(100),
            .uninterrupted_work_limit_ns = .fromMilliseconds(20),
            .setup_horizon_ns = .fromMilliseconds(100),
            .initial_setup_cost_ns = .fromMilliseconds(1),
            .setup_sample_weight = 0.1,
            .min_closed_time_ns = .fromMilliseconds(100),
            .recovery_window_ns = .fromMilliseconds(50),
        },
        ._lock = Lock.init(testing.io),
        ._state = .{
            .occupancy = .{ .base = 0, .since_ns = .zero, .phase = .processing },
            .last_scheduler_boundary_ns = .zero,
            .recent_wait_peak = .{ .value_ns = 0, .at_ns = .zero },
            .average_setup_ns = std.time.ns_per_ms,
        },
    };
}
