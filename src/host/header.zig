//! synod.host.header — What the file of a snapshot begins with (ADR-013, ADR-014).
//!
//! It says what the host has to know to go on from there: where the records are cut, and what of
//! them the state has that comes after it. An application that keeps its state on a disk itself
//! has no state in the file, unless it is for another node.
//!
//! Allocation: none.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../types.zig");

const Io = std.Io;
const Term = types.Term;

/// Where a record ends: in the stream of its term, after so many bytes. Among the records that a
/// majority has, one with a greater position comes later in the log.
pub const Position = struct {
    term: Term,
    end: u64,

    /// Before every record.
    pub const zero: Position = .{ .term = .zero, .end = 0 };

    pub fn order(a: Position, b: Position) std.math.Order {
        const terms = a.term.order(b.term);
        return if (terms == .eq) std.math.order(a.end, b.end) else terms;
    }
};

pub const Header = struct {
    /// Of the last entry that the snapshot stands for, and its term.
    index: u64,
    term: Term,
    /// Where the last complete record ends in the stream of `term`.
    ended: u64,
    /// So many bytes of a record that is not complete come after the header.
    partial_len: u64,
    /// The last record in the entries up to `index`.
    last: Position,
    /// The last record that is in the state. There may be some after `last` in it.
    has: Position,
    /// Whether the state comes after that. If not, the application of the node that has made the
    /// file has it on its own disk.
    is_whole: bool,

    pub const size = 80;
    const magic = "synodstb";
    const has_at = 56;

    pub fn encode(header: *const Header) [size]u8 {
        var bytes: [size]u8 = undefined;
        @memcpy(bytes[0..magic.len], magic);
        const numbers = [_]u64{
            header.index,
            @backingInt(header.term),
            header.ended,
            header.partial_len,
            @backingInt(header.last.term),
            header.last.end,
            @backingInt(header.has.term),
            header.has.end,
            @intFromBool(header.is_whole),
        };
        comptime assert(magic.len + @sizeOf(@TypeOf(numbers)) == size);
        for (numbers, 0..) |number, at| {
            std.mem.writeInt(u64, bytes[magic.len + 8 * at ..][0..8], number, .little);
        }
        return bytes;
    }

    pub const ReadError = Io.Reader.Error || error{HeaderInvalid};

    pub fn read(reader: *Io.Reader) ReadError!Header {
        if (!std.mem.eql(u8, try reader.takeArray(magic.len), magic)) return error.HeaderInvalid;
        var numbers: [9]u64 = undefined;
        for (&numbers) |*number| number.* = try reader.takeInt(u64, .little);
        if (numbers[8] > 1) return error.HeaderInvalid;
        const header: Header = .{
            .index = numbers[0],
            .term = @fromBackingInt(numbers[1]),
            .ended = numbers[2],
            .partial_len = numbers[3],
            .last = .{ .term = @fromBackingInt(numbers[4]), .end = numbers[5] },
            .has = .{ .term = @fromBackingInt(numbers[6]), .end = numbers[7] },
            .is_whole = numbers[8] == 1,
        };
        if (header.last.order(header.has) == .gt) return error.HeaderInvalid;
        return header;
    }

    /// Changes in the bytes of a header what the state has.
    pub fn has_set(bytes: *[size]u8, has: Position) void {
        assert(std.mem.eql(u8, bytes[0..magic.len], magic));
        std.mem.writeInt(u64, bytes[has_at..][0..8], @backingInt(has.term), .little);
        std.mem.writeInt(u64, bytes[has_at + 8 ..][0..8], has.end, .little);
    }
};

const testing = std.testing;

fn position_of(term: u64, end: u64) Position {
    return .{ .term = @fromBackingInt(term), .end = end };
}

test "header: comes back as it was written, and nothing else is taken for one" {
    var header: Header = .{
        .index = 1,
        .term = @fromBackingInt(2),
        .ended = 3,
        .partial_len = 4,
        .last = position_of(5, 6),
        .has = position_of(5, 6),
        .is_whole = false,
    };
    var bytes = header.encode();
    var reader = Io.Reader.fixed(&bytes);
    try testing.expectEqualDeep(header, try Header.read(&reader));

    header.has = position_of(7, 8);
    Header.has_set(&bytes, header.has);
    reader = .fixed(&bytes);
    try testing.expectEqualDeep(header, try Header.read(&reader));

    for ([_]usize{ 0, 7, Header.size - 8, Header.size - 1 }) |at| {
        var other = bytes;
        other[at] ^= 2;
        reader = .fixed(&other);
        try testing.expectError(error.HeaderInvalid, Header.read(&reader));
    }
    // The state would have less than the log up to there.
    Header.has_set(&bytes, position_of(5, 5));
    reader = .fixed(&bytes);
    try testing.expectError(error.HeaderInvalid, Header.read(&reader));
    reader = .fixed(bytes[0 .. Header.size - 1]);
    try testing.expectError(error.EndOfStream, Header.read(&reader));
}

test "header: positions are in the order of the log" {
    const positions = [_]Position{ .zero, position_of(1, 0), position_of(1, 9), position_of(2, 1) };
    for (positions, 0..) |a, at| for (positions, 0..) |b, other| {
        try testing.expectEqual(std.math.order(at, other), a.order(b));
    };
}
