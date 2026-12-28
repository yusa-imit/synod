//! Tests of `group.zig`: servers whose data is the list of them and nothing else.

const std = @import("std");
const testing = std.testing;
const group_module = @import("group.zig");
const host_module = @import("host.zig");
const interfaces = @import("interfaces.zig");
const socket = @import("tcp/socket.zig");
const store_module = @import("store.zig");
const tcp = @import("tcp.zig");
const types = @import("types.zig");

const Group = group_module.Group;
const Host = host_module.Host;
const Node = group_module.Node;
const NodeId = types.NodeId;
const Nodes = group_module.Nodes;
const Position = host_module.Position;
const StateMachine = interfaces.StateMachine;

const gpa = testing.allocator;
const io = testing.io;
const limits: types.Message.Limits = .{
    .entries_max = 8,
    .entry_bytes_max = 1024,
    .snapshot_bytes_max = host_module.snapshot_bytes,
};

const Server = struct {
    id: u32,
    tmp: testing.TmpDir,
    files: std.Io.Dir,
    listener: std.Io.net.Server,
    store: store_module.MemoryStore,
    transport: tcp.Transport,
    host: Host,
    first: Nodes,
    group: Group,
    /// Of `group`.
    mutex: std.Io.Mutex,
    is_running: bool,
    running: std.Io.Future(@typeInfo(@TypeOf(Host.run)).@"fn".return_type.?),

    fn listen(server: *Server, id: u32) !void {
        server.id = id;
        server.is_running = false;
        server.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer server.tmp.cleanup();
        server.files = try server.tmp.dir.createDirPathOpen(io, "files", .{
            .open_options = .{ .iterate = true },
        });
        errdefer server.files.close(io);
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        server.listener = try address.listen(io, .{});
    }

    /// Where it is. There are no clients, but no two servers can have the same port for them.
    fn node(server: *const Server) Node {
        return .{
            .id = server.id,
            .host = "127.0.0.1",
            .port = @intCast(server.id),
            .group_port = server.listener.socket.address.getPort(),
        };
    }

    fn start(server: *Server, text: []const u8) !void {
        var told = try Nodes.parse(gpa, text);
        defer told.deinit(gpa);
        _ = try group_module.first_check(&told, server.id);
        server.first = try group_module.first_nodes(gpa, io, server.tmp.dir, server.id, &told);
        errdefer server.first.deinit(gpa);
        server.mutex = .init;
        try server.store.init(gpa, .{
            .entries_max = 128,
            .data_bytes_max = 64 * 1024,
            .snapshot_bytes_max = limits.snapshot_bytes_max,
        });
        errdefer server.store.deinit(gpa);
        try server.transport.init(io, gpa, &.{
            .cluster = 5,
            .self = group_module.node_id(server.id),
            .limits = limits,
            .peers_max = group_module.nodes_max,
            .retry_ms_min = 5,
            .retry_ms_max = 20,
        });
        errdefer server.transport.deinit(gpa);
        const own = server.first.find(server.id).?;
        const group = &server.group;
        try group.init(gpa, &server.host, &server.transport, &server.first, own);
        errdefer group.deinit();
        try server.make_host();
        errdefer server.host.deinit(gpa);
        group.tell_host();
        server.running = try io.concurrent(Host.run, .{&server.host});
        try server.transport.start(&server.listener, server.host.receiver());
        server.is_running = true;
    }

    fn make_host(server: *Server) !void {
        var voters: [group_module.nodes_max]NodeId = undefined;
        const configuration = group_module.first_configuration(&server.first, &voters);
        try server.host.init(io, gpa, &.{
            .raft = .{
                .id = group_module.node_id(server.id),
                .protocol_version = types.protocol_version_current,
                .election_ticks = 15,
                .heartbeat_ticks = 3,
                .voters_max = group_module.nodes_max,
                .learners_max = 1,
                .inflight_max = 8,
                .log_entries_max = 128,
                .log_bytes_max = 64 * 1024,
                .snapshot_entries_min = 4,
                .snapshot_trailing = 0,
                .reads_max = 4,
                .message_limits = limits,
            },
            .tick_ms = 10,
            .record_bytes_max = Nodes.record_len_max,
            .gather_bytes_max = 4096,
            .files_sync = false,
        }, &configuration, .{
            .store = .init(&server.store),
            .transport = .init(&server.transport),
            .file_transport = .init(&server.transport),
            .dir = server.files,
            .application = .{ .ptr = server, .vtable = &.{
                .enter = enter,
                .leave = leave,
                .apply = apply,
                .hold = hold,
                .restore = restore,
            } },
        });
    }

    fn stop(server: *Server) void {
        if (!server.is_running) return;
        server.is_running = false;
        server.transport.stop();
        server.host.stop();
        server.running.await(io) catch {};
        server.host.deinit(gpa);
        server.group.deinit();
        server.transport.deinit(gpa);
        server.store.deinit(gpa);
        server.first.deinit(gpa);
    }

    fn close(server: *Server) void {
        server.listener.deinit(io);
        server.files.close(io);
        server.tmp.cleanup();
    }

    fn enter(ptr: *anyopaque) void {
        const server: *Server = @ptrCast(@alignCast(ptr));
        server.mutex.lockUncancelable(io);
    }

    fn leave(ptr: *anyopaque) void {
        const server: *Server = @ptrCast(@alignCast(ptr));
        server.mutex.unlock(io);
    }

    fn apply(ptr: *anyopaque, record: []const u8, _: Position) StateMachine.ApplyError!void {
        const server: *Server = @ptrCast(@alignCast(ptr));
        const nodes = Nodes.parse_record(gpa, record) catch return error.StateMachineFailed;
        server.group.follow(nodes) catch return error.StateMachineFailed;
    }

    const Held = struct {
        buffer: [Nodes.record_len_max]u8,
        len: usize,

        fn write(ptr: *anyopaque, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            const held: *Held = @ptrCast(@alignCast(ptr));
            try writer.writeAll(held.buffer[0..held.len]);
        }

        fn release(ptr: *anyopaque) void {
            const held: *Held = @ptrCast(@alignCast(ptr));
            gpa.destroy(held);
        }
    };

    fn hold(ptr: *anyopaque) StateMachine.ApplyError!host_module.Application.Held {
        const server: *Server = @ptrCast(@alignCast(ptr));
        const held = gpa.create(Held) catch return error.StateMachineFailed;
        held.len = server.group.nodes.record(&held.buffer).len;
        return .{ .ptr = held, .vtable = &.{ .write = Held.write, .release = Held.release } };
    }

    fn restore(
        ptr: *anyopaque,
        from: ?*std.Io.Reader,
        at: Position,
    ) StateMachine.RestoreError!void {
        var buffer: [Nodes.record_len_max]u8 = undefined;
        const len = try from.?.readSliceShort(&buffer);
        return apply(ptr, buffer[0..len], at);
    }

    /// Asks this server for a change, as an administrator would.
    fn change(server: *Server, what: union(enum) { add: Node, remove: u32, drop }) !void {
        const position = position: {
            server.mutex.lockUncancelable(io);
            defer server.mutex.unlock(io);
            const group = &server.group;
            var nodes = switch (what) {
                .add => |*new| try group.with_node(new),
                .remove => |id| try group.without_node(id),
                .drop => try group.without_gone() orelse return error.NobodyGone,
            };
            defer nodes.deinit(gpa);
            var buffer: [Nodes.record_len_max]u8 = undefined;
            break :position try server.host.append_now(nodes.record(&buffer));
        };
        try server.host.wait(position, socket.timeout_of(20_000));
    }

    /// Whether the list here has `ids` and nobody else, and all of them have a vote.
    fn has_voters(server: *Server, ids: []const u32) bool {
        server.mutex.lockUncancelable(io);
        defer server.mutex.unlock(io);
        const all = server.group.nodes.all();
        if (all.len != ids.len) return false;
        for (all, ids) |*known, id| {
            if (known.id != id or server.group.membership_of(known) != .voter) return false;
        }
        return true;
    }
};

