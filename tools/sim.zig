//! tools/sim.zig — the seed sweep behind `zig build sim` (plan 004 item 7).
//!
//! `zig build sim [-Dseeds=N] [-Dseed=S] [-Dseed_start=S] [-Dplant=NAME] [-Dlike=NAME] [-Djobs=J]`
//! runs `Simulation` over `N` consecutive seeds (default 1000) of the stress preset: 3 or 5 nodes,
//! a lossy duplicating network, seeded crashes (some torn), partitions and proposals, logs that
//! are compacted into snapshots, 10 s of virtual time per seed. A failing seed stops the sweep:
//! the `Report` of the lowest one goes to stderr with the replay command and the process exits
//! 1. So does a sweep in which a fault or a snapshot path never ran (`Summary.unused`): it would
//! be green for the wrong reason. `-Dseed=S` replays exactly one seed.
//!
//! `-Dplant=NAME` plants a fault (`sim.Plant`) to prove the sweep bites: it must fail.
//! `-Dlike=NAME` takes the settings with which an application runs synod (`Like`).
//!
//! Threads: `jobs` workers (one per CPU by default) take the seeds in ascending order. Each seed
//! is a simulation of its own, so the outcome does not depend on how many there are.
//!
//! Allocation and ownership: `run_sweep` allocates only inside `sim.run_seed` and frees
//! everything before it returns; `Config` and `Outcome` are plain values.

const std = @import("std");
const Io = std.Io;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const synod = @import("synod");
const sim = synod.sim;

/// Virtual milliseconds simulated per seed.
pub const duration_ms_default: u64 = 10_000;

/// Seeds a sweep runs when `-Dseeds` is absent.
pub const seeds_count_default: u64 = 1000;

/// Virtual milliseconds a cluster gets at most to agree once it is mended: a hundred times the
/// election timeout. Nearly all need less than a second.
pub const settle_ms_max: u64 = 10_000;

/// Whose settings the nodes have.
pub const Like = enum {
    /// Those of `stress_options`: short timeouts and small logs, so that much goes wrong.
    stress,
    /// Those of zoltraak (`src/group.zig` there), see `like_zoltraak`.
    zoltraak,
    /// Those of silica (`src/server/group.zig` there), see `like_silica`.
    silica,

    /// The timeouts of both are ten times as long as those of the stress preset, and more has to
    /// happen before a log gives way to a snapshot.
    fn duration_ms(like: Like) u64 {
        return switch (like) {
            .stress => duration_ms_default,
            .zoltraak, .silica => 6 * duration_ms_default,
        };
    }
};

/// The most workers a sweep has.
pub const jobs_max: u32 = 64;

/// A sweep of at least so many seeds has to run every path that `Summary.unused` names. The rarest
/// one, an install, happens in more than half of the seeds.
pub const seeds_unused_min: u64 = 50;

pub const Config = struct {
    /// First seed of the window; the window is `[seed_first, seed_first + seeds_count)`.
    seed_first: u64,
    /// Seeds to run, at least 1.
    seeds_count: u64,
    /// A fault the sweep plants; `.none` for an honest sweep.
    plant: sim.Plant,
    like: Like = .stress,
    /// Virtual milliseconds simulated per seed, at least 1.
    duration_ms: u64,
    /// Seeds that run at the same time, within `1..=jobs_max`; null for one per CPU.
    jobs: ?u32,
};

pub const ParseError = error{
    ArgsTooMany,
    FlagUnknown,
    JobsInvalid,
    LikeUnknown,
    PlantUnknown,
    SeedsCountZero,
    ValueInvalid,
    WindowOverflow,
};

