//! A journal on three machines: lines that a majority of them has on its disk (ADR-012).
//!
//!     journal --node 1 --dir data1 --client 127.0.0.1:7201 \
//!         --peers 1=127.0.0.1:7101,2=127.0.0.1:7102,3=127.0.0.1:7103
//!
//! and the same for nodes 2 and 3, each with its own directory and client port. Then, for instance
//! with `nc 127.0.0.1 7201`:
//!
//!     add buy milk    ok and the number of the line, or error and why; only the leader takes it
//!     list            all lines, then a line with a dot; only the leader knows that it has all
//!     peek            the same, of any node, as far as that one has come
//!     status          leader or not, and how many lines there are
//!
//! It is what a program has to do to be replicated: open a log, make a host and a transport, append
//! records on the leader, and apply them on all nodes.
//!
//! With `--ahead yes` the leader adds a line to its journal first, and appends what it did then. A
//! database works that way, for what a command changes is known only when it has been done. Only so
//! `add` knows the number of the line.
//!
//! With `--own-disk yes` each node keeps the journal in a file of its own as well, and starts again
//! from that. A database with more than fits into memory works that way.
//!
//! `--snapshot-every 64` takes a snapshot whenever 64 entries of the log can go.

const std = @import("std");
const builtin = @import("builtin");
const synod = @import("synod");
const synod_strata = @import("synod_strata");
const Allocator = std.mem.Allocator;
const Host = synod.host.Host;
const Io = std.Io;
const NodeId = synod.types.NodeId;
const Position = synod.host.Position;
const StateMachine = synod.interfaces.StateMachine;

const cluster_id: u64 = 0x6a6f75726e616c21;
const line_bytes_max = 4096;
const nodes_max = 5;
const limits: synod.types.Message.Limits = .{
    .entries_max = 64,
    .entry_bytes_max = 64 * 1024,
    .snapshot_bytes_max = synod.host.snapshot_bytes,
};
/// Longest text that a snapshot may say it has.
const journal_bytes_max = 1024 * 1024 * 1024;
const log_limits: synod.store.Options = .{
    .entries_max = 8 * 1024,
    .data_bytes_max = 16 * 1024 * 1024,
    .snapshot_bytes_max = limits.snapshot_bytes_max,
};

/// The state of a node: all lines, in the order of the log.
const Journal = struct {
    io: Io,
    gpa: Allocator,
    /// The host takes it while it applies records, and the clients while they read or are ahead.
    mutex: Io.Mutex = .init,
    text: std.ArrayList(u8) = .empty,
    count: u64 = 0,
    /// How often it has started again from a snapshot since the node runs.
    restored: u64 = 0,
    own_disk: ?OwnDisk = null,

    const vtable: synod.host.Application.VTable = .{
        .enter = enter,
        .leave = leave,
        .apply = apply,
        .hold = hold,
        .restore = restore,
    };
    const vtable_own_disk: synod.host.Application.VTable = .{
        .enter = enter,
        .leave = leave,
        .apply = apply,
        .hold = hold,
        .restore = restore,
        .keep = .{ .has = has, .sync = sync },
    };

    fn application(journal: *Journal) synod.host.Application {
        const own = journal.own_disk != null;
        return .{ .ptr = journal, .vtable = if (own) &vtable_own_disk else &vtable };
    }

    fn has(ptr: *anyopaque) Position {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        return journal.own_disk.?.at;
    }

    fn sync(ptr: *anyopaque) (StateMachine.ApplyError || Io.Cancelable)!void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        journal.own_disk.?.file.sync(journal.io) catch |err| {
            return if (err == error.Canceled) error.Canceled else error.StateMachineFailed;
        };
    }

    fn enter(ptr: *anyopaque) void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        journal.mutex.lockUncancelable(journal.io);
    }

    fn leave(ptr: *anyopaque) void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        journal.mutex.unlock(journal.io);
    }

    fn apply(ptr: *anyopaque, record: []const u8, at: Position) StateMachine.ApplyError!void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        journal.add(record) catch return error.StateMachineFailed;
        const own = &(journal.own_disk orelse return);
        own.put(journal.io, .{ .at = at, .len = record.len, .lines = 1 }, record) catch
            return error.StateMachineFailed;
    }

    /// Precondition: `mutex` held.
    fn add(journal: *Journal, line: []const u8) Allocator.Error!void {
        const text = &journal.text;
        try text.ensureUnusedCapacity(journal.gpa, line.len + 1);
        text.appendSliceAssumeCapacity(line);
        text.appendAssumeCapacity('\n');
        journal.count += 1;
    }

    /// A copy, which is written into a snapshot while more lines are added here.
    const Copy = struct {
        gpa: Allocator,
        count: u64,
        text: []u8,

        fn write(ptr: *anyopaque, writer: *Io.Writer) Io.Writer.Error!void {
            const copied: *const Copy = @ptrCast(@alignCast(ptr));
            try writer.writeInt(u64, copied.count, .little);
            try writer.writeInt(u64, copied.text.len, .little);
            try writer.writeAll(copied.text);
        }

        fn release(ptr: *anyopaque) void {
            const copied: *Copy = @ptrCast(@alignCast(ptr));
            copied.gpa.free(copied.text);
            copied.gpa.destroy(copied);
        }
    };

    fn hold(ptr: *anyopaque) StateMachine.ApplyError!synod.host.Application.Held {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        const gpa = journal.gpa;
        const copied = gpa.create(Copy) catch return error.StateMachineFailed;
        errdefer gpa.destroy(copied);
        const text = gpa.dupe(u8, journal.text.items) catch return error.StateMachineFailed;
        copied.* = .{ .gpa = gpa, .count = journal.count, .text = text };
        return .{ .ptr = copied, .vtable = &.{ .write = Copy.write, .release = Copy.release } };
    }

    fn restore(
        ptr: *anyopaque,
        from: ?*Io.Reader,
        at: Position,
    ) StateMachine.RestoreError!void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        journal.count = 0;
        journal.text.clearRetainingCapacity();
        const reader = from orelse return;
        journal.count = try reader.takeInt(u64, .little);
        const len = try reader.takeInt(u64, .little);
        if (len > journal_bytes_max) return error.StateMachineSnapshotInvalid;
        journal.text.resize(journal.gpa, @intCast(len)) catch return error.StateMachineFailed;
        try reader.readSliceAll(journal.text.items);
        journal.restored += 1;
        const own = &(journal.own_disk orelse return);
        own.clear(journal.io) catch return error.StateMachineFailed;
        const head: OwnDisk.Head = .{ .at = at, .len = len, .lines = journal.count };
        own.put(journal.io, head, journal.text.items) catch return error.StateMachineFailed;
    }
};