fn leader_wait(servers: []Server) !*Server {
    const start_ms = socket.now_ms(io);
    while (socket.now_ms(io) - start_ms < 20_000) : (try socket.timeout_of(5).sleep(io)) {
        for (servers) |*server| if (server.is_running and server.host.leads()) return server;
    }
    return error.TestNoLeader;
}

/// Waits until each of `ids` knows that they are the group, and returns the one that leads.
fn voters_wait(servers: []Server, ids: []const u32) !*Server {
    const start_ms = socket.now_ms(io);
    while (socket.now_ms(io) - start_ms < 20_000) : (try socket.timeout_of(5).sleep(io)) {
        var leader: ?*Server = null;
        for (ids) |id| {
            const server = &servers[id - 1];
            if (!server.has_voters(ids)) break;
            if (server.host.leads()) leader = server;
        } else return leader orelse continue;
    }
    return error.TestVotersMissing;
}

test "group: servers come and go, the one that leads too" {
    var servers: [4]Server = undefined;
    for (&servers, 1..) |*server, id| try server.listen(@intCast(id));
    defer for (&servers) |*server| server.close();
    const first = servers[0].node();
    var text_buffer: [256]u8 = undefined;
    try servers[0].start(try std.fmt.bufPrint(&text_buffer, "{f}", .{first}));
    var started: usize = 1;
    defer for (servers[0..started]) |*server| server.stop();
    for (servers[1..3]) |*server| {
        const own = server.node();
        try server.start(try std.fmt.bufPrint(&text_buffer, "{f},+{f}", .{ first, own }));
        started += 1;
    }
    var leader = try leader_wait(&servers);
    try testing.expectEqual(&servers[0], leader);
    try testing.expectError(error.NotLeader, servers[1].change(.{ .add = servers[1].node() }));
    for (servers[1..3], 2..) |*server, count| {
        try leader.change(.{ .add = server.node() });
        const ids = [_]u32{ 1, 2, 3 };
        leader = try voters_wait(&servers, ids[0..count]);
    }
    try refusals_check(leader, &servers);

    // The one that leads goes, and another one comes.
    const gone = leader.id;
    try leader.change(.{ .remove = gone });
    var left: [3]u32 = undefined;
    var left_len: usize = 0;
    for (1..4) |id| if (id != gone) {
        left[left_len] = @intCast(id);
        left_len += 1;
    };
    const start_ms = socket.now_ms(io);
    while (true) : (try socket.timeout_of(5).sleep(io)) {
        if (socket.now_ms(io) - start_ms > 20_000) return error.TestServerNotGone;
        leader = try leader_wait(&servers);
        leader.change(.drop) catch |err| switch (err) {
            error.NobodyGone, error.NotLeader, error.RecordLost, error.RecordUnknown => continue,
            else => return err,
        };
        break;
    }
    leader = try voters_wait(&servers, left[0..2]);
    try testing.expectError(error.NumberUsed, leader.change(.{ .add = servers[gone - 1].node() }));
    // It is told of those that are in the group now: it could not answer another one.
    const two = [_]Node{ servers[left[0] - 1].node(), servers[left[1] - 1].node() };
    try servers[3].start(try std.fmt.bufPrint(&text_buffer, "{f},{f},+{f}", .{
        two[0], two[1], servers[3].node(),
    }));
    started += 1;
    try leader.change(.{ .add = servers[3].node() });
    left[2] = 4;
    leader = try voters_wait(&servers, &left);
    try testing.expectEqual(leader.id, servers[3].group.leader().?.id);
    var buffer: group_module.OthersBuffer = undefined;
    for (leader.group.others(&buffer)) |*other| try testing.expect(other.is_there);

    // All three are voters, so any two are enough.
    leader.stop();
    _ = try leader_wait(&servers);
}

