//! synod.raft.node_init — the free functions `Node.init` is built from: `Config` assertions,
//! the `Restore` data check, the sizes of the node's preallocated arrays, the election-timeout
//! draw, the membership copy, membership tests, and the entry-byte-arena `log_append`. Split
//! from `node.zig` to keep both files readable.
//!
//! Invariants: nothing here allocates or keeps state; every size is a pure function of `Config`
//! (a caller bug in `Config` is asserted), and `restore_validate` returns a typed error for bad
//! data (never asserts on it), so a failed `init` leaves nothing allocated.
//!
//! Cost sketch: `restore_validate` is one pass over the restored entries; the rest is O(1) or
//! one `memcpy` of at most `2 * voters_max + learners_max` ids.

/// Effect slots beyond one per peer. The worst step is a follower that adopts a higher term and
/// accepts a conflicting batch: `save_hard_state`, `truncate`, `append`, `save_hard_state`
/// (commit), the reply `send`, `apply`, `leader_changed(none)`, `leader_changed(id)` = 8 with
/// one send, plus the one `snapshot_due` (ADR-009) = 9, so `peers_max + 9` for ADR-009's 10
/// worst case (`peers_max >= 1`, `read_failed` joins later). The leader's worst steps are
/// smaller: the win of a lone voter (`save`, `append`, `save`, `apply`, `leader_changed`,
/// `snapshot_due`) and a response (`save`, one send, `apply`, `snapshot_due`).
pub const effects_fixed_count: u32 = 9;

/// Asserts the `Config` contract of ADR-007: a caller's bug, never a returned error.
pub fn assert_config(config: *const Config) void {
    assert(config.id != .none);
    assert(config.protocol_version >= types.protocol_version_min);
    assert(config.protocol_version <= types.protocol_version_current);
    assert(config.heartbeat_ticks >= 1);
    assert(config.heartbeat_ticks < config.election_ticks);
    assert(config.voters_max >= 1);
    assert(config.voters_max <= types.voters_max);
    assert(config.learners_max <= types.learners_max);
    assert(config.inflight_max > 0);
    assert(config.log_entries_max > 0);
    assert(config.snapshot_entries_min < config.log_entries_max);
    assert(config.reads_max >= 1);
    if (config.snapshot_entries_min == 0) {
        assert(config.snapshot_trailing == 0); // Compaction off (see `Config`).
    } else {
        assert(config.snapshot_trailing < config.snapshot_entries_min);
    }
}

/// `peers_max = 2 * voters_max + learners_max`: a leader is not always in its own configuration
/// (`reconfigure.may_campaign`), so it can have a peer for every place in it.
pub fn effects_capacity(config: *const Config) u32 {
    const peers_max = 2 * config.voters_max + config.learners_max;
    assert(peers_max >= 1);
    const result = peers_max + effects_fixed_count;
    assert(result >= peers_max + 3); // The winning step: hard state, append, sends, leader_changed.
    assert(result >= 10); // The follower's worst step, see `effects_fixed_count`.
    return result;
}

/// `Progress` slots, one per peer: every distinct voter of a joint configuration and every
/// learner, `2 * voters_max + learners_max`.
pub fn progress_capacity(config: *const Config) u32 {
    const result = 2 * config.voters_max + config.learners_max;
    assert(result >= 1);
    return result;
}

/// The first two of the three equal regions of `members`: the current and the base
/// configuration's ids (the third is scratch, see `reconfigure.zig`).
pub fn members_split(members: []NodeId, config: *const Config) [2][]NodeId {
    const size = members_region(config);
    assert(members.len == members_capacity(config));
    assert(size > 0);
    return .{ members[0..size], members[size .. 2 * size] };
}

/// Zeroes the arrays `Node.init` allocated: the log slots, entry bytes, member and vote regions
/// and the effect slots.
pub fn storage_clear(
    entries: []Entry,
    bytes: []u8,
    members: []NodeId,
    votes: []NodeId,
    effects: []Effect,
) void {
    assert(entries.len > 0);
    assert(effects.len > 0);
    @memset(entries, .{ .index = .zero, .term = .zero, .kind = .normal, .data = "" });
    @memset(bytes, 0);
    @memset(members, .none);
    @memset(votes, .none);
    @memset(effects, .{ .leader_changed = .none });
}

