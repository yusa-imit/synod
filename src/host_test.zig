//! Tests of `host.zig`: a cluster whose hosts take their turns in one task, in an order that a seed
//! decides, and one that runs for real.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const host_module = @import("host.zig");
const interfaces = @import("interfaces.zig");
const raft = @import("raft.zig");
const socket = @import("tcp/socket.zig");
const store_module = @import("store.zig");
const tcp = @import("tcp.zig");
const types = @import("types.zig");
const waiting = @import("host/waiting.zig");
const wire = @import("wire.zig");

const Host = host_module.Host;
const Message = types.Message;
const NodeId = types.NodeId;
const Position = host_module.Position;
const StateMachine = interfaces.StateMachine;

const gpa = testing.allocator;
const io = testing.io;
const nodes_count = 3;
const voters = [nodes_count]NodeId{ node_of(1), node_of(2), node_of(3) };
const configuration: types.Configuration = .{
    .voters = &voters,
    .voters_outgoing = &.{},
    .learners = &.{},
};

fn node_of(number: u64) NodeId {
    return @fromBackingInt(number);
}

/// Keeps every record. The first 8 bytes of one are its number.
const Journal = struct {
    numbers: std.ArrayList(u64) = .empty,
    /// Of all bytes of all records.
    sum: u64 = 0,

    fn deinit(journal: *Journal) void {
        journal.numbers.deinit(gpa);
    }

    fn application(journal: *Journal) host_module.Application {
        return .{ .ptr = journal, .vtable = &.{
            .apply = apply,
            .snapshot = snapshot,
            .restore = restore,
        } };
    }

    fn apply(ptr: *anyopaque, record: []const u8) StateMachine.ApplyError!void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        const number = std.mem.readInt(u64, record[0..8], .little);
        journal.numbers.append(gpa, number) catch return error.StateMachineFailed;
        journal.sum = std.hash.XxHash64.hash(journal.sum, record);
    }

    fn snapshot(ptr: *anyopaque, writer: *std.Io.Writer) StateMachine.SnapshotError!void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        try writer.writeInt(u64, journal.sum, .little);
        try writer.writeInt(u64, journal.numbers.items.len, .little);
        for (journal.numbers.items) |number| try writer.writeInt(u64, number, .little);
    }

    fn restore(ptr: *anyopaque, reader: *std.Io.Reader) StateMachine.RestoreError!void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        journal.sum = try reader.takeInt(u64, .little);
        const count = try reader.takeInt(u64, .little);
        journal.numbers.clearRetainingCapacity();
        for (0..@intCast(count)) |_| {
            const number = try reader.takeInt(u64, .little);
            journal.numbers.append(gpa, number) catch return error.StateMachineFailed;
        }
    }
};

fn options_of(id: u64) host_module.Options {
    return .{
        .raft = .{
            .id = node_of(id),
            .protocol_version = types.protocol_version_current,
            .election_ticks = 10,
            .heartbeat_ticks = 2,
            .voters_max = 3,
            .learners_max = 1,
            .inflight_max = 4,
            .log_entries_max = 64,
            .log_bytes_max = 4096,
            .snapshot_entries_min = 12,
            .snapshot_trailing = 4,
            .reads_max = 4,
            .message_limits = .{
                .entries_max = 4,
                .entry_bytes_max = 64,
                .snapshot_bytes_max = 64 * 1024,
            },
        },
        .tick_ms = 10,
        .record_bytes_max = 150,
        .gather_bytes_max = 400,
    };
}

const store_options: store_module.Options = .{
    .entries_max = 64,
    .data_bytes_max = 4096,
    .snapshot_bytes_max = 64 * 1024,
};

