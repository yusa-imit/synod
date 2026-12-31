//! synod.tcp.file — A connection that carries one file to another node (ADR-013).
//!
//! A snapshot can take minutes, and the messages must not wait behind it. So it has a connection of
//! its own, which begins like the others with a hello and its answer. Then:
//!
//!     the sender    index, size and hash of the file, u64 each
//!     the receiver  a `Verdict`
//!     the sender    the bytes, if they are wanted
//!     the receiver  a `Verdict` again: `here` when all of them are on its disk
//!
//! TCP sees to it that a slow disk or network slows down the sender. A side that hears nothing from
//! the other for some time ends the connection.
//!
//! Allocation: none.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const net = Io.net;
const hello_module = @import("hello.zig");
const inbound_module = @import("inbound.zig");
const interfaces = @import("../interfaces.zig");
const link_module = @import("link.zig");
const socket = @import("socket.zig");
const types = @import("../types.zig");

const Address = @import("address.zig").Address;
const Guard = socket.Guard;
const NodeId = types.NodeId;
const Receiver = inbound_module.Receiver;
const SnapshotFile = interfaces.SnapshotFile;

const header_size = 24;
/// How long a sender waits until the other side has its file on the disk, while the messages to it
/// have their connection. If that takes longer, it learns the next time that the file is there.
const disk_ms: u32 = 60_000;

const Verdict = enum(u8) { wanted = 1, here = 2, refused = 3 };

pub const Sending = struct {
    settings: *const link_module.Settings,
    guard: *Guard,
    stream: net.Stream,
    /// The connection for the messages to `to`, whose pings tell whether it is still there.
    link: *link_module.Link,
    to: NodeId,

    /// Everything after the hello. Returns when the other side has the file.
    pub fn run(
        sending: *const Sending,
        io: Io,
        file: *const SnapshotFile,
        reader: *Io.Reader,
    ) interfaces.FileTransport.SendError!void {
        sending.exchange(io, file, reader) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            else => error.FileNotDelivered,
        };
    }

    fn exchange(
        sending: *const Sending,
        io: Io,
        file: *const SnapshotFile,
        reader: *Io.Reader,
    ) !void {
        var header: [header_size]u8 = undefined;
        std.mem.writeInt(u64, header[0..8], file.index, .little);
        std.mem.writeInt(u64, header[8..16], file.size, .little);
        std.mem.writeInt(u64, header[16..24], file.hash, .little);
        try sending.write(io, &header);
        switch (try sending.verdict(io)) {
            .wanted => {},
            .here => return,
            .refused => return error.FileNotDelivered,
        }
        const before = sending.link.status_of(io, sending.to) orelse return error.FileNotDelivered;
        var left = file.size;
        while (left > 0) {
            const some = try reader.peekGreedy(1);
            const piece = some[0..@intCast(@min(some.len, left))];
            try sending.write(io, piece);
            reader.toss(piece.len);
            left -= piece.len;
        }
        if (try sending.disk_wait(io, before.connected) != .here) return error.FileNotDelivered;
    }

    /// What the other side says once the file is on its disk. It says nothing before, so a node
    /// that is gone looks the same here as a slow one, and no other node gets a file meanwhile. So
    /// this ends with the connection for the messages, if that one was there before: `known`.
    fn disk_wait(sending: *const Sending, io: Io, known: bool) socket.Error!Verdict {
        const until_ms = socket.now_ms(io) + disk_ms;
        sending.guard.extend(io, until_ms);
        const period_ms = @max(1, sending.settings.ping_ms / 4);
        var connection: ?u64 = null;
        var byte: [1]u8 = undefined;
        while (socket.now_ms(io) < until_ms) {
            const status = sending.link.status_of(io, sending.to) orelse break;
            if (status.connected) {
                if (connection == null) connection = status.connections;
                if (connection.? != status.connections) break;
            } else if (known or connection != null) break;
            if (try socket.read_within(io, sending.stream, &byte, period_ms)) |_| {
                return verdict_of(byte[0]);
            }
        }
        return error.ConnectionLost;
    }

    fn write(sending: *const Sending, io: Io, bytes: []const u8) socket.Error!void {
        const patience_ms = sending.settings.silence_ms;
        sending.guard.extend(io, socket.now_ms(io) + patience_ms);
        try socket.write_all(io, sending.stream, bytes, sending.guard, patience_ms);
    }

    fn verdict(sending: *const Sending, io: Io) socket.Error!Verdict {
        var byte: [1]u8 = undefined;
        try socket.read_all(io, sending.stream, &byte);
        return verdict_of(byte[0]);
    }
};

