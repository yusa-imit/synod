//! synod.sim.workload — the KV workload of the simulator (ADR-008 "Workload"; plan 004 item 10):
//! the command codec, the `KvStateMachine` that replaces the recording state machine, and the
//! `Workload` that invents client operations and builds the history `HistoryChecker` judges.
//!
//! Codec: a `Command` is 24 bytes, `"kv"`, version, kind, client u16, key u16, value u64,
//! op_id u32, crc32 of bytes 0..20, little-endian. `decode` is total: every other byte string
//! is one of five typed errors.
//!
//! State machine: a register file of `keys_count` registers (initially 0). Every applied entry
//! leaves one `Applied` record, drained by the simulation after the event. A no-op, a
//! `conf_change` and any entry of another shape (seeded proposal junk) are recorded with
//! `command = null`: foreign, never handed to the history checker. A `normal` entry that claims
//! to be a command (`command_bytes` long, starting with `"kv"`) and fails to decode, names a key
//! outside the table or puts 0 is corrupt: recorded with `corrupt = true`, state untouched, and
//! `KvStateMachine.check_invariants` and `Workload.applied` return their invariant error for it,
//! so the simulator reports the seed instead of counting it as a pending operation.
//!
//! Workload: clients with one operation outstanding each. An operation is invoked at a
//! successful propose and completed when its proposer applies the same entry at the index it
//! was given. Any other outcome (another entry there, the proposer crashing) leaves it pending
//! for good and retires the client index: the slot gets a fresh index, because a pending
//! operation stays outstanding for `HistoryChecker`'s one-operation-per-client rule. A put never
//! writes 0 (the initial register) and `invoke < complete` strictly: an operation that a lone
//! voter completes in the event that invoked it counts as completed by the next event, and its
//! slot takes a fresh index too.
//!
//! Reads: with `Reads.index` a get leaves no entry in the log. It is a ReadIndex read of the node,
//! completed with the register's value when the node says that the read is ready
//! (`read_completed`), and pending for good when the read failed (`read_failed`).
//!
//! Snapshot stream (little-endian): `"SKV1"`, version u8 (1), keys u16, `keys` values u64, crc32
//! of every byte before it; `11 + 8 * keys` bytes.
//!
//! Allocation: `KvStateMachine.init` and `Workload.init` only; nothing allocates afterwards.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const interfaces = @import("../interfaces.zig");
const types = @import("../types.zig");
const invariants = @import("invariants.zig");
const linearizability = @import("linearizability.zig");
const prng_module = @import("prng.zig");

const Entry = types.Entry;
const Index = types.Index;
const Prng = prng_module.Prng;

pub const Kind = linearizability.Kind;
pub const Operation = linearizability.Operation;

/// Encoded size of a `Command`: "kv", version, kind, client u16, key u16, value u64, op_id u32,
/// crc32 of bytes 0..20; little-endian.
pub const command_bytes: u32 = 24;
pub const command_version: u8 = 1;

/// Bytes covered by the trailing crc32.
const sealed_bytes: usize = 20;

comptime {
    assert(sealed_bytes + @sizeOf(u32) == command_bytes);
}

pub const Command = struct {
    kind: Kind,
    client_index: u16,
    key: u16,
    value: u64,
    op_id: u32,
};

pub const DecodeError = error{
    CommandLength,
    CommandMagic,
    CommandVersion,
    CommandKind,
    CommandChecksum,
};

pub fn encode(command: *const Command, out: *[command_bytes]u8) void {
    assert(@backingInt(command.kind) != 0);
    out[0] = 'k';
    out[1] = 'v';
    out[2] = command_version;
    out[3] = @backingInt(command.kind);
    std.mem.writeInt(u16, out[4..6], command.client_index, .little);
    std.mem.writeInt(u16, out[6..8], command.key, .little);
    std.mem.writeInt(u64, out[8..16], command.value, .little);
    std.mem.writeInt(u32, out[16..20], command.op_id, .little);
    const crc = std.hash.Crc32.hash(out[0..sealed_bytes]);
    std.mem.writeInt(u32, out[sealed_bytes..command_bytes], crc, .little);
    assert(out[2] == command_version);
}

