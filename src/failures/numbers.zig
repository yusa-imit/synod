//! Numbers that clients are told, each of which must be told once.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Numbers = struct {
    io: Io,
    gpa: Allocator,
    mutex: Io.Mutex = .init,
    set: std.AutoHashMapUnmanaged(i64, void) = .empty,
    /// The highest number that anyone has seen.
    max: i64 = 0,
    /// How often nobody could say what became of a request.
    unknown_count: u64 = 0,

    pub fn init(io: Io, gpa: Allocator) Numbers {
        return .{ .io = io, .gpa = gpa };
    }

    pub fn deinit(numbers: *Numbers) void {
        numbers.set.deinit(numbers.gpa);
    }

    /// A client was told `number`, and no other client may be told the same.
    pub fn give(numbers: *Numbers, number: i64) !void {
        try numbers.mutex.lock(numbers.io);
        defer numbers.mutex.unlock(numbers.io);
        const entry = try numbers.set.getOrPut(numbers.gpa, number);
        if (entry.found_existing) return error.GivenTwice;
        numbers.max = @max(numbers.max, number);
    }

    /// A client has read `number`, so it is there from now on.
    pub fn see(numbers: *Numbers, number: i64) !void {
        try numbers.mutex.lock(numbers.io);
        defer numbers.mutex.unlock(numbers.io);
        numbers.max = @max(numbers.max, number);
    }

    pub fn highest(numbers: *Numbers) !i64 {
        try numbers.mutex.lock(numbers.io);
        defer numbers.mutex.unlock(numbers.io);
        return numbers.max;
    }

    pub fn unknown_note(numbers: *Numbers) !void {
        try numbers.mutex.lock(numbers.io);
        defer numbers.mutex.unlock(numbers.io);
        numbers.unknown_count += 1;
    }

    /// Whatever went into something, as told by `in`, is in `left` now or has come out once, as
    /// told by `out`. Only as many may be missing or too many as nobody could tell about.
    pub fn moved_check(left: []const i64, in: *const Numbers, out: *const Numbers) !void {
        var lost_count: u64 = in.set.count();
        var strange_count: u64 = 0;
        for (left) |number| {
            if (out.set.contains(number)) return error.OutAndStillThere;
            if (in.set.contains(number)) lost_count -= 1 else strange_count += 1;
        }
        var numbers = out.set.keyIterator();
        while (numbers.next()) |number| {
            if (in.set.contains(number.*)) lost_count -= 1 else strange_count += 1;
        }
        if (strange_count > in.unknown_count) return error.NobodyPutItIn;
        if (lost_count > out.unknown_count) return error.Lost;
    }
};

const testing = std.testing;

test "a number is given once, and the highest one is known" {
    var numbers: Numbers = .init(testing.io, testing.allocator);
    defer numbers.deinit();
    try numbers.give(1);
    try numbers.give(3);
    try testing.expectError(error.GivenTwice, numbers.give(1));
    try testing.expectEqual(3, try numbers.highest());
    try numbers.see(5);
    try numbers.see(2);
    try testing.expectEqual(5, try numbers.highest());
    // Whoever has only read it was not given it
    try numbers.give(5);
}

test "what went in is still there or has come out" {
    var in: Numbers = .init(testing.io, testing.allocator);
    defer in.deinit();
    var out: Numbers = .init(testing.io, testing.allocator);
    defer out.deinit();
    for (1..5) |number| try in.give(@intCast(number));
    try out.give(2);
    try Numbers.moved_check(&.{ 1, 3, 4 }, &in, &out);
    const both = Numbers.moved_check(&.{ 1, 2, 3, 4 }, &in, &out);
    try testing.expectError(error.OutAndStillThere, both);
    try testing.expectError(error.Lost, Numbers.moved_check(&.{ 1, 3 }, &in, &out));
    const strange = Numbers.moved_check(&.{ 1, 3, 4, 9 }, &in, &out);
    try testing.expectError(error.NobodyPutItIn, strange);
    // One client does not know whether it has put something in, and one whether it got something
    try in.unknown_note();
    try Numbers.moved_check(&.{ 1, 3, 4, 9 }, &in, &out);
    try out.unknown_note();
    try Numbers.moved_check(&.{ 1, 3 }, &in, &out);
    try testing.expectError(error.Lost, Numbers.moved_check(&.{1}, &in, &out));
}
