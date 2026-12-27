//! synod.host.machine — What the driver takes for the state machine: the records of an
//! application (ADR-012).
//!
//! It takes the records out of the entries, and counts how much of the stream of this node's own
//! term has been applied. A snapshot begins with the record that is not complete at its index, so
//! that a node that starts from it can finish that record.
//!
//! Of the task that runs the host; nothing here is locked.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const interfaces = @import("../interfaces.zig");
const records_module = @import("records.zig");
const types = @import("../types.zig");

const Entry = types.Entry;
const Records = records_module.Records;
const StateMachine = interfaces.StateMachine;
const Term = types.Term;

const snapshot_magic = "synodrec";

/// What the records are for.
pub const Application = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// A record that a majority of the nodes has on its disk. Every node gets the same ones in
        /// the same order. `record` is borrowed for this call.
        apply: *const fn (*anyopaque, record: []const u8) StateMachine.ApplyError!void,
        /// Writes all that the records so far have led to.
        snapshot: *const fn (*anyopaque, *std.Io.Writer) StateMachine.SnapshotError!void,
        /// Forgets everything and starts from what `snapshot` wrote.
        restore: *const fn (*anyopaque, *std.Io.Reader) StateMachine.RestoreError!void,
    };
};

pub const Machine = struct {
    application: Application,
    records: Records,
    /// Of the entry applied last.
    term: Term,
    /// The term whose stream this node appended, the last one if there were several.
    own_term: Term,
    /// How much of that stream has been applied.
    own_applied: u64,
    /// A snapshot of another node took the place of some of the log, so `own_applied` is not all.
    own_skipped: bool,

    pub fn init(
        machine: *Machine,
        gpa: Allocator,
        application: Application,
        record_bytes_max: u32,
    ) Allocator.Error!void {
        machine.* = .{
            .application = application,
            .records = undefined,
            .term = .zero,
            .own_term = .zero,
            .own_applied = 0,
            .own_skipped = false,
        };
        try machine.records.init(gpa, record_bytes_max);
    }

    pub fn deinit(machine: *Machine, gpa: Allocator) void {
        machine.records.deinit(gpa);
        machine.* = undefined;
    }

    /// This node leads, and the first entry of its term has been applied.
    pub fn own_begin(machine: *Machine) void {
        assert(machine.term.order(machine.own_term) == .gt);
        machine.own_term = machine.term;
        machine.own_applied = 0;
        machine.own_skipped = false;
    }

    pub fn apply(machine: *Machine, entry: *const Entry) StateMachine.ApplyError!void {
        assert(entry.term.order(machine.term) != .lt);
        machine.term = entry.term;
        if (entry.kind != .normal) return;
        machine.records.feed(entry.term, entry.data, machine) catch return error.StateMachineFailed;
        if (entry.term == machine.own_term) machine.own_applied += entry.data.len;
    }

    /// `Records.feed` calls this.
    pub fn record(machine: *Machine, bytes: []const u8) StateMachine.ApplyError!void {
        try machine.application.vtable.apply(machine.application.ptr, bytes);
    }

    pub fn snapshot(machine: *Machine, writer: *std.Io.Writer) StateMachine.SnapshotError!void {
        const records = &machine.records;
        // Each term begins with an entry that drops what is left of the last one.
        assert(records.len == 0 or records.term == machine.term);
        try writer.writeAll(snapshot_magic);
        try writer.writeInt(u64, @backingInt(machine.term), .little);
        try writer.writeInt(u64, records.len, .little);
        try writer.writeAll(records.partial[0..records.len]);
        try machine.application.vtable.snapshot(machine.application.ptr, writer);
    }

    pub fn restore(machine: *Machine, reader: *std.Io.Reader) StateMachine.RestoreError!void {
        const records = &machine.records;
        const magic = try reader.takeArray(snapshot_magic.len);
        if (!std.mem.eql(u8, magic, snapshot_magic)) return error.StateMachineSnapshotInvalid;
        machine.term = @fromBackingInt(try reader.takeInt(u64, .little));
        const len = try reader.takeInt(u64, .little);
        if (len > records.partial.len) return error.StateMachineSnapshotInvalid;
        records.len = @intCast(len);
        records.term = machine.term;
        try reader.readSliceAll(records.partial[0..records.len]);
        machine.own_skipped = true;
        try machine.application.vtable.restore(machine.application.ptr, reader);
    }
};
