//! synod.raft.leader — the send side of a Raft leader (thesis §3.5, §10.2.1; plan 003 item
//! 2B-i-a), as free functions over a `*Node`: build one `Progress` per other voter on election,
//! send `append_entries` to every peer whose window has room, heartbeat, and time out rounds.
//! `Node` owns the state (`progress`, `progress_len`, `rounds`); this file owns the rules.
//!
//! Round record design: every `append_entries` sent is one round with a unique id (`round`, the
//! id the peer echoes back, ADR-005), recorded as a `Round` (id, `prev`, `last_sent`, send tick)
//! in the sending peer's slot of `Rounds.records`. A slot's live records are exactly the first
//! `Progress.inflight_count` entries of its `inflight_max` records, oldest first, so the window
//! and the records cannot drift apart. A round times out when it has been unanswered for
//! `election_ticks` leader ticks: the oldest live record of the slot decides, and
//! `Progress.on_timeout` then discards the whole window, so the next heartbeat (or proposal)
//! resends from `match + 1` under a fresh round id and a late response to the dead round matches
//! no record.
//!
//! A probe never times out. While it is unanswered, all that goes to the peer asks the same again,
//! at the same `prev` but without entries (`send_contact`), and the answer to any of these rounds
//! is one to the probe, however late it comes. If only the answer to the last of them counted, none
//! ever would where the way there and back, with a batch of entries to store, takes longer than a
//! heartbeat, and the leader would ask for ever.
//!
//! Responses (2B-i-b, `step_response`): an `append_entries_response` at our term from a peer
//! with a slot is matched to a live record of that slot by its echoed round id; anything else
//! (a learner, a stranger, a dead or duplicate round) is dropped without a trace. `accepted` is
//! range-checked against our own record (`prev <= matched <= last_sent`, never the peer's
//! claim), feeds `Progress.on_accepted`, removes the record, advances the commit index when the
//! peer's match grew (`commit.zig`, its `save_hard_state` ahead of the send) and sends the
//! entries not yet sent.
//! `rejected` feeds `Progress.on_rejected`: a live rejection discards the window and resends
//! from the backtracked `next` at once; a stale one removes only its own record.
//!
//! Timing: the election step is leader tick 0; a heartbeat falls on every `heartbeat_ticks`-th
//! leader tick; a proposal sends at once to each peer that can send. Round ids are issued from
//! `Rounds.id_next`, which only grows (a stale id from an earlier leadership never matches).
//!
//! Contact: a peer whose window is full, or that is being sent a snapshot, gets no round, yet it
//! has to hear from its leader or it would call an election, and the leader has to hear from it.
//! So on a heartbeat it gets an empty `append_entries` with a round id that leaves no record
//! (`send_contact`). Its answer is nothing but a sign of life, or one to the probe in flight.
//!
//! Quorum (thesis §6.2): `Rounds.heard` has the leader tick at which each peer last answered at
//! our term, whatever it answered. A leader that has not heard from a quorum for `election_ticks`
//! steps down (`is_cut_off`, asked on every tick), for the others may have elected another one by
//! now. It would otherwise take writes that it can never commit, for as long as the cut lasts, and
//! refuse its pre-vote to a node that could lead.
//!
//! Invariants: `progress_len` is zero unless the node leads and then equals the number of
//! distinct nodes other than the leader (`peers[slot]` names the node of `progress[slot]`): the
//! voters, the outgoing-only voters, then the learners, which replicate but never count toward a
//! quorum. `reconfigure.zig` keeps the slots in step with the configuration.
//! `check_invariants` states them.
//!
//! Allocation: `Storage.init` allocates the worst case once, called from `Node.init`; every
//! other function here takes no allocator. Cost sketch: a send touches one `Progress` (32
//! bytes), one `Round` (32 bytes) and the batch slice view of the log, nothing is copied; a
//! heartbeat round is O(peers), with at most `2 * voters_max` peers and `inflight_max` records.

