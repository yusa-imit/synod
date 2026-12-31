//! synod.sim.simulation — the deterministic event loop (ADR-008, "Simulation"; plan 004 item
//! 4): N `Driver`s over `MemoryStore`s, a `Network` as their `Transport`, one `VirtualClock`,
//! and a recording `StateMachine`, advanced one event per `step` with every invariant checked
//! after each event.
//!
//! Events: a delivery (the network's least `(at_ms, seq)` message, handed to its target's
//! `Driver.receive`) or a tick (every node's `Driver.poll` at the next multiple of `tick_ms`).
//! The next event is the earliest by time; at equal times a delivery precedes the tick (the
//! fixed order `deliver < tick`). Scripted proposals (`propose`) and partition changes through
//! `network` happen between events and are not events. The KV workload's commands are events
//! (`command`, the last kind): see `workload_hooks.zig`.
//!
//! Invariants: after every event each node's `check_invariants()`, the network's, and the
//! `Checker` (observations of all nodes, then the drained applied records) all hold. The first
//! failure is latched: it fills the `Report`, and a later `step` asserts. `EventsExhausted`
//! is latched too, but stepping again just returns it again.
//!
//! Allocation: `init` only. Per node: a `MemoryStore`, a `KvStateMachine` of `log_entries_max`
//! applied records and one buffer of `Driver.init_bytes_max(&config)` bytes backing a
//! `FixedBufferAllocator` that `Driver.init` uses; plus the `Network`, the `Checker`, the
//! `Workload` and the `HistoryChecker`.
//! `step`, `run_until`, `propose` and every query allocate nothing. The simulation stores
//! neither `gpa` nor `io`; both are passed to each call that needs them.
//!
//! Determinism: one root `Options.seed`; the network and node `i` draw from their own
//! `prng.derive_seed` streams, so a seed replays bit for bit and a node's timer draws do not
//! depend on `nodes_count`. Scheduling draws nothing.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const driver_module = @import("../driver.zig");
const interfaces = @import("../interfaces.zig");
const raft = @import("../raft.zig");
const types = @import("../types.zig");
const clock_module = @import("clock.zig");
const crash_store_module = @import("crash_store.zig");
const changes_module = @import("changes.zig");
const invariants = @import("invariants.zig");
const membership = @import("../raft/membership.zig");
const network_module = @import("network.zig");
const prng_module = @import("prng.zig");
const linearizability_module = @import("linearizability.zig");
const sim_node_module = @import("sim_node.zig");
const sim_snapshots = @import("sim_snapshots.zig");
const workload_hooks = @import("workload_hooks.zig");
const workload_module = @import("workload.zig");

pub const Changes = changes_module.Changes;
const Checker = invariants.Checker;
const CrashStore = crash_store_module.CrashStore;
const Driver = driver_module.Driver;
const Network = network_module.Network;
const NodeId = types.NodeId;
const Prng = prng_module.Prng;
const HistoryChecker = linearizability_module.HistoryChecker;
const SimNode = sim_node_module.SimNode;
const VirtualClock = clock_module.VirtualClock;
const KvStateMachine = workload_module.KvStateMachine;
const Workload = workload_module.Workload;

/// The most nodes a simulation has; equal to the network's matrix size.
pub const nodes_max: u8 = 7;

/// Ticks one `Driver.poll` may run; a tick event polls every `tick_ms`, so one is enough.
const ticks_per_poll_max: u32 = 2;

/// Unsynced ops a node's `CrashStore` journal holds. A step makes at most three, and with
/// `Options.syncs_later` a sync comes after four steps on average.
const journal_ops_max: u32 = 32;

/// With `Options.syncs_later`, one of so many calls of a driver is followed by a sync.
const calls_per_sync: u64 = 4;

/// A torn crash's armed failure fires on one of the next `[0, torn_calls_until_max)` calls.
const torn_calls_until_max: u64 = 2;

comptime {
    assert(nodes_max <= types.voters_max);
}

/// A fault the harness plants to prove the checkers bite. Item 5 adds
/// `lose_synced_hard_state`, item 10 `ack_uncommitted`, plan 005 item 6 `restore_drops_key`
/// (additive variants).
pub const Plant = enum(u8) {
    none = 1,
    forge_votes = 2,
    flip_data = 3,
    lose_synced_hard_state = 4,
    ack_uncommitted = 5,
    restore_drops_key = 6,
    /// Needs `Workload.Reads.index`.
    stale_read = 7,
    /// Needs `Options.snapshots_later`.
    held_drifts = 8,
};

/// Seeded fault draws (ADR-008 `Faults`, the crash subset of item 5; item 6 adds the partition
/// fields). Every `quiet` preset has all four at zero: no fault event ever fires.
pub const Faults = struct {
    /// A fault draw happens every `[1, fault_interval_ms_max]` ms; 0 disables fault draws.
    fault_interval_ms_max: u32,
    /// Percent of fault draws that crash a seeded up node (the rest do nothing yet); at most 100.
    crash_percent: u8,
    /// Percent of crashes that are torn (`arm_failure` on the node's store); at most 100.
    torn_percent: u8,
    /// A crashed node restarts `[1, down_ms_max]` ms later; positive when `crash_percent > 0`.
    down_ms_max: u32,
    /// Percent of fault draws that cut one seeded node off from all the others (both
    /// directions), unless a cut is already active. At most 100; positive needs
    /// `fault_interval_ms_max > 0` and `partition_ms_max > 0` (plan 004 item 6).
    partition_percent: u8,
    /// A cut heals `[1, partition_ms_max]` ms after it starts.
    partition_ms_max: u32,

    pub const none: Faults = .{
        .fault_interval_ms_max = 0,
        .crash_percent = 0,
        .torn_percent = 0,
        .down_ms_max = 0,
        .partition_percent = 0,
        .partition_ms_max = 0,
    };
};

/// Seeded proposals (plan 004 item 6; item 10's workload supersedes it): every `[1,
/// interval_ms_max]` ms one node that believes it leads, picked from the `workload` stream,
/// proposes `entries_count` entries of `data_bytes` bytes.
pub const Proposals = struct {
    /// 0 disables proposals.
    interval_ms_max: u32,
    /// `[1, raft.message_limits.entry_bytes_max]` when enabled.
    data_bytes: u8,
    /// One after the other, as a host does with a record that is longer than an entry.
    entries_count: u8 = 1,

    pub const none: Proposals = .{ .interval_ms_max = 0, .data_bytes = 0 };
};

