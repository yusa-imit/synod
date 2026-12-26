//! Tests of `DiskLog`: the contract of a `LogStore`, and what is there when it is opened again.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const disk_log = @import("disk_log.zig");
const fx = @import("disk_log_fixtures.zig");
const strata = @import("strata");
const synod = @import("synod");
const types = synod.types;

const DiskLog = disk_log.DiskLog;
const LogStore = synod.interfaces.LogStore;
const MemoryStore = synod.store.MemoryStore;
const conformance = synod.store.conformance;

const gpa = testing.allocator;
const io = testing.io;
const idx = fx.idx;
const term_of = fx.term_of;

const voters = [_]types.NodeId{ @fromBackingInt(1), @fromBackingInt(2), @fromBackingInt(3) };
const three: types.Configuration = .{
    .voters = &voters,
    .voters_outgoing = &.{},
    .learners = &.{},
};

/// A log in a directory of its own, next to a `MemoryStore` that is told the same.
const Pair = struct {
    tmp: testing.TmpDir,
    dir: Io.Dir,
    disk: DiskLog,
    is_open: bool,
    memory: MemoryStore,

    fn init(pair: *Pair) !void {
        pair.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer pair.tmp.cleanup();
        pair.dir = try fx.open_dir(&pair.tmp, "log");
        errdefer pair.dir.close(io);
        try pair.memory.init(gpa, fx.limits);
        errdefer pair.memory.deinit(gpa);
        try pair.open();
    }

    fn open(pair: *Pair) !void {
        pair.is_open = false;
        try pair.disk.open(io, gpa, pair.dir, fx.options);
        pair.is_open = true;
    }

    fn close(pair: *Pair) void {
        if (pair.is_open) pair.disk.close(gpa);
        pair.is_open = false;
    }

    fn deinit(pair: *Pair) void {
        pair.close();
        pair.memory.deinit(gpa);
        pair.dir.close(io);
        pair.tmp.cleanup();
    }

    fn reopen(pair: *Pair) !void {
        pair.close();
        try pair.open();
        try pair.disk.memory.check_invariants();
        try testing.expect(fx.same(&pair.disk.memory, &pair.memory));
    }

    /// The same change in both.
    fn append(pair: *Pair, entries: []const types.Entry) !void {
        try pair.disk.store().append(entries);
        try LogStore.init(&pair.memory).append(entries);
    }

    fn save_snapshot(pair: *Pair, snapshot: *const types.Snapshot) !void {
        try pair.disk.store().save_snapshot(snapshot, &three);
        try LogStore.init(&pair.memory).save_snapshot(snapshot, &three);
    }

    fn save_hard_state(pair: *Pair, hard_state: *const types.HardState) !void {
        try pair.disk.store().save_hard_state(hard_state);
        try LogStore.init(&pair.memory).save_hard_state(hard_state);
    }

    fn append_many(pair: *Pair, first: u64, last: u64, term: u64, data: []const u8) !void {
        for (first..last + 1) |index| {
            try pair.append(&.{.{
                .index = idx(index),
                .term = term_of(term),
                .kind = .normal,
                .data = data,
            }});
        }
    }

    /// Number of the oldest file of the log.
    fn oldest(pair: *Pair) u32 {
        return pair.disk.log.oldest_index();
    }
};

test "disk log: passes the shared conformance suite, and opens again with the same" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();

    try conformance.conformance(pair.disk.store());
    try conformance.conformance(LogStore.init(&pair.memory));
    try pair.reopen();
}

test "disk log: a vote, the log and what it dropped are there after a restart" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();

    try pair.append_many(1, 5, 1, "first");
    try pair.save_hard_state(&.{ .term = term_of(3), .vote = voters[1], .commit_index = idx(2) });
    try pair.disk.store().truncate(idx(4));
    try LogStore.init(&pair.memory).truncate(idx(4));
    try pair.append_many(4, 4, 3, "second");
    try pair.disk.store().sync();
    try pair.reopen();
    const found = try pair.disk.store().get(idx(4));
    try testing.expectEqualStrings("second", found.data);
}

test "disk log: a snapshot lets go of the files before it, and of nothing that is needed" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();

    const data: [500]u8 = @splat('x');
    try pair.save_hard_state(&.{ .term = term_of(2), .vote = voters[2], .commit_index = .zero });
    try pair.append_many(1, 25, 2, &data);
    try pair.disk.store().sync();
    try testing.expectEqual(1, pair.oldest());
    // The hard state was saved long before the start that the log has now.
    try pair.save_snapshot(&.{ .index = idx(20), .term = term_of(2), .data = "state" });
    try testing.expectEqual(1, pair.oldest()); // Not before it is durable.
    try pair.disk.store().sync();
    try testing.expect(pair.oldest() >= 4);
    try pair.reopen();
    try pair.append_many(26, 27, 2, &data);
    try pair.reopen();
}

