//! synod.raft.contract — the declarations a driver sees of the pure Raft `Node` (ADR-007,
//! ADR-009): `Config`, `Restore`, `Input`, `SnapshotDue`, `Effect`, `Effects`, `Role`, `Status`
//! and the error sets. Split from `node.zig` to keep both under the file cap; `node.zig`
//! re-exports every name, so `node.Config` and `raft.Config` keep working.
//!
//! Invariants: none of its own; the docs on each field state the contract `Node` enforces.
//! Allocation: none. Cost sketch: types and `Effect.phase` only.

/// Node configuration. Spelled out at every call site; no defaults (ADR-007).
pub const Config = struct {
    /// This node. Never `.none`.
    id: NodeId,
    /// Sent in every `Header`; within `protocol_version_min..=protocol_version_current`.
    protocol_version: u16,
    /// `t`: the election timeout is drawn from `[t, 2t)` ticks. Greater than `heartbeat_ticks`.
    election_ticks: u32,
    /// A leader heartbeats every this many ticks; in `1..t-1`. A probing peer's round expires
    /// after this many ticks, so a peer's round trip must stay below it to ever be matched.
    heartbeat_ticks: u32,
    /// Per voter set, within `1..=types.voters_max`.
    voters_max: u32,
    /// Within `0..=types.learners_max`.
    learners_max: u32,
    /// Unacknowledged `AppendRequest`s per peer; greater than zero.
    inflight_max: u32,
    /// Slots in the node's log; greater than zero. Proposals leave an eighth of them free.
    log_entries_max: u32,
    /// Bytes in the node-owned entry-byte arena.
    log_bytes_max: u32,
    /// A snapshot is due once `applied - log.base.index >= this`; in `1..log_entries_max-1`.
    /// Zero turns compaction off (no due is ever emitted) for a harness whose state machine
    /// cannot snapshot yet (the simulator, until plan 005 item 6); a real node never sets it.
    snapshot_entries_min: u32,
    /// Entries kept at or below a saved snapshot for slightly lagging peers; below
    /// `snapshot_entries_min` (zero when compaction is off).
    snapshot_trailing: u32,
    /// Most ReadIndex reads pending at once (ADR-009 "ReadIndex"); at least one.
    reads_max: u32,
    /// Validates every received `Message` and bounds every batch.
    message_limits: Message.Limits,
};

/// State recovered from the store, borrowed for the `init` call only; `init` copies all of it.
pub const Restore = struct {
    hard_state: HardState,
    /// The last entry the store's snapshot covers (`Base.zero` when there is none). The node
    /// starts with that index committed, applied and snapshotted, and its log based there.
    snapshot: log_module.Base,
    /// The log above `snapshot.index`, contiguous from `snapshot.index + 1`.
    entries: []const Entry,
    configuration: Configuration,
};

pub const Input = union(enum) {
    /// Borrowed until `step` returns.
    message: *const Message,
    /// One logical tick; carries no time value.
    tick,
    /// Command bytes, borrowed until `step` returns. Leader only.
    propose: []const u8,
    /// The target configuration (voters and learners, settled), borrowed until `step` returns.
    /// The leader builds `enter_joint(current, target)` and appends it (ADR-009). Leader only.
    conf_change: *const Configuration,
    /// A linearizable read request; `ctx` is echoed in `Read`. Leader only (ADR-009).
    read_index: u64,
    /// The driver saved and synced the pending `snapshot_due` at this index. Emits nothing.
    snapshot_saved: Index,
    /// Nothing comes of the pending `snapshot_due` at this index. Emits nothing; a later step
    /// names a new one.
    snapshot_abandoned: Index,
    /// The state machine of a leader is no good any more, so it stops leading, at the same term.
    /// Nothing if it does not lead.
    resign,
    /// The leader is about to stop, and tells another node to lead (`transfer.zig`). Nothing if it
    /// does not lead, or if no other voter that is there has the whole log yet.
    hand_over,
};

/// One ReadIndex read: the caller's `ctx` and the commit index it must see applied (ADR-009).
pub const Read = struct {
    ctx: u64,
    index: Index,
};

/// A snapshot the leader asks the driver to send (ADR-009 "InstallSnapshot"): the driver reads
/// the stored record, checks it is exactly `snapshot`, and sends an `install_snapshot` with
/// `header` and the record's data and configuration (`StoreCorrupt` on a mismatch).
pub const SnapshotSend = struct {
    header: Header,
    snapshot: log_module.Base,
};

/// A snapshot the node asks the driver to take: the state machine as of `snapshot.index`.
pub const SnapshotDue = struct {
    /// `(applied, term of the entry at applied)`.
    snapshot: log_module.Base,
    /// The configuration as of `snapshot.index`; borrowed from the node.
    configuration: Configuration,
};

