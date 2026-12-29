//! A connection for clients that give up after a while: a server may have been stopped in the
//! middle of a reply.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Connection = struct {
    io: Io,
    gpa: Allocator,
    stream: Io.net.Stream,
    timeout: Io.Timeout,
    buffer: std.ArrayList(u8) = .empty,
    /// What is before it in `buffer` has been taken.
    start: usize = 0,

    /// To a server on this machine. Nobody waits longer than `timeout_ms` for a reply.
    pub fn open(gpa: Allocator, io: Io, port: u16, timeout_ms: u32) !Connection {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        return .{
            .io = io,
            .gpa = gpa,
            .stream = try address.connect(io, .{ .mode = .stream }),
            .timeout = .{
                .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake },
            },
        };
    }

    pub fn close(connection: *Connection) void {
        connection.stream.close(connection.io);
        connection.buffer.deinit(connection.gpa);
    }

    pub fn send(connection: *Connection, bytes: []const u8) !void {
        var writer = connection.stream.writer(connection.io, &.{});
        try writer.interface.writeAll(bytes);
    }

    /// When whoever begins to wait now gives up.
    pub fn deadline(connection: *const Connection) Io.Timeout {
        return connection.timeout.toDeadline(connection.io);
    }

    /// What has arrived and was not taken yet. It stays where it is until the next `more`.
    pub fn arrived(connection: *const Connection) []const u8 {
        return connection.buffer.items[connection.start..];
    }

    pub fn take(connection: *Connection, len: usize) void {
        std.debug.assert(len <= connection.arrived().len);
        connection.start += len;
    }

    /// Wait until more has arrived, or fail with `error.Timeout`.
    pub fn more(connection: *Connection, until: Io.Timeout) !void {
        const buffer = &connection.buffer;
        if (connection.start == buffer.items.len) {
            buffer.clearRetainingCapacity();
            connection.start = 0;
        }
        try buffer.ensureUnusedCapacity(connection.gpa, 64 * 1024);
        var data = [_][]u8{buffer.unusedCapacitySlice()};
        const operation: Io.Operation = .{
            .net_read = .{ .socket_handle = connection.stream.socket.handle, .data = &data },
        };
        const result = try connection.io.operateTimeout(operation, until);
        const len = (try result.net_read).data_len;
        if (len == 0) return error.Disconnected;
        buffer.items.len += len;
    }
};
