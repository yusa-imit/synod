//! A journal on three machines: lines that a majority of them has on its disk (ADR-012).
//!
//!     journal --node 1 --dir data1 --client 127.0.0.1:7201 \
//!         --peers 1=127.0.0.1:7101,2=127.0.0.1:7102,3=127.0.0.1:7103
//!
//! and the same for nodes 2 and 3, each with its own directory and client port. Then, for instance
//! with `nc 127.0.0.1 7201`:
//!
//!     add buy milk    ok, or error and why; only the leader takes it
//!     list            all lines, then a line with a dot; only the leader knows that it has all
//!     peek            the same, of any node, as far as that one has come
//!     status          leader or not, and how many lines there are
//!
//! It is what a program has to do to be replicated: open a log, make a host and a transport, append
//! records on the leader, and apply them on all nodes.

const std = @import("std");
const synod = @import("synod");
const synod_strata = @import("synod_strata");
const Allocator = std.mem.Allocator;
const Host = synod.host.Host;
const Io = std.Io;
const NodeId = synod.types.NodeId;
const StateMachine = synod.interfaces.StateMachine;

const cluster_id: u64 = 0x6a6f75726e616c21;
const line_bytes_max = 4096;
const nodes_max = 5;
const limits: synod.types.Message.Limits = .{
    .entries_max = 64,
    .entry_bytes_max = 64 * 1024,
    .snapshot_bytes_max = 8 * 1024 * 1024,
};
const log_limits: synod.store.Options = .{
    .entries_max = 8 * 1024,
    .data_bytes_max = 16 * 1024 * 1024,
    .snapshot_bytes_max = limits.snapshot_bytes_max,
};

/// The state of a node: all lines, in the order of the log.
const Journal = struct {
    io: Io,
    gpa: Allocator,
    /// `apply` runs in the task of the host, and the clients read in theirs.
    mutex: Io.Mutex = .init,
    text: std.ArrayList(u8) = .empty,
    count: u64 = 0,

    fn application(journal: *Journal) synod.host.Application {
        return .{ .ptr = journal, .vtable = &.{
            .apply = apply,
            .snapshot = snapshot,
            .restore = restore,
        } };
    }

    fn apply(ptr: *anyopaque, record: []const u8) StateMachine.ApplyError!void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        journal.mutex.lockUncancelable(journal.io);
        defer journal.mutex.unlock(journal.io);
        const text = &journal.text;
        text.ensureUnusedCapacity(journal.gpa, record.len + 1) catch
            return error.StateMachineFailed;
        text.appendSliceAssumeCapacity(record);
        text.appendAssumeCapacity('\n');
        journal.count += 1;
    }

    fn snapshot(ptr: *anyopaque, writer: *Io.Writer) StateMachine.SnapshotError!void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        journal.mutex.lockUncancelable(journal.io);
        defer journal.mutex.unlock(journal.io);
        try writer.writeInt(u64, journal.count, .little);
        try writer.writeInt(u64, journal.text.items.len, .little);
        try writer.writeAll(journal.text.items);
    }

    fn restore(ptr: *anyopaque, reader: *Io.Reader) StateMachine.RestoreError!void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        journal.mutex.lockUncancelable(journal.io);
        defer journal.mutex.unlock(journal.io);
        journal.count = try reader.takeInt(u64, .little);
        const len = try reader.takeInt(u64, .little);
        if (len > limits.snapshot_bytes_max) return error.StateMachineSnapshotInvalid;
        journal.text.resize(journal.gpa, @intCast(len)) catch return error.StateMachineFailed;
        try reader.readSliceAll(journal.text.items);
    }

    /// All lines, in memory of the caller.
    fn copy(journal: *Journal, gpa: Allocator) Allocator.Error![]u8 {
        journal.mutex.lockUncancelable(journal.io);
        defer journal.mutex.unlock(journal.io);
        return gpa.dupe(u8, journal.text.items);
    }
};