pub const Effect = union(enum) {
    truncate: Index,
    /// Non-empty and contiguous.
    append: []const Entry,
    save_hard_state: HardState,
    /// The destination is `header().to` (ADR-006).
    send: Message,
    /// In index order, each exactly once.
    apply: []const Entry,
    /// `.none` means unknown. Informational.
    leader_changed: NodeId,
    /// Notify phase. Reads confirmed by a quorum, a FIFO prefix; borrowed from the node.
    read_ready: []const Read,
    /// Notify phase. Reads failed by a step-down; borrowed from the node.
    read_failed: []const Read,
    /// Snapshot phase: at most one per step, always the last effect.
    snapshot_due: SnapshotDue,
    /// Persist phase. An installed snapshot; `snapshot.data` borrows `Input.message`.
    save_snapshot: interfaces.SnapshotRecord,
    /// Send phase. The driver fills the data from the store (`SnapshotSend`).
    send_snapshot: SnapshotSend,
    /// Apply phase. Restore the state machine from the snapshot just saved at this index;
    /// before any `apply`.
    restore: Index,

    /// Execution phases: the persist phase, then send, then apply, then notify, then snapshot.
    pub const Phase = enum(u8) { persist = 1, send = 2, apply = 3, notify = 4, snapshot = 5 };

    /// The phase in which a driver executes `effect`. Emission order is non-decreasing in it.
    pub fn phase(effect: *const Effect) Phase {
        const result: Phase = switch (effect.*) {
            .truncate, .append, .save_hard_state, .save_snapshot => .persist,
            .send, .send_snapshot => .send,
            .apply, .restore => .apply,
            .leader_changed, .read_ready, .read_failed => .notify,
            .snapshot_due => .snapshot,
        };
        assert(@backingInt(result) >= @backingInt(Phase.persist));
        assert(@backingInt(result) <= @backingInt(Phase.snapshot));
        return result;
    }
};

/// Borrowed view of the effects of one `step`, valid until the next `step()`/`deinit()`.
pub const Effects = struct { items: []const Effect };

pub const Role = enum { follower, pre_candidate, candidate, leader };

pub const Status = struct {
    role: Role,
    term: Term,
    vote: NodeId,
    leader: NodeId,
    commit_index: Index,
    applied_index: Index,
    last_index: Index,
    /// The index of the last snapshot the driver confirmed; zero when none.
    snapshot_index: Index,
    /// The index of the entry that set the current configuration; `log.base.index` when it is the
    /// base one (zero until the log is first compacted).
    configuration_index: Index,
    /// Reads registered and neither ready nor failed yet.
    reads_pending: u32,
};

/// Most other nodes that a leader sends to.
pub const peers_max = membership.conf_ids_max;

/// Another node, as a leader sees it.
pub const Peer = struct {
    id: NodeId,
    /// Its log is the leader's up to here, on its disk.
    matched: Index,
    /// For how many ticks nothing has come from it.
    silent_ticks: u64,
};

pub const InitError = Allocator.Error || ConfError || membership.ConfDecodeError ||
    error{ RestoreLogFull, RestoreInconsistent };
pub const ReceiveError = MessageError || ConfError || membership.ConfDecodeError ||
    error{StepMisrouted};
pub const ProposeError = error{ ProposeNotLeader, ProposeTooLarge, ProposeLogFull };
pub const ConfChangeError = ConfError || error{
    ConfChangeNotLeader,
    ConfChangePending,
    ConfChangeTooLarge,
    ConfChangeLogFull,
};
pub const ReadIndexError = error{ ReadIndexNotLeader, ReadIndexNotReady, ReadIndexFull };
pub const StepError = ReceiveError || ProposeError || ConfChangeError || ReadIndexError ||
    error{SnapshotUnexpected};
pub const InvariantError = log_module.Log.InvariantError || error{
    InvariantCommitBeyondLog,
    InvariantAppliedBeyondCommit,
    InvariantTermBehindLog,
    InvariantVoteWithoutTerm,
    InvariantLeaderRole,
    InvariantEntryDataMisplaced,
    InvariantElectionTimeout,
    InvariantProgressOrder,
    InvariantInflightOverflow,
    InvariantBaseBeyondApplied,
    InvariantConfigurationInvalid,
    InvariantReadOrder,
};

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const interfaces = @import("../interfaces.zig");
const log_module = @import("../log.zig");
const membership = @import("membership.zig");
const types = @import("../types.zig");

const ConfError = types.ConfError;
const Configuration = types.Configuration;
const Entry = types.Entry;
const HardState = types.HardState;
const Header = types.Header;
const Index = types.Index;
const Message = types.Message;
const MessageError = types.MessageError;
const NodeId = types.NodeId;
const Term = types.Term;
