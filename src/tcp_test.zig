//! Tests of `tcp.zig`, over the loopback interface of this machine: messages arrive as they were
//! sent, and neither a slow node, a silent one, one that comes back, nor bytes that are no
//! messages stop the others.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const net = Io.net;
const hello_module = @import("tcp/hello.zig");
const interfaces = @import("interfaces.zig");
const socket = @import("tcp/socket.zig");
const tcp = @import("tcp.zig");
const types = @import("types.zig");
const wire = @import("wire.zig");

const Entry = types.Entry;
const Message = types.Message;
const NodeId = types.NodeId;
const SnapshotFile = interfaces.SnapshotFile;
const Transport = tcp.Transport;

const io = testing.io;
const gpa = testing.allocator;
const cluster: u64 = 0x5eed;
/// Longest that a test waits for something that has to happen.
const patience_ms = 20_000;

fn node_of(number: u64) NodeId {
    return @fromBackingInt(number);
}

fn options_of(number: u64) tcp.Options {
    return .{
        .cluster = cluster,
        .self = node_of(number),
        .limits = .{ .entries_max = 8, .entry_bytes_max = 4096, .snapshot_bytes_max = 256 * 1024 },
        .peers_max = 3,
        .waiting_bytes_max = 1024 * 1024,
        .connect_ms = 1_000,
        .retry_ms_min = 5,
        .retry_ms_max = 40,
        .ping_ms = 40,
        .silence_ms = 400,
    };
}

fn append_of(from: u64, to: u64, round: u64, entries: []const Entry) Message {
    return .{ .append_entries = .{
        .header = .{
            .protocol_version = types.protocol_version_current,
            .term = @fromBackingInt(3),
            .from = node_of(from),
            .to = node_of(to),
        },
        .prev_log_index = @fromBackingInt(10),
        .prev_log_term = @fromBackingInt(2),
        .leader_commit = @fromBackingInt(9),
        .round = round,
        .entries = entries,
    } };
}