/// One `append_entries` sent and not yet answered. A peer's response is matched to it by `id`;
/// 2B-i-b checks `prev <= matched <= last_sent` against it, never against the peer's message.
pub const Round = struct {
    id: u64,
    /// The `prev_log_index` of the request.
    prev: Index,
    /// The index of the last entry in the request; equal to `prev` for a heartbeat.
    last_sent: Index,
    /// `Rounds.ticks` when the request was sent.
    sent_tick: u64,

    /// What an unused record holds; never read as live.
    pub const empty: Round = .{ .id = 0, .prev = .zero, .last_sent = .zero, .sent_tick = 0 };
};

/// The leader's round bookkeeping. `records` holds `inflight_max` records per progress slot.
pub const Rounds = struct {
    records: []Round,
    /// Per progress slot, `ticks` when the peer last answered at our term; when it became a peer
    /// if it has not answered yet.
    heard: []u64,
    /// The id of the next round; starts at 1 (0 is never issued) and only grows.
    id_next: u64,
    /// Leader ticks since the election step, which is tick 0.
    ticks: u64,
};

/// The allocations of a leader, made once in `Node.init`.
pub const Storage = struct {
    progress: []Progress,
    /// Slot to peer id: `peers[slot]` is the node `progress[slot]` tracks.
    peers: []NodeId,
    rounds: Rounds,
    /// The ReadIndex side (`read.zig`): pending reads and the per-slot acked rounds.
    reads: read_module.Storage,

    /// Allocates the worst case for `config`: a `Progress` per possible peer and
    /// `inflight_max` rounds each. Precondition: a coherent `config` (`assert_config`).
    pub fn init(gpa: Allocator, config: *const Config) Allocator.Error!Storage {
        const progress_count = node_init.progress_capacity(config);
        const records_count = node_init.rounds_capacity(config);
        assert(progress_count >= 1);
        assert(records_count >= progress_count);

        const progress = try gpa.alloc(Progress, progress_count);
        errdefer gpa.free(progress);

        const peers = try gpa.alloc(NodeId, progress_count);
        errdefer gpa.free(peers);

        const records = try gpa.alloc(Round, records_count);
        errdefer gpa.free(records);

        const heard = try gpa.alloc(u64, progress_count);
        errdefer gpa.free(heard);

        const reads = try read_module.Storage.init(gpa, config);
        errdefer reads.deinit(gpa);

        @memset(progress, Progress.init(.zero, config.inflight_max));
        @memset(peers, .none);
        @memset(records, Round.empty);
        @memset(heard, 0);
        return .{
            .progress = progress,
            .peers = peers,
            .rounds = .{ .records = records, .heard = heard, .id_next = 1, .ticks = 0 },
            .reads = reads,
        };
    }

    /// Frees what `init` allocated, with the same `gpa`.
    pub fn deinit(storage: *const Storage, gpa: Allocator) void {
        assert(storage.progress.len > 0);
        assert(storage.rounds.records.len >= storage.progress.len);
        storage.reads.deinit(gpa);
        gpa.free(storage.rounds.heard);
        gpa.free(storage.rounds.records);
        gpa.free(storage.peers);
        gpa.free(storage.progress);
    }
};

/// A new leader's first act: one probing `Progress` per peer, next to the entry after the
/// pre-election log tail `last_before` (the term's empty entry is its first send). The caller
/// then commits (a lone voter) and calls `send_all`, so no send precedes a `save_hard_state`.
/// Preconditions: the node just became leader and has no progress; the effects so far are at
/// most `save_hard_state` and the empty entry's `append`.
pub fn start(node: *Node, last_before: Index) void {
    assert(node.role == .leader);
    assert(node.progress_len == 0);
    assert(node.effects_len <= 2);
    assert(last_before.order(node.log.last_index()) != .gt);

    const peers = peers_count(node);
    assert(peers <= node.progress.len);
    const fresh = Progress.init(last_before, node.config.inflight_max);
    @memset(node.progress[0..peers], fresh);
    peers_fill(node);
    node.progress_len = peers;
    node.rounds.ticks = 0;
    @memset(node.rounds.heard, 0); // A quorum has just voted for us.
    read_module.leader_start(node);

    // The winning step also needs one slot for `leader_changed` (ADR-007 effect capacity).
    assert(node.effects_len <= 2);
    assert(node.effects_len < node.effects.len);
}