/// Round records: `inflight_max` per progress slot (the window is the bound on live rounds).
pub fn rounds_capacity(config: *const Config) usize {
    const result = @as(usize, progress_capacity(config)) * config.inflight_max;
    assert(config.inflight_max > 0);
    assert(result >= progress_capacity(config));
    return result;
}

/// Distinct voters over both sets of a joint configuration, and this node, which need not be one.
pub fn votes_capacity(config: *const Config) u32 {
    const result = 2 * config.voters_max + 1;
    assert(result >= 3);
    return result;
}

/// Ids of one configuration region: `2 * voters_max + learners_max`.
pub fn members_region(config: *const Config) u32 {
    const result = 2 * config.voters_max + config.learners_max;
    assert(result >= 2);
    return result;
}

/// Three regions: the current configuration, the base one and a scratch one (`reconfigure.zig`).
pub fn members_capacity(config: *const Config) u32 {
    const result = 3 * members_region(config);
    assert(result >= 6);
    return result;
}

/// Most bytes `gpa.alloc(T, count)` takes from a `FixedBufferAllocator`: the array plus up to
/// `@alignOf(T) - 1` bytes of padding to reach its alignment.
pub fn alloc_bytes_max(comptime T: type, count: u64) u64 {
    assert(@sizeOf(T) > 0);
    const array_bytes = count * @sizeOf(T);
    const result = array_bytes + @alignOf(T) - 1;
    assert(result >= array_bytes);
    return result;
}

/// An upper bound on everything `Node.init` allocates for `config`, one term per allocation
/// (log slots, entry-byte arena, members, votes, effects, `Progress` slots, round records),
/// each with its alignment padding. Pure; the sum is what a `FixedBufferAllocator` needs.
pub fn init_bytes_max(config: *const Config) u64 {
    assert(config.voters_max >= 1); // Sizes only: the id is not an input, so `.none` is fine.
    assert(config.voters_max <= types.voters_max);
    assert(config.learners_max <= types.learners_max);
    assert(config.inflight_max > 0);
    assert(config.log_entries_max > 0);
    assert(config.reads_max >= 1);
    const result = alloc_bytes_max(Entry, config.log_entries_max) +
        alloc_bytes_max(u8, config.log_bytes_max) +
        alloc_bytes_max(NodeId, members_capacity(config)) +
        alloc_bytes_max(NodeId, votes_capacity(config)) +
        alloc_bytes_max(Effect, effects_capacity(config)) +
        alloc_bytes_max(NodeId, progress_capacity(config)) +
        alloc_bytes_max(Progress, progress_capacity(config)) +
        alloc_bytes_max(leader_module.Round, rounds_capacity(config)) +
        alloc_bytes_max(read_module.Pending, config.reads_max) +
        alloc_bytes_max(Read, 2 * @as(u64, config.reads_max)) +
        2 * alloc_bytes_max(u64, progress_capacity(config));
    assert(result >= config.log_bytes_max);
    assert(result >= @as(u64, config.log_entries_max) * @sizeOf(Entry));
    return result;
}

/// `t + rng.uint_less_than(t)`: exactly one draw, a value in `[t, 2t)`.
pub fn election_timeout_draw(rng: Rng, election_ticks: u32) u32 {
    assert(election_ticks > 0);
    const drawn: u32 = @intCast(rng.uint_less_than(election_ticks));
    assert(drawn < election_ticks);
    return election_ticks + drawn;
}

