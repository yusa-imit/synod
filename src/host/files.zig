//! synod.host.files — The files that snapshots are in (ADR-013).
//!
//! A snapshot of a database is too long for memory and for a message, so it is a file here, and
//! what the log and the messages carry is its `Name`. The name says how long the file is and what
//! its bytes hash to, so a file that has the name is the file that is meant, whichever node wrote
//! it. A file is written under a name of its own and gets the real one when all of it is on the
//! disk. One that has it is whole and never changes.
//!
//! Allocation: none. Each open file has its buffer in the struct that it is written or read with.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const interfaces = @import("../interfaces.zig");

const XxHash64 = std.hash.XxHash64;

pub const Name = interfaces.SnapshotFile;

const prefix = "snapshot-";
const path_len = prefix.len + 16 + 1 + 16;
pub const buffer_len = 64 * 1024;
/// A file goes to the disk so many bytes at a time. If all of a long one went at its end, the disk
/// would be busy for seconds, and the log would wait behind it.
const sync_bytes = 4 * 1024 * 1024;

/// Bytes of a name in a snapshot of the log.
pub const name_size: u32 = 40;
const name_magic = "synodsnp";
const name_version: u32 = 1;

pub fn name_encode(name: *const Name) [name_size]u8 {
    var bytes: [name_size]u8 = @splat(0);
    @memcpy(bytes[0..8], name_magic);
    std.mem.writeInt(u32, bytes[8..12], name_version, .little);
    std.mem.writeInt(u64, bytes[16..24], name.index, .little);
    std.mem.writeInt(u64, bytes[24..32], name.size, .little);
    std.mem.writeInt(u64, bytes[32..40], name.hash, .little);
    return bytes;
}

/// Null if `bytes` are no name.
pub fn name_decode(bytes: []const u8) ?Name {
    if (bytes.len != name_size) return null;
    if (!std.mem.eql(u8, bytes[0..8], name_magic)) return null;
    if (std.mem.readInt(u32, bytes[8..12], .little) != name_version) return null;
    return .{
        .index = std.mem.readInt(u64, bytes[16..24], .little),
        .size = std.mem.readInt(u64, bytes[24..32], .little),
        .hash = std.mem.readInt(u64, bytes[32..40], .little),
    };
}

/// Who writes a file. Each writes one at a time.
pub const Origin = enum { own, gathered, received };

pub const Files = struct {
    io: Io,
    /// The program has made it, for this and nothing else. It stays open as long as the host.
    dir: Io.Dir,
    /// Without it a power cut can take a snapshot that the log relies on.
    sync: bool,

    pub const Error = error{SnapshotFileFailed} || Io.Cancelable;

    /// Begins a file. `writing` must stay where it is until `commit` or `discard`.
    pub fn create(files: *const Files, origin: Origin, writing: *Writing) Error!void {
        const file = files.dir.createFile(files.io, temporary(origin), .{}) catch |err|
            return failure(err);
        writing.files = files;
        writing.origin = origin;
        writing.file = file;
        writing.file_writer = file.writer(files.io, &writing.file_buffer);
        writing.paced = .{ .vtable = &.{ .drain = Writing.drain }, .buffer = &.{} };
        writing.unsynced = 0;
        writing.hashed = writing.paced.hashed(XxHash64.init(0), &writing.buffer);
    }

    /// Whether the file is here, all of it.
    pub fn has(files: *const Files, name: *const Name) bool {
        const path = path_of(name);
        const stat = files.dir.statFile(files.io, &path, .{}) catch return false;
        return stat.size == name.size;
    }

    /// Opens a file to read. `reading` must stay where it is until `close`.
    pub fn open(files: *const Files, name: *const Name, reading: *Reading) Error!void {
        const path = path_of(name);
        const file = files.dir.openFile(files.io, &path, .{}) catch |err| return failure(err);
        reading.files = files;
        reading.name = name.*;
        reading.file = file;
        reading.file_reader = file.reader(files.io, &reading.file_buffer);
        reading.hashed = reading.file_reader.interface.hashed(XxHash64.init(0), &reading.buffer);
    }

    /// Deletes all snapshots but those of `names`. One that cannot be deleted now is deleted the
    /// next time, for instance because it is being sent and the system has a lock on it.
    pub fn keep(files: *const Files, names: []const ?Name) void {
        var iterator = files.dir.iterate();
        while (iterator.next(files.io) catch null) |entry| {
            if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
            for (names) |name| {
                const path = path_of(&(name orelse continue));
                if (std.mem.eql(u8, entry.name, &path)) break;
            } else files.dir.deleteFile(files.io, entry.name) catch {};
        }
    }

    fn sync_dir(files: *const Files) Error!void {
        if (!files.sync or builtin.os.tag == .windows) return;
        const dir: Io.File = .{ .handle = files.dir.handle, .flags = .{ .nonblocking = false } };
        dir.sync(files.io) catch |err| return failure(err);
    }

    fn sync_file(files: *const Files, file: Io.File) Error!void {
        if (!files.sync) return;
        if (comptime builtin.os.tag.isDarwin()) {
            // `fsync` leaves it in the cache of the disk there.
            const result = std.c.fcntl(file.handle, std.c.F.FULLFSYNC, @as(c_int, 0));
            if (std.posix.errno(result) == .SUCCESS) return;
        }
        file.sync(files.io) catch |err| return failure(err);
    }
};

