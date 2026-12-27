//! synod.host.machine — What the driver takes for the state machine: the records of an
//! application (ADR-012, ADR-013).
//!
//! It takes the records out of the entries and gives them to the application, but for those that
//! the application has already. There are two reasons why it may have one:
//!
//! - It did what the record says before it appended it (`Options.ahead`). All that this node has
//!   appended in its own term is such.
//! - The snapshot that it was restored from was made by such a node, and holds a little more than
//!   the entries that it stands for.
//!
//! In both cases what it has is a beginning of the stream of one term, `have`.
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
const interfaces = @import("../interfaces.zig");
const records_module = @import("records.zig");
const types = @import("../types.zig");

const Entry = types.Entry;
const Files = files_module.Files;
const LogStore = interfaces.LogStore;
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
        /// the same order. `record` is borrowed for this call.
        apply: *const fn (*anyopaque, record: []const u8) StateMachine.ApplyError!void,
        /// Holds what the records have led to, as it is now, and returns it to be written while
        /// the application goes on. Everything waits for this call, so it should be quick.
        hold: *const fn (*anyopaque) StateMachine.ApplyError!Held,
        /// Forgets everything and starts from what a `Held` has written, or from nothing.
        restore: *const fn (*anyopaque, ?*Io.Reader) StateMachine.RestoreError!void,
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

const magic = "synodsta";
const header_size = 48;
/// Where a header says how much of the stream the application has.
const header_end_at = 32;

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
    /// What the application has had already of the stream of a term.
    have: Have,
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

    /// Records of the stream of `term` that end at or before `end`.
    pub const Have = struct { term: Term, end: u64 };
    const have_nothing: Have = .{ .term = .zero, .end = 0 };
    /// All that this node appends.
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
        machine.* = .{
            .application = application,
            .own = own,
            .store = store,
            .files = files,
            .records = .init(gpa, record_bytes_max),
            .reading = try gpa.create(files_module.Reading),
            .index = 0,
            .term = .zero,
            .have = have_nothing,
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
        if (machine.term == machine.have.term and end <= machine.have.end) return;
        machine.enter();
        try machine.application.vtable.apply(machine.application.ptr, bytes);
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
        const have = machine.have;
        machine.have = have_nothing;
        if (have.end != end_open) return;
        assert(have.term == machine.own_term);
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
            try machine.application.vtable.restore(machine.application.ptr, null);
            machine.index = 0;
            machine.term = .zero;
            try machine.records.resume_at(.zero, 0, "");
        }
        while (machine.index < until) {
            const entry = try machine.store.get(@fromBackingInt(machine.index + 1));
            try machine.take(&entry);
        }
        machine.have = have_nothing;
        machine.own_applied = own_applied;
        machine.own_skipped = own_skipped;
    }

    /// `StateMachine`. What it writes comes from the host, when the file is on the disk.
    pub fn snapshot(_: *Machine, _: *Io.Writer) StateMachine.SnapshotError!void {
        return error.SnapshotLater;
    }

    /// Writes into `header` what has to be known to go on from a snapshot of this index. `awaited`
    /// is set. Returns how much of the stream the application has, or null if it is ahead: then it
    /// may be held any time until its stream ends, and `header_end_set` says how much it had.
    pub fn header_write(
        machine: *Machine,
        gpa: Allocator,
        header: *std.ArrayList(u8),
    ) Allocator.Error!?u64 {
        const records = &machine.records;
        // A term begins with an entry that drops what is left of the last one.
        const ended = if (records.term == machine.term) records.ended else 0;
        const partial = if (records.term == machine.term) records.partial.items else "";
        const have = if (machine.have.term == machine.term) machine.have.end else 0;
        const end: ?u64 = if (have == end_open) null else @max(have, ended);
        header.clearRetainingCapacity();
        try header.ensureTotalCapacity(gpa, header_size + partial.len);
        header.appendSliceAssumeCapacity(magic);
        const term = @backingInt(machine.term);
        for ([_]u64{ machine.index, term, ended, end orelse 0, partial.len }) |number| {
            var bytes: [8]u8 = undefined;
            std.mem.writeInt(u64, &bytes, number, .little);
            header.appendSliceAssumeCapacity(&bytes);
        }
        assert(header.items.len == header_size);
        header.appendSliceAssumeCapacity(partial);
        machine.awaited = .{ .term = machine.term };
        return end;
    }

    pub fn header_end_set(header: []u8, end: u64) void {
        assert(header.len >= header_size);
        std.mem.writeInt(u64, header[header_end_at..][0..8], end, .little);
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
        machine.files.open(&name, machine.reading) catch return error.StateMachineSnapshotInvalid;
        defer machine.reading.close();
        const file = machine.reading.interface();
        try machine.header_read(file, &name);
        // Whatever the application had done is gone.
        if (machine.own) |own| own.vtable.close(own.ptr);
        try machine.application.vtable.restore(machine.application.ptr, file);
        if (!machine.reading.verify()) return error.StateMachineSnapshotInvalid;
        if (machine.term == machine.own_term) {
            machine.own_applied = machine.records.offset();
        } else machine.own_skipped = true;
    }

    fn header_read(
        machine: *Machine,
        file: *Io.Reader,
        name: *const files_module.Name,
    ) StateMachine.RestoreError!void {
        if (!std.mem.eql(u8, try file.takeArray(magic.len), magic)) {
            return error.StateMachineSnapshotInvalid;
        }
        var numbers: [5]u64 = undefined;
        for (&numbers) |*number| number.* = try file.takeInt(u64, .little);
        const index, const term, const ended, const end, const partial_len = numbers;
        if (index != name.index) return error.StateMachineSnapshotInvalid;
        const records = &machine.records;
        if (partial_len > records_module.length_size + @as(u64, records.record_bytes_max)) {
            return error.StateMachineSnapshotInvalid;
        }
        records.resume_at(@fromBackingInt(term), ended, "") catch unreachable; // proof: no bytes.
        records.partial.resize(records.gpa, @intCast(partial_len)) catch
            return error.StateMachineFailed;
        try file.readSliceAll(records.partial.items);
        machine.index = index;
        machine.term = @fromBackingInt(term);
        machine.have = .{ .term = machine.term, .end = end };
    }
};