/// Counts what arrives. The round of a message says which one it is.
const Inbox = struct {
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    count: u64 = 0,
    /// Most messages that came in one call.
    together_max: usize = 0,
    round_last: u64 = 0,
    entry_bytes: u64 = 0,
    snapshot_bytes: u64 = 0,
    /// Whether a round came after a later one.
    disorder: bool = false,
    /// While set, `receive` does not return.
    busy: bool = false,
    /// While set, `file_receive` reads nothing.
    files_busy: bool = false,
    /// While set, `file_receive` has read all of a file, and does not return.
    disk_busy: bool = false,
    /// How many files `file_receive` has read to the end.
    files_read: u32 = 0,
    /// Whether it takes files.
    files: bool = false,
    /// The file that arrived last, and how many did.
    file_index: u64 = 0,
    file_count: u32 = 0,

    fn receiver(inbox: *Inbox) tcp.Receiver {
        return .{ .ptr = inbox, .vtable = if (inbox.files) &.{
            .receive = receive,
            .file_wanted = file_wanted,
            .file_receive = file_receive,
        } else &.{ .receive = receive } };
    }

    fn file_wanted(ptr: *anyopaque, file: *const SnapshotFile) bool {
        const inbox: *Inbox = @ptrCast(@alignCast(ptr));
        inbox.mutex.lockUncancelable(io);
        defer inbox.mutex.unlock(io);
        return file.index != inbox.file_index;
    }

    fn file_receive(
        ptr: *anyopaque,
        _: Io,
        file: *const SnapshotFile,
        reader: *Io.Reader,
    ) (tcp.Receiver.FileError || Io.Cancelable)!void {
        const inbox: *Inbox = @ptrCast(@alignCast(ptr));
        try inbox.wait_idle();
        var hasher = std.hash.XxHash64.init(0);
        var size: u64 = 0;
        while (reader.peekGreedy(1)) |some| {
            hasher.update(some);
            size += some.len;
            reader.toss(some.len);
        } else |err| if (err != error.EndOfStream) return error.FileRefused;
        if (size != file.size or hasher.final() != file.hash) return error.FileRefused;
        try inbox.mutex.lock(io);
        defer inbox.mutex.unlock(io);
        inbox.files_read += 1;
        inbox.changed.broadcast(io);
        while (inbox.disk_busy) try inbox.changed.wait(io, &inbox.mutex);
        inbox.file_index = file.index;
        inbox.file_count += 1;
    }

    fn wait_idle(inbox: *Inbox) Io.Cancelable!void {
        try inbox.mutex.lock(io);
        defer inbox.mutex.unlock(io);
        while (inbox.files_busy) try inbox.changed.wait(io, &inbox.mutex);
    }

    fn set_files_busy(inbox: *Inbox, busy: bool) void {
        inbox.mutex.lockUncancelable(io);
        defer inbox.mutex.unlock(io);
        inbox.files_busy = busy;
        inbox.changed.broadcast(io);
    }

    fn set_disk_busy(inbox: *Inbox, busy: bool) void {
        inbox.mutex.lockUncancelable(io);
        defer inbox.mutex.unlock(io);
        inbox.disk_busy = busy;
        inbox.changed.broadcast(io);
    }

    /// Waits until `count` files have been read to the end.
    fn wait_read(inbox: *Inbox, count: u32) !void {
        const until = socket.timeout_of(patience_ms).toDeadline(io);
        try inbox.mutex.lock(io);
        defer inbox.mutex.unlock(io);
        while (inbox.files_read < count) try inbox.changed.waitTimeout(io, &inbox.mutex, until);
    }

    fn receive(ptr: *anyopaque, _: Io, messages: []const Message) Io.Cancelable!void {
        const inbox: *Inbox = @ptrCast(@alignCast(ptr));
        try inbox.mutex.lock(io);
        defer inbox.mutex.unlock(io);
        inbox.together_max = @max(inbox.together_max, messages.len);
        for (messages) |*message| inbox.take(message);
        inbox.changed.broadcast(io);
        while (inbox.busy) try inbox.changed.wait(io, &inbox.mutex);
    }

    fn take(inbox: *Inbox, message: *const Message) void {
        inbox.count += 1;
        switch (message.*) {
            .append_entries => |*request| {
                if (request.round < inbox.round_last) inbox.disorder = true;
                inbox.round_last = request.round;
                for (request.entries) |entry| inbox.entry_bytes += entry.data.len;
            },
            .install_snapshot => |*request| {
                for (request.snapshot.data, 0..) |byte, at| {
                    if (byte != @as(u8, @truncate(at *% 31))) inbox.disorder = true;
                }
                inbox.snapshot_bytes += request.snapshot.data.len;
            },
            else => {},
        }
    }

    fn set_busy(inbox: *Inbox, busy: bool) void {
        inbox.mutex.lockUncancelable(io);
        defer inbox.mutex.unlock(io);
        inbox.busy = busy;
        inbox.changed.broadcast(io);
    }

    /// Waits until a message with this round or a later one has arrived.
    fn wait_round(inbox: *Inbox, round: u64) !void {
        const until = socket.timeout_of(patience_ms).toDeadline(io);
        try inbox.mutex.lock(io);
        defer inbox.mutex.unlock(io);
        while (inbox.round_last < round) try inbox.changed.waitTimeout(io, &inbox.mutex, until);
    }
};

/// A node: a transport, its port and what it has received.
const Station = struct {
    transport: Transport,
    server: net.Server,
    inbox: Inbox,

    fn init(station: *Station, options: *const tcp.Options, port: u16) !void {
        station.inbox = .{};
        return station.init_again(options, port);
    }

    /// With the inbox as it is.
    fn init_again(station: *Station, options: *const tcp.Options, port: u16) !void {
        const address: net.IpAddress = .{ .ip4 = .loopback(port) };
        // The port is asked for again right after it was given back.
        station.server = try address.listen(io, .{ .reuse_address = port != 0 });
        errdefer station.server.deinit(io);
        try station.transport.init(io, gpa, options);
        errdefer station.transport.deinit(gpa);
        try station.transport.start(&station.server, station.inbox.receiver());
    }

    fn deinit(station: *Station) void {
        station.transport.stop();
        station.transport.deinit(gpa);
        station.server.deinit(io);
    }

    fn address_of(station: *const Station) tcp.Address {
        return .{ .ip = station.server.socket.address };
    }

    /// Sends messages until one of them has come back out at `other`. Returns the next round.
    fn reach(station: *Station, from: u64, to: u64, other: *Inbox, round_first: u64) !u64 {
        const start_ms = socket.now_ms(io);
        const transport = interfaces.Transport.init(&station.transport);
        var round = round_first;
        while (socket.now_ms(io) - start_ms < patience_ms) {
            transport.send(&append_of(from, to, round, &.{}));
            round += 1;
            try socket.timeout_of(2).sleep(io);
            other.mutex.lockUncancelable(io);
            defer other.mutex.unlock(io);
            if (other.round_last >= round_first) return round;
        }
        return error.TestTimeout;
    }
};

