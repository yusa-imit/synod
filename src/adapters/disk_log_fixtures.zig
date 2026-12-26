//! What the tests of `DiskLog` share: a comparison of two stores, and a stream of random changes
//! that a Raft node could make. Test code only.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const disk_log = @import("disk_log.zig");
const synod = @import("synod");
const types = synod.types;

const DiskLog = disk_log.DiskLog;
const LogStore = synod.interfaces.LogStore;
const MemoryStore = synod.store.MemoryStore;
const NodeId = types.NodeId;

pub const limits: synod.store.Options = .{
    .entries_max = 64,
    .data_bytes_max = 16 << 10,
    .snapshot_bytes_max = 4 << 10,
};
/// Longest data of an entry and of a snapshot.
pub const data_len_max: u32 = 700;
/// Most entries of one `append`.
pub const batch_max: u32 = 4;

/// Small files, so that a test has many. The policy is one that `strata.testing` can see.
pub const options: disk_log.Options = .{
    .limits = limits,
    .sync_policy = .fsync,
    .segment_bytes_max = 3000,
};

pub fn idx(value: u64) types.Index {
    return @fromBackingInt(value);
}

pub fn term_of(value: u64) types.Term {
    return @fromBackingInt(value);
}

pub fn open_dir(tmp: *testing.TmpDir, path: []const u8) !Io.Dir {
    const iterate: Io.Dir.OpenOptions = .{ .iterate = true };
    return tmp.dir.createDirPathOpen(testing.io, path, .{ .open_options = iterate });
}

/// Whether two stores say the same, to whoever may ask.
pub fn same(a: *MemoryStore, b: *MemoryStore) bool {
    if (a.last_index() != b.last_index()) return false;
    if (a.base_index != b.base_index or a.base_term != b.base_term) return false;
    if (!a.hard_state.eql(&b.hard_state)) return false;
    if (a.count != b.count) return false;
    for (a.entries[0..a.count], b.entries[0..b.count]) |x, y| {
        if (x.index != y.index or x.term != y.term or x.kind != y.kind) return false;
        if (!std.mem.eql(u8, x.data, y.data)) return false;
    }
    if ((a.snapshot == null) != (b.snapshot == null)) return false;
    const x = a.snapshot orelse return true;
    const y = b.snapshot.?;
    return std.mem.eql(u8, x.snapshot.data, y.snapshot.data) and
        std.mem.eql(NodeId, x.configuration.voters, y.configuration.voters) and
        std.mem.eql(NodeId, x.configuration.voters_outgoing, y.configuration.voters_outgoing) and
        std.mem.eql(NodeId, x.configuration.learners, y.configuration.learners);
}