/// Forgets the per-peer state when the node stops leading. Precondition: no longer a leader.
pub fn reset(node: *Node) void {
    assert(node.role != .leader);
    assert(node.progress_len <= node.progress.len);
    read_module.fail_all(node); // Every pending read fails with the leadership (ADR-009).
    node.progress_len = 0;
    assert(node.progress_len == 0);
}

/// Stops leading at the same term: follower of nobody, with a fresh election timer. Pending reads
/// fail with it, and proposals that are not committed may or may not be some day.
pub fn step_down(node: *Node) void {
    assert(node.role == .leader);
    assert(node.effects_len < node.effects.len);
    node.role = .follower;
    node.leader = .none;
    reset(node);
    node.election_reset();
    node.emit(.{ .leader_changed = .none });
    assert(node.role == .follower);
    assert(node.progress_len == 0);
}

/// Whether the peers that answered within the last `election_ticks` leader ticks, plus self, are no
/// quorum. A peer that has just been added counts as if it had answered.
pub fn is_cut_off(node: *const Node) bool {
    assert(node.role == .leader);
    assert(node.progress_len < membership.nodes_max);
    var ids: [membership.nodes_max]NodeId = undefined;
    ids[0] = node.config.id;
    var count: u32 = 1;
    for (node.peers[0..node.progress_len], node.rounds.heard[0..node.progress_len]) |peer, heard| {
        assert(heard <= node.rounds.ticks);
        if (node.rounds.ticks - heard >= node.config.election_ticks) continue;
        ids[count] = peer;
        count += 1;
    }
    return !membership.quorum_reached(&node.configuration, ids[0..count]);
}

/// Sends `append_entries` to every peer whose window has room: the batch from the peer's
/// `next`, at most `entries_max` entries, empty when the peer is caught up (a heartbeat).
/// Preconditions: the node leads; effects so far are in phase order up to `persist`.
pub fn send_all(node: *Node) void {
    assert(node.role == .leader);
    assert(node.progress_len <= node.progress.len);

    for (0..node.progress_len) |slot| send_slot(node, @intCast(slot), node.peers[slot]);
    assert(node.progress_len == peers_count(node));
}

/// Writes the canonical peer order into `peers`: voters, outgoing-only voters, learners.
fn peers_fill(node: *Node) void {
    const sets = &node.configuration;
    var slot: u32 = 0;
    for (sets.voters) |peer| {
        if (peer == node.config.id) continue;
        node.peers[slot] = peer;
        slot += 1;
    }
    for (sets.voters_outgoing) |peer| {
        if (!is_outgoing_peer(node, peer)) continue;
        node.peers[slot] = peer;
        slot += 1;
    }
    for (sets.learners) |peer| {
        if (!is_learner_peer(node, peer)) continue;
        node.peers[slot] = peer;
        slot += 1;
    }
    assert(slot == peers_count(node));
}