/// Totals over the seeds that passed; also the vacuity evidence printed after a green sweep.
pub const Summary = struct {
    seeds: u64,
    events: u64,
    crashes: u64,
    partitions: u64,
    truncates: u64,
    proposed: u64,
    applied: u64,
    snapshots: u64,
    installs: u64,
    snapshots_late: u64,
    snapshots_abandoned: u64,
    changes: u64,

    pub const zero: Summary = std.mem.zeroes(Summary);

    fn add(summary: *Summary, stats: *const sim.Stats) void {
        summary.seeds += 1;
        summary.events += stats.events;
        summary.crashes += stats.crashes;
        summary.partitions += stats.partitions;
        summary.truncates += stats.truncates;
        summary.proposed += stats.proposed;
        summary.applied += stats.applied;
        summary.snapshots += stats.snapshots;
        summary.installs += stats.installs;
        summary.snapshots_late += stats.snapshots_late;
        summary.snapshots_abandoned += stats.snapshots_abandoned;
        summary.changes += stats.changes;
    }

    fn merge(summary: *Summary, other: *const Summary) void {
        inline for (@typeInfo(Summary).@"struct".field_names) |name| {
            @field(summary, name) += @field(other, name);
        }
    }

    /// The name of a total that is zero, or null: a path that no seed has run, so that a green
    /// sweep says nothing about it.
    pub fn unused(summary: *const Summary) ?[]const u8 {
        inline for (@typeInfo(Summary).@"struct".field_names) |name| {
            if (@field(summary, name) == 0) return name;
        }
        return null;
    }
};

pub const Outcome = union(enum) {
    passed: Summary,
    failed: sim.Report,
};

/// Parses `--seeds=N`, `--seed=S` (one seed), `--seed-start=S`, `--plant=NAME`, `--jobs=J`,
/// `--like=NAME`; `args` excludes the program name. A flag may appear once, `--seed` excludes
/// `--seeds`, and the window must fit in a `u64`.
pub fn parse_args(args: []const []const u8) ParseError!Config {
    if (args.len > flags_count) return error.ArgsTooMany;
    var config: Config = .{
        .seed_first = 0,
        .seeds_count = seeds_count_default,
        .plant = .none,
        .duration_ms = duration_ms_default,
        .jobs = null,
    };
    var seen: [flags_count]bool = @splat(false);
    for (args) |arg| {
        const flag = flag_of(arg) orelse return error.FlagUnknown;
        if (seen[@backingInt(flag)]) return error.ValueInvalid;
        seen[@backingInt(flag)] = true;
        const value = arg[flag_prefixes[@backingInt(flag)].len..];
        switch (flag) {
            .seeds => config.seeds_count = try parse_u64(value),
            .seed => {
                config.seed_first = try parse_u64(value);
                config.seeds_count = 1;
            },
            .seed_start => config.seed_first = try parse_u64(value),
            .plant => config.plant = std.meta.stringToEnum(sim.Plant, value) orelse
                return error.PlantUnknown,
            .jobs => {
                const jobs = try parse_u64(value);
                if (jobs == 0 or jobs > jobs_max) return error.JobsInvalid;
                config.jobs = @intCast(jobs);
            },
            .like => {
                config.like = std.meta.stringToEnum(Like, value) orelse return error.LikeUnknown;
                config.duration_ms = config.like.duration_ms();
            },
        }
    }
    if (seen[@backingInt(Flag.seeds)] and seen[@backingInt(Flag.seed)]) {
        return error.ValueInvalid;
    }
    if (config.seeds_count == 0) return error.SeedsCountZero;
    if (config.seed_first > std.math.maxInt(u64) - config.seeds_count) {
        return error.WindowOverflow;
    }
    assert(config.seeds_count > 0);
    assert(config.duration_ms > 0);
    return config;
}

/// The flags; `parse_args` marks each seen by its ordinal.
const Flag = enum(u8) { seeds, seed, seed_start, plant, jobs, like };

const flags_count = @typeInfo(Flag).@"enum".field_names.len;

/// Prefix of each flag, indexed by `Flag`; the value follows it.
const flag_prefixes = [flags_count][]const u8{
    "--seeds=", "--seed=", "--seed-start=", "--plant=", "--jobs=", "--like=",
};

fn flag_of(arg: []const u8) ?Flag {
    for (flag_prefixes, 0..) |prefix, index| {
        if (std.mem.startsWith(u8, arg, prefix)) return @fromBackingInt(@intCast(index));
    }
    return null;
}

fn parse_u64(value: []const u8) ParseError!u64 {
    return std.fmt.parseInt(u64, value, 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => error.ValueInvalid,
    };
}