/// A cluster in one task. Messages wait in a queue until the test delivers or loses them.
const Table = struct {
    prng: std.Random.DefaultPrng,
    now_ms_: u64 = 1,
    seats: [nodes_count]Seat = undefined,
    queue: std.ArrayList([]u8) = .empty,
    /// The node that nothing reaches and that reaches nobody, or 0.
    cut_off: u64 = 0,
    number_next: u64 = 1,
    appended: std.ArrayList(Appended) = .empty,
    reads: std.ArrayList(*Read) = .empty,
    reads_done: u64 = 0,

    /// A read that waits. The journal of its node has to be `len_min` long when it is over: some
    /// node had applied that many records when it began.
    const Read = struct { waiter: waiting.Waiter, seat: usize, len_min: usize };

    const Seat = struct {
        table: *Table,
        id: u64,
        store: store_module.MemoryStore,
        journal: Journal,
        host: Host,
        /// Grows when the node starts again: it knows nothing of its positions then.
        life: u32,

        pub fn send(seat: *Seat, message: *const Message) void {
            const frame = gpa.alloc(u8, wire.frame_size(message)) catch return;
            _ = wire.encode(message, frame);
            seat.table.queue.append(gpa, frame) catch gpa.free(frame);
        }
    };

    const Appended = struct {
        number: u64,
        seat: usize,
        life: u32,
        position: Position,
        outcome: ?waiting.Outcome = null,
    };

    pub fn now_ms(table: *Table) u64 {
        return table.now_ms_;
    }

    pub fn next_u64(table: *Table) u64 {
        return table.prng.random().int(u64);
    }

    fn init(table: *Table, seed: u64) !void {
        table.* = .{ .prng = .init(seed) };
        for (&table.seats, 1..) |*seat, id| {
            seat.* = .{
                .table = table,
                .id = id,
                .store = undefined,
                .journal = .{},
                .host = undefined,
                .life = 0,
            };
            try seat.store.init(gpa, store_options);
            try table.seat_start(seat);
        }
    }

    fn seat_start(table: *Table, seat: *Seat) !void {
        var options = options_of(seat.id);
        options.clock = .init(table);
        options.rng = .init(table);
        seat.life += 1;
        try seat.host.init(io, gpa, &options, &configuration, .{
            .store = .init(&seat.store),
            .transport = .init(seat),
            .application = seat.journal.application(),
        });
    }

    fn deinit(table: *Table) void {
        for (&table.seats) |*seat| {
            seat.host.close();
            seat.host.deinit(gpa);
            seat.store.deinit(gpa);
            seat.journal.deinit();
        }
        for (table.reads.items) |old| gpa.destroy(old);
        table.reads.deinit(gpa);
        for (table.queue.items) |frame| gpa.free(frame);
        table.queue.deinit(gpa);
        table.appended.deinit(gpa);
    }

    /// Kills a node and starts it again from its store.
    fn restart(table: *Table, seat: *Seat) !void {
        try table.outcomes_note();
        seat.host.close();
        seat.host.deinit(gpa);
        seat.journal.deinit();
        seat.journal = .{};
        try table.seat_start(seat);
    }

    fn append(table: *Table, at: usize) !void {
        const random = table.prng.random();
        var record: [150]u8 = undefined;
        random.bytes(&record);
        std.mem.writeInt(u64, record[0..8], table.number_next, .little);
        const len = random.intRangeAtMost(usize, 8, if (random.boolean()) 20 else record.len);
        const host = &table.seats[at].host;
        // It would wait, and there is no other task that could make room.
        if (host.gathered_len + 4 + len > host.gathered.len) return;
        const position = host.append(record[0..len]) catch |err| switch (err) {
            error.NotLeader => return,
            else => return err,
        };
        try table.appended.append(gpa, .{
            .number = table.number_next,
            .seat = at,
            .life = table.seats[at].life,
            .position = position,
        });
        table.number_next += 1;
    }

    fn read(table: *Table, at: usize) !void {
        const host = &table.seats[at].host;
        if (!host.status.ready) return;
        const new = try gpa.create(Read);
        errdefer gpa.destroy(new);
        new.* = .{ .waiter = .{ .number = host.read_next }, .seat = at, .len_min = 0 };
        for (&table.seats) |*seat| {
            new.len_min = @max(new.len_min, seat.journal.numbers.items.len);
        }
        try table.reads.append(gpa, new);
        host.reads.append(&new.waiter);
    }

    fn reads_check(table: *Table) !void {
        var at: usize = 0;
        while (at < table.reads.items.len) {
            const old = table.reads.items[at];
            const outcome = old.waiter.outcome orelse {
                at += 1;
                continue;
            };
            const len = table.seats[old.seat].journal.numbers.items.len;
            if (outcome == .done) {
                try testing.expect(len >= old.len_min);
                table.reads_done += 1;
            }
            gpa.destroy(table.reads.swapRemove(at));
        }
    }

    fn deliver(table: *Table) !void {
        if (table.queue.items.len == 0) return;
        const random = table.prng.random();
        const at = if (random.uintLessThan(u32, 8) == 0)
            random.uintLessThan(usize, table.queue.items.len)
        else
            0;
        const frame = table.queue.orderedRemove(at);
        defer gpa.free(frame);
        var entries: [4]types.Entry = undefined;
        var scratch: wire.Scratch = .{ .entries = &entries, .nodes = undefined };
        const message = try wire.decode(frame, &scratch);
        const from = @backingInt(message.header().from);
        const to = @backingInt(message.header().to);
        if (from == table.cut_off or to == table.cut_off) return;
        const host = &table.seats[@intCast(to - 1)].host;
        var waiter: waiting.Waiter = .{ .number = 0, .message = &message };
        host.messages.append(&waiter);
        try host.turn();
        try table.reads_check();
    }

    /// What each host says of the records that it has taken, as soon as it says anything.
    fn outcomes_note(table: *Table) !void {
        for (table.appended.items) |*appended| {
            if (appended.outcome != null) continue;
            const seat = &table.seats[appended.seat];
            if (seat.life != appended.life) {
                appended.outcome = .unknown;
                continue;
            }
            appended.outcome = if (seat.host.settled(appended.position)) |applied|
                if (applied) .done else null
            else |err| switch (err) {
                error.RecordLost => .failed,
                error.RecordUnknown => .unknown,
            };
        }
    }

    fn step(table: *Table, trouble: bool) !void {
        const random = table.prng.random();
        switch (random.uintLessThan(u32, 100)) {
            0...9 => {
                table.now_ms_ += 5;
                for (&table.seats) |*seat| try seat.host.turn();
                try table.reads_check();
            },
            10...29 => try table.append(random.uintLessThan(usize, nodes_count)),
            30 => if (trouble and random.uintLessThan(u32, 12) == 0) {
                table.cut_off = random.uintAtMost(u64, nodes_count);
            },
            32...35 => try table.read(random.uintLessThan(usize, nodes_count)),
            31 => if (trouble and random.uintLessThan(u32, 16) == 0) {
                try table.restart(&table.seats[random.uintLessThan(usize, nodes_count)]);
            },
            else => try table.deliver(),
        }
        if (random.uintLessThan(u32, 20) == 0) try table.outcomes_note();
    }

    /// Without trouble from here on, until all nodes have the same.
    fn settle(table: *Table) !void {
        table.cut_off = 0;
        for (0..200_000) |_| {
            if (table.queue.items.len > 0) {
                try table.deliver();
                continue;
            }
            table.now_ms_ += 5;
            for (&table.seats) |*seat| try seat.host.turn();
            const first = table.seats[0].host.status.node;
            for (&table.seats) |*seat| {
                const node = seat.host.status.node;
                if (node.applied_index != first.applied_index) break;
                if (node.applied_index != node.last_index) break;
                if (node.leader == .none or node.term != first.term) break;
                if (seat.host.status.applied != seat.host.status.appended and
                    seat.host.status.ready) break;
            } else return;
        }
        return error.TestNotSettled;
    }

    fn check(table: *Table) !void {
        const journal = &table.seats[0].journal;
        for (table.seats[1..]) |*seat| {
            try testing.expectEqualSlices(u64, journal.numbers.items, seat.journal.numbers.items);
            try testing.expectEqual(journal.sum, seat.journal.sum);
        }
        var at: std.AutoHashMapUnmanaged(u64, usize) = .empty;
        defer at.deinit(gpa);
        for (journal.numbers.items, 0..) |number, index| {
            const found = try at.getOrPut(gpa, number);
            try testing.expect(!found.found_existing);
            found.value_ptr.* = index;
        }
        try table.outcomes_note();
        var last: ?Appended = null;
        for (table.appended.items) |appended| {
            const index = at.get(appended.number);
            switch (appended.outcome orelse return error.TestUnsettled) {
                .done => try testing.expect(index != null),
                .failed => try testing.expect(index == null),
                .unknown => {},
                .stopped => unreachable,
            }
            if (index == null) continue;
            if (last) |before| if (before.position.term == appended.position.term) {
                try testing.expect(at.get(before.number).? < index.?);
            };
            last = appended;
        }
    }
};

