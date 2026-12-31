//! Three servers as processes, and the network between them.

const std = @import("std");
const Wire = @import("wire.zig").Wire;

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const nodes_count = 3;
/// Longest that anything may take that has to happen.
pub const patience_ms = 40_000;

pub const Node = struct {
    number: u32,
    /// For clients.
    port: u16,
    /// For the other servers, which get there through a `Wire`.
    group_port: u16,
    argv: []const []const u8,
    child: ?std.process.Child = null,
    starts_count: u32 = 0,
    /// Has its data in `data`, and what it has said since each start: `log1`, `log2` and so on.
    dir: []const u8,
};

/// How to start one of the servers.
pub const Start = struct {
    exe: []const u8,
    /// What was on the command line after the number of turns.
    options: []const []const u8,
    number: u32,
    /// Is there, and empty before the first start.
    data_path: []const u8,
    /// All servers, itself too, where this one finds them.
    members: [nodes_count]Member,

    pub const Member = struct { number: u32, port: u16, group_port: u16 };

    /// `1=127.0.0.1:7101,2=...` with the group ports, or `1=127.0.0.1:6379@7101,2=...` with those
    /// for clients too.
    pub fn members_text(
        start: *const Start,
        arena: Allocator,
        format: enum { group, clients_and_group },
    ) Allocator.Error![]const u8 {
        var texts: [nodes_count][]const u8 = undefined;
        for (&texts, start.members) |*text, member| text.* = switch (format) {
            .group => try std.fmt.allocPrint(arena, "{d}=127.0.0.1:{d}", .{
                member.number, member.group_port,
            }),
            .clients_and_group => try std.fmt.allocPrint(arena, "{d}=127.0.0.1:{d}@{d}", .{
                member.number, member.port, member.group_port,
            }),
        };
        return std.mem.join(arena, ",", &texts);
    }
};

/// What is different from one kind of server to another.
pub const Program = struct {
    /// The command that runs a server.
    argv: *const fn (arena: Allocator, start: *const Start) Allocator.Error![]const []const u8,
    /// Whether this server says that it leads.
    leads: *const fn (cluster: *Cluster, node: *const Node) anyerror!bool,
    /// All data of a server, which is the same text for the same data.
    describe: *const fn (
        cluster: *Cluster,
        arena: Allocator,
        node: *const Node,
    ) anyerror![]const u8,
    /// What a server says about itself, for whoever has to find out why it did not go on.
    status: *const fn (cluster: *Cluster, arena: Allocator, node: *const Node) anyerror![]const u8,
    /// Wait until this server has gone on from the data of another one, if it can tell.
    restored_wait: ?*const fn (cluster: *Cluster, node: *const Node) anyerror!void = null,
    /// About how long it takes until the servers have a new leader.
    election_ms: u32,
    /// How long a client waits for a reply before it tries another server, and how long when each
    /// message takes `slow_ms`.
    reply_timeout_ms: u32 = 300,
    reply_timeout_slow_ms: u32 = 300,
};

