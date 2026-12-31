//! synod.wire — The bytes of a `Message` between two nodes (ADR-011).
//!
//! A message is one frame. Integers are little-endian:
//!
//!      0  length    u32  of the whole frame, this header included
//!      4  version   u16  `Header.protocol_version`
//!      6  kind      u8   `MessageKind`
//!      7  reserved  u8   zero
//!      8  checksum  u64  XXH64 (seed 0) of the bytes 0..8, then of all from 16 on
//!     16  term      u64
//!     24  from      u64
//!     32  to        u64
//!     40  body
//!
//! Bodies, by kind:
//!
//!     request_vote, pre_vote       last_log_index u64, last_log_term u64
//!     request_vote_response,
//!     pre_vote_response            granted u8 (0 or 1)
//!     append_entries               prev_log_index u64, prev_log_term u64, leader_commit u64,
//!                                  round u64, count u32, then `count` entries:
//!                                  term u64, kind u8, length u32, data
//!     append_entries_response      round u64, outcome u8 (1 accepted, 2 rejected),
//!                                  index u64, term u64 (zero if accepted)
//!     install_snapshot             index u64, term u64, three counts u8 (voters,
//!                                  voters_outgoing, learners), so many node ids u64, data
//!     install_snapshot_response    match_index u64
//!     timeout_now                  last_log_index u64
//!
//! The index of an entry is not in it, for it follows from `prev_log_index`. A frame ends where
//! its body does; nothing may follow.
//!
//! `decode` takes bytes that a socket has returned. Whatever they are, it returns a message that
//! can be encoded again or an error, and never reads outside them. It checks the form only: what a
//! message says is for `Message.validate`, which the node calls. The checksum finds accidents, not
//! attackers: whoever can write to the port of a node can speak for any node.
//!
//! Allocation: none. A decoded message borrows its data from the frame, and its entries and node
//! ids from a `Scratch`.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("types.zig");

const Entry = types.Entry;
const Message = types.Message;
const NodeId = types.NodeId;

pub const header_size: u32 = 40;
const offset_length: u32 = 0;
const offset_version: u32 = 4;
const offset_kind: u32 = 6;
const offset_reserved: u32 = 7;
const offset_checksum: u32 = 8;
const offset_term: u32 = 16;
const offset_from: u32 = 24;
const offset_to: u32 = 32;
const vote_request_size: u32 = 16;
const vote_response_size: u32 = 1;
const append_request_size: u32 = 36;
const entry_header_size: u32 = 13;
const append_response_size: u32 = 25;
const snapshot_request_size: u32 = 19;
const snapshot_response_size: u32 = 8;
const timeout_now_size: u32 = 8;
/// Most node ids a configuration has.
const nodes_max: u32 = 2 * types.voters_max + types.learners_max;

pub const DecodeError = error{
    /// The length in the header is not that of the frame, or the body ends too early or too late.
    WireLength,
    WireChecksum,
    /// A kind, an outcome, a flag or a reserved byte that this version does not know.
    WireValue,
    /// More entries than `Scratch` has room for.
    WireEntriesTooMany,
};

comptime {
    assert(header_size == offset_to + 8);
    assert(types.voters_max <= std.math.maxInt(u8));
    assert(types.learners_max <= std.math.maxInt(u8));
}

/// Where `decode` puts what a message needs beyond its frame.
pub const Scratch = struct {
    /// As many as a message may have: `Limits.entries_max`.
    entries: []Entry,
    nodes: [nodes_max]NodeId,
};

/// Length of the longest frame that a message within `limits` can have. A receiver takes no longer
/// one.
pub fn frame_bytes_max(limits: Message.Limits) u64 {
    const entry_bytes = @as(u64, entry_header_size) + limits.entry_bytes_max;
    const append_bytes = append_request_size + limits.entries_max * entry_bytes;
    const snapshot_bytes = snapshot_request_size + 8 * nodes_max +| limits.snapshot_bytes_max;
    const result = header_size +| @max(append_bytes, snapshot_bytes, append_response_size);
    assert(result > header_size);
    return result;
}