/// Pure data check of `Restore`; allocates nothing. `RestoreLogFull` is decided at copy time.
pub fn restore_validate(config: *const Config, restore: *const Restore) InitError!void {
    assert(restore.entries.len < std.math.maxInt(u32));
    const configuration = &restore.configuration;
    try configuration.validate();
    if (configuration.voters.len > config.voters_max) return error.ConfVotersTooMany;
    if (configuration.voters_outgoing.len > config.voters_max) return error.ConfVotersTooMany;
    if (configuration.learners.len > config.learners_max) return error.ConfLearnersTooMany;

    const hard_state = &restore.hard_state;
    const base = restore.snapshot;
    if (hard_state.vote != .none and hard_state.term == .zero) return error.RestoreInconsistent;
    if ((base.index == .zero) != (base.term == .zero)) return error.RestoreInconsistent;
    if (base.term.order(hard_state.term) == .gt) return error.RestoreInconsistent;
    if (@backingInt(base.index) > std.math.maxInt(u64) - restore.entries.len) {
        return error.RestoreInconsistent;
    }
    var previous_term: Term = base.term;
    for (restore.entries, 1..) |entry, offset| {
        if (entry.kind == .conf_change) try reconfigure.entry_check(config, entry.data);
        if (@backingInt(entry.index) != @backingInt(base.index) + offset) {
            return error.RestoreInconsistent;
        }
        if (entry.term == .zero) return error.RestoreInconsistent;
        if (entry.term.order(previous_term) == .lt) return error.RestoreInconsistent;
        if (entry.term.order(hard_state.term) == .gt) return error.RestoreInconsistent;
        previous_term = entry.term;
    }
    const last = @backingInt(base.index) + restore.entries.len;
    if (@backingInt(hard_state.commit_index) > last) return error.RestoreInconsistent;
    assert(@backingInt(hard_state.commit_index) <= last);
    assert(previous_term.order(hard_state.term) != .gt);
}

/// The commit index a restored node starts with: the larger of the saved one and the
/// snapshot's (a crash may have lost the install's commit save, ADR-009 "Restart").
pub fn restore_commit(restore: *const Restore) Index {
    const saved = restore.hard_state.commit_index;
    const from_snapshot = restore.snapshot.index;
    const result = if (saved.order(from_snapshot) == .gt) saved else from_snapshot;
    assert(result.order(saved) != .lt);
    assert(result.order(restore.snapshot.index) != .lt);
    return result;
}

/// Copies `source` into `members` (voters, then outgoing voters, then learners) and returns the
/// view over the copy. Precondition: `members` holds `2 * voters_max + learners_max` ids and
/// `source` fits the `Config` caps (checked by `restore_validate`).
pub fn members_copy(members: []NodeId, source: *const Configuration) Configuration {
    const voters_end = source.voters.len;
    const outgoing_end = voters_end + source.voters_outgoing.len;
    const learners_end = outgoing_end + source.learners.len;
    assert(learners_end <= members.len);
    assert(voters_end > 0);

    @memcpy(members[0..voters_end], source.voters);
    @memcpy(members[voters_end..outgoing_end], source.voters_outgoing);
    @memcpy(members[outgoing_end..learners_end], source.learners);
    return .{
        .voters = members[0..voters_end],
        .voters_outgoing = members[voters_end..outgoing_end],
        .learners = members[outgoing_end..learners_end],
    };
}

/// Copies the restored log into the node's (empty) log and entry-byte arena. Returns
/// `error.RestoreLogFull` when `Config` leaves too few slots or bytes for it.
pub fn restore_entries(node: *Node, restore: *const Restore) error{RestoreLogFull}!void {
    assert(node.log.count == 0);
    assert(node.bytes_used == 0);
    assert(node.log.last_index() == restore.snapshot.index);
    for (restore.entries) |entry| {
        log_append(node, entry.term, entry.kind, entry.data) catch |err| switch (err) {
            error.LogFull => return error.RestoreLogFull,
        };
    }
    assert(node.log.count == restore.entries.len);
}

/// Free slots that proposals leave in a log of `config.log_entries_max`: a new leader has to append
/// an entry of its term before it can commit anything, also what fills the log. An eighth, and in a
/// very short log one at least.
pub fn slots_reserved(config: *const Config) u32 {
    const result = @min(config.log_entries_max / 4, @max(1, config.log_entries_max / 8));
    assert(result < config.log_entries_max);
    return result;
}

/// Whether the log runs out of room: a quarter of it or less is free, or an entry of the largest
/// size would not fit. Then a snapshot is due as soon as there is anything to drop
/// (`snapshot.emit_due`). Proposals are refused only later.
pub fn log_is_tight(node: *const Node) bool {
    const config = &node.config;
    assert(node.bytes_used <= node.bytes.len);
    assert(slots_reserved(config) <= config.log_entries_max / 4);
    if (node.log.entries.len - node.log.count <= config.log_entries_max / 4) return true;
    const bytes_free = node.bytes.len - node.bytes_used;
    return bytes_free < config.message_limits.entry_bytes_max or bytes_free < node.bytes.len / 4;
}