/// The journal in a file of its own: pieces of it, one behind the other, each with the last record
/// that is in it. What a crash has cut off at the end comes again from the log.
const OwnDisk = struct {
    file: Io.File,
    /// The last record in the file, and where that ends.
    at: Position = .zero,
    size: u64 = 0,

    const Head = struct {
        at: Position,
        /// Of the text, and how many lines there are in it. If there is one, it has no newline.
        len: u64,
        lines: u64,

        const size = 40;

        /// The last eight bytes are a checksum of the others and of the text.
        fn encode(head: Head, text: []const u8) [size]u8 {
            var bytes: [size]u8 = undefined;
            const numbers = [_]u64{ @backingInt(head.at.term), head.at.end, head.len, head.lines };
            for (numbers, 0..) |number, place| {
                std.mem.writeInt(u64, bytes[8 * place ..][0..8], number, .little);
            }
            var hash = std.hash.XxHash64.init(0);
            hash.update(bytes[0 .. size - 8]);
            hash.update(text);
            std.mem.writeInt(u64, bytes[size - 8 ..], hash.final(), .little);
            return bytes;
        }
    };

    /// Reads the file into `journal`.
    fn open(journal: *Journal, dir: Io.Dir) !OwnDisk {
        const io = journal.io;
        const gpa = journal.gpa;
        const file = try dir.createFile(io, "journal", .{ .read = true, .truncate = false });
        errdefer file.close(io);
        var own: OwnDisk = .{ .file = file };
        const bytes = try dir.readFileAlloc(io, "journal", gpa, .limited(journal_bytes_max));
        defer gpa.free(bytes);
        while (bytes.len - own.size >= Head.size) {
            const rest = bytes[@intCast(own.size)..];
            const head: Head = .{
                .at = .{
                    .term = @fromBackingInt(std.mem.readInt(u64, rest[0..8], .little)),
                    .end = std.mem.readInt(u64, rest[8..16], .little),
                },
                .len = std.mem.readInt(u64, rest[16..24], .little),
                .lines = std.mem.readInt(u64, rest[24..32], .little),
            };
            if (head.len > rest.len - Head.size) break;
            const text = rest[Head.size..][0..@intCast(head.len)];
            if (!std.mem.eql(u8, &head.encode(text), rest[0..Head.size])) break;
            try journal.text.appendSlice(gpa, text);
            const has_newline = std.mem.endsWith(u8, text, "\n");
            if (head.lines > 0 and !has_newline) try journal.text.append(gpa, '\n');
            journal.count += head.lines;
            own.at = head.at;
            own.size += Head.size + head.len;
        }
        return own;
    }

    fn put(own: *OwnDisk, io: Io, head: Head, text: []const u8) !void {
        std.debug.assert(head.at.order(own.at) == .gt);
        const bytes = head.encode(text);
        try own.file.writePositionalAll(io, &bytes, own.size);
        try own.file.writePositionalAll(io, text, own.size + Head.size);
        own.at = head.at;
        own.size += Head.size + text.len;
    }

    fn clear(own: *OwnDisk, io: Io) !void {
        try own.file.setLength(io, 0);
        own.at = .zero;
        own.size = 0;
    }
};

