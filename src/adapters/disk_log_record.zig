//! The records of a `DiskLog`: how they are written into a frame of strata's log and read back.
//!
//! Each kind has a frame type of its own, and a kind whose bytes ever change gets a new one, so
//! an old program refuses what it does not know. Integers are little-endian. The frame carries
//! the length and a checksum.
//!
//!     entry       index u64, term u64, kind u8, data
//!     truncate    from u64
//!     hard_state  term u64, vote u64, commit_index u64
//!     snapshot    index u64, term u64, three counts u8 (voters, voters_outgoing, learners),
//!                 so many node ids u64, data
//!
//! Decoding takes bytes that a disk has returned: whatever they are, the answer is a value that
//! holds what `types.zig` asks of it, or `error.Corrupted`. Allocation: none; what is decoded
//! borrows from the payload, the node ids from a buffer of the caller.

const std = @import("std");
const assert = std.debug.assert;
const strata = @import("strata");
const synod = @import("synod");
const types = synod.types;

const FrameType = strata.wal.frame.Type;

pub const entry_type: FrameType = @fromBackingInt(128);
pub const truncate_type: FrameType = @fromBackingInt(129);
pub const hard_state_type: FrameType = @fromBackingInt(130);
pub const snapshot_type: FrameType = @fromBackingInt(131);

pub const entry_header_size: u32 = 17;
pub const truncate_size: u32 = 8;
pub const hard_state_size: u32 = 24;
const snapshot_fixed_size: u32 = 19;
/// Most node ids a configuration has.
pub const nodes_max: u32 = 2 * types.voters_max + types.learners_max;
pub const snapshot_header_size_max: u32 = snapshot_fixed_size + 8 * nodes_max;

pub const Error = error{Corrupted};

comptime {
    assert(types.voters_max <= std.math.maxInt(u8));
    assert(types.learners_max <= std.math.maxInt(u8));
    assert(@sizeOf(types.HardState) == hard_state_size);
}

fn put(bytes: []u8, value: u64) void {
    std.mem.writeInt(u64, bytes[0..8], value, .little);
}

fn get(bytes: []const u8) u64 {
    return std.mem.readInt(u64, bytes[0..8], .little);
}

/// What goes before the data of an entry.
pub fn entry_header(entry: *const types.Entry) [entry_header_size]u8 {
    assert(entry.index != .zero);
    assert(entry.term != .zero);
    var header: [entry_header_size]u8 = undefined;
    put(header[0..8], @backingInt(entry.index));
    put(header[8..16], @backingInt(entry.term));
    header[16] = @backingInt(entry.kind);
    return header;
}

pub fn decode_entry(payload: []const u8) Error!types.Entry {
    if (payload.len < entry_header_size) return error.Corrupted;
    const entry: types.Entry = .{
        .index = @fromBackingInt(get(payload[0..8])),
        .term = @fromBackingInt(get(payload[8..16])),
        .kind = std.enums.fromInt(types.EntryKind, payload[16]) orelse return error.Corrupted,
        .data = payload[entry_header_size..],
    };
    if (entry.index == .zero or entry.term == .zero) return error.Corrupted;
    return entry;
}

pub fn encode_truncate(from: types.Index) [truncate_size]u8 {
    assert(from != .zero);
    var payload: [truncate_size]u8 = undefined;
    put(&payload, @backingInt(from));
    return payload;
}

pub fn decode_truncate(payload: []const u8) Error!types.Index {
    if (payload.len != truncate_size) return error.Corrupted;
    const from: types.Index = @fromBackingInt(get(payload));
    if (from == .zero) return error.Corrupted;
    return from;
}

pub fn encode_hard_state(hard_state: *const types.HardState) [hard_state_size]u8 {
    assert(hard_state.vote == .none or hard_state.term != .zero);
    var payload: [hard_state_size]u8 = undefined;
    put(payload[0..8], @backingInt(hard_state.term));
    put(payload[8..16], @backingInt(hard_state.vote));
    put(payload[16..24], @backingInt(hard_state.commit_index));
    return payload;
}

pub fn decode_hard_state(payload: []const u8) Error!types.HardState {
    if (payload.len != hard_state_size) return error.Corrupted;
    const hard_state: types.HardState = .{
        .term = @fromBackingInt(get(payload[0..8])),
        .vote = @fromBackingInt(get(payload[8..16])),
        .commit_index = @fromBackingInt(get(payload[16..24])),
    };
    if (hard_state.vote != .none and hard_state.term == .zero) return error.Corrupted;
    return hard_state;
}

/// Writes what goes before the data of a snapshot into `out` and returns that part of it.
pub fn snapshot_header(
    out: *[snapshot_header_size_max]u8,
    snapshot: *const types.Snapshot,
    configuration: *const types.Configuration,
) []const u8 {
    assert(snapshot.index != .zero);
    assert(snapshot.term != .zero);
    put(out[0..8], @backingInt(snapshot.index));
    put(out[8..16], @backingInt(snapshot.term));
    const lists = [_][]const types.NodeId{
        configuration.voters, configuration.voters_outgoing, configuration.learners,
    };
    var used: usize = snapshot_fixed_size;
    for (lists, 0..) |list, which| {
        out[16 + which] = @intCast(list.len);
        for (list) |node| {
            put(out[used..][0..8], @backingInt(node));
            used += 8;
        }
    }
    assert(used <= snapshot_header_size_max);
    return out[0..used];
}

