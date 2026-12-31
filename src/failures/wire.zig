//! The network between two servers, which can be slow or gone in one direction or in both.

const std = @import("std");
const posix = std.posix;
const Io = std.Io;

/// The way from one server to another. What goes through a wire that is cut waits in it.
pub const Wire = struct {
    io: Io,
    listener: Io.net.Server,
    to_port: u16,
    is_cut: std.atomic.Value(bool) = .init(false),
    /// How long everything takes to get there.
    delay_ms: std.atomic.Value(u32) = .init(0),
    /// The one for what the other server answers.
    back: *Wire,
    connections: Io.Group = .init,

    pub fn init(io: Io, to_port: u16, back: *Wire) !Wire {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        return .{
            .io = io,
            .listener = try address.listen(io, .{}),
            .to_port = to_port,
            .back = back,
        };
    }

    /// Where the first server finds the second one.
    pub fn port(wire: *const Wire) u16 {
        return wire.listener.socket.address.getPort();
    }

    /// Carries everything until it is canceled.
    pub fn carry(wire: *Wire) Io.Cancelable!void {
        defer wire.listener.deinit(wire.io);
        defer wire.connections.cancel(wire.io);
        while (true) {
            const from = wire.listener.accept(wire.io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            wire.connections.concurrent(wire.io, connect, .{ wire, from }) catch
                from.close(wire.io);
        }
    }

    fn connect(wire: *Wire, from: Io.net.Stream) Io.Cancelable!void {
        defer from.close(wire.io);
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(wire.to_port) };
        const to = address.connect(wire.io, .{ .mode = .stream }) catch return;
        defer to.close(wire.io);
        for ([_]Io.net.Stream{ from, to }) |stream| pass_at_once(stream);
        var answers = wire.io.concurrent(pump, .{ wire.back, to, from }) catch return;
        defer answers.cancel(wire.io);
        wire.pump(from, to);
        // Nothing comes from the other side any more either
        to.shutdown(wire.io, .both) catch {};
    }

    /// A second message would wait until the first one has been acknowledged, which takes 40 ms.
    fn pass_at_once(stream: Io.net.Stream) void {
        const on = std.mem.toBytes(@as(c_int, 1));
        const level = posix.IPPROTO.TCP;
        _ = posix.system.setsockopt(stream.socket.handle, level, posix.TCP.NODELAY, &on, on.len);
    }

    fn pump(wire: *Wire, from: Io.net.Stream, to: Io.net.Stream) void {
        wire.pump_all(from, to) catch {};
        from.shutdown(wire.io, .both) catch {};
        to.shutdown(wire.io, .both) catch {};
    }

    fn pump_all(wire: *Wire, from: Io.net.Stream, to: Io.net.Stream) !void {
        var buffer: [256 * 1024]u8 = undefined;
        var writer = to.writer(wire.io, &.{});
        while (true) {
            var data = [_][]u8{&buffer};
            const len = try from.read(wire.io, &data);
            if (len == 0) return;
            const wait_ms = wire.delay_ms.load(.monotonic);
            if (wait_ms > 0) try wire.io.sleep(.fromMilliseconds(wait_ms), .awake);
            while (wire.is_cut.load(.monotonic)) try wire.io.sleep(.fromMilliseconds(2), .awake);
            try writer.interface.writeAll(buffer[0..len]);
        }
    }
};
