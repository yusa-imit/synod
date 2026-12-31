//! Tests of `host.zig`: a cluster whose hosts take their turns in one task, in an order that a seed
//! decides, and one that runs for real.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const files_module = @import("host/files.zig");
const header_module = @import("host/header.zig");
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
const Machine = @import("host/machine.zig").Machine;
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

/// A directory for the files of node `id`.
fn dir_of(tmp: *testing.TmpDir, id: u64) !std.Io.Dir {
    var name: [20]u8 = undefined;
    const path = try std.fmt.bufPrint(&name, "{d}", .{id});
    return tmp.dir.createDirPathOpen(io, path, .{ .open_options = .{ .iterate = true } });
}

/// Keeps every record. The first 8 bytes of one are its number.
const Journal = struct {
    numbers: std.ArrayList(u64) = .empty,
    /// Of all bytes of all records.
    sum: u64 = 0,
    at: Position = .zero,
    /// For the tasks of a writer that is ahead.
    mutex: std.Io.Mutex = .init,
    /// Of one that keeps what it has on a disk itself.
    disk: ?Disk = null,
    /// Nothing comes of every third snapshot.
    copies_count: u32 = 0,
    is_abandoned: bool = false,

    /// What it was after each record since the last sync, that one included. After a power cut the
    /// journal is one of them.
    const Disk = struct {
        states: std.ArrayList(State) = .empty,
        restored_count: u32 = 0,

        const State = struct { numbers: []u64, sum: u64, at: Position };
    };

    fn init_kept() !Journal {
        var journal: Journal = .{ .disk = .{} };
        try journal.state_note();
        return journal;
    }

    fn deinit(journal: *Journal) void {
        journal.numbers.deinit(gpa);
        const disk = &(journal.disk orelse return);
        journal.states_drop(disk.states.items.len);
        disk.states.deinit(gpa);
    }

    const vtable: host_module.Application.VTable = .{
        .enter = enter,
        .leave = leave,
        .apply = apply,
        .hold = hold,
        .restore = restore,
    };
    const vtable_kept: host_module.Application.VTable = .{
        .enter = enter,
        .leave = leave,
        .apply = apply,
        .hold = hold,
        .restore = restore,
        .keep = .{ .has = has, .sync = sync },
    };

    fn application(journal: *Journal) host_module.Application {
        return .{
            .ptr = journal,
            .vtable = if (journal.disk == null) &vtable else &vtable_kept,
        };
    }

    fn state_note(journal: *Journal) !void {
        const disk = &(journal.disk orelse return);
        const numbers = try gpa.dupe(u64, journal.numbers.items);
        errdefer gpa.free(numbers);
        try disk.states.append(gpa, .{ .numbers = numbers, .sum = journal.sum, .at = journal.at });
    }

    fn states_drop(journal: *Journal, count: usize) void {
        const states = &journal.disk.?.states;
        for (states.items[0..count]) |state| gpa.free(state.numbers);
        states.replaceRangeAssumeCapacity(0, count, &.{});
    }

    /// What is on the disk after a power cut.
    fn lose_power(journal: *Journal, random: std.Random) !void {
        const states = &journal.disk.?.states;
        const survivor = random.uintLessThan(usize, states.items.len);
        journal.states_drop(survivor);
        while (states.items.len > 1) gpa.free(states.pop().?.numbers);
        const state = states.items[0];
        journal.numbers.clearRetainingCapacity();
        try journal.numbers.appendSlice(gpa, state.numbers);
        journal.sum = state.sum;
        journal.at = state.at;
    }

    fn has(ptr: *anyopaque) Position {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        return journal.at;
    }

    fn sync(ptr: *anyopaque) (StateMachine.ApplyError || std.Io.Cancelable)!void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        journal.mutex.lockUncancelable(io);
        defer journal.mutex.unlock(io);
        journal.states_drop(journal.disk.?.states.items.len - 1);
    }

    fn enter(ptr: *anyopaque) void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        journal.mutex.lockUncancelable(io);
    }

    fn leave(ptr: *anyopaque) void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        journal.mutex.unlock(io);
    }

    fn apply(ptr: *anyopaque, record: []const u8, at: Position) StateMachine.ApplyError!void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        std.debug.assert(at.order(journal.at) == .gt);
        journal.at = at;
        journal.add(record) catch return error.StateMachineFailed;
        journal.state_note() catch return error.StateMachineFailed;
    }

    fn add(journal: *Journal, record: []const u8) !void {
        const number = std.mem.readInt(u64, record[0..8], .little);
        try journal.numbers.append(gpa, number);
        journal.sum = std.hash.XxHash64.hash(journal.sum, record);
    }

    fn hold(ptr: *anyopaque) StateMachine.ApplyError!host_module.Application.Held {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        const copy = gpa.create(Journal) catch return error.StateMachineFailed;
        journal.copies_count += 1;
        copy.* = .{ .sum = journal.sum, .is_abandoned = journal.copies_count % 3 == 0 };
        copy.numbers = journal.numbers.clone(gpa) catch {
            gpa.destroy(copy);
            return error.StateMachineFailed;
        };
        return .{ .ptr = copy, .vtable = &.{ .write = write, .release = release } };
    }

    fn write(
        ptr: *anyopaque,
        writer: *std.Io.Writer,
    ) host_module.Application.Held.WriteError!void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        try writer.writeInt(u64, journal.sum, .little);
        if (journal.is_abandoned) return error.Abandoned;
        try writer.writeInt(u64, journal.numbers.items.len, .little);
        for (journal.numbers.items) |number| try writer.writeInt(u64, number, .little);
    }

    fn release(ptr: *anyopaque) void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        journal.deinit();
        gpa.destroy(journal);
    }

    fn restore(
        ptr: *anyopaque,
        from: ?*std.Io.Reader,
        at: Position,
    ) StateMachine.RestoreError!void {
        const journal: *Journal = @ptrCast(@alignCast(ptr));
        journal.numbers.clearRetainingCapacity();
        journal.sum = 0;
        journal.at = at;
        if (journal.disk) |*disk| disk.restored_count += 1;
        const reader = from orelse return;
        journal.sum = try reader.takeInt(u64, .little);
        const count = try reader.takeInt(u64, .little);
        for (0..@intCast(count)) |_| {
            const number = try reader.takeInt(u64, .little);
            journal.numbers.append(gpa, number) catch return error.StateMachineFailed;
        }
        journal.state_note() catch return error.StateMachineFailed;
    }
};