test "host: every record is applied everywhere or nowhere, and its host knows which" {
    var done: u64 = 0;
    var lost: u64 = 0;
    var reads: u64 = 0;
    for (0..60) |seed| {
        errdefer std.log.err("seed {d}", .{seed});
        var table: Table = undefined;
        try table.init(seed);
        defer table.deinit();
        for (0..6_000) |_| try table.step(true);
        try table.settle();
        try table.check();
        reads += table.reads_done;
        for (table.appended.items) |appended| switch (appended.outcome.?) {
            .done => done += 1,
            .failed => lost += 1,
            else => {},
        };
    }
    try testing.expect(done > 1_000);
    try testing.expect(lost > 10);
    try testing.expect(reads > 1_000);
}

test "host: a leader that hears nobody answers no read and no append" {
    var table: Table = undefined;
    try table.init(1);
    defer table.deinit();
    try table.settle();
    const leader = for (&table.seats, 0..) |*seat, at| {
        if (seat.host.status.ready) break at;
    } else unreachable;
    const host = &table.seats[leader].host;
    try table.read(leader);
    try table.append(leader);
    try table.settle();
    try testing.expectEqual(@as(u64, 1), table.reads_done);
    try testing.expect(try host.settled(table.appended.items[0].position));

    table.cut_off = leader + 1;
    try table.read(leader);
    try table.append(leader);
    const position = table.appended.items[1].position;
    var turns: u32 = 0;
    while (host.status.ready) : (turns += 1) {
        try testing.expectEqual(@as(usize, 1), table.reads.items.len);
        try testing.expect(!try host.settled(position));
        table.now_ms_ += 5;
        for (&table.seats) |*seat| try seat.host.turn();
        try table.reads_check();
        while (table.queue.items.len > 0) try table.deliver();
    }
    try testing.expect(turns > 5);
    try testing.expectEqual(@as(usize, 0), table.reads.items.len);
    try testing.expectEqual(@as(u64, 1), table.reads_done);
    try testing.expectError(error.NotLeader, host.append("12345678"));
    try testing.expectError(error.NotLeader, host.read_barrier());
    try table.settle();
    try testing.expectError(error.RecordLost, host.settled(position));
}