fn failure(err: anyerror) Files.Error {
    return if (err == error.Canceled) error.Canceled else error.SnapshotFileFailed;
}

fn temporary(origin: Origin) []const u8 {
    return switch (origin) {
        .own => "own.tmp",
        .gathered => "gathered.tmp",
        .received => "received.tmp",
    };
}

fn path_of(name: *const Name) [path_len]u8 {
    var path: [path_len]u8 = undefined;
    const text = std.fmt.bufPrint(&path, prefix ++ "{x:0>16}-{x:0>16}", .{
        name.index, name.hash,
    }) catch unreachable; // proof: `path_len` is its length.
    assert(text.len == path_len);
    return path;
}

pub const Writing = struct {
    files: *const Files,
    origin: Origin,
    file: Io.File,
    file_writer: Io.File.Writer,
    /// Between the two others.
    paced: Io.Writer,
    unsynced: usize,
    hashed: Io.Writer.Hashed(XxHash64),
    file_buffer: [buffer_len]u8,
    buffer: [buffer_len]u8,

    /// What is written here goes into the file.
    pub fn interface(writing: *Writing) *Io.Writer {
        return &writing.hashed.writer;
    }

    /// Passes on what is written, and syncs it now and then.
    fn drain(
        paced: *Io.Writer,
        data: []const []const u8,
        splat: usize,
    ) Io.Writer.Error!usize {
        const writing: *Writing = @alignCast(@fieldParentPtr("paced", paced));
        const out = &writing.file_writer.interface;
        const count = try out.writeSplat(data, splat);
        writing.unsynced += count;
        if (writing.unsynced >= sync_bytes) {
            try out.flush();
            writing.files.sync_file(writing.file) catch return error.WriteFailed;
            writing.unsynced = 0;
        }
        return count;
    }

    /// Puts the file on the disk under its name. It must not be used afterwards, after an error
    /// neither.
    pub fn commit(writing: *Writing, index: u64) Files.Error!Name {
        const files = writing.files;
        const name = writing.finish(index) catch |err| {
            writing.discard();
            return err;
        };
        writing.file.close(files.io);
        const path = path_of(&name);
        files.dir.rename(temporary(writing.origin), files.dir, &path, files.io) catch |err|
            return failure(err);
        try files.sync_dir();
        return name;
    }

    fn finish(writing: *Writing, index: u64) Files.Error!Name {
        writing.hashed.writer.flush() catch |err|
            return failure(writing.file_writer.err orelse err);
        writing.file_writer.interface.flush() catch |err|
            return failure(writing.file_writer.err orelse err);
        try writing.files.sync_file(writing.file);
        const size = writing.file.length(writing.files.io) catch |err| return failure(err);
        return .{ .index = index, .size = size, .hash = writing.hashed.hasher.final() };
    }

    pub fn discard(writing: *Writing) void {
        writing.file.close(writing.files.io);
        writing.files.dir.deleteFile(writing.files.io, temporary(writing.origin)) catch {};
    }
};