fn verdict_of(byte: u8) error{ConnectionLost}!Verdict {
    return std.enums.fromInt(Verdict, byte) orelse error.ConnectionLost;
}

/// The other side, after the hello was accepted. `buffer` is only for this.
pub fn receive(
    io: Io,
    stream: net.Stream,
    guard: *Guard,
    silence_ms: u32,
    receiver: Receiver,
    buffer: []u8,
) socket.Error!void {
    var header: [header_size]u8 = undefined;
    try socket.read_all(io, stream, &header);
    const file: SnapshotFile = .{
        .index = std.mem.readInt(u64, header[0..8], .little),
        .size = std.mem.readInt(u64, header[8..16], .little),
        .hash = std.mem.readInt(u64, header[16..24], .little),
    };
    const vtable = receiver.vtable;
    const known = vtable.file_wanted != null and vtable.file_receive != null;
    const first: Verdict = if (!known)
        .refused
    else if (vtable.file_wanted.?(receiver.ptr, &file)) .wanted else .here;
    try say(io, stream, guard, silence_ms, first);
    if (first != .wanted) return;

    var incoming: Incoming = .init(io, stream, guard, silence_ms, file.size, buffer);
    // Nothing comes, and nobody has to be heard, while the last of it goes to the disk.
    if (file.size == 0) guard.extend(io, std.math.maxInt(u64));
    const result = vtable.file_receive.?(receiver.ptr, io, &file, &incoming.reader);
    if (incoming.failure) |failure| return failure;
    const last: Verdict = if (result) |_| .here else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.FileRefused => .refused,
    };
    try say(io, stream, guard, silence_ms, last);
}

fn say(
    io: Io,
    stream: net.Stream,
    guard: *Guard,
    silence_ms: u32,
    verdict: Verdict,
) socket.Error!void {
    guard.extend(io, socket.now_ms(io) + silence_ms);
    try socket.write_all(io, stream, &.{@backingInt(verdict)}, guard, silence_ms);
}

/// Reads the bytes of a file, and no more.
const Incoming = struct {
    io: Io,
    socket_stream: net.Stream,
    guard: *Guard,
    silence_ms: u32,
    left: u64,
    failure: ?socket.Error,
    reader: Io.Reader,

    fn init(
        io: Io,
        stream: net.Stream,
        guard: *Guard,
        silence_ms: u32,
        size: u64,
        buffer: []u8,
    ) Incoming {
        return .{
            .io = io,
            .socket_stream = stream,
            .guard = guard,
            .silence_ms = silence_ms,
            .left = size,
            .failure = null,
            .reader = .{
                .vtable = &.{ .stream = read },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn read(
        reader: *Io.Reader,
        writer: *Io.Writer,
        limit: Io.Limit,
    ) Io.Reader.StreamError!usize {
        const incoming: *Incoming = @alignCast(@fieldParentPtr("reader", reader));
        if (incoming.left == 0) return error.EndOfStream;
        const room = limit.slice(try writer.writableSliceGreedy(1));
        const out = room[0..@intCast(@min(room.len, incoming.left))];
        const io = incoming.io;
        const count = socket.read_some(io, incoming.socket_stream, out) catch |err| {
            incoming.failure = err;
            return error.ReadFailed;
        };
        writer.advance(count);
        incoming.left -= count;
        const until_ms = socket.now_ms(io) + incoming.silence_ms;
        incoming.guard.extend(io, if (incoming.left == 0) std.math.maxInt(u64) else until_ms);
        return count;
    }
};
