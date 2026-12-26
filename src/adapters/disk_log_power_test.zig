//! `DiskLog` when the power goes off, on the model of a disk that strata tests its own log with
//! (`strata.testing.power_cut`): what no sync has covered may be there or not, sector by sector.
//!
//! A round makes random changes, those that a node could make, until the disk stops at some
//! write, sync, create or delete. Every disk that may be left then has to open, and to hold what
//! the log held after one of the changes: the last one that a `sync` covered, or a later one. So
//! nothing that was synced is lost, and nothing is there without all that came before it. One of
//! the disks is the start of the next round. The process may also be killed and started again
//! before that, which loses nothing. Everything follows from the seed.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const DiskLog = @import("disk_log.zig").DiskLog;
const fx = @import("disk_log_fixtures.zig");
const strata = @import("strata");
const synod = @import("synod");

const Change = fx.Change;
const Disk = strata.testing.power_cut.Disk;
const FaultIo = strata.testing.fault_io.FaultIo;
const LogStore = synod.interfaces.LogStore;
const MemoryStore = synod.store.MemoryStore;

const gpa = testing.allocator;
const io = testing.io;

const seeds: u32 = 10;
const rounds: u32 = 10;
const images_per_round: u32 = 16;
const kills_max: u32 = 2;
/// Changes of a disk in one life of the process, at most. An open takes about a dozen.
const cut_max: u32 = 160;
const log_path = "log";

const Stats = struct {
    images: u32 = 0,
    /// Images that lack a change that was made, but not synced.
    short: u32 = 0,
    /// Images that begin at a snapshot and no longer have the first file.
    compacted: u32 = 0,
    kills: u32 = 0,
};

