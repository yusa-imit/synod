//! Runs `examples/journal.zig` as three processes and stops the one that leads again and again,
//! while clients write and read (`synod_failures`). In the end all three have the same lines, among
//! them every one that a client was told is safe, once and in order, and none that one was told is
//! lost.
//!
//!     journal-failures JOURNAL kill|freeze|cut|slow [TURNS [ahead|behind|own-disk]]
//!     journal-failures JOURNAL-POWER power [TURNS [ahead|behind|own-disk]]
//!
//! `ahead` is a journal that adds a line before it appends it (`--ahead yes`). It tells the writers
//! which line of the journal theirs is, and that has to stay true too. `own-disk` is one that starts
//! again from a file of its own (`--own-disk yes`).
//!
//! Snapshots come every 64 entries, and now and then a node stays away for so long that it can only
//! go on from a snapshot of another one.

const std = @import("std");
const failures = @import("synod_failures");
const Allocator = std.mem.Allocator;
const Cluster = failures.Cluster;
const Connection = failures.Connection;
const Io = std.Io;
const Node = failures.Node;
const nodes_count = failures.nodes_count;

const writers_count = 6;
const readers_count = 2;
/// Entries of the log between two snapshots.
const snapshot_every = "64";
/// So many lines are in more entries than the log keeps, for each writer waits for one line before
/// it sends the next.
const lines_away = (64 + 64 / 4 + 1) * writers_count;

const program: failures.Program = .{
    .argv = argv_of,
    .leads = leads,
    .describe = describe,
    .status = status,
    .restored_wait = restored_wait,
    .election_ms = 150,
    .reply_timeout_slow_ms = 1000,
};

pub fn main(init: std.process.Init) !void {
    return failures.run(Work, &program, init);
}

fn argv_of(arena: Allocator, start: *const failures.Start) Allocator.Error![]const []const u8 {
    const mode = if (start.options.len > 0) start.options[0] else "behind";
    const client = start.members[start.number - 1].port;
    return arena.dupe([]const u8, &.{
        start.exe,
        "--node",
        try std.fmt.allocPrint(arena, "{d}", .{start.number}),
        "--dir",
        start.data_path,
        "--client",
        try std.fmt.allocPrint(arena, "127.0.0.1:{d}", .{client}),
        "--peers",
        try start.members_text(arena, .group),
        "--ahead",
        if (std.mem.eql(u8, mode, "ahead")) "yes" else "no",
        "--own-disk",
        if (std.mem.eql(u8, mode, "own-disk")) "yes" else "no",
        "--snapshot-every",
        snapshot_every,
    });
}

const Client = struct {
    connection: Connection,

    fn open(cluster: *Cluster, node: *const Node) !Client {
        const timeout_ms = cluster.reply_timeout_ms;
        return .{ .connection = try .open(cluster.gpa, cluster.io, node.port, timeout_ms) };
    }

    fn close(client: *Client) void {
        client.connection.close();
    }

    /// The first line of the answer, valid until the next one.
    fn ask(client: *Client, question: []const u8) ![]const u8 {
        try client.connection.send(question);
        try client.connection.send("\n");
        return client.line();
    }

    fn line(client: *Client) ![]const u8 {
        const deadline = client.connection.deadline();
        while (true) {
            const arrived = client.connection.arrived();
            if (std.mem.findScalar(u8, arrived, '\n')) |len| {
                client.connection.take(len + 1);
                return arrived[0..len];
            }
            try client.connection.more(deadline);
        }
    }

    /// All lines of the answer, each ended by a newline, without the dot after them.
    fn lines(client: *Client, arena: Allocator, question: []const u8) ![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        var next = try client.ask(question);
        while (!std.mem.eql(u8, next, ".")) : (next = try client.line()) {
            if (std.mem.startsWith(u8, next, "error ")) return error.NotListed;
            try text.appendSlice(arena, next);
            try text.append(arena, '\n');
        }
        return text.items;
    }
};

fn leads(cluster: *Cluster, node: *const Node) !bool {
    var client: Client = try .open(cluster, node);
    defer client.close();
    return std.mem.startsWith(u8, try client.ask("status"), "leader");
}

fn status(cluster: *Cluster, arena: Allocator, node: *const Node) ![]const u8 {
    var client: Client = try .open(cluster, node);
    defer client.close();
    return arena.dupe(u8, try client.ask("status"));
}

fn describe(cluster: *Cluster, arena: Allocator, node: *const Node) ![]const u8 {
    var client: Client = try .open(cluster, node);
    defer client.close();
    return client.lines(arena, "peek");
}

/// Waits until `node` has gone on from the snapshot of another one.
fn restored_wait(cluster: *Cluster, node: *const Node) !void {
    var waited_ms: u32 = 0;
    while (waited_ms < failures.patience_ms) : (waited_ms += 5) {
        try cluster.io.sleep(.fromMilliseconds(5), .awake);
        var client: Client = Client.open(cluster, node) catch continue;
        defer client.close();
        const line = client.ask("status") catch continue;
        if (!std.mem.endsWith(u8, line, " restored=0")) return;
    }
    return error.NothingRestored;
}

