//! Runs `examples/journal.zig` as three processes and kills the one that leads, 100 times, while
//! clients write. In the end all three have the same lines, among them every one that a client was
//! told is safe, once and in order, and none that one was told is lost.
//!
//!     journal-kill JOURNAL ahead|behind|own-disk [KILLS]
//!
//! `ahead` is a journal that adds a line before it appends it (`--ahead yes`). It tells the writers
//! which line of the journal theirs is, and that has to stay true too. `own-disk` is one that starts
//! again from a file of its own (`--own-disk yes`).
//!
//! Snapshots come every 64 entries, and now and then a node stays away for so long that it can only
//! go on from a snapshot of another one.
//!
//! `kill -9` leaves what a process has written with the system, so this is about processes that die
//! in the middle of anything, and about elections. Power cuts are for `disk_log_power_test.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const nodes_count = 3;
const writers_count = 6;
/// Entries of the log between two snapshots.
const snapshot_every = "64";
/// So many lines are in more entries than the log keeps, for each writer waits for one line before
/// it sends the next.
const lines_away = (64 + 64 / 4 + 1) * writers_count;
/// Longest that anything may take that has to happen.
const patience_ms = 30_000;

const Mode = enum { ahead, behind, @"own-disk" };

const Node = struct {
    number: u32,
    dir: []const u8,
    address: Io.net.IpAddress,
    argv: []const []const u8,
    child: ?std.process.Child = null,
};

const Cluster = struct {
    io: Io,
    gpa: Allocator,
    nodes: [nodes_count]Node,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Lines that are safe, of all writers.
    safe: std.atomic.Value(u64) = .init(0),

    fn start(cluster: *Cluster, node: *Node) !void {
        std.debug.assert(node.child == null);
        node.child = try std.process.spawn(cluster.io, .{ .argv = node.argv, .stdin = .ignore });
    }

    fn kill(cluster: *Cluster, node: *Node) !void {
        const child = &node.child.?;
        try std.posix.kill(child.id.?, .KILL);
        const term = try child.wait(cluster.io);
        node.child = null;
        if (term != .signal) return error.NodeEndedByItself;
    }

    /// The node that says that it leads.
    fn leader_wait(cluster: *Cluster) !*Node {
        const start_ms = now_ms(cluster.io);
        while (now_ms(cluster.io) - start_ms < patience_ms) {
            for (&cluster.nodes) |*node| {
                var client: Client = undefined;
                client.open(cluster.io, node) catch continue;
                defer client.close();
                const line = client.ask("status") catch continue;
                if (std.mem.startsWith(u8, line, "leader")) return node;
            }
            try cluster.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.NoLeader;
    }

    /// Waits until `node` has gone on from the snapshot of another one.
    fn restored_wait(cluster: *Cluster, node: *const Node) !void {
        const start_ms = now_ms(cluster.io);
        while (now_ms(cluster.io) - start_ms < patience_ms) {
            try cluster.io.sleep(.fromMilliseconds(5), .awake);
            var client: Client = undefined;
            client.open(cluster.io, node) catch continue;
            defer client.close();
            const line = client.ask("status") catch continue;
            if (!std.mem.endsWith(u8, line, " restored=0")) return;
        }
        return error.NothingRestored;
    }

    fn safe_wait(cluster: *Cluster, more: u64) !void {
        const until = cluster.safe.load(.monotonic) + more;
        const start_ms = now_ms(cluster.io);
        while (cluster.safe.load(.monotonic) < until) {
            if (now_ms(cluster.io) - start_ms > patience_ms) return error.NoProgress;
            try cluster.io.sleep(.fromMilliseconds(2), .awake);
        }
    }
};

fn now_ms(io: Io) u64 {
    return @intCast(Io.Clock.awake.now(io).toMilliseconds());
}

const Client = struct {
    io: Io,
    stream: Io.net.Stream,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    read_buffer: [8192]u8,
    write_buffer: [256]u8,

    fn open(client: *Client, io: Io, node: *const Node) !void {
        client.io = io;
        client.stream = try node.address.connect(io, .{ .mode = .stream });
        client.reader = client.stream.reader(io, &client.read_buffer);
        client.writer = client.stream.writer(io, &client.write_buffer);
    }

    fn close(client: *Client) void {
        client.stream.close(client.io);
    }

    fn ask(client: *Client, question: []const u8) ![]const u8 {
        try client.writer.interface.print("{s}\n", .{question});
        try client.writer.interface.flush();
        return client.line();
    }

    fn line(client: *Client) ![]const u8 {
        const found = try client.reader.interface.takeDelimiterInclusive('\n');
        return found[0 .. found.len - 1];
    }
};

/// A client that writes one line after the other, `w<writer>-<number>`.
const Writer = struct {
    number: usize,
    lines: u32 = 0,
    /// What became of each line, as far as it was told.
    fates: std.ArrayList(Fate) = .empty,

    const Fate = union(enum) {
        /// Which line of the journal it is, or zero if that was not told.
        safe: u64,
        lost,
        unknown,
    };

    fn run(writer: *Writer, cluster: *Cluster) !void {
        const io = cluster.io;
        var at = writer.number % nodes_count;
        while (!cluster.stopping.load(.monotonic)) {
            writer.write_to(cluster, &cluster.nodes[at]) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => {},
            };
            at = (at + 1) % nodes_count;
            try io.sleep(.fromMilliseconds(3), .awake);
        }
    }

    /// Writes to `node` until it does not take a line.
    fn write_to(writer: *Writer, cluster: *Cluster, node: *const Node) !void {
        var client: Client = undefined;
        try client.open(cluster.io, node);
        defer client.close();
        while (!cluster.stopping.load(.monotonic)) {
            var buffer: [64]u8 = undefined;
            const text = try std.fmt.bufPrint(&buffer, "add w{d}-{d}", .{
                writer.number,
                writer.lines,
            });
            const fate: Fate = if (client.ask(text)) |said| fate: {
                if (std.mem.eql(u8, said, "ok")) break :fate .{ .safe = 0 };
                if (std.mem.startsWith(u8, said, "ok ")) {
                    break :fate .{ .safe = try std.fmt.parseInt(u64, said[3..], 10) };
                }
                if (std.mem.eql(u8, said, "error NotLeader")) return;
                if (std.mem.eql(u8, said, "error RecordLost")) break :fate .lost;
                break :fate .unknown;
            } else |_| .unknown;
            // The same line is never sent twice: nobody could say which of them came first.
            writer.lines += 1;
            try writer.fates.append(cluster.gpa, fate);
            if (fate == .unknown) return;
            if (fate == .safe) _ = cluster.safe.fetchAdd(1, .monotonic);
            try cluster.io.sleep(.fromMilliseconds(1), .awake);
        }
    }
};

