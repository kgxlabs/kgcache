const std = @import("std");
const Lock = @import("../lock.zig");

const CapacityCalculator = @This();

pub const Config = struct {
    // Max cap of worker occupancy
    utilization_target: f64,
    occupancy_tau_ns: std.Io.Duration,
    // Max cap of the wait/delay time of work that are ready
    ready_target_ns: std.Io.Duration,
    ready_peak_tau_ns: std.Io.Duration,
    ready_close_limit_ns: std.Io.Duration,
    ready_reopen_limit_ns: std.Io.Duration,
    setup_wait_limit_ns: std.Io.Duration,
    uninterrupted_work_limit_ns: std.Io.Duration,
    setup_horizon_ns: std.Io.Duration,
    initial_setup_cost_ns: std.Io.Duration,
    setup_sample_weight: f64,
    min_closed_time_ns: std.Io.Duration,
    recovery_window_ns: std.Io.Duration,

    pub fn validate(self: Config) error{InvalidCapacityConfig}!void {
        if (!(self.utilization_target > 0 and self.utilization_target <= 1) or
            !(self.setup_sample_weight > 0 and self.setup_sample_weight <= 1)) return error.InvalidCapacityConfig;

        for ([_]std.Io.Duration{ self.occupancy_tau_ns, self.ready_target_ns, self.ready_peak_tau_ns, self.ready_reopen_limit_ns, self.setup_wait_limit_ns, self.uninterrupted_work_limit_ns, self.setup_horizon_ns, self.initial_setup_cost_ns }) |duration| {
            if (duration.nanoseconds <= 0) return error.InvalidCapacityConfig;
        }

        if (self.ready_close_limit_ns.nanoseconds <= self.ready_reopen_limit_ns.nanoseconds or
            self.min_closed_time_ns.nanoseconds < 0 or self.recovery_window_ns.nanoseconds < 0) return error.InvalidCapacityConfig;
    }
};

// Shared refusal errors for assessment, enqueue, and worker registration.
pub const AdmissionError = error{
    WorkerNotAccepting,
    IncomingQueueFull,
    WorkerConnectionLimit,
    UnfinishedSetupLimit,
    WorkerBufferLimit,
    ReadyDelayLimit,
    AdmissionRecovering,
    SetupWaitLimit,
    UninterruptedWorkLimit,
};

// An allowed score is finite and nonnegative. Zero is a valid score.
pub const Assessment = union(enum) {
    allowed: f64,
    refused: AdmissionError,
};

// Copied under the admission lock. Evaluation does not reserve these resources.
pub const AdmissionView = struct {
    accepting: bool,
    queued: usize,
    oldest_enqueued_at_ns: ?std.Io.Timestamp,
    initializing: usize,
    owned: usize,
    reserved_buffer_bytes: usize,
    queue_limit: usize,
    connection_limit: usize,
    unfinished_setup_limit: usize,
    buffer_limit_bytes: usize,
    initial_buffer_bytes: usize,
};

pub const Phase = enum { processing, waiting };

const Occupancy = struct {
    base: f64,
    since_ns: std.Io.Timestamp,
    phase: Phase,
};

const ReadyPeak = struct {
    value_ns: f64,
    at_ns: std.Io.Timestamp,
};

const Recovery = struct {
    closed: bool = false,
    min_closed_until_ns: ?std.Io.Timestamp = null,
    healthy_since_ns: ?std.Io.Timestamp = null,
};

const State = struct {
    occupancy: Occupancy,
    last_scheduler_boundary_ns: std.Io.Timestamp,
    oldest_ready_since_ns: ?std.Io.Timestamp = null,
    recent_wait_peak: ReadyPeak,
    average_setup_ns: f64,
    recovery: Recovery = .{},
};

_config: Config,
_lock: Lock,
_state: State,

pub fn init(io: std.Io, config: Config, now_ns: std.Io.Timestamp) !CapacityCalculator {
    try config.validate();
    return .{
        ._config = config,
        ._lock = Lock.init(io),
        ._state = .{
            .occupancy = .{ .base = 0, .since_ns = now_ns, .phase = .processing },
            .last_scheduler_boundary_ns = now_ns,
            .recent_wait_peak = .{ .value_ns = 0, .at_ns = now_ns },
            .average_setup_ns = @floatFromInt(config.initial_setup_cost_ns.toNanoseconds()),
        },
    };
}