/// Initialised in place: the fault wrapper points at the model of the disk.
const Run = struct {
    tmp: testing.TmpDir,
    prng: std.Random.DefaultPrng,
    disk: Disk,
    fio: FaultIo,
    /// What the log held when the round began, and all changes since.
    start: MemoryStore,
    changes: std.ArrayList(Change),
    /// So many of the changes are durable.
    durable: usize,
    /// `start` after all the changes.
    now: MemoryStore,
    round: u32,
    stats: Stats,

    fn init(run: *Run, seed: u64) !void {
        run.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer run.tmp.cleanup();
        run.prng = .init(seed);
        try run.start.init(gpa, fx.limits);
        errdefer run.start.deinit(gpa);
        try run.now.init(gpa, fx.limits);
        run.changes = .empty;
        run.durable = 0;
        run.round = 0;
        run.stats = .{};
    }

    fn deinit(run: *Run) void {
        run.changes.deinit(gpa);
        run.now.deinit(gpa);
        run.start.deinit(gpa);
        run.tmp.cleanup();
    }

    fn log_dir(run: *Run, comptime format: []const u8, args: anytype) !Io.Dir {
        var buffer: [32]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, format ++ "/" ++ log_path, args);
        return fx.open_dir(&run.tmp, path);
    }

    /// From the disk that the last round left: some lives of the process, a cut, the images.
    fn play(run: *Run) !void {
        const random = run.prng.random();
        const dir = try run.log_dir("base{d}", .{run.round});
        defer dir.close(io);

        run.disk.init(gpa);
        defer run.disk.deinit();

        try run.disk.adopt(io, dir, log_path);
        run.fio.init(io, .{
            .write = .none,
            .read = .none,
            .after_calls = 0,
            .disk = &run.disk,
        });
        const kills = random.uintAtMost(u32, kills_max);
        run.stats.kills += kills;
        for (0..kills + 1) |_| {
            run.disk.cut_after = run.disk.calls + random.uintLessThan(u32, cut_max);
            run.live(dir) catch |err| {
                if (!run.disk.is_off()) return err; // Nothing but the cut is an excuse.
            };
        }
        for (0..images_per_round) |_| {
            const seed = random.int(u64);
            errdefer std.log.err("cut at {d}, image {x}", .{ run.disk.calls, seed });
            _ = try run.check_image("image", .{}, seed);
            try run.tmp.dir.deleteTree(io, "image");
        }
        run.round += 1;
        const kept = try run.check_image("base{d}", .{run.round}, random.int(u64));
        for (run.changes.items[0..kept]) |change| try change.apply(LogStore.init(&run.start));
        run.changes.clearRetainingCapacity();
        run.durable = 0;
        try run.copy_start();
    }

    /// `now` becomes `start`.
    fn copy_start(run: *Run) !void {
        run.now.deinit(gpa);
        try run.now.init(gpa, fx.limits);
        const now = LogStore.init(&run.now);
        const start = &run.start;
        if (start.snapshot) |taken| try now.save_snapshot(&taken.snapshot, &taken.configuration);
        if (start.count > 0) try now.append(start.entries[0..start.count]);
        try now.save_hard_state(&start.hard_state);
        assert(fx.same(start, &run.now));
    }

    /// One life of the process, until the disk stops.
    fn live(run: *Run, dir: Io.Dir) !void {
        const random = run.prng.random();
        assert(!run.disk.is_off());
        var log: DiskLog = undefined;
        try log.open(run.fio.io(), gpa, dir, fx.options);
        defer log.close(gpa);

        // A kill loses nothing but the end of what was going on.
        run.durable = try run.find(&log.memory, run.durable);
        run.changes.shrinkRetainingCapacity(run.durable);
        try run.replay_now();
        var batch_left: u32 = 0;
        var batch_first: usize = 0;
        while (true) { // Until the disk stops, which every sync brings nearer.
            if (batch_left == 0) batch_first = run.changes.items.len;
            const change = Change.draw(random, &run.now, batch_left);
            batch_left = if (change == .append) change.append.batch - 1 else 0;
            try run.changes.append(gpa, change);
            try change.apply(LogStore.init(&run.now));
            if (batch_left > 0) continue; // The log gets them all at once.
            const made = run.changes.items;
            if (change == .append) {
                try fx.append_batch(log.store(), made[batch_first..]);
            } else try change.apply(log.store());
            if (change == .sync) run.durable = made.len;
        }
    }

    fn replay_now(run: *Run) !void {
        try run.copy_start();
        for (run.changes.items) |change| try change.apply(LogStore.init(&run.now));
    }

    /// The number of changes after which the log held what `found` does, at least `floor`; the
    /// highest one, as some change nothing.
    fn find(run: *Run, found: *MemoryStore, floor: usize) !usize {
        try found.check_invariants();
        try run.copy_start();
        var result: ?usize = if (floor == 0 and fx.same(found, &run.now)) 0 else null;
        for (run.changes.items, 1..) |change, made| {
            try change.apply(LogStore.init(&run.now));
            if (made >= floor and fx.same(found, &run.now)) result = made;
        }
        return result orelse error.NoSuchState;
    }

    /// Makes a disk that may be left, opens the log on it and returns which state it holds.
    fn check_image(run: *Run, comptime name: []const u8, args: anytype, seed: u64) !usize {
        var prng = std.Random.DefaultPrng.init(seed);
        const dir = try run.log_dir(name, args);
        defer dir.close(io);

        var buffer: [16]u8 = undefined;
        const out = try run.tmp.dir.openDir(io, try std.fmt.bufPrint(&buffer, name, args), .{});
        defer out.close(io);

        try run.disk.survive(io, out, .{ .random = .{
            .source = prng.random(),
            .stale = seed & 1 == 0,
            .only = null,
        } });
        var log: DiskLog = undefined;
        try log.open(io, gpa, dir, fx.options);
        defer log.close(gpa);

        const kept = try run.find(&log.memory, run.durable);
        run.stats.images += 1;
        run.stats.short += @intFromBool(kept < run.changes.items.len);
        run.stats.compacted += @intFromBool(log.log.oldest_index() > 1);
        return kept;
    }
};

test "disk log power: a cut leaves a log that opens, with all that was synced" {
    var stats: Stats = .{};
    for (0..seeds) |seed| {
        var run: Run = undefined;
        try run.init(0xd15c_0000 + @as(u64, seed));
        defer run.deinit();

        errdefer std.log.err("seed {d}, round {d}", .{ seed, run.round });
        for (0..rounds) |_| try run.play();
        inline for (@typeInfo(Stats).@"struct".field_names) |name| {
            @field(stats, name) += @field(run.stats, name);
        }
    }
    try testing.expect(stats.short >= stats.images / 10); // The run was no empty one.
    try testing.expect(stats.compacted >= stats.images / 4);
    try testing.expect(stats.kills >= seeds);
}