/// Handles one `append_entries_response`. Preconditions: the node leads and the response is at
/// our term (the caller applied the term rules). Peer data is only a key: the round id selects
/// our own record, and every range check and index comes from that record.
pub fn step_response(node: *Node, reply: *const AppendResponse) void {
    assert(node.role == .leader);
    assert(reply.header.term == node.term);

    const peer = reply.header.from;
    const slot = slot_of(node, peer) orelse return;
    // A response at our term proves the peer still follows us, whatever its outcome; a round
    // never issued is peer data gone wrong and proves nothing (ReadIndex, `read.zig`).
    if (reply.round >= node.rounds.id_next) return;
    node.rounds.heard[slot] = node.rounds.ticks;
    read_module.ack(node, slot, reply.round);
    const p = &node.progress[slot];
    if (p.state == .snapshot) return; // The one round in flight is an install, not an append.
    const at = live_record(node, slot, reply.round) orelse return;
    const round = node.rounds.records[records_base(node, slot) + at];
    switch (reply.outcome) {
        .accepted => |matched| {
            const m = @backingInt(matched);
            if (m < @backingInt(round.prev)) return;
            if (m > @backingInt(round.last_sent)) return;
            assert(m < std.math.maxInt(u64)); // `last_sent` is a log index, far below the limit.
            remove_record(node, slot, at);
            // A new match may complete a quorum: persist the commit before the next send.
            // The commit may append `leave_joint`, which swap-removes slots: `p` is dead after
            // `advance_leader`, so it is never touched again; the slot is looked up afresh.
            if (p.on_accepted(matched)) commit_module.advance_leader(node);
            send_if_behind(node, peer); // Also skips a peer the leave removed.
            if (slot_of(node, peer)) |now| {
                assert(node.progress[now].inflight_count <= node.progress[now].inflight_max);
            }
            assert(node.effects_len <= effects_response_max);
            return;
        },
        .rejected => |conflict| if (p.on_rejected(resume_at(node, conflict), round.prev)) {
            send_slot(node, slot, peer); // The window is gone, so every record is dead.
        } else {
            remove_record(node, slot, at);
            p.on_stale_rejection();
        },
    }
    // Only the rejected branch gets here, and it removes no slot: `p` is still live.
    assert(p.inflight_count <= p.inflight_max);
    assert(node.effects_len <= effects_response_max);
}

/// Most effects a response step holds when it returns to its caller: `save_hard_state` (the
/// commit moved), `append` (`leave_joint`), one send (`append_entries` or `send_snapshot`), and
/// one slack for a second `save_hard_state` should the leave commit within the same step.
const effects_response_max: u32 = 4;

/// Handles one `install_snapshot_response`. Preconditions: the node leads and the response is at
/// our term. Only the ack of a snapshot of ours counts, the one in flight or an older one that is
/// news (`Progress.on_snapshot_acked`); it resumes the peer at `match + 1`.
pub fn step_snapshot_response(node: *Node, reply: *const SnapshotResponse) void {
    assert(node.role == .leader);
    assert(reply.header.term == node.term);

    const peer = reply.header.from;
    const slot = slot_of(node, peer) orelse return;
    node.rounds.heard[slot] = node.rounds.ticks;
    const p = &node.progress[slot];
    if (!p.on_snapshot_acked(reply.match_index)) return;

    node.rounds.records[records_base(node, slot)] = Round.empty; // The install's record.
    commit_module.advance_leader(node); // A new match may complete a quorum.
    send_if_behind(node, peer);
    // The ack resumed the peer at `match + 1`. It is back in `.snapshot` only when the log was
    // compacted past that point meanwhile: then a newer snapshot (above `match`) is in flight.
    if (slot_of(node, peer)) |now| {
        const q = &node.progress[now];
        if (q.state == .snapshot) assert(@backingInt(q.next) > @backingInt(q.match) + 1);
    }
    assert(node.effects_len <= effects_response_max);
}

/// Sends `peer` the entries it lacks, if it still has a slot (a commit may have removed it).
fn send_if_behind(node: *Node, peer: NodeId) void {
    assert(peer != node.config.id);
    assert(node.role == .leader);
    const slot = slot_of(node, peer) orelse return;
    if (node.progress[slot].next.order(node.log.last_index()) != .gt) send_slot(node, slot, peer);
}

/// The progress slot of `peer`, or null for a stranger.
pub fn slot_of(node: *const Node, peer: NodeId) ?u32 {
    assert(peer != node.config.id);
    assert(node.progress_len <= node.progress.len);

    for (node.peers[0..node.progress_len], 0..) |held, slot| {
        if (held == peer) return @intCast(slot);
    }
    return null;
}

/// `conflict` as the place to go on from. If this log has the very entry that the peer names, the
/// two are the same up to there, and what comes after it is wanted next.
fn resume_at(node: *const Node, conflict: Conflict) Conflict {
    if (conflict.index.order(node.log.last_index()) != .lt) return conflict;
    const term = node.log.term_at(conflict.index) catch |err| switch (err) {
        error.LogCompacted => return conflict,
    };
    if (conflict.index == .zero or term != conflict.term) return conflict;
    return .{ .index = conflict.index.next(), .term = term };
}