/// One change, with nothing borrowed: the bytes follow from `seed`.
pub const Change = union(enum) {
    /// A batch is as many of these, `batch` counting down to 1, so that a batch that a crash
    /// has cut is a state of its own.
    append: struct { index: u64, term: u64, len: u32, seed: u64, batch: u32 },
    truncate: u64,
    hard_state: types.HardState,
    snapshot: struct { index: u64, term: u64, len: u32, seed: u64 },
    sync,

    /// Draws a change that a node could make to `memory`. A batch comes one entry at a time, and
    /// `batch_left` is what is missing of it.
    pub fn draw(random: std.Random, memory: *MemoryStore, batch_left: u32) Change {
        const last = @backingInt(memory.last_index());
        const base = @backingInt(memory.base_index);
        const commit = @backingInt(memory.hard_state.commit_index);
        assert(commit <= last);
        const room = memory.entries.len - memory.count;
        if (batch_left > 0) return draw_append(random, memory, batch_left);
        switch (random.uintLessThan(u32, 16)) {
            0...6 => if (room >= batch_max and has_room(memory)) {
                return draw_append(random, memory, random.intRangeAtMost(u32, 1, batch_max));
            },
            7 => if (last > @max(commit, base)) {
                return .{ .truncate = random.intRangeAtMost(u64, @max(commit, base) + 1, last) };
            },
            8...10 => return draw_hard_state(random, memory),
            11 => return draw_install(random, memory),
            12 => return .sync,
            else => {},
        }
        if (commit <= base or random.boolean()) return .sync;
        const index = random.intRangeAtMost(u64, base + 1, commit);
        const held = memory.entries[index - base - 1];
        return .{ .snapshot = .{
            .index = index,
            .term = @backingInt(held.term),
            .len = random.uintAtMost(u32, data_len_max),
            .seed = random.int(u64),
        } };
    }

    fn has_room(memory: *const MemoryStore) bool {
        return memory.data.len - memory.data_used >= batch_max * data_len_max;
    }

    fn draw_append(random: std.Random, memory: *MemoryStore, batch: u32) Change {
        const raised = random.uintLessThan(u32, 8) == 0;
        const floor = @max(1, @backingInt(memory.last_term()));
        return .{ .append = .{
            .index = @backingInt(memory.last_index()) + 1,
            .term = floor + @intFromBool(raised),
            .len = random.uintAtMost(u32, data_len_max),
            .seed = random.int(u64),
            .batch = batch,
        } };
    }

    fn draw_hard_state(random: std.Random, memory: *MemoryStore) Change {
        const last = @backingInt(memory.last_index());
        const commit = @backingInt(memory.hard_state.commit_index);
        return .{ .hard_state = .{
            .term = term_of(@backingInt(memory.hard_state.term) + random.intRangeAtMost(u64, 1, 2)),
            .vote = @fromBackingInt(random.uintAtMost(u64, 5)),
            .commit_index = idx(random.intRangeAtMost(u64, commit, last)),
        } };
    }

    /// A snapshot from a leader: past the log, or in it with another term.
    fn draw_install(random: std.Random, memory: *MemoryStore) Change {
        const last = @backingInt(memory.last_index());
        const floor = @max(
            @backingInt(memory.base_index),
            @backingInt(memory.hard_state.commit_index),
        );
        return .{ .snapshot = .{
            .index = random.intRangeAtMost(u64, floor + 1, last + 3),
            .term = @backingInt(memory.last_term()) + 1,
            .len = random.uintAtMost(u32, data_len_max),
            .seed = random.int(u64),
        } };
    }

    /// Makes the change in `store`. `append` only takes the entries of `batch`, all at once.
    pub fn apply(change: Change, store: LogStore) !void {
        switch (change) {
            .append => |one| {
                var buffer: [data_len_max]u8 = undefined;
                try store.append(&.{entry_of(one, &buffer)});
            },
            .truncate => |from| try store.truncate(idx(from)),
            .hard_state => |*hard_state| try store.save_hard_state(hard_state),
            .snapshot => |taken| {
                var buffer: [data_len_max]u8 = undefined;
                var nodes: [8]NodeId = undefined;
                const configuration = configuration_of(taken.seed, &nodes);
                try store.save_snapshot(&.{
                    .index = idx(taken.index),
                    .term = term_of(taken.term),
                    .data = fill(buffer[0..taken.len], taken.seed),
                }, &configuration);
            },
            .sync => try store.sync(),
        }
    }
};

/// Makes a whole batch in one call.
pub fn append_batch(store: LogStore, batch: []const Change) !void {
    assert(batch.len >= 1);
    assert(batch.len <= batch_max);
    var buffers: [batch_max][data_len_max]u8 = undefined;
    var entries: [batch_max]types.Entry = undefined;
    for (batch, 0..) |change, at| entries[at] = entry_of(change.append, &buffers[at]);
    try store.append(entries[0..batch.len]);
}

fn entry_of(one: @FieldType(Change, "append"), buffer: *[data_len_max]u8) types.Entry {
    return .{
        .index = idx(one.index),
        .term = term_of(one.term),
        .kind = if (one.seed & 7 == 0) .conf_change else .normal,
        .data = fill(buffer[0..one.len], one.seed),
    };
}

fn fill(out: []u8, seed: u64) []const u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    prng.random().bytes(out);
    return out;
}

fn configuration_of(seed: u64, nodes: *[8]NodeId) types.Configuration {
    for (nodes, 1..) |*node, value| node.* = @fromBackingInt(value);
    const voters = 1 + seed % 3;
    const learners = (seed >> 8) % 3;
    return .{
        .voters = nodes[0..voters],
        .voters_outgoing = nodes[0 .. (seed >> 16) % 4],
        .learners = nodes[voters..][0..learners],
    };
}