/// A node that runs in tasks of its own and speaks TCP.
const Member = struct {
    id: u64,
    store: store_module.MemoryStore,
    journal: Journal,
    host: Host,
    server: std.Io.net.Server,
    transport: tcp.Transport,
    running: ?std.Io.Future(@typeInfo(@TypeOf(Host.run)).@"fn".return_type.?),

    fn init(member: *Member, id: u64) !void {
        member.id = id;
        member.running = null;
        member.journal = .{};
        try member.store.init(gpa, store_options);
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        member.server = try address.listen(io, .{});
        const options = options_of(id);
        try member.transport.init(io, gpa, &.{
            .cluster = 7,
            .self = node_of(id),
            .limits = options.raft.message_limits,
            .peers_max = nodes_count - 1,
            .retry_ms_min = 5,
            .retry_ms_max = 20,
            .ping_ms = 100,
            .silence_ms = 500,
        });
        try member.host.init(io, gpa, &options, &configuration, .{
            .store = .init(&member.store),
            .transport = .init(&member.transport),
            .application = member.journal.application(),
        });
    }

    fn start(member: *Member, members: []const Member) !void {
        for (members) |*other| {
            if (other.id == member.id) continue;
            const address: tcp.Address = .{ .ip = other.server.socket.address };
            try member.transport.peer_set(node_of(other.id), address);
        }
        member.running = try io.concurrent(Host.run, .{&member.host});
        try member.transport.start(&member.server, member.host.receiver());
    }

    /// Ends its tasks. Returns what the host ended with.
    fn stop(member: *Member) !void {
        if (member.running) |*running| {
            member.host.stop();
            const result = running.await(io);
            member.running = null;
            member.transport.stop();
            return result;
        }
    }

    fn deinit(member: *Member) void {
        member.stop() catch {};
        member.transport.deinit(gpa);
        member.host.deinit(gpa);
        member.server.deinit(io);
        member.store.deinit(gpa);
        member.journal.deinit();
    }
};