// Read-only projection. Never update averages or recovery from this call.
pub fn evaluate(self: *CapacityCalculator, view: AdmissionView, now_ns: std.Io.Timestamp) Assessment {
    if (checkHardLimits(view)) |reason| return .{ .refused = reason };

    var tx = self._lock.beginUncancelable();
    defer tx.end();

    return self.assessWorkerLoad(&tx, view, now_ns);
}

fn assessWorkerLoad(self: *const CapacityCalculator, tx: *const Lock.Tx, view: AdmissionView, now_ns: std.Io.Timestamp) Assessment {
    const ready_delay_ns = self.readyDelay(tx, now_ns);
    const close_limit_ns: f64 = @floatFromInt(self._config.ready_close_limit_ns.toNanoseconds());

    if (ready_delay_ns >= close_limit_ns) return .{ .refused = error.ReadyDelayLimit };
    if (self._state.recovery.closed) return .{ .refused = error.AdmissionRecovering };

    if (view.oldest_enqueued_at_ns) |enqueued_at_ns| {
        const setup_wait_ns = elapsedNanoseconds(enqueued_at_ns, now_ns);
        if (setup_wait_ns >= self._config.setup_wait_limit_ns.toNanoseconds()) return .{ .refused = error.SetupWaitLimit };
    }

    if (self._state.occupancy.phase == .processing) {
        const uninterrupted_ns = elapsedNanoseconds(self._state.last_scheduler_boundary_ns, now_ns);
        if (uninterrupted_ns >= self._config.uninterrupted_work_limit_ns.toNanoseconds()) return .{ .refused = error.UninterruptedWorkLimit };
    }

    const occupancy_pressure = self.projectedOccupancy(tx, now_ns) / self._config.utilization_target;
    const ready_target_ns: f64 = @floatFromInt(self._config.ready_target_ns.toNanoseconds());
    const ready_pressure = ready_delay_ns / ready_target_ns;

    // The hard limit check guarantees room to count the incoming setup.
    const setups_with_candidate: f64 = @floatFromInt(view.queued + view.initializing + 1);
    const setup_work_ns = setups_with_candidate * self._state.average_setup_ns;
    const setup_horizon_ns: f64 = @floatFromInt(self._config.setup_horizon_ns.toNanoseconds());
    const setup_pressure = setup_work_ns / (setup_horizon_ns * self._config.utilization_target);

    const pressure = @max(occupancy_pressure, ready_pressure) + setup_pressure;
    return .{ .allowed = @min(pressure, std.math.floatMax(f64)) };
}

fn projectedOccupancy(self: *const CapacityCalculator, tx: *const Lock.Tx, now_ns: std.Io.Timestamp) f64 {
    _ = tx;
    const occupancy = self._state.occupancy;
    const age_ns: f64 = @floatFromInt(elapsedNanoseconds(occupancy.since_ns, now_ns));
    const tau_ns: f64 = @floatFromInt(self._config.occupancy_tau_ns.toNanoseconds());
    const age_in_time_constants = age_ns / tau_ns;

    if (occupancy.phase == .waiting) return occupancy.base * @exp(-age_in_time_constants);

    // Compute 1 - exp(-age / tau) accurately even for a short processing interval.
    const busy_weight = -std.math.expm1(-age_in_time_constants);
    return occupancy.base + (1 - occupancy.base) * busy_weight;
}

// A worker can publish a measurement after the caller captures now_ns.
fn elapsedNanoseconds(since_ns: std.Io.Timestamp, now_ns: std.Io.Timestamp) i96 {
    return @max(0, since_ns.durationTo(now_ns).toNanoseconds());
}

// Shared pure checks for assessment and the final admission transaction.
pub fn checkHardLimits(view: AdmissionView) ?AdmissionError {
    if (!view.accepting) return error.WorkerNotAccepting;
    if (view.queued >= view.queue_limit) return error.IncomingQueueFull;
    if (view.owned >= view.connection_limit) return error.WorkerConnectionLimit;
    if (view.queued +| view.initializing >= view.unfinished_setup_limit) return error.UnfinishedSetupLimit;

    const reserved_bytes_exceed_limit = view.reserved_buffer_bytes > view.buffer_limit_bytes;
    if (reserved_bytes_exceed_limit) return error.WorkerBufferLimit;

    const remaining_buffer_bytes = view.buffer_limit_bytes - view.reserved_buffer_bytes;
    const initial_buffer_fits = view.initial_buffer_bytes <= remaining_buffer_bytes;
    if (!initial_buffer_fits) return error.WorkerBufferLimit;

    return null;
}