/// The sweep's `Options` for `seed`: `Options.sweep` plus seeded crashes, partitions, proposals
/// and snapshots. Every fault field is spelled out so a library default cannot move the sweep.
/// The nodes take a snapshot every 8, 16 or 32 entries and keep none, a quarter or half of them
/// below it. Every eighth seed takes none, so that its log runs full. Half of the seeds change the
/// members of the cluster, and half read by ReadIndex instead of through the log. A fifth of those
/// with snapshots have room for the bytes of few entries, fewer than make a snapshot due. Three of
/// seven write their snapshots while they go on. In half of all, one sync does for several messages
/// (`Driver.receive_more`). In the end the cluster is mended and has to agree, unless its log is
/// full.
pub fn stress_options(seed: u64, plant: sim.Plant) sim.Options {
    var options = sim.Options.sweep(seed);
    options.plant = plant;
    options.faults = .{
        .fault_interval_ms_max = 300,
        .crash_percent = 40,
        .torn_percent = 50,
        .down_ms_max = 400,
        .partition_percent = 30,
        .partition_ms_max = 800,
    };
    options.proposals = .{ .interval_ms_max = 200, .data_bytes = 2 };
    if (seed % 8 != 7) {
        const entries_min = @as(u32, 8) << @intCast(seed / 2 % 3);
        const trailing = [_]u32{ 0, entries_min / 4, entries_min / 2 };
        options.compact(entries_min, trailing[@intCast(seed / 6 % 3)]);
        // A node whose store has lost its hard state may refuse to start, and stays down.
        if (plant != .lose_synced_hard_state) options.settle_ms_max = settle_ms_max;
    }
    if (seed / 2 % 2 == 1) {
        options.reconfigure(1500, 1 + @as(u8, @intCast(seed / 4 % options.nodes_count)));
    }
    if (seed % 5 == 2 and options.raft.snapshot_entries_min > 0) {
        options.raft.log_bytes_max = 12 * options.raft.message_limits.entry_bytes_max;
    }
    // Only a snapshot that is written later can have something later in it.
    if (options.raft.snapshot_entries_min > 0) {
        options.snapshots_later = seed % 7 < 3 or plant == .held_drifts;
    }
    options.syncs_later = seed / 8 % 2 == 1;
    // Only a ReadIndex read can be stale.
    if (seed / 4 % 2 == 1 or plant == .stale_read) options.workload.reads = .index;
    assert(options.faults.crash_percent + options.faults.partition_percent <= 100);
    assert(options.plant == plant);
    return options;
}

/// `stress_options` with the settings that zoltraak has for `raft-timeout` 1000 and `raft-log-size`
/// 64mb. Its log has 2^17 slots and room for 512 entries of the greatest length. Here it has 2^10
/// slots, of which the same parts make a snapshot due and stay, and room for the same number of the
/// longest entries, which every other pair of seeds has. All reads are by ReadIndex. The network is
/// that of the stress preset, or one where an answer takes longer than a heartbeat.
pub fn like_zoltraak(seed: u64, plant: sim.Plant) sim.Options {
    var options = stress_options(seed, plant);
    const raft = &options.raft;
    options.tick_ms = 50;
    raft.election_ticks = 20;
    raft.heartbeat_ticks = 2;
    raft.voters_max = 7;
    raft.inflight_max = 64;
    raft.reads_max = 64;
    raft.message_limits.entries_max = 16;
    raft.log_entries_max = 1 << 10;
    raft.log_bytes_max = 512 * raft.message_limits.entry_bytes_max;
    options.workload.reads = .index;
    if (raft.snapshot_entries_min > 0) {
        raft.snapshot_entries_min = raft.log_entries_max / 4 * 3;
        raft.snapshot_trailing = raft.log_entries_max / 16;
        options.settle_ms_max = 10 * options.settle_ms_max;
    }
    const long: u8 = @intCast(@min(raft.message_limits.entry_bytes_max, std.math.maxInt(u8)));
    options.proposals = .{
        .interval_ms_max = 20,
        .data_bytes = if (seed / 2 % 2 == 0) long else 2,
    };
    if (seed / 2 % 4 == 3) options.network.delay_ms_max = 120;
    options.workload.op_interval_ms_max = 600;
    options.faults.fault_interval_ms_max = 3000;
    options.faults.down_ms_max = 4000;
    options.faults.partition_ms_max = 8000;
    if (options.changes.interval_ms_max > 0) options.changes.interval_ms_max = 6000;
    options.events_max = 4_000_000;
    options.chosen_entries_max = 1 << 14;
    return options;
}