/// How an application works with its host.
const Way = enum {
    /// It does what is in the log.
    behind,
    /// It does something, and appends it then.
    ahead,
    /// It does what is in the log, and has that on a disk itself.
    kept,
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
            .log_entries_max = 128,
            .log_bytes_max = 4096,
            .snapshot_entries_min = 12,
            .snapshot_trailing = 4,
            .reads_max = 4,
            .message_limits = .{
                .entries_max = 4,
                .entry_bytes_max = 64,
                .snapshot_bytes_max = host_module.snapshot_bytes,
            },
        },
        .tick_ms = 10,
        .record_bytes_max = 150,
        .gather_bytes_max = 200,
        .files_sync = false,
    };
}

const store_options: store_module.Options = .{
    .entries_max = 128,
    .data_bytes_max = 4096,
    .snapshot_bytes_max = host_module.snapshot_bytes,
};

/// A cluster in one task. Messages wait in a queue until the test delivers or loses them.
const Table = struct {
    prng: std.Random.DefaultPrng,
    way: Way,
    /// Whether it takes so long to write a snapshot that the log runs full meanwhile.
    slow: bool,
    tmp: testing.TmpDir,
    now_ms_: u64 = 1,
    seats: [nodes_count]Seat = undefined,
    queue: std.ArrayList([]u8) = .empty,
    /// The node that nothing reaches and that reaches nobody, or 0.
    cut_off: u64 = 0,
    number_next: u64 = 1,
    appended: std.ArrayList(Appended) = .empty,
    reads: std.ArrayList(*Read) = .empty,
    reads_done: u64 = 0,
    files_sent: u64 = 0,
    /// The numbers in every snapshot that some node has relied on.
    snapshots: std.ArrayList([]u64) = .empty,

    /// A read that waits. The journal of its node has to be `len_min` long when it is over: some
    /// node had applied that many records when it began.
    const Read = struct { waiter: waiting.Waiter, seat: usize, len_min: usize };

    const Seat = struct {
        table: *Table,
        id: u64,
        store: store_module.MemoryStore,
        dir: std.Io.Dir,
        journal: Journal,
        host: Host,
        /// Grows when the node starts again: it knows nothing of its positions then.
        life: u32,
        snapshot_index: types.Index = .zero,

        fn turn(seat: *Seat) !void {
            try seat.host.turn();
            const index = seat.host.status.node.snapshot_index;
            if (index == seat.snapshot_index) return;
            seat.snapshot_index = index;
            // The file has nothing of it, and `restart` finds out whether the journal has it.
            if (seat.table.way == .kept) return;
            try seat.table.snapshots.append(gpa, try seat.snapshot_numbers());
            try seat.table.snapshots.append(gpa, try seat.restored_numbers());
        }

        /// What the application would have if the node started now, from that snapshot and what
        /// comes after it in the log.
        fn restored_numbers(seat: *Seat) ![]u64 {
            var journal: Journal = .{};
            errdefer journal.deinit();
            var machine: Machine = undefined;
            const store = interfaces.LogStore.init(&seat.store);
            const files = &seat.host.files;
            const record_bytes_max = seat.host.options.record_bytes_max;
            try machine.init(gpa, journal.application(), null, store, files, record_bytes_max);
            defer machine.deinit(gpa);
            const found = (try seat.store.load_snapshot()).?;
            var reader = std.Io.Reader.fixed(found.snapshot.data);
            try machine.restore(&reader);
            while (machine.index < seat.host.machine.index) {
                const entry = try seat.store.get(@fromBackingInt(machine.index + 1));
                try machine.apply(&entry);
            }
            return journal.numbers.toOwnedSlice(gpa);
        }

        /// What is in the file of the snapshot that this node has now.
        fn snapshot_numbers(seat: *Seat) ![]u64 {
            const found = (try seat.store.load_snapshot()).?;
            const file = files_module.name_decode(found.snapshot.data).?;
            const reading = try gpa.create(files_module.Reading);
            defer gpa.destroy(reading);
            try seat.host.files.open(&file, reading);
            defer reading.close();
            const reader = reading.interface();
            const header: header_module.Header = try .read(reader);
            try reader.discardAll64(header.partial_len);
            var journal: Journal = .{};
            errdefer journal.deinit();
            try Journal.restore(&journal, reader, header.has);
            try testing.expect(reading.verify());
            return journal.numbers.toOwnedSlice(gpa);
        }

        pub fn send(seat: *Seat, message: *const Message) void {
            const frame = gpa.alloc(u8, wire.frame_size(message)) catch return;
            _ = wire.encode(message, frame);
            seat.table.queue.append(gpa, frame) catch gpa.free(frame);
        }

        pub fn file_send(
            seat: *Seat,
            to: NodeId,
            file: *const interfaces.SnapshotFile,
            reader: *std.Io.Reader,
        ) interfaces.FileTransport.SendError!void {
            const table = seat.table;
            const cut_off = table.cut_off;
            if (seat.id == cut_off or @backingInt(to) == cut_off) return error.FileNotDelivered;
            const receiver = table.seats[@intCast(@backingInt(to) - 1)].host.receiver();
            if (!receiver.vtable.file_wanted.?(receiver.ptr, file)) return;
            const random = table.prng.random();
            // Now and then not all of it arrives, or not as it was.
            var sent = file.*;
            if (random.uintLessThan(u32, 4) == 0) sent.size -= 1;
            if (random.uintLessThan(u32, 8) == 0) sent.hash += 1;
            receiver.vtable.file_receive.?(receiver.ptr, io, &sent, reader) catch |err| {
                return if (err == error.Canceled) error.Canceled else error.FileNotDelivered;
            };
            table.files_sent += 1;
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

    fn init(table: *Table, seed: u64, way: Way) !void {
        table.* = .{
            .prng = .init(seed),
            .way = way,
            .slow = seed % 5 == 1,
            .tmp = testing.tmpDir(.{}),
        };
        for (&table.seats, 1..) |*seat, id| {
            seat.* = .{
                .table = table,
                .id = id,
                .store = undefined,
                .dir = try dir_of(&table.tmp, id),
                .journal = if (way == .kept) try .init_kept() else .{},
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
        options.ahead = table.way == .ahead;
        seat.life += 1;
        try seat.host.init(io, gpa, &options, &configuration, .{
            .store = .init(&seat.store),
            .transport = .init(seat),
            .file_transport = .init(seat),
            .dir = seat.dir,
            .application = seat.journal.application(),
        });
    }

    fn deinit(table: *Table) void {
        for (&table.seats) |*seat| {
            seat.host.close();
            seat.host.deinit(gpa);
            seat.store.deinit(gpa);
            seat.journal.deinit();
            seat.dir.close(io);
        }
        table.tmp.cleanup();
        for (table.reads.items) |old| gpa.destroy(old);
        table.reads.deinit(gpa);
        for (table.queue.items) |frame| gpa.free(frame);
        table.queue.deinit(gpa);
        table.appended.deinit(gpa);
        for (table.snapshots.items) |numbers| gpa.free(numbers);
        table.snapshots.deinit(gpa);
    }

    /// Kills a node and starts it again from its store, and from its disk if the journal has one.
    fn restart(table: *Table, seat: *Seat) !void {
        try table.outcomes_note();
        seat.host.close();
        seat.host.deinit(gpa);
        if (table.way == .kept) {
            try seat.journal.lose_power(table.prng.random());
        } else {
            seat.journal.deinit();
            seat.journal = .{};
        }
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
        if (host.admission() != .admitted) return;
        const position = switch (table.way) {
            .ahead => position: {
                try table.seats[at].journal.add(record[0..len]);
                break :position try host.append_now(record[0..len]);
            },
            .behind => try host.append(record[0..len]),
            .kept => try host.append_in(host.leadership().term, record[0..len]),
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
            // What a node has done as a leader may be known to nobody else, and does not count.
            if (seat.host.machine.have.end == std.math.maxInt(u64)) continue;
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
        // What one node has sent to another may come together.
        const count_max = if (random.boolean()) 1 else random.intRangeAtMost(usize, 1, 5);
        var frames: [5][]u8 = undefined;
        var messages: [5]Message = undefined;
        var scratches: [5]wire.Scratch = undefined;
        var entries: [5][4]types.Entry = undefined;
        var count: usize = 0;
        defer for (frames[0..count]) |frame| gpa.free(frame);
        while (count < count_max and at < table.queue.items.len) {
            const frame = table.queue.items[at];
            scratches[count] = .{ .entries = &entries[count], .nodes = undefined };
            messages[count] = try wire.decode(frame, &scratches[count]);
            const header = messages[count].header();
            const first = messages[0].header();
            if (header.from != first.from or header.to != first.to) break;
            frames[count] = table.queue.orderedRemove(at);
            count += 1;
        }
        const from = @backingInt(messages[0].header().from);
        const to = @backingInt(messages[0].header().to);
        if (from == table.cut_off or to == table.cut_off) return;
        const seat = &table.seats[@intCast(to - 1)];
        var waiter: waiting.Waiter = .{ .number = 0, .messages = messages[0..count] };
        seat.host.messages.append(&waiter);
        try seat.turn();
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
                for (&table.seats) |*seat| try seat.turn();
                try table.reads_check();
            },
            10...29 => try table.append(random.uintLessThan(usize, nodes_count)),
            30 => if (trouble and random.uintLessThan(u32, 12) == 0) {
                table.cut_off = random.uintAtMost(u64, nodes_count);
            },
            32...35 => try table.read(random.uintLessThan(usize, nodes_count)),
            36...37 => if (!table.slow or random.uintLessThan(u32, 40) == 0) {
                const seat = &table.seats[random.uintLessThan(usize, nodes_count)];
                _ = try seat.host.snapshot_write();
                _ = try seat.host.file_carry();
            },
            31 => if (trouble and random.uintLessThan(u32, 16) == 0) {
                try table.restart(&table.seats[random.uintLessThan(usize, nodes_count)]);
            },
            else => try table.deliver(),
        }
        if (random.uintLessThan(u32, 20) == 0) try table.outcomes_note();
    }

    /// Everybody takes a turn, and all messages arrive.
    fn pass(table: *Table, ms: u64) !void {
        table.now_ms_ += ms;
        for (&table.seats) |*seat| try seat.turn();
        while (table.queue.items.len > 0) try table.deliver();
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
            for (&table.seats) |*seat| {
                _ = try seat.host.snapshot_write();
                _ = try seat.host.file_carry();
                try seat.turn();
            }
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
        for (table.snapshots.items) |numbers| {
            try testing.expect(std.mem.startsWith(u64, journal.numbers.items, numbers));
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
    var files: u64 = 0;
    var restored: u64 = 0;
    for (0..120) |seed| {
        errdefer std.log.err("seed {d}", .{seed});
        var table: Table = undefined;
        const way: Way = @fromBackingInt(@intCast(seed % 3));
        try table.init(seed, way);
        defer table.deinit();
        for (0..6_000) |_| try table.step(true);
        try table.settle();
        try table.check();
        reads += table.reads_done;
        files += table.files_sent;
        for (&table.seats) |*seat| {
            if (seat.journal.disk) |*disk| restored += disk.restored_count;
        }
        for (table.appended.items) |appended| switch (appended.outcome.?) {
            .done => done += 1,
            .failed => lost += 1,
            else => {},
        };
    }
    try testing.expect(done > 1_000);
    try testing.expect(lost > 10);
    try testing.expect(reads > 1_000);
    try testing.expect(files > 10);
    try testing.expect(restored > 10);
}

test "host: a leader that hears nobody answers no read and no append" {
    var table: Table = undefined;
    try table.init(1, .behind);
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
        for (&table.seats) |*seat| try seat.turn();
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

test "host: a leader that is let go says that it cannot tell what became of its last records" {
    var table: Table = undefined;
    try table.init(2, .behind);
    defer table.deinit();
    try table.settle();
    const leader = for (&table.seats, 0..) |*seat, at| {
        if (seat.host.status.ready) break at;
    } else unreachable;
    const host = &table.seats[leader].host;
    var others: [nodes_count - 1]NodeId = undefined;
    for (&others, 1..) |*id, step| id.* = node_of((leader + step) % nodes_count + 1);
    std.mem.sort(NodeId, &others, {}, is_before);
    const without: types.Configuration = .{
        .voters = &others,
        .voters_outgoing = &.{},
        .learners = &.{},
    };
    try host.driver.conf_change(io, &without);
    while (host.status.ready) {
        try table.append(leader);
        try table.pass(5);
    }
    // The others have elected somebody by then, and nobody tells this one of it.
    for (0..100) |_| try table.pass(5);
    const last = table.appended.items[table.appended.items.len - 1];
    try testing.expectEqual(leader, last.seat);
    try testing.expectError(error.RecordUnknown, host.settled(last.position));
    try testing.expect(try host.settled(table.appended.items[0].position));
}

test "host: a log that has run full makes room, though the application is ahead of it" {
    var table: Table = undefined;
    try table.init(3, .ahead);
    defer table.deinit();
    try table.settle();
    const leader = for (&table.seats, 0..) |*seat, at| {
        if (seat.host.leads()) break at;
    } else unreachable;
    const host = &table.seats[leader].host;
    // A snapshot that is of no use any more, but is still being written, so there is no other.
    host.job.state = .writing;
    for (0..400) |_| {
        try table.append(leader);
        while (table.queue.items.len > 0) try table.deliver();
        try table.seats[leader].turn();
    }
    try testing.expect(host.driver.node.log_is_tight());
    try testing.expectEqual(.wait_for_room, host.admission());
    for (&table.seats) |*seat| {
        if (&seat.host != host) try testing.expectEqual(.not_leader, seat.host.admission());
    }
    const snapshot_index = host.status.node.snapshot_index;

    host.job.state = .written;
    host.job.index = 0;
    try table.settle();
    try testing.expect(host.status.node.snapshot_index.order(snapshot_index) == .gt);
    try testing.expectEqual(.admitted, host.admission());
    try table.check();
}

test "host: an application that could not append what it did starts again from the log" {
    for ([_]bool{ false, true }) |can_say_what| try append_failure_run(can_say_what);
}

fn append_failure_run(can_say_what: bool) !void {
    var table: Table = undefined;
    try table.init(4, .ahead);
    defer table.deinit();
    try table.settle();
    const leader = for (&table.seats, 0..) |*seat, at| {
        if (seat.host.leads()) break at;
    } else unreachable;
    const seat = &table.seats[leader];
    for (0..30) |_| try table.append(leader);
    try table.settle();
    const len = seat.journal.numbers.items.len;

    // It leads no more, and one of its tasks learns that too late.
    table.cut_off = leader + 1;
    while (seat.host.leads()) {
        table.now_ms_ += 5;
        for (&table.seats) |*other| try other.turn();
        while (table.queue.items.len > 0) try table.deliver();
    }
    try seat.journal.add("87654321");
    if (can_say_what) {
        try testing.expectError(error.NotLeader, seat.host.append_now("87654321"));
    } else seat.host.append_failed();
    // No snapshot may have it.
    try testing.expectEqual(seat.host.status.term, seat.host.ahead_term.?);
    seat.host.job.state = .wanted;
    seat.host.job.term = seat.host.status.term;
    try testing.expect(!try seat.host.snapshot_write());
    try testing.expectEqual(.useless, seat.host.job.state);
    try testing.expectEqual(len + 1, seat.journal.numbers.items.len);
    try table.settle();
    try testing.expectEqual(len, seat.journal.numbers.items.len);
    try table.check();

    // While it leads only another leader can undo it, so it resigns.
    const now = for (&table.seats) |*other| {
        if (other.host.leads()) break other;
    } else unreachable;
    const term = now.host.status.term;
    try now.journal.add("87654321");
    if (can_say_what) {
        const long: [151]u8 = @splat(1);
        try testing.expectError(error.RecordTooLong, now.host.append_now(&long));
    } else now.host.append_failed();
    // At once: nobody may see what is not there for good, or build on it.
    try testing.expect(!now.host.leads());
    try testing.expectEqual(.not_leader, now.host.admission());
    try testing.expectError(error.NotLeader, now.host.append_now("12345678"));
    try testing.expectError(error.NotLeader, now.host.position_now());
    table.now_ms_ += 20;
    try now.host.turn();
    try testing.expectEqual(.follower, now.host.status.node.role);
    try table.settle();
    try testing.expect(now.host.status.node.term.order(term) == .gt);
    try testing.expectEqual(len, now.journal.numbers.items.len);
    try table.check();

    // One that did it without leave can never be put right.
    const other = for (&table.seats) |*other| {
        if (!other.host.leads()) break other;
    } else unreachable;
    try testing.expectEqual(null, other.host.ahead_term);
    other.host.append_failed();
    try testing.expectError(error.StateMachineFailed, other.host.turn());
}

test "host: what is appended for one term is not taken in another" {
    var table: Table = undefined;
    try table.init(5, .kept);
    defer table.deinit();
    try table.settle();
    const leader = for (&table.seats) |*seat| {
        if (seat.host.leads()) break seat;
    } else unreachable;
    const term = leader.host.leadership().term;
    _ = try leader.host.append_in(term, "12345678");
    try table.settle();
    try testing.expectEqual(1, leader.journal.numbers.items.len);

    // Others lead, and then this one again.
    table.cut_off = leader.id;
    while (leader.host.leads()) try table.pass(5);
    try testing.expectError(error.NotLeader, leader.host.append_in(term, "12345678"));
    while (!leader.host.leads()) {
        table.cut_off = 0;
        try table.settle();
        for (&table.seats) |*seat| {
            if (seat != leader and seat.host.leads()) table.cut_off = seat.id;
        }
        for (0..200) |_| if (!leader.host.leads()) try table.pass(5);
    }
    const now = leader.host.leadership();
    try testing.expect(now.term.order(term) == .gt);
    try testing.expectError(error.NotLeader, leader.host.append_in(term, "12345678"));
    _ = try leader.host.append_in(now.term, "12345679");
    table.cut_off = 0;
    try table.settle();
    try testing.expectEqual(2, leader.journal.numbers.items.len);
}

test "host: a node whose log or whose data is gone does not start" {
    var table: Table = undefined;
    try table.init(6, .kept);
    defer table.deinit();
    try table.settle();
    const leader: usize = for (&table.seats, 0..) |*seat, at| {
        if (seat.host.leads()) break at;
    } else unreachable;
    for (0..60) |_| {
        try table.append(leader);
        try table.settle();
    }
    const seat = &table.seats[0];
    try testing.expect(seat.host.status.node.snapshot_index != .zero);
    const options = seat.host.options;
    var deps = seat.host.deps;

    var fresh: Journal = try .init_kept();
    defer fresh.deinit();
    deps.application = fresh.application();
    var host: Host = undefined;
    const no_data = host.init(io, gpa, &options, &configuration, deps);
    try testing.expectError(error.StateMachineSnapshotInvalid, no_data);

    var store: store_module.MemoryStore = undefined;
    try store.init(gpa, store_options);
    defer store.deinit(gpa);
    deps.application = seat.journal.application();
    deps.store = .init(&store);
    const no_log = host.init(io, gpa, &options, &configuration, deps);
    try testing.expectError(error.LogLost, no_log);
    try testing.expectError(error.LogLost, Host.begin(io, gpa, node_of(1), false, deps));
}

test "host: an application with a disk of its own gets nothing of a snapshot that is damaged" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var store: store_module.MemoryStore = undefined;
    try store.init(gpa, store_options);
    defer store.deinit(gpa);
    var first: Journal = try .init_kept();
    defer first.deinit();
    for (0..40) |_| try first.add("a number");
    var deps: host_module.Deps = .{
        .store = .init(&store),
        .transport = undefined,
        .file_transport = undefined,
        .dir = tmp.dir,
        .application = first.application(),
    };
    try Host.begin(io, gpa, node_of(1), false, deps);

    // The last byte is in the last number.
    var files = tmp.dir.iterate();
    const entry = (try files.next(io)).?;
    const file = try tmp.dir.openFile(io, entry.name, .{ .mode = .read_write });
    const last = try file.length(io) - 1;
    try file.writePositionalAll(io, "!", last);
    file.close(io);

    var journal: Journal = try .init_kept();
    defer journal.deinit();
    deps.application = journal.application();
    var host: Host = undefined;
    const damaged = host.init(io, gpa, &options_of(1), &configuration, deps);
    try testing.expectError(error.StateMachineSnapshotInvalid, damaged);
    try testing.expectEqual(0, journal.disk.?.restored_count);
    try testing.expectEqual(0, journal.numbers.items.len);
}

test "host: a cluster begins with what its first member has" {
    for ([_]Way{ .behind, .ahead, .kept }) |way| {
        var members: [2]Member = undefined;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const alone: types.Configuration = .{
            .voters = voters[0..1],
            .voters_outgoing = &.{},
            .learners = &.{},
        };
        try members[0].init_with(&tmp, 1, way, &alone, 40);
        defer members[0].deinit();
        try members[1].init_with(&tmp, 2, way, &alone, 0);
        defer members[1].deinit();
        for (&members) |*member| try member.start(&members);
        var leadership = members[0].host.leadership();
        while (!leadership.ready) {
            leadership = try members[0].host.leadership_wait(&leadership);
        }
        try members_change(&members, voters[0..2]);
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, 41, .little);
        const host = &members[0].host;
        if (way == .ahead) {
            Journal.enter(&members[0].journal);
            defer Journal.leave(&members[0].journal);
            try members[0].journal.add(&bytes);
            _ = try host.append_now(&bytes);
        } else _ = try host.append(&bytes);
        try members_even(&.{ &members[0], &members[1] });
        for (&members) |*member| {
            try member.stop();
            const numbers = member.journal.numbers.items;
            try testing.expectEqual(41, numbers.len);
            for (numbers, 1..) |number, want| try testing.expectEqual(want, number);
        }
        try testing.expectEqual(members[0].journal.sum, members[1].journal.sum);
    }
}

/// An application and a transport for which a snapshot takes for ever, and that do not say so when
/// they are cancelled.
const Slow = struct {
    began: std.atomic.Value(u32) = .init(0),

    fn application(slow: *Slow) host_module.Application {
        return .{ .ptr = slow, .vtable = &.{ .apply = apply, .hold = hold, .restore = restore } };
    }

    fn apply(_: *anyopaque, _: []const u8, _: Position) StateMachine.ApplyError!void {}

    fn hold(ptr: *anyopaque) StateMachine.ApplyError!host_module.Application.Held {
        return .{ .ptr = ptr, .vtable = &.{ .write = write, .release = release } };
    }

    fn write(ptr: *anyopaque, _: *std.Io.Writer) std.Io.Writer.Error!void {
        const slow: *Slow = @ptrCast(@alignCast(ptr));
        slow.take_long() catch return error.WriteFailed;
    }

    fn release(_: *anyopaque) void {}

    fn restore(_: *anyopaque, _: ?*std.Io.Reader, _: Position) StateMachine.RestoreError!void {}

    pub fn send(_: *Slow, _: *const Message) void {}

    pub fn file_send(
        slow: *Slow,
        _: NodeId,
        _: *const interfaces.SnapshotFile,
        _: *std.Io.Reader,
    ) interfaces.FileTransport.SendError!void {
        slow.take_long() catch return error.FileNotDelivered;
    }

    fn take_long(slow: *Slow) std.Io.Cancelable!void {
        _ = slow.began.fetchAdd(1, .monotonic);
        try socket.timeout_of(1_000_000).sleep(io);
    }
};

test "host: stops while a snapshot is written and one is sent" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try dir_of(&tmp, 1);
    defer dir.close(io);
    var store: store_module.MemoryStore = undefined;
    try store.init(gpa, store_options);
    defer store.deinit(gpa);
    var slow: Slow = .{};
    var host: Host = undefined;
    try host.init(io, gpa, &options_of(1), &.{
        .voters = voters[0..1],
        .voters_outgoing = &.{},
        .learners = &.{},
    }, .{
        .store = .init(&store),
        .transport = .init(&slow),
        .file_transport = .init(&slow),
        .dir = dir,
        .application = slow.application(),
    });
    defer host.deinit(gpa);
    // The file of a snapshot that some node needs.
    try host.files.create(.received, host.receiving);
    const file = try host.receiving.commit(1);

    var running = try io.concurrent(Host.run, .{&host});
    const start_ms = socket.now_ms(io);
    var leadership = host.leadership();
    while (!leadership.ready) leadership = try host.leadership_wait(&leadership);
    try testing.expectEqual(node_of(1), leadership.leader);
    try testing.expectEqual(leadership, host.leadership());
    for (0..options_of(1).raft.snapshot_entries_min) |_| {
        try host.wait(try host.append("12345678"), .none);
    }
    {
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        host.errand = .{
            .state = .wanted,
            .to = node_of(2),
            .file = file,
            .sent = undefined,
            .until_ms = 0,
        };
        host.errand_ready.signal(io);
    }
    while (slow.began.load(.monotonic) < 2) {
        if (socket.now_ms(io) - start_ms > 40_000) @panic("nothing began");
        try socket.timeout_of(1).sleep(io);
    }
    var waiting_for_end = try io.concurrent(Host.leadership_wait, .{ &host, &leadership });
    host.stop();
    try testing.expectError(error.HostStopped, waiting_for_end.await(io));
    const stop_ms = socket.now_ms(io);
    while (host.status_now().ready) {
        if (socket.now_ms(io) - stop_ms > 20_000) @panic("the host does not stop");
        try socket.timeout_of(1).sleep(io);
    }
    try running.await(io);
}

/// Of a cluster that changes its members.
const members_max = 5;

/// A node that runs in tasks of its own and speaks TCP.
const Member = struct {
    id: u64,
    store: store_module.MemoryStore,
    dir: std.Io.Dir,
    journal: Journal,
    host: Host,
    server: std.Io.net.Server,
    transport: tcp.Transport,
    running: ?std.Io.Future(@typeInfo(@TypeOf(Host.run)).@"fn".return_type.?),

    fn init(member: *Member, tmp: *testing.TmpDir, id: u64, way: Way) !void {
        return member.init_with(tmp, id, way, &configuration, 0);
    }

    /// With a journal that has `count` numbers before there is a log.
    fn init_with(
        member: *Member,
        tmp: *testing.TmpDir,
        id: u64,
        way: Way,
        first: *const types.Configuration,
        count: u64,
    ) !void {
        member.id = id;
        member.running = null;
        member.journal = if (way == .kept) try .init_kept() else .{};
        try member.store.init(gpa, store_options);
        member.dir = try dir_of(tmp, id);
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        member.server = try address.listen(io, .{});
        var options = options_of(id);
        options.ahead = way == .ahead;
        options.raft.voters_max = members_max;
        // An entry has to hold a change of all of them.
        options.raft.message_limits.entry_bytes_max = 128;
        try member.transport.init(io, gpa, &.{
            .cluster = 7,
            .self = node_of(id),
            .limits = options.raft.message_limits,
            .peers_max = members_max - 1,
            .retry_ms_min = 5,
            .retry_ms_max = 20,
            .ping_ms = 100,
            .silence_ms = 500,
        });
        const deps: host_module.Deps = .{
            .store = .init(&member.store),
            .transport = .init(&member.transport),
            .file_transport = .init(&member.transport),
            .dir = member.dir,
            .application = member.journal.application(),
        };
        for (0..count) |number| {
            var bytes: [8]u8 = undefined;
            std.mem.writeInt(u64, &bytes, number + 1, .little);
            try member.journal.add(&bytes);
        }
        if (count > 0) {
            try member.journal.state_note();
            // Another time it changes nothing.
            for (0..2) |_| try Host.begin(io, gpa, node_of(id), false, deps);
        }
        try member.host.init(io, gpa, &options, first, deps);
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
        member.dir.close(io);
    }
};

const Writer = struct {
    const records_at_once = 5;
    const pause_ms = 10;
    const run_ms = 1_500;
    const count_max = 8;

    members: []Member,
    number_next: *std.atomic.Value(u64),
    until_ms: u64,
    /// Records that a host said a majority has, and those of which it said that nobody does.
    done: std.ArrayList(u64) = .empty,
    lost: std.ArrayList(u64) = .empty,

    /// Appends a few records at a time, then waits for each of them, and reads now and then.
    fn run(writer: *Writer, seed: u64) !void {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var at: usize = 0;
        while (socket.now_ms(io) < writer.until_ms) {
            const member = &writer.members[at];
            const host = &member.host;
            var numbers: [records_at_once]u64 = undefined;
            var positions: [records_at_once]Position = undefined;
            const wanted = random.intRangeAtMost(usize, 1, records_at_once);
            var count: usize = 0;
            while (count < wanted) : (count += 1) {
                numbers[count] = writer.number_next.fetchAdd(1, .monotonic);
                positions[count] = writer.append(member, random, numbers[count]) catch |err| {
                    if (err != error.NotLeader) return err;
                    at = (at + 1) % writer.members.len;
                    break;
                };
            }
            for (numbers[0..count], positions[0..count]) |number, position| {
                try writer.wait(host, number, position);
            }
            if (random.boolean()) try writer.read(member);
            try socket.timeout_of(pause_ms).sleep(io);
        }
    }

    fn append(writer: *Writer, member: *Member, random: std.Random, number: u64) !Position {
        var bytes: [150]u8 = undefined;
        random.bytes(&bytes);
        std.mem.writeInt(u64, bytes[0..8], number, .little);
        const record = bytes[0..random.intRangeAtMost(usize, 8, bytes.len)];
        const host = &member.host;
        if (!host.options.ahead) {
            if (random.boolean()) return host.append(record);
            const leadership = host.leadership();
            if (!leadership.ready) return error.NotLeader;
            return host.append_in(leadership.term, record);
        }
        while (true) {
            try host.room_wait();
            Journal.enter(&member.journal);
            defer Journal.leave(&member.journal);
            switch (host.admission()) {
                .admitted => {},
                .wait_for_room => continue,
                .not_leader => return error.NotLeader,
            }
            try member.journal.add(record);
            return host.append_now(record) catch |err| {
                try writer.lost.append(gpa, number);
                return err;
            };
        }
    }

    /// Reads the last number of the leader. What is told to somebody stays.
    fn read(writer: *Writer, member: *Member) !void {
        const host = &member.host;
        var number: ?u64 = null;
        if (host.options.ahead) {
            const position = position: {
                Journal.enter(&member.journal);
                defer Journal.leave(&member.journal);
                number = member.journal.numbers.getLastOrNull();
                break :position host.position_now() catch return;
            };
            host.wait(position, socket.timeout_of(20_000)) catch |err| switch (err) {
                error.RecordLost, error.RecordUnknown => return,
                else => return err,
            };
        }
        host.read_barrier() catch |err| return if (err == error.NotLeader) {} else err;
        if (number) |some| try writer.done.append(gpa, some);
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
    try writers_run(.behind, .cut);
}

test "host: many tasks write while leaders give their place away" {
    try writers_run(.behind, .hand_over);
}

test "host: the same with an application that is ahead, and with one that has a disk" {
    try writers_run(.ahead, .hand_over);
    try writers_run(.kept, .hand_over);
}

test "host: many tasks do things and append them, while nodes lose the others" {
    try writers_run(.ahead, .cut);
}

test "host: many tasks write to an application with a disk of its own, while nodes lose others" {
    try writers_run(.kept, .cut);
}

test "host: a cluster takes members in and lets others go, while many tasks write" {
    try changes_run(.behind);
}

test "host: the same with an application that is ahead" {
    try changes_run(.ahead);
}

test "host: the same with an application that has a disk of its own" {
    try changes_run(.kept);
}

/// Three nodes become five, and then three of them again, without the one that led.
fn changes_run(way: Way) !void {
    var members: [members_max]Member = undefined;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (&members, 1..) |*member, id| try member.init(&tmp, id, way);
    defer for (&members) |*member| member.deinit();
    for (&members) |*member| try member.start(&members);

    var number_next: std.atomic.Value(u64) = .init(1);
    var writers: [Writer.count_max]Writer = undefined;
    var tasks: [writers.len]std.Io.Future(anyerror!void) = undefined;
    for (&writers, &tasks, 0..) |*writer, *task, seed| {
        writer.* = .{
            .members = &members,
            .number_next = &number_next,
            .until_ms = socket.now_ms(io) + Writer.run_ms,
        };
        task.* = try io.concurrent(writer_run, .{ writer, seed });
    }
    defer for (&writers) |*writer| {
        writer.done.deinit(gpa);
        writer.lost.deinit(gpa);
    };
    try socket.timeout_of(200).sleep(io);
    try members_change(&members, &.{ node_of(1), node_of(2), node_of(3), node_of(4) });
    try members_change(&members, &.{
        node_of(1), node_of(2), node_of(3), node_of(4), node_of(5),
    });
    const first: usize = for (&members, 0..) |*member, at| {
        if (member.host.status_now().ready) break @max(at, 1) - 1;
    } else 1;
    // Whoever led is among the ones that go, unless another one has taken over meanwhile.
    var left: [3]NodeId = undefined;
    for (&left, 0..) |*id, step| id.* = node_of((first + 2 + step) % members_max + 1);
    std.mem.sort(NodeId, &left, {}, is_before);
    try members_change(&members, &left);
    for (&tasks) |*task| try task.await(io);

    var last: [left.len]*Member = undefined;
    for (&last, left) |*member, id| member.* = &members[@intCast(@backingInt(id) - 1)];
    try members_even(&last);
    for (&members) |*member| try member.stop();
    try writers_check(&writers, &last);
}

fn is_before(_: void, a: NodeId, b: NodeId) bool {
    return @backingInt(a) < @backingInt(b);
}

/// Returns when all of `wanted` know that they are the cluster.
fn members_change(members: []Member, wanted: []const NodeId) !void {
    for (members) |*member| member.host.members_want(wanted);
    const start_ms = socket.now_ms(io);
    while (socket.now_ms(io) - start_ms < 20_000) {
        try socket.timeout_of(5).sleep(io);
        for (wanted) |id| {
            var buffer: host_module.MembersBuffer = undefined;
            const now = members[@intCast(@backingInt(id) - 1)].host.members_now(&buffer);
            if (!now.is_settled) break;
            if (!std.mem.eql(NodeId, wanted, now.configuration.voters)) break;
            try testing.expectEqual(0, now.configuration.learners.len);
        } else return;
    }
    return error.TestMembersNotChanged;
}

/// What happens to the leader now and then: it hears nobody, or it gives its place away.
const Trouble = enum { cut, hand_over };

fn writers_run(way: Way, trouble: Trouble) !void {
    var members: [nodes_count]Member = undefined;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (&members, 1..) |*member, id| try member.init(&tmp, id, way);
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
    var term_first: types.Term = .zero;
    for (0..3) |_| {
        try socket.timeout_of(300).sleep(io);
        for (&members) |*member| {
            if (!member.host.status_now().ready) continue;
            if (term_first == .zero) term_first = member.host.leadership().term;
            if (trouble == .hand_over) {
                try hand_over_check(member, &members);
                break;
            }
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
    const all = [_]*Member{ &members[0], &members[1], &members[2] };
    try members_even(&all);
    for (&members) |*member| {
        try member.stop();
        try testing.expectError(error.HostStopped, member.host.append_now("12345678"));
    }
    try writers_check(&writers, &all);
    // Nothing is lost by it, unless there was another change of the leader than those three. An
    // application that is ahead may have been admitted just before.
    const term_last = members[0].host.leadership().term;
    if (trouble != .hand_over or way == .ahead) return;
    if (@backingInt(term_last) != @backingInt(term_first) + 3) return;
    for (&writers) |*writer| try testing.expectEqual(0, writer.lost.items.len);
}

/// `member`, which leads, gives its place away while many write.
fn hand_over_check(member: *Member, members: []Member) !void {
    const before = member.host.leadership();
    try testing.expect(try member.host.hand_over(socket.timeout_of(10_000)));
    const after = member.host.leadership();
    try testing.expect(after.term.order(before.term) == .gt);
    try testing.expect(after.leader != node_of(member.id));
    try testing.expect(!member.host.leads());
    // Whoever leads now takes records soon.
    const next = &members[@intCast(@backingInt(after.leader) - 1)].host;
    while (next.leadership().term == after.term and !next.leads()) {
        try socket.timeout_of(1).sleep(io);
    }
}

fn writer_run(writer: *Writer, seed: u64) anyerror!void {
    return writer.run(seed);
}

/// Waits until every node has applied the whole log of the leader.
fn members_even(members: []const *Member) !void {
    const start_ms = socket.now_ms(io);
    while (socket.now_ms(io) - start_ms < 20_000) {
        try socket.timeout_of(5).sleep(io);
        var last: types.Index = .zero;
        for (members) |member| {
            const status = member.host.status_now();
            if (status.ready) last = status.node.last_index;
        }
        if (last == .zero) continue;
        for (members) |member| {
            if (member.host.status_now().node.applied_index != last) break;
        } else return;
    }
    return error.TestNotSettled;
}

fn writers_check(writers: []const Writer, members: []const *Member) !void {
    const journal = &members[0].journal;
    var found: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer found.deinit(gpa);
    for (journal.numbers.items) |number| {
        try testing.expect(!(try found.getOrPut(gpa, number)).found_existing);
    }
    for (members[1..]) |member| {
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