fn writer_run(writer: *Writer, cluster: *Cluster) anyerror!void {
    return writer.run(cluster);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) return error.Usage;
    const mode = std.meta.stringToEnum(Mode, args[2]) orelse return error.Usage;
    const kills = if (args.len > 3) try std.fmt.parseInt(u32, args[3], 10) else 100;
    var seed: u64 = undefined;
    io.random(std.mem.asBytes(&seed));
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();

    const root = try std.fmt.allocPrint(arena, ".zig-cache/tmp/journal-{x}", .{seed});
    const cluster = try arena.create(Cluster);
    cluster.* = .{ .io = io, .gpa = init.gpa, .nodes = undefined };
    try nodes_set(cluster, arena, args[1], mode, root);
    for (&cluster.nodes) |*node| try cluster.start(node);
    defer for (&cluster.nodes) |*node| if (node.child != null) cluster.kill(node) catch {};
    errdefer std.debug.print("the logs of the nodes stay in {s}\n", .{root});

    var writers: [writers_count]Writer = undefined;
    var tasks: [writers_count]Io.Future(anyerror!void) = undefined;
    for (&writers, &tasks, 0..) |*writer, *task, number| {
        writer.* = .{ .number = number };
        task.* = try io.concurrent(writer_run, .{ writer, cluster });
    }
    defer for (&writers) |*writer| writer.fates.deinit(init.gpa);

    const start_ms = now_ms(io);
    for (0..kills) |turn| {
        try cluster.safe_wait(random.uintLessThan(u64, 40));
        const leader = try cluster.leader_wait();
        try cluster.kill(leader);
        // Now and then another one with it, so that there is no majority for a while.
        const other = &cluster.nodes[leader.number % nodes_count];
        const both = turn % 10 == 9;
        if (both) try cluster.kill(other);
        const away = turn % 10 == 4;
        if (away) {
            try cluster.safe_wait(lines_away);
        } else if (random.boolean()) {
            try io.sleep(.fromMilliseconds(@intCast(random.uintLessThan(u32, 300))), .awake);
        }
        try cluster.start(leader);
        if (both) try cluster.start(other);
        if (away) try cluster.restored_wait(leader);
    }
    try cluster.safe_wait(100);
    const lasted_ms = now_ms(io) - start_ms;
    cluster.stopping.store(true, .monotonic);
    for (&tasks) |*task| try task.await(io);
    const lines = try check(cluster, &writers);
    std.debug.print("{s}: {d} kills in {d} s: {d} lines, {d} of them known to be safe\n", .{
        args[2],
        kills,
        lasted_ms / 1000,
        lines,
        cluster.safe.load(.monotonic),
    });
    for (&cluster.nodes) |*node| try cluster.kill(node);
    try Io.Dir.cwd().deleteTree(io, root);
}