const Arguments = struct {
    node: NodeId,
    dir: []const u8,
    client: Io.net.IpAddress,
    voters: []NodeId,
    addresses: []synod.tcp.Address,
    ahead: bool,
    own_disk: bool,
    snapshot_every: u32,

    fn parse(arena: Allocator, args: []const []const u8) !Arguments {
        var node: ?NodeId = null;
        var dir: ?[]const u8 = null;
        var client: ?Io.net.IpAddress = null;
        var voters: std.ArrayList(NodeId) = .empty;
        var addresses: std.ArrayList(synod.tcp.Address) = .empty;
        var ahead = false;
        var own_disk = false;
        var snapshot_every: u32 = 2 * 1024;
        var at: usize = 1;
        while (at + 1 < args.len) : (at += 2) {
            const value = args[at + 1];
            if (std.mem.eql(u8, args[at], "--node")) {
                node = try node_parse(value);
            } else if (std.mem.eql(u8, args[at], "--dir")) {
                dir = value;
            } else if (std.mem.eql(u8, args[at], "--client")) {
                client = try .parseLiteral(value);
            } else if (std.mem.eql(u8, args[at], "--ahead")) {
                ahead = std.mem.eql(u8, value, "yes");
            } else if (std.mem.eql(u8, args[at], "--own-disk")) {
                own_disk = std.mem.eql(u8, value, "yes");
            } else if (std.mem.eql(u8, args[at], "--snapshot-every")) {
                snapshot_every = try std.fmt.parseInt(u32, value, 10);
                if (snapshot_every == 0 or snapshot_every > log_limits.entries_max / 2) {
                    return error.Usage;
                }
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
        // What it had too much could not be taken back from there.
        if (ahead and own_disk) return error.Usage;
        return .{
            .node = node orelse return error.Usage,
            .dir = dir orelse return error.Usage,
            .client = client orelse return error.Usage,
            .voters = voters.items,
            .addresses = addresses.items,
            .ahead = ahead,
            .own_disk = own_disk,
            .snapshot_every = snapshot_every,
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
    signals_take();

    const node = try arena.create(Node);
    node.journal = .{ .io = io, .gpa = gpa };
    defer node.journal.text.deinit(gpa);
    try Io.Dir.cwd().createDirPath(io, arguments.dir);
    var dir = try Io.Dir.cwd().openDir(io, arguments.dir, .{ .iterate = true });
    defer dir.close(io);
    const iterate: Io.Dir.CreateDirPathOpenOptions = .{ .open_options = .{ .iterate = true } };
    var log_dir = try dir.createDirPathOpen(io, "log", iterate);
    defer log_dir.close(io);
    var snapshots_dir = try dir.createDirPathOpen(io, "snapshots", iterate);
    defer snapshots_dir.close(io);
    if (arguments.own_disk) node.journal.own_disk = try .open(&node.journal, dir);
    defer if (node.journal.own_disk) |own| own.file.close(io);
    // What these directories and the file have after a power cut helps nobody if they are gone.
    try dir_sync(io, dir);
    const parent_path = std.fs.path.dirname(arguments.dir) orelse ".";
    var parent = try Io.Dir.cwd().openDir(io, parent_path, .{ .iterate = true });
    defer parent.close(io);
    try dir_sync(io, parent);
    try node.log.open(io, gpa, log_dir, .{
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
    try node.host.init(io, gpa, &options_of(&arguments), &configuration, .{
        .store = node.log.store(),
        .transport = .init(&node.transport),
        .file_transport = .init(&node.transport),
        .dir = snapshots_dir,
        .application = node.journal.application(),
    });
    defer node.host.deinit(gpa);
    node.journal.restored = 0; // Its own does not count.
    try serve(io, node, &arguments);
}

/// Whatever was made in `dir`, opened to be iterated, is there after a power cut too.
fn dir_sync(io: Io, dir: Io.Dir) !void {
    if (builtin.os.tag == .windows) return;
    const file: Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    try file.sync(io);
}

fn options_of(arguments: *const Arguments) synod.host.Options {
    return .{
        .raft = .{
            .id = arguments.node,
            .protocol_version = synod.types.protocol_version_current,
            .election_ticks = 15,
            .heartbeat_ticks = 3,
            .voters_max = nodes_max,
            .learners_max = 1,
            .inflight_max = 16,
            .log_entries_max = log_limits.entries_max,
            .log_bytes_max = log_limits.data_bytes_max,
            .snapshot_entries_min = arguments.snapshot_every,
            .snapshot_trailing = arguments.snapshot_every / 4,
            .reads_max = 16,
            .message_limits = limits,
        },
        .tick_ms = 10,
        .record_bytes_max = line_bytes_max,
        .gather_bytes_max = 1024 * 1024,
        .ahead = arguments.ahead,
    };
}

/// Runs the node until its log or its journal fails, or until a signal tells it to end.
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
    try tasks.concurrent(io, end_when_told, .{ io, node });
    try running.await(io);
}

var is_told_to_end: std.atomic.Value(bool) = .init(false);

fn signals_take() void {
    if (builtin.os.tag == .windows) return;
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = struct {
            fn note(_: std.posix.SIG) callconv(.c) void {
                is_told_to_end.store(true, .monotonic);
            }
        }.note },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.TERM, &action, null);
}

/// Another node leads first, so that the others can go on at once.
fn end_when_told(io: Io, node: *Node) Io.Cancelable!void {
    while (!is_told_to_end.load(.monotonic)) try io.sleep(.fromMilliseconds(5), .awake);
    const limit: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } };
    _ = node.host.hand_over(limit) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.HostStopped => return,
    };
    node.host.stop();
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
        const number = add(node, line[4..]) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return writer.print("error {t}\n", .{err}),
        };
        return if (number) |some| writer.print("ok {d}\n", .{some}) else writer.writeAll("ok\n");
    }
    if (std.mem.eql(u8, line, "list")) return write_all_lines(node, writer, true);
    if (std.mem.eql(u8, line, "peek")) return write_all_lines(node, writer, false);
    if (std.mem.eql(u8, line, "status")) {
        const status = node.host.status_now();
        node.journal.mutex.lockUncancelable(node.journal.io);
        const restored = node.journal.restored;
        node.journal.mutex.unlock(node.journal.io);
        return writer.print("{s} term={d} leader={d} applied={d} last={d} restored={d}\n", .{
            if (status.ready) "leader" else "follower",
            @backingInt(status.node.term),
            @backingInt(status.node.leader),
            @backingInt(status.node.applied_index),
            @backingInt(status.node.last_index),
            restored,
        });
    }
    return writer.writeAll("error add, list, peek or status\n");
}