const Arguments = struct {
    node: NodeId,
    dir: []const u8,
    client: Io.net.IpAddress,
    voters: []NodeId,
    addresses: []synod.tcp.Address,

    fn parse(arena: Allocator, args: []const []const u8) !Arguments {
        var node: ?NodeId = null;
        var dir: ?[]const u8 = null;
        var client: ?Io.net.IpAddress = null;
        var voters: std.ArrayList(NodeId) = .empty;
        var addresses: std.ArrayList(synod.tcp.Address) = .empty;
        var at: usize = 1;
        while (at + 1 < args.len) : (at += 2) {
            const value = args[at + 1];
            if (std.mem.eql(u8, args[at], "--node")) {
                node = try node_parse(value);
            } else if (std.mem.eql(u8, args[at], "--dir")) {
                dir = value;
            } else if (std.mem.eql(u8, args[at], "--client")) {
                client = try .parseLiteral(value);
            } else if (std.mem.eql(u8, args[at], "--peers")) {
                var peers = std.mem.splitScalar(u8, value, ',');
                while (peers.next()) |peer| {
                    const equals = std.mem.findScalar(u8, peer, '=') orelse return error.Usage;
                    try voters.append(arena, try node_parse(peer[0..equals]));
                    try addresses.append(arena, try .parse(peer[equals + 1 ..]));
                }
            } else return error.Usage;
        }
        if (at != args.len or voters.items.len == 0) return error.Usage;
        if (voters.items.len > nodes_max) return error.Usage;
        return .{
            .node = node orelse return error.Usage,
            .dir = dir orelse return error.Usage,
            .client = client orelse return error.Usage,
            .voters = voters.items,
            .addresses = addresses.items,
        };
    }

    fn node_parse(text: []const u8) !NodeId {
        const number = try std.fmt.parseInt(u64, text, 10);
        return if (number == 0) error.Usage else @fromBackingInt(number);
    }
};

const Node = struct {
    journal: Journal,
    log: synod_strata.DiskLog,
    transport: synod.tcp.Transport,
    host: Host,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const arguments: Arguments = try .parse(arena, args);

    const node = try arena.create(Node);
    node.journal = .{ .io = io, .gpa = gpa };
    defer node.journal.text.deinit(gpa);
    try Io.Dir.cwd().createDirPath(io, arguments.dir);
    var dir = try Io.Dir.cwd().openDir(io, arguments.dir, .{ .iterate = true });
    defer dir.close(io);
    try node.log.open(io, gpa, dir, .{
        .limits = log_limits,
        .sync_policy = .full_fsync,
        .segment_bytes_max = 4 * 1024 * 1024,
    });
    defer node.log.close(gpa);

    try node.transport.init(io, gpa, &.{
        .cluster = cluster_id,
        .self = arguments.node,
        .limits = limits,
        .peers_max = @intCast(@max(1, arguments.voters.len - 1)),
        .retry_ms_max = 200,
    });
    defer node.transport.deinit(gpa);
    const configuration: synod.types.Configuration = .{
        .voters = arguments.voters,
        .voters_outgoing = &.{},
        .learners = &.{},
    };
    try configuration.validate(); // The peers have to be in order.
    try node.host.init(io, gpa, &options_of(arguments.node), &configuration, .{
        .store = node.log.store(),
        .transport = .init(&node.transport),
        .application = node.journal.application(),
    });
    defer node.host.deinit(gpa);
    try serve(io, node, &arguments);
}

fn options_of(node: NodeId) synod.host.Options {
    return .{
        .raft = .{
            .id = node,
            .protocol_version = synod.types.protocol_version_current,
            .election_ticks = 15,
            .heartbeat_ticks = 3,
            .voters_max = nodes_max,
            .learners_max = 1,
            .inflight_max = 16,
            .log_entries_max = log_limits.entries_max,
            .log_bytes_max = log_limits.data_bytes_max,
            .snapshot_entries_min = 2 * 1024,
            .snapshot_trailing = 512,
            .reads_max = 16,
            .message_limits = limits,
        },
        .tick_ms = 10,
        .record_bytes_max = line_bytes_max,
        .gather_bytes_max = 1024 * 1024,
    };
}