test "disk log: a snapshot before the start is passed over" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();

    const data: [500]u8 = @splat('x');
    try pair.append_many(1, 20, 1, &data);
    try pair.save_snapshot(&.{ .index = idx(5), .term = term_of(1), .data = "old" });
    try pair.disk.store().sync();
    // Its last entry was in the log before the record of the snapshot at 5.
    try pair.save_snapshot(&.{ .index = idx(12), .term = term_of(1), .data = "new" });
    try pair.disk.store().sync();
    try pair.reopen();
    try testing.expectEqual(idx(12), pair.disk.memory.base_index);
}

test "disk log: a snapshot from a leader starts the log, also with nothing after it" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();

    const data: [500]u8 = @splat('x');
    try pair.append_many(1, 15, 1, &data);
    try pair.save_snapshot(&.{ .index = idx(40), .term = term_of(4), .data = "installed" });
    try pair.disk.store().sync();
    try testing.expect(pair.oldest() >= 2);
    try pair.reopen();
    try testing.expectEqual(idx(40), pair.disk.store().last_index());
    try pair.append_many(41, 43, 4, "after");
    try pair.reopen();
}

test "disk log: random changes and restarts, next to a store in memory" {
    for (0..8) |seed| {
        errdefer std.log.err("seed {d}", .{seed});
        var pair: Pair = undefined;
        try pair.init();
        defer pair.deinit();

        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var snapshots: u32 = 0;
        for (0..400) |_| {
            const change = fx.Change.draw(random, &pair.memory, 0);
            snapshots += @intFromBool(change == .snapshot);
            try change.apply(pair.disk.store());
            try change.apply(LogStore.init(&pair.memory));
            try testing.expect(fx.same(&pair.disk.memory, &pair.memory));
            if (random.uintLessThan(u32, 16) == 0) try pair.reopen();
        }
        try testing.expect(snapshots >= 10);
        try testing.expect(pair.disk.log.live_count <= 24); // The old files go.
    }
}

test "disk log: an entry and a snapshot longer than a frame of strata" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const dir = try fx.open_dir(&tmp, "log");
    defer dir.close(io);

    const long = try gpa.alloc(u8, (2 << 20) + 5);
    defer gpa.free(long);

    for (long, 0..) |*byte, at| byte.* = @truncate(at *% 31);
    var options = fx.options;
    options.limits.data_bytes_max = @intCast(long.len);
    options.limits.snapshot_bytes_max = @intCast(long.len);
    var disk: DiskLog = undefined;
    try disk.open(io, gpa, dir, options);
    {
        errdefer disk.close(gpa);
        try disk.store().append(&.{
            .{ .index = idx(1), .term = term_of(1), .kind = .normal, .data = long },
        });
        try disk.store().save_snapshot(
            &.{ .index = idx(3), .term = term_of(2), .data = long },
            &three,
        );
        try disk.store().append(&.{
            .{ .index = idx(4), .term = term_of(2), .kind = .normal, .data = long },
        });
        try disk.store().sync();
    }
    disk.close(gpa);
    // What it holds is more than the limits of the next one.
    try testing.expectError(error.LimitsTooSmall, disk.open(io, gpa, dir, fx.options));
    try disk.open(io, gpa, dir, options);
    defer disk.close(gpa);

    const record = (try disk.store().load_snapshot()).?;
    try testing.expectEqualSlices(u8, long, record.snapshot.data);
    try testing.expectEqualSlices(u8, long, (try disk.store().get(idx(4))).data);
}

test "disk log: one program at a time" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();

    var second: DiskLog = undefined;
    try testing.expectError(error.WouldBlock, second.open(io, gpa, pair.dir, fx.options));
    try pair.append_many(1, 1, 1, "still works");
}

test "disk log: a store that is full says so and changes nothing" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();

    try pair.append_many(1, fx.limits.entries_max, 1, "");
    const one_more: types.Entry = .{
        .index = idx(fx.limits.entries_max + 1),
        .term = term_of(1),
        .kind = .normal,
        .data = "",
    };
    try testing.expectError(error.StoreFull, pair.disk.store().append(&.{one_more}));
    const long: [fx.limits.snapshot_bytes_max + 1]u8 = @splat(0);
    try testing.expectError(error.StoreFull, pair.disk.store().save_snapshot(
        &.{ .index = idx(3), .term = term_of(1), .data = &long },
        &three,
    ));
    try testing.expectEqual(null, pair.disk.fault);
    try pair.reopen();
}

