//! synod.sim — Deterministic simulation: virtual clock, virtual network (delay, loss,
//! partition, reorder), scenarios, Raft safety invariants, linearizability checker.
//!
//! Files (see docs/adr/0008-simulator-contract.md and docs/plans/004-phase3-simulation-harness.md):
//!   - `sim/prng.zig`, `sim/clock.zig`, `sim/network.zig`: plan 004 item 2 (landed)
//!   - `sim/invariants.zig`: plan 004 item 3 (landed)
//!   - `sim/simulation.zig`: plan 004 item 4 (event loop; landed)
//!   - `sim/crash_store.zig`: plan 004 item 5 (crash and restart; landed)
//!   - `sim/linearizability.zig`: plan 004 item 9 (history checker; landed)
//!   - `sim/workload.zig`: plan 004 item 10 (KV workload; landed)
//!
//! Status: partial. Public declarations are added as plan 004 items land.

const std = @import("std");

pub const prng = @import("sim/prng.zig");
pub const clock = @import("sim/clock.zig");
pub const network = @import("sim/network.zig");
pub const crash_store = @import("sim/crash_store.zig");
pub const invariants = @import("sim/invariants.zig");
pub const simulation = @import("sim/simulation.zig");
pub const linearizability = @import("sim/linearizability.zig");
pub const workload = @import("sim/workload.zig");
pub const changes = @import("sim/changes.zig");
pub const Prng = prng.Prng;
pub const VirtualClock = clock.VirtualClock;
pub const Network = network.Network;
pub const CrashStore = crash_store.CrashStore;
pub const Checker = invariants.Checker;
pub const HistoryChecker = linearizability.HistoryChecker;
pub const Workload = workload.Workload;
pub const KvStateMachine = workload.KvStateMachine;
pub const Simulation = simulation.Simulation;
pub const Options = simulation.Options;
pub const Report = simulation.Report;
pub const Stats = simulation.Stats;
pub const Plant = simulation.Plant;
pub const run_seed = simulation.run_seed;

/// Everything a simulation run can return: safety violations, harness limits, node errors.
pub const Error = simulation.Error;

test "sim: module compiles" {
    std.testing.refAllDecls(@This());
}

test {
    // The tests of plan 004 item 2 live beside their files and are pulled in here.
    _ = @import("sim/prng_test.zig");
    _ = @import("sim/clock_test.zig");
    _ = @import("sim/network_test.zig");
    _ = @import("sim/network_model_test.zig");
    // Plan 004 item 3: the invariant checker.
    _ = @import("sim/invariants_test.zig");
    _ = @import("sim/invariants_model_test.zig");
    // Plan 004 item 4: the event loop.
    _ = @import("sim/simulation_test.zig");
    _ = @import("sim/simulation_model_test.zig");
    // Plan 004 item 5: crash store, crash and restart.
    _ = @import("sim/crash_store_test.zig");
    _ = @import("sim/simulation_crash_test.zig");
    // Plan 004 item 6: churn (seeded partitions, proposals, truncates) retires cluster_test.
    _ = @import("sim/simulation_churn_test.zig");
    // The review findings of items 4 and 6: option validation and the proposal buffer.
    _ = @import("sim/simulation_options_test.zig");
    // Plan 004 item 9: the linearizability checker.
    _ = @import("sim/linearizability_test.zig");
    _ = @import("sim/linearizability_limits_test.zig");
    _ = @import("sim/linearizability_model_test.zig");
    // Plan 004 item 10: the KV workload.
    _ = @import("sim/workload_test.zig");
    _ = @import("sim/workload_model_test.zig");
    _ = @import("sim/simulation_workload_test.zig");
    // The review findings of item 10: workload validation, invariants, corrupt entries.
    _ = @import("sim/workload_hooks_test.zig");
    _ = @import("sim/workload_review_test.zig");
    // Plan 005 item 6: sim snapshots (KV stream, crash store, network, digest, compaction).
    _ = @import("sim/workload_snapshot_test.zig");
    _ = @import("sim/crash_store_snapshot_test.zig");
    _ = @import("sim/network_snapshot_test.zig");
    _ = @import("sim/invariants_digest_test.zig");
    _ = @import("sim/invariants_installed_test.zig");
    _ = @import("sim/invariants_window_test.zig");
    _ = @import("sim/simulation_snapshot_test.zig");
    _ = @import("sim/simulation_changes_test.zig");
    _ = @import("sim/simulation_hand_over_test.zig");
}