/// Item 4 carries only what it implements; items 5 and 10 add `faults`, `workload`,
/// `history_ops_max` and `search_steps_max`, set by `quiet` and `sweep` (additive fields).
pub const Options = struct {
    seed: u64,
    nodes_count: u8,
    /// The tick period: ticks fire at `tick_ms`, `2 * tick_ms`, ... of virtual time.
    tick_ms: u32,
    /// `id == .none` (asserted); node slot `i` gets id `i + 1`.
    raft: raft.Config,
    network: Network.Model,
    faults: Faults,
    proposals: Proposals,
    changes: Changes = .none,
    /// A node that leads is told to give the lead to another one every `[1, this]` ms
    /// (`Driver.hand_over`); 0 for never.
    hand_over_interval_ms_max: u32 = 0,
    /// Snapshots are written while the node goes on (`StateMachine.SnapshotError.SnapshotLater`):
    /// at each tick a quarter of those that wait are done, and now and then one fails.
    snapshots_later: bool = false,
    /// What messages and proposals bring to a disk waits there for that of others
    /// (`Driver.receive_more`), now and then until the next tick, and a crash can come before.
    syncs_later: bool = false,
    /// After the run, everything is mended and the cluster gets so much time at most to agree
    /// (`Simulation.settle`); 0 to end without it.
    settle_ms_max: u64 = 0,
    /// The KV workload (plan 004 item 10); `clients_count == 0` is no workload.
    workload: Workload.Options,
    /// Operations the workload may invoke, and the size of the history checker (> 0).
    history_ops_max: u32,
    /// Search placements `check(.linearizability)` may spend before `CheckInconclusive`.
    search_steps_max: u64,
    /// Events a simulation may run before `EventsExhausted`.
    events_max: u64,
    /// Terms the checker tracks before `TermsExhausted`.
    terms_max: u32,
    /// The highest log index the checker can remember as chosen (>= `raft.log_entries_max`)
    /// before `ChosenExhausted`; a compacting node commits far past its own log window.
    chosen_entries_max: u32,
    plant: Plant,

    /// A healthy, lossless, fault-free cluster of `nodes_count` nodes: delays 1..10 ms,
    /// 10 ms ticks, election timeout 100..200 ms, heartbeat 30 ms, 64-entry logs of at most
    /// `command_bytes` data bytes per entry (room for one KV command), 4 entries per message,
    /// and no workload (`clients_count == 0`).
    pub fn quiet(seed: u64, nodes_count: u8) Options {
        assert(nodes_count >= 2);
        assert(nodes_count <= nodes_max);
        return .{
            .seed = seed,
            .nodes_count = nodes_count,
            .tick_ms = 10,
            .raft = .{
                .id = .none,
                .protocol_version = types.protocol_version_current,
                .election_ticks = 10,
                .heartbeat_ticks = 3,
                .voters_max = nodes_count,
                .learners_max = 0,
                .inflight_max = 4,
                .log_entries_max = 64,
                .log_bytes_max = 64 * workload_module.command_bytes,
                // Compaction is off in the presets; a caller turns it on with `compact`.
                .snapshot_entries_min = 0,
                .snapshot_trailing = 0,
                .reads_max = 8,
                .message_limits = .{
                    .entries_max = 4,
                    .entry_bytes_max = workload_module.command_bytes,
                    .snapshot_bytes_max = 0,
                },
            },
            .network = .{
                .messages_max = 64,
                .delay_ms_min = 1,
                .delay_ms_max = 10,
                .loss_percent = 0,
                .duplicate_percent = 0,
            },
            .faults = Faults.none,
            .proposals = Proposals.none,
            .workload = .{
                .clients_count = 0,
                .keys_count = 1,
                .put_percent = 50,
                .op_interval_ms_max = 1,
                .fault = .none,
            },
            .history_ops_max = 256,
            .search_steps_max = 10_000_000,
            .events_max = 200_000,
            .terms_max = 256,
            .chosen_entries_max = 4096,
            .plant = .none,
        };
    }

    /// 3 nodes (even seed) or 5 (odd seed), a lossy, duplicating, slower network, and the KV
    /// workload on: 3 clients over 4 keys, half of the commands puts, one every 1..40 ms.
    pub fn sweep(seed: u64) Options {
        var options = quiet(seed, if (seed % 2 == 0) 3 else 5);
        // Every fourth pair of seeds has a slow network: the way there and back takes longer than a
        // heartbeat (30 ms), so answers come when the leader has asked again already.
        options.network.delay_ms_max = if (seed / 2 % 4 == 3) 40 else 15;
        options.network.loss_percent = 5;
        options.network.duplicate_percent = 5;
        options.workload = .{
            .clients_count = 3,
            .keys_count = 4,
            .put_percent = 50,
            .op_interval_ms_max = 40,
            .fault = .none,
        };
        // In every third seed leaders give their place away, about as often as they lose it.
        if (seed % 3 == 0) options.hand_over_interval_ms_max = 1000;
        assert(options.workload.put_percent < 100);
        assert(options.network.delay_ms_max >= options.network.delay_ms_min);
        assert(options.network.loss_percent <= 100);
        return options;
    }

    /// Turns compaction on: a node takes a snapshot after every `entries_min` applied entries and
    /// keeps `trailing` entries below it, and a message can carry one whole KV snapshot.
    /// Preconditions: `trailing < entries_min`, below the log's slots; the workload's keys are set.
    pub fn compact(options: *Options, entries_min: u32, trailing: u32) void {
        assert(entries_min > 0);
        assert(entries_min < options.raft.log_entries_max);
        assert(trailing < entries_min);
        options.raft.snapshot_entries_min = entries_min;
        options.raft.snapshot_trailing = trailing;
        options.raft.message_limits.snapshot_bytes_max =
            KvStateMachine.snapshot_bytes(options.workload.keys_count);
        assert(sim_snapshots.compaction_on(&options.raft));
    }

    /// Turns membership changes on: one asked for every `[1, interval_ms_max]` ms, in a cluster
    /// that starts with `voters_first` voters. Makes room for the entries that they are.
    pub fn reconfigure(options: *Options, interval_ms_max: u32, voters_first: u8) void {
        assert(interval_ms_max > 0);
        assert(voters_first >= 1);
        assert(voters_first <= options.nodes_count);
        const raft_config = &options.raft;
        const bytes = changes_module.entry_bytes_max(options.nodes_count);
        const entry_bytes = @max(raft_config.message_limits.entry_bytes_max, bytes);
        raft_config.message_limits.entry_bytes_max = entry_bytes;
        raft_config.log_bytes_max = raft_config.log_entries_max * entry_bytes;
        raft_config.learners_max = options.nodes_count;
        options.changes = .{ .interval_ms_max = interval_ms_max, .voters_first = voters_first };
    }
};

/// What a run did; two runs of one seed agree on every field, `digest` included.
pub const Stats = struct {
    events: u64,
    leader_terms: u32,
    committed_max: u64,
    applied: u64,
    crashes: u32,
    torn_crashes: u32,
    /// Crashes that dropped at least one unsynced write (the ones that can break persistence).
    lossy_crashes: u32,
    restarts: u32,
    /// Times a node cut a diverged suffix off its log (`CrashStore.truncate` calls).
    truncates: u64,
    /// Seeded cuts started.
    partitions: u32,
    /// Seeded proposals a leader accepted (`ProposeNotLeader` and `ProposeLogFull` do not
    /// count).
    proposed: u64,
    /// Snapshots a driver took and saved, and snapshots a follower installed.
    snapshots: u64,
    installs: u64,
    /// Of the snapshots, those that came when more had been applied, and asked for but never came.
    snapshots_late: u64,
    snapshots_abandoned: u64,
    /// Membership changes that a leader has begun. It begins none before the last one is over.
    changes: u64,
    /// Times a leader has told another node to lead.
    hand_overs: u64,
    workload: Workload.Stats,
    network: Network.Stats,
    /// A hash of the network trace, the event count, the clock, every applied entry's
    /// fingerprint in apply order, and every node's final status (amends ADR-008: the log
    /// itself is covered through those, so `stats()` stays O(nodes)).
    digest: u64,
};

/// Limits of the harness itself; not safety violations. `HistoryTooLong` and `CheckInconclusive`
/// come from `check(.linearizability)`.
pub const LimitError = error{
    EventsExhausted,
    TermsExhausted,
    ChosenExhausted,
    HistoryTooLong,
    CheckInconclusive,
};

/// The cluster was whole and yet did not agree in time (`Simulation.settle`), or a node went on
/// leading alone.
pub const LivenessError = error{
    /// No node leads a settled configuration.
    NoLeader,
    /// A member of the leader's configuration has not applied all of its log.
    MemberBehind,
    /// A node leads though it has been cut off for longer than an election timeout.
    LeaderWithoutQuorum,
};

/// Everything a node, its store or its state machine can report through a `Driver`.
pub const NodeError = raft.InvariantError || raft.InitError || raft.ReceiveError ||
    raft.ProposeError || Network.InvariantError || interfaces.LogStore.WriteError ||
    interfaces.LogStore.ReadError || interfaces.StateMachine.ApplyError ||
    CrashStore.InvariantError || workload_module.KvStateMachine.InvariantError ||
    Workload.InvariantError || Driver.Fault || Driver.InitError || raft.ConfChangeError ||
    raft.ReadIndexError;

/// `Options` the simulation refuses at `init`, before it allocates anything.
pub const OptionsError = error{
    PartitionPercentInvalid,
    PartitionDurationInvalid,
    FaultIntervalInvalid,
    ProposalBytesInvalid,
    ProposalCountInvalid,
    CrashPercentInvalid,
    TornPercentInvalid,
    DownDurationInvalid,
} || workload_hooks.OptionsError;

pub const Error = invariants.Violation || LimitError || LivenessError || NodeError ||
    OptionsError;

/// Where a run stopped; `seed` alone replays it.
pub const Report = struct { seed: u64, event_index: u64, violation: Error };