pub fn decode(bytes: []const u8) DecodeError!Command {
    if (bytes.len != command_bytes) return error.CommandLength;

    if (bytes[0] != 'k' or bytes[1] != 'v') return error.CommandMagic;

    if (bytes[2] != command_version) return error.CommandVersion;

    const kind = std.enums.fromInt(Kind, bytes[3]) orelse return error.CommandKind;
    const crc_want = std.mem.readInt(u32, bytes[sealed_bytes..command_bytes][0..4], .little);
    if (std.hash.Crc32.hash(bytes[0..sealed_bytes]) != crc_want) return error.CommandChecksum;

    const command: Command = .{
        .kind = kind,
        .client_index = std.mem.readInt(u16, bytes[4..6], .little),
        .key = std.mem.readInt(u16, bytes[6..8], .little),
        .value = std.mem.readInt(u64, bytes[8..16], .little),
        .op_id = std.mem.readInt(u32, bytes[16..20], .little),
    };
    assert(bytes.len == command_bytes);
    return command;
}

pub const KvStateMachine = struct {
    pub const Applied = struct {
        index: Index,
        entry_fingerprint: u64,
        /// Null for a foreign entry (no-op, `conf_change`, other shapes) and a corrupt one.
        command: ?Command,
        /// put: the stored value; get: the current value (0 = never written); null command: 0.
        result: u64,
        /// The entry claimed to be a command and is not a valid one: see the module doc.
        corrupt: bool,
    };

    /// `restore_drops_key` plants a restore that forgets the last key (plan 005 item 6),
    /// `held_drifts` a held snapshot that has the state as of when it is taken away.
    pub const Fault = enum(u8) { none = 1, restore_drops_key = 2, held_drifts = 3 };

    pub const Options = struct {
        keys_count: u16,
        applied_max: u32,
        /// `snapshot` holds the stream, says `SnapshotLater`, and `held_take` gives it later.
        snapshots_later: bool = false,
        fault: Fault = .none,
    };

    pub const InvariantError = error{KvInvariant};

    /// The snapshot stream: magic, version u8, keys u16, values u64 each, crc32.
    pub const snapshot_magic = "SKV1".*;
    pub const snapshot_version: u8 = 1;

    values: []u64,
    /// Where `restore` verifies a stream before any register is written.
    staged: []u64,
    /// The stream of the last snapshot if `snapshots_later`, else empty.
    held: []u8,
    /// Whether `held` waits to be taken.
    holds: bool,
    /// Digest of the state that `held` has, also after it was taken.
    held_digest: u64,
    records: []Applied,
    len: u32,
    fault: Fault,
    /// Streams `restore` accepted over the machine's life; `reset` keeps it (a restart does not
    /// forget that it restored), so the simulator can tell an install from a plain apply.
    restores: u64,

    pub fn init(kv: *KvStateMachine, gpa: Allocator, options: Options) Allocator.Error!void {
        assert(options.keys_count > 0);
        assert(options.applied_max > 0);
        const values = try gpa.alloc(u64, options.keys_count);
        errdefer gpa.free(values);

        const staged = try gpa.alloc(u64, options.keys_count);
        errdefer gpa.free(staged);

        const held_len = if (options.snapshots_later) snapshot_bytes(options.keys_count) else 0;
        const held = try gpa.alloc(u8, held_len);
        errdefer gpa.free(held);

        const records = try gpa.alloc(Applied, options.applied_max);
        @memset(values, 0);
        @memset(staged, 0);
        kv.* = .{
            .values = values,
            .staged = staged,
            .held = held,
            .holds = false,
            .held_digest = 0,
            .records = records,
            .len = 0,
            .fault = options.fault,
            .restores = 0,
        };
    }

    pub fn deinit(kv: *KvStateMachine, gpa: Allocator) void {
        assert(kv.values.len > 0);
        assert(kv.records.len > 0);
        assert(kv.staged.len > 0);
        gpa.free(kv.records);
        gpa.free(kv.held);
        gpa.free(kv.staged);
        gpa.free(kv.values);
        kv.* = undefined;
    }

    pub fn as_state_machine(kv: *KvStateMachine) interfaces.StateMachine {
        assert(kv.len <= kv.records.len);
        return interfaces.StateMachine.init(kv);
    }

    /// Never fails except when `applied_max` records are undrained: `StateMachineFailed`.
    pub fn apply(kv: *KvStateMachine, entry: *const Entry) interfaces.StateMachine.ApplyError!void {
        assert(entry.index != Index.zero);
        assert(kv.len <= kv.records.len);
        if (kv.len == kv.records.len) return error.StateMachineFailed;

        var record: Applied = .{
            .index = entry.index,
            .entry_fingerprint = invariants.fingerprint(entry),
            .command = null,
            .result = 0,
            .corrupt = false,
        };
        switch (parse(entry, kv.values.len)) {
            .foreign => {},
            .corrupt => record.corrupt = true,
            .command => |command| {
                record.command = command;
                record.result = kv.execute(&command);
            },
        }
        kv.records[kv.len] = record;
        kv.len += 1;
    }

    /// Runs `command` on its register and returns the result a record carries. Preconditions:
    /// `parse` accepted it: the key is in the table and a put's value is not 0.
    fn execute(kv: *KvStateMachine, command: *const Command) u64 {
        assert(command.key < kv.values.len);
        switch (command.kind) {
            .put => {
                assert(command.value != 0); // A put never writes the initial register value.
                kv.values[command.key] = command.value;
                return command.value;
            },
            .get => return kv.values[command.key],
        }
    }

    /// Bytes of the snapshot stream of a table of `keys_count` registers (`11 + 8 * keys`).
    pub fn snapshot_bytes(keys_count: u16) u32 {
        return 11 + 8 * @as(u32, keys_count);
    }

    /// A hash of the register file; equal tables have equal digests.
    pub fn digest(kv: *const KvStateMachine) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(kv.values));
    }

    /// The register `key` holds (precondition: `key < keys_count`).
    pub fn value(kv: *const KvStateMachine, key: u16) u64 {
        assert(key < kv.values.len);
        return kv.values[key];
    }

    /// Writes the snapshot stream (module doc), or holds it and says `SnapshotLater`;
    /// `WriteFailed` when `writer` is too small. The registers and the undrained records are
    /// untouched.
    pub fn snapshot(
        kv: *KvStateMachine,
        writer: *Io.Writer,
    ) interfaces.StateMachine.SnapshotError!void {
        if (kv.held.len == 0) return kv.snapshot_write(writer);
        assert(!kv.holds); // The node waits for one at a time.
        var held = Io.Writer.fixed(kv.held);
        try kv.snapshot_write(&held);
        assert(held.end == kv.held.len);
        kv.holds = true;
        kv.held_digest = kv.digest();
        return error.SnapshotLater;
    }

    /// The stream that `snapshot` held; nothing is held any more. Borrowed until the next call.
    pub fn held_take(kv: *KvStateMachine) []const u8 {
        assert(kv.holds);
        kv.holds = false;
        if (kv.fault == .held_drifts) {
            var held = Io.Writer.fixed(kv.held);
            kv.snapshot_write(&held) catch unreachable; // proof: it fits, as `snapshot` saw.
        }
        return kv.held;
    }

    fn snapshot_write(kv: *const KvStateMachine, writer: *Io.Writer) Io.Writer.Error!void {
        assert(kv.len <= kv.records.len);
        assert(kv.values.len <= std.math.maxInt(u16));
        var crc = std.hash.Crc32.init();
        var head: [7]u8 = undefined;
        @memcpy(head[0..4], &snapshot_magic);
        head[4] = snapshot_version;
        std.mem.writeInt(u16, head[5..7], @intCast(kv.values.len), .little);
        try writer.writeAll(&head);
        crc.update(&head);
        for (kv.values) |register| {
            var bytes: [8]u8 = undefined;
            std.mem.writeInt(u64, &bytes, register, .little);
            try writer.writeAll(&bytes);
            crc.update(&bytes);
        }
        var tail: [4]u8 = undefined;
        std.mem.writeInt(u32, &tail, crc.final(), .little);
        try writer.writeAll(&tail);
    }

    /// Loads the snapshot stream: the whole stream (magic, version, this machine's key count,
    /// crc32) is verified in `staged` before any register changes, so a stream that fails
    /// (`StateMachineSnapshotInvalid`, or the reader running dry) leaves the table as it was.
    /// Consumes exactly the stream. Undrained records are kept: they are applied entries.
    pub fn restore(
        kv: *KvStateMachine,
        reader: *Io.Reader,
    ) interfaces.StateMachine.RestoreError!void {
        assert(kv.len <= kv.records.len);
        assert(kv.staged.len == kv.values.len);
        var head: [7]u8 = undefined;
        try reader.readSliceAll(&head);
        if (!std.mem.eql(u8, head[0..4], &snapshot_magic)) return error.StateMachineSnapshotInvalid;

        if (head[4] != snapshot_version) return error.StateMachineSnapshotInvalid;

        const keys_count = std.mem.readInt(u16, head[5..7], .little);
        if (keys_count != kv.values.len) return error.StateMachineSnapshotInvalid;

        var crc = std.hash.Crc32.init();
        crc.update(&head);
        for (kv.staged) |*register| {
            var bytes: [8]u8 = undefined;
            try reader.readSliceAll(&bytes);
            crc.update(&bytes);
            register.* = std.mem.readInt(u64, &bytes, .little);
        }
        var tail: [4]u8 = undefined;
        try reader.readSliceAll(&tail);
        if (std.mem.readInt(u32, &tail, .little) != crc.final()) {
            return error.StateMachineSnapshotInvalid;
        }
        @memcpy(kv.values, kv.staged);
        kv.holds = false; // The node has forgotten what it asked for.
        // The planted fault: the last register is not restored.
        if (kv.fault == .restore_drops_key) kv.values[kv.values.len - 1] = 0;
        kv.restores += 1;
    }

    /// The records applied since the last `drain`, in apply order; empties the buffer. Borrowed
    /// until the next `apply`.
    pub fn drain(kv: *KvStateMachine) []const Applied {
        assert(kv.len <= kv.records.len);
        const drained = kv.records[0..kv.len];
        kv.len = 0;
        assert(drained.len <= kv.records.len);
        return drained;
    }

    /// Restart: every key back to 0 and the undrained records void (the machine is volatile).
    pub fn reset(kv: *KvStateMachine) void {
        assert(kv.len <= kv.records.len);
        @memset(kv.values, 0);
        kv.len = 0;
        kv.holds = false;
        assert(kv.records.len > 0);
    }

    pub fn check_invariants(kv: *const KvStateMachine) InvariantError!void {
        if (kv.values.len == 0) return error.KvInvariant;

        if (kv.len > kv.records.len) return error.KvInvariant;

        for (kv.records[0..kv.len]) |record| {
            if (record.index == Index.zero) return error.KvInvariant;

            if (record.corrupt) return error.KvInvariant;

            const command = record.command orelse continue;
            if (command.key >= kv.values.len) return error.KvInvariant;
        }
    }
};