/// `like_zoltraak` with what is not the same in silica, which has `raft-log-size` 128mb there. An
/// entry is a commit or a part of one, and has the pages that it has changed. So its log has room
/// for few entries, and is always full of bytes long before it is full of entries: that is what
/// makes a snapshot due. A large commit is up to an eighth of the log, in many entries that come at
/// once, and the next commit does not wait for it. Snapshots go to files, while the node goes on.
pub fn like_silica(seed: u64, plant: sim.Plant) sim.Options {
    var options = like_zoltraak(seed, plant);
    const raft = &options.raft;
    const entry_bytes = raft.message_limits.entry_bytes_max;
    const room_entries = 128;
    raft.log_bytes_max = room_entries * entry_bytes;
    options.proposals = .{
        .interval_ms_max = 40,
        .data_bytes = @intCast(@min(entry_bytes, std.math.maxInt(u8))),
        .entries_count = if (seed / 2 % 2 == 0) 1 else room_entries / 8,
    };
    options.snapshots_later = raft.snapshot_entries_min > 0;
    assert(raft.log_bytes_max / entry_bytes < raft.snapshot_entries_min or
        raft.snapshot_entries_min == 0);
    return options;
}

/// What the workers of one sweep share.
/// The seed that this thread runs, for an assertion that fails in the core: that ends the program,
/// and no `Report` is written.
threadlocal var current: ?struct { seed: u64, config: *const Config } = null;

pub const panic = std.debug.FullPanic(panicked);

fn panicked(message: []const u8, return_address: ?usize) noreturn {
    @branchHint(.cold);
    if (current) |run| {
        // An assertion that fails while this is written must not come here again.
        current = null;
        var buffer: [256]u8 = undefined;
        var line = Io.Writer.fixed(&buffer);
        const violation = "Panic";
        write_failure(&line, run.config, run.seed, null, violation) catch {};
        std.debug.print("{s}", .{line.buffered()});
    }
    std.debug.defaultPanic(message, return_address);
}

const Sweep = struct {
    io: Io,
    gpa: Allocator,
    config: *const Config,
    /// Offset of the next seed to run.
    next: std.atomic.Value(u64),
    /// Offset of the lowest seed that has failed, `seeds_count` if none has.
    failed: std.atomic.Value(u64),

    /// Runs seeds until none is left or a lower one has failed. Seeds are taken in ascending
    /// order and a taken one is always finished, so the lowest failing seed is the same however
    /// many workers there are.
    fn work(sweep: *Sweep, result: *Outcome) void {
        const config = sweep.config;
        var summary: Summary = .zero;
        for (0..config.seeds_count) |_| {
            const offset = sweep.next.fetchAdd(1, .monotonic);
            if (offset >= sweep.failed.load(.monotonic)) break;
            const seed = config.seed_first + offset;
            const options = switch (config.like) {
                .stress => stress_options(seed, config.plant),
                .zoltraak => like_zoltraak(seed, config.plant),
                .silica => like_silica(seed, config.plant),
            };
            current = .{ .seed = seed, .config = config };
            defer current = null;
            var report: sim.Report = undefined;
            const run = sim.run_seed(sweep.io, sweep.gpa, &options, config.duration_ms, &report);
            const stats = run catch {
                assert(report.seed == options.seed);
                _ = sweep.failed.fetchMin(offset, .monotonic);
                result.* = .{ .failed = report };
                return;
            };
            summary.add(&stats);
        }
        result.* = .{ .passed = summary };
    }
};

/// Runs the window of `config` and reports its lowest failing seed, if any.
pub fn run_sweep(io: Io, gpa: Allocator, config: *const Config) Outcome {
    assert(config.seeds_count > 0);
    assert(config.seed_first <= std.math.maxInt(u64) - config.seeds_count);
    var sweep: Sweep = .{
        .io = io,
        .gpa = gpa,
        .config = config,
        .next = .init(0),
        .failed = .init(config.seeds_count),
    };
    const cpus: usize = std.Thread.getCpuCount() catch 1;
    const jobs: usize = config.jobs orelse @min(cpus, jobs_max);
    assert(jobs >= 1);
    assert(jobs <= jobs_max);

    var results: [jobs_max]Outcome = undefined;
    var workers: Io.Group = .init;
    for (results[1..jobs]) |*result| {
        // Without another thread the seeds are left to the ones there are.
        workers.concurrent(io, Sweep.work, .{ &sweep, result }) catch {
            result.* = .{ .passed = .zero };
        };
    }
    sweep.work(&results[0]);
    workers.await(io) catch |err| switch (err) {
        error.Canceled => unreachable, // Nobody cancels the task of the sweep.
    };
    return outcome_merge(results[0..jobs]);
}