/// Appends an entry at `last_index + 1`, copying `data` into the entry-byte arena. Returns
/// `error.LogFull` (node unchanged) when no slot or too few bytes remain.
pub fn log_append(
    node: *Node,
    entry_term: Term,
    kind: EntryKind,
    data: []const u8,
) error{LogFull}!void {
    assert(entry_term != .zero);
    assert(node.bytes_used <= node.bytes.len);

    const used: usize = node.bytes_used;
    if (data.len > node.bytes.len - used) return error.LogFull;
    const stored = node.bytes[used..][0..data.len];
    @memcpy(stored, data);
    try node.log.append(.{
        .index = node.log.last_index().next(),
        .term = entry_term,
        .kind = kind,
        .data = stored,
    });
    node.bytes_used += @intCast(data.len);
    assert(node.bytes_used <= node.bytes.len);
    assert(node.log.entries[node.log.count - 1].data.ptr == stored.ptr);
    if (kind == .conf_change) reconfigure.on_append(node); // Takes effect on append.
}

pub fn check_invariants_indices(node: *const Node) InvariantError!void {
    const last_index = node.log.last_index();
    if (node.commit_index.order(last_index) == .gt) return error.InvariantCommitBeyondLog;
    if (node.applied_index.order(node.commit_index) == .gt) {
        return error.InvariantAppliedBeyondCommit;
    }
    if (node.snapshot_index.order(node.log.base.index) == .lt) {
        return error.InvariantBaseBeyondApplied;
    }
    if (node.snapshot_index.order(node.applied_index) == .gt) {
        return error.InvariantBaseBeyondApplied;
    }
    if (node.term.order(node.log.last_term()) == .lt) {
        return error.InvariantTermBehindLog;
    }
    assert(node.commit_index.order(last_index) != .gt);
    assert(node.applied_index.order(last_index) != .gt);
}

pub fn check_invariants_election(node: *const Node) InvariantError!void {
    if (node.vote != .none and node.term == .zero) return error.InvariantVoteWithoutTerm;
    const leads = node.role == .leader;
    if (leads != (node.leader == node.config.id)) return error.InvariantLeaderRole;
    if (node.role == .pre_candidate and node.leader != .none) return error.InvariantLeaderRole;
    const ticks: u64 = node.config.election_ticks;
    if (node.election_timeout < ticks) return error.InvariantElectionTimeout;
    if (node.election_timeout >= 2 * ticks) return error.InvariantElectionTimeout;
    assert(leads == (node.leader == node.config.id));
    assert(node.election_timeout >= node.config.election_ticks);
}

pub fn check_invariants_bytes(node: *const Node) InvariantError!void {
    if (node.bytes_used > node.bytes.len) return error.InvariantEntryDataMisplaced;
    var offset: usize = 0;
    for (node.log.entries[0..node.log.count]) |entry| {
        if (entry.data.ptr != node.bytes.ptr + offset) {
            return error.InvariantEntryDataMisplaced;
        }
        offset += entry.data.len;
    }
    if (offset != node.bytes_used) return error.InvariantEntryDataMisplaced;
    assert(offset <= node.bytes.len);
    assert(offset == node.bytes_used);
}

const std = @import("std");
const assert = std.debug.assert;
const election = @import("election.zig");
const interfaces = @import("../interfaces.zig");
const leader_module = @import("leader.zig");
const node_module = @import("node.zig");
const read_module = @import("read.zig");
const reconfigure = @import("reconfigure.zig");
const types = @import("../types.zig");

const Config = node_module.Config;
const Configuration = types.Configuration;
const Effect = node_module.Effect;
const Entry = types.Entry;
const EntryKind = types.EntryKind;
const Index = types.Index;
const InitError = node_module.InitError;
const InvariantError = node_module.InvariantError;
const Node = node_module.Node;
const NodeId = types.NodeId;
const Progress = @import("progress.zig").Progress;
const Read = node_module.Read;
const Restore = node_module.Restore;
const Rng = interfaces.Rng;
const Term = types.Term;