/// What a log entry is to the state machine.
const Parsed = union(enum) {
    /// Not a workload entry: a no-op, a `conf_change`, or bytes of another shape.
    foreign,
    command: Command,
    /// Claims to be a command (`command_bytes` long, starting with `"kv"`) but is not valid.
    corrupt,
};

/// Classifies `entry`; a command it returns has a key below `keys_count` and, for a put, a
/// value other than 0.
fn parse(entry: *const Entry, keys_count: usize) Parsed {
    assert(keys_count > 0);
    assert(keys_count <= std.math.maxInt(u16) + 1);
    if (entry.kind != .normal) return .foreign;

    if (entry.data.len != command_bytes) return .foreign;

    if (!std.mem.startsWith(u8, entry.data, "kv")) return .foreign;

    const command = decode(entry.data) catch |err| switch (err) {
        error.CommandLength,
        error.CommandMagic,
        error.CommandVersion,
        error.CommandKind,
        error.CommandChecksum,
        => return .corrupt,
    };
    if (command.key >= keys_count) return .corrupt;

    // `encode` accepts 0, but a put never writes the initial register value.
    if (command.kind == .put and command.value == 0) return .corrupt;

    return .{ .command = command };
}

/// `log_index` is where the proposed entry stands, or zero for a ReadIndex read, whose `ctx` is
/// the command's `op_id`.
pub const Invocation = struct { node_index: u8, log_index: Index, event_index: u64 };