/// The report of the lowest seed that failed, or else the totals of all.
fn outcome_merge(results: []const Outcome) Outcome {
    assert(results.len >= 1);
    assert(results.len <= jobs_max);
    var summary: Summary = .zero;
    var failed: ?sim.Report = null;
    for (results) |*result| switch (result.*) {
        .passed => |*part| summary.merge(part),
        .failed => |report| {
            if (failed == null or report.seed < failed.?.seed) failed = report;
        },
    };
    if (failed) |report| return .{ .failed = report };
    return .{ .passed = summary };
}

/// A green sweep prints its totals (the vacuity evidence); a red one prints the failing seed
/// and the command that replays it.
pub fn write_outcome(out: *Io.Writer, config: *const Config, outcome: *const Outcome) !void {
    switch (outcome.*) {
        .passed => |summary| {
            assert(summary.seeds == config.seeds_count);
            try out.print("sim: ok: {d} seeds [{d}, {d}), {d} ms each: events={d} crashes={d} " ++
                "partitions={d} truncates={d} proposed={d} applied={d} snapshots={d} " ++
                "late={d} abandoned={d} installs={d} changes={d}\n", .{
                summary.seeds,                          config.seed_first,
                config.seed_first + config.seeds_count, config.duration_ms,
                summary.events,                         summary.crashes,
                summary.partitions,                     summary.truncates,
                summary.proposed,                       summary.applied,
                summary.snapshots,                      summary.snapshots_late,
                summary.snapshots_abandoned,            summary.installs,
                summary.changes,
            });
        },
        .failed => |report| {
            assert(report.seed >= config.seed_first);
            const violation = @errorName(report.violation);
            try write_failure(out, config, report.seed, report.event_index, violation);
        },
    }
}

/// `event` is null if nobody knows at which one it was.
fn write_failure(
    out: *Io.Writer,
    config: *const Config,
    seed: u64,
    event: ?u64,
    violation: []const u8,
) !void {
    try out.print("sim: FAIL seed={d}", .{seed});
    if (event) |index| try out.print(" event={d}", .{index});
    try out.print(" violation={s}\nsim: replay: zig build sim -Dseed={d}", .{ violation, seed });
    if (config.plant != .none) try out.print(" -Dplant={s}", .{@tagName(config.plant)});
    if (config.like != .stress) try out.print(" -Dlike={s}", .{@tagName(config.like)});
    try out.print("\n", .{});
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    assert(args.len >= 1);

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer = Io.File.stderr().writer(init.io, &stderr_buffer);
    const err_out = &stderr_writer.interface;
    const config = parse_args(args[1..]) catch |err| {
        try err_out.print("sim: bad arguments: {s}\n", .{@errorName(err)});
        try err_out.flush();
        std.process.exit(2);
    };

    const outcome = run_sweep(init.io, init.gpa, &config);
    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(init.io, &stdout_buffer);
    switch (outcome) {
        .passed => |*summary| {
            try write_outcome(&stdout_writer.interface, &config, &outcome);
            try stdout_writer.interface.flush();
            const unused = summary.unused() orelse return;
            if (config.seeds_count < seeds_unused_min) return;
            try err_out.print("sim: FAIL no seed has any {s}\n", .{unused});
            try err_out.flush();
            std.process.exit(1);
        },
        .failed => {
            try write_outcome(err_out, &config, &outcome);
            try err_out.flush();
            std.process.exit(1);
        },
    }
}

const testing = std.testing;

test "parse_args: no flags is the default window of 1000 seeds from 0" {
    const config = try parse_args(&.{});
    try testing.expectEqual(@as(u64, 0), config.seed_first);
    try testing.expectEqual(seeds_count_default, config.seeds_count);
    try testing.expectEqual(sim.Plant.none, config.plant);
    try testing.expectEqual(duration_ms_default, config.duration_ms);
    try testing.expectEqual(@as(?u32, null), config.jobs);
}