pub const Cluster = struct {
    io: Io,
    gpa: Allocator,
    program: *const Program,
    reply_timeout_ms: u32,
    nodes: [nodes_count]Node = undefined,
    /// From the first one to the second.
    wires: [nodes_count][nodes_count]Wire = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    /// The number of a server that no client may go to, or zero.
    avoided: std.atomic.Value(u32) = .init(0),
    /// How often a client was told that something is done.
    done_count: std.atomic.Value(u64) = .init(0),
    /// How long it took all in all until another server led, after one was told to end.
    leaderless_ms: u64 = 0,

    /// Give each server a directory in `root` and its ports. None is started yet.
    pub fn prepare(
        cluster: *Cluster,
        arena: Allocator,
        exe: []const u8,
        options: []const []const u8,
        root: []const u8,
    ) !void {
        const io = cluster.io;
        // Ports that are free now, and with all likelihood still are when the servers ask for them.
        var listeners: [2 * nodes_count]Io.net.Server = undefined;
        for (&listeners) |*listener| listener.* = try server_listen(io);
        for (&cluster.nodes, 0..) |*node, index| node.* = .{
            .number = @intCast(index + 1),
            .port = listeners[2 * index].socket.address.getPort(),
            .group_port = listeners[2 * index + 1].socket.address.getPort(),
            .argv = undefined,
            .dir = try std.fmt.allocPrint(arena, "{s}/{d}", .{ root, index + 1 }),
        };
        for (0..nodes_count) |from| for (0..nodes_count) |to| if (from != to) {
            const back = &cluster.wires[to][from];
            cluster.wires[from][to] = try .init(io, cluster.nodes[to].group_port, back);
        };
        for (&listeners) |*listener| listener.deinit(io);
        for (&cluster.nodes, 0..) |*node, index| {
            var start_with: Start = .{
                .exe = exe,
                .options = options,
                .number = node.number,
                .data_path = try std.fmt.allocPrint(arena, "{s}/data", .{node.dir}),
                .members = undefined,
            };
            try Io.Dir.cwd().createDirPath(io, start_with.data_path);
            for (&start_with.members, &cluster.nodes, 0..) |*member, *other, at| member.* = .{
                .number = other.number,
                .port = other.port,
                .group_port = if (at == index)
                    other.group_port
                else
                    cluster.wires[index][at].port(),
            };
            node.argv = try cluster.program.argv(arena, &start_with);
        }
    }

    pub fn start(cluster: *Cluster, node: *Node) !void {
        std.debug.assert(node.child == null);
        node.starts_count += 1;
        var buffer: [128]u8 = undefined;
        const path = try log_path(node, &buffer);
        const log = try Io.Dir.cwd().createFile(cluster.io, path, .{});
        defer log.close(cluster.io);
        node.child = try std.process.spawn(cluster.io, .{
            .argv = node.argv,
            .stdin = .pipe,
            .stdout = .{ .file = log },
            .stderr = .{ .file = log },
        });
    }

    fn log_path(node: *const Node, buffer: []u8) ![]const u8 {
        return std.fmt.bufPrint(buffer, "{s}/log{d}", .{ node.dir, node.starts_count });
    }

    /// Print what all servers have said last, and what they say now.
    pub fn status_print(cluster: *Cluster) void {
        for (&cluster.nodes) |*node| {
            say(cluster.io, "server {d}:\n", .{node.number});
            cluster.node_print(node) catch |err| say(cluster.io, "  {t}\n", .{err});
        }
    }

    fn node_print(cluster: *Cluster, node: *const Node) !void {
        var arena_state: std.heap.ArenaAllocator = .init(cluster.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var path_buffer: [128]u8 = undefined;
        const path = try log_path(node, &path_buffer);
        const log = try Io.Dir.cwd().readFileAlloc(cluster.io, path, arena, .limited(1 << 26));
        say(cluster.io, "{s}\n", .{log[log.len -| 8192..]});
        if (node.child == null) return;
        say(cluster.io, "{s}\n", .{try cluster.program.status(cluster, arena, node)});
    }

    pub fn signal(node: *Node, what: std.posix.SIG) !void {
        try std.posix.kill(node.child.?.id.?, what);
    }

    pub fn kill(cluster: *Cluster, node: *Node) !void {
        try signal(node, .KILL);
        const term = try node.child.?.wait(cluster.io);
        node.child = null;
        if (term != .signal) return error.ServerEndedByItself;
    }

    /// Wait until `node`, which was told to end, has done so.
    pub fn end_wait(cluster: *Cluster, node: *Node) !void {
        const term = try node.child.?.wait(cluster.io);
        node.child = null;
        if (term != .exited or term.exited != 0) return error.ServerFailedToEnd;
    }

    /// End all of `nodes` at the same moment, and leave them with what their disks may have then.
    /// They have to be programs that `power.run` runs.
    pub fn power_cut(cluster: *Cluster, nodes: []const *Node, random: std.Random) !void {
        for (nodes) |node| {
            var buffer: [32]u8 = undefined;
            const line = try std.fmt.bufPrint(&buffer, "{d}\n", .{random.int(u64)});
            try node.child.?.stdin.?.writeStreamingAll(cluster.io, line);
        }
        for (nodes) |node| {
            const term = try node.child.?.wait(cluster.io);
            node.child = null;
            if (term != .exited or term.exited != 0) return error.ServerEndedByItself;
            const dir = try Io.Dir.cwd().openDir(cluster.io, node.dir, .{});
            defer dir.close(cluster.io);
            try dir.deleteTree(cluster.io, "data");
            try dir.rename("next/data", dir, "data", cluster.io);
        }
    }

    /// Whether nothing goes from `node` to the others, and nothing from them to it.
    pub fn cut(cluster: *Cluster, node: *const Node, from: bool, to: bool) void {
        const at = node.number - 1;
        for (0..nodes_count) |other| if (other != at) {
            cluster.wires[at][other].is_cut.store(from, .monotonic);
            cluster.wires[other][at].is_cut.store(to, .monotonic);
        };
    }

    /// The server that says that it leads. `other_than` does not count.
    pub fn leader_wait(cluster: *Cluster, other_than: ?*const Node) !*Node {
        const start_ms = now_ms(cluster.io);
        while (now_ms(cluster.io) - start_ms < patience_ms) {
            for (&cluster.nodes) |*node| {
                if (node == other_than or node.child == null) continue;
                if (cluster.program.leads(cluster, node) catch false) return node;
            }
            try cluster.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.NoLeader;
    }

    /// Wait until the clients were told `count` times more that something is done.
    pub fn done_wait(cluster: *Cluster, count: u64) !void {
        const until = cluster.done_count.load(.monotonic) + count;
        const start_ms = now_ms(cluster.io);
        while (cluster.done_count.load(.monotonic) < until) {
            if (now_ms(cluster.io) - start_ms > patience_ms) return error.NoProgress;
            // A client has found something wrong.
            if (cluster.stopping.load(.monotonic)) return error.Stopped;
            try cluster.io.sleep(.fromMilliseconds(2), .awake);
        }
    }

    /// Whether clients still have something to do.
    pub fn goes_on(cluster: *const Cluster) bool {
        return !cluster.stopping.load(.monotonic);
    }
};

/// For whoever has started the test.
pub fn say(io: Io, comptime format: []const u8, values: anytype) void {
    var buffer: [512]u8 = undefined;
    var writer = Io.File.stderr().writerStreaming(io, &buffer);
    writer.interface.print(format, values) catch return;
    writer.interface.flush() catch return;
}

pub fn now_ms(io: Io) u64 {
    return @intCast(Io.Clock.awake.now(io).toMilliseconds());
}

/// At a port that the system does not give to clients. Otherwise one of them could have it while a
/// server is not there, which could not come back then.
pub fn server_listen(io: Io) !Io.net.Server {
    while (true) {
        var number: u16 = undefined;
        io.random(std.mem.asBytes(&number));
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(20_000 + number % 12_000) };
        return address.listen(io, .{}) catch |err| {
            if (err == error.AddressInUse) continue;
            return err;
        };
    }
}
