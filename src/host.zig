//! synod.host — Runs a node of a cluster in a task of its own, for a whole program (ADR-012).
//!
//!     var host: synod.host.Host = undefined;
//!     try host.init(io, gpa, &options, &configuration, deps);
//!     var running = try io.concurrent(Host.run, .{&host});
//!     // Then start the transport with `host.receiver()`.
//!
//!     const position = try host.append(record); // On the leader.
//!     try host.wait(position, .none);           // A majority has it, and it has been applied.
//!     try host.read_barrier();                  // What was written anywhere before is applied.
//!
//! The driver takes one input after the other and waits for the disk in between. The host lets it
//! do that in one task, `run`. Whoever wants something puts it down here, and `run` takes all that
//! has gathered at once. So everything that is appended while the disk is busy goes down together,
//! in one entry and with one sync, and all reads that wait share one round trip.
//!
//! An error of the store or of the application ends `run`, and every call after that is
//! `HostStopped`. The node must not go on with what it may have failed to write.
//!
//! Allocation: `init` only.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const driver_module = @import("driver.zig");
const interfaces = @import("interfaces.zig");
const machine_module = @import("host/machine.zig");
const raft = @import("raft.zig");
const records_module = @import("host/records.zig");
const tcp = @import("tcp.zig");
const types = @import("types.zig");
const waiting = @import("host/waiting.zig");

const Configuration = types.Configuration;
const Driver = driver_module.Driver;
const LogStore = interfaces.LogStore;
const Machine = machine_module.Machine;
const Message = types.Message;
const Term = types.Term;
const Waiter = waiting.Waiter;

pub const Application = machine_module.Application;

/// Where a record ends in the stream of its term.
pub const Position = struct { term: Term, end: u64 };

pub const Options = struct {
    raft: raft.Config,
    tick_ms: u32,
    /// Most bytes in one record, the same on all nodes. A record may be longer than an entry.
    record_bytes_max: u32,
    /// How much may gather while the disk is busy. Then `append` waits.
    gather_bytes_max: u32,
    /// For tests. Without them the time and the chances of `io`.
    clock: ?interfaces.Clock = null,
    rng: ?interfaces.Rng = null,
};

pub const Deps = struct {
    store: LogStore,
    transport: interfaces.Transport,
    application: Application,
};

pub const Status = struct {
    node: raft.Status,
    /// Whether `append` and `read_barrier` are taken here.
    ready: bool,
    /// Where all records of this node's last term as a leader end, and how far they are applied.
    term: Term,
    appended: u64,
    applied: u64,
};