fn refusals_check(leader: *Server, servers: []Server) !void {
    const other = &servers[leader.id % 3];
    var node = other.node();
    node.id = 9;
    try testing.expectError(error.AddressTaken, leader.change(.{ .add = node }));
    node.id = 0;
    try testing.expectError(error.InvalidNumber, leader.change(.{ .add = node }));
    try testing.expectError(error.UnknownNode, leader.change(.{ .remove = 9 }));
    // Without one of the two others there is a majority, but not without the one that is there.
    const third = &servers[other.id % 3];
    third.transport.stop();
    try there_wait(leader, third.id, false);
    try testing.expectError(error.NoMajority, leader.change(.{ .remove = other.id }));
    try third.transport.start(&third.listener, third.host.receiver());
    try there_wait(leader, third.id, true);
}

fn there_wait(leader: *Server, id: u32, is_there: bool) !void {
    const start_ms = socket.now_ms(io);
    while (socket.now_ms(io) - start_ms < 20_000) : (try socket.timeout_of(5).sleep(io)) {
        var buffer: group_module.OthersBuffer = undefined;
        for (leader.group.others(&buffer)) |*other| {
            if (other.node.id == id and other.is_there == is_there) return;
        }
    }
    return error.TestOtherNotSeen;
}

test "group: a server goes by the list that it was first started with" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var nodes = try Nodes.parse(gpa, "1=a:1,2=b:1");
    defer nodes.deinit(gpa);
    var other = try Nodes.parse(gpa, "1=a:1");
    defer other.deinit(gpa);
    for ([_]*const Nodes{ &nodes, &other }) |told| {
        var first = try group_module.first_nodes(gpa, io, tmp.dir, 1, told);
        defer first.deinit(gpa);
        try testing.expectEqual(2, first.len);
    }
    const another = group_module.first_nodes(gpa, io, tmp.dir, 2, &nodes);
    try testing.expectError(error.AnotherNode, another);
    try tmp.dir.writeFile(io, .{ .sub_path = "server", .data = "1 2=" });
    const damaged = group_module.first_nodes(gpa, io, tmp.dir, 1, &nodes);
    try testing.expectError(error.InvalidNodes, damaged);
}

test "group: a list that no server can start with" {
    for ([_]struct { []const u8, ?group_module.FirstError }{
        .{ "1=a:1,2=b:1", null },
        .{ "+1=a:1,2=b:1", null },
        .{ "2=b:1", error.NodeMissing },
        .{ "1=a:1,+2=b:1", error.NodeNotMember },
        .{ "1=a:1,-2=b:1", error.NodeNotMember },
        .{ "+1=a:1", error.NoMember },
    }) |case| {
        var nodes = try Nodes.parse(gpa, case[0]);
        defer nodes.deinit(gpa);
        const result = group_module.first_check(&nodes, 1);
        if (case[1]) |want| {
            try testing.expectError(want, result);
        } else try testing.expectEqual(1, (try result).id);
    }
}