/// Length of the frame of `message`. Precondition: it is within the limits of a frame, 4 GiB.
pub fn frame_size(message: *const Message) u32 {
    const body: u64 = switch (message.*) {
        .request_vote, .pre_vote => vote_request_size,
        .request_vote_response, .pre_vote_response => vote_response_size,
        .append_entries => |*request| size: {
            var total: u64 = append_request_size;
            for (request.entries) |*entry| total += entry_header_size + entry.data.len;
            break :size total;
        },
        .append_entries_response => append_response_size,
        .install_snapshot => |*request| size: {
            const sets = &request.configuration;
            const nodes = sets.voters.len + sets.voters_outgoing.len + sets.learners.len;
            break :size snapshot_request_size + 8 * nodes + request.snapshot.data.len;
        },
        .install_snapshot_response => snapshot_response_size,
        .timeout_now => timeout_now_size,
    };
    assert(body >= 1);
    return @intCast(header_size + body);
}

/// The length that a frame has which begins with `start`, or null if no frame of a message within
/// `limits` has it. A reader asks this as soon as it has the first bytes.
pub fn frame_size_of(start: *const [4]u8, limits: Message.Limits) ?u32 {
    const size = std.mem.readInt(u32, start, .little);
    if (size <= header_size) return null;
    if (size > frame_bytes_max(limits)) return null;
    return size;
}

/// Writes the frame of `message` into `out` and returns it. Precondition: `out` holds
/// `frame_size(message)` bytes.
pub fn encode(message: *const Message, out: []u8) []const u8 {
    const size = frame_size(message);
    assert(out.len >= size);
    const frame = out[0..size];
    const header = message.header();
    std.mem.writeInt(u32, frame[offset_length..][0..4], size, .little);
    std.mem.writeInt(u16, frame[offset_version..][0..2], header.protocol_version, .little);
    frame[offset_kind] = @backingInt(std.meta.activeTag(message.*));
    frame[offset_reserved] = 0;
    put(frame, offset_term, @backingInt(header.term));
    put(frame, offset_from, @backingInt(header.from));
    put(frame, offset_to, @backingInt(header.to));
    const body = frame[header_size..];
    switch (message.*) {
        .request_vote, .pre_vote => |*request| {
            put(body, 0, @backingInt(request.last_log_index));
            put(body, 8, @backingInt(request.last_log_term));
        },
        .request_vote_response, .pre_vote_response => |*response| {
            body[0] = @intFromBool(response.granted);
        },
        .append_entries => |*request| encode_append_request(request, body),
        .append_entries_response => |*response| encode_append_response(response, body),
        .install_snapshot => |*request| encode_snapshot_request(request, body),
        .install_snapshot_response => |*response| put(body, 0, @backingInt(response.match_index)),
        .timeout_now => |*request| put(body, 0, @backingInt(request.last_log_index)),
    }
    std.mem.writeInt(u64, frame[offset_checksum..][0..8], checksum(frame), .little);
    return frame;
}

fn encode_append_request(request: *const types.AppendRequest, body: []u8) void {
    put(body, 0, @backingInt(request.prev_log_index));
    put(body, 8, @backingInt(request.prev_log_term));
    put(body, 16, @backingInt(request.leader_commit));
    put(body, 24, request.round);
    std.mem.writeInt(u32, body[32..][0..4], @intCast(request.entries.len), .little);
    var at: usize = append_request_size;
    for (request.entries, 1..) |*entry, offset| {
        assert(@backingInt(entry.index) == @backingInt(request.prev_log_index) + offset);
        put(body, at, @backingInt(entry.term));
        body[at + 8] = @backingInt(entry.kind);
        std.mem.writeInt(u32, body[at + 9 ..][0..4], @intCast(entry.data.len), .little);
        at += entry_header_size;
        @memcpy(body[at..][0..entry.data.len], entry.data);
        at += entry.data.len;
    }
    assert(at == body.len);
}

