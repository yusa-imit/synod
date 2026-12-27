//! synod.host.records — Records in the entries of a log (ADR-012).
//!
//! What a leader appends in its term is one stream of bytes, each record behind its length (u32,
//! little-endian). The host cuts the stream into entries wherever it likes: many small records
//! share one, and a long record takes several. The first entry of a term begins a new stream. So
//! what is left of a record whose leader is gone is dropped, on every node at the same entry.
//!
//! Allocation: a record that spans entries is put together in a buffer that grows with it. Most do
//! not, and are given on from where they are.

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
    gpa: Allocator,
    record_bytes_max: u32,
    /// The beginning of a record that is not complete, its length included.
    partial: std.ArrayList(u8),
    /// The term that `partial` is of, and where the last complete record ends in its stream.
    term: Term,
    ended: u64,

    /// A buffer that has grown beyond this is not kept for the next record.
    const kept_max = 64 * 1024;

    pub fn init(gpa: Allocator, record_bytes_max: u32) Records {
        return .{
            .gpa = gpa,
            .record_bytes_max = record_bytes_max,
            .partial = .empty,
            .term = .zero,
            .ended = 0,
        };
    }

    pub fn deinit(records: *Records) void {
        records.partial.deinit(records.gpa);
        records.* = undefined;
    }

    /// How much of the stream has been fed.
    pub fn offset(records: *const Records) u64 {
        return records.ended + records.partial.items.len;
    }

    /// The stream of `term` goes on after its first `ended` bytes and `partial`.
    pub fn resume_at(
        records: *Records,
        term: Term,
        ended: u64,
        partial: []const u8,
    ) error{ OutOfMemory, RecordTooLong }!void {
        if (partial.len > length_size + @as(usize, records.record_bytes_max)) {
            return error.RecordTooLong;
        }
        records.partial.clearRetainingCapacity();
        try records.partial.appendSlice(records.gpa, partial);
        records.term = term;
        records.ended = ended;
    }

    /// Takes the next entry of the log, and gives every record that is complete now to
    /// `sink.record`, with the place in the stream where it ends. A record that is too long is
    /// `RecordTooLong`: this node has another `record_bytes_max` than the one that led.
    pub fn feed(records: *Records, term: Term, data: []const u8, sink: anytype) !void {
        if (records.term != term) try records.resume_at(term, 0, "");
        var rest = data;
        if (records.partial.items.len > 0) {
            rest = try records.complete(rest) orelse return;
            const whole = records.partial.items;
            records.ended += whole.len;
            try sink.record(whole[length_size..], records.ended);
            if (records.partial.capacity > kept_max) {
                records.partial.clearAndFree(records.gpa);
            } else records.partial.clearRetainingCapacity();
        }
        while (rest.len >= length_size) {
            const size = try records.size_of(rest[0..length_size]);
            if (rest.len < size) break;
            records.ended += size;
            try sink.record(rest[length_size..size], records.ended);
            rest = rest[size..];
        }
        assert(records.partial.items.len == 0);
        try records.partial.appendSlice(records.gpa, rest);
    }

    /// Moves what is missing of `partial` out of `data`. Returns the rest of `data`, or null if
    /// that was not enough.
    fn complete(records: *Records, data: []const u8) !?[]const u8 {
        var rest = data;
        if (records.partial.items.len < length_size) {
            rest = try records.take(rest, length_size);
            if (records.partial.items.len < length_size) return null;
        }
        const size = try records.size_of(records.partial.items[0..length_size]);
        try records.partial.ensureTotalCapacityPrecise(records.gpa, size);
        rest = try records.take(rest, size);
        if (records.partial.items.len < size) return null;
        assert(records.partial.items.len == size);
        return rest;
    }

    fn take(records: *Records, data: []const u8, until: usize) ![]const u8 {
        const count = @min(until - records.partial.items.len, data.len);
        try records.partial.appendSlice(records.gpa, data[0..count]);
        return data[count..];
    }

    fn size_of(records: *const Records, length: *const [4]u8) error{RecordTooLong}!usize {
        const len = std.mem.readInt(u32, length, .little);
        if (len > records.record_bytes_max) return error.RecordTooLong;
        return @as(usize, length_size) + len;
    }
};

const testing = std.testing;

const Collected = struct {
    bytes: std.ArrayList(u8) = .empty,
    count: u32 = 0,
    end: u64 = 0,

    fn record(collected: *Collected, bytes: []const u8, end: u64) !void {
        collected.count += 1;
        try testing.expectEqual(collected.end + length_size + bytes.len, end);
        collected.end = end;
        try collected.bytes.appendSlice(testing.allocator, bytes);
        try collected.bytes.append(testing.allocator, '|');
    }
};

test "records: come out as they went in, wherever the stream was cut" {
    var prng = std.Random.DefaultPrng.init(0x4ec0);
    const random = prng.random();
    for (0..200) |_| {
        var records: Records = .init(testing.allocator, 40);
        defer records.deinit();
        var stream: [1024]u8 = undefined;
        var stream_len: usize = 0;
        var want: Collected = .{};
        defer want.bytes.deinit(testing.allocator);
        for (0..random.uintLessThan(u32, 12)) |_| {
            var bytes: [40]u8 = undefined;
            random.bytes(&bytes);
            const record = bytes[0..random.uintAtMost(usize, bytes.len)];
            stream_len += put(stream[stream_len..], record);
            try want.record(record, stream_len);
        }
        var found: Collected = .{};
        defer found.bytes.deinit(testing.allocator);
        var at: usize = 0;
        while (at < stream_len) {
            const len = @min(random.uintAtMost(usize, 30), stream_len - at);
            try records.feed(@fromBackingInt(3), stream[at..][0..len], &found);
            at += len;
            try testing.expectEqual(at, records.offset());
        }
        try testing.expectEqual(want.count, found.count);
        try testing.expectEqualStrings(want.bytes.items, found.bytes.items);
        try testing.expectEqual(@as(usize, 0), records.partial.items.len);
    }
}

test "records: a new term drops what the last one left unfinished" {
    var records: Records = .init(testing.allocator, 8);
    defer records.deinit();
    var bytes: [32]u8 = undefined;
    const size = put(&bytes, "unfinish");
    var found: Collected = .{};
    defer found.bytes.deinit(testing.allocator);
    try records.feed(@fromBackingInt(1), bytes[0 .. size - 1], &found);
    // The entry with which a leader begins its term is empty.
    try records.feed(@fromBackingInt(2), "", &found);
    try testing.expectEqual(@as(usize, 0), records.partial.items.len);
    try records.feed(@fromBackingInt(2), bytes[0..put(&bytes, "whole")], &found);
    try testing.expectEqualStrings("whole|", found.bytes.items);
    std.mem.writeInt(u32, bytes[0..4], 9, .little);
    const long = records.feed(@fromBackingInt(2), bytes[0..4], &found);
    try testing.expectError(error.RecordTooLong, long);
}