/// What the next event is and when it happens. At equal times the order is the declaration
/// order: `deliver < tick < restart < fault < heal < propose < command < change < hand_over`.
/// `slot` is the node of a `restart`.
const Event = struct {
    kind: enum(u8) { deliver, tick, restart, fault, heal, propose, command, change, hand_over },
    time_ms: u64,
    slot: u8,
};

pub const Simulation = struct {
    /// Public for scripted partitions (PRD §4.5).
    network: Network,
    /// Read-only from outside.
    virtual_clock: VirtualClock,
    options: Options,
    checker: Checker,
    workload: Workload,
    history_checker: HistoryChecker,
    nodes: [nodes_max]SimNode,
    /// Virtual time of the next tick event.
    tick_next_ms: u64,
    events: u64,
    applied_total: u64,
    applied_digest: u64,
    failed: ?Error,
    /// The seeded fault stream (`derive_seed(.faults)`), drawn only by fault events.
    faults_prng: Prng,
    /// Virtual time of the next fault draw; `maxInt(u64)` when faults are off.
    fault_next_ms: u64,
    crashes: u32,
    torn_crashes: u32,
    lossy_crashes: u32,
    restarts: u32,
    partitions: u32,
    proposed: u64,
    cut_slot: ?u8,
    /// Since when it has led alone, with the configuration of which index (`check_cut`).
    cut_since_ms: u64,
    cut_configuration: types.Index,
    heal_at_ms: u64,
    propose_next_ms: u64,
    workload_prng: Prng,
    propose_seq: u8,
    /// The seeded membership changes (`derive_seed(.faults, 1)`), and when the next one is due.
    changes_prng: Prng,
    /// When what waits for a disk is synced.
    syncs_prng: Prng,
    change_next_ms: u64,
    changes: u64,
    /// Draws when a leader gives its place away, and which one (`derive_seed(.faults, 3)`).
    hand_overs_prng: Prng,
    hand_over_next_ms: u64,
    hand_overs: u64,
    /// Draws when a snapshot is written (`derive_seed(.faults, 2)`).
    snapshots_prng: Prng,
    /// `settle` has begun: no new faults and no new work.
    settling: bool,
    /// Snapshots saved and installed, and what the checker was told about each node.
    snapshots: sim_snapshots.Tracker,

    /// In place: the simulation must not move afterwards. Builds the cluster from `options`
    /// (ADR-008 argument order: `io` then `gpa`). On error nothing is left allocated.
    pub fn init(
        simulation: *Simulation,
        io: Io,
        gpa: Allocator,
        options: *const Options,
    ) Error!void {
        assert(options.raft.id == .none);
        assert(options.nodes_count >= 2);
        assert(options.nodes_count <= nodes_max);
        assert(options.tick_ms > 0);
        assert(options.events_max < std.math.maxInt(u64));
        try options_validate(options);

        simulation.options = options.*;
        simulation.virtual_clock = VirtualClock.init(0);
        simulation.tick_next_ms = options.tick_ms;
        simulation.events = 0;
        simulation.applied_total = 0;
        simulation.applied_digest = 0;
        simulation.failed = null;
        simulation.crashes = 0;
        simulation.torn_crashes = 0;
        simulation.lossy_crashes = 0;
        simulation.restarts = 0;
        simulation.partitions = 0;
        simulation.proposed = 0;
        simulation.cut_slot = null;
        simulation.heal_at_ms = std.math.maxInt(u64);
        simulation.propose_seq = 0;
        simulation.snapshots = sim_snapshots.Tracker.empty;
        simulation.schedule_start(options);

        const network_options: Network.Options = .{
            .nodes_count = options.nodes_count,
            .message_limits = options.raft.message_limits,
            .model = options.network,
            .fault = fault_of(options.plant),
        };
        const network_prng = Prng.init(prng_module.derive_seed(options.seed, .network, 0));
        try simulation.network.init(gpa, &network_options, &simulation.virtual_clock, network_prng);
        errdefer simulation.network.deinit(gpa);

        try simulation.checker.init(gpa, .{
            .nodes_count = options.nodes_count,
            .log_entries_max = options.raft.log_entries_max,
            .chosen_entries_max = options.chosen_entries_max,
            .terms_max = options.terms_max,
        });
        errdefer simulation.checker.deinit(gpa);

        try simulation.workload_start(gpa, options);
        errdefer simulation.workload.deinit(gpa);

        try simulation.history_checker.init(gpa, .{
            .history_ops_max = options.history_ops_max,
            .keys_max = options.workload.keys_count,
            .search_steps_max = options.search_steps_max,
        });
        errdefer simulation.history_checker.deinit(gpa);

        var built: u8 = 0;
        errdefer for (simulation.nodes[0..built]) |*sim_node| sim_node.deinit(io, gpa);

        for (0..options.nodes_count) |slot| {
            try simulation.node_build(io, gpa, @intCast(slot));
            built += 1;
        }
        assert(built == options.nodes_count);
        assert(simulation.events == 0);
    }

    /// Seeds the fault and proposal streams and draws the first fault and proposal times.
    fn schedule_start(simulation: *Simulation, options: *const Options) void {
        simulation.faults_prng = Prng.init(prng_module.derive_seed(options.seed, .faults, 0));
        simulation.snapshots_prng = Prng.init(prng_module.derive_seed(options.seed, .faults, 2));
        simulation.fault_next_ms = std.math.maxInt(u64);
        simulation.workload_prng = Prng.init(prng_module.derive_seed(options.seed, .workload, 0));
        simulation.propose_next_ms = std.math.maxInt(u64);
        if (options.proposals.interval_ms_max > 0) {
            const im: u64 = options.proposals.interval_ms_max;
            simulation.propose_next_ms = 1 + simulation.workload_prng.uint_less_than(im);
        }
        if (options.faults.fault_interval_ms_max > 0) {
            const interval_ms_max: u64 = options.faults.fault_interval_ms_max;
            simulation.fault_next_ms = 1 + simulation.faults_prng.uint_less_than(interval_ms_max);
        }
        simulation.changes_prng = Prng.init(prng_module.derive_seed(options.seed, .faults, 1));
        simulation.syncs_prng = Prng.init(prng_module.derive_seed(options.seed, .faults, 2));
        simulation.change_next_ms = std.math.maxInt(u64);
        simulation.changes = 0;
        simulation.settling = false;
        simulation.cut_since_ms = 0;
        simulation.cut_configuration = .zero;
        if (options.changes.interval_ms_max > 0) {
            const interval_ms_max: u64 = options.changes.interval_ms_max;
            simulation.change_next_ms = 1 + simulation.changes_prng.uint_less_than(interval_ms_max);
        }
        simulation.hand_overs_prng = Prng.init(prng_module.derive_seed(options.seed, .faults, 3));
        simulation.hand_over_next_ms = std.math.maxInt(u64);
        simulation.hand_overs = 0;
        if (options.hand_over_interval_ms_max > 0) {
            const prng = &simulation.hand_overs_prng;
            const interval_ms_max: u64 = options.hand_over_interval_ms_max;
            simulation.hand_over_next_ms = 1 + prng.uint_less_than(interval_ms_max);
        }
        assert(simulation.propose_next_ms > 0);
        assert(simulation.fault_next_ms > 0);
    }

    /// Builds the workload from its own `derive_seed(.workload, 1)` stream (lane 0 is the
    /// seeded `Proposals`). The `ack_uncommitted` plant turns the workload's fault on.
    fn workload_start(
        simulation: *Simulation,
        gpa: Allocator,
        options: *const Options,
    ) Allocator.Error!void {
        const seed = prng_module.derive_seed(options.seed, .workload, 1);
        const spec = workload_spec(options);
        try simulation.workload.init(gpa, spec, options.history_ops_max, Prng.init(seed));
    }

    /// The workload settings in effect: `options.workload` with the `ack_uncommitted` plant
    /// turned into the workload's fault. `options_validate` and `workload_start` share it.
    fn workload_spec(options: *const Options) Workload.Options {
        var spec = options.workload;
        if (options.plant == .ack_uncommitted) spec.fault = .ack_uncommitted;
        if (options.plant == .stale_read) spec.fault = .stale_read;
        return spec;
    }

    /// Refuses fault, proposal and snapshot settings that could never run, before `init`
    /// allocates.
    fn options_validate(options: *const Options) OptionsError!void {
        const faults = options.faults;
        if (faults.crash_percent > 100) return error.CrashPercentInvalid;
        if (faults.torn_percent > 100) return error.TornPercentInvalid;
        if (faults.crash_percent > 0 and faults.down_ms_max == 0) return error.DownDurationInvalid;
        if (faults.partition_percent > 100) return error.PartitionPercentInvalid;
        if (faults.partition_percent > 0) {
            if (faults.fault_interval_ms_max == 0) return error.FaultIntervalInvalid;
            if (faults.partition_ms_max == 0) return error.PartitionDurationInvalid;
        }
        try workload_hooks.validate(
            workload_spec(options),
            options.history_ops_max,
            options.search_steps_max,
            options.raft.message_limits.entry_bytes_max,
        );
        // After the workload check, which refuses `keys_count == 0`: a whole KV snapshot must fit.
        if (!sim_snapshots.buffers_fit(&options.raft, options.workload.keys_count)) {
            return error.WorkloadInvalid;
        }
        if (options.proposals.interval_ms_max > 0) {
            const bytes_max = options.raft.message_limits.entry_bytes_max;
            if (options.proposals.data_bytes == 0) return error.ProposalBytesInvalid;
            if (options.proposals.data_bytes > bytes_max) return error.ProposalBytesInvalid;
            if (options.proposals.entries_count == 0) return error.ProposalCountInvalid;
        }
    }

    /// Frees everything `init` allocated, with the same `gpa`.
    pub fn deinit(simulation: *Simulation, io: Io, gpa: Allocator) void {
        assert(simulation.options.nodes_count >= 2);
        assert(simulation.options.nodes_count <= nodes_max);
        const nodes = simulation.nodes[0..simulation.options.nodes_count];
        for (nodes) |*sim_node| sim_node.deinit(io, gpa);
        simulation.history_checker.deinit(gpa);
        simulation.workload.deinit(gpa);
        simulation.checker.deinit(gpa);
        simulation.network.deinit(gpa);
        simulation.* = undefined;
    }

    /// Runs the one event with the least `(time_ms, kind)`, then checks every node's
    /// `check_invariants()`, the network's, and the `Checker`. At `events_max` events
    /// already run it returns `EventsExhausted` without running one. Precondition: no earlier
    /// step latched a violation.
    pub fn step(simulation: *Simulation, io: Io) Error!void {
        assert(simulation.events <= simulation.options.events_max);
        simulation.failed_allowed();
        if (simulation.events == simulation.options.events_max) {
            return simulation.latch(error.EventsExhausted);
        }

        try simulation.event_step(io, simulation.event_next());
    }

    /// Steps while the next event is due at or before `time_ms`, then advances the clock to
    /// `time_ms`. Reaching `events_max` before that is `EventsExhausted`.
    /// Precondition: `time_ms` is not before `virtual_clock.time_ms`.
    pub fn run_until(simulation: *Simulation, io: Io, time_ms: u64) Error!void {
        assert(time_ms >= simulation.virtual_clock.time_ms);
        simulation.failed_allowed();
        if (simulation.failed) |failure| return failure; // Only `EventsExhausted`, latched.
        // Each pass runs one event or returns, and `step` refuses past `events_max`.
        for (0..simulation.options.events_max + 1) |_| {
            const event = simulation.event_next();
            if (event.time_ms > time_ms) {
                simulation.virtual_clock.advance_to(time_ms);
                return;
            }
            if (simulation.events == simulation.options.events_max) {
                return simulation.latch(error.EventsExhausted);
            }
            try simulation.event_step(io, event);
        }
        unreachable; // Proof: `events` grows per pass and the pass fails at `events_max`.
    }

    /// Mends everything (cuts heal, crashed nodes come back, nothing else is asked for) and runs
    /// until the cluster agrees: one node leads a settled configuration and every member of it has
    /// applied the leader's whole log. If that takes more than `duration_ms_max` it is `NoLeader`
    /// or `MemberBehind`. Messages are still lost as `Options.network` says. Precondition: no
    /// earlier step latched a violation, and the logs are compacted or have room: a full log
    /// takes no new leader's first entry.
    pub fn settle(simulation: *Simulation, io: Io, duration_ms_max: u64) Error!void {
        assert(duration_ms_max > 0);
        simulation.failed_allowed();
        simulation.settling = true;
        simulation.fault_next_ms = std.math.maxInt(u64);
        simulation.propose_next_ms = std.math.maxInt(u64);
        simulation.change_next_ms = std.math.maxInt(u64);
        simulation.hand_over_next_ms = std.math.maxInt(u64);
        simulation.heal_at_ms = std.math.maxInt(u64);
        simulation.network.heal();
        simulation.cut_slot = null;

        const step_ms = 10 * @as(u64, simulation.options.tick_ms);
        const end_ms = simulation.virtual_clock.time_ms + duration_ms_max;
        for (0..duration_ms_max) |_| {
            const next_ms = @min(simulation.virtual_clock.time_ms + step_ms, end_ms);
            try simulation.run_until(io, next_ms);
            simulation.check_settled() catch |err| {
                if (next_ms == end_ms) return simulation.latch(err);
                continue;
            };
            return;
        }
        unreachable; // Proof: each pass moves the clock by a millisecond or more.
    }

    /// A node that is cut off from all others does not lead for much longer than an election
    /// timeout, unless it is a quorum by itself or has just changed the members: the new ones get
    /// as long to answer. Call after every tick.
    fn check_cut(simulation: *Simulation) LivenessError!void {
        const slot = simulation.cut_slot orelse return;
        const now_ms = simulation.virtual_clock.time_ms;
        const sim_node = &simulation.nodes[slot];
        const node = &sim_node.driver.node;
        const alone = !sim_node.down and node.role == .leader and
            !membership.quorum_reached(&node.configuration, &.{node.config.id});
        if (!alone or node.configuration_index != simulation.cut_configuration) {
            simulation.cut_since_ms = now_ms;
            simulation.cut_configuration = if (alone) node.configuration_index else .zero;
            return;
        }
        // The last answers were on their way when it was cut off, and came between two ticks.
        const ticks: u64 = node.config.election_ticks + 2;
        const grace_ms = ticks * simulation.options.tick_ms;
        if (now_ms - simulation.cut_since_ms > grace_ms + simulation.options.network.delay_ms_max) {
            return error.LeaderWithoutQuorum;
        }
    }

    /// Whether the cluster agrees, see `settle`.
    fn check_settled(simulation: *const Simulation) LivenessError!void {
        const nodes = simulation.nodes[0..simulation.options.nodes_count];
        const leader = for (nodes) |*sim_node| {
            if (sim_node.down) continue;
            const node = &sim_node.driver.node;
            const node_status = node.status();
            if (node_status.role != .leader) continue;
            if (node.configuration.voters_outgoing.len > 0) continue;
            if (node_status.commit_index != node_status.last_index) continue;
            break node;
        } else return error.NoLeader;
        const last_index = leader.status().last_index;
        for ([_][]const NodeId{
            leader.configuration.voters,
            leader.configuration.learners,
        }) |members| for (members) |member| {
            const sim_node = &nodes[@intCast(@backingInt(member) - 1)];
            if (sim_node.down) return error.MemberBehind;
            const applied = sim_node.driver.node.status().applied_index;
            if (applied != last_index) return error.MemberBehind;
        };
    }

    /// A scripted proposal to node `node_index` (ADR-008 amendment: item 10's workload makes
    /// proposals itself). Not an event: `stats().events` is unchanged. Runs the same checks as
    /// `step`. `ProposeNotLeader`, `ProposeTooLarge` and `ProposeLogFull` are returned, mutate
    /// nothing and latch nothing.
    pub fn propose(
        simulation: *Simulation,
        io: Io,
        node_index: u8,
        data: []const u8,
    ) Error!void {
        assert(node_index < simulation.options.nodes_count);
        assert(!simulation.nodes[node_index].down);
        simulation.failed_allowed();
        _ = simulation.nodes[node_index].driver.propose(io, data) catch |err| switch (err) {
            error.ProposeNotLeader, error.ProposeTooLarge, error.ProposeLogFull => return err,
            else => blk: {
                simulation.node_fault(io, node_index, err) catch |fault| {
                    return simulation.latch(fault);
                };
                break :blk undefined;
            },
        };
        simulation.check_after() catch |err| return simulation.latch(err);
    }

    /// The first latched violation of `property`. `.linearizability` runs the `HistoryChecker`
    /// over the workload's history: `Linearizability` if none exists, `CheckInconclusive` if
    /// the search budget ran out (never a pass), `HistoryTooLong` past `history_ops_max`.
    pub fn check(simulation: *Simulation, property: invariants.Property) Error!void {
        assert(simulation.options.nodes_count >= 2);
        switch (property) {
            .linearizability => {
                try simulation.workload.check_invariants();
                try simulation.history_checker.check(simulation.workload.history());
            },
            .election_safety,
            .leader_append_only,
            .log_matching,
            .leader_completeness,
            .state_machine_safety,
            => try simulation.checker.check(property),
        }
    }

    /// Scripted clean crash of node `node_index` (not an event): the driver is dropped and the
    /// store keeps every unsynced op (none, between events). It stays down until `restart`.
    /// Precondition: the node is up.
    pub fn crash(simulation: *Simulation, io: Io, node_index: u8) void {
        assert(node_index < simulation.options.nodes_count);
        assert(!simulation.nodes[node_index].down);
        const sim_node = &simulation.nodes[node_index];
        simulation.node_down(io, node_index, sim_node.store.unsynced_count(), false);
        assert(sim_node.restart_at_ms == null);
    }

    /// Restarts a crashed node (not an event): a fresh `Driver.init` over the same store and
    /// the node's reset memory; the `Checker` forgets its volatile state. Precondition: the
    /// node is down.
    pub fn restart(simulation: *Simulation, io: Io, node_index: u8) Error!void {
        assert(node_index < simulation.options.nodes_count);
        assert(simulation.nodes[node_index].down);
        simulation.node_restart(io, node_index) catch |err| return simulation.latch(err);
        assert(simulation.nodes[node_index].restart_at_ms == null);
    }

    /// Null when the node is down.
    pub fn status(simulation: *const Simulation, node_index: u8) ?raft.Status {
        assert(node_index < simulation.options.nodes_count);
        assert(simulation.options.nodes_count <= nodes_max);
        const sim_node = &simulation.nodes[node_index];
        if (sim_node.down) return null;
        return sim_node.driver.node.status();
    }

    pub fn stats(simulation: *const Simulation) Stats {
        assert(simulation.options.nodes_count >= 2);
        const checker_stats = simulation.checker.stats();
        const result: Stats = .{
            .events = simulation.events,
            .leader_terms = checker_stats.leader_terms,
            .committed_max = checker_stats.committed_max,
            .applied = simulation.applied_total,
            .crashes = simulation.crashes,
            .torn_crashes = simulation.torn_crashes,
            .lossy_crashes = simulation.lossy_crashes,
            .restarts = simulation.restarts,
            .truncates = simulation.truncates_total(),
            .partitions = simulation.partitions,
            .proposed = simulation.proposed,
            .snapshots = simulation.snapshots.saved,
            .installs = simulation.snapshots.installs,
            .snapshots_late = simulation.snapshots.late,
            .snapshots_abandoned = simulation.snapshots.abandoned,
            .changes = simulation.changes,
            .hand_overs = simulation.hand_overs,
            .workload = simulation.workload.stats(),
            .network = simulation.network.stats(),
            .digest = simulation.digest(),
        };
        assert(result.events <= simulation.options.events_max);
        return result;
    }

    fn truncates_total(simulation: *const Simulation) u64 {
        var total: u64 = 0;
        for (simulation.nodes[0..simulation.options.nodes_count]) |*n| total += n.store.truncates;
        return total;
    }

    /// Only after a step, `run_until` or `propose` returned a limit or violation error:
    /// carries `Options.seed`, the event count at that point and the error.
    pub fn report(simulation: *const Simulation) Report {
        assert(simulation.failed != null); // Caller contract, see above.
        assert(simulation.events <= simulation.options.events_max);
        return .{
            .seed = simulation.options.seed,
            .event_index = simulation.events,
            .violation = simulation.failed.?,
        };
    }

    /// Callers may continue only after no failure or a latched `EventsExhausted` (asserted:
    /// any other latched failure is a caller bug). `EventsExhausted` is simply stepped again.
    fn failed_allowed(simulation: *const Simulation) void {
        assert(simulation.events <= simulation.options.events_max);
        const failure = simulation.failed orelse return;
        assert(failure == error.EventsExhausted);
    }

    /// Records `err` as the failure of this run and returns it.
    fn latch(simulation: *Simulation, err: Error) Error {
        assert(simulation.events <= simulation.options.events_max);
        if (simulation.failed == null) simulation.failed = err;
        return err;
    }

    /// The earliest event by `(time_ms, kind)`: a delivery due by the next tick, the tick, the
    /// earliest scheduled restart, the next fault draw.
    fn event_next(simulation: *const Simulation) Event {
        const now_ms = simulation.virtual_clock.time_ms;
        var best: Event = .{ .kind = .tick, .time_ms = simulation.tick_next_ms, .slot = 0 };
        assert(best.time_ms >= now_ms);
        if (simulation.network.next_due_ms()) |due_ms| {
            if (due_ms <= best.time_ms) {
                best = .{ .kind = .deliver, .time_ms = @max(due_ms, now_ms), .slot = 0 };
            }
        }
        for (simulation.nodes[0..simulation.options.nodes_count], 0..) |*sim_node, slot| {
            const restart_ms = sim_node.restart_at_ms orelse continue;
            if (restart_ms < best.time_ms) {
                best = .{ .kind = .restart, .time_ms = restart_ms, .slot = @intCast(slot) };
            }
        }
        if (simulation.fault_next_ms < best.time_ms) {
            best = .{ .kind = .fault, .time_ms = simulation.fault_next_ms, .slot = 0 };
        }
        if (simulation.heal_at_ms < best.time_ms) {
            best = .{ .kind = .heal, .time_ms = simulation.heal_at_ms, .slot = 0 };
        }
        if (simulation.propose_next_ms < best.time_ms) {
            best = .{ .kind = .propose, .time_ms = simulation.propose_next_ms, .slot = 0 };
        }
        const command_ms = if (simulation.settling) null else simulation.workload.next_due_ms();
        if (command_ms) |due_ms| {
            if (due_ms < best.time_ms) best = .{ .kind = .command, .time_ms = due_ms, .slot = 0 };
        }
        if (simulation.change_next_ms < best.time_ms) {
            best = .{ .kind = .change, .time_ms = simulation.change_next_ms, .slot = 0 };
        }
        if (simulation.hand_over_next_ms < best.time_ms) {
            best = .{ .kind = .hand_over, .time_ms = simulation.hand_over_next_ms, .slot = 0 };
        }
        assert(best.time_ms >= now_ms);
        return best;
    }

    /// Advances the clock to `event`, runs it and checks everything; latches any failure.
    fn event_step(simulation: *Simulation, io: Io, event: Event) Error!void {
        assert(event.time_ms >= simulation.virtual_clock.time_ms);
        assert(simulation.events < simulation.options.events_max);
        simulation.virtual_clock.advance_to(event.time_ms);
        simulation.events += 1;
        simulation.event_run(io, event) catch |err| return simulation.latch(err);
        simulation.check_after() catch |err| return simulation.latch(err);
    }

    /// Runs `event`; the clock already stands at its time.
    fn event_run(simulation: *Simulation, io: Io, event: Event) Error!void {
        assert(simulation.virtual_clock.time_ms == event.time_ms);
        switch (event.kind) {
            .deliver => {
                // Null: the due message crossed a cut link and was consumed (`dropped_cut`).
                const message = simulation.network.pop_due() orelse return;
                const target = message.header().to;
                assert(target != .none);
                const slot: u8 = @intCast(@backingInt(target) - 1);
                assert(slot < simulation.options.nodes_count);
                if (simulation.nodes[slot].down) return simulation.network.drop_down();
                simulation.nodes[slot].driver.receive_more(io, message) catch |err| {
                    return simulation.node_fault(io, slot, err);
                };
                if (!try simulation.sync_draw(io, slot)) return;
                simulation.reads_collect(slot);
            },
            .tick => {
                simulation.tick_next_ms += simulation.options.tick_ms;
                for (0..simulation.options.nodes_count) |slot| {
                    if (simulation.nodes[slot].down) continue;
                    simulation.nodes[slot].driver.poll(io) catch |err| {
                        try simulation.node_fault(io, @intCast(slot), err);
                        continue;
                    };
                    simulation.reads_collect(@intCast(slot));
                }
                try simulation.snapshots_come(io);
                try simulation.check_cut();
            },
            .restart => try simulation.node_restart(io, event.slot),
            .fault => simulation.fault_draw(io),
            .heal => {
                simulation.network.heal();
                simulation.cut_slot = null;
                simulation.heal_at_ms = std.math.maxInt(u64);
            },
            .propose => try simulation.propose_draw(io),
            .command => try simulation.command_draw(io),
            .change => try simulation.change_draw(io),
            .hand_over => try simulation.hand_over_draw(io),
        }
    }

    /// Some of the snapshots that nodes wait for are written now, or have failed.
    fn snapshots_come(simulation: *Simulation, io: Io) Error!void {
        for (0..simulation.options.nodes_count) |slot| {
            const sim_node = &simulation.nodes[slot];
            if (sim_node.down or !sim_node.kv.holds) continue;
            assert(sim_node.driver.snapshot_awaited() != null);
            const draw = simulation.snapshots_prng.uint_less_than(32);
            if (draw == 0) {
                _ = sim_node.kv.held_take();
                sim_node.driver.snapshot_abandon();
                simulation.snapshots.abandoned += 1;
            } else if (draw <= 8) {
                sim_node.driver.snapshot_finish(io, sim_node.kv.held_take()) catch |err| {
                    try simulation.node_fault(io, @intCast(slot), err);
                };
            }
        }
    }

    /// Hands the reads that the last call of node `slot`'s driver has completed to the workload.
    /// Every call that may complete one is followed by this before the node applies anything else.
    fn reads_collect(simulation: *Simulation, slot: u8) void {
        assert(slot < simulation.options.nodes_count);
        assert(simulation.events > 0);
        const sim_node = &simulation.nodes[slot];
        workload_hooks.reads_collect(&simulation.workload, sim_node, slot, simulation.events);
    }

    /// One seeded membership change (`changes.zig`); the next one is due `[1, interval_ms_max]` ms
    /// from now.
    fn change_draw(simulation: *Simulation, io: Io) Error!void {
        const interval_ms_max: u64 = simulation.options.changes.interval_ms_max;
        assert(interval_ms_max > 0);
        const prng = &simulation.changes_prng;
        const interval_ms = 1 + prng.uint_less_than(interval_ms_max);
        simulation.change_next_ms = simulation.virtual_clock.time_ms + interval_ms;
        const nodes = simulation.nodes[0..simulation.options.nodes_count];
        switch (changes_module.draw(io, nodes, prng)) {
            .refused => {},
            .accepted => simulation.changes += 1,
            .failed => |failure| return simulation.node_fault(io, failure.slot, failure.err),
        }
        for (nodes, 0..) |*sim_node, slot| {
            if (!sim_node.down) simulation.reads_collect(@intCast(slot));
        }
    }

    /// One seeded leader is told to give its place away; the next one is due
    /// `[1, hand_over_interval_ms_max]` ms from now. It takes commands meanwhile, which a host does
    /// not let it do: that must cost nothing but time either.
    fn hand_over_draw(simulation: *Simulation, io: Io) Error!void {
        const interval_ms_max: u64 = simulation.options.hand_over_interval_ms_max;
        assert(interval_ms_max > 0);
        const prng = &simulation.hand_overs_prng;
        const interval_ms = 1 + prng.uint_less_than(interval_ms_max);
        simulation.hand_over_next_ms = simulation.virtual_clock.time_ms + interval_ms;
        const nodes = simulation.nodes[0..simulation.options.nodes_count];
        const slot = changes_module.draw_leader(nodes, prng) orelse return;
        const told = nodes[slot].driver.hand_over(io) catch |err| {
            return simulation.node_fault(io, slot, err);
        };
        simulation.hand_overs += @intFromBool(told);
        simulation.reads_collect(slot);
    }

    /// A node returned `err` from its driver. A store failure armed by a torn crash is the
    /// crash: the node fail-stops, keeping a seeded prefix of its unsynced ops. Anything else
    /// is returned.
    fn node_fault(simulation: *Simulation, io: Io, slot: u8, err: Error) Error!void {
        assert(slot < simulation.options.nodes_count);
        const sim_node = &simulation.nodes[slot];
        assert(!sim_node.down);
        switch (err) {
            error.StoreIoFailed => {},
            else => return err,
        }
        if (!sim_node.torn_pending) return err;
        try simulation.last_commit(slot);
        const unsynced: u64 = sim_node.store.unsynced_count();
        const keep: u32 = @intCast(simulation.faults_prng.uint_less_than(unsynced + 1));
        simulation.node_down(io, slot, keep, true);
        simulation.restart_schedule(slot);
    }

    /// Tells the checker what node `slot` committed in the step that it now dies in, if it got as
    /// far as to apply it: all that this rests on was durable by then, and the peers may have been
    /// told. No client has heard of it.
    fn last_commit(simulation: *Simulation, slot: u8) Error!void {
        const sim_node = &simulation.nodes[slot];
        assert(!sim_node.down);
        const applied = sim_node.kv.drain();
        if (applied.len == 0) return;
        try simulation.checker.observe(&.{.{
            .node_index = slot,
            .status = sim_node.driver.node.status(),
            .log = sim_node.driver.node.entries(),
        }});
        for (applied) |*record| {
            try simulation.checker.applied(slot, record.index, record.entry_fingerprint);
        }
        assert(sim_node.kv.len == 0);
    }

    /// Takes node `slot` down: drops its driver, applies the crash to its store.
    fn node_down(simulation: *Simulation, io: Io, slot: u8, keep: u32, torn: bool) void {
        const sim_node = &simulation.nodes[slot];
        assert(!sim_node.down);
        assert(keep <= sim_node.store.unsynced_count());
        sim_node.driver.deinit(io, sim_node.fba.allocator());
        if (keep < sim_node.store.unsynced_count()) simulation.lossy_crashes += 1;
        sim_node.store.crash(keep);
        sim_node.down = true;
        sim_node.torn_pending = false;
        sim_node.restart_at_ms = null;
        simulation.workload.crashed(slot);
        simulation.crashes += 1;
        if (torn) simulation.torn_crashes += 1;
    }

    /// Schedules the restart of a seeded crash `[1, down_ms_max]` ms from now.
    fn restart_schedule(simulation: *Simulation, slot: u8) void {
        const sim_node = &simulation.nodes[slot];
        assert(sim_node.down);
        const down_ms_max: u64 = simulation.options.faults.down_ms_max;
        assert(down_ms_max > 0);
        const delay_ms = 1 + simulation.faults_prng.uint_less_than(down_ms_max);
        sim_node.restart_at_ms = simulation.virtual_clock.time_ms + delay_ms;
    }

    /// A fresh `Driver.init` over the node's store and reset memory; tells the `Checker`.
    fn node_restart(simulation: *Simulation, io: Io, slot: u8) Error!void {
        const sim_node = &simulation.nodes[slot];
        assert(sim_node.down);
        assert(sim_node.store.unsynced_count() == 0);
        sim_node.fba.reset();
        sim_node.kv.reset(); // The state machine is volatile: registers and undrained applies go.
        var config = simulation.options.raft;
        config.id = @fromBackingInt(@intCast(@as(u64, slot) + 1));
        sim_node.restart_at_ms = null;
        simulation.driver_start(io, slot, &config) catch |err| switch (err) {
            // The planted store reverted a hard state below its own log: the node detects the
            // corruption and refuses to start, so it stays down for good. An honest store
            // never does this: that is a bug, returned.
            error.RestoreInconsistent => {
                if (simulation.options.plant == .lose_synced_hard_state) return;
                return err;
            },
            else => return err,
        };
        sim_node.down = false;
        simulation.checker.restarted(slot);
        const node_status = sim_node.driver.node.status();
        try simulation.snapshots.restarted(&simulation.checker, slot, &node_status, &sim_node.kv);
        simulation.restarts += 1;
    }

    /// One seeded fault draw: with `crash_percent` a seeded up node crashes, torn with
    /// `torn_percent` (the store's next `arm_failure` call fails and the node goes down then).
    fn fault_draw(simulation: *Simulation, io: Io) void {
        const faults = simulation.options.faults;
        assert(faults.fault_interval_ms_max > 0);
        const prng = &simulation.faults_prng;
        const interval_ms = 1 + prng.uint_less_than(faults.fault_interval_ms_max);
        simulation.fault_next_ms = simulation.virtual_clock.time_ms + interval_ms;
        if (faults.partition_percent > 0 and simulation.cut_slot == null and
            prng.chance(faults.partition_percent)) simulation.partition_start();
        if (!prng.chance(faults.crash_percent)) return;
        var up: [nodes_max]u8 = undefined;
        var up_count: u8 = 0;
        for (simulation.nodes[0..simulation.options.nodes_count], 0..) |*sim_node, slot| {
            if (sim_node.down) continue;
            up[up_count] = @intCast(slot);
            up_count += 1;
        }
        if (up_count == 0) return;
        const slot = up[@intCast(prng.uint_less_than(up_count))];
        const sim_node = &simulation.nodes[slot];
        if (prng.chance(faults.torn_percent)) {
            const calls_until: u32 = @intCast(prng.uint_less_than(torn_calls_until_max));
            if (sim_node.torn_pending) return;
            sim_node.torn_pending = true;
            sim_node.store.arm_failure(calls_until);
            return;
        }
        // The power goes, so what no sync had brought to the disk may be gone.
        const unsynced = sim_node.store.unsynced_count();
        const keep = if (simulation.options.syncs_later)
            simulation.syncs_prng.uint_less_than(@as(u64, unsynced) + 1)
        else
            unsynced;
        simulation.node_down(io, slot, @intCast(keep), false);
        simulation.restart_schedule(slot);
    }

    /// Cuts one seeded node off from all the others (a seeded leader half the time) and
    /// schedules the heal `[1, partition_ms_max]` ms from now. Precondition: no cut is active
    /// and cuts are on.
    fn partition_start(simulation: *Simulation) void {
        assert(simulation.cut_slot == null);
        assert(simulation.options.faults.partition_ms_max > 0);
        const prng = &simulation.faults_prng;
        const count = simulation.options.nodes_count;
        var victim: u8 = @intCast(prng.uint_less_than(count));
        if (prng.chance(50)) {
            for (0..count) |slot| {
                const st = simulation.status(@intCast(slot)) orelse continue;
                if (st.role == .leader) victim = @intCast(slot);
            }
        }
        var storage: [nodes_max]u8 = undefined;
        var len: usize = 0;
        for (0..count) |other| {
            if (other == victim) continue;
            storage[len] = @intCast(other);
            len += 1;
        }
        assert(len == count - 1);
        simulation.network.set_partition(&.{victim}, storage[0..len]);
        simulation.cut_slot = victim;
        simulation.cut_since_ms = simulation.virtual_clock.time_ms;
        simulation.cut_configuration = .zero;
        simulation.partitions += 1;
        const duration_ms_max: u64 = simulation.options.faults.partition_ms_max;
        const duration_ms = 1 + prng.uint_less_than(duration_ms_max);
        simulation.heal_at_ms = simulation.virtual_clock.time_ms + duration_ms;
        assert(simulation.heal_at_ms > simulation.virtual_clock.time_ms);
    }

    /// One seeded proposal: a node that believes it leads proposes `entries_count` times
    /// `data_bytes` bytes (the first is a sequence number, wrapping at 256, the rest zero) and the
    /// next draw is scheduled `[1, interval_ms_max]` ms from now. No leader, `ProposeNotLeader` and
    /// `ProposeLogFull` are swallowed, and what is left of the entries is not proposed then.
    /// Precondition: proposals are on.
    fn propose_draw(simulation: *Simulation, io: Io) Error!void {
        const interval_ms_max: u64 = simulation.options.proposals.interval_ms_max;
        assert(interval_ms_max > 0);
        assert(simulation.options.proposals.data_bytes > 0);
        const prng = &simulation.workload_prng;
        const interval_ms = 1 + prng.uint_less_than(interval_ms_max);
        simulation.propose_next_ms = simulation.virtual_clock.time_ms + interval_ms;
        var leaders: [nodes_max]u8 = undefined;
        var leaders_count: u8 = 0;
        for (0..simulation.options.nodes_count) |slot| {
            const st = simulation.status(@intCast(slot)) orelse continue;
            if (st.role != .leader) continue;
            leaders[leaders_count] = @intCast(slot);
            leaders_count += 1;
        }
        if (leaders_count == 0) return;
        const slot = leaders[@intCast(prng.uint_less_than(leaders_count))];
        // `data_bytes` is a u8: the buffer holds any value `options_validate` accepts.
        var data: [std.math.maxInt(u8)]u8 = @splat(0);
        simulation.propose_seq +%= 1;
        data[0] = simulation.propose_seq;
        const len = simulation.options.proposals.data_bytes;
        const driver = &simulation.nodes[slot].driver;
        for (0..simulation.options.proposals.entries_count) |_| {
            _ = driver.propose_more(io, data[0..len]) catch |err| switch (err) {
                error.ProposeNotLeader, error.ProposeLogFull => return,
                // `options_validate` bounds `data_bytes` by `entry_bytes_max`: a harness bug.
                error.ProposeTooLarge => return err,
                else => return simulation.node_fault(io, slot, err),
            };
            simulation.reads_collect(slot);
            simulation.proposed += 1;
            if (!try simulation.sync_draw(io, slot)) return;
        }
    }

    /// After a call that leaves the sync to a later one: whether this node goes on. It has crashed
    /// if not.
    fn sync_draw(simulation: *Simulation, io: Io, slot: u8) Error!bool {
        const is_later = simulation.options.syncs_later;
        if (is_later and simulation.syncs_prng.uint_less_than(calls_per_sync) != 0) return true;
        simulation.nodes[slot].driver.settle(io) catch |err| {
            try simulation.node_fault(io, slot, err);
            return false;
        };
        return true;
    }

    /// One workload command (the draw schedules the next one): a seeded node that believes it
    /// leads proposes it. A refusal leaves no record; a store failure is handed to `node_fault`
    /// (the armed torn crash, which leaves the operation pending, or an error).
    fn command_draw(simulation: *Simulation, io: Io) Error!void {
        const now_ms = simulation.virtual_clock.time_ms;
        assert(simulation.workload.next_due_ms().? <= now_ms);
        assert(simulation.events > 0);
        const nodes = simulation.nodes[0..simulation.options.nodes_count];
        const outcome = workload_hooks.command_event(
            io,
            &simulation.workload,
            nodes,
            &simulation.workload_prng,
            now_ms,
            simulation.events,
        );
        switch (outcome) {
            .idle, .rejected => {},
            // Counted by `Workload.Stats`, not by `Stats.proposed`. A lone voter's read is done
            // by now, and so are reads that waited for this entry.
            .proposed => for (nodes, 0..) |*sim_node, slot| {
                if (!sim_node.down) simulation.reads_collect(@intCast(slot));
            },
            .failed => |failure| try simulation.node_fault(io, failure.slot, failure.err),
        }
    }

    /// The checks after every event: node and network invariants, the `Checker` over all
    /// nodes, then the drained applied records.
    fn check_after(simulation: *Simulation) Error!void {
        const count = simulation.options.nodes_count;
        var observations: [nodes_max]invariants.Observation = undefined;
        var up_count: u8 = 0;
        for (simulation.nodes[0..count], 0..) |*sim_node, slot| {
            try sim_node.store.check_invariants();
            if (sim_node.down) continue;
            try sim_node.driver.node.check_invariants();
            observations[up_count] = .{
                .node_index = @intCast(slot),
                .status = sim_node.driver.node.status(),
                .log = sim_node.driver.node.entries(),
            };
            up_count += 1;
        }
        try simulation.network.check_invariants();
        try simulation.checker.observe(observations[0..up_count]);
        try simulation.snapshots_report(); // Installs move applied indexes before `drain`.
        for (simulation.nodes[0..count], 0..) |*sim_node, slot| {
            try simulation.drain(@intCast(slot), &sim_node.kv);
        }
        assert(count <= nodes_max);
        simulation.failed_allowed();
    }

    /// Tells the checker about every snapshot saved or installed in this event, node by node.
    fn snapshots_report(simulation: *Simulation) Error!void {
        const count = simulation.options.nodes_count;
        assert(count <= nodes_max);
        for (simulation.nodes[0..count], 0..) |*sim_node, slot| {
            if (sim_node.down) continue;

            const node_status = sim_node.driver.node.status();
            try simulation.snapshots.report(
                &simulation.checker,
                @intCast(slot),
                &node_status,
                &sim_node.kv,
            );
        }
        assert(count >= 2);
        assert(simulation.snapshots.installs <= simulation.events);
    }

    /// Hands the applies of node `slot` to the checker and the workload, in apply order.
    fn drain(simulation: *Simulation, slot: u8, kv: *KvStateMachine) Error!void {
        assert(slot < simulation.options.nodes_count);
        assert(kv.len <= kv.records.len);
        try kv.check_invariants();
        for (kv.drain()) |*record| {
            try simulation.checker.applied(slot, record.index, record.entry_fingerprint);
            try simulation.workload.applied(slot, record, simulation.events);
            simulation.applied_total += 1;
            const words = [3]u64{ slot, @backingInt(record.index), record.entry_fingerprint };
            simulation.applied_digest = std.hash.Wyhash.hash(
                simulation.applied_digest,
                std.mem.asBytes(&words),
            );
        }
    }

    /// The run's digest, see `Stats.digest`.
    fn digest(simulation: *const Simulation) u64 {
        const count = simulation.options.nodes_count;
        var hasher = std.hash.Wyhash.init(simulation.applied_digest);
        const head = [3]u64{
            simulation.network.trace_hash(),
            simulation.events,
            simulation.virtual_clock.time_ms,
        };
        hasher.update(std.mem.asBytes(&head));
        for (simulation.nodes[0..count]) |*sim_node| {
            if (sim_node.down) {
                const down_word = [1]u64{std.math.maxInt(u64)};
                hasher.update(std.mem.asBytes(&down_word));
                continue;
            }
            const node_status = sim_node.driver.node.status();
            const words = [7]u64{
                @backingInt(node_status.role),
                @backingInt(node_status.term),
                @backingInt(node_status.vote),
                @backingInt(node_status.leader),
                @backingInt(node_status.commit_index),
                @backingInt(node_status.applied_index),
                @backingInt(node_status.last_index),
            };
            hasher.update(std.mem.asBytes(&words));
        }
        const result = hasher.final();
        assert(count >= 2);
        return result;
    }

    /// Builds node `slot`: store, recorder, memory, driver. On error nothing of it is left.
    fn node_build(simulation: *Simulation, io: Io, gpa: Allocator, slot: u8) Error!void {
        assert(slot < simulation.options.nodes_count);
        var config = simulation.options.raft;
        config.id = @fromBackingInt(@intCast(@as(u64, slot) + 1));
        const sim_node = &simulation.nodes[slot];

        const buffer_bytes: usize = @intCast(Driver.init_bytes_max(&config));
        sim_node.buffer = try gpa.alignedAlloc(u8, .@"16", buffer_bytes);
        errdefer gpa.free(sim_node.buffer);

        const store_options: CrashStore.Options = .{
            .store = .{
                .entries_max = config.log_entries_max,
                .data_bytes_max = config.log_bytes_max,
                .snapshot_bytes_max = sim_snapshots.store_bytes_max(&config),
            },
            .journal_ops_max = journal_ops_max,
            .journal_bytes_max = sim_snapshots.journal_bytes_max(&config),
            .fault = store_fault_of(simulation.options.plant),
        };
        try sim_node.store.init(gpa, &store_options);
        errdefer sim_node.store.deinit(gpa);

        try sim_node.kv.init(gpa, .{
            .keys_count = simulation.options.workload.keys_count,
            .applied_max = config.log_entries_max,
            .snapshots_later = simulation.options.snapshots_later,
            .fault = kv_fault_of(simulation.options.plant),
        });
        errdefer sim_node.kv.deinit(gpa);

        sim_node.down = false;
        sim_node.torn_pending = false;
        sim_node.restart_at_ms = null;
        sim_node.prng = Prng.init(prng_module.derive_seed(simulation.options.seed, .node, slot));
        sim_node.fba = std.heap.FixedBufferAllocator.init(sim_node.buffer);
        try simulation.driver_start(io, slot, &config);
        assert(sim_node.driver.node.status().role == .follower);
    }

    /// `Driver.init` for node `slot` over its (possibly non-empty) store.
    fn driver_start(
        simulation: *Simulation,
        io: Io,
        slot: u8,
        config: *const raft.Config,
    ) Error!void {
        assert(config.id != .none);
        assert(@backingInt(config.id) == @as(u64, slot) + 1);
        const sim_node = &simulation.nodes[slot];
        var voters: [nodes_max]NodeId = undefined;
        const count = simulation.options.nodes_count;
        for (voters[0..count], 0..) |*voter, at| voter.* = @fromBackingInt(@intCast(at + 1));
        const first = simulation.options.changes.voters_first;
        const voters_count = if (first == 0) count else first;
        const configuration: types.Configuration = .{
            .voters = voters[0..voters_count],
            .voters_outgoing = &.{},
            .learners = &.{},
        };
        const deps: Driver.Deps = .{
            .store = sim_node.store.as_log_store(),
            .transport = simulation.network.as_transport(),
            .state_machine = sim_node.kv.as_state_machine(),
            .clock = simulation.virtual_clock.as_clock(),
            .rng = sim_node.prng.as_rng(),
        };
        const driver_options: Driver.Options = .{
            .tick_ms = simulation.options.tick_ms,
            .ticks_per_poll_max = ticks_per_poll_max,
        };
        try sim_node.driver.init(
            io,
            sim_node.fba.allocator(),
            config.*,
            driver_options,
            &configuration,
            deps,
        );
    }
};