/// The position among `slot`'s live records (oldest first) of the one with id `round`. For a peer
/// that is probed this is the probe also if the round came later, because it asked the same.
/// Precondition: `round` was issued.
fn live_record(node: *const Node, slot: u32, round: u64) ?u32 {
    assert(round < node.rounds.id_next);
    assert(slot < node.progress_len);
    const live = node.progress[slot].inflight_count;
    assert(live <= node.config.inflight_max);

    const base = records_base(node, slot);
    if (node.progress[slot].state == .probe) {
        return if (live == 1 and round >= node.rounds.records[base].id) 0 else null;
    }
    for (node.rounds.records[base..][0..live], 0..) |record, at| {
        if (record.id == round) return @intCast(at);
    }
    return null;
}

/// Removes live record `at` of `slot` by shifting the later ones down, keeping the order. The
/// caller then lowers `inflight_count` (`on_accepted`, `on_stale_rejection`).
fn remove_record(node: *Node, slot: u32, at: u32) void {
    const live = node.progress[slot].inflight_count;
    assert(at < live);
    assert(live <= node.config.inflight_max);

    const records = node.rounds.records[records_base(node, slot)..][0..live];
    @memmove(records[at .. live - 1], records[at + 1 .. live]);
    records[live - 1] = Round.empty;
}

/// One leader tick: time out the rounds that have been unanswered for `election_ticks`, then
/// heartbeat on every `heartbeat_ticks`-th tick. Preconditions: the node leads, `effects_len`
/// is zero.
pub fn tick(node: *Node) void {
    assert(node.role == .leader);
    assert(node.effects_len <= 2); // A due `leave_joint` and its commit.

    node.rounds.ticks += 1;
    for (0..node.progress_len) |slot| round_expire(node, @intCast(slot));
    if (@mod(node.rounds.ticks, node.config.heartbeat_ticks) == 0) heartbeat(node);
    assert(node.effects_len <= node.progress_len + 2);
}

/// One message to every peer: a round if its window has room, else mere contact, unless a snapshot
/// has just gone out to it again (`round_expire`).
fn heartbeat(node: *Node) void {
    assert(node.progress_len == peers_count(node));
    read_module.on_sweep(node); // The answers confirm every read that waits.
    for (0..node.progress_len) |at| {
        const slot: u32 = @intCast(at);
        const p = &node.progress[slot];
        // If the log does not go back to where the peer is probed any more, it needs a snapshot.
        const probed = probed_at(node, slot);
        if (probed != null and probed.?.order(node.log.base.index) == .lt) p.on_timeout();
        if (p.can_send()) {
            send_slot(node, slot, peer_of(node, slot));
        } else if (node.rounds.records[records_base(node, slot)].sent_tick != node.rounds.ticks) {
            send_contact(node, slot);
        }
    }
}

/// The `prev` of the probe that `slot` has not answered yet, or null if there is none.
fn probed_at(node: *const Node, slot: u32) ?Index {
    const p = &node.progress[slot];
    if (p.state != .probe or p.inflight_count == 0) return null;
    assert(p.inflight_count == 1);
    return node.rounds.records[records_base(node, slot)].prev;
}

/// Returns the first violated leader invariant: progress held off the leader or not one slot
/// per peer (`InvariantLeaderRole`), a `Progress` out of order or over its window, a round
/// record never issued or sent in the future (`InvariantInflightOverflow`: a record the window
/// cannot account for), or a record whose `prev..last_sent` is not inside the leader's log
/// (`InvariantProgressOrder`).
pub fn check_invariants(node: *const Node) InvariantError!void {
    assert(node.progress_len <= node.progress.len);
    assert(node.rounds.records.len >= node.progress.len);

    if (node.role != .leader) {
        if (node.progress_len != 0) return error.InvariantLeaderRole;
        return;
    }
    if (node.progress_len != peers_count(node)) return error.InvariantLeaderRole;
    for (node.peers[0..node.progress_len]) |peer| {
        if (peer == .none or slot_of(node, peer) == null) return error.InvariantLeaderRole;
    }
    if (node.rounds.id_next == 0) return error.InvariantInflightOverflow;
    for (node.progress[0..node.progress_len], 0..) |*p, slot| {
        try p.check_invariants();
        if (p.inflight_max != node.config.inflight_max) return error.InvariantInflightOverflow;
        try check_invariants_rounds(node, @intCast(slot));
    }
}

