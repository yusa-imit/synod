//! What goes through a wire, with a server behind it that sends everything back.

const std = @import("std");
const Connection = @import("connection.zig").Connection;
const Io = std.Io;
const Wire = @import("wire.zig").Wire;
const testing = std.testing;

const Echo = struct {
    listener: Io.net.Server,
    connections: Io.Group = .init,

    fn serve(echo: *Echo) Io.Cancelable!void {
        defer echo.connections.cancel(testing.io);
        while (true) {
            const stream = echo.listener.accept(testing.io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            echo.connections.concurrent(testing.io, answer, .{stream}) catch
                stream.close(testing.io);
        }
    }

    fn answer(stream: Io.net.Stream) Io.Cancelable!void {
        defer stream.close(testing.io);
        var buffer: [64]u8 = undefined;
        var writer = stream.writer(testing.io, &.{});
        while (true) {
            var data = [_][]u8{&buffer};
            const len = stream.read(testing.io, &data) catch return;
            if (len == 0) return;
            writer.interface.writeAll(buffer[0..len]) catch return;
        }
    }
};

/// Send `text` and wait until it has come back.
fn exchange(connection: *Connection, text: []const u8) !void {
    try connection.send(text);
    try expect_back(connection, text);
}

fn expect_back(connection: *Connection, text: []const u8) !void {
    const deadline = connection.deadline();
    while (connection.arrived().len < text.len) try connection.more(deadline);
    try testing.expectEqualStrings(text, connection.arrived());
    connection.take(text.len);
}

test "a wire carries, waits while it is cut, and takes its time" {
    const io = testing.io;
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var echo: Echo = .{ .listener = try address.listen(io, .{}) };
    defer echo.listener.deinit(io);
    var serving = try io.concurrent(Echo.serve, .{&echo});
    defer serving.cancel(io) catch {};

    var there: Wire = undefined;
    var back: Wire = undefined;
    there = try .init(io, echo.listener.socket.address.getPort(), &back);
    back = try .init(io, 1, &there);
    defer back.listener.deinit(io);
    var carrying = try io.concurrent(Wire.carry, .{&there});
    defer carrying.cancel(io) catch {};

    var connection: Connection = try .open(testing.allocator, io, there.port(), 200);
    defer connection.close();
    try exchange(&connection, "one");
    for ([_]*Wire{ &there, &back }) |wire| {
        wire.is_cut.store(true, .monotonic);
        try testing.expectError(error.Timeout, exchange(&connection, "two"));
        // Nothing is lost
        wire.is_cut.store(false, .monotonic);
        try expect_back(&connection, "two");
    }
    there.delay_ms.store(500, .monotonic);
    try testing.expectError(error.Timeout, exchange(&connection, "three"));
    there.delay_ms.store(10, .monotonic);
}