// Worker-only updates. Hold the state lock only while publishing measurements.
pub fn setPhase(self: *CapacityCalculator, phase: Phase, now_ns: std.Io.Timestamp) void {
    var tx = self._lock.beginUncancelable();
    defer tx.end();

    if (phase != self._state.occupancy.phase) {
        self._state.occupancy = .{
            .base = self.projectedOccupancy(&tx, now_ns),
            .since_ns = now_ns,
            .phase = phase,
        };
    }
    self.updateRecoveryState(&tx, now_ns);
}

pub fn recordSchedulerCheckpoint(self: *CapacityCalculator, now_ns: std.Io.Timestamp) void {
    var tx = self._lock.beginUncancelable();
    defer tx.end();
    self._state.last_scheduler_boundary_ns = now_ns;
}

// Publish the replacement head and served wait together under one lock.
pub fn recordReadyQueueTiming(self: *CapacityCalculator, oldest_ready_since_ns: ?std.Io.Timestamp, served_wait_ns: ?std.Io.Duration, now_ns: std.Io.Timestamp) void {
    var tx = self._lock.beginUncancelable();
    defer tx.end();

    self._state.oldest_ready_since_ns = oldest_ready_since_ns;
    const served_wait = served_wait_ns orelse return;
    const wait_ns: f64 = @floatFromInt(served_wait.toNanoseconds());

    // if what we just serve is longer waited, take that serve time
    if (wait_ns > self.recentWaitPeak(&tx, now_ns)) {
        self._state.recent_wait_peak = .{ .value_ns = wait_ns, .at_ns = now_ns };
    }
}

pub fn recordSetupDuration(self: *CapacityCalculator, elapsed_ns: std.Io.Duration, now_ns: std.Io.Timestamp) void {
    var tx = self._lock.beginUncancelable();
    defer tx.end();

    const sample_ns: f64 = @floatFromInt(@max(1, elapsed_ns.toNanoseconds()));
    const weight = self._config.setup_sample_weight;
    const previous_average_ns = self._state.average_setup_ns;
    self._state.average_setup_ns = (1 - weight) * previous_average_ns + weight * sample_ns;
    self.updateRecoveryState(&tx, now_ns);
}

pub fn updateRecovery(self: *CapacityCalculator, now_ns: std.Io.Timestamp) void {
    var tx = self._lock.beginUncancelable();
    defer tx.end();

    self.updateRecoveryState(&tx, now_ns);
}

fn updateRecoveryState(self: *CapacityCalculator, tx: *const Lock.Tx, now_ns: std.Io.Timestamp) void {
    // Recent waits still count, even if no ready work is waiting now.
    const ready_delay_ns = self.readyDelay(tx, now_ns);
    const recovery = &self._state.recovery;

    // Admission is open. If ready delay reaches the close limit,
    // close admission and start the minimum closed timer.
    if (!recovery.closed) {
        const close_limit_ns: f64 = @floatFromInt(self._config.ready_close_limit_ns.toNanoseconds());
        if (ready_delay_ns >= close_limit_ns) {
            recovery.* = .{
                .closed = true,
                .min_closed_until_ns = deadlineAfter(now_ns, self._config.min_closed_time_ns),
            };
        }
        return;
    }

    const reopen_limit_ns: f64 = @floatFromInt(self._config.ready_reopen_limit_ns.toNanoseconds());
    if (ready_delay_ns >= reopen_limit_ns) {
        // Admission is already closed, and the worker is not healthy yet.
        // Clear the healthy window so it can start again when delay improves.
        recovery.healthy_since_ns = null;
        return;
    }

    // Ready delay is below the reopen limit, so the worker is healthy now.
    // It must stay healthy for the recovery window and wait for the minimum closed time to pass.
    if (recovery.healthy_since_ns == null) recovery.healthy_since_ns = now_ns;

    const healthy_until_ns = deadlineAfter(recovery.healthy_since_ns.?, self._config.recovery_window_ns);
    const min_closed_until = recovery.min_closed_until_ns orelse now_ns;
    const min_closed_time_passed = now_ns.toNanoseconds() >= min_closed_until.toNanoseconds();
    const healthy_window_passed = now_ns.toNanoseconds() >= healthy_until_ns.toNanoseconds();

    // Both timers must pass before the worker can accept new connections.
    if (min_closed_time_passed and healthy_window_passed) {
        recovery.* = .{};
    }
}

