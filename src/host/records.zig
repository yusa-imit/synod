//! synod.host.records — Records in the entries of a log (ADR-012).
//!
//! What a leader appends in its term is one stream of bytes, each record behind its length (u32,
//! little-endian). The host cuts the stream into entries wherever it likes: many small records
//! share one, and a long record takes several. The first entry of a term begins a new stream. So
//! what is left of a record whose leader is gone is dropped, on every node at the same entry.
//!
//! Allocation: `init` only, one buffer that holds the longest record.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const types = @import("../types.zig");

const Term = types.Term;

/// Bytes before each record.
pub const length_size: u32 = 4;

/// Writes `record` behind its length into the beginning of `out`, and returns how much that is.
pub fn put(out: []u8, record: []const u8) usize {
    const size = length_size + record.len;
    assert(out.len >= size);
    std.mem.writeInt(u32, out[0..4], @intCast(record.len), .little);
    @memcpy(out[length_size..size], record);
    return size;
}

/// Puts the records together again.
pub const Records = struct {
    /// The beginning of a record that is not complete, its length included.
    partial: []u8,
    len: usize,
    /// The term that `partial` is of.
    term: Term,

    pub fn init(
        records: *Records,
        gpa: Allocator,
        record_bytes_max: u32,
    ) Allocator.Error!void {
        records.* = .{
            .partial = try gpa.alloc(u8, length_size + @as(usize, record_bytes_max)),
            .len = 0,
            .term = .zero,
        };
    }

    pub fn deinit(records: *Records, gpa: Allocator) void {
        gpa.free(records.partial);
        records.* = undefined;
    }

    /// Takes the next entry of the log, and gives every record that is complete now to
    /// `sink.record`. A record that is too long is `RecordTooLong`: this node has another
    /// `record_bytes_max` than the one that led.
    pub fn feed(records: *Records, term: Term, data: []const u8, sink: anytype) !void {
        if (records.term != term) {
            records.term = term;
            records.len = 0;
        }
        var rest = data;
        if (records.len > 0) {
            rest = try records.complete(rest) orelse return;
            try sink.record(records.partial[length_size..records.len]);
            records.len = 0;
        }
        while (rest.len >= length_size) {
            const size = try records.size_of(rest[0..length_size]);
            if (rest.len < size) break;
            try sink.record(rest[length_size..size]);
            rest = rest[size..];
        }
        @memcpy(records.partial[0..rest.len], rest);
        records.len = rest.len;
    }

    /// Moves what is missing of `partial` out of `data`. Returns the rest of `data`, or null if
    /// that was not enough.
    fn complete(records: *Records, data: []const u8) error{RecordTooLong}!?[]const u8 {
        var rest = data;
        if (records.len < length_size) {
            rest = records.take(rest, length_size);
            if (records.len < length_size) return null;
        }
        const size = try records.size_of(records.partial[0..length_size]);
        rest = records.take(rest, size);
        if (records.len < size) return null;
        assert(records.len == size);
        return rest;
    }

    fn take(records: *Records, data: []const u8, until: usize) []const u8 {
        const count = @min(until - records.len, data.len);
        @memcpy(records.partial[records.len..][0..count], data[0..count]);
        records.len += count;
        return data[count..];
    }

    fn size_of(records: *const Records, length: *const [4]u8) error{RecordTooLong}!usize {
        const size = @as(usize, length_size) + std.mem.readInt(u32, length, .little);
        if (size > records.partial.len) return error.RecordTooLong;
        return size;
    }
};

const testing = std.testing;

const Collected = struct {
    bytes: std.ArrayList(u8) = .empty,
    count: u32 = 0,

    fn record(collected: *Collected, bytes: []const u8) !void {
        collected.count += 1;
        try collected.bytes.appendSlice(testing.allocator, bytes);
        try collected.bytes.append(testing.allocator, '|');
    }
};

test "records: come out as they went in, wherever the stream was cut" {
    var prng = std.Random.DefaultPrng.init(0x4ec0);
    const random = prng.random();
    for (0..200) |_| {
        var records: Records = undefined;
        try records.init(testing.allocator, 40);
        defer records.deinit(testing.allocator);
        var stream: [1024]u8 = undefined;
        var stream_len: usize = 0;
        var want: Collected = .{};
        defer want.bytes.deinit(testing.allocator);
        for (0..random.uintLessThan(u32, 12)) |_| {
            var bytes: [40]u8 = undefined;
            random.bytes(&bytes);
            const record = bytes[0..random.uintAtMost(usize, bytes.len)];
            stream_len += put(stream[stream_len..], record);
            try want.record(record);
        }
        var found: Collected = .{};
        defer found.bytes.deinit(testing.allocator);
        var at: usize = 0;
        while (at < stream_len) {
            const len = @min(random.uintAtMost(usize, 30), stream_len - at);
            try records.feed(@fromBackingInt(3), stream[at..][0..len], &found);
            at += len;
        }
        try testing.expectEqual(want.count, found.count);
        try testing.expectEqualStrings(want.bytes.items, found.bytes.items);
        try testing.expectEqual(@as(usize, 0), records.len);
    }
}

test "records: a new term drops what the last one left unfinished" {
    var records: Records = undefined;
    try records.init(testing.allocator, 8);
    defer records.deinit(testing.allocator);
    var bytes: [32]u8 = undefined;
    const size = put(&bytes, "unfinish");
    var found: Collected = .{};
    defer found.bytes.deinit(testing.allocator);
    try records.feed(@fromBackingInt(1), bytes[0 .. size - 1], &found);
    // The entry with which a leader begins its term is empty.
    try records.feed(@fromBackingInt(2), "", &found);
    try testing.expectEqual(@as(usize, 0), records.len);
    try records.feed(@fromBackingInt(2), bytes[0..put(&bytes, "whole")], &found);
    try testing.expectEqualStrings("whole|", found.bytes.items);
    std.mem.writeInt(u32, bytes[0..4], 9, .little);
    const long = records.feed(@fromBackingInt(2), bytes[0..4], &found);
    try testing.expectError(error.RecordTooLong, long);
}