/// What a client slot is doing.
const SlotState = enum(u8) {
    /// May be given a command.
    free,
    /// Has an operation outstanding: `Slot.op`.
    busy,
    /// Out of fresh client indices (`u16`): never used again.
    dead,
};

/// One concurrent client: the index its next operation carries, and its outstanding operation.
const Slot = struct { client_index: u16, state: SlotState, op: u32 };

/// What the workload remembers about an invoked operation besides its `Operation`.
const Meta = struct { node_index: u8, log_index: Index, op_id: u32 };

pub const Workload = struct {
    pub const Fault = enum(u8) {
        none = 1,
        ack_uncommitted = 2,
        /// With `Reads.index`: a node that believes it leads answers a get at once.
        stale_read = 3,
    };

    /// How a get is served.
    pub const Reads = enum(u8) {
        /// As an entry of the log, like a put.
        log = 1,
        /// By ReadIndex.
        index = 2,
    };

    pub const Options = struct {
        /// Concurrent clients; 0 = no workload.
        clients_count: u16,
        keys_count: u16,
        /// Percent of commands that are puts, `[0, 100]`.
        put_percent: u8,
        /// A command is due every `[1, op_interval_ms_max]` ms.
        op_interval_ms_max: u32,
        fault: Fault,
        reads: Reads = .log,
    };

    /// `ops_invoked == history().len`; `ops_completed` counts records with a complete event;
    /// `ops_pending == ops_invoked - ops_completed` (in flight and gone pending alike).
    pub const Stats = struct { ops_invoked: u32, ops_completed: u32, ops_pending: u32 };

    pub const InvariantError = error{WorkloadInvariant};

    options: Options,
    history_ops_max: u32,
    prng: Prng,
    ops: []Operation,
    metas: []Meta,
    slots: []Slot,
    len: u32,
    completed: u32,
    /// When the next command is due; `maxInt(u64)` without clients.
    due_ms: u64,
    op_id_next: u32,
    /// The next fresh client index; a retired slot takes it.
    client_next: u32,

    /// Allocates the history (`history_ops_max` records, their notes and one slot per client)
    /// and nothing else afterwards.
    pub fn init(
        workload: *Workload,
        gpa: Allocator,
        options: Options,
        history_ops_max: u32,
        prng: Prng,
    ) Allocator.Error!void {
        assert(history_ops_max > 0);
        assert(options.put_percent <= 100);
        const ops = try gpa.alloc(Operation, history_ops_max);
        errdefer gpa.free(ops);

        const metas = try gpa.alloc(Meta, history_ops_max);
        errdefer gpa.free(metas);

        const slots = try gpa.alloc(Slot, options.clients_count);
        for (slots, 0..) |*slot, at| {
            slot.* = .{ .client_index = @intCast(at), .state = .free, .op = 0 };
        }
        workload.* = .{
            .options = options,
            .history_ops_max = history_ops_max,
            .prng = prng,
            .ops = ops,
            .metas = metas,
            .slots = slots,
            .len = 0,
            .completed = 0,
            .due_ms = std.math.maxInt(u64),
            .op_id_next = 0,
            .client_next = options.clients_count,
        };
        if (options.clients_count == 0) return;

        assert(options.keys_count > 0);
        assert(options.op_interval_ms_max > 0);
        workload.due_ms = 1 + workload.prng.uint_less_than(options.op_interval_ms_max);
    }

    pub fn deinit(workload: *Workload, gpa: Allocator) void {
        assert(workload.ops.len == workload.history_ops_max);
        assert(workload.metas.len == workload.history_ops_max);
        gpa.free(workload.slots);
        gpa.free(workload.metas);
        gpa.free(workload.ops);
        workload.* = undefined;
    }

    /// When the next command is due; null when `clients_count == 0` or the history is full.
    pub fn next_due_ms(workload: *const Workload) ?u64 {
        assert(workload.len <= workload.history_ops_max);
        if (workload.options.clients_count == 0) return null;

        if (workload.len == workload.history_ops_max) return null;

        assert(workload.due_ms != std.math.maxInt(u64));
        return workload.due_ms;
    }

    /// Precondition: `next_due_ms() != null` and `now_ms >= next_due_ms().?`. Draws the next due
    /// time in `[now_ms + 1, now_ms + op_interval_ms_max]`, then returns a command for a free
    /// client, or null when every client has an operation outstanding.
    pub fn next_command(workload: *Workload, now_ms: u64) ?Command {
        const due_ms = workload.next_due_ms() orelse unreachable; // Caller contract.
        assert(now_ms >= due_ms);
        const options = workload.options;
        const prng = &workload.prng;
        workload.due_ms = now_ms + 1 + prng.uint_less_than(options.op_interval_ms_max);

        var free_count: u32 = 0;
        for (workload.slots) |slot| {
            if (slot.state == .free) free_count += 1;
        }
        if (free_count == 0) return null;

        var skip = prng.uint_less_than(free_count);
        const client_index = for (workload.slots) |slot| {
            if (slot.state != .free) continue;

            if (skip == 0) break slot.client_index;
            skip -= 1;
        } else unreachable; // `free_count` slots are free and `skip < free_count`.
        const kind: Kind = if (prng.chance(options.put_percent)) .put else .get;
        const key: u16 = @intCast(prng.uint_less_than(options.keys_count));
        // A put never writes 0: it is the register's initial value.
        const value = if (kind == .put) 1 + prng.uint_less_than(std.math.maxInt(u64)) else 0;
        assert(workload.op_id_next < std.math.maxInt(u32));
        const op_id = workload.op_id_next;
        workload.op_id_next += 1;
        return .{
            .kind = kind,
            .client_index = client_index,
            .key = key,
            .value = value,
            .op_id = op_id,
        };
    }

    /// The command was proposed successfully: its client now has an operation outstanding.
    pub fn invoked(workload: *Workload, command: *const Command, invocation: Invocation) void {
        assert(workload.len < workload.history_ops_max);
        assert(command.key < workload.options.keys_count);
        const slot_at = workload.slot_of(command.client_index);
        const slot = &workload.slots[slot_at];
        assert(slot.state == .free);
        const op_at = workload.len;
        workload.ops[op_at] = .{
            .client_index = command.client_index,
            .kind = command.kind,
            .key = command.key,
            .value = if (command.kind == .put) command.value else 0,
            .invoke_event = invocation.event_index,
            .complete_event = null,
        };
        workload.metas[op_at] = .{
            .node_index = invocation.node_index,
            .log_index = invocation.log_index,
            .op_id = command.op_id,
        };
        slot.state = .busy;
        slot.op = op_at;
        workload.len += 1;
        if (workload.options.fault != .ack_uncommitted) return;

        if (command.kind != .put) return;

        // The planted lie: the client is told its put is durable before it is. The slot takes
        // a fresh client index because the ack is the very next event: the client's next
        // invoke could land on it, and `HistoryChecker` needs the two strictly apart.
        workload.ops[op_at].complete_event = invocation.event_index + 1;
        workload.completed += 1;
        workload.slot_renew(slot);
    }

    /// The command was refused (`ProposeNotLeader`, `ProposeLogFull`): no record is made.
    pub fn rejected(workload: *Workload, command: *const Command) void {
        assert(workload.slots[workload.slot_of(command.client_index)].state == .free);
        assert(command.op_id < workload.op_id_next);
    }

    /// Node `node_index` applied `record` during event `event_index`. The record comes from
    /// the log, so a corrupt one, an own entry naming another client and an apply at or before
    /// the invoke event are `WorkloadInvariant`, not assertions.
    pub fn applied(
        workload: *Workload,
        node_index: u8,
        record: *const KvStateMachine.Applied,
        event_index: u64,
    ) InvariantError!void {
        assert(record.index != Index.zero);
        assert(workload.len <= workload.history_ops_max);
        if (record.corrupt) return error.WorkloadInvariant;

        for (workload.slots) |*slot| {
            if (slot.state != .busy) continue;

            const meta = workload.metas[slot.op];
            if (meta.node_index != node_index or meta.log_index != record.index) continue;

            const command = record.command orelse {
                workload.slot_renew(slot); // A no-op or membership entry took the index.
                continue;
            };
            if (command.op_id != meta.op_id) {
                workload.slot_renew(slot); // Another command took the index.
                continue;
            }
            const op = &workload.ops[slot.op];
            if (command.client_index != op.client_index) return error.WorkloadInvariant;

            if (event_index < op.invoke_event) return error.WorkloadInvariant;

            if (op.kind == .get) op.value = record.result;
            workload.complete(slot, event_index);
        }
    }

    /// The operation of `slot` is completed in event `event_index`, or in the one after it if it
    /// was invoked in this one. Then the next invoke could be that same event, and the two must
    /// be apart for the checker: the slot takes a fresh client index.
    fn complete(workload: *Workload, slot: *Slot, event_index: u64) void {
        const op = &workload.ops[slot.op];
        assert(slot.state == .busy);
        assert(op.complete_event == null);
        assert(event_index >= op.invoke_event);
        op.complete_event = @max(event_index, op.invoke_event + 1);
        workload.completed += 1;
        if (event_index == op.invoke_event) return workload.slot_renew(slot);
        slot.state = .free;
    }

    /// The register that the ReadIndex read `ctx` of node `node_index` wants, or null if nobody
    /// waits for that read.
    pub fn read_key(workload: *const Workload, node_index: u8, ctx: u64) ?u16 {
        const at = workload.read_slot(node_index, ctx) orelse return null;
        return workload.ops[workload.slots[at].op].key;
    }

    /// The read `ctx` of node `node_index` found `value`. Precondition: `read_key` knows it.
    pub fn read_completed(
        workload: *Workload,
        node_index: u8,
        ctx: u64,
        value: u64,
        event_index: u64,
    ) void {
        const slot = &workload.slots[workload.read_slot(node_index, ctx).?];
        assert(workload.ops[slot.op].kind == .get);
        workload.ops[slot.op].value = value;
        workload.complete(slot, event_index);
    }

    /// The read `ctx` of node `node_index` failed: nobody will ever know what it would have found.
    pub fn read_failed(workload: *Workload, node_index: u8, ctx: u64) void {
        const at = workload.read_slot(node_index, ctx) orelse return;
        workload.slot_renew(&workload.slots[at]);
    }

    /// The slot whose operation is the ReadIndex read `ctx` of node `node_index`.
    fn read_slot(workload: *const Workload, node_index: u8, ctx: u64) ?usize {
        for (workload.slots, 0..) |slot, at| {
            if (slot.state != .busy) continue;

            const meta = workload.metas[slot.op];
            if (meta.log_index != Index.zero) continue; // An entry of the log.

            if (meta.node_index == node_index and meta.op_id == ctx) return at;
        }
        return null;
    }

    /// Node `node_index` crashed: every operation it proposed that is outstanding goes pending.
    pub fn crashed(workload: *Workload, node_index: u8) void {
        assert(workload.len <= workload.history_ops_max);
        assert(workload.completed <= workload.len);
        for (workload.slots) |*slot| {
            if (slot.state != .busy) continue;

            if (workload.metas[slot.op].node_index == node_index) workload.slot_renew(slot);
        }
    }

    /// The slot index whose current client index is `client_index`. Precondition: there is one.
    fn slot_of(workload: *const Workload, client_index: u16) usize {
        for (workload.slots, 0..) |slot, at| {
            if (slot.state == .dead) continue;

            if (slot.client_index == client_index) return at;
        }
        unreachable; // Caller contract: `client_index` came from `next_command` of a live slot.
    }

    /// The slot's operation is over (pending for good, or acked by the lie): the slot takes a
    /// fresh client index and is free again, or is dead when the indices ran out.
    fn slot_renew(workload: *Workload, slot: *Slot) void {
        assert(slot.state == .busy);
        assert(workload.client_next <= std.math.maxInt(u16) + 1);
        if (workload.client_next > std.math.maxInt(u16)) {
            slot.state = .dead;
            return;
        }
        slot.client_index = @intCast(workload.client_next);
        slot.state = .free;
        workload.client_next += 1;
    }

    pub fn history(workload: *const Workload) []const Operation {
        return workload.ops[0..workload.len];
    }

    pub fn stats(workload: *const Workload) Stats {
        assert(workload.completed <= workload.len);
        return .{
            .ops_invoked = workload.len,
            .ops_completed = workload.completed,
            .ops_pending = workload.len - workload.completed,
        };
    }

    pub fn check_invariants(workload: *const Workload) InvariantError!void {
        if (workload.len > workload.history_ops_max) return error.WorkloadInvariant;

        var completed: u32 = 0;
        for (workload.history()) |op| {
            if (op.key >= workload.options.keys_count) return error.WorkloadInvariant;

            const end = op.complete_event orelse continue;
            if (end <= op.invoke_event) return error.WorkloadInvariant;

            completed += 1;
        }
        if (completed != workload.completed) return error.WorkloadInvariant;

        for (workload.slots) |slot| {
            if (slot.state != .busy) continue;

            if (slot.op >= workload.len) return error.WorkloadInvariant;

            const op = workload.ops[slot.op];
            if (op.complete_event != null) return error.WorkloadInvariant;

            if (op.client_index != slot.client_index) return error.WorkloadInvariant;
        }
    }
};