test "disk log: damage in what was synced is an error, and the files stay as they are" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();

    try pair.append_many(1, 3, 1, "abcdefgh");
    try pair.disk.store().sync();
    try pair.append_many(4, 4, 1, "after the sync"); // Says that the others are durable.
    pair.close();
    const name = "wal-00000001.log";
    const before = try pair.dir.readFileAlloc(io, name, gpa, .unlimited);
    defer gpa.free(before);

    const at = std.mem.find(u8, before, "abcdefgh").?;
    before[at] ^= 1;
    try pair.dir.writeFile(io, .{ .sub_path = name, .data = before });
    try testing.expectError(error.ChecksumMismatch, pair.open());
    const after = try pair.dir.readFileAlloc(io, name, gpa, .unlimited);
    defer gpa.free(after);

    try testing.expectEqualSlices(u8, before, after);
}

/// Writes `count` records, whole and with good checksums, but of any content and in any order.
fn write_nonsense(random: std.Random, dir: Io.Dir, count: u32) !void {
    var log: strata.wal.Writer = undefined;
    try log.init(io, gpa, dir, .{
        .segments_max = 16,
        .sync_policy = .none,
        .tail_rule = .synced_frames,
        .segment_bytes_max = 1 << 16,
    });
    defer log.deinit(io, gpa);

    for (0..count) |_| {
        var payload: [40]u8 = @splat(0);
        for (0..5) |field| payload[field * 8] = random.uintLessThan(u8, 5);
        payload[16] = random.uintAtMost(u8, 3); // A kind, or a number of voters.
        for (17..19) |at| payload[at] = random.uintAtMost(u8, 1);
        const lens = [_]usize{ 17, 8, 24, 19 + 8 * @as(usize, random.uintAtMost(u8, 2)), 3 };
        const which = random.uintLessThan(u8, 12);
        const kind = if (which < 4) which else @as(u8, if (which < 11) 0 else 4); // 4 is unknown.
        const frame_type: strata.wal.frame.Type = @fromBackingInt(128 + kind);
        _ = try log.append(io, frame_type, payload[0..lens[kind]]);
    }
}

test "disk log: records that make no sense are an error or a store that holds" {
    var prng = std.Random.DefaultPrng.init(0xbad);
    const random = prng.random();
    var opened: u32 = 0;
    const tries = 1500;
    for (0..tries) |round| {
        errdefer std.log.err("round {d}", .{round});
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();

        const dir = try fx.open_dir(&tmp, "log");
        defer dir.close(io);

        try write_nonsense(random, dir, random.intRangeAtMost(u32, 1, 6));
        var disk: DiskLog = undefined;
        disk.open(io, gpa, dir, fx.options) catch |err| {
            try testing.expectEqual(error.Corrupted, err);
            continue;
        };
        defer disk.close(gpa);

        opened += 1;
        try disk.memory.check_invariants();
        _ = disk.store().load_hard_state() catch |err| {
            try testing.expectEqual(error.StoreCorrupt, err);
        };
        _ = try disk.store().load_snapshot();
    }
    try testing.expect(opened >= tries / 100);
    try testing.expect(opened <= tries / 2);
}

test "disk log: once the disk has failed, so does every change" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const dir = try fx.open_dir(&tmp, "log");
    defer dir.close(io);

    var fio: strata.testing.fault_io.FaultIo = undefined;
    fio.init(io, .{ .write = .none, .read = .none, .after_calls = 0 });
    var disk: DiskLog = undefined;
    try disk.open(fio.io(), gpa, dir, fx.options);
    defer disk.close(gpa);

    const store = disk.store();
    try store.append(&.{.{ .index = idx(1), .term = term_of(1), .kind = .normal, .data = "a" }});
    fio.plan.sync_fail_after = fio.sync_calls;
    try testing.expectError(error.StoreIoFailed, store.sync());
    try testing.expectEqual(error.InputOutput, disk.fault.?);
    fio.plan.sync_fail_after = null;
    try testing.expectError(error.StoreIoFailed, store.sync());
    try testing.expectError(error.StoreIoFailed, store.save_hard_state(&.{
        .term = term_of(2),
        .vote = .none,
        .commit_index = .zero,
    }));
}
