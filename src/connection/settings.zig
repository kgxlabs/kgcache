const Config = @import("../config.zig");
const Manager = @import("manager.zig");
const Session = @import("session.zig");
const WorkerSelector = @import("worker_selector.zig");

// General-purpose starting policy. Shared budgets avoid fixed worker partitions.
pub fn general(config: Config) !Manager.CapacitySettings {
    if (config.threads == 0 or config.threads > WorkerSelector.Interface.max_workers) return error.InvalidWorkerCount;
    if (config.connection_buffer_size == 0) return error.InvalidCapacitySettings;

    const setup_limit = @min(128, config.max_clients);
    const settings: Manager.CapacitySettings = .{
        .calculator = .{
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
        .worker_limits = .{
            .queue_limit = setup_limit,
            .connection_limit = config.max_clients,
            .unfinished_setup_limit = setup_limit,
            .buffer_limit_bytes = config.client_buffer_memory_limit,
            .initial_buffer_bytes = Session.initialBufferCapacity(config.connection_buffer_size),
        },
        .server_limits = .{
            .max_connections = config.max_clients,
            .max_buffer_bytes = config.client_buffer_memory_limit,
        },
        .scheduling = .{
            .setup_attempts_per_pass = 8,
            .process_calls_per_pass = 8,
            .session_processing_budget = .{
                .max_commands = 32,
                .max_read_bytes = 64 * 1024,
                .max_write_bytes = 64 * 1024,
                .max_duration_ns = .fromMicroseconds(250),
            },
        },
    };
    try settings.validate(config.connection_buffer_size);
    return settings;
}