test "parse_args: seeds, seed-start and plant are read" {
    const config = try parse_args(&.{
        "--seeds=7",
        "--seed-start=100",
        "--plant=lose_synced_hard_state",
    });
    try testing.expectEqual(@as(u64, 7), config.seeds_count);
    try testing.expectEqual(@as(u64, 100), config.seed_first);
    try testing.expectEqual(sim.Plant.lose_synced_hard_state, config.plant);
}

test "parse_args: seed replays exactly one seed" {
    const config = try parse_args(&.{"--seed=42"});
    try testing.expectEqual(@as(u64, 42), config.seed_first);
    try testing.expectEqual(@as(u64, 1), config.seeds_count);
}

test "parse_args: every error variant is provoked" {
    try testing.expectError(error.FlagUnknown, parse_args(&.{"--bogus=1"}));
    try testing.expectError(error.FlagUnknown, parse_args(&.{"seeds=3"}));
    try testing.expectError(error.ValueInvalid, parse_args(&.{"--seeds=x"}));
    try testing.expectError(error.FlagUnknown, parse_args(&.{"--seeds"}));
    try testing.expectError(error.ValueInvalid, parse_args(&.{ "--seeds=1", "--seeds=2" }));
    try testing.expectError(error.ValueInvalid, parse_args(&.{ "--seed=1", "--seeds=2" }));
    try testing.expectError(error.PlantUnknown, parse_args(&.{"--plant=nope"}));
    try testing.expectError(error.LikeUnknown, parse_args(&.{"--like=redis"}));
    try testing.expectError(error.SeedsCountZero, parse_args(&.{"--seeds=0"}));
    try testing.expectError(error.JobsInvalid, parse_args(&.{"--jobs=0"}));
    try testing.expectError(error.JobsInvalid, parse_args(&.{"--jobs=65"}));
    try testing.expectError(error.ArgsTooMany, parse_args(&.{ "a", "b", "c", "d", "e", "f", "g" }));
    try testing.expectError(error.WindowOverflow, parse_args(&.{
        "--seed-start=18446744073709551615",
        "--seeds=2",
    }));
    const last = try parse_args(&.{ "--seed-start=18446744073709551614", "--seeds=1" });
    try testing.expectEqual(std.math.maxInt(u64) - 1, last.seed_first);
}

test "stress_options: crashes, partitions and proposals are all switched on" {
    const options = stress_options(5, .none);
    try testing.expectEqual(@as(u64, 5), options.seed);
    try testing.expect(options.faults.crash_percent > 0);
    try testing.expect(options.faults.partition_percent > 0);
    try testing.expect(options.proposals.interval_ms_max > 0);
    const planted = stress_options(5, .lose_synced_hard_state);
    try testing.expectEqual(sim.Plant.lose_synced_hard_state, planted.plant);
}

test "stress_options: seven of eight seeds compact their logs, in nine ways" {
    var off: u32 = 0;
    var seen: [33][17]bool = @splat(@splat(false));
    for (0..144) |seed| {
        const config = stress_options(seed, .none).raft;
        if (config.snapshot_entries_min == 0) off += 1;
        seen[config.snapshot_entries_min][config.snapshot_trailing] = true;
    }
    try testing.expectEqual(@as(u32, 144 / 8), off);
    var ways: u32 = 0;
    for (seen) |row| for (row) |used| {
        ways += @intFromBool(used);
    };
    try testing.expectEqual(@as(u32, 1 + 9), ways); // `off` is one of them.
}

test "run_sweep: honest seeds pass and the sweep is not vacuous" {
    const config: Config = .{
        .seed_first = 0,
        .seeds_count = 20,
        .plant = .none,
        .duration_ms = duration_ms_default,
        .jobs = null,
    };
    const outcome = run_sweep(testing.io, testing.allocator, &config);
    const summary = switch (outcome) {
        .passed => |summary| summary,
        .failed => |report| {
            std.debug.print("seed {d}: {s}\n", .{ report.seed, @errorName(report.violation) });
            return error.TestUnexpectedResult;
        },
    };
    try testing.expectEqual(@as(u64, 20), summary.seeds);
    try testing.expect(summary.events > 0);
    try testing.expectEqual(@as(?[]const u8, null), summary.unused());
}