test "tcp: messages arrive in both directions, in order and as they were" {
    var one: Station = undefined;
    try one.init(&options_of(1), 0);
    defer one.deinit();
    var two: Station = undefined;
    try two.init(&options_of(2), 0);
    defer two.deinit();
    try one.transport.peer_set(node_of(2), two.address_of());
    try two.transport.peer_set(node_of(1), one.address_of());
    var round = try one.reach(1, 2, &two.inbox, 1);
    _ = try two.reach(2, 1, &one.inbox, 1);

    var data: [4096]u8 = @splat('x');
    var entries: [8]Entry = undefined;
    for (&entries, 11..) |*entry, index| entry.* = .{
        .index = @fromBackingInt(@intCast(index)),
        .term = @fromBackingInt(3),
        .kind = .normal,
        .data = &data,
    };
    var bytes: u64 = 0;
    for (0..2_000) |turn| {
        const some = entries[0 .. turn % 9];
        one.transport.send(&append_of(1, 2, round, some));
        for (some) |entry| bytes += entry.data.len;
        // Never more than may wait, so none is dropped.
        if (turn % 16 == 15) try two.inbox.wait_round(round);
        round += 1;
    }
    try two.inbox.wait_round(round - 1);
    try testing.expectEqual(bytes, two.inbox.entry_bytes);

    const snapshot = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(snapshot);
    for (snapshot, 0..) |*byte, at| byte.* = @truncate(at *% 31);
    one.transport.send(&.{ .install_snapshot = .{
        .header = append_of(1, 2, 0, &.{}).header().*,
        .snapshot = .{
            .index = @fromBackingInt(5),
            .term = @fromBackingInt(2),
            .data = snapshot,
        },
        .configuration = .{
            .voters = &.{ node_of(1), node_of(2) },
            .voters_outgoing = &.{},
            .learners = &.{},
        },
    } });
    one.transport.send(&append_of(1, 2, round, &.{}));
    try two.inbox.wait_round(round);
    try testing.expectEqual(snapshot.len, two.inbox.snapshot_bytes);
    try testing.expect(!two.inbox.disorder);
    const status = one.transport.peer_status(node_of(2)).?;
    try testing.expect(status.connected);
    try testing.expectEqual(@as(u64, 1), status.connections);
    try testing.expectEqual(two.inbox.count, status.sent);
}

test "tcp: what has come while the receiver was busy is given to it together" {
    var one: Station = undefined;
    try one.init(&options_of(1), 0);
    defer one.deinit();
    var two: Station = undefined;
    try two.init(&options_of(2), 0);
    defer two.deinit();
    try one.transport.peer_set(node_of(2), two.address_of());
    var round = try one.reach(1, 2, &two.inbox, 1);

    two.inbox.set_busy(true);
    var data: [100]u8 = @splat('x');
    var entries: [8]Entry = undefined;
    for (&entries, 11..) |*entry, index| entry.* = .{
        .index = @fromBackingInt(@intCast(index)),
        .term = @fromBackingInt(3),
        .kind = .normal,
        .data = &data,
    };
    const bytes_before = two.inbox.entry_bytes;
    var bytes: u64 = 0;
    for (0..200) |turn| {
        const some = entries[0 .. turn % 9];
        one.transport.send(&append_of(1, 2, round, some));
        for (some) |entry| bytes += entry.data.len;
        round += 1;
    }
    try socket.timeout_of(50).sleep(io);
    two.inbox.set_busy(false);
    try two.inbox.wait_round(round - 1);
    try testing.expectEqual(bytes_before + bytes, two.inbox.entry_bytes);
    try testing.expect(two.inbox.together_max > 4);
    try testing.expect(!two.inbox.disorder);
}