fn check_invariants_rounds(node: *const Node, slot: u32) InvariantError!void {
    const live = node.progress[slot].inflight_count;
    assert(live <= node.config.inflight_max); // `Progress.check_invariants` passed.
    assert(slot < node.progress_len);

    const base = records_base(node, slot);
    for (node.rounds.records[base..][0..live]) |round| {
        if (round.id >= node.rounds.id_next) return error.InvariantInflightOverflow;
        if (round.sent_tick > node.rounds.ticks) return error.InvariantInflightOverflow;
        if (@backingInt(round.prev) > @backingInt(round.last_sent)) {
            return error.InvariantProgressOrder;
        }
        if (round.last_sent.order(node.log.last_index()) == .gt) {
            return error.InvariantProgressOrder;
        }
    }
}

/// Sends the next batch to `peer`, whose progress is `slot`, if its window has room, and
/// records the round.
fn send_slot(node: *Node, slot: u32, peer: NodeId) void {
    assert(slot < node.progress_len);
    assert(peer != node.config.id);
    const p = &node.progress[slot];
    if (!p.can_send()) return;

    const last = @backingInt(node.log.last_index());
    var first = @backingInt(p.next) - 1; // `next >= 1` is a `Progress` invariant.
    assert(first <= last); // The leader's log is the longest a peer can match.
    // A peer behind the compacted prefix needs an InstallSnapshot (plan 005 item 5); the log
    // keeps `snapshot_trailing` entries for slight lag. A pipelining peer waits for its window
    // to time out; an idle one falls back to probing, which may land inside the log.
    if (first < @backingInt(node.log.base.index) and p.state == .replicate) {
        if (p.inflight_count > 0) return;
        p.on_timeout();
        first = @backingInt(p.next) - 1;
    }
    if (first < @backingInt(node.log.base.index)) return snapshot_module.send(node, slot, peer);
    const stop = @min(last, first + node.config.message_limits.entries_max);
    const prev_term = node.log.term_at(@fromBackingInt(@intCast(first))) catch |err| switch (err) {
        // `first >= log.base.index` was just checked.
        error.LogCompacted => unreachable,
    };
    const round = node.rounds.id_next;
    assert(round < std.math.maxInt(u64));

    node.rounds.id_next = round + 1;
    node.rounds.records[records_base(node, slot) + p.inflight_count] = .{
        .id = round,
        .prev = @fromBackingInt(@intCast(first)),
        .last_sent = @fromBackingInt(@intCast(stop)),
        .sent_tick = node.rounds.ticks,
    };
    node.emit(.{ .send = .{ .append_entries = .{
        .header = node.header_to(peer),
        .prev_log_index = @fromBackingInt(@intCast(first)),
        .prev_log_term = prev_term,
        .leader_commit = node.commit_index,
        .round = round,
        .entries = node.log.range(@fromBackingInt(first), @fromBackingInt(stop)),
    } } });
    p.on_send(@fromBackingInt(@intCast(stop)));
}

/// Mere contact to every peer, whatever its window (`read.zig`).
pub fn contact_all(node: *Node) void {
    assert(node.role == .leader);
    assert(node.progress_len == peers_count(node));
    for (0..node.progress_len) |slot| send_contact(node, @intCast(slot));
}