test "run_sweep: the settings of both databases pass, with a snapshot in each sweep" {
    for ([_]Like{ .zoltraak, .silica }) |like| {
        const config: Config = .{
            .seed_first = 0,
            .seeds_count = 8,
            .plant = .none,
            .like = like,
            .duration_ms = like.duration_ms() / 3,
            .jobs = null,
        };
        const outcome = run_sweep(testing.io, testing.allocator, &config);
        try testing.expect(outcome.passed.snapshots > 0);
        try testing.expect(outcome.passed.crashes > 0);
    }
}

test "run_sweep: a planted lost synced write fails with the seed named" {
    const config: Config = .{
        .seed_first = 1000,
        .seeds_count = 200,
        .plant = .lose_synced_hard_state,
        .duration_ms = duration_ms_default,
        .jobs = null,
    };
    const outcome = run_sweep(testing.io, testing.allocator, &config);
    const report = switch (outcome) {
        .failed => |report| report,
        .passed => return error.TestUnexpectedResult,
    };
    try testing.expect(report.seed >= 1000);
    try testing.expect(report.seed < 1200);
    try testing.expectEqual(@as(sim.Error, error.ElectionSafety), report.violation);

    var buffer: [512]u8 = undefined;
    var out = Io.Writer.fixed(&buffer);
    try write_outcome(&out, &config, &outcome);
    var want: [64]u8 = undefined;
    const needle = try std.fmt.bufPrint(&want, "FAIL seed={d} ", .{report.seed});
    try testing.expect(std.mem.find(u8, out.buffered(), needle) != null);
    try testing.expect(std.mem.find(u8, out.buffered(), "-Dseed=") != null);
    try testing.expect(std.mem.find(u8, out.buffered(), "-Dplant=lose_synced_hard_state") != null);
}

test "run_sweep: one window gives the same summary each time, with any number of workers" {
    const config: Config = .{
        .seed_first = 77,
        .seeds_count = 5,
        .plant = .none,
        .duration_ms = duration_ms_default,
        .jobs = 1,
    };
    const first = run_sweep(testing.io, testing.allocator, &config);
    const second = run_sweep(testing.io, testing.allocator, &config);
    try testing.expectEqual(first, second);

    var many = config;
    many.jobs = 4;
    try testing.expectEqual(first, run_sweep(testing.io, testing.allocator, &many));
}

test "run_sweep: a restore that drops a key fails, and always at the same seed" {
    var config: Config = .{
        .seed_first = 0,
        .seeds_count = 200,
        .plant = .restore_drops_key,
        .duration_ms = duration_ms_default,
        .jobs = 1,
    };
    const first = run_sweep(testing.io, testing.allocator, &config);
    try testing.expectEqual(@as(sim.Error, error.StateMachineSafety), first.failed.violation);
    config.jobs = 4;
    const second = run_sweep(testing.io, testing.allocator, &config);
    try testing.expectEqual(first.failed, second.failed);
}

test "write_outcome: a green sweep prints the totals" {
    const config: Config = .{
        .seed_first = 0,
        .seeds_count = 3,
        .plant = .none,
        .duration_ms = duration_ms_default,
        .jobs = null,
    };
    const outcome: Outcome = .{ .passed = .{
        .seeds = 3,
        .events = 9,
        .crashes = 1,
        .partitions = 2,
        .truncates = 3,
        .proposed = 4,
        .applied = 5,
        .snapshots = 6,
        .installs = 0,
        .snapshots_late = 2,
        .snapshots_abandoned = 1,
        .changes = 7,
    } };
    try testing.expectEqualStrings("installs", outcome.passed.unused().?);
    var buffer: [512]u8 = undefined;
    var out = Io.Writer.fixed(&buffer);
    try write_outcome(&out, &config, &outcome);
    try testing.expect(std.mem.find(u8, out.buffered(), "ok: 3 seeds [0, 3)") != null);
    try testing.expect(std.mem.find(u8, out.buffered(), "crashes=1") != null);
    try testing.expect(std.mem.find(u8, out.buffered(), "snapshots=6") != null);
}