/// Runs the node until its log or its journal fails.
fn serve(io: Io, node: *Node, arguments: *const Arguments) !void {
    var own: ?Io.net.IpAddress = null;
    for (arguments.voters, arguments.addresses) |voter, address| {
        if (voter == arguments.node) {
            own = address.ip;
        } else {
            try node.transport.peer_set(voter, address);
        }
    }
    // A node that has been killed starts again on ports with connections of its last life. The
    // option also lets a second server share them, which does no harm here: the log is locked.
    const listen: Io.net.IpAddress.ListenOptions = .{ .reuse_address = true };
    var peers = try (own orelse return error.Usage).listen(io, listen);
    defer peers.deinit(io);
    var clients = try arguments.client.listen(io, listen);
    defer clients.deinit(io);

    var tasks: Io.Group = .init;
    defer tasks.cancel(io);
    var running = try io.concurrent(Host.run, .{&node.host});
    defer running.cancel(io) catch {};
    try node.transport.start(&peers, node.host.receiver());
    defer node.transport.stop();
    try tasks.concurrent(io, clients_accept, .{ io, &clients, node, &tasks });
    try running.await(io);
}

fn clients_accept(
    io: Io,
    server: *Io.net.Server,
    node: *Node,
    tasks: *Io.Group,
) Io.Cancelable!void {
    while (true) {
        const stream = server.accept(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                try io.sleep(.fromMilliseconds(10), .awake);
                continue;
            },
        };
        tasks.concurrent(io, client_serve, .{ io, stream, node }) catch stream.close(io);
    }
}

fn client_serve(io: Io, stream: Io.net.Stream, node: *Node) Io.Cancelable!void {
    defer stream.close(io);
    var read_buffer: [line_bytes_max + 8]u8 = undefined;
    var write_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var writer = stream.writer(io, &write_buffer);
    while (true) {
        const line = reader.interface.takeDelimiterInclusive('\n') catch return;
        answer(node, std.mem.trimEnd(u8, line, "\r\n"), &writer.interface) catch |err| {
            // The client has gone, or this task is to end.
            if (err == error.Canceled) return error.Canceled;
            return;
        };
        writer.interface.flush() catch return;
    }
}

fn answer(node: *Node, line: []const u8, writer: *Io.Writer) !void {
    if (std.mem.startsWith(u8, line, "add ")) {
        add(&node.host, line[4..]) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return writer.print("error {t}\n", .{err}),
        };
        return writer.writeAll("ok\n");
    }
    if (std.mem.eql(u8, line, "list")) {
        node.host.read_barrier() catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return writer.print("error {t}\n", .{err}),
        };
        return write_all_lines(node, writer);
    }
    if (std.mem.eql(u8, line, "peek")) return write_all_lines(node, writer);
    if (std.mem.eql(u8, line, "status")) {
        const status = node.host.status_now();
        return writer.print("{s} term={d} leader={d} applied={d} last={d}\n", .{
            if (status.ready) "leader" else "follower",
            @backingInt(status.node.term),
            @backingInt(status.node.leader),
            @backingInt(status.node.applied_index),
            @backingInt(status.node.last_index),
        });
    }
    return writer.writeAll("error add, list, peek or status\n");
}

fn add(host: *Host, line: []const u8) !void {
    const position = try host.append(line);
    return host.wait(position, .{ .duration = .{
        .raw = .fromSeconds(5),
        .clock = .awake,
    } });
}

fn write_all_lines(node: *Node, writer: *Io.Writer) !void {
    const text = node.journal.copy(node.journal.gpa) catch
        return writer.writeAll("error OutOfMemory\n");
    defer node.journal.gpa.free(text);
    try writer.writeAll(text);
    try writer.writeAll(".\n");
}