fn encode_append_response(response: *const types.AppendResponse, body: []u8) void {
    assert(body.len == append_response_size);
    put(body, 0, response.round);
    switch (response.outcome) {
        .accepted => |index| {
            body[8] = 1;
            put(body, 9, @backingInt(index));
            put(body, 17, 0);
        },
        .rejected => |conflict| {
            body[8] = 2;
            put(body, 9, @backingInt(conflict.index));
            put(body, 17, @backingInt(conflict.term));
        },
    }
}

fn encode_snapshot_request(request: *const types.SnapshotRequest, body: []u8) void {
    put(body, 0, @backingInt(request.snapshot.index));
    put(body, 8, @backingInt(request.snapshot.term));
    const lists = [_][]const NodeId{
        request.configuration.voters,
        request.configuration.voters_outgoing,
        request.configuration.learners,
    };
    var at: usize = snapshot_request_size;
    for (lists, 0..) |list, which| {
        body[16 + which] = @intCast(list.len);
        for (list) |node| {
            put(body, at, @backingInt(node));
            at += 8;
        }
    }
    assert(body.len - at == request.snapshot.data.len);
    @memcpy(body[at..], request.snapshot.data);
}

/// The message in `frame`, which is all of it and nothing else.
pub fn decode(frame: []const u8, scratch: *Scratch) DecodeError!Message {
    if (frame.len <= header_size) return error.WireLength;
    if (std.mem.readInt(u32, frame[0..4], .little) != frame.len) return error.WireLength;
    const sum = std.mem.readInt(u64, frame[offset_checksum..][0..8], .little);
    if (sum != checksum(frame)) return error.WireChecksum;
    if (frame[offset_reserved] != 0) return error.WireValue;
    const kind = std.enums.fromInt(types.MessageKind, frame[offset_kind]) orelse
        return error.WireValue;
    const header: types.Header = .{
        .protocol_version = std.mem.readInt(u16, frame[offset_version..][0..2], .little),
        .term = @fromBackingInt(get(frame, offset_term)),
        .from = @fromBackingInt(get(frame, offset_from)),
        .to = @fromBackingInt(get(frame, offset_to)),
    };
    const body = frame[header_size..];
    return switch (kind) {
        .request_vote => .{ .request_vote = try decode_vote_request(header, body) },
        .pre_vote => .{ .pre_vote = try decode_vote_request(header, body) },
        .request_vote_response => .{
            .request_vote_response = try decode_vote_response(header, body),
        },
        .pre_vote_response => .{ .pre_vote_response = try decode_vote_response(header, body) },
        .append_entries => .{
            .append_entries = try decode_append_request(header, body, scratch.entries),
        },
        .append_entries_response => .{
            .append_entries_response = try decode_append_response(header, body),
        },
        .install_snapshot => .{
            .install_snapshot = try decode_snapshot_request(header, body, &scratch.nodes),
        },
        .install_snapshot_response => response: {
            if (body.len != snapshot_response_size) return error.WireLength;
            break :response .{ .install_snapshot_response = .{
                .header = header,
                .match_index = @fromBackingInt(get(body, 0)),
            } };
        },
        .timeout_now => request: {
            if (body.len != timeout_now_size) return error.WireLength;
            break :request .{ .timeout_now = .{
                .header = header,
                .last_log_index = @fromBackingInt(get(body, 0)),
            } };
        },
    };
}

fn decode_vote_request(header: types.Header, body: []const u8) DecodeError!types.VoteRequest {
    if (body.len != vote_request_size) return error.WireLength;
    return .{
        .header = header,
        .last_log_index = @fromBackingInt(get(body, 0)),
        .last_log_term = @fromBackingInt(get(body, 8)),
    };
}

