//! synod.host.machine — What the driver takes for the state machine: the records of an
//! application (ADR-012, ADR-013, ADR-014).
//!
//! It takes the records out of the entries and gives them to the application, but for those that
//! the application has already. There are three reasons why it may have one:
//!
//! - It did what the record says before it appended it (`Options.ahead`). All that this node has
//!   appended in its own term is such.
//! - The snapshot that it was restored from was made by such a node, and holds a little more than
//!   the entries that it stands for.
//! - It keeps what the records have led to on a disk itself (`Application.Keep`), and has come
//!   further there than the last snapshot says.
//!
//! In every case it has all records up to one, `have`, and none after it.
//!
//! An application that is ahead can also have too much: what a leader has done and appended is lost
//! if the next leader does not have it. That is known when the first entry of a later term comes,
//! and then the application starts again from the last snapshot and the log (`rebuild`).
//!
//! Of the task that runs the host; nothing here is locked but the application.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const files_module = @import("files.zig");
const header_module = @import("header.zig");
const interfaces = @import("../interfaces.zig");
const records_module = @import("records.zig");
const types = @import("../types.zig");

const Entry = types.Entry;
const Files = files_module.Files;
const Header = header_module.Header;
const LogStore = interfaces.LogStore;
const Position = header_module.Position;
const Records = records_module.Records;
const StateMachine = interfaces.StateMachine;
const Term = types.Term;

/// What the records are for.
///
/// The host calls all of this but `Held` with the lock of the application held, one call after the
/// other. A task of the application that holds the lock must not wait for the host:
/// `Host.append_now` never does.
pub const Application = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Takes and gives back the lock that the application's own tasks take when they use what
        /// the records have led to. Null if they do not.
        enter: ?*const fn (*anyopaque) void = null,
        leave: ?*const fn (*anyopaque) void = null,
        /// A record that a majority of the nodes has on its disk. Every node gets the same ones in
        /// the same order. `record` is borrowed for this call. `at` is what `Host.append` returned
        /// for it, on the node where that was called.
        apply: *const fn (
            *anyopaque,
            record: []const u8,
            at: Position,
        ) StateMachine.ApplyError!void,
        /// Holds what the records have led to, as it is now, and returns it to be written while
        /// the application goes on. Everything waits for this call, so it should be quick.
        hold: *const fn (*anyopaque) StateMachine.ApplyError!Held,
        /// Forgets everything and starts from what a `Held` has written, or from nothing. It has
        /// all records up to `at` then, and none after that.
        restore: *const fn (*anyopaque, ?*Io.Reader, at: Position) StateMachine.RestoreError!void,
        keep: ?Keep = null,
    };

    /// Of an application that keeps what the records have led to on a disk itself. Its snapshots
    /// are as good as empty: the node starts again from what the application has. Only another node
    /// that has fallen behind is sent all of it.
    ///
    /// Such an application needs `enter` and `leave`, and is not ahead of the log.
    pub const Keep = struct {
        /// The last record whose effect it has, `at` of the last `apply` or `restore`. It has to be
        /// on the disk together with that effect. `Position.zero` if there has been none.
        has: *const fn (*anyopaque) Position,
        /// Sees to it that all that it has now survives a power cut. In a task of its own and
        /// without the lock, while more is applied. It must not wait for anything that waits for a
        /// record. Until then what was applied since the last time may be lost in one: the host
        /// applies it again.
        sync: *const fn (*anyopaque) (StateMachine.ApplyError || Io.Cancelable)!void,
    };

    /// Something to be written into a snapshot, in a task of its own and without the lock.
    pub const Held = struct {
        ptr: *anyopaque,
        vtable: *const Held.VTable,

        pub const WriteError = Io.Writer.Error || Io.Cancelable || error{
            StateMachineFailed,
            /// Not this time. The node goes on without this snapshot, and asks for another one.
            Abandoned,
        };

        pub const VTable = struct {
            write: *const fn (*anyopaque, *Io.Writer) WriteError!void,
            /// It is not needed any more. Called once, also if it was never written.
            release: *const fn (*anyopaque) void,
        };
    };

    pub fn enter(self: Application) void {
        if (self.vtable.enter) |call| call(self.ptr);
    }

    pub fn leave(self: Application) void {
        if (self.vtable.leave) |call| call(self.ptr);
    }

    /// Null if it does not keep on a disk what it has.
    fn has(self: Application) ?Position {
        const keep = self.vtable.keep orelse return null;
        return keep.has(self.ptr);
    }
};

