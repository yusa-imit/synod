//! synod.driver — Executes Effects against Transport / LogStore / StateMachine.
//!
//! Contract: docs/adr/0007-raft-node-contract.md, "Driver". The driver is the `std.Io`
//! boundary (ADR-002): it turns `Clock` time into whole ticks, feeds one `Input` to the pure
//! `raft.Node` per call, and runs the returned `Effects` in phase order: the persist phase
//! (`truncate`, `append`, `save_hard_state`), one `sync`, then `send`, then `apply`.
//!
//! Invariants: every persist effect that a promise to a peer rests on is `unsynced` until `sync`
//! returns, and no vote or ack leaves and nothing is applied that rests on it before
//! (`Unsynced`). The entries that a leader sends are no promise: it sends them first and waits for
//! its own disk then, but takes no answer to them before, for it counts itself among those that
//! have them. A `save_hard_state` that only moves the commit index is no promise either: a node
//! that has forgotten it learns it again, so it waits for the next `sync` and a commit costs none
//! of its own.
//!
//! One sync can do for several calls (ADR-017): `receive_more` and `propose_more` leave it, and
//! the acks that wait for it, to `settle`. Every other call settles first.
//! Phases are asserted non-decreasing as each effect executes. Any `Fault` stops the driver
//! (`stopped`); a stopped driver asserts on every later call and the only recovery is a fresh
//! `Driver.init` over the same store (ADR-006 crash model). A rejected `receive` or `propose`
//! (a `raft.StepError`) mutates nothing and does not stop the driver.
//!
//! Snapshots (ADR-009): a `snapshot_due` effect, always the last of a step, is run as
//! `StateMachine.snapshot` into `snapshot_buffer` (`message_limits.snapshot_bytes_max` bytes,
//! allocated by `init`; one byte more is `SnapshotTooLarge`), `save_snapshot`, `sync`, then
//! `step(.snapshot_saved)`, whose `Effects` are asserted empty. Any failure is a fail-stop
//! `Fault` and the node is never told, so nothing compacts. A state machine that answers
//! `SnapshotLater` is done with it in its own time: `snapshot_finish` saves what it has written
//! as of then, and the log is not compacted before. `init` loads the store's snapshot,
//! restores the state machine from it and replays only `(snapshot.index, commit]`. The install
//! path (item 5) runs `save_snapshot` in the persist phase, `send_snapshot` by loading the stored
//! record and sending it as `install_snapshot` (a missing or different record is `StoreCorrupt`),
//! and `restore` in the apply phase from the record just saved and synced.
//!
//! Allocation: `init` allocates through the node, the snapshot buffer and a scratch slice freed
//! before it returns; no method allocates afterwards, and the driver stores no allocator.
//!
//! Time: `init` reads the clock once as the tick baseline. `poll` converts elapsed milliseconds
//! into whole `tick_ms` ticks, carries the remainder, runs at most `ticks_per_poll_max`, and
//! drops the debt of a longer stall by resetting the baseline to now.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const interfaces = @import("interfaces.zig");
const log = @import("log.zig");
const raft = @import("raft.zig");
const types = @import("types.zig");

const Clock = interfaces.Clock;
const Configuration = types.Configuration;
const Effect = raft.Effect;
const Effects = raft.Effects;
const LogStore = interfaces.LogStore;
const Message = types.Message;
const Rng = interfaces.Rng;
const StateMachine = interfaces.StateMachine;
const Transport = interfaces.Transport;

/// What the store has been given since `sync` has returned the last time.
pub const Unsynced = struct {
    /// Everything up to here is durable.
    synced: types.Index,
    entries: bool = false,
    /// A term or a vote.
    promise: bool = false,

    /// Whether `message` may leave. All but the entries of a leader say what this node has.
    pub fn may_send(unsynced: *const Unsynced, message: *const Message) bool {
        if (unsynced.promise) return false;
        return !unsynced.entries or message.* == .append_entries;
    }

    pub fn may_apply(unsynced: *const Unsynced, last: types.Index) bool {
        return !unsynced.promise and (!unsynced.entries or last.order(unsynced.synced) != .gt);
    }

    fn any(unsynced: *const Unsynced) bool {
        return unsynced.entries or unsynced.promise;
    }
};

/// Acks that wait for one sync. When there are as many, it is time for that.
const acks_max = 64;

/// True when `next` may follow `previous` in one `Effects` view (phases never decrease).
pub fn phase_ordered(previous: Effect.Phase, next: Effect.Phase) bool {
    return @backingInt(next) >= @backingInt(previous);
}