test "tcp: a node that comes back is found again" {
    var one: Station = undefined;
    try one.init(&options_of(1), 0);
    defer one.deinit();
    var two: Station = undefined;
    try two.init(&options_of(2), 0);
    const port = two.server.socket.address.getPort();
    var two_there = true;
    defer if (two_there) two.deinit();
    try one.transport.peer_set(node_of(2), two.address_of());
    var round = try one.reach(1, 2, &two.inbox, 1);
    for (0..5) |_| {
        two.deinit();
        two_there = false;
        for (0..5) |_| {
            one.transport.send(&append_of(1, 2, round, &.{}));
            round += 1;
            try socket.timeout_of(2).sleep(io);
        }
        try two.init(&options_of(2), port);
        two_there = true;
        round = try one.reach(1, 2, &two.inbox, round);
    }
    try testing.expect(one.transport.peer_status(node_of(2)).?.connections >= 6);
}

test "tcp: a node that is slow or gone does not hold up the others" {
    var one: Station = undefined;
    try one.init(&options_of(1), 0);
    defer one.deinit();
    var slow: Station = undefined;
    try slow.init(&options_of(2), 0);
    defer slow.deinit();
    var other: Station = undefined;
    try other.init(&options_of(3), 0);
    defer other.deinit();
    try one.transport.peer_set(node_of(2), slow.address_of());
    try one.transport.peer_set(node_of(3), other.address_of());
    // Nobody is there.
    var nobody = try (net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    const gone: tcp.Address = .{ .ip = nobody.socket.address };
    nobody.deinit(io);
    try one.transport.peer_set(node_of(4), gone);
    try testing.expectError(error.PeersFull, one.transport.peer_set(node_of(5), gone));
    _ = try one.reach(1, 2, &slow.inbox, 1);
    _ = try one.reach(1, 3, &other.inbox, 1);

    slow.inbox.set_busy(true);
    defer slow.inbox.set_busy(false);
    var data: [4096]u8 = @splat('x');
    const entry: Entry = .{
        .index = @fromBackingInt(11),
        .term = @fromBackingInt(3),
        .kind = .normal,
        .data = &data,
    };
    var round: u64 = 1_000;
    const start_ms = socket.now_ms(io);
    // More than all buffers on the way to the slow one take.
    for (0..8_000) |_| {
        one.transport.send(&append_of(1, 2, round, &.{entry}));
        one.transport.send(&append_of(1, 4, round, &.{entry}));
        if (round % 64 == 0) {
            one.transport.send(&append_of(1, 3, round, &.{}));
            try other.inbox.wait_round(round);
        }
        round += 1;
    }
    try testing.expect(socket.now_ms(io) - start_ms < patience_ms);
    try testing.expect(one.transport.peer_status(node_of(2)).?.dropped > 0);
    const status = one.transport.peer_status(node_of(4)).?;
    try testing.expect(!status.connected);
    try testing.expect(status.dropped > 0);
    try testing.expectEqual(@as(u64, 0), status.sent);

    slow.inbox.set_busy(false);
    _ = try one.reach(1, 2, &slow.inbox, 100_000);
}

test "tcp: a node of another cluster, or another node at the address, gets no message" {
    var one: Station = undefined;
    try one.init(&options_of(1), 0);
    defer one.deinit();
    var foreign_options = options_of(2);
    foreign_options.cluster += 1;
    var foreign: Station = undefined;
    try foreign.init(&foreign_options, 0);
    defer foreign.deinit();
    var three: Station = undefined;
    try three.init(&options_of(3), 0);
    defer three.deinit();
    try one.transport.peer_set(node_of(2), foreign.address_of());
    try expect_refused(&one, 2, .cluster);
    try one.transport.peer_set(node_of(2), three.address_of());
    try expect_refused(&one, 2, .node);
    // Its own address.
    try one.transport.peer_set(node_of(2), one.address_of());
    try expect_refused(&one, 2, .node);
    try testing.expectEqual(@as(u64, 0), foreign.inbox.count);
    try testing.expectEqual(@as(u64, 0), three.inbox.count);

    // The right address after all.
    var two: Station = undefined;
    try two.init(&options_of(2), 0);
    defer two.deinit();
    try one.transport.peer_set(node_of(2), two.address_of());
    _ = try one.reach(1, 2, &two.inbox, 1);
    try testing.expectEqual(null, one.transport.peer_status(node_of(2)).?.refused);
    one.transport.peer_remove(node_of(2));
    try testing.expectEqual(null, one.transport.peer_status(node_of(2)));
    one.transport.send(&append_of(1, 2, 1, &.{}));
}

fn expect_refused(station: *Station, to: u64, answer: tcp.Answer) !void {
    const start_ms = socket.now_ms(io);
    while (socket.now_ms(io) - start_ms < patience_ms) {
        station.transport.send(&append_of(1, to, 1, &.{}));
        const status = station.transport.peer_status(node_of(to)).?;
        try testing.expect(!status.connected);
        if (status.refused == answer) return;
        try socket.timeout_of(2).sleep(io);
    }
    return error.TestTimeout;
}

/// Whether the other side ends the connection. What it sends before is thrown away.
fn expect_ended(stream: net.Stream) !void {
    var guard: socket.Guard = .{};
    guard.arm(io, stream, 0);
    guard.disarm(io);
    var bytes: [256]u8 = undefined;
    const start_ms = socket.now_ms(io);
    while (socket.now_ms(io) - start_ms < patience_ms) {
        const found = socket.read_ready(io, stream, &bytes) catch |err| switch (err) {
            error.ConnectionLost => return,
            error.Canceled => return error.Canceled,
        };
        if (found == null) try socket.timeout_of(1).sleep(io);
    }
    return error.TestTimeout;
}

fn write_raw(stream: net.Stream, bytes: []const u8) !void {
    const result = try io.operate(.{ .net_write = .{
        .socket_handle = stream.socket.handle,
        .data = &.{bytes},
    } });
    // The other side may have had enough already.
    _ = result.net_write catch {};
}

test "tcp: bytes that are no messages end their connection and nothing else" {
    var one: Station = undefined;
    try one.init(&options_of(1), 0);
    defer one.deinit();
    var two: Station = undefined;
    try two.init(&options_of(2), 0);
    defer two.deinit();
    try one.transport.peer_set(node_of(2), two.address_of());
    var round = try one.reach(1, 2, &two.inbox, 1);

    const three = hello_module.encode(&.{
        .cluster = cluster,
        .from = node_of(3),
        .to = node_of(2),
        .kind = .messages,
    });
    var prng = std.Random.DefaultPrng.init(0x7c9);
    const random = prng.random();
    const count_before = two.inbox.count;
    var strange: u64 = 0;
    for (0..200) |turn| {
        const address = two.address_of().ip;
        const stream = try address.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var bytes: [512]u8 = undefined;
        random.bytes(&bytes);
        switch (turn % 6) {
            // No hello at all.
            0 => try write_raw(stream, &bytes),
            // Half of one, and then nothing: the other side has to grow tired of it.
            1 => if (turn < 12) try write_raw(stream, three[0..20]) else continue,
            // Nonsense after a good one.
            2 => {
                try write_raw(stream, &three);
                bytes[3] |= 0x80;
                try write_raw(stream, &bytes);
            },
            // A frame with a changed byte.
            3 => {
                try write_raw(stream, &three);
                const frame = wire.encode(&append_of(3, 2, 1, &.{}), &bytes);
                bytes[random.intRangeLessThan(usize, 4, frame.len)] ^= 1;
                try write_raw(stream, frame);
            },
            // A good frame in the name of another node.
            4 => {
                try write_raw(stream, &three);
                try write_raw(stream, wire.encode(&append_of(1, 2, 1, &.{}), &bytes));
            },
            // Good ones, byte by byte, and one for another node.
            5 => {
                try write_raw(stream, &three);
                const frame = wire.encode(&append_of(3, 2, 0, &.{}), &bytes);
                if (turn < 12) {
                    for (frame) |byte| try write_raw(stream, &.{byte});
                } else {
                    try write_raw(stream, frame);
                }
                strange += 1;
                try write_raw(stream, wire.encode(&append_of(3, 1, 1, &.{}), &bytes));
            },
            else => unreachable,
        }
        try expect_ended(stream);
    }
    two.inbox.disorder = false;
    try testing.expectEqual(count_before + strange, two.inbox.count);
    round = try one.reach(1, 2, &two.inbox, round);
    try testing.expectEqual(@as(u64, 1), one.transport.peer_status(node_of(2)).?.connections);
}

test "tcp: what a node sent over its last connection arrives before the rest" {
    var two: Station = undefined;
    try two.init(&options_of(2), 0);
    defer two.deinit();
    const address = two.address_of().ip;
    const hello = hello_module.encode(&.{
        .cluster = cluster,
        .from = node_of(1),
        .to = node_of(2),
        .kind = .messages,
    });
    var bytes: [512]u8 = undefined;
    @memcpy(bytes[0..hello.len], &hello);
    var len: usize = hello.len;
    for (1..4) |round| len += wire.encode(&append_of(1, 2, round, &.{}), bytes[len..]).len;

    two.inbox.set_busy(true);
    defer two.inbox.set_busy(false);
    const first = try address.connect(io, .{ .mode = .stream });
    defer first.close(io);
    try write_raw(first, bytes[0..len]);
    try two.inbox.wait_round(1);
    const second = try address.connect(io, .{ .mode = .stream });
    defer second.close(io);
    try write_raw(second, &hello);
    try write_raw(second, wire.encode(&append_of(1, 2, 4, &.{}), &bytes));
    // The first one is ended, but its messages are not through yet.
    try socket.timeout_of(50).sleep(io);
    var answer: [1]u8 = undefined;
    try testing.expectEqual(null, try socket.read_ready(io, second, &answer));

    two.inbox.set_busy(false);
    try two.inbox.wait_round(4);
    try testing.expectEqual(@as(u64, 4), two.inbox.count);
    try testing.expect(!two.inbox.disorder);
}

/// A road between two nodes that can be closed without either of them being told.
const Road = struct {
    server: net.Server,
    to: net.IpAddress,
    closed: std.atomic.Value(bool),
    tasks: Io.Group,

    fn init(road: *Road, to: net.IpAddress) !void {
        const address: net.IpAddress = .{ .ip4 = .loopback(0) };
        road.* = .{
            .server = try address.listen(io, .{}),
            .to = to,
            .closed = .init(false),
            .tasks = .init,
        };
        try road.tasks.concurrent(io, accept, .{road});
    }

    fn deinit(road: *Road) void {
        road.tasks.cancel(io);
        road.server.deinit(io);
    }

    fn accept(road: *Road) Io.Cancelable!void {
        while (true) {
            const near = road.server.accept(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            road.tasks.concurrent(io, carry, .{ road, near }) catch near.close(io);
        }
    }

    /// Carries bytes both ways, except while the road is closed: then they wait here, as they would
    /// in the buffers of the system.
    fn carry(road: *Road, near: net.Stream) Io.Cancelable!void {
        defer near.close(io);
        const far = road.to.connect(io, .{ .mode = .stream }) catch return;
        defer far.close(io);
        var bytes: [16 * 1024]u8 = undefined;
        while (true) {
            var moved = false;
            for ([_][2]net.Stream{ .{ near, far }, .{ far, near } }) |pair| {
                while (road.closed.load(.monotonic)) try socket.timeout_of(1).sleep(io);
                const found = socket.read_ready(io, pair[0], &bytes) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.ConnectionLost => return,
                } orelse continue;
                moved = true;
                var guard: socket.Guard = .{};
                socket.write_all(io, pair[1], bytes[0..found], &guard, 1) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.ConnectionLost => return,
                };
            }
            if (!moved) try socket.timeout_of(1).sleep(io);
        }
    }
};

