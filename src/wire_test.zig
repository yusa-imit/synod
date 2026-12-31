//! Tests of `wire.zig`: every message comes back as it was, the bytes stay what they are, and no
//! bytes at all can hurt.

const std = @import("std");
const testing = std.testing;
const types = @import("types.zig");
const wire = @import("wire.zig");

const Entry = types.Entry;
const Message = types.Message;
const NodeId = types.NodeId;

const limits: Message.Limits = .{
    .entries_max = 4,
    .entry_bytes_max = 32,
    .snapshot_bytes_max = 64,
};

/// Draws messages whose slices are its own.
const Source = struct {
    random: std.Random,
    bytes: [128]u8 = undefined,
    entries: [limits.entries_max]Entry = undefined,
    nodes: [6]NodeId = undefined,

    /// Small, large or anything.
    fn number(source: *Source) u64 {
        return switch (source.random.uintLessThan(u32, 4)) {
            0 => source.random.uintLessThan(u64, 4),
            1 => std.math.maxInt(u64) - 8 - source.random.uintLessThan(u64, 4),
            else => source.random.int(u64) >> 1,
        };
    }

    fn header(source: *Source) types.Header {
        return .{
            .protocol_version = source.random.int(u16),
            .term = @fromBackingInt(source.number()),
            .from = @fromBackingInt(source.number()),
            .to = @fromBackingInt(source.number()),
        };
    }

    fn draw(source: *Source) Message {
        const random = source.random;
        random.bytes(&source.bytes);
        const head = source.header();
        return switch (random.enumValue(types.MessageKind)) {
            .request_vote => .{ .request_vote = source.vote_request(head) },
            .pre_vote => .{ .pre_vote = source.vote_request(head) },
            .request_vote_response => .{
                .request_vote_response = .{ .header = head, .granted = random.boolean() },
            },
            .pre_vote_response => .{
                .pre_vote_response = .{ .header = head, .granted = random.boolean() },
            },
            .append_entries => .{ .append_entries = source.append_request(head) },
            .append_entries_response => .{ .append_entries_response = .{
                .header = head,
                .round = source.number(),
                .outcome = if (random.boolean())
                    .{ .accepted = @fromBackingInt(source.number()) }
                else
                    .{ .rejected = .{
                        .index = @fromBackingInt(source.number()),
                        .term = @fromBackingInt(source.number()),
                    } },
            } },
            .install_snapshot => .{ .install_snapshot = source.snapshot_request(head) },
            .install_snapshot_response => .{ .install_snapshot_response = .{
                .header = head,
                .match_index = @fromBackingInt(source.number()),
            } },
            .timeout_now => .{ .timeout_now = .{
                .header = head,
                .last_log_index = @fromBackingInt(source.number()),
            } },
        };
    }

    fn vote_request(source: *Source, head: types.Header) types.VoteRequest {
        return .{
            .header = head,
            .last_log_index = @fromBackingInt(source.number()),
            .last_log_term = @fromBackingInt(source.number()),
        };
    }

    fn append_request(source: *Source, head: types.Header) types.AppendRequest {
        const random = source.random;
        const prev = source.number();
        const count = random.uintAtMost(usize, source.entries.len);
        for (source.entries[0..count], 1..) |*entry, offset| {
            entry.* = .{
                .index = @fromBackingInt(prev + offset),
                .term = @fromBackingInt(source.number()),
                .kind = random.enumValue(types.EntryKind),
                .data = source.bytes[0..random.uintAtMost(usize, limits.entry_bytes_max)],
            };
        }
        return .{
            .header = head,
            .prev_log_index = @fromBackingInt(prev),
            .prev_log_term = @fromBackingInt(source.number()),
            .leader_commit = @fromBackingInt(source.number()),
            .round = source.number(),
            .entries = source.entries[0..count],
        };
    }

    fn snapshot_request(source: *Source, head: types.Header) types.SnapshotRequest {
        const random = source.random;
        for (&source.nodes) |*node| node.* = @fromBackingInt(source.number());
        const voters = random.uintAtMost(usize, 3);
        return .{
            .header = head,
            .snapshot = .{
                .index = @fromBackingInt(source.number()),
                .term = @fromBackingInt(source.number()),
                .data = source.bytes[0..random.uintAtMost(usize, limits.snapshot_bytes_max)],
            },
            .configuration = .{
                .voters = source.nodes[0..voters],
                .voters_outgoing = source.nodes[voters..][0..random.uintAtMost(usize, 2)],
                .learners = source.nodes[4..][0..random.uintAtMost(usize, 2)],
            },
        };
    }
};

fn scratch_of(entries: []Entry) wire.Scratch {
    return .{ .entries = entries, .nodes = undefined };
}

test "wire: every message comes back as it was" {
    var prng = std.Random.DefaultPrng.init(0x3172e);
    var source: Source = .{ .random = prng.random() };
    var out: [512]u8 = undefined;
    for (0..20_000) |_| {
        const message = source.draw();
        const frame = wire.encode(&message, &out);
        try testing.expect(frame.len <= wire.frame_bytes_max(limits));
        try testing.expectEqual(frame.len, wire.frame_size(&message));
        try testing.expectEqual(@as(?u32, @intCast(frame.len)), wire.frame_size_of(
            frame[0..4],
            limits,
        ));
        var entries: [limits.entries_max]Entry = undefined;
        var scratch = scratch_of(&entries);
        try testing.expectEqualDeep(message, try wire.decode(frame, &scratch));
    }
}

