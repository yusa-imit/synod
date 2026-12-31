//! synod.tcp.socket — What both ends of a connection do with a socket.
//!
//! A read or a write blocks its task, and std.Io has no limit on how long. `Guard` is the limit: a
//! task that watches all of them shuts the socket down when its time is up, which ends whatever
//! read or write is waiting on it. The task that owns the connection moves the time on whenever the
//! other side has shown that it is there.
//!
//! Allocation: none.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const net = Io.net;
const posix = std.posix;

pub const Error = error{ConnectionLost} || Io.Cancelable;

/// Longest write that has to be done before the time of its `Guard` is up. One that is done moves
/// the time on. It may still be in a buffer of this machine, but that holds a few of them at most.
pub const write_bytes_max: u32 = 1024 * 1024;

/// A clock that never goes back, in milliseconds.
pub fn now_ms(io: Io) u64 {
    const nanoseconds = Io.Clock.awake.now(io).nanoseconds;
    assert(nanoseconds >= 0);
    return @intCast(@divFloor(nanoseconds, 1_000_000));
}

pub fn timeout_of(ms: u64) Io.Timeout {
    return .{ .duration = .{
        .raw = Io.Duration.fromMilliseconds(@intCast(ms)),
        .clock = .awake,
    } };
}

/// Until `now_ms` has reached `ms`.
pub fn deadline_of(ms: u64) Io.Timeout {
    return .{ .deadline = .{
        .raw = .fromNanoseconds(@as(i96, ms) * 1_000_000),
        .clock = .awake,
    } };
}

pub const Guard = struct {
    mutex: Io.Mutex = .init,
    /// The open socket of the task that owns this, or null.
    stream: ?net.Stream = null,
    deadline_ms: u64 = std.math.maxInt(u64),

    /// From here on `stream` is shut down once `deadline_ms` has passed.
    pub fn arm(guard: *Guard, io: Io, stream: net.Stream, deadline_ms: u64) void {
        guard.mutex.lockUncancelable(io);
        defer guard.mutex.unlock(io);
        assert(guard.stream == null);
        guard.stream = stream;
        guard.deadline_ms = deadline_ms;
    }

    /// Before the owner closes the socket: its number may belong to another one right after.
    pub fn disarm(guard: *Guard, io: Io) void {
        guard.mutex.lockUncancelable(io);
        defer guard.mutex.unlock(io);
        assert(guard.stream != null);
        guard.stream = null;
        guard.deadline_ms = std.math.maxInt(u64);
    }

    /// Gives the other side until `deadline_ms`.
    pub fn extend(guard: *Guard, io: Io, deadline_ms: u64) void {
        guard.mutex.lockUncancelable(io);
        defer guard.mutex.unlock(io);
        assert(guard.stream != null);
        // Once shut it stays so.
        if (guard.deadline_ms != 0) guard.deadline_ms = deadline_ms;
    }

    /// Ends the connection, if there is one, whoever waits on it.
    pub fn shut(guard: *Guard, io: Io) void {
        guard.mutex.lockUncancelable(io);
        defer guard.mutex.unlock(io);
        guard.shut_locked(io);
    }

    pub fn shut_if_late(guard: *Guard, io: Io, time_ms: u64) void {
        guard.mutex.lockUncancelable(io);
        defer guard.mutex.unlock(io);
        if (guard.deadline_ms <= time_ms) guard.shut_locked(io);
    }

    fn shut_locked(guard: *Guard, io: Io) void {
        const stream = guard.stream orelse return;
        if (guard.deadline_ms == 0) return;
        guard.deadline_ms = 0;
        // Fails if the connection has ended already. Not to be cancelled: the owner waits for it.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        stream.shutdown(io, .both) catch {};
    }
};

/// Small messages go out at once, and do not wait until the last one has been acknowledged.
pub fn set_nodelay(stream: net.Stream) void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    const on = std.mem.toBytes(@as(c_int, 1));
    // Without it messages are slow and nothing else. The function of `std.posix` would end the
    // program on macOS, which says `INVAL` when the other side has closed the connection already.
    const level = posix.IPPROTO.TCP;
    _ = posix.system.setsockopt(stream.socket.handle, level, posix.TCP.NODELAY, &on, on.len);
}

/// Reads at least one byte.
pub fn read_some(io: Io, stream: net.Stream, out: []u8) Error!usize {
    assert(out.len > 0);
    var parts = [_][]u8{out};
    const result = try io.operate(.{ .net_read = .{
        .socket_handle = stream.socket.handle,
        .data = &parts,
    } });
    return read_result(result);
}

/// Reads what has come already. Null if that is nothing.
pub fn read_ready(io: Io, stream: net.Stream, out: []u8) Error!?usize {
    return read_within(io, stream, out, 0);
}

/// Reads at least one byte, or nothing if none comes within `patience_ms`: then null.
pub fn read_within(io: Io, stream: net.Stream, out: []u8, patience_ms: u32) Error!?usize {
    assert(out.len > 0);
    var parts = [_][]u8{out};
    const operation: Io.Operation = .{ .net_read = .{
        .socket_handle = stream.socket.handle,
        .data = &parts,
    } };
    const result = io.operateTimeout(operation, timeout_of(patience_ms)) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Timeout => return null,
        error.ConcurrencyUnavailable => return error.ConnectionLost,
    };
    return try read_result(result);
}

fn read_result(result: Io.Operation.Result) error{ConnectionLost}!usize {
    const found = result.net_read catch return error.ConnectionLost;
    if (found.data_len == 0) return error.ConnectionLost;
    return found.data_len;
}

pub fn read_all(io: Io, stream: net.Stream, out: []u8) Error!void {
    var rest = out;
    while (rest.len > 0) rest = rest[try read_some(io, stream, rest)..];
}

/// Writes all of `bytes`, and gives the other side `patience_ms` for each `write_bytes_max` of it.
pub fn write_all(
    io: Io,
    stream: net.Stream,
    bytes: []const u8,
    guard: *Guard,
    patience_ms: u32,
) Error!void {
    var rest = bytes;
    while (rest.len > 0) {
        const piece = rest[0..@min(rest.len, write_bytes_max)];
        const result = try io.operate(.{ .net_write = .{
            .socket_handle = stream.socket.handle,
            .header = &.{},
            .data = &.{piece},
            .splat = 1,
        } });
        const written = result.net_write catch return error.ConnectionLost;
        rest = rest[written..];
        if (written == write_bytes_max) guard.extend(io, now_ms(io) + patience_ms);
    }
}

test "socket: a connection that has ended before its options are set" {
    const io = std.testing.io;
    const address: net.IpAddress = try .parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const client = try server.socket.address.connect(io, .{ .mode = .stream });
    const stream = try server.accept(io);
    defer stream.close(io);
    client.close(io);
    try stream.shutdown(io, .both);
    set_nodelay(stream);
}
