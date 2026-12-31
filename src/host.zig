//! synod.host — Runs a node of a cluster in a task of its own, for a whole program (ADR-012,
//! ADR-013, ADR-014).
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
//! in one entry and with one sync, so do the messages that have come from the others, and all reads
//! that wait share one round trip.
//!
//! Snapshots are files. One is written while the node goes on, in a task that `run` starts, and
//! another such task carries it to a node that has fallen behind the log.
//!
//! An application may do what a record says before it appends it (`Options.ahead`). A database
//! needs that whose commands read and write: what it appends is what a command has changed.
//!
//!     lock();                                        // The lock of the application.
//!     if (host.admission() != .admitted) {           // Nothing has been done yet.
//!         unlock();
//!         return host.room_wait();                   // Then begin again.
//!     }
//!     const effects = do(command);
//!     const position = try host.append_now(effects); // Never waits.
//!     unlock();
//!     try host.wait(position, .none);                // Then answer.
//!
//! The cluster gets the nodes that the application wants, and loses those that it does not:
//! `members_want`.
//!
//! If a later leader does not have what was appended, the host makes the application start again
//! from the last snapshot and the log.
//!
//! An application that keeps its data on a disk itself says so with `Application.Keep`. Then a
//! snapshot is a few bytes, and the data is only sent to a node that has fallen behind the log.
//!
//! An error of the store, of a file or of the application ends `run`, and every call after that is
//! `HostStopped`. The node must not go on with what it may have failed to write.
//!
//! Allocation: what gathers for the disk, a record that spans entries, and what `std.Io` needs for
//! the two tasks. All else is of `init`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const driver_module = @import("driver.zig");
const files_module = @import("host/files.zig");
const header_module = @import("host/header.zig");
const interfaces = @import("interfaces.zig");
const machine_module = @import("host/machine.zig");
const members_module = @import("host/members.zig");
const raft = @import("raft.zig");
const records_module = @import("host/records.zig");
const tcp = @import("tcp.zig");
const types = @import("types.zig");
const waiting = @import("host/waiting.zig");

const Configuration = types.Configuration;
const Driver = driver_module.Driver;
const Files = files_module.Files;
const Header = header_module.Header;
const LogStore = interfaces.LogStore;
const Machine = machine_module.Machine;
const Message = types.Message;
const NodeId = types.NodeId;
const SnapshotFile = interfaces.SnapshotFile;
const Term = types.Term;
const Waiter = waiting.Waiter;

pub const Application = machine_module.Application;

/// What a snapshot takes in the log and in a message, however long its file is:
/// `raft.Config.message_limits.snapshot_bytes_max` is this.
pub const snapshot_bytes = files_module.name_size;

/// Where a record ends in the stream of its term.
pub const Position = header_module.Position;

pub const Options = struct {
    raft: raft.Config,
    tick_ms: u32,
    /// Most bytes in one record, the same on all nodes. A record may be longer than an entry.
    record_bytes_max: u32,
    /// How much may gather while the disk is busy. Then `append` waits.
    gather_bytes_max: u32,
    /// The application does what a record says before it appends it.
    ahead: bool = false,
    /// Without it a power cut can take a snapshot that the log relies on. For tests.
    files_sync: bool = true,
    /// For tests. Without them the time and the chances of `io`.
    clock: ?interfaces.Clock = null,
    rng: ?interfaces.Rng = null,
};

/// Room for the numbers of a configuration, and for those of its settled voters.
pub const MembersBuffer = [raft.membership.conf_ids_max + types.voters_max]NodeId;

/// The nodes of the cluster, as far as this node knows.
pub const MembersNow = struct {
    /// While a change is under way both the voters and the outgoing ones have a say.
    configuration: Configuration,
    /// Whether no change is under way.
    is_settled: bool,
    /// The voters that do not depend on a change that is under way. A new one is not among them
    /// before the cluster can go on with it in the place of an old one.
    voters_settled: []const NodeId,
};

pub const Deps = struct {
    store: LogStore,
    transport: interfaces.Transport,
    /// Carries the files of snapshots. `tcp.Transport` is both.
    file_transport: interfaces.FileTransport,
    /// For the files of snapshots and nothing else, opened to be iterated. Open until `deinit`.
    /// Whoever makes it has to sync the directory it is in, or a power cut can take it away with
    /// the snapshot that the log goes on from.
    dir: Io.Dir,
    application: Application,
};