/// What became of a line, as far as its writer was told.
const Fate = union(enum) {
    /// Which line of the journal it is, or zero if that was not told.
    safe: u64,
    lost,
    unknown,
};

/// Of a client that writes one line after the other, `w<writer>-<number>`.
const Fates = std.ArrayList(Fate);

const Work = struct {
    cluster: *Cluster,
    fates: [writers_count]Fates = @splat(.empty),

    pub const clients_count = writers_count + readers_count;

    pub fn init(cluster: *Cluster) Work {
        return .{ .cluster = cluster };
    }

    pub fn deinit(work: *Work) void {
        for (&work.fates) |*fates| fates.deinit(work.cluster.gpa);
    }

    pub fn prepare(_: *Work) !void {}

    pub fn run(work: *Work, number: usize) !void {
        const cluster = work.cluster;
        var at = number % nodes_count;
        while (cluster.goes_on()) {
            const node = &cluster.nodes[at];
            at = (at + 1) % nodes_count;
            if (node.number != cluster.avoided.load(.monotonic)) {
                const result = if (number < writers_count)
                    work.write_to(node, number)
                else
                    work.read_from(node);
                result catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled, error.OldValueRead => return err,
                    else => {},
                };
            }
            try cluster.io.sleep(.fromMilliseconds(3), .awake);
        }
    }

    /// Writes to `node` until it does not take a line.
    fn write_to(work: *Work, node: *const Node, writer: usize) !void {
        const cluster = work.cluster;
        const fates = &work.fates[writer];
        var client: Client = try .open(cluster, node);
        defer client.close();
        while (cluster.goes_on() and node.number != cluster.avoided.load(.monotonic)) {
            var buffer: [64]u8 = undefined;
            const text = try std.fmt.bufPrint(&buffer, "add w{d}-{d}", .{
                writer, fates.items.len,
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
            try fates.append(cluster.gpa, fate);
            if (fate == .unknown) return;
            if (fate == .safe) _ = cluster.done_count.fetchAdd(1, .monotonic);
            try cluster.io.sleep(.fromMilliseconds(1), .awake);
        }
    }

    /// Whoever leads, or thinks that it does, has at least as many lines as were safe before.
    fn read_from(work: *Work, node: *const Node) !void {
        const cluster = work.cluster;
        var arena_state: std.heap.ArenaAllocator = .init(cluster.gpa);
        defer arena_state.deinit();
        var client: Client = try .open(cluster, node);
        defer client.close();
        const safe_count = cluster.done_count.load(.monotonic);
        const text = try client.lines(arena_state.allocator(), "list");
        if (std.mem.countScalar(u8, text, '\n') < safe_count) return error.OldValueRead;
        try cluster.io.sleep(.fromMilliseconds(20), .awake);
    }

    pub fn fill(work: *Work) !void {
        return work.cluster.done_wait(lines_away);
    }

    /// The journal has what the writers were told.
    pub fn check(work: *Work) !void {
        const cluster = work.cluster;
        var arena_state: std.heap.ArenaAllocator = .init(cluster.gpa);
        defer arena_state.deinit();
        const text = while (true) {
            var client: Client = Client.open(cluster, try cluster.leader_wait(null)) catch continue;
            defer client.close();
            break client.lines(arena_state.allocator(), "list") catch continue;
        };
        var count: u64 = 0;
        // The next line that each writer can have written.
        var next: [writers_count]usize = @splat(0);
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| : (count += 1) {
            const dash = std.mem.findScalar(u8, line, '-') orelse return error.StrangeLine;
            const writer = try std.fmt.parseInt(usize, line[1..dash], 10);
            const number = try std.fmt.parseInt(usize, line[dash + 1 ..], 10);
            if (number < next[writer]) return error.LineTwiceOrOutOfOrder;
            try work.missing_check(writer, next[writer], number);
            switch (work.fates[writer].items[number]) {
                .safe => |place| if (place != 0 and place != count + 1) return error.LineMoved,
                .lost => return error.LostLineFound,
                .unknown => {},
            }
            next[writer] = number + 1;
        }
        for (next, 0..) |first, writer| {
            try work.missing_check(writer, first, work.fates[writer].items.len);
        }
    }

    /// None of the lines from `first` to before `end` is in the journal, so none may be safe.
    fn missing_check(work: *const Work, writer: usize, first: usize, end: usize) !void {
        for (work.fates[writer].items[first..end], first..) |fate, number| {
            if (fate != .safe) continue;
            std.debug.print("w{d}-{d} was safe and is gone\n", .{ writer, number });
            return error.SafeLineGone;
        }
    }
};