/// The network fault a `Plant` stands for; the other plants do not touch the network.
fn fault_of(plant: Plant) Network.Fault {
    return switch (plant) {
        .none => .none,
        .forge_votes => .forge_votes,
        .flip_data => .flip_data,
        .lose_synced_hard_state => .none,
        .ack_uncommitted => .none,
        .restore_drops_key => .none,
        .stale_read => .none,
        .held_drifts => .none,
    };
}

/// The state machine fault a `Plant` stands for; the other plants leave the machine honest.
fn kv_fault_of(plant: Plant) KvStateMachine.Fault {
    return switch (plant) {
        .restore_drops_key => .restore_drops_key,
        .held_drifts => .held_drifts,
        .none, .forge_votes, .flip_data, .lose_synced_hard_state => .none,
        .ack_uncommitted, .stale_read => .none,
    };
}

/// The store fault a `Plant` stands for; the other plants leave the store honest.
fn store_fault_of(plant: Plant) CrashStore.Fault {
    return switch (plant) {
        .none, .forge_votes, .flip_data, .ack_uncommitted => .none,
        .restore_drops_key, .stale_read, .held_drifts => .none,
        .lose_synced_hard_state => .lose_synced_hard_state,
    };
}

/// `init`, `run_until(duration_ms)`, `settle`, `check` of the five properties and of
/// linearizability, `deinit`; on an error the `Report` is filled in (and `Stats` is lost).
pub fn run_seed(
    io: Io,
    gpa: Allocator,
    options: *const Options,
    duration_ms: u64,
    report: *Report,
) Error!Stats {
    assert(duration_ms > 0);
    assert(options.nodes_count >= 2);
    var simulation: Simulation = undefined;
    simulation.init(io, gpa, options) catch |err| {
        report.* = .{ .seed = options.seed, .event_index = 0, .violation = err };
        return err;
    };
    defer simulation.deinit(io, gpa);

    simulation.run_until(io, duration_ms) catch |err| {
        report.* = simulation.report();
        return err;
    };
    if (options.settle_ms_max > 0) {
        simulation.settle(io, options.settle_ms_max) catch |err| {
            report.* = simulation.report();
            return err;
        };
    }
    const properties = [_]invariants.Property{
        .election_safety,     .leader_append_only,   .log_matching,
        .leader_completeness, .state_machine_safety, .linearizability,
    };
    for (properties) |property| {
        simulation.check(property) catch |err| {
            report.* = .{
                .seed = options.seed,
                .event_index = simulation.events,
                .violation = err,
            };
            return err;
        };
    }
    return simulation.stats();
}