fn nodes_set(
    cluster: *Cluster,
    arena: Allocator,
    exe: []const u8,
    mode: Mode,
    root: []const u8,
) !void {
    // Ports that are free now, and with all likelihood still are when the nodes ask for them.
    var ports: [2 * nodes_count]u16 = undefined;
    var servers: [2 * nodes_count]Io.net.Server = undefined;
    for (&servers, &ports) |*server, *port| {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        server.* = try address.listen(cluster.io, .{});
        port.* = server.socket.address.getPort();
    }
    for (&servers) |*server| server.deinit(cluster.io);
    const peers = try std.fmt.allocPrint(
        arena,
        "1=127.0.0.1:{d},2=127.0.0.1:{d},3=127.0.0.1:{d}",
        .{ ports[0], ports[1], ports[2] },
    );
    for (&cluster.nodes, 1..) |*node, number| {
        const port = ports[nodes_count + number - 1];
        const dir = try std.fmt.allocPrint(arena, "{s}/{d}", .{ root, number });
        node.* = .{
            .number = @intCast(number),
            .dir = dir,
            .address = .{ .ip4 = .loopback(port) },
            .argv = try arena.dupe([]const u8, &.{
                exe,
                "--node",
                try std.fmt.allocPrint(arena, "{d}", .{number}),
                "--dir",
                dir,
                "--client",
                try std.fmt.allocPrint(arena, "127.0.0.1:{d}", .{port}),
                "--peers",
                peers,
                "--ahead",
                if (mode == .ahead) "yes" else "no",
                "--own-disk",
                if (mode == .@"own-disk") "yes" else "no",
                "--snapshot-every",
                snapshot_every,
            }),
        };
    }
}

/// The lines of a node, each ended by a newline.
fn lines_of(cluster: *Cluster, node: *const Node, question: []const u8) ![]u8 {
    var client: Client = undefined;
    try client.open(cluster.io, node);
    defer client.close();
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(cluster.gpa);
    var line = try client.ask(question);
    while (!std.mem.eql(u8, line, ".")) : (line = try client.line()) {
        if (std.mem.startsWith(u8, line, "error ")) return error.NotListed;
        try text.appendSlice(cluster.gpa, line);
        try text.append(cluster.gpa, '\n');
    }
    return text.toOwnedSlice(cluster.gpa);
}

/// All nodes have what the leader has, and that is what the writers were told. Returns how many
/// lines there are.
fn check(cluster: *Cluster, writers: []const Writer) !u64 {
    const gpa = cluster.gpa;
    const want = while (true) {
        break lines_of(cluster, try cluster.leader_wait(), "list") catch |err| switch (err) {
            error.NotListed => continue,
            else => return err,
        };
    };
    defer gpa.free(want);
    for (&cluster.nodes) |*node| {
        const start_ms = now_ms(cluster.io);
        while (true) {
            const found = try lines_of(cluster, node, "peek");
            defer gpa.free(found);
            if (std.mem.eql(u8, want, found)) break;
            if (now_ms(cluster.io) - start_ms > patience_ms) return error.NodesDiffer;
            try cluster.io.sleep(.fromMilliseconds(20), .awake);
        }
    }

    var count: u64 = 0;
    // The next line that each writer can have written.
    var next: [writers_count]u32 = @splat(0);
    var lines = std.mem.tokenizeScalar(u8, want, '\n');
    while (lines.next()) |line| : (count += 1) {
        const dash = std.mem.findScalar(u8, line, '-') orelse return error.StrangeLine;
        const writer = try std.fmt.parseInt(usize, line[1..dash], 10);
        const number = try std.fmt.parseInt(u32, line[dash + 1 ..], 10);
        if (number < next[writer]) return error.LineTwiceOrOutOfOrder;
        try missing_check(&writers[writer], next[writer], number);
        switch (writers[writer].fates.items[number]) {
            .safe => |place| if (place != 0 and place != count + 1) return error.LineMoved,
            .lost => return error.LostLineFound,
            .unknown => {},
        }
        next[writer] = number + 1;
    }
    for (writers, next) |*writer, first| try missing_check(writer, first, writer.lines);
    return count;
}

/// None of the lines from `first` to before `end` is in the journal, so none may be safe.
fn missing_check(writer: *const Writer, first: u32, end: u32) !void {
    for (writer.fates.items[first..end], first..) |fate, number| {
        if (fate != .safe) continue;
        std.debug.print("w{d}-{d} was safe and is gone\n", .{ writer.number, number });
        return error.SafeLineGone;
    }
}