/// The node ids of the result are in `nodes`.
pub fn decode_snapshot(
    payload: []const u8,
    nodes: *[nodes_max]types.NodeId,
) Error!synod.interfaces.SnapshotRecord {
    if (payload.len < snapshot_fixed_size) return error.Corrupted;
    var lists: [3][]const types.NodeId = undefined;
    var used: usize = 0;
    var rest = payload[snapshot_fixed_size..];
    for (&lists, payload[16..][0..3]) |*list, count| {
        if (count > nodes_max - used) return error.Corrupted;
        if (rest.len < @as(usize, 8) * count) return error.Corrupted;
        for (nodes[used..][0..count]) |*node| {
            node.* = @fromBackingInt(get(rest[0..8]));
            rest = rest[8..];
        }
        list.* = nodes[used..][0..count];
        used += count;
    }
    const record: synod.interfaces.SnapshotRecord = .{
        .snapshot = .{
            .index = @fromBackingInt(get(payload[0..8])),
            .term = @fromBackingInt(get(payload[8..16])),
            .data = rest,
        },
        .configuration = .{
            .voters = lists[0],
            .voters_outgoing = lists[1],
            .learners = lists[2],
        },
    };
    if (record.snapshot.index == .zero) return error.Corrupted;
    if (record.snapshot.term == .zero) return error.Corrupted;
    record.configuration.validate() catch return error.Corrupted;
    return record;
}

const testing = std.testing;

fn node_id(value: u64) types.NodeId {
    return @fromBackingInt(value);
}

test "disk log record: an entry comes back as it was" {
    const entry: types.Entry = .{
        .index = @fromBackingInt(0x0102030405060708),
        .term = @fromBackingInt(9),
        .kind = .conf_change,
        .data = "data",
    };
    const header = entry_header(&entry);
    try testing.expectEqualSlices(u8, &.{ 8, 7, 6, 5, 4, 3, 2, 1 }, header[0..8]);
    const payload = header ++ "data".*;
    const found = try decode_entry(&payload);
    try testing.expectEqual(entry.index, found.index);
    try testing.expectEqual(entry.term, found.term);
    try testing.expectEqual(entry.kind, found.kind);
    try testing.expectEqualStrings("data", found.data);
}

test "disk log record: a hard state and a truncation come back as they were" {
    const hard_state: types.HardState = .{
        .term = @fromBackingInt(3),
        .vote = node_id(2),
        .commit_index = @fromBackingInt(7),
    };
    const found = try decode_hard_state(&encode_hard_state(&hard_state));
    try testing.expect(found.eql(&hard_state));
    const from: types.Index = @fromBackingInt(12);
    try testing.expectEqual(from, try decode_truncate(&encode_truncate(from)));
}

test "disk log record: a snapshot comes back with its three lists" {
    const voters = [_]types.NodeId{ node_id(1), node_id(2), node_id(3) };
    const outgoing = [_]types.NodeId{ node_id(2), node_id(4) };
    const learners = [_]types.NodeId{node_id(9)};
    const configuration: types.Configuration = .{
        .voters = &voters,
        .voters_outgoing = &outgoing,
        .learners = &learners,
    };
    const snapshot: types.Snapshot = .{
        .index = @fromBackingInt(5),
        .term = @fromBackingInt(2),
        .data = "state",
    };
    var header: [snapshot_header_size_max]u8 = undefined;
    const head = snapshot_header(&header, &snapshot, &configuration);
    var payload: [snapshot_header_size_max + 5]u8 = undefined;
    @memcpy(payload[0..head.len], head);
    @memcpy(payload[head.len..][0..5], "state");
    var nodes: [nodes_max]types.NodeId = undefined;
    const found = try decode_snapshot(payload[0 .. head.len + 5], &nodes);
    try testing.expectEqual(snapshot.index, found.snapshot.index);
    try testing.expectEqual(snapshot.term, found.snapshot.term);
    try testing.expectEqualStrings("state", found.snapshot.data);
    try testing.expectEqualSlices(types.NodeId, &voters, found.configuration.voters);
    try testing.expectEqualSlices(types.NodeId, &outgoing, found.configuration.voters_outgoing);
    try testing.expectEqualSlices(types.NodeId, &learners, found.configuration.learners);
}

test "disk log record: arbitrary bytes are an error or a value that holds" {
    var prng = std.Random.DefaultPrng.init(0xd15c);
    const random = prng.random();
    var bytes: [64]u8 = undefined;
    var taken: u32 = 0;
    for (0..20_000) |_| {
        const len = random.uintAtMost(usize, bytes.len);
        random.bytes(bytes[0..len]);
        // Mostly small numbers, so that some of them pass.
        for (bytes[0..len], 0..) |*byte, at| {
            if (at % 8 != 0 and random.uintLessThan(u32, 8) != 0) byte.* = 0;
        }
        var nodes: [nodes_max]types.NodeId = undefined;
        if (decode_entry(bytes[0..len])) |entry| {
            try testing.expect(entry.term != .zero and entry.index != .zero);
            taken += 1;
        } else |_| {}
        if (decode_snapshot(bytes[0..len], &nodes)) |record| {
            try record.configuration.validate();
            taken += 1;
        } else |_| {}
        if (decode_hard_state(bytes[0..len])) |_| {
            taken += 1;
        } else |_| {}
        if (decode_truncate(bytes[0..len])) |_| {
            taken += 1;
        } else |_| {}
    }
    try testing.expect(taken > 100);
}