// Project delay without changing the published ready head or recent peak.
fn readyDelay(self: *const CapacityCalculator, tx: *const Lock.Tx, now_ns: std.Io.Timestamp) f64 {
    const oldest_wait_ns: f64 = if (self._state.oldest_ready_since_ns) |since_ns|
        @floatFromInt(elapsedNanoseconds(since_ns, now_ns))
    else
        0;
    return @max(oldest_wait_ns, self.recentWaitPeak(tx, now_ns));
}

// calculates how much a past wait peak should count now. The value falls over time
fn recentWaitPeak(self: *const CapacityCalculator, tx: *const Lock.Tx, now_ns: std.Io.Timestamp) f64 {
    _ = tx;
    const peak = self._state.recent_wait_peak;
    const peak_age_ns: f64 = @floatFromInt(elapsedNanoseconds(peak.at_ns, now_ns));
    const peak_tau_ns: f64 = @floatFromInt(self._config.ready_peak_tau_ns.toNanoseconds());

    return peak.value_ns * @exp(-peak_age_ns / peak_tau_ns);
}

// When admission is closed, nextUpdateAt looks for the earliest useful check.
// This answers “When should the worker check admission recovery again?"
pub fn nextUpdateAt(self: *CapacityCalculator, now_ns: std.Io.Timestamp) ?std.Io.Timestamp {
    var tx = self._lock.beginUncancelable();
    defer tx.end();

    const recovery = self._state.recovery;
    if (!recovery.closed) return null;

    const min_closed_until = recovery.min_closed_until_ns orelse now_ns;
    const minimum_pending = min_closed_until.toNanoseconds() > now_ns.toNanoseconds();
    const reopen_limit_ns: f64 = @floatFromInt(self._config.ready_reopen_limit_ns.toNanoseconds());
    const ready_delay_ns = self.readyDelay(&tx, now_ns);
    var next_check: std.Io.Timestamp = undefined;

    if (ready_delay_ns < reopen_limit_ns) {
        // if delay is low enough, it will check the healthy window
        // A worker update must start the healthy window when delay first drops.
        const healthy_since = recovery.healthy_since_ns orelse return now_ns;
        next_check = deadlineAfter(healthy_since, self._config.recovery_window_ns);
        if (next_check.toNanoseconds() <= now_ns.toNanoseconds()) {
            return if (minimum_pending) min_closed_until else now_ns;
        }
    } else if (self._state.oldest_ready_since_ns == null) {
        // if delay is still too high and there is no work in the ready queue, estimates when the peak wait time will decay below reopen limit
        next_check = self.peakReopenAt(&tx, ready_delay_ns, reopen_limit_ns, now_ns);
    } else {
        // Work still in the ready queue needs service before its wait can drop.
        return if (minimum_pending) min_closed_until else null;
    }

    if (minimum_pending and min_closed_until.toNanoseconds() < next_check.toNanoseconds()) return min_closed_until;
    if (next_check.toNanoseconds() <= now_ns.toNanoseconds()) return null;

    return next_check;
}

fn peakReopenAt(self: *const CapacityCalculator, tx: *const Lock.Tx, peak_ns: f64, reopen_limit_ns: f64, now_ns: std.Io.Timestamp) std.Io.Timestamp {
    _ = tx;
    // At the reopen limit admission is still closed. Aim one float below it.
    const healthy_peak_ns = std.math.nextAfter(f64, reopen_limit_ns, 0);
    const tau_ns: f64 = @floatFromInt(self._config.ready_peak_tau_ns.toNanoseconds());
    const decay_ns = @ceil(tau_ns * @log(peak_ns / healthy_peak_ns));
    const wait_ns = @max(1, std.math.lossyCast(i96, decay_ns));
    const decay_from_ns = @max(now_ns.toNanoseconds(), self._state.recent_wait_peak.at_ns.toNanoseconds());
    return deadlineAfter(.fromNanoseconds(decay_from_ns), .fromNanoseconds(wait_ns));
}

fn deadlineAfter(start: std.Io.Timestamp, duration: std.Io.Duration) std.Io.Timestamp {
    return .fromNanoseconds(start.toNanoseconds() +| duration.toNanoseconds());
}