pub const Driver = struct {
    /// Read-only from outside: `node.status()`, `node.entries()`, `node.check_invariants()`.
    node: raft.Node,
    /// Set by the first `Fault`; every later call asserts it clear.
    stopped: bool,
    deps: Deps,
    options: Options,
    /// Clock reading, in milliseconds, up to which ticks have been delivered.
    last_tick_ms: u64,
    /// The term and vote that the store has been given; a peer may hold this node to both.
    promised: Promised,
    /// `snapshot_bytes_max` bytes the state machine snapshots into; owned, freed by `deinit`.
    snapshot_buffer: []u8,
    /// `reads_max` slots: the reads that completed in the last call (`reads_done`); owned.
    reads_done_buffer: []ReadDone,
    reads_done_len: u32,
    unsynced: Unsynced,
    /// What leaves after the next sync, in this order. An ack borrows nothing.
    acks: [acks_max]Message,
    acks_len: u32,

    const Promised = struct { term: types.Term, vote: types.NodeId };

    /// `tick_ms` is the logical tick length; at most `ticks_per_poll_max` ticks run per `poll`.
    pub const Options = struct { tick_ms: u32, ticks_per_poll_max: u32 };
    pub const Deps = struct {
        store: LogStore,
        transport: Transport,
        state_machine: StateMachine,
        clock: Clock,
        rng: Rng,
    };
    /// `LogStore.UpdateError` is a subset of `WriteError`.
    pub const Fault = LogStore.WriteError || LogStore.ReadError || StateMachine.ApplyError ||
        StateMachine.RestoreError || error{SnapshotTooLarge};
    pub const ReadOutcome = enum(u8) { ready = 1, failed = 2 };
    pub const ReadDone = struct { read: raft.Read, outcome: ReadOutcome };
    pub const InitError = raft.InitError || LogStore.ReadError || StateMachine.RestoreError;

    /// Restores the node from `deps.store` (hard state, snapshot if any, and the log above it),
    /// restores the state machine from the snapshot and starts the tick clock. Precondition:
    /// `options.tick_ms > 0` and `options.ticks_per_poll_max > 0`. Without a snapshot the node
    /// starts from `configuration`; with one, from the snapshot's.
    pub fn init(
        driver: *Driver,
        io: Io,
        gpa: Allocator,
        config: raft.Config,
        options: Options,
        configuration: *const Configuration,
        deps: Deps,
    ) InitError!void {
        _ = io; // Reserved by ADR-002: the only place real I/O would enter.
        assert(options.tick_ms > 0);
        assert(options.ticks_per_poll_max > 0);

        const record = try deps.store.load_snapshot();
        var base = log.Base.zero;
        var restore_configuration = configuration.*;
        if (record) |found| {
            base = .{ .index = found.snapshot.index, .term = found.snapshot.term };
            restore_configuration = found.configuration;
        }
        const last_index = @backingInt(deps.store.last_index());
        // Store data, not a caller contract: refuse before sizing the scratch slice from it.
        if (last_index < @backingInt(base.index)) return error.StoreCorrupt;
        const tail_len = last_index - @backingInt(base.index);
        if (tail_len > config.log_entries_max) return error.RestoreLogFull;
        const scratch = try gpa.alloc(types.Entry, @intCast(tail_len));
        defer gpa.free(scratch);

        for (scratch, @backingInt(base.index) + 1..) |*slot, index| {
            slot.* = try deps.store.get(@fromBackingInt(@intCast(index)));
        }
        const restore: raft.Restore = .{
            .hard_state = try deps.store.load_hard_state(),
            .snapshot = base,
            .entries = scratch,
            .configuration = restore_configuration,
        };
        try driver.node.init(gpa, config, &restore, deps.rng);
        errdefer driver.node.deinit(gpa);

        const buffer_len: usize = @intCast(config.message_limits.snapshot_bytes_max);
        driver.snapshot_buffer = try gpa.alloc(u8, buffer_len);
        errdefer gpa.free(driver.snapshot_buffer);

        driver.reads_done_buffer = try gpa.alloc(ReadDone, config.reads_max);
        errdefer gpa.free(driver.reads_done_buffer);
        driver.reads_done_len = 0;

        // Last, so a refused restart never touches the state machine: the store and the node
        // have accepted the snapshot before the machine is told to load it.
        if (record) |found| {
            var reader = std.Io.Reader.fixed(found.snapshot.data);
            try deps.state_machine.restore(&reader);
        }
        driver.stopped = false;
        driver.promised = .{ .term = restore.hard_state.term, .vote = restore.hard_state.vote };
        driver.deps = deps;
        driver.options = options;
        driver.last_tick_ms = deps.clock.now_ms();
        driver.unsynced = .{ .synced = deps.store.last_index() };
        driver.acks_len = 0;
        assert(!driver.stopped);
        assert(driver.snapshot_buffer.len == config.message_limits.snapshot_bytes_max);
    }

    /// An upper bound, in bytes, on everything `init` allocates for `config`: the node's
    /// allocations, the snapshot buffer and the restore scratch slice, alignment slack
    /// included (ADR-008). The scratch slice (`log_entries_max` entries) is live while the node
    /// allocates, so they all add up. Precondition: a coherent `config`.
    pub fn init_bytes_max(config: *const raft.Config) u64 {
        const node_bytes = raft.Node.init_bytes_max(config);
        const scratch_bytes = @as(u64, config.log_entries_max) * @sizeOf(types.Entry) +
            @alignOf(types.Entry) - 1;
        assert(node_bytes > 0);
        assert(scratch_bytes >= config.log_entries_max);
        const reads_bytes = @as(u64, config.reads_max) * @sizeOf(ReadDone) + @alignOf(ReadDone) - 1;
        return node_bytes + scratch_bytes + config.message_limits.snapshot_bytes_max + reads_bytes;
    }

    pub fn deinit(driver: *Driver, io: Io, gpa: Allocator) void {
        _ = io;
        assert(driver.node.effects.len > 0);
        gpa.free(driver.reads_done_buffer);
        driver.reads_done_buffer = &.{};
        gpa.free(driver.snapshot_buffer);
        driver.snapshot_buffer = &.{};
        driver.node.deinit(gpa);
        assert(driver.snapshot_buffer.len == 0);
    }

    /// Delivers `message` to the node and executes the effects. Precondition: not stopped.
    pub fn receive(
        driver: *Driver,
        io: Io,
        message: *const Message,
    ) (raft.ReceiveError || Fault)!void {
        try driver.receive_more(io, message);
        try driver.settle(io);
    }

    /// As `receive`, but what the message brings to the disk may wait there for that of others, and
    /// its answer with it, until `settle`. The message is not borrowed any longer than this call.
    pub fn receive_more(
        driver: *Driver,
        io: Io,
        message: *const Message,
    ) (raft.ReceiveError || Fault)!void {
        assert(!driver.stopped);
        // A leader counts itself among those that have its entries. And what is not from a leader
        // makes effects that must not wait.
        const is_leader = driver.node.status().role == .leader;
        if (is_leader or message.* != .append_entries) try driver.settle(io);
        driver.reads_done_len = 0;
        const effects = driver.node.step(.{ .message = message }) catch |err| {
            // A message input cannot produce a `Propose*` error, so the cast only narrows.
            return @errorCast(err);
        };
        try driver.execute(effects);
        assert(!driver.stopped);
    }

    /// One sync for all that the calls before have left to it, and then their acks.
    /// Precondition: not stopped.
    pub fn settle(driver: *Driver, io: Io) Fault!void {
        _ = io;
        assert(!driver.stopped);
        errdefer driver.stopped = true;
        try driver.sync();
    }

    /// Where a proposal stands in the log. It is committed once an entry of this term is applied at
    /// this index, and lost for good once one of another term is. While neither has happened and
    /// this node leads at this term it is on its way. If the node stops leading (`status()` after
    /// any call), nobody can say any more: whoever waits has to be told that it may or may not have
    /// been done.
    pub const Proposed = struct { index: types.Index, term: types.Term };

    /// Proposes `data` to the node (leader only) and executes the effects.
    /// Precondition: not stopped.
    pub fn propose(
        driver: *Driver,
        io: Io,
        data: []const u8,
    ) (raft.ProposeError || Fault)!Proposed {
        const proposed = try driver.propose_more(io, data);
        try driver.settle(io);
        return proposed;
    }

    /// As `propose`, but it does not wait for the disk of this node: `settle` does.
    pub fn propose_more(
        driver: *Driver,
        io: Io,
        data: []const u8,
    ) (raft.ProposeError || Fault)!Proposed {
        _ = io;
        assert(!driver.stopped);
        driver.reads_done_len = 0;
        const before = driver.node.status();
        const effects = driver.node.step(.{ .propose = data }) catch |err| {
            // A propose input cannot produce a message error, so the cast only narrows.
            return @errorCast(err);
        };
        const index: types.Index = @fromBackingInt(@intCast(@backingInt(before.last_index) + 1));
        try driver.execute(effects);
        assert(!driver.stopped);
        assert(driver.node.status().last_index.order(index) != .lt);
        return .{ .index = index, .term = before.term };
    }

    /// Starts the change of the cluster to `target` (leader only, voters and learners, settled) and
    /// executes the effects. It is over when `node.configuration_current()` has no outgoing voters
    /// and `status().configuration_index` is committed; one is made at a time. Precondition: not
    /// stopped. A refused change returns its error and changes nothing.
    pub fn conf_change(
        driver: *Driver,
        io: Io,
        target: *const Configuration,
    ) (raft.ConfChangeError || Fault)!void {
        try driver.settle(io);
        driver.reads_done_len = 0;
        const effects = driver.node.step(.{ .conf_change = target }) catch |err| {
            // A conf-change input cannot produce a message, propose or read error.
            return @errorCast(err);
        };
        try driver.execute(effects);
        try driver.settle(io);
        assert(!driver.stopped);
    }

    /// Stops leading, if this node does, because its state machine has what no log has. Another
    /// node leads next, or this one again at a later term. Precondition: not stopped.
    pub fn resign(driver: *Driver, io: Io) Fault!void {
        try driver.settle(io);
        driver.reads_done_len = 0;
        const effects = driver.node.step(.resign) catch unreachable; // proof: it carries nothing
        // that could be wrong.
        try driver.execute(effects);
        try driver.settle(io);
        assert(driver.node.status().role != .leader);
    }

    /// Tells another node to lead, if this one does and another one has the whole log, and returns
    /// whether it did. This one leads on until the other has won: call this again after a while if
    /// it still does, and propose nothing meanwhile. Precondition: not stopped.
    pub fn hand_over(driver: *Driver, io: Io) Fault!bool {
        try driver.settle(io);
        driver.reads_done_len = 0;
        const effects = driver.node.step(.hand_over) catch unreachable; // proof: it carries nothing
        // that could be wrong.
        var told = false;
        for (effects.items) |*effect| switch (effect.*) {
            .send => |*message| told = told or message.* == .timeout_now,
            else => {},
        };
        try driver.execute(effects);
        try driver.settle(io);
        assert(!driver.stopped);
        return told;
    }

    /// Registers a ReadIndex read (leader only) and executes the effects. The read completes in
    /// a later call, visible through `reads_done` (`ready` or `failed`). Precondition: not
    /// stopped. A refused read returns its error and records nothing.
    pub fn read_index(
        driver: *Driver,
        io: Io,
        ctx: u64,
    ) (raft.ReadIndexError || Fault)!void {
        try driver.settle(io);
        driver.reads_done_len = 0;
        const effects = driver.node.step(.{ .read_index = ctx }) catch |err| {
            // A read input cannot produce a message, propose or conf-change error.
            return @errorCast(err);
        };
        try driver.execute(effects);
        try driver.settle(io);
        assert(!driver.stopped);
    }

    /// The reads that completed in the last `receive`, `propose`, `poll` or `read_index` call,
    /// in effect order; borrowed until the next such call.
    pub fn reads_done(driver: *const Driver) []const ReadDone {
        assert(driver.reads_done_len <= driver.reads_done_buffer.len);
        return driver.reads_done_buffer[0..driver.reads_done_len];
    }

    /// Turns elapsed clock time into ticks and steps the node once per tick.
    /// Precondition: not stopped, and the injected clock never runs backwards.
    pub fn poll(driver: *Driver, io: Io) Fault!void {
        try driver.settle(io);
        const now_ms = driver.deps.clock.now_ms();
        assert(now_ms >= driver.last_tick_ms);
        driver.reads_done_len = 0;

        const elapsed_ticks = @divFloor(now_ms - driver.last_tick_ms, driver.options.tick_ms);
        const run_count: u64 = @min(elapsed_ticks, driver.options.ticks_per_poll_max);
        if (elapsed_ticks > run_count) {
            driver.last_tick_ms = now_ms;
        } else {
            driver.last_tick_ms += run_count * driver.options.tick_ms;
        }
        assert(driver.last_tick_ms <= now_ms);

        for (0..run_count) |_| {
            const effects = driver.node.step(.tick) catch unreachable; // proof: a tick input
            // carries no message or data, so no `StepError` variant can occur.
            try driver.execute(effects);
            try driver.settle(io);
        }
    }

    /// The snapshot that is still to come from a state machine that said `SnapshotLater`, or null.
    /// It is not wanted any more once a leader's snapshot has taken its place.
    pub fn snapshot_awaited(driver: *Driver) ?log.Base {
        assert(!driver.stopped);
        const due = driver.node.snapshot_awaited() orelse return null;
        return due.snapshot;
    }

    /// Saves `data`, the state as of `snapshot_awaited`, which must not be null, and compacts the
    /// log. `StoreFull` and every other error stop the driver.
    pub fn snapshot_finish(driver: *Driver, io: Io, data: []const u8) Fault!void {
        try driver.settle(io);
        driver.reads_done_len = 0;
        errdefer driver.stopped = true;
        if (data.len > driver.snapshot_buffer.len) return error.SnapshotTooLarge;
        const due = driver.node.snapshot_awaited().?;
        try driver.snapshot_store(&due, data);
    }

    /// Nothing comes of `snapshot_awaited`, which must not be null. The node soon asks for a new
    /// one.
    pub fn snapshot_abandon(driver: *Driver) void {
        assert(!driver.stopped);
        driver.reads_done_len = 0;
        const index = driver.node.snapshot_awaited().?.snapshot.index;
        const input: raft.Input = .{ .snapshot_abandoned = index };
        const effects = driver.node.step(input) catch unreachable; // proof: `index` is pending.
        assert(effects.items.len == 0);
    }

    /// Runs a `snapshot_due`: the state machine into `snapshot_buffer`, `save_snapshot`, `sync`,
    /// then `snapshot_saved` to the node. Precondition: nothing is unsynced and `due` is the last
    /// effect of the step (it borrows node storage that `snapshot_saved` is allowed to move).
    fn snapshot_save(driver: *Driver, due: *const raft.SnapshotDue) Fault!void {
        assert(!driver.stopped);
        assert(due.snapshot.index != .zero);
        assert(due.snapshot.term != .zero);
        var writer = std.Io.Writer.fixed(driver.snapshot_buffer);

        driver.deps.state_machine.snapshot(&writer) catch |err| switch (err) {
            error.WriteFailed => return error.SnapshotTooLarge,
            error.StateMachineFailed => return error.StateMachineFailed,
            error.SnapshotLater => return,
        };
        writer.flush() catch |err| switch (err) {
            error.WriteFailed => return error.SnapshotTooLarge,
        };
        try driver.snapshot_store(due, writer.buffered());
    }

    fn snapshot_store(driver: *Driver, due: *const raft.SnapshotDue, data: []const u8) Fault!void {
        const store = driver.deps.store;
        const snapshot: types.Snapshot = .{
            .index = due.snapshot.index,
            .term = due.snapshot.term,
            .data = data,
        };
        const index = due.snapshot.index;
        try store.save_snapshot(&snapshot, &due.configuration);
        try store.sync();

        // The node awaits exactly `index` and none was confirmed since, so no
        // `StepError` applies to `snapshot_saved`.
        const input: raft.Input = .{ .snapshot_saved = index };
        const confirmed = driver.node.step(input) catch unreachable; // proof: see above.
        assert(confirmed.items.len == 0);
        assert(driver.node.status().snapshot_index == index);
    }

    /// Runs a `send_snapshot`: loads the stored record, which must be exactly `send.snapshot`
    /// (else `StoreCorrupt`), and sends an `install_snapshot` over it. The record is borrowed
    /// from the store until its next mutating call, which `Transport.send` does not make.
    fn snapshot_send(driver: *Driver, send: *const raft.SnapshotSend) Fault!void {
        assert(!driver.stopped);
        assert(send.snapshot.index != .zero);
        const record = (try driver.deps.store.load_snapshot()) orelse return error.StoreCorrupt;
        if (record.snapshot.index != send.snapshot.index) return error.StoreCorrupt;
        if (record.snapshot.term != send.snapshot.term) return error.StoreCorrupt;

        const message: Message = .{ .install_snapshot = .{
            .header = send.header,
            .snapshot = record.snapshot,
            .configuration = record.configuration,
        } };
        driver.deps.transport.send(&message);
    }

    /// Runs a `restore`: the state machine from the stored snapshot, which the persist phase
    /// just saved and synced and must be exactly at `index` (else `StoreCorrupt`).
    fn snapshot_restore(driver: *Driver, index: types.Index) Fault!void {
        assert(!driver.stopped);
        assert(index != .zero);
        const record = (try driver.deps.store.load_snapshot()) orelse return error.StoreCorrupt;
        if (record.snapshot.index != index) return error.StoreCorrupt;

        var reader = std.Io.Reader.fixed(record.snapshot.data);
        try driver.deps.state_machine.restore(&reader);
    }

    /// Appends `reads` to `reads_done` with `outcome`. Never overflows: the node holds at most
    /// `reads_max` reads and a call completes each read at most once (only `read_index` adds one).
    fn reads_record(driver: *Driver, reads: []const raft.Read, outcome: ReadOutcome) void {
        const buffer = driver.reads_done_buffer;
        assert(driver.reads_done_len <= buffer.len);
        assert(reads.len <= buffer.len - driver.reads_done_len);
        for (reads) |read| {
            buffer[driver.reads_done_len] = .{ .read = read, .outcome = outcome };
            driver.reads_done_len += 1;
        }
    }

    /// Whether saving `hard_state` needs a `sync` before anything is sent: only if it holds a term
    /// or vote that the store did not have.
    fn promises(driver: *Driver, hard_state: *const types.HardState) bool {
        const given = driver.promised;
        assert(hard_state.term.order(given.term) != .lt);
        driver.promised = .{ .term = hard_state.term, .vote = hard_state.vote };
        return hard_state.term != given.term or hard_state.vote != given.vote;
    }

    /// Runs one step's effects in order, and leaves what may wait for `sync`.
    fn execute(driver: *Driver, effects: Effects) Fault!void {
        errdefer driver.stopped = true;
        const store = driver.deps.store;
        const unsynced = &driver.unsynced;
        var previous: Effect.Phase = .persist;

        for (effects.items) |*effect| {
            const phase = effect.phase();
            assert(phase_ordered(previous, phase));
            previous = phase;
            switch (effect.*) {
                .truncate => |from| {
                    try store.truncate(from);
                    unsynced.entries = true;
                    const before = @backingInt(from) - 1;
                    unsynced.synced = @fromBackingInt(@min(@backingInt(unsynced.synced), before));
                },
                .append => |entries| {
                    try store.append(entries);
                    unsynced.entries = true;
                },
                .save_hard_state => |*hard_state| {
                    try store.save_hard_state(hard_state);
                    if (driver.promises(hard_state)) unsynced.promise = true;
                },
                .send => |*message| try driver.message_send(message),
                .apply => |entries| {
                    if (!unsynced.may_apply(entries[entries.len - 1].index)) try driver.sync();
                    for (entries) |*entry| try driver.deps.state_machine.apply(entry);
                },
                .leader_changed => {},
                .read_ready => |reads| driver.reads_record(reads, .ready),
                .read_failed => |reads| driver.reads_record(reads, .failed),
                .save_snapshot => |*record| {
                    try store.save_snapshot(&record.snapshot, &record.configuration);
                    unsynced.promise = true;
                },
                .send_snapshot => |*send| try driver.snapshot_send(send),
                .restore => |index| {
                    try driver.sync();
                    try driver.snapshot_restore(index);
                },
                // The last effect of the step (ADR-009): `snapshot_saved` replaces the view.
                .snapshot_due => |*due| {
                    try driver.sync();
                    try driver.snapshot_save(due);
                },
            }
        }
    }

    fn message_send(driver: *Driver, message: *const Message) Fault!void {
        if (driver.unsynced.may_send(message)) return driver.deps.transport.send(message);
        if (message.* != .append_entries_response or driver.acks_len == acks_max) {
            try driver.sync();
            return driver.deps.transport.send(message);
        }
        driver.acks[driver.acks_len] = message.*;
        driver.acks_len += 1;
    }

    /// Makes all that the store has been given durable, and sends the acks that wait for it.
    fn sync(driver: *Driver) Fault!void {
        const store = driver.deps.store;
        if (!driver.unsynced.any()) {
            assert(driver.acks_len == 0);
            return;
        }
        try store.sync();
        driver.unsynced = .{ .synced = store.last_index() };
        for (driver.acks[0..driver.acks_len]) |*ack| driver.deps.transport.send(ack);
        driver.acks_len = 0;
    }
};

test "driver: module compiles" {
    std.testing.refAllDecls(@This());
}

test {
    _ = @import("driver_test.zig");
    _ = @import("driver_init_bytes_test.zig");
    _ = @import("driver_snapshot_test.zig");
    _ = @import("driver_install_test.zig");
    _ = @import("driver_read_test.zig");
}