/// Sends the peer of `slot` an empty `append_entries` whose round has no record. It repeats the
/// probe in flight if there is one. Else it claims no more than the peer is known to hold. In both
/// cases it is the entry at our log base if the other one is not in our log any more.
fn send_contact(node: *Node, slot: u32) void {
    assert(slot < node.progress_len);
    const base = node.log.base;
    const claim = probed_at(node, slot) orelse node.progress[slot].match;
    const prev = if (claim.order(base.index) == .gt) claim else base.index;
    const prev_term = node.log.term_at(prev) catch |err| switch (err) {
        error.LogCompacted => unreachable, // `prev >= base.index`.
    };
    const round = node.rounds.id_next;
    assert(round < std.math.maxInt(u64));
    node.rounds.id_next = round + 1;
    node.emit(.{ .send = .{ .append_entries = .{
        .header = node.header_to(peer_of(node, slot)),
        .prev_log_index = prev,
        .prev_log_term = prev_term,
        .leader_commit = node.commit_index,
        .round = round,
        .entries = &.{},
    } } });
}

/// Times out `slot`'s window when its oldest live round is `election_ticks` old. A probe stays.
fn round_expire(node: *Node, slot: u32) void {
    assert(slot < node.progress_len);
    const p = &node.progress[slot];
    if (p.inflight_count == 0 or p.state == .probe) return;

    const oldest = node.rounds.records[records_base(node, slot)];
    assert(oldest.sent_tick <= node.rounds.ticks);
    if (node.rounds.ticks - oldest.sent_tick < node.config.election_ticks) return;

    const was_snapshot = p.state == .snapshot;
    p.on_timeout();
    assert(p.inflight_count == 0); // No live record is left: the window and records are one.
    // An unanswered install is resent at once, not on the next heartbeat.
    if (was_snapshot) send_slot(node, slot, peer_of(node, slot));
}

/// The peer of progress `slot`. Precondition: `slot < progress_len`.
fn peer_of(node: *const Node, slot: u32) NodeId {
    assert(slot < node.progress_len);
    assert(node.peers[slot] != .none);
    return node.peers[slot];
}

/// The index in `Rounds.records` of `slot`'s first record.
pub fn records_base(node: *const Node, slot: u32) usize {
    assert(slot < node.progress.len);
    const base = @as(usize, slot) * node.config.inflight_max;
    assert(base + node.config.inflight_max <= node.rounds.records.len);
    return base;
}

/// How many distinct nodes other than this one the configuration has, learners included.
pub fn peers_count(node: *const Node) u32 {
    const sets = &node.configuration;
    var count: u32 = 0;
    for (sets.voters) |peer| count += @intFromBool(peer != node.config.id);
    for (sets.voters_outgoing) |peer| count += @intFromBool(is_outgoing_peer(node, peer));
    for (sets.learners) |peer| count += @intFromBool(is_learner_peer(node, peer));
    assert(count <= sets.voters.len + sets.voters_outgoing.len + sets.learners.len);
    assert(count <= node.progress.len);
    return count;
}

/// Whether a learner is a peer not already counted as a voter.
fn is_learner_peer(node: *const Node, peer: NodeId) bool {
    assert(peer != .none);
    if (peer == node.config.id) return false;
    const sets = &node.configuration;
    return !election.contains(sets.voters, peer) and !election.contains(sets.voters_outgoing, peer);
}

/// Whether an outgoing-set voter is a peer not already counted in the incoming set.
fn is_outgoing_peer(node: *const Node, peer: NodeId) bool {
    assert(peer != .none);
    if (peer == node.config.id) return false;
    const incoming = election.contains(node.configuration.voters, peer);
    assert(node.progress.len > 0); // Every leader has slots; a counted peer lives in one.
    return !incoming;
}

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commit_module = @import("commit.zig");
const election = @import("election.zig");
const membership = @import("membership.zig");
const node_init = @import("node_init.zig");
const node_module = @import("node.zig");
const progress_module = @import("progress.zig");
const read_module = @import("read.zig");
const snapshot_module = @import("snapshot.zig");
const types = @import("../types.zig");

const AppendResponse = types.AppendResponse;
const Config = node_module.Config;
const Conflict = types.Conflict;
const Index = types.Index;
const InvariantError = node_module.InvariantError;
const Node = node_module.Node;
const NodeId = types.NodeId;
const SnapshotResponse = types.SnapshotResponse;
const Progress = progress_module.Progress;