test "wire: the bytes of version 1 stay what they are" {
    const entries = [_]Entry{.{
        .index = @fromBackingInt(8),
        .term = @fromBackingInt(5),
        .kind = .normal,
        .data = "ab",
    }};
    const message: Message = .{ .append_entries = .{
        .header = .{
            .protocol_version = 1,
            .term = @fromBackingInt(6),
            .from = @fromBackingInt(1),
            .to = @fromBackingInt(2),
        },
        .prev_log_index = @fromBackingInt(7),
        .prev_log_term = @fromBackingInt(4),
        .leader_commit = @fromBackingInt(3),
        .round = 9,
        .entries = &entries,
    } };
    var out: [128]u8 = undefined;
    const frame = wire.encode(&message, &out);
    const want = "5b000000" ++ "0100" ++ "05" ++ "00" ++ "0000000000000000" ++
        "0600000000000000" ++ "0100000000000000" ++ "0200000000000000" ++
        "0700000000000000" ++ "0400000000000000" ++ "0300000000000000" ++
        "0900000000000000" ++ "01000000" ++
        "0500000000000000" ++ "01" ++ "02000000" ++ "6162";
    var bytes: [want.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, want);
    try testing.expectEqual(bytes.len, frame.len);
    try testing.expectEqualSlices(u8, bytes[0..8], frame[0..8]);
    try testing.expectEqualSlices(u8, bytes[16..], frame[16..]);
    // XXH64 is a fixed function, so this holds on every machine.
    const sum = std.mem.readInt(u64, frame[8..16], .little);
    try testing.expectEqual(@as(u64, 7313082749201973400), sum);
}

test "wire: a changed byte is an error" {
    var prng = std.Random.DefaultPrng.init(0xf11b);
    var source: Source = .{ .random = prng.random() };
    var out: [512]u8 = undefined;
    for (0..5_000) |_| {
        const message = source.draw();
        const len = wire.encode(&message, &out).len;
        const at = source.random.uintLessThan(usize, len);
        out[at] ^= @as(u8, 1) << source.random.int(u3);
        var entries: [limits.entries_max]Entry = undefined;
        var scratch = scratch_of(&entries);
        const want = if (at < 4) error.WireLength else error.WireChecksum;
        try testing.expectError(want, wire.decode(out[0..len], &scratch));
        // Cut short, it is not a frame either.
        try testing.expectError(error.WireLength, wire.decode(out[0..at], &scratch));
    }
}

test "wire: bytes with a good checksum are an error or a message, whatever they are" {
    var prng = std.Random.DefaultPrng.init(0xbadf);
    var source: Source = .{ .random = prng.random() };
    const random = source.random;
    var out: [512]u8 = undefined;
    var again: [512]u8 = undefined;
    var decoded: u32 = 0;
    var refused: u32 = 0;
    for (0..30_000) |_| {
        const message = source.draw();
        var len = wire.encode(&message, &out).len;
        for (0..random.uintAtMost(u32, 3)) |_| {
            out[random.uintLessThan(usize, len)] = random.int(u8) & random.int(u8);
        }
        if (random.boolean()) len = random.intRangeAtMost(usize, wire.header_size + 1, len + 9);
        std.mem.writeInt(u32, out[0..4], @intCast(len), .little);
        var hasher = std.hash.XxHash64.init(0);
        hasher.update(out[0..8]);
        hasher.update(out[16..len]);
        std.mem.writeInt(u64, out[8..16], hasher.final(), .little);

        var entries: [limits.entries_max]Entry = undefined;
        var scratch = scratch_of(&entries);
        if (wire.decode(out[0..len], &scratch)) |found| {
            // What was taken is a frame of this version, byte for byte.
            try testing.expectEqualSlices(u8, out[0..len], wire.encode(&found, &again));
            found.validate(limits) catch {};
            decoded += 1;
        } else |err| {
            try testing.expect(err != error.WireChecksum);
            refused += 1;
        }
    }
    try testing.expect(decoded >= 5_000);
    try testing.expect(refused >= 5_000);
}

test "wire: a length that no frame has is refused before anything is read" {
    var start: [4]u8 = undefined;
    for ([_]u32{ 0, wire.header_size, std.math.maxInt(u32) }) |size| {
        std.mem.writeInt(u32, &start, size, .little);
        try testing.expectEqual(@as(?u32, null), wire.frame_size_of(&start, limits));
    }
    const longest: u32 = @intCast(wire.frame_bytes_max(limits));
    std.mem.writeInt(u32, &start, longest, .little);
    try testing.expectEqual(@as(?u32, longest), wire.frame_size_of(&start, limits));
    std.mem.writeInt(u32, &start, longest + 1, .little);
    try testing.expectEqual(@as(?u32, null), wire.frame_size_of(&start, limits));
}