fn decode_vote_response(header: types.Header, body: []const u8) DecodeError!types.VoteResponse {
    if (body.len != vote_response_size) return error.WireLength;
    if (body[0] > 1) return error.WireValue;
    return .{ .header = header, .granted = body[0] == 1 };
}

fn decode_append_request(
    header: types.Header,
    body: []const u8,
    entries: []Entry,
) DecodeError!types.AppendRequest {
    if (body.len < append_request_size) return error.WireLength;
    const prev = get(body, 0);
    const count = std.mem.readInt(u32, body[32..][0..4], .little);
    if (count > entries.len) return error.WireEntriesTooMany;
    // The last entry must have an index.
    if (prev > @as(u64, std.math.maxInt(u64)) - count) return error.WireValue;
    var rest = body[append_request_size..];
    for (entries[0..count], 1..) |*entry, offset| {
        if (rest.len < entry_header_size) return error.WireLength;
        const len = std.mem.readInt(u32, rest[9..13], .little);
        const kind = std.enums.fromInt(types.EntryKind, rest[8]) orelse return error.WireValue;
        const term = get(rest, 0);
        rest = rest[entry_header_size..];
        if (rest.len < len) return error.WireLength;
        entry.* = .{
            .index = @fromBackingInt(prev + offset),
            .term = @fromBackingInt(term),
            .kind = kind,
            .data = rest[0..len],
        };
        rest = rest[len..];
    }
    if (rest.len != 0) return error.WireLength;
    return .{
        .header = header,
        .prev_log_index = @fromBackingInt(prev),
        .prev_log_term = @fromBackingInt(get(body, 8)),
        .leader_commit = @fromBackingInt(get(body, 16)),
        .round = get(body, 24),
        .entries = entries[0..count],
    };
}

fn decode_append_response(header: types.Header, body: []const u8) DecodeError!types.AppendResponse {
    if (body.len != append_response_size) return error.WireLength;
    const index: types.Index = @fromBackingInt(get(body, 9));
    const term: types.Term = @fromBackingInt(get(body, 17));
    const outcome: types.AppendOutcome = switch (body[8]) {
        1 => if (term == .zero) .{ .accepted = index } else return error.WireValue,
        2 => .{ .rejected = .{ .index = index, .term = term } },
        else => return error.WireValue,
    };
    return .{ .header = header, .round = get(body, 0), .outcome = outcome };
}

fn decode_snapshot_request(
    header: types.Header,
    body: []const u8,
    nodes: *[nodes_max]NodeId,
) DecodeError!types.SnapshotRequest {
    if (body.len < snapshot_request_size) return error.WireLength;
    var lists: [3][]const NodeId = undefined;
    var used: usize = 0;
    var rest = body[snapshot_request_size..];
    for (&lists, body[16..19]) |*list, count| {
        if (count > nodes_max - used) return error.WireValue;
        if (rest.len < @as(usize, 8) * count) return error.WireLength;
        for (nodes[used..][0..count]) |*node| {
            node.* = @fromBackingInt(get(rest, 0));
            rest = rest[8..];
        }
        list.* = nodes[used..][0..count];
        used += count;
    }
    return .{
        .header = header,
        .snapshot = .{
            .index = @fromBackingInt(get(body, 0)),
            .term = @fromBackingInt(get(body, 8)),
            .data = rest,
        },
        .configuration = .{
            .voters = lists[0],
            .voters_outgoing = lists[1],
            .learners = lists[2],
        },
    };
}

/// Of everything in `frame` but the checksum itself.
fn checksum(frame: []const u8) u64 {
    assert(frame.len > header_size);
    var hasher = std.hash.XxHash64.init(0);
    hasher.update(frame[0..offset_checksum]);
    hasher.update(frame[offset_checksum + 8 ..]);
    return hasher.final();
}

fn put(bytes: []u8, at: usize, value: u64) void {
    std.mem.writeInt(u64, bytes[at..][0..8], value, .little);
}

fn get(bytes: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, bytes[at..][0..8], .little);
}

test {
    _ = @import("wire_test.zig");
}