test "tcp: a connection on which nothing comes any more is given up, and made again" {
    var one: Station = undefined;
    try one.init(&options_of(1), 0);
    defer one.deinit();
    var two: Station = undefined;
    try two.init(&options_of(2), 0);
    defer two.deinit();
    var road: Road = undefined;
    try road.init(two.server.socket.address);
    defer road.deinit();
    try one.transport.peer_set(node_of(2), .{ .ip = road.server.socket.address });
    var round = try one.reach(1, 2, &two.inbox, 1);

    for (0..3) |_| {
        const connections = one.transport.peer_status(node_of(2)).?.connections;
        road.closed.store(true, .monotonic);
        const start_ms = socket.now_ms(io);
        while (one.transport.peer_status(node_of(2)).?.connected) {
            try testing.expect(socket.now_ms(io) - start_ms < patience_ms);
            one.transport.send(&append_of(1, 2, round, &.{}));
            round += 1;
            try socket.timeout_of(2).sleep(io);
        }
        road.closed.store(false, .monotonic);
        round = try one.reach(1, 2, &two.inbox, round);
        try testing.expect(one.transport.peer_status(node_of(2)).?.connections > connections);
    }
    // An idle one stays, for it has its pings.
    const connections = one.transport.peer_status(node_of(2)).?.connections;
    try socket.timeout_of(1_000).sleep(io);
    const status = one.transport.peer_status(node_of(2)).?;
    try testing.expect(status.connected);
    try testing.expectEqual(connections, status.connections);
}