/// Who leads the cluster, as far as this node knows.
pub const Leadership = struct {
    term: Term,
    /// `.none` if this node knows of nobody.
    leader: NodeId,
    /// This node does, and takes records.
    ready: bool,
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
    gpa: Allocator,
    driver: Driver,
    deps: Deps,
    files: Files,
    options: Options,
    machine: Machine,
    chance: Chance,

    // Of `run`.
    /// The bytes that it is proposing: those from `outgoing_at` on are left.
    outgoing: std.ArrayList(u8),
    outgoing_at: usize,
    /// The term in whose stream they are, and how much of that stream has been proposed.
    outgoing_term: Term,
    proposed: u64,
    /// Number of the last read that the driver was asked for.
    read_last: u64,
    /// The driver had no room for another read, so this waits for something to happen first.
    read_full: bool,
    /// Another node has been told to lead, and is not told again before this time.
    left_until_ms: u64,
    /// The snapshot that is being written, but for its `state`.
    job: Job,
    /// It has been written, and waits until all that is in it is in the log for good.
    job_waits: bool,
    /// Of `run`.
    members: members_module.Members,
    helpers: Io.Group,

    /// Of the task that writes snapshots, of the one that sends them, of the one that receives.
    writing: *files_module.Writing,
    reading: *files_module.Reading,
    receiving: *files_module.Writing,
    /// Of the task that sends them, if the application keeps its state on a disk itself.
    gathering: ?*files_module.Writing,

    /// Of everything below. Never held while the driver runs.
    mutex: Io.Mutex,
    /// Something for `run` to do.
    work: Io.Condition,
    /// `gathered` has room again, or nobody will take it.
    room: Io.Condition,
    /// Another node leads, or this one begins or ends to.
    leadership_changed: Io.Condition,
    /// Something for the task that writes snapshots, or for the one that sends them.
    job_ready: Io.Condition,
    errand_ready: Io.Condition,
    phase: enum { running, stopping, stopped },
    status: Status,
    /// While this node leads: how far the others are.
    peers: [raft.peers_max]raft.Peer,
    peers_len: usize,
    /// The voters, the outgoing ones, the learners and the settled voters, one after the other.
    member_ids: MembersBuffer,
    members_len: struct { voters: usize, outgoing: usize, learners: usize, settled: usize },
    /// What `members_want` was told, until `run` has taken it.
    wanted: [types.voters_max]NodeId,
    wanted_len: usize,
    /// `status.ready` without `astray`, for `leads`.
    ready: std.atomic.Value(bool),
    /// What gathers for the next entries.
    gathered: std.ArrayList(u8),
    /// The application has done something that could not be appended (`Options.ahead`).
    astray: bool,
    /// How many wait in `hand_over`. While there are some this node takes nothing more.
    leaving: u32,
    /// One of them has just come, and `run` has yet to see it.
    leaving_new: bool,
    /// The term whose whole stream the application has, up to `appended`, and nothing after it.
    ahead_term: ?Term,
    /// Whether what `applied` counts can still grow: false once a later term has begun.
    open: bool,
    /// Whether nobody can say how far that term went: some of it is hidden in a snapshot, or this
    /// node has left the cluster.
    skipped: bool,
    messages: waiting.List,
    positions: waiting.List,
    reads: waiting.List,
    /// Number of the next read. All waiters that come before `run` takes it share it.
    read_next: u64,
    change: ?*Change,
    errand: Errand,
    /// The last file with all of the state that was made for another node, if there is one.
    whole: ?SnapshotFile,
    /// The last file that another node has sent, or is sending if `receiving_now`. The message that
    /// it belongs to comes after it.
    received: ?SnapshotFile,
    receiving_now: bool,

    /// A snapshot on its way to the disk.
    const Job = struct {
        /// `wanted` has yet to be held, and `held` to be written. `useless`: the application had
        /// gone on by then, or has abandoned it. Of `mutex`, like `end`.
        state: enum { none, wanted, held, writing, written, useless, failed },
        /// Null if the application only has to see to it that it is on its own disk.
        held: ?Application.Held,
        /// How much of the stream of `term` it has. Not known while it is `wanted`.
        term: Term,
        end: u64,
        index: u64,
        header: std.ArrayList(u8),
        name: SnapshotFile,

        const nothing: Job = .{
            .state = .none,
            .held = null,
            .term = .zero,
            .end = 0,
            .index = 0,
            .header = .empty,
            .name = undefined,
        };

        fn release(job: *Job) void {
            if (job.held) |held| held.vtable.release(held.ptr);
            job.held = null;
        }
    };

    /// A snapshot on its way to another node.
    const Errand = struct {
        state: enum { none, wanted, sending, delivered },
        to: NodeId,
        /// The one in the node's log.
        file: SnapshotFile,
        /// What the other node was sent. The state is in it.
        sent: SnapshotFile,
        /// A delivered one is forgotten then. The node has long asked for the message to be sent.
        until_ms: u64,

        const nothing: Errand = .{
            .state = .none,
            .to = .none,
            .file = undefined,
            .sent = undefined,
            .until_ms = 0,
        };
    };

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

    /// `LogLost`: the application keeps what records have led to, but there is no log. Whatever
    /// this node has promised to the others is forgotten, so it must not go on under its number.
    pub const InitError = Driver.InitError || error{LogLost};

    /// Starts from what the store and its snapshot say, or from `configuration` if they say
    /// nothing. `host` must stay where it is until `deinit`.
    pub fn init(
        host: *Host,
        io: Io,
        gpa: Allocator,
        options: *const Options,
        configuration: *const Configuration,
        deps: Deps,
    ) InitError!void {
        assert(options.record_bytes_max > 0);
        assert(options.raft.message_limits.snapshot_bytes_max >= snapshot_bytes);
        if (options.ahead) assert(has_room_for_ahead(options));
        const writing = try gpa.create(files_module.Writing);
        errdefer gpa.destroy(writing);
        const reading = try gpa.create(files_module.Reading);
        errdefer gpa.destroy(reading);
        const receiving = try gpa.create(files_module.Writing);
        errdefer gpa.destroy(receiving);
        const keep = deps.application.vtable.keep;
        const gathering = if (keep != null) try gpa.create(files_module.Writing) else null;
        errdefer if (gathering) |some| gpa.destroy(some);
        host.* = blank(io, gpa, options, deps);
        host.writing = writing;
        host.reading = reading;
        host.receiving = receiving;
        host.gathering = gathering;
        try host.machine.init(
            gpa,
            deps.application,
            if (options.ahead) .{ .ptr = host, .vtable = &.{
                .appended = own_appended,
                .close = own_close,
            } } else null,
            deps.store,
            &host.files,
            options.record_bytes_max,
        );
        errdefer host.machine.deinit(gpa);
        if (host.machine.have.order(.zero) == .gt and try is_blank(deps.store)) {
            return error.LogLost;
        }
        try host.driver.init(io, gpa, options.raft, .{
            .tick_ms = options.tick_ms,
            .ticks_per_poll_max = options.raft.election_ticks,
        }, configuration, .{
            .store = deps.store,
            .transport = .init(host),
            .state_machine = .init(&host.machine),
            .clock = options.clock orelse .init(&host.chance),
            .rng = options.rng orelse .init(&host.chance),
        });
        host.status.node = host.driver.node.status();
        host.members_publish();
        host.files_tidy();
    }

    pub const BeginError = Files.Error || LogStore.ReadError || LogStore.WriteError ||
        Application.Held.WriteError || error{ LogLost, OutOfMemory };

    /// For an application that has something already when its cluster begins. The log of this node,
    /// `self`, begins with a snapshot of that, and so all nodes that come into the cluster later
    /// get it. The others must not begin a cluster of their own meanwhile: this one is the only
    /// member at first (`members_want`), and theirs is a configuration of only `self`.
    ///
    /// Before `init`, which restores the application from that snapshot. It does nothing if the log
    /// has something, so it may be called at every start. `LogLost`: the application has records of
    /// a log that is not here.
    pub fn begin(io: Io, gpa: Allocator, self: NodeId, sync: bool, deps: Deps) BeginError!void {
        const store = deps.store;
        if (store.last_index() != .zero) return;
        if (try store.load_snapshot() != null) return;
        const application = deps.application;
        const first: Position = .{ .term = begun_term, .end = 0 };
        const held = held: {
            application.enter();
            defer application.leave();
            if (application.vtable.keep) |keep| {
                if (keep.has(application.ptr).order(.zero) != .eq) return error.LogLost;
            }
            break :held try application.vtable.hold(application.ptr);
        };
        defer held.vtable.release(held.ptr);
        const header: Header = .{
            .index = 1,
            .term = first.term,
            .ended = 0,
            .partial_len = 0,
            .last = first,
            .has = first,
            .is_whole = true,
        };
        const files: Files = .{ .io = io, .dir = deps.dir, .sync = sync };
        const writing = try gpa.create(files_module.Writing);
        defer gpa.destroy(writing);
        try files.create(.own, writing);
        {
            errdefer writing.discard();
            try writing.interface().writeAll(&header.encode());
            try held.vtable.write(held.ptr, writing.interface());
        }
        const name = files_module.name_encode(&try writing.commit(header.index));
        // A snapshot of a term that the node does not know of would be refused after a crash.
        const hard_state = try store.load_hard_state();
        if (hard_state.term.order(first.term) == .lt) {
            const promised: types.HardState = .{
                .term = first.term,
                .vote = .none,
                .commit_index = .zero,
            };
            try store.save_hard_state(&promised);
            try store.sync();
        }
        try store.save_snapshot(
            &.{ .index = @fromBackingInt(header.index), .term = first.term, .data = &name },
            &.{ .voters = &.{self}, .voters_outgoing = &.{}, .learners = &.{} },
        );
        try store.sync();
    }

    /// Of the snapshot that a log may begin with. Nobody has led in it.
    const begun_term: Term = @fromBackingInt(1);

    fn is_blank(store: LogStore) LogStore.ReadError!bool {
        if (store.last_index() != .zero) return false;
        if (try store.load_snapshot() != null) return false;
        const hard_state = try store.load_hard_state();
        return hard_state.term == .zero;
    }

    /// A host that has done nothing yet, without what `init` makes.
    fn blank(io: Io, gpa: Allocator, options: *const Options, deps: Deps) Host {
        return .{
            .io = io,
            .gpa = gpa,
            .driver = undefined,
            .deps = deps,
            .files = .{ .io = io, .dir = deps.dir, .sync = options.files_sync },
            .options = options.*,
            .machine = undefined,
            .chance = .{ .io = io, .prng = .init(seed_of(io)) },
            .outgoing = .empty,
            .outgoing_at = 0,
            .outgoing_term = .zero,
            .proposed = 0,
            .read_last = 0,
            .read_full = false,
            .left_until_ms = 0,
            .job = .nothing,
            .job_waits = false,
            .members = .{},
            .helpers = .init,
            .writing = undefined,
            .reading = undefined,
            .receiving = undefined,
            .gathering = null,
            .mutex = .init,
            .work = .init,
            .room = .init,
            .leadership_changed = .init,
            .job_ready = .init,
            .errand_ready = .init,
            .phase = .running,
            .peers = undefined,
            .peers_len = 0,
            .member_ids = undefined,
            .members_len = .{ .voters = 0, .outgoing = 0, .learners = 0, .settled = 0 },
            .wanted = undefined,
            .wanted_len = 0,
            .status = .{
                .node = undefined,
                .ready = false,
                .term = .zero,
                .appended = 0,
                .applied = 0,
            },
            .ready = .init(false),
            .gathered = .empty,
            .astray = false,
            .leaving = 0,
            .leaving_new = false,
            .ahead_term = null,
            .open = false,
            .skipped = false,
            .messages = .{},
            .positions = .{},
            .reads = .{},
            .read_next = 1,
            .change = null,
            .errand = .nothing,
            .whole = null,
            .received = null,
            .receiving_now = false,
        };
    }

    /// Whether the last quarter of the log takes all that can have been appended and not proposed,
    /// twice what may gather. Proposals leave half of it (`room_is_kept`, `ProposeLogFull`).
    fn has_room_for_ahead(options: *const Options) bool {
        const config = &options.raft;
        const record_size = records_module.length_size + @as(u64, options.record_bytes_max);
        const bytes = 2 * (options.gather_bytes_max + record_size);
        const slots = bytes / config.message_limits.entry_bytes_max + 3;
        return config.log_bytes_max / 4 >= bytes + config.message_limits.entry_bytes_max and
            config.log_entries_max / 8 >= slots;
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
        assert(host.job.state != .held and host.job.state != .writing);
        host.driver.deinit(host.io, gpa);
        host.machine.deinit(gpa);
        host.job.header.deinit(gpa);
        host.gathered.deinit(gpa);
        host.outgoing.deinit(gpa);
        gpa.destroy(host.writing);
        gpa.destroy(host.reading);
        gpa.destroy(host.receiving);
        if (host.gathering) |some| gpa.destroy(some);
        host.* = undefined;
    }

    /// The task. Returns when `stop` has been called or this task is cancelled, and otherwise with
    /// what went wrong with the store or the application.
    pub fn run(host: *Host) (Driver.Fault || Io.Cancelable || Io.ConcurrentError)!void {
        defer host.close();
        defer host.helpers_end();
        try host.helpers.concurrent(host.io, jobs_run, .{host});
        try host.helpers.concurrent(host.io, errands_run, .{host});
        while (try host.wait_for_work()) try host.turn();
    }

    /// The application, or whatever it calls, may have kept to itself that it was cancelled. So the
    /// helpers look at `phase` before they wait for something else to do.
    fn helpers_end(host: *Host) void {
        {
            host.mutex.lockUncancelable(host.io);
            defer host.mutex.unlock(host.io);
            host.phase = .stopping;
        }
        host.helpers.cancel(host.io);
    }

    /// Ends `run`, not at once but soon.
    pub fn stop(host: *Host) void {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        if (host.phase == .running) host.phase = .stopping;
        host.work.signal(host.io);
        host.room.broadcast(host.io);
        host.leadership_changed.broadcast(host.io);
    }

    /// Makes another node lead, if this one does, and returns whether one leads. For a program that
    /// is about to stop: the others would find out only after an election timeout, and nobody would
    /// take a write meanwhile.
    ///
    /// From the call on this node takes nothing more (`NotLeader`), but what it has taken before
    /// goes into the log first. Only what an application that is ahead was admitted to do is still
    /// taken, and may be lost. After the return this node takes records again if it leads.
    pub fn hand_over(
        host: *Host,
        timeout: Io.Timeout,
    ) (error{HostStopped} || Io.Cancelable)!bool {
        const io = host.io;
        const deadline = timeout.toDeadline(io);
        try host.mutex.lock(io);
        defer host.mutex.unlock(io);
        host.leaving += 1;
        host.leaving_new = true;
        host.leaving_changed();
        defer {
            host.leaving -= 1;
            host.leaving_changed();
        }
        while (true) {
            if (host.phase != .running) return error.HostStopped;
            const self = host.options.raft.id;
            const leader = host.status.node.leader;
            if (leader != .none and leader != self) return true;
            if (leader == self and host.members_len.voters == 1) return false; // There is no other.
            const changed = &host.leadership_changed;
            changed.waitTimeout(io, &host.mutex, deadline) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => return false,
            };
        }
    }

    /// Precondition: `mutex` held.
    fn leaving_changed(host: *Host) void {
        const ready = host.status.ready and !host.astray and host.leaving == 0;
        host.ready.store(ready, .release);
        host.leadership_changed.broadcast(host.io);
        host.room.broadcast(host.io);
        host.work.signal(host.io);
    }

    /// Takes the messages and files that a `tcp.Transport` receives.
    pub fn receiver(host: *Host) tcp.Receiver {
        return .{ .ptr = host, .vtable = &.{
            .receive = receive,
            .file_wanted = file_wanted,
            .file_receive = file_receive,
        } };
    }

    /// Whether this node leads and takes records.
    pub fn leads(host: *const Host) bool {
        return host.ready.load(.acquire);
    }

    pub fn leadership(host: *Host) Leadership {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        return host.leadership_locked();
    }

    fn leadership_locked(host: *const Host) Leadership {
        const node = &host.status.node;
        const ready = host.status.ready and !host.astray and host.leaving == 0;
        return .{ .term = node.term, .leader = node.leader, .ready = ready };
    }

    /// Waits until it is not as it was in `seen`, and returns how it is then.
    pub fn leadership_wait(
        host: *Host,
        seen: *const Leadership,
    ) (error{HostStopped} || Io.Cancelable)!Leadership {
        try host.mutex.lock(host.io);
        defer host.mutex.unlock(host.io);
        while (true) {
            if (host.phase != .running) return error.HostStopped;
            const now = host.leadership_locked();
            if (!std.meta.eql(now, seen.*)) return now;
            try host.leadership_changed.wait(host.io, &host.mutex);
        }
    }

    pub const Admission = enum { admitted, wait_for_room, not_leader };

    /// Whether an application that is ahead may do something and append it. It asks with its lock
    /// held, and does it before it gives the lock back, or nothing at all. `room_wait` waits for
    /// room, without the lock.
    pub fn admission(host: *Host) Admission {
        if (!host.leads()) return .not_leader;
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        if (!host.status.ready or host.leaving > 0) return .not_leader;
        const full = host.gathered.items.len >= host.options.gather_bytes_max;
        return if (full) .wait_for_room else .admitted;
    }

    pub const AppendError = error{
        /// Another node leads, or none, or this one only begins to. `status().node.leader`.
        NotLeader,
        /// Longer than `record_bytes_max`.
        RecordTooLong,
        HostStopped,
        OutOfMemory,
    } || Io.Cancelable;

    /// Puts `record`, which is copied, behind all that were appended before, and returns where it
    /// ends. It waits only while more than `gather_bytes_max` wait for the disk. An error means
    /// that nothing was appended. Not for a task that holds the lock of the application.
    pub fn append(host: *Host, record: []const u8) AppendError!Position {
        assert(!host.options.ahead);
        if (record.len > host.options.record_bytes_max) return error.RecordTooLong;
        const io = host.io;
        try host.mutex.lock(io);
        defer host.mutex.unlock(io);
        try host.room_wait_locked();
        return host.put(record);
    }

    pub const AppendNowError = error{ NotLeader, RecordTooLong, HostStopped, OutOfMemory };

    /// As `append`, but it never waits, however much has gathered (`room_wait`). An application
    /// that is ahead calls it with its lock held, right after it did what `record` says. An error
    /// means that this is not in the log and will be undone. For that a leader has to resign, so
    /// the length of a record should be known before.
    pub fn append_now(host: *Host, record: []const u8) AppendNowError!Position {
        return host.append_unless(null, record);
    }

    /// As `append_now`, but only if this node has led since `term`: `leadership().term`, seen with
    /// `ready` before the application began with what `record` says. Then all that has been applied
    /// since is of this node itself. If another node has led in between, `record` may rest on what
    /// is not so any more, and it is `NotLeader`.
    pub fn append_in(host: *Host, term: Term, record: []const u8) AppendNowError!Position {
        assert(term != .zero);
        return host.append_unless(term, record);
    }

    fn append_unless(host: *Host, term: ?Term, record: []const u8) AppendNowError!Position {
        const io = host.io;
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        errdefer host.go_astray();
        if (record.len > host.options.record_bytes_max) return error.RecordTooLong;
        if (host.phase != .running) return error.HostStopped;
        if (!host.status.ready or host.astray) return error.NotLeader;
        // One that is ahead has done it already.
        if (host.leaving > 0 and !host.options.ahead) return error.NotLeader;
        if (term) |some| if (some != host.status.term) return error.NotLeader;
        return host.put(record);
    }

    /// The application, which is ahead, has done something and cannot say what. It starts again
    /// from the log, and if this node leads it stops leading.
    pub fn append_failed(host: *Host) void {
        assert(host.options.ahead);
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        host.go_astray();
    }

    /// Nothing more is taken before `run` has seen it.
    fn go_astray(host: *Host) void {
        if (!host.options.ahead) return;
        host.astray = true;
        host.ready.store(false, .release);
        host.leadership_changed.broadcast(host.io);
        host.work.signal(host.io);
    }

    /// Waits until less than `gather_bytes_max` wait for the disk. For those who call `append_now`,
    /// before they take the lock of the application.
    pub fn room_wait(host: *Host) AppendError!void {
        try host.mutex.lock(host.io);
        defer host.mutex.unlock(host.io);
        try host.room_wait_locked();
    }

    fn room_wait_locked(host: *Host) AppendError!void {
        while (true) {
            if (host.phase != .running) return error.HostStopped;
            if (!host.status.ready or host.leaving > 0) return error.NotLeader;
            if (host.gathered.items.len < host.options.gather_bytes_max) return;
            try host.room.wait(host.io, &host.mutex);
        }
    }

    fn put(host: *Host, record: []const u8) error{OutOfMemory}!Position {
        const size = records_module.length_size + record.len;
        const place = try host.gathered.addManyAsSlice(host.gpa, size);
        assert(records_module.put(place, record) == size);
        host.status.appended += size;
        host.work.signal(host.io);
        return .{ .term = host.status.term, .end = host.status.appended };
    }

    /// Where the last record that was appended ends. An application that is ahead calls it with its
    /// lock held, after it has read something: that may be told to somebody when `wait` has
    /// returned for this position and `read_barrier` has returned too.
    pub fn position_now(host: *Host) error{NotLeader}!Position {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        if (!host.status.ready or host.astray) return error.NotLeader;
        return .{ .term = host.status.term, .end = host.status.appended };
    }

    pub const WaitError = error{
        /// The record is in no log and never will be: another leader came before a majority had it.
        RecordLost,
        /// This node cannot tell any more what became of it. It may have left the cluster.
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

    /// The cluster should consist of `nodes`, in ascending order: of these and no others. Say so
    /// on every node, whenever the application has learned of it, and again after the host was
    /// made. Whoever leads sees to it, step by step (`host/members.zig`): a new node has to catch
    /// up before it has a say, and no step is made that would leave the cluster without a majority.
    /// So it can take as long as some node is away. `members_now` tells how far it is.
    ///
    /// The transport has to reach a new node before, and one that goes until it is no member. A new
    /// node starts with the `configuration` of the others, without itself in it.
    pub fn members_want(host: *Host, nodes: []const NodeId) void {
        assert(nodes.len > 0);
        const config = &host.options.raft;
        assert(nodes.len <= config.voters_max);
        // The entry of any change has room for all that it may name.
        assert(config.learners_max > 0);
        assert(config.message_limits.entry_bytes_max >= change_bytes_max(config));
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        @memcpy(host.wanted[0..nodes.len], nodes);
        host.wanted_len = nodes.len;
        // `run` looks at least once in every tick.
    }

    fn change_bytes_max(config: *const raft.Config) u32 {
        const membership = raft.membership;
        const ids_max = 2 * config.voters_max + config.learners_max;
        return membership.conf_bytes_max - 8 * (membership.conf_ids_max - ids_max);
    }

    pub fn members_now(host: *Host, buffer: *MembersBuffer) MembersNow {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        buffer.* = host.member_ids;
        const len = &host.members_len;
        const learners_at = len.voters + len.outgoing;
        const node = &host.status.node;
        return .{
            .configuration = .{
                .voters = buffer[0..len.voters],
                .voters_outgoing = buffer[len.voters..][0..len.outgoing],
                .learners = buffer[learners_at..][0..len.learners],
            },
            .is_settled = len.outgoing == 0 and
                node.configuration_index.order(node.commit_index) != .gt,
            .voters_settled = buffer[learners_at + len.learners ..][0..len.settled],
        };
    }

    /// Begins the change of the cluster to the voters and learners of `target`. It goes on by
    /// itself, and is over when `members_now` returns `target`. One is made at a time. This is for
    /// whoever decides on each step: not together with `members_want`.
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

    /// Of a leader: the other nodes, in no order. `raft.peers_max` of `out` are enough.
    pub fn peers_progress(host: *Host, out: *[raft.peers_max]raft.Peer) []raft.Peer {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        const peers = out[0..host.peers_len];
        @memcpy(peers, host.peers[0..host.peers_len]);
        return peers;
    }

    pub fn status_now(host: *Host) Status {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        return host.status;
    }

    /// `tcp.Receiver`. Returns when the driver has taken the messages, which it has not copied.
    fn receive(ptr: *anyopaque, io: Io, messages: []const Message) Io.Cancelable!void {
        const host: *Host = @ptrCast(@alignCast(ptr));
        var waiter: Waiter = .{ .number = 0, .messages = messages };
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
        if (host.messages.first != null or host.change != null or host.leaving_new) return true;
        switch (host.job.state) {
            .none, .wanted, .held, .writing => {},
            .written => if (!host.job_waits) return true,
            .useless, .failed => return true,
        }
        const proposing = host.outgoing_at < host.outgoing.items.len;
        if (host.gathered.items.len > 0 and !proposing) return true;
        if (host.read_full) return false;
        const newest = host.reads.last orelse return false;
        return newest.number > host.read_last;
    }

    /// Does all that there is to do, once. `run` calls it again and again, and tests by hand.
    pub fn turn(host: *Host) Driver.Fault!void {
        const io = host.io;
        host.read_full = false;
        try host.driver.poll(io);
        try host.stepped();
        while (host.messages_take()) |waiter| {
            defer waiter.event.set(io);
            for (waiter.messages) |*message| {
                if (host.file_missing(message)) continue;
                host.driver.receive_more(io, message) catch |err| {
                    // A message that the node refused changes nothing.
                    if (host.driver.stopped) return @errorCast(err);
                };
                try host.stepped();
            }
        }
        // One wait for the disk for all of them.
        try host.driver.settle(io);
        try host.snapshot_come();
        try host.change_make();
        try host.members_follow();
        try host.propose();
        try host.read_ask();
        try host.leave();
    }

    fn messages_take(host: *Host) ?*Waiter {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        const first = host.messages.first orelse return null;
        host.messages.remove(first);
        return first;
    }

    /// Proposes what has gathered. The others get it while it goes to the disk here.
    fn propose(host: *Host) Driver.Fault!void {
        try host.propose_more();
        try host.driver.settle(host.io);
    }

    /// As much as an entry takes at a time.
    fn propose_more(host: *Host) Driver.Fault!void {
        const io = host.io;
        const entry_bytes_max = host.options.raft.message_limits.entry_bytes_max;
        host.outgoing_take();
        while (host.outgoing_at < host.outgoing.items.len) {
            // They belong to the stream of the term in which they were appended and to no other.
            if (host.outgoing_term != host.driver.node.status().term) {
                host.outgoing_at = host.outgoing.items.len;
                return;
            }
            if (host.room_is_kept()) return;
            const rest = host.outgoing.items[host.outgoing_at..];
            const data = rest[0..@min(rest.len, entry_bytes_max)];
            _ = host.driver.propose_more(io, data) catch |err| switch (err) {
                // Another turn makes room, as entries are applied and a snapshot is taken.
                error.ProposeLogFull => return,
                // `publish` has said so, or will. The records are lost.
                error.ProposeNotLeader => {
                    host.outgoing_at = host.outgoing.items.len;
                    return;
                },
                error.ProposeTooLarge => unreachable, // proof: `data` was cut to the limit.
                else => |fault| return fault,
            };
            host.outgoing_at += data.len;
            host.proposed += data.len;
            try host.stepped();
        }
    }

    /// Whether the last room in the log is kept for what an application that is ahead had appended
    /// when its state was held for a snapshot. The snapshot can be saved when that is applied, and
    /// that makes room for more.
    fn room_is_kept(host: *Host) bool {
        if (!host.options.ahead or !host.driver.node.log_is_tight()) return false;
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        return switch (host.job.state) {
            .none, .wanted, .useless, .failed => true,
            .held, .writing, .written => host.job.term != host.outgoing_term or
                host.proposed >= host.job.end,
        };
    }

    fn outgoing_take(host: *Host) void {
        if (host.outgoing_at < host.outgoing.items.len) return;
        // A record that was much longer than most does not keep its room.
        if (host.outgoing.capacity > 4 * @as(usize, host.options.gather_bytes_max)) {
            host.outgoing.clearAndFree(host.gpa);
        } else host.outgoing.clearRetainingCapacity();
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        std.mem.swap(std.ArrayList(u8), &host.outgoing, &host.gathered);
        host.outgoing_at = 0;
        if (host.outgoing_term != host.status.term) host.proposed = 0;
        host.outgoing_term = host.status.term;
        if (host.outgoing.items.len > 0) host.room.broadcast(host.io);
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
        try host.stepped();
    }

    /// Tells another node to lead (`hand_over`) once all that was taken here is in the log. Every
    /// turn tries again until one has all of the log, and every tick after that, for the message
    /// may be lost.
    fn leave(host: *Host) Driver.Fault!void {
        const io = host.io;
        const now_ms = host.driver.deps.clock.now_ms();
        {
            host.mutex.lockUncancelable(io);
            defer host.mutex.unlock(io);
            host.leaving_new = false;
            if (host.leaving == 0 or !host.status.ready) return;
            if (host.gathered.items.len > 0) return;
        }
        if (host.outgoing_at < host.outgoing.items.len) return;
        if (now_ms < host.left_until_ms) return;
        if (try host.driver.hand_over(io)) host.left_until_ms = now_ms + host.options.tick_ms;
        try host.stepped();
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
        try host.stepped();
    }

    /// Asks for the next change on the way to the members that the application wants.
    fn members_follow(host: *Host) Driver.Fault!void {
        const node = &host.driver.node;
        const situation = situation: {
            host.mutex.lockUncancelable(host.io);
            defer host.mutex.unlock(host.io);
            if (host.wanted_len > 0) host.members.want(host.wanted[0..host.wanted_len]);
            const status = &host.status;
            if (!status.ready or host.members.wanted_len == 0 or host.leaving > 0) return;
            const current = node.configuration_current();
            if (current.voters_outgoing.len > 0) return;
            if (status.node.configuration_index.order(status.node.commit_index) == .gt) return;
            const config = &host.options.raft;
            break :situation members_module.Situation{
                .current = current,
                .self = config.id,
                .term = status.node.term,
                .last_index = status.node.last_index,
                // Only this task changes them.
                .peers = host.peers[0..host.peers_len],
                .now_ms = host.driver.deps.clock.now_ms(),
                .election_ms = @as(u64, config.election_ticks) * host.options.tick_ms,
                .election_ticks = config.election_ticks,
                .learners_max = config.learners_max,
            };
        };
        const target = host.members.next(&situation) orelse return;
        host.driver.conf_change(host.io, &target) catch |err| switch (err) {
            // Then another turn tries again.
            error.ConfChangeLogFull => return,
            error.ConfChangeNotLeader, error.ConfChangePending => unreachable, // proof: see above.
            else => {
                assert(host.driver.stopped); // `members_want` was given nothing else to refuse.
                return @errorCast(err);
            },
        };
        try host.stepped();
    }

    /// After every call of the driver.
    fn stepped(host: *Host) Driver.Fault!void {
        host.publish();
        if (try host.has_to_resign()) {
            try host.driver.resign(host.io);
            host.publish();
            assert(!host.leads());
        }
        try host.snapshot_consider();
    }

    /// Whether the application of this leader has done something that is in no log. Nobody else
    /// will have that, so this node must not lead on. When the next leader begins, the application
    /// starts again from the log.
    fn has_to_resign(host: *Host) Driver.Fault!bool {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        if (!host.astray) return false;
        // It has had no leave since it last had what the log says, so nothing would undo that.
        if (host.ahead_term == null) return host.fail(error.StateMachineFailed);
        return host.status.ready;
    }

    /// Tells everybody what the last call of the driver has changed.
    fn publish(host: *Host) void {
        const io = host.io;
        host.job_waits = false;
        const node = host.driver.node.status();
        const machine = &host.machine;
        const ready = node.role == .leader and machine.term == node.term;
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);

        const status = &host.status;
        status.applied = machine.own_applied;
        host.open = machine.term == machine.own_term;
        host.skipped = machine.own_skipped or (host.open and host.is_out());
        host.positions_settle();
        const begins = ready and machine.own_term != node.term;
        if (status.ready and (!ready or begins)) host.append_end();
        if (begins) {
            // All that this node appended in an earlier term has been settled above.
            assert(host.positions.first == null);
            machine.own_begin();
            status.term = node.term;
            status.appended = 0;
            status.applied = 0;
            host.open = true;
            host.skipped = false;
            if (host.options.ahead) host.ahead_term = node.term;
        }
        const leadership_before = host.leadership_locked();
        status.ready = ready;
        host.ready.store(ready and !host.astray and host.leaving == 0, .release);
        status.node = node;
        host.peers_len = host.driver.node.peers_progress(&host.peers).len;
        host.members_publish();
        if (!std.meta.eql(leadership_before, host.leadership_locked())) {
            host.leadership_changed.broadcast(io);
        }
        for (host.driver.reads_done()) |*done| {
            host.reads_finish_locked(done.read.ctx, switch (done.outcome) {
                .ready => .done,
                .failed => .failed,
            });
        }
    }

    /// Whether the cluster goes on without this node. It hears of nothing then, not even of what it
    /// has taken last when it led.
    fn is_out(host: *const Host) bool {
        const node = &host.driver.node;
        if (node.role == .leader) return false;
        if (node.configuration_index.order(node.commit_index) == .gt) return false;
        const current = node.configuration_current();
        const id = node.config.id;
        return for ([_][]const NodeId{
            current.voters,
            current.voters_outgoing,
            current.learners,
        }) |nodes| {
            if (std.mem.findScalar(NodeId, nodes, id) != null) break false;
        } else true;
    }

    fn members_publish(host: *Host) void {
        const current = host.driver.node.configuration_current();
        var at: usize = 0;
        for ([_][]const NodeId{
            current.voters,
            current.voters_outgoing,
            current.learners,
        }) |nodes| {
            @memcpy(host.member_ids[at..][0..nodes.len], nodes);
            at += nodes.len;
        }
        var voters_buffer: [types.voters_max]NodeId = undefined;
        const voters = host.driver.node.voters_settled(&voters_buffer);
        @memcpy(host.member_ids[at..][0..voters.len], voters);
        host.members_len = .{
            .voters = current.voters.len,
            .outgoing = current.voters_outgoing.len,
            .learners = current.learners.len,
            .settled = voters.len,
        };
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
        host.append_end();
        if (host.job.state == .held) host.job.release();
        if (host.job.state == .held or host.job.state == .wanted) host.job.state = .failed;
        host.leadership_changed.broadcast(io);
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

    /// Nothing is appended any more. What has gathered is not proposed. Precondition: `mutex` held.
    fn append_end(host: *Host) void {
        host.status.ready = false;
        host.ready.store(false, .release);
        host.gathered.clearRetainingCapacity();
        host.room.broadcast(host.io);
    }

    /// `machine.Own`.
    fn own_appended(ptr: *anyopaque) ?u64 {
        const host: *Host = @ptrCast(@alignCast(ptr));
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        return if (host.astray) null else host.status.appended;
    }

    fn own_close(ptr: *anyopaque) void {
        const host: *Host = @ptrCast(@alignCast(ptr));
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        host.append_end();
        host.astray = false;
        host.ahead_term = null;
    }

    // ---- snapshots ---------------------------------------------------------------------------

    /// If the node waits for a snapshot, holds the application as it is now, to be written while
    /// the node goes on.
    fn snapshot_consider(host: *Host) Driver.Fault!void {
        const awaited = host.driver.snapshot_awaited() orelse return;
        if (host.job_state() != .none) return;
        // A node that is being sent a snapshot has to find the log where that one ends.
        const later = host.errand_busy() and !host.driver.node.log_is_tight();
        if (later or @backingInt(awaited.index) != host.machine.index) {
            // The node asks again with its next step.
            return host.driver.snapshot_abandon();
        }
        const job = &host.job;
        const end = host.machine.header_write(host.gpa, &job.header) catch
            return host.fail(error.StateMachineFailed);
        job.term = host.machine.term;
        job.index = @backingInt(awaited.index);
        // Holding a large state takes its time, and a leader has to be heard meanwhile. If its
        // application is ahead, the task that writes the snapshot can hold it as well.
        const is_kept = host.deps.application.vtable.keep != null;
        if (end != null and !is_kept) job.held = host.machine.hold() catch
            return host.fail(error.StateMachineFailed);
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        job.end = end orelse 0;
        job.state = if (end == null) .wanted else .held;
        host.job_waits = false;
        host.job_ready.signal(host.io);
    }

    fn fail(host: *Host, fault: Driver.Fault) Driver.Fault {
        host.driver.stopped = true;
        return fault;
    }

    fn job_state(host: *Host) @FieldType(Job, "state") {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        return host.job.state;
    }

    fn jobs_run(host: *Host) Io.Cancelable!void {
        const io = host.io;
        while (true) {
            if (try host.snapshot_write()) continue;
            try host.mutex.lock(io);
            defer host.mutex.unlock(io);
            while (host.job.state != .held and host.job.state != .wanted) {
                if (host.phase != .running) return;
                try host.job_ready.wait(io, &host.mutex);
            }
        }
    }

    /// Holds what `snapshot_consider` could not wait for.
    fn snapshot_hold(host: *Host) void {
        const io = host.io;
        const job = &host.job;
        const application = host.deps.application;
        application.enter();
        defer application.leave();
        // Whoever would change these two has the lock of the application.
        const end: ?u64 = end: {
            host.mutex.lockUncancelable(io);
            defer host.mutex.unlock(io);
            const is_ahead = host.ahead_term == job.term and !host.astray;
            break :end if (is_ahead) host.status.appended else null;
        };
        var result: ?(interfaces.StateMachine.ApplyError!Application.Held) = null;
        if (end != null) result = application.vtable.hold(application.ptr);
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        assert(job.state == .wanted); // `close` comes after the task that this is.
        host.work.signal(io);
        const held = result orelse {
            job.state = .useless;
            return;
        };
        job.held = held catch {
            job.state = .failed;
            return;
        };
        job.end = end.?;
        Header.has_set(job.header.items[0..Header.size], .{ .term = job.term, .end = job.end });
        job.state = .held;
    }

    /// Writes the snapshot that is wanted or held, if there is one. `run` has a task for that, and
    /// tests call it by hand.
    pub fn snapshot_write(host: *Host) Io.Cancelable!bool {
        const io = host.io;
        const job = &host.job;
        if (host.job_state() == .wanted) host.snapshot_hold();
        {
            try host.mutex.lock(io);
            defer host.mutex.unlock(io);
            if (job.state != .held) return false;
            job.state = .writing;
        }
        const result = host.snapshot_file();
        job.release();
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        job.state = .failed;
        host.work.signal(io);
        job.name = result catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Abandoned => {
                job.state = .useless;
                return true;
            },
            else => return true,
        };
        job.state = .written;
        return true;
    }

    fn snapshot_file(host: *Host) !SnapshotFile {
        const application = host.deps.application;
        // The log may lose the entries up to there when the file has its name.
        if (application.vtable.keep) |keep| try keep.sync(application.ptr);
        try host.files.create(.own, host.writing);
        {
            errdefer host.writing.discard();
            const writer = host.writing.interface();
            try writer.writeAll(host.job.header.items);
            if (host.job.held) |held| try held.vtable.write(held.ptr, writer);
        }
        return host.writing.commit(host.job.index);
    }

    /// Gives the node the snapshot that has been written, as soon as all that is in it is in the
    /// log for good.
    fn snapshot_come(host: *Host) Driver.Fault!void {
        switch (host.job_state()) {
            .none, .wanted, .held, .writing => return,
            .useless => {},
            .failed => return host.fail(error.StoreIoFailed),
            .written => {},
        }
        const wanted = if (host.driver.snapshot_awaited()) |awaited|
            @backingInt(awaited.index) == host.job.index
        else
            false;
        if (wanted) {
            const useless = host.job_state() == .useless;
            const safe = if (useless) false else host.machine.held_is_safe(host.job.end) orelse {
                host.job_waits = true;
                return;
            };
            if (safe) {
                try host.driver.snapshot_finish(host.io, &files_module.name_encode(&host.job.name));
            } else host.driver.snapshot_abandon();
        }
        host.machine.awaited = null;
        {
            host.mutex.lockUncancelable(host.io);
            defer host.mutex.unlock(host.io);
            host.job.state = .none;
        }
        host.files_tidy();
        host.publish();
    }

    /// Deletes the files that nobody needs any more.
    fn files_tidy(host: *Host) void {
        // If the store cannot say what it has, its next call stops the node.
        const found = host.deps.store.load_snapshot() catch return;
        const current = if (found) |some| files_module.name_decode(some.snapshot.data) else null;
        const received, const whole = names: {
            host.mutex.lockUncancelable(host.io);
            defer host.mutex.unlock(host.io);
            if (host.whole) |some| {
                if (current == null or current.?.index != some.index) host.whole = null;
            }
            break :names .{ host.received, host.whole };
        };
        host.files.keep(&.{ current, received, whole });
    }

    /// The driver's `Transport`. A snapshot goes out when its file has arrived before it, and with
    /// the name of the file that was sent.
    pub fn send(host: *Host, message: *const Message) void {
        if (message.* != .install_snapshot) return host.deps.transport.send(message);
        const file = host.errand_done(message) orelse return;
        const name = files_module.name_encode(&file);
        var named = message.*;
        named.install_snapshot.snapshot.data = &name;
        host.deps.transport.send(&named);
    }

    /// The file that the node has for `message`. Null if it has none yet: then, if no other is
    /// being sent, a task begins to. The node tries again after a while.
    fn errand_done(host: *Host, message: *const Message) ?SnapshotFile {
        const file = files_module.name_decode(message.install_snapshot.snapshot.data).?;
        const to = message.header().to;
        const errand = &host.errand;
        const now_ms = host.driver.deps.clock.now_ms();
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        switch (errand.state) {
            .none => {},
            .wanted, .sending => return null,
            .delivered => {
                const same = errand.to == to and std.meta.eql(errand.file, file);
                if (!same and now_ms < errand.until_ms) return null;
                errand.state = .none;
                if (same) return errand.sent;
            },
        }
        errand.* = .{ .state = .wanted, .to = to, .file = file, .sent = file, .until_ms = 0 };
        host.errand_ready.signal(host.io);
        return null;
    }

    /// Whether some node is being sent a snapshot, or has just been.
    fn errand_busy(host: *Host) bool {
        const now_ms = host.driver.deps.clock.now_ms();
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        return switch (host.errand.state) {
            .none => false,
            .wanted, .sending => true,
            .delivered => now_ms < host.errand.until_ms,
        };
    }

    fn errands_run(host: *Host) Io.Cancelable!void {
        const io = host.io;
        while (true) {
            if (try host.file_carry()) continue;
            try host.mutex.lock(io);
            defer host.mutex.unlock(io);
            while (host.errand.state != .wanted) {
                if (host.phase != .running) return;
                try host.errand_ready.wait(io, &host.mutex);
            }
        }
    }

    /// Sends a file to a node that needs it, if there is one. `run` has a task for that, and tests
    /// call it by hand.
    pub fn file_carry(host: *Host) Io.Cancelable!bool {
        const io = host.io;
        const errand = &host.errand;
        {
            try host.mutex.lock(io);
            defer host.mutex.unlock(io);
            if (errand.state != .wanted) return false;
            errand.state = .sending;
        }
        const result = host.file_send(errand.to, &errand.file);
        // Time for the node to try again twice.
        const patience_ms = 3 * @as(u64, host.options.raft.election_ticks) * host.options.tick_ms;
        const now_ms = host.driver.deps.clock.now_ms();
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        errand.state = .none;
        errand.sent = result catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            // The node will ask for it again.
            else => return true,
        };
        errand.state = .delivered;
        errand.until_ms = now_ms + patience_ms;
        return true;
    }

    fn file_send(host: *Host, to: NodeId, file: *const SnapshotFile) !SnapshotFile {
        const is_kept = host.deps.application.vtable.keep != null;
        const whole = if (is_kept) try host.file_whole(file) else file.*;
        try host.files.open(&whole, host.reading);
        defer host.reading.close();
        try host.deps.file_transport.send(to, &whole, host.reading.interface());
        return whole;
    }

    /// A file for the same index as `file` that has the state, which the application has on its own
    /// disk, in it.
    fn file_whole(host: *Host, file: *const SnapshotFile) !SnapshotFile {
        try host.files.open(file, host.reading);
        defer host.reading.close();
        const reader = host.reading.interface();
        var header: Header = try .read(reader);
        // It came from another node.
        if (header.is_whole) return file.*;
        {
            host.mutex.lockUncancelable(host.io);
            defer host.mutex.unlock(host.io);
            if (host.whole) |*whole| {
                if (whole.index == file.index and host.files.has(whole)) return whole.*;
            }
        }
        const application = host.deps.application;
        const held = held: {
            application.enter();
            defer application.leave();
            header.has = application.vtable.keep.?.has(application.ptr);
            break :held try application.vtable.hold(application.ptr);
        };
        defer held.vtable.release(held.ptr);
        header.is_whole = true;
        const writing = host.gathering.?;
        try host.files.create(.gathered, writing);
        {
            errdefer writing.discard();
            const writer = writing.interface();
            try writer.writeAll(&header.encode());
            try reader.streamExact64(writer, header.partial_len);
            try held.vtable.write(held.ptr, writer);
        }
        const whole = try writing.commit(file.index);
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        host.whole = whole;
        return whole;
    }

    /// Whether `message` brings a snapshot that this node would have to load, and has no file of.
    /// It is as if it had been lost: the leader sends the file again.
    fn file_missing(host: *Host, message: *const Message) bool {
        const request = switch (message.*) {
            .install_snapshot => |*request| request,
            else => return false,
        };
        const file = files_module.name_decode(request.snapshot.data) orelse return true;
        if (file.index != @backingInt(request.snapshot.index)) return true;
        if (file.index <= @backingInt(host.driver.node.status().commit_index)) return false;
        return !host.files.has(&file);
    }

    /// `tcp.Receiver`.
    fn file_wanted(ptr: *anyopaque, file: *const SnapshotFile) bool {
        const host: *Host = @ptrCast(@alignCast(ptr));
        return !host.files.has(file);
    }

    /// `tcp.Receiver`. Returns when all of `file` is on the disk here.
    fn file_receive(
        ptr: *anyopaque,
        io: Io,
        file: *const SnapshotFile,
        reader: *Io.Reader,
    ) tcp.Receiver.FileError!void {
        const host: *Host = @ptrCast(@alignCast(ptr));
        {
            try host.mutex.lock(io);
            defer host.mutex.unlock(io);
            if (host.phase != .running or host.receiving_now) return error.FileRefused;
            host.receiving_now = true;
            host.received = file.*;
        }
        defer {
            host.mutex.lockUncancelable(io);
            defer host.mutex.unlock(io);
            host.receiving_now = false;
        }
        host.file_take(file, reader) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.FileRefused,
        };
    }

    fn file_take(host: *Host, file: *const SnapshotFile, reader: *Io.Reader) !void {
        try host.files.create(.received, host.receiving);
        {
            errdefer host.receiving.discard();
            try reader.streamExact64(host.receiving.interface(), file.size);
        }
        const name = try host.receiving.commit(file.index);
        // Under another name it is of no use, and goes with the next that are deleted.
        if (!std.meta.eql(name, file.*)) return error.FileDamaged;
    }
};

test {
    _ = @import("host_test.zig");
    _ = @import("host/files.zig");
    _ = @import("host/header.zig");
    _ = @import("host/members.zig");
}
