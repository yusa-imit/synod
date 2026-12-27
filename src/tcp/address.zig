//! synod.tcp.address — Where a node can be reached.
//!
//! Allocation: none. An `Address` borrows the name of its host.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const net = Io.net;
const socket = @import("socket.zig");

pub const Address = union(enum) {
    ip: net.IpAddress,
    /// Looked up again for each connection, so a node may come back at another address.
    name: struct { host: net.HostName, port: u16 },

    /// Longest `host` of a name.
    pub const host_bytes_max: usize = net.HostName.max_len;

    /// Reads `10.0.0.1:7100`, `[::1]:7100` or `db-1.internal:7100`.
    pub fn parse(text: []const u8) error{AddressInvalid}!Address {
        if (net.IpAddress.parseLiteral(text)) |ip| {
            if (ip.getPort() == 0) return error.AddressInvalid;
            return .{ .ip = ip };
        } else |_| {}
        const colon = std.mem.findScalarLast(u8, text, ':') orelse return error.AddressInvalid;
        const port = std.fmt.parseInt(u16, text[colon + 1 ..], 10) catch
            return error.AddressInvalid;
        if (port == 0) return error.AddressInvalid;
        const host = net.HostName.init(text[0..colon]) catch return error.AddressInvalid;
        return .{ .name = .{ .host = host, .port = port } };
    }

    fn connect(address: Address, io: Io) error{ConnectionLost}!net.Stream {
        return switch (address) {
            .ip => |*ip| ip.connect(io, .{ .mode = .stream }),
            .name => |name| name.host.connect(io, name.port, .{ .mode = .stream }),
        } catch error.ConnectionLost;
    }

    /// A connection to it, or an error after `patience_ms`. std.Io has no limit for connecting, and
    /// the system tries a machine that is switched off for two minutes.
    pub fn dial(address: Address, io: Io, patience_ms: u32) socket.Error!net.Stream {
        assert(patience_ms > 0);
        const Race = union(enum) {
            connected: error{ConnectionLost}!net.Stream,
            late: Io.Cancelable!void,
        };
        var buffer: [2]Race = undefined;
        var race: Io.Select(Race) = .init(io, &buffer);
        var won: ?net.Stream = null;
        defer while (race.cancel()) |other| switch (other) {
            // Connected after all, but nobody waits for it any more.
            .connected => |result| if (result) |stream| stream.close(io) else |_| {},
            .late => {},
        };
        race.concurrent(.connected, connect, .{ address, io }) catch return error.ConnectionLost;
        race.concurrent(.late, Io.Timeout.sleep, .{ socket.timeout_of(patience_ms), io }) catch
            return error.ConnectionLost;
        switch (try race.await()) {
            .connected => |result| won = try result,
            .late => return error.ConnectionLost,
        }
        return won.?;
    }
};

test "address: an ip or a name, and a port always" {
    const testing = std.testing;
    try testing.expectEqual(@as(u16, 7100), (try Address.parse("10.0.0.1:7100")).ip.getPort());
    try testing.expectEqual(@as(u16, 7100), (try Address.parse("[::1]:7100")).ip.getPort());
    const name = (try Address.parse("db-1.internal:7100")).name;
    try testing.expectEqualStrings("db-1.internal", name.host.bytes);
    try testing.expectEqual(@as(u16, 7100), name.port);
    for ([_][]const u8{
        "",
        "10.0.0.1",
        "10.0.0.1:0",
        "db-1",
        "db-1:",
        "db-1:0",
        "db-1:70000",
        "a b:7100",
        ":7100",
        "::1:7100",
    }) |text| {
        try testing.expectError(error.AddressInvalid, Address.parse(text));
    }
}

test "address: a dial has a limit" {
    const testing = std.testing;
    const io = testing.io;
    // Nobody listens there any more.
    var server = try (net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    const gone: Address = .{ .ip = server.socket.address };
    server.deinit(io);
    try testing.expectError(error.ConnectionLost, gone.dial(io, 5_000));

    var listening = try (net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listening.deinit(io);
    const there: Address = .{ .ip = listening.socket.address };
    const stream = try there.dial(io, 5_000);
    stream.close(io);
    var text: [32]u8 = undefined;
    const by_name = try std.fmt.bufPrint(&text, "localhost:{d}", .{there.ip.getPort()});
    const named = try (try Address.parse(by_name)).dial(io, 5_000);
    named.close(io);
}