const Writer = struct {
    const records_at_once = 5;
    const pause_ms = 10;
    const run_ms = 1_500;
    const count_max = 8;

    comptime {
        // Each writer begins to append at most once in a pause.
        const records_max = count_max * records_at_once * (run_ms / pause_ms + 1);
        assert(16 + 8 * records_max < store_options.snapshot_bytes_max);
    }

    members: *[nodes_count]Member,
    number_next: *std.atomic.Value(u64),
    until_ms: u64,
    /// Records that a host said a majority has, and those of which it said that nobody does.
    done: std.ArrayList(u64) = .empty,
    lost: std.ArrayList(u64) = .empty,

    /// Appends a few records at a time, then waits for each of them. The pause between makes sure
    /// that the records of all writers fit into a snapshot, however fast the machine is.
    fn run(writer: *Writer, seed: u64) !void {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var at: usize = 0;
        while (socket.now_ms(io) < writer.until_ms) {
            const host = &writer.members[at].host;
            var numbers: [records_at_once]u64 = undefined;
            var positions: [records_at_once]Position = undefined;
            const wanted = random.intRangeAtMost(usize, 1, records_at_once);
            var count: usize = 0;
            while (count < wanted) : (count += 1) {
                numbers[count] = writer.number_next.fetchAdd(1, .monotonic);
                positions[count] = writer.append(host, random, numbers[count]) catch |err| {
                    if (err != error.NotLeader) return err;
                    at = (at + 1) % nodes_count;
                    break;
                };
            }
            for (numbers[0..count], positions[0..count]) |number, position| {
                try writer.wait(host, number, position);
            }
            if (random.boolean()) host.read_barrier() catch |err| {
                if (err != error.NotLeader) return err;
            };
            try socket.timeout_of(pause_ms).sleep(io);
        }
    }

    fn append(_: *Writer, host: *Host, random: std.Random, number: u64) !Position {
        var record: [150]u8 = undefined;
        random.bytes(&record);
        std.mem.writeInt(u64, record[0..8], number, .little);
        return host.append(record[0..random.intRangeAtMost(usize, 8, record.len)]);
    }

    fn wait(writer: *Writer, host: *Host, number: u64, position: Position) !void {
        if (host.wait(position, socket.timeout_of(20_000))) |_| {
            try writer.done.append(gpa, number);
        } else |err| switch (err) {
            error.RecordLost => try writer.lost.append(gpa, number),
            error.RecordUnknown => {},
            else => return err,
        }
    }
};

test "host: many tasks write while nodes lose the others" {
    var members: [nodes_count]Member = undefined;
    for (&members, 1..) |*member, id| try member.init(id);
    defer for (&members) |*member| member.deinit();
    for (&members) |*member| try member.start(&members);

    var number_next: std.atomic.Value(u64) = .init(1);
    const start_ms = socket.now_ms(io);
    var writers: [Writer.count_max]Writer = undefined;
    var tasks: [writers.len]std.Io.Future(anyerror!void) = undefined;
    for (&writers, &tasks, 0..) |*writer, *task, seed| {
        writer.* = .{
            .members = &members,
            .number_next = &number_next,
            .until_ms = start_ms + Writer.run_ms,
        };
        task.* = try io.concurrent(writer_run, .{ writer, seed });
    }
    // Now and then the leader hears nobody.
    for (0..3) |_| {
        try socket.timeout_of(300).sleep(io);
        for (&members) |*member| {
            if (!member.host.status_now().ready) continue;
            member.transport.stop();
            try socket.timeout_of(250).sleep(io);
            try member.transport.start(&member.server, member.host.receiver());
            break;
        }
    }
    for (&tasks) |*task| try task.await(io);
    defer for (&writers) |*writer| {
        writer.done.deinit(gpa);
        writer.lost.deinit(gpa);
    };
    try members_even(&members);
    for (&members) |*member| {
        try member.stop();
        try testing.expectError(error.HostStopped, member.host.append("12345678"));
    }
    try writers_check(&writers, &members);
}

fn writer_run(writer: *Writer, seed: u64) anyerror!void {
    return writer.run(seed);
}

/// Waits until every node has applied the whole log of the leader.
fn members_even(members: *[nodes_count]Member) !void {
    const start_ms = socket.now_ms(io);
    while (socket.now_ms(io) - start_ms < 20_000) {
        try socket.timeout_of(5).sleep(io);
        var last: types.Index = .zero;
        for (members) |*member| {
            const status = member.host.status_now();
            if (status.ready) last = status.node.last_index;
        }
        if (last == .zero) continue;
        for (members) |*member| {
            if (member.host.status_now().node.applied_index != last) break;
        } else return;
    }
    return error.TestNotSettled;
}

fn writers_check(writers: []const Writer, members: *[nodes_count]Member) !void {
    const journal = &members[0].journal;
    var found: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer found.deinit(gpa);
    for (journal.numbers.items) |number| {
        try testing.expect(!(try found.getOrPut(gpa, number)).found_existing);
    }
    for (members[1..]) |*member| {
        try testing.expectEqualSlices(u64, journal.numbers.items, member.journal.numbers.items);
        try testing.expectEqual(journal.sum, member.journal.sum);
    }
    var done: usize = 0;
    for (writers) |*writer| {
        done += writer.done.items.len;
        for (writer.done.items) |number| try testing.expect(found.contains(number));
        for (writer.lost.items) |number| try testing.expect(!found.contains(number));
    }
    try testing.expect(done > 100);
}

test {
    _ = @import("host/records.zig");
}