const patience: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };

/// Returns when a majority has the line. The number of the line, if the journal is ahead.
fn add(node: *Node, line: []const u8) !?u64 {
    const host = &node.host;
    if (!host.options.ahead) {
        try host.wait(try host.append(line), patience);
        return null;
    }
    const number, const position = while (true) {
        try host.room_wait();
        const journal = &node.journal;
        journal.mutex.lockUncancelable(journal.io);
        defer journal.mutex.unlock(journal.io);
        switch (host.admission()) {
            .admitted => {},
            .wait_for_room => continue,
            .not_leader => return error.NotLeader,
        }
        try journal.add(line);
        // What this has changed is in the log now, or will be taken back.
        break .{ journal.count, try host.append_now(line) };
    };
    try host.wait(position, patience);
    return number;
}

/// All lines. If `sure` nothing is missing that anybody was told of before, and nothing will ever
/// be taken back.
fn write_all_lines(node: *Node, writer: *Io.Writer, sure: bool) !void {
    const text = lines_copy(node, sure) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return writer.print("error {t}\n", .{err}),
    };
    defer node.journal.gpa.free(text);
    try writer.writeAll(text);
    try writer.writeAll(".\n");
}

fn lines_copy(node: *Node, sure: bool) ![]u8 {
    const host = &node.host;
    const journal = &node.journal;
    const ahead = host.options.ahead;
    // A journal that is behind has to come to what is known now. One that is ahead has all of it,
    // and perhaps more than a majority has.
    if (sure and !ahead) try host.read_barrier();
    const text, const position = copied: {
        journal.mutex.lockUncancelable(journal.io);
        defer journal.mutex.unlock(journal.io);
        const position = if (sure and ahead) try host.position_now() else null;
        break :copied .{ try journal.gpa.dupe(u8, journal.text.items), position };
    };
    errdefer journal.gpa.free(text);
    if (position) |some| {
        try host.wait(some, patience);
        try host.read_barrier();
    }
    return text;
}