pub const Reading = struct {
    files: *const Files,
    name: Name,
    file: Io.File,
    file_reader: Io.File.Reader,
    hashed: Io.Reader.Hashed(XxHash64),
    file_buffer: [buffer_len]u8,
    buffer: [buffer_len]u8,

    pub fn interface(reading: *Reading) *Io.Reader {
        return &reading.hashed.reader;
    }

    /// Reads what is left, and says whether all of it was what the name says.
    pub fn verify(reading: *Reading) bool {
        _ = reading.hashed.reader.discardRemaining() catch return false;
        return reading.hashed.hasher.final() == reading.name.hash;
    }

    pub fn close(reading: *Reading) void {
        reading.file.close(reading.files.io);
    }
};

const testing = std.testing;

test "files: a file comes back as it was written, and only under its name" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const files: Files = .{ .io = io, .dir = tmp.dir, .sync = true };
    const writing = try testing.allocator.create(Writing);
    defer testing.allocator.destroy(writing);
    const reading = try testing.allocator.create(Reading);
    defer testing.allocator.destroy(reading);
    const text = try testing.allocator.alloc(u8, 3 * buffer_len + 17);
    defer testing.allocator.free(text);
    var prng = std.Random.DefaultPrng.init(3);
    prng.random().bytes(text);

    var names: [3]Name = undefined;
    for (&names, [_]usize{ 0, 5, text.len }, 1..) |*name, len, index| {
        try files.create(.own, writing);
        try writing.interface().writeAll(text[0 .. len / 2]);
        try writing.interface().writeAll(text[len / 2 .. len]);
        name.* = try writing.commit(index);
        try testing.expectEqual(len, name.size);
        try testing.expectEqual(XxHash64.hash(0, text[0..len]), name.hash);
        try testing.expect(files.has(name));
        try testing.expectEqualDeep(@as(?Name, name.*), name_decode(&name_encode(name)));

        try files.open(name, reading);
        defer reading.close();
        const back = try reading.interface().allocRemaining(testing.allocator, .unlimited);
        defer testing.allocator.free(back);
        try testing.expectEqualSlices(u8, text[0..len], back);
        try testing.expect(reading.verify());
    }
    try files.create(.received, writing);
    try writing.interface().writeAll("begun");
    writing.discard();

    files.keep(&.{ null, names[1] });
    try testing.expect(!files.has(&names[0]));
    try testing.expect(files.has(&names[1]));
    try testing.expect(!files.has(&names[2]));
    try testing.expectError(error.SnapshotFileFailed, files.open(&names[0], reading));

    // Damaged on the disk since.
    try tmp.dir.writeFile(io, .{ .sub_path = &path_of(&names[1]), .data = "other" });
    try files.open(&names[1], reading);
    defer reading.close();
    try testing.expect(!reading.verify());
}

test "files: only a name is taken for one" {
    const name: Name = .{ .index = 1, .size = 2, .hash = 3 };
    const bytes = name_encode(&name);
    try testing.expectEqual(null, name_decode(""));
    try testing.expectEqual(null, name_decode(bytes[0 .. name_size - 1]));
    for (0..12) |at| {
        var other = bytes;
        other[at] ^= 1;
        try testing.expectEqual(null, name_decode(&other));
    }
}