test "tcp: stops at any moment, and starts again" {
    var one: Station = undefined;
    try one.init(&options_of(1), 0);
    defer one.deinit();
    var two: Station = undefined;
    try two.init(&options_of(2), 0);
    defer two.deinit();
    try one.transport.peer_set(node_of(2), two.address_of());
    try two.transport.peer_set(node_of(1), one.address_of());
    var prng = std.Random.DefaultPrng.init(0x570b);
    const random = prng.random();
    var round: u64 = 1;
    for (0..40) |turn| {
        two.inbox.set_busy(turn % 4 == 1);
        for (0..random.uintLessThan(u32, 30)) |_| {
            one.transport.send(&append_of(1, 2, round, &.{}));
            two.transport.send(&append_of(2, 1, round, &.{}));
            round += 1;
            if (random.boolean()) try socket.timeout_of(1).sleep(io);
        }
        const station = if (random.boolean()) &one else &two;
        station.transport.stop();
        // While it is stopped.
        station.transport.send(&append_of(if (station == &one) 1 else 2, 3, round, &.{}));
        try station.transport.start(&station.server, station.inbox.receiver());
    }
    two.inbox.set_busy(false);
    round = try one.reach(1, 2, &two.inbox, round);
    _ = try two.reach(2, 1, &one.inbox, round);
    // What an older connection had brought came before what a newer one did.
    try testing.expect(!one.inbox.disorder);
    try testing.expect(!two.inbox.disorder);
}