/// The host, as far as the machine asks it something. Called with the lock of the application.
pub const Own = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Where all that this node has appended in its last term as a leader ends. Null if the
        /// application has done something since that could not be appended.
        appended: *const fn (*anyopaque) ?u64,
        /// The application is not ahead any more: nothing is appended from here on, and what could
        /// not be is forgotten.
        close: *const fn (*anyopaque) void,
    };
};

pub const Machine = struct {
    application: Application,
    /// Set if the application does what its records say before it appends them.
    own: ?Own,
    store: LogStore,
    files: *const Files,
    records: Records,
    reading: *files_module.Reading,
    /// Of the entry applied last.
    index: u64,
    term: Term,
    /// The last record in the entries up to `index`.
    last: Position,
    /// The application had all records up to this one before they came here.
    have: Position,
    /// Whether it holds the lock of the application.
    inside: bool,
    /// The term whose stream this node appended, the last one if there were several.
    own_term: Term,
    /// How much of that stream has been applied.
    own_applied: u64,
    /// A snapshot of another node took the place of some of the log, so `own_applied` is not all.
    own_skipped: bool,
    /// The stream that the application was in when a snapshot was begun.
    awaited: ?Awaited,

    /// Of `have`: all that this node appends.
    const end_open = std.math.maxInt(u64);

    /// `last` is how much of the stream was in the log for good when a later term began.
    pub const Awaited = struct { term: Term, last: ?u64 = null };

    pub fn init(
        machine: *Machine,
        gpa: Allocator,
        application: Application,
        own: ?Own,
        store: LogStore,
        files: *const Files,
        record_bytes_max: u32,
    ) Allocator.Error!void {
        if (application.vtable.keep != null) {
            assert(own == null); // What it had too much could not be taken back from its disk.
            assert(application.vtable.enter != null and application.vtable.leave != null);
        }
        application.enter();
        defer application.leave();
        machine.* = .{
            .application = application,
            .own = own,
            .store = store,
            .files = files,
            .records = .init(gpa, record_bytes_max),
            .reading = try gpa.create(files_module.Reading),
            .index = 0,
            .term = .zero,
            .last = .zero,
            .have = application.has() orelse .zero,
            .inside = false,
            .own_term = .zero,
            .own_applied = 0,
            .own_skipped = false,
            .awaited = null,
        };
    }

    pub fn deinit(machine: *Machine, gpa: Allocator) void {
        assert(!machine.inside);
        machine.records.deinit();
        gpa.destroy(machine.reading);
        machine.* = undefined;
    }

    /// This node leads, and the first entry of its term has been applied.
    pub fn own_begin(machine: *Machine) void {
        assert(machine.term.order(machine.own_term) == .gt);
        machine.own_term = machine.term;
        machine.own_applied = 0;
        machine.own_skipped = false;
        if (machine.own != null) machine.have = .{ .term = machine.term, .end = end_open };
    }

    pub fn apply(machine: *Machine, entry: *const Entry) StateMachine.ApplyError!void {
        assert(entry.term.order(machine.term) != .lt);
        assert(@backingInt(entry.index) == machine.index + 1);
        defer machine.leave();
        if (entry.term != machine.term) try machine.stream_ends();
        try machine.take(entry);
        if (entry.term == machine.own_term) machine.own_applied = machine.records.offset();
    }

    fn take(machine: *Machine, entry: *const Entry) StateMachine.ApplyError!void {
        machine.index = @backingInt(entry.index);
        machine.term = entry.term;
        if (entry.kind != .normal) return;
        machine.records.feed(entry.term, entry.data, machine) catch return error.StateMachineFailed;
    }

    /// `Records.feed` calls this.
    pub fn record(machine: *Machine, bytes: []const u8, end: u64) StateMachine.ApplyError!void {
        const at: Position = .{ .term = machine.term, .end = end };
        assert(at.order(machine.last) == .gt);
        machine.last = at;
        if (at.order(machine.have) != .gt) return;
        machine.enter();
        try machine.application.vtable.apply(machine.application.ptr, bytes, at);
    }

    fn enter(machine: *Machine) void {
        if (machine.inside) return;
        machine.application.enter();
        machine.inside = true;
    }

    fn leave(machine: *Machine) void {
        if (!machine.inside) return;
        machine.inside = false;
        machine.application.leave();
    }

    /// An entry of a later term is next, so nothing is added any more to the stream of `term`.
    fn stream_ends(machine: *Machine) StateMachine.ApplyError!void {
        if (machine.awaited) |*awaited| if (awaited.last == null) {
            awaited.last = if (awaited.term == machine.term) machine.records.offset() else 0;
        };
        if (machine.have.end != end_open) return;
        assert(machine.have.term == machine.own_term);
        machine.have = .zero;
        machine.enter();
        const own = machine.own.?;
        const appended = own.vtable.appended(own.ptr);
        own.vtable.close(own.ptr);
        if (appended == machine.own_applied) return;
        machine.rebuild() catch return error.StateMachineFailed;
    }

    /// Makes the application what the snapshot and the log up to `index` say.
    fn rebuild(machine: *Machine) !void {
        assert(machine.inside);
        const until = machine.index;
        const own_applied = machine.own_applied;
        const own_skipped = machine.own_skipped;
        if (try machine.store.load_snapshot()) |found| {
            var reader = Io.Reader.fixed(found.snapshot.data);
            try machine.restore(&reader);
        } else {
            try machine.application.vtable.restore(machine.application.ptr, null, .zero);
            machine.index = 0;
            machine.term = .zero;
            machine.last = .zero;
            try machine.records.resume_at(.zero, 0, "");
        }
        while (machine.index < until) {
            const entry = try machine.store.get(@fromBackingInt(machine.index + 1));
            try machine.take(&entry);
        }
        machine.have = .zero;
        machine.own_applied = own_applied;
        machine.own_skipped = own_skipped;
    }

    /// `StateMachine`. What it writes comes from the host, when the file is on the disk.
    pub fn snapshot(_: *Machine, _: *Io.Writer) StateMachine.SnapshotError!void {
        return error.SnapshotLater;
    }

    /// Writes into `out` what has to be known to go on from a snapshot of this index. `awaited` is
    /// set. Returns how much of the stream the application has, or null if it is ahead: then it may
    /// be held any time until its stream ends, and `Header.has_set` says how much it had.
    pub fn header_write(
        machine: *Machine,
        gpa: Allocator,
        out: *std.ArrayList(u8),
    ) Allocator.Error!?u64 {
        const records = &machine.records;
        // A term begins with an entry that drops what is left of the last one.
        const goes_on = records.term == machine.term;
        const partial = if (goes_on) records.partial.items else "";
        const is_ahead = machine.have.end == end_open;
        const is_kept = machine.application.vtable.keep != null;
        const more = !is_ahead and !is_kept and machine.have.order(machine.last) == .gt;
        const header: Header = .{
            .index = machine.index,
            .term = machine.term,
            .ended = if (goes_on) records.ended else 0,
            .partial_len = partial.len,
            .last = machine.last,
            .has = if (more) machine.have else machine.last,
            .is_whole = !is_kept,
        };
        out.clearRetainingCapacity();
        try out.ensureTotalCapacity(gpa, Header.size + partial.len);
        out.appendSliceAssumeCapacity(&header.encode());
        out.appendSliceAssumeCapacity(partial);
        machine.awaited = .{ .term = machine.term };
        if (is_ahead) return null;
        return if (header.has.term == header.term) header.has.end else 0;
    }

    /// Holds the application as it is now.
    pub fn hold(machine: *Machine) StateMachine.ApplyError!Application.Held {
        machine.enter();
        defer machine.leave();
        return machine.application.vtable.hold(machine.application.ptr);
    }

    /// Whether all that a snapshot has is in the log for good, or null as long as nobody knows. It
    /// has the stream up to `end`.
    pub fn held_is_safe(machine: *const Machine, end: u64) ?bool {
        const awaited = &machine.awaited.?;
        if (awaited.last) |last| return last >= end;
        assert(awaited.term == machine.term); // Or `stream_ends` has said where it ended.
        return if (machine.records.offset() >= end) true else null;
    }

    /// `StateMachine`. The stream is the name of a file.
    pub fn restore(machine: *Machine, reader: *Io.Reader) StateMachine.RestoreError!void {
        const outside = !machine.inside;
        machine.enter();
        defer if (outside) machine.leave();
        const bytes = try reader.takeArray(files_module.name_size);
        const name = files_module.name_decode(bytes) orelse
            return error.StateMachineSnapshotInvalid;
        const application = machine.application;
        const has_disk = application.vtable.keep != null;
        // It would have what is wrong on its disk before the end of the file says so.
        if (has_disk) try machine.file_check(&name);
        machine.files.open(&name, machine.reading) catch return error.StateMachineSnapshotInvalid;
        defer machine.reading.close();
        const file = machine.reading.interface();
        const header = try machine.header_take(file, &name);
        // Whatever the application had done is gone.
        if (machine.own) |own| own.vtable.close(own.ptr);
        machine.have = application.has() orelse .zero;
        if (!has_disk or machine.have.order(header.last) == .lt) {
            // What an application kept on its disk is not there any more.
            if (!header.is_whole) return error.StateMachineSnapshotInvalid;
            try application.vtable.restore(application.ptr, file, header.has);
            machine.have = header.has;
        }
        if (!has_disk and !machine.reading.verify()) return error.StateMachineSnapshotInvalid;
        if (machine.term == machine.own_term) {
            machine.own_applied = machine.records.offset();
        } else machine.own_skipped = true;
    }

    /// Reads a file once, to see whether it is what its name says.
    fn file_check(
        machine: *Machine,
        name: *const files_module.Name,
    ) error{StateMachineSnapshotInvalid}!void {
        machine.files.open(name, machine.reading) catch return error.StateMachineSnapshotInvalid;
        defer machine.reading.close();
        if (!machine.reading.verify()) return error.StateMachineSnapshotInvalid;
    }

    fn header_take(
        machine: *Machine,
        file: *Io.Reader,
        name: *const files_module.Name,
    ) StateMachine.RestoreError!Header {
        const header = Header.read(file) catch |err| switch (err) {
            error.HeaderInvalid => return error.StateMachineSnapshotInvalid,
            else => |other| return other,
        };
        if (header.index != name.index) return error.StateMachineSnapshotInvalid;
        const records = &machine.records;
        if (header.partial_len > records_module.length_size + @as(u64, records.record_bytes_max)) {
            return error.StateMachineSnapshotInvalid;
        }
        records.resume_at(header.term, header.ended, "") catch unreachable; // proof: no bytes.
        records.partial.resize(records.gpa, @intCast(header.partial_len)) catch
            return error.StateMachineFailed;
        try file.readSliceAll(records.partial.items);
        machine.index = header.index;
        machine.term = header.term;
        machine.last = header.last;
        return header;
    }
};