pub const Host = struct {
    io: Io,
    driver: Driver,
    options: Options,
    machine: Machine,
    chance: Chance,

    // Of `run`.
    /// The bytes that it is proposing: `outgoing[outgoing_at..outgoing_len]` are left.
    outgoing: []u8,
    outgoing_len: usize,
    outgoing_at: usize,
    /// The term in whose stream they are.
    outgoing_term: Term,
    /// Number of the last read that the driver was asked for.
    read_last: u64,
    /// The driver had no room for another read, so this waits for something to happen first.
    read_full: bool,

    /// Of everything below. Never held while the driver runs.
    mutex: Io.Mutex,
    /// Something for `run` to do.
    work: Io.Condition,
    /// `gathered` has room again, or nobody will take it.
    room: Io.Condition,
    phase: enum { running, stopping, stopped },
    status: Status,
    /// What gathers for the next entries.
    gathered: []u8,
    gathered_len: usize,
    /// Whether what `applied` counts can still grow: false once a later term has begun.
    open: bool,
    /// Whether some of that term is hidden in a snapshot, so that nobody knows how far it went.
    skipped: bool,
    messages: waiting.List,
    positions: waiting.List,
    reads: waiting.List,
    /// Number of the next read. All waiters that come before `run` takes it share it.
    read_next: u64,
    change: ?*Change,

    /// The time and the chances of `io`.
    const Chance = struct {
        io: Io,
        prng: std.Random.DefaultPrng,

        pub fn now_ms(chance: *Chance) u64 {
            const nanoseconds = Io.Clock.awake.now(chance.io).nanoseconds;
            return @intCast(@divFloor(nanoseconds, 1_000_000));
        }

        pub fn next_u64(chance: *Chance) u64 {
            return chance.prng.random().int(u64);
        }
    };

    const Change = struct {
        target: *const Configuration,
        result: ConfChangeError!void,
        waiter: Waiter,
    };

    /// Starts from what the store and its snapshot say, or from `configuration` if they say
    /// nothing. `host` must stay where it is until `deinit`.
    pub fn init(
        host: *Host,
        io: Io,
        gpa: Allocator,
        options: *const Options,
        configuration: *const Configuration,
        deps: Deps,
    ) Driver.InitError!void {
        assert(options.record_bytes_max > 0);
        const record_size = records_module.length_size + @as(usize, options.record_bytes_max);
        const gathered_max = @max(options.gather_bytes_max, record_size);
        const outgoing = try gpa.alloc(u8, gathered_max);
        errdefer gpa.free(outgoing);
        const gathered = try gpa.alloc(u8, gathered_max);
        errdefer gpa.free(gathered);
        host.* = .{
            .io = io,
            .driver = undefined,
            .options = options.*,
            .machine = undefined,
            .chance = .{ .io = io, .prng = .init(seed_of(io)) },
            .outgoing = outgoing,
            .outgoing_len = 0,
            .outgoing_at = 0,
            .outgoing_term = .zero,
            .read_last = 0,
            .read_full = false,
            .mutex = .init,
            .work = .init,
            .room = .init,
            .phase = .running,
            .status = undefined,
            .gathered = gathered,
            .gathered_len = 0,
            .open = false,
            .skipped = false,
            .messages = .{},
            .positions = .{},
            .reads = .{},
            .read_next = 1,
            .change = null,
        };
        try host.machine.init(gpa, deps.application, options.record_bytes_max);
        errdefer host.machine.deinit(gpa);
        try host.driver.init(io, gpa, options.raft, .{
            .tick_ms = options.tick_ms,
            .ticks_per_poll_max = options.raft.election_ticks,
        }, configuration, .{
            .store = deps.store,
            .transport = deps.transport,
            .state_machine = .init(&host.machine),
            .clock = options.clock orelse .init(&host.chance),
            .rng = options.rng orelse .init(&host.chance),
        });
        host.status = .{
            .node = host.driver.node.status(),
            .ready = false,
            .term = .zero,
            .appended = 0,
            .applied = 0,
        };
    }

    fn seed_of(io: Io) u64 {
        var bytes: [8]u8 = undefined;
        io.random(&bytes);
        return std.mem.readInt(u64, &bytes, .little);
    }

    /// Precondition: `run` has returned, and nobody is in a call of the host.
    pub fn deinit(host: *Host, gpa: Allocator) void {
        assert(host.positions.first == null);
        assert(host.reads.first == null);
        assert(host.messages.first == null);
        host.driver.deinit(host.io, gpa);
        host.machine.deinit(gpa);
        gpa.free(host.gathered);
        gpa.free(host.outgoing);
        host.* = undefined;
    }

    /// The task. Returns when `stop` has been called or this task is cancelled, and otherwise with
    /// what went wrong with the store or the application.
    pub fn run(host: *Host) (Driver.Fault || Io.Cancelable)!void {
        defer host.close();
        while (try host.wait_for_work()) try host.turn();
    }

    /// Ends `run`, not at once but soon.
    pub fn stop(host: *Host) void {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        if (host.phase == .running) host.phase = .stopping;
        host.work.signal(host.io);
        host.room.broadcast(host.io);
    }

    /// Takes the messages that a `tcp.Transport` receives.
    pub fn receiver(host: *Host) tcp.Receiver {
        return .{ .ptr = host, .vtable = &.{ .receive = receive } };
    }

    pub const AppendError = error{
        /// Another node leads, or none, or this one only begins to. `status().node.leader`.
        NotLeader,
        /// Longer than `record_bytes_max`.
        RecordTooLong,
        HostStopped,
    } || Io.Cancelable;

    /// Puts `record`, which is copied, behind all that were appended before, and returns where it
    /// ends. It waits only while more than `gather_bytes_max` wait for the disk. An error means
    /// that nothing was appended.
    pub fn append(host: *Host, record: []const u8) AppendError!Position {
        if (record.len > host.options.record_bytes_max) return error.RecordTooLong;
        const size = records_module.length_size + record.len;
        const io = host.io;
        try host.mutex.lock(io);
        defer host.mutex.unlock(io);
        while (true) {
            if (host.phase != .running) return error.HostStopped;
            if (!host.status.ready) return error.NotLeader;
            if (size <= host.gathered.len - host.gathered_len) break;
            try host.room.wait(io, &host.mutex);
        }
        host.gathered_len += records_module.put(host.gathered[host.gathered_len..], record);
        host.status.appended += size;
        host.work.signal(io);
        return .{ .term = host.status.term, .end = host.status.appended };
    }

    pub const WaitError = error{
        /// The record is in no log and never will be: another leader came before a majority had it.
        RecordLost,
        /// This node cannot tell any more what became of it.
        RecordUnknown,
        /// Nothing is known yet. This node may have lost its majority.
        Timeout,
        HostStopped,
    } || Io.Cancelable;

    /// Waits until a majority has the record that ends at `position`, and it has been applied here.
    /// `position` is one that `append` of this host returned.
    pub fn wait(host: *Host, position: Position, timeout: Io.Timeout) WaitError!void {
        const io = host.io;
        const deadline = timeout.toDeadline(io);
        var waiter: Waiter = .{ .number = position.end };
        {
            try host.mutex.lock(io);
            defer host.mutex.unlock(io);
            if (try host.settled(position)) return;
            if (host.phase == .stopped) return error.HostStopped;
            host.positions.append(&waiter);
        }
        switch (try waiter.wait(io, &host.mutex, &host.positions, deadline)) {
            .done => {},
            .failed => return error.RecordLost,
            .unknown => return error.RecordUnknown,
            .stopped => return error.HostStopped,
        }
    }

    /// True if `position` has been applied, false if it may still be. Precondition: `mutex` held,
    /// or `run` is not running.
    pub fn settled(host: *const Host, position: Position) error{ RecordLost, RecordUnknown }!bool {
        // This node has led again since.
        if (position.term != host.status.term) return error.RecordUnknown;
        assert(position.end <= host.status.appended);
        if (position.end <= host.status.applied) return true;
        if (host.skipped) return error.RecordUnknown;
        if (!host.open) return error.RecordLost;
        return false;
    }

    pub const ReadError = error{ NotLeader, HostStopped } || Io.Cancelable;

    /// Waits until this node knows that it leads, and has applied all that had been committed by
    /// any leader when this was called (ReadIndex, thesis §6.4). It takes one round trip to a
    /// majority, two at most.
    pub fn read_barrier(host: *Host) ReadError!void {
        const io = host.io;
        var waiter: Waiter = .{ .number = 0 };
        {
            try host.mutex.lock(io);
            defer host.mutex.unlock(io);
            if (host.phase != .running) return error.HostStopped;
            if (!host.status.ready) return error.NotLeader;
            waiter.number = host.read_next;
            host.reads.append(&waiter);
            host.work.signal(io);
        }
        const outcome = waiter.wait(io, &host.mutex, &host.reads, .none) catch |err| switch (err) {
            error.Timeout => unreachable, // proof: there is none.
            error.Canceled => return error.Canceled,
        };
        switch (outcome) {
            .done => {},
            .failed, .unknown => return error.NotLeader,
            .stopped => return error.HostStopped,
        }
    }

    pub const ConfChangeError = raft.ConfChangeError || Driver.Fault || error{HostStopped} ||
        Io.Cancelable;

    /// Begins the change of the cluster to the voters and learners of `target`. It goes on by
    /// itself, and is over when `members` returns `target`. One is made at a time.
    pub fn conf_change(host: *Host, target: *const Configuration) ConfChangeError!void {
        const io = host.io;
        var change: Change = .{
            .target = target,
            .result = error.HostStopped,
            .waiter = .{ .number = 0 },
        };
        {
            try host.mutex.lock(io);
            defer host.mutex.unlock(io);
            if (host.phase != .running) return error.HostStopped;
            if (host.change != null) return error.ConfChangePending;
            host.change = &change;
            host.work.signal(io);
        }
        // `run` takes it soon, and `target` is borrowed until then.
        change.waiter.event.waitUncancelable(io);
        return change.result;
    }

    pub fn status_now(host: *Host) Status {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        return host.status;
    }

    /// `tcp.Receiver`. Returns when the driver has taken the message, which it has not copied.
    fn receive(ptr: *anyopaque, io: Io, message: *const Message) Io.Cancelable!void {
        const host: *Host = @ptrCast(@alignCast(ptr));
        var waiter: Waiter = .{ .number = 0, .message = message };
        {
            try host.mutex.lock(io);
            defer host.mutex.unlock(io);
            // As if it had been lost on the way.
            if (host.phase != .running) return;
            host.messages.append(&waiter);
            host.work.signal(io);
        }
        waiter.event.waitUncancelable(io);
    }

    /// False when there will be none.
    fn wait_for_work(host: *Host) Io.Cancelable!bool {
        const io = host.io;
        const tick_next_ms = host.driver.last_tick_ms + host.options.tick_ms;
        const now_ms = host.driver.deps.clock.now_ms();
        const until: Io.Timeout = .{ .duration = .{
            .raw = .fromMilliseconds(@intCast(tick_next_ms -| now_ms)),
            .clock = .awake,
        } };
        const deadline = until.toDeadline(io);
        try host.mutex.lock(io);
        defer host.mutex.unlock(io);
        while (host.phase == .running and !host.has_work()) {
            host.work.waitTimeout(io, &host.mutex, deadline) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => break,
            };
        }
        return host.phase == .running;
    }

    fn has_work(host: *const Host) bool {
        if (host.messages.first != null or host.change != null) return true;
        if (host.gathered_len > 0 and host.outgoing_at == host.outgoing_len) return true;
        if (host.read_full) return false;
        const newest = host.reads.last orelse return false;
        return newest.number > host.read_last;
    }

    /// Does all that there is to do, once. `run` calls it again and again, and tests by hand.
    pub fn turn(host: *Host) Driver.Fault!void {
        const io = host.io;
        host.read_full = false;
        try host.driver.poll(io);
        host.publish();
        while (host.message_take()) |waiter| {
            defer waiter.event.set(io);
            host.driver.receive(io, waiter.message.?) catch |err| {
                // A message that the node refused changes nothing.
                if (host.driver.stopped) return @errorCast(err);
            };
            host.publish();
        }
        try host.change_make();
        try host.propose();
        try host.read_ask();
    }

    fn message_take(host: *Host) ?*Waiter {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        const first = host.messages.first orelse return null;
        host.messages.remove(first);
        return first;
    }

    /// Proposes what has gathered, as much as an entry takes at a time.
    fn propose(host: *Host) Driver.Fault!void {
        const io = host.io;
        const entry_bytes_max = host.options.raft.message_limits.entry_bytes_max;
        host.outgoing_take();
        while (host.outgoing_at < host.outgoing_len) {
            // They belong to the stream of the term in which they were appended and to no other.
            if (host.outgoing_term != host.driver.node.status().term) {
                host.outgoing_at = host.outgoing_len;
                return;
            }
            const rest = host.outgoing[host.outgoing_at..host.outgoing_len];
            const data = rest[0..@min(rest.len, entry_bytes_max)];
            _ = host.driver.propose(io, data) catch |err| switch (err) {
                // Another turn makes room, as entries are applied and a snapshot is taken.
                error.ProposeLogFull => return,
                // `publish` has said so, or will. The records are lost.
                error.ProposeNotLeader => {
                    host.outgoing_at = host.outgoing_len;
                    return;
                },
                error.ProposeTooLarge => unreachable, // proof: `data` was cut to the limit.
                else => |fault| return fault,
            };
            host.outgoing_at += data.len;
            host.publish();
        }
    }

    fn outgoing_take(host: *Host) void {
        if (host.outgoing_at < host.outgoing_len) return;
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        std.mem.swap([]u8, &host.outgoing, &host.gathered);
        host.outgoing_at = 0;
        host.outgoing_len = host.gathered_len;
        host.outgoing_term = host.status.term;
        host.gathered_len = 0;
        if (host.outgoing_len > 0) host.room.broadcast(host.io);
    }

    fn read_ask(host: *Host) Driver.Fault!void {
        const io = host.io;
        const number = number: {
            host.mutex.lockUncancelable(io);
            defer host.mutex.unlock(io);
            const newest = host.reads.last orelse return;
            if (newest.number <= host.read_last) return;
            assert(newest.number == host.read_next);
            host.read_next += 1;
            break :number newest.number;
        };
        host.driver.read_index(io, number) catch |err| switch (err) {
            error.ReadIndexNotLeader, error.ReadIndexNotReady => {
                host.read_last = number;
                host.reads_finish(.failed);
                return;
            },
            // One of the reads before it is over soon, and then this is asked for again.
            error.ReadIndexFull => {
                host.read_full = true;
                host.read_postpone();
                return;
            },
            else => |fault| return fault,
        };
        host.read_last = number;
        host.publish();
    }

    fn read_postpone(host: *Host) void {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        host.read_next -= 1;
        // Those that came meanwhile have the number after.
        var next = host.reads.first;
        while (next) |waiter| : (next = waiter.next) {
            waiter.number = @min(waiter.number, host.read_next);
        }
    }

    fn change_make(host: *Host) Driver.Fault!void {
        const io = host.io;
        const change = change: {
            host.mutex.lockUncancelable(io);
            defer host.mutex.unlock(io);
            defer host.change = null;
            break :change host.change orelse return;
        };
        defer change.waiter.event.set(io);
        change.result = {};
        host.driver.conf_change(io, change.target) catch |err| {
            change.result = err;
            return if (host.driver.stopped) @errorCast(err);
        };
        host.publish();
    }

    /// Tells everybody what the last call of the driver has changed.
    fn publish(host: *Host) void {
        const io = host.io;
        const node = host.driver.node.status();
        const machine = &host.machine;
        const ready = node.role == .leader and machine.term == node.term;
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);

        const status = &host.status;
        status.applied = machine.own_applied;
        host.open = machine.term == machine.own_term;
        host.skipped = machine.own_skipped;
        host.positions_settle();
        const begins = ready and machine.own_term != node.term;
        if (status.ready and (!ready or begins)) {
            host.gathered_len = 0;
            host.room.broadcast(io);
        }
        if (begins) {
            // All that this node appended in an earlier term has been settled above.
            assert(host.positions.first == null);
            machine.own_begin();
            status.term = node.term;
            status.appended = 0;
            status.applied = 0;
            host.open = true;
            host.skipped = false;
        }
        status.ready = ready;
        status.node = node;
        for (host.driver.reads_done()) |*done| {
            host.reads_finish_locked(done.read.ctx, switch (done.outcome) {
                .ready => .done,
                .failed => .failed,
            });
        }
    }

    fn positions_settle(host: *Host) void {
        var next = host.positions.first;
        while (next) |waiter| {
            next = waiter.next;
            const position: Position = .{ .term = host.status.term, .end = waiter.number };
            const applied = host.settled(position) catch |err| {
                host.positions.finish(host.io, waiter, switch (err) {
                    error.RecordLost => .failed,
                    error.RecordUnknown => .unknown,
                });
                continue;
            };
            if (applied) host.positions.finish(host.io, waiter, .done);
        }
    }

    fn reads_finish(host: *Host, outcome: waiting.Outcome) void {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        host.reads_finish_locked(host.read_last, outcome);
    }

    /// The driver finishes reads in their order, so those before `number` are finished as well.
    fn reads_finish_locked(host: *Host, number: u64, outcome: waiting.Outcome) void {
        while (host.reads.first) |waiter| {
            if (waiter.number > number) return;
            host.reads.finish(host.io, waiter, outcome);
        }
    }

    /// `run` is over: nobody waits any more. Only `run` calls this, and tests that do its work.
    pub fn close(host: *Host) void {
        const io = host.io;
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        host.phase = .stopped;
        host.status.ready = false;
        for ([_]*waiting.List{ &host.messages, &host.positions, &host.reads }) |list| {
            while (list.first) |waiter| list.finish(io, waiter, .stopped);
        }
        if (host.change) |change| {
            change.result = error.HostStopped;
            change.waiter.event.set(io);
            host.change = null;
        }
        host.room.broadcast(io);
    }
};

test {
    _ = @import("host_test.zig");
}