/// A file of `size` bytes, in memory.
const Made = struct {
    bytes: []u8,
    file: SnapshotFile,

    fn init(index: u64, size: usize) !Made {
        const bytes = try gpa.alloc(u8, size);
        for (bytes, 0..) |*byte, at| byte.* = @truncate((at *% 0x9e37_79b9) >> 7);
        const hash = std.hash.XxHash64.hash(0, bytes);
        return .{ .bytes = bytes, .file = .{ .index = index, .size = size, .hash = hash } };
    }

    fn deinit(made: *const Made) void {
        gpa.free(made.bytes);
    }

    fn send(made: *const Made, station: *Station, to: u64) !void {
        var reader = Io.Reader.fixed(made.bytes);
        return station.transport.file_send(node_of(to), &made.file, &reader);
    }
};

test "tcp: a file arrives as it was, while the messages go on" {
    var one: Station = undefined;
    try one.init(&options_of(1), 0);
    defer one.deinit();
    var two: Station = undefined;
    two.inbox = .{ .files = true };
    try two.init_again(&options_of(2), 0);
    defer two.deinit();
    try one.transport.peer_set(node_of(2), two.address_of());
    var round = try one.reach(1, 2, &two.inbox, 1);

    // None, one byte, one more than the buffer of a connection, and many of those.
    for ([_]usize{ 0, 1, 300 * 1024 + 1, 5_000_000 }, 1..) |size, index| {
        const made = try Made.init(index, size);
        defer made.deinit();
        try made.send(&one, 2);
        try testing.expectEqual(index, two.inbox.file_index);
        try testing.expectEqual(index, two.inbox.file_count);
        // It is there already.
        var reader = Io.Reader.fixed("");
        try one.transport.file_send(node_of(2), &made.file, &reader);
        try testing.expectEqual(index, two.inbox.file_count);
    }

    // The file waits for the other side, and nothing else does.
    const made = try Made.init(9, 5_000_000);
    defer made.deinit();
    two.inbox.files_busy = true;
    var sending = try io.concurrent(Made.send, .{ &made, &one, 2 });
    defer sending.cancel(io) catch {};
    round = try one.reach(1, 2, &two.inbox, round);
    try testing.expectEqual(@as(u32, 4), two.inbox.file_count);
    two.inbox.set_files_busy(false);
    try sending.await(io);
    try testing.expectEqual(@as(u64, 9), two.inbox.file_index);
}

test "tcp: a file that does not arrive is an error, and the next one does" {
    var one: Station = undefined;
    try one.init(&options_of(1), 0);
    defer one.deinit();
    var two: Station = undefined;
    two.inbox = .{ .files = true };
    try two.init_again(&options_of(2), 0);
    defer two.deinit();
    // This one takes no files.
    var three: Station = undefined;
    try three.init(&options_of(3), 0);
    defer three.deinit();
    const made = try Made.init(1, 3_000_000);
    defer made.deinit();
    const failure = error.FileNotDelivered;
    // Nobody knows where that node is.
    try testing.expectError(failure, made.send(&one, 2));
    try one.transport.peer_set(node_of(2), two.address_of());
    try one.transport.peer_set(node_of(3), three.address_of());
    try testing.expectError(failure, made.send(&one, 3));
    // The node there is another one.
    try one.transport.peer_set(node_of(4), two.address_of());
    try testing.expectError(failure, made.send(&one, 4));

    // It is shorter than it should be, then not what it should be.
    var short = Io.Reader.fixed(made.bytes[0 .. made.bytes.len - 1]);
    try testing.expectError(failure, one.transport.file_send(node_of(2), &made.file, &short));
    made.bytes[1_234_567] ^= 1;
    try testing.expectError(failure, made.send(&one, 2));
    made.bytes[1_234_567] ^= 1;

    // Neither side waits for the other for ever.
    two.inbox.set_files_busy(true);
    try testing.expectError(failure, made.send(&one, 2));
    two.inbox.set_files_busy(false);
    try testing.expectEqual(@as(u32, 0), two.inbox.file_count);
    try made.send(&one, 2);
    try testing.expectEqual(@as(u32, 1), two.inbox.file_count);

    // The transport stops meanwhile, and starts again.
    for ([_]*Station{ &one, &two }, 2..) |station, index| {
        const next = try Made.init(index, 5_000_000);
        defer next.deinit();
        two.inbox.set_files_busy(true);
        var sending = try io.concurrent(Made.send, .{ &next, &one, 2 });
        defer sending.cancel(io) catch {};
        try socket.timeout_of(20).sleep(io);
        station.transport.stop();
        try testing.expectError(failure, sending.await(io));
        two.inbox.set_files_busy(false);
        try station.transport.start(&station.server, station.inbox.receiver());
        try next.send(&one, 2);
        try testing.expectEqual(index, two.inbox.file_index);
    }
    one.transport.stop();
    try testing.expectError(failure, made.send(&one, 2));
    try one.transport.start(&one.server, one.inbox.receiver());
}

test "tcp: a node that is gone before its file is on the disk holds up no other" {
    var one: Station = undefined;
    try one.init(&options_of(1), 0);
    defer one.deinit();
    var two: Station = undefined;
    two.inbox = .{ .files = true };
    try two.init_again(&options_of(2), 0);
    defer two.deinit();
    var road: Road = undefined;
    try road.init(two.server.socket.address);
    defer road.deinit();
    try one.transport.peer_set(node_of(2), .{ .ip = road.server.socket.address });
    const round = try one.reach(1, 2, &two.inbox, 1);
    const made = try Made.init(1, 300_000);
    defer made.deinit();

    // A slow disk is waited for, longer than a silent node.
    two.inbox.set_disk_busy(true);
    var sending = try io.concurrent(Made.send, .{ &made, &one, 2 });
    defer sending.cancel(io) catch {};
    try two.inbox.wait_read(1);
    try socket.timeout_of(600).sleep(io);
    two.inbox.set_disk_busy(false);
    try sending.await(io);
    try testing.expectEqual(@as(u32, 1), two.inbox.file_count);

    // Then nothing comes from the node any more, and nobody says that it is gone.
    const next = try Made.init(2, 300_000);
    defer next.deinit();
    two.inbox.set_disk_busy(true);
    var lost = try io.concurrent(Made.send, .{ &next, &one, 2 });
    defer lost.cancel(io) catch {};
    try two.inbox.wait_read(2);
    road.closed.store(true, .monotonic);
    const start_ms = socket.now_ms(io);
    try testing.expectError(error.FileNotDelivered, lost.await(io));
    try testing.expect(socket.now_ms(io) - start_ms < patience_ms);

    // It had the file after all, and says so once it can be heard again.
    two.inbox.set_disk_busy(false);
    road.closed.store(false, .monotonic);
    _ = try one.reach(1, 2, &two.inbox, round);
    try next.send(&one, 2);
    try testing.expectEqual(@as(u64, 2), two.inbox.file_index);
}
