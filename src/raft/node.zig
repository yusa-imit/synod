//! synod.raft.node — the pure Raft `Node` of ADR-007: `Config`, `Restore`, `Input`, `Effect`,
//! `Effects`, `Role`, `Status`, the error sets, and `Node` (`init`, `deinit`, `step`, `status`,
//! `entries`, `check_invariants`).
//!
//! Scope (plan 003 items 2A-i to 2A-iii, 2B-i to 2B-iii): skeleton, election, PreVote, the leader
//! send and response sides, follower log matching, commit and apply. A node restores from
//! `Restore`, validates and routes every received message, applies the term rules (a higher term
//! makes a follower and persists once; a stale term is dropped), counts ticks,
//! and rejects proposals unless it leads. An election timeout first runs a PreVote round (§9.6): a
//! pre-candidate keeps its term and vote, sends `pre_vote` at `term + 1` and campaigns on a quorum
//! of grants; a voter grants without adopting a term, persisting or resetting its timer. A lone
//! voter and an expired candidate campaign directly. `request_vote` is granted once per term to an
//! up-to-date candidate; granted responses are counted against a joint-shaped quorum, and a winner
//! appends the empty entry of its term (§5.4.2), builds one `Progress` per other voter and sends
//! each an `append_entries`. A leader then sends on `propose` and on heartbeat ticks
//! (`leader.zig`); a round unanswered for `election_ticks` ticks times out. A leader consumes
//! `append_entries_response` in `leader.zig` (2B-i-b); a follower consumes `append_entries` in
//! `follower.zig` (2B-ii: leader claim, consistency check, truncate and append). The commit index
//! moves in `commit.zig` (2B-iii): a leader commits the highest current-term index a quorum of
//! every voter set matches, a follower takes `min(leader_commit, last new entry)`, each advance is
//! a `save_hard_state` ahead of the sends; `step` ends by emitting one `apply` for `(applied_index,
//! commit_index]` before any `leader_changed`, so a restored node replays its committed prefix on
//! its first step. The pure decisions live in `election.zig`. After `apply_ready`, `step` ends
//! with `snapshot.emit_due`; `Input.snapshot_saved` compacts the log (`snapshot.zig`, plan 005
//! item 3). The declarations a driver sees live in `contract.zig` and are re-exported here.
//!
//! Invariants: `check_invariants` states them: commit within the log, applied within commit,
//! the term at least the last entry's term, no vote in term zero, `role == .leader` exactly
//! when `leader == config.id`, the election timeout in `[t, 2t)`, entry bytes packed in index
//! order, and a leader's `Progress` and round records (`leader.zig`). A
//! `StepError` returns before any mutation and with no `Effects`.
//!
//! Allocation: `init` allocates everything the node will ever use from `gpa` (log slots, the
//! `log_bytes_max` entry-byte arena, the member list, the `2 * voters_max` vote tally,
//! `peers_max + 9` effect slots, and the leader's `2 * voters_max` `Progress` slots with
//! `inflight_max` round records each). `step` and every other method take no allocator and never
//! allocate (Tiger Style §1.9). `deinit` takes the same `gpa`; the node never stores it.
//!
//! Ownership: `init` copies all of `Restore` (hard state, entry bytes, configuration); the node
//! owns those copies. `Input.message` and `Input.propose` bytes are borrowed until `step`
//! returns and are copied if kept. The `Effects` view returned by `step`, every slice it
//! reaches, and `entries()` borrow node memory until the next `step()` or `deinit()`. A `Node`
//! is initialized in place and must not move afterwards: its configuration slices point into
//! node-owned heap memory, and its log entries point into the entry-byte arena.
//!
//! Cost sketch: no I/O, no syscalls. `step` touches the term, vote and role words plus at most
//! the member list (at most `2 * voters_max + learners_max` ids) to find the sender, and the
//! vote tally (at most `2 * voters_max` ids) when counting a grant; a leader's send touches one
//! `Progress` and one `Round` per peer (32 bytes each). Effects are written into one
//! preallocated array, so the working set stays within a few cache lines.

pub const Config = contract.Config;
pub const Restore = contract.Restore;
pub const Input = contract.Input;
pub const Read = contract.Read;
pub const SnapshotDue = contract.SnapshotDue;
pub const SnapshotSend = contract.SnapshotSend;
pub const Effect = contract.Effect;
pub const Effects = contract.Effects;
pub const Role = contract.Role;
pub const Status = contract.Status;
pub const Peer = contract.Peer;
pub const peers_max = contract.peers_max;
pub const InitError = contract.InitError;
pub const ReceiveError = contract.ReceiveError;
pub const ProposeError = contract.ProposeError;
pub const ConfChangeError = contract.ConfChangeError;
pub const ReadIndexError = contract.ReadIndexError;
pub const StepError = contract.StepError;
pub const InvariantError = contract.InvariantError;

pub const Node = struct {
    config: Config,
    role: Role,
    term: Term,
    vote: NodeId,
    leader: NodeId,
    commit_index: Index,
    applied_index: Index,
    /// The last snapshot the driver confirmed (`Input.snapshot_saved`); zero when none.
    /// `log.base.index <= snapshot_index <= applied_index`.
    snapshot_index: Index,
    /// The index of the `snapshot_due` emitted and not yet confirmed; zero when none pending.
    snapshot_pending: Index,
    log: log_module.Log,
    /// Ticks without hearing from a leader before an election; drawn from `[t, 2t)`.
    election_timeout: u32,
    /// Ticks since the election timer was last reset. Saturates; never wraps.
    election_elapsed: u32,
    rng: Rng,
    /// The node's copy of the cluster membership; its slices point into `members`.
    configuration: Configuration,
    /// The index of the entry that set `configuration`; the log base when it is the base one.
    configuration_index: Index,
    /// The configuration as of `log.base.index` (`reconfigure.zig`); points into `members`.
    base_configuration: Configuration,
    /// The hard state most recently emitted (or restored): a repeat is not emitted again.
    hard_state_saved: HardState,
    /// Entry-byte arena, `config.log_bytes_max` long; entry data is packed in index order.
    bytes: []u8,
    /// Bytes of `bytes` in use by live entries.
    bytes_used: u32,
    /// Backing store of the current, base and scratch configurations, one region each.
    members: []NodeId,
    /// Voters (self included) that granted this node's vote in the current campaign; only
    /// `votes[0..votes_len]` is live and it holds no duplicate. `2 * voters_max + 1` long.
    votes: []NodeId,
    votes_len: u32,
    /// Effect slots, `peers_max + 9` long; `effects[0..effects_len]` is the last step's output.
    effects: []Effect,
    effects_len: u32,
    /// Leader only: one `Progress` per other voter in `progress[0..progress_len]` (`leader.zig`).
    progress: []Progress,
    progress_len: u32,
    /// Leader only: `peers[slot]` is the node `progress[slot]` tracks (`leader.zig`).
    peers: []NodeId,
    /// Leader only: the records of the rounds in flight, and the round and tick counters.
    rounds: leader_module.Rounds,
    /// Leader only: the pending ReadIndex reads and their buffers (`read.zig`).
    reads: read_module.Storage,

    /// Initializes `node` in place from `config`, `restore` and the injected `rng`, copying all
    /// of `restore`. The node starts a follower with `commit_index = max(hard_state.commit,
    /// snapshot.index)` and `applied_index == snapshot_index == snapshot.index` (zero without a
    /// snapshot), its log based at `restore.snapshot`.
    /// Preconditions (asserted): a coherent `config` (see `Config`). `restore` is data:
    /// `Conf*`, `RestoreInconsistent` and `RestoreLogFull` are returned, and a failure leaves
    /// nothing allocated. The election timeout is drawn once from `rng`.
    pub fn init(
        node: *Node,
        gpa: Allocator,
        config: Config,
        restore: *const Restore,
        rng: Rng,
    ) InitError!void {
        node_init.assert_config(&config);
        try node_init.restore_validate(&config, restore);

        var log: log_module.Log = undefined;
        try log.init(gpa, .{ .entries_max = config.log_entries_max });
        errdefer log.deinit(gpa);

        const bytes = try gpa.alloc(u8, config.log_bytes_max);
        errdefer gpa.free(bytes);

        const members = try gpa.alloc(NodeId, node_init.members_capacity(&config));
        errdefer gpa.free(members);

        const votes = try gpa.alloc(NodeId, node_init.votes_capacity(&config));
        errdefer gpa.free(votes);

        const effects = try gpa.alloc(Effect, node_init.effects_capacity(&config));
        errdefer gpa.free(effects);

        const leader_storage = try leader_module.Storage.init(gpa, &config);
        errdefer leader_storage.deinit(gpa);

        node_init.storage_clear(log.entries, bytes, members, votes, effects);
        const region = node_init.members_split(members, &config);
        node.* = .{
            .config = config,
            .role = .follower,
            .term = restore.hard_state.term,
            .vote = restore.hard_state.vote,
            .leader = .none,
            .commit_index = node_init.restore_commit(restore),
            .applied_index = restore.snapshot.index,
            .snapshot_index = restore.snapshot.index,
            .snapshot_pending = .zero,
            .log = log,
            .election_timeout = node_init.election_timeout_draw(rng, config.election_ticks),
            .election_elapsed = 0,
            .rng = rng,
            .configuration = node_init.members_copy(region[0], &restore.configuration),
            .configuration_index = restore.snapshot.index,
            .base_configuration = node_init.members_copy(region[1], &restore.configuration),
            .hard_state_saved = restore.hard_state,
            .bytes = bytes,
            .bytes_used = 0,
            .members = members,
            .votes = votes,
            .votes_len = 0,
            .effects = effects,
            .effects_len = 0,
            .progress = leader_storage.progress,
            .progress_len = 0,
            .peers = leader_storage.peers,
            .rounds = leader_storage.rounds,
            .reads = leader_storage.reads,
        };
        node.log.reset(restore.snapshot);
        try node_init.restore_entries(node, restore);

        assert(node.role == .follower);
        assert(node.applied_index == restore.snapshot.index);
        assert(node.commit_index.order(node.applied_index) != .lt);
        assert(node.log.count == restore.entries.len);
    }

    /// An upper bound, in bytes, on everything `init` allocates for `config`, alignment slack
    /// included: a `FixedBufferAllocator` of this size satisfies `init` (ADR-008).
    pub fn init_bytes_max(config: *const Config) u64 {
        const bytes = node_init.init_bytes_max(config);
        assert(bytes >= config.log_bytes_max);
        assert(bytes > 0);
        return bytes;
    }

    /// Frees what `init` allocated, with the same `gpa`. Precondition: initialized, not yet
    /// deinitialized. Every borrowed `Effects` view and `entries()` slice dies here.
    pub fn deinit(node: *Node, gpa: Allocator) void {
        assert(node.effects.len > 0);
        assert(node.members.len > 0);

        node.reads.deinit(gpa);
        gpa.free(node.rounds.heard);
        gpa.free(node.rounds.records);
        gpa.free(node.peers);
        gpa.free(node.progress);
        gpa.free(node.effects);
        gpa.free(node.votes);
        gpa.free(node.members);
        gpa.free(node.bytes);
        node.log.deinit(gpa);

        node.reads = read_module.Storage.empty;
        node.progress = &.{};
        node.peers = &.{};
        node.rounds.records = &.{};
        node.rounds.heard = &.{};
        node.effects = &.{};
        node.votes = &.{};
        node.members = &.{};
        node.bytes = &.{};
        assert(node.log.entries.len == 0);
    }

    /// Feeds one input. `.message` is validated against `config.message_limits`, then its
    /// destination against `config.id`, before any mutation. A `StepError` leaves the node
    /// unchanged and returns no effects; a tick never fails. The returned view is borrowed
    /// until the next `step()`/`deinit()`; its `phase()` never decreases.
    pub fn step(node: *Node, input: Input) StepError!Effects {
        assert(node.effects_len <= node.effects.len);
        assert(node.log.count <= node.log.entries.len);

        switch (input) {
            .message => |message| {
                try node.step_message(message);
                read_module.ask_if_due(node);
            },
            .tick => node.step_tick(),
            .resign => {
                node.effects_len = 0;
                if (node.role == .leader) leader_module.step_down(node);
            },
            .hand_over => {
                node.effects_len = 0;
                transfer_module.hand_over(node);
            },
            .propose => |data| try node.step_propose(data),
            .conf_change => |target| try reconfigure.step_conf_change(node, target),
            .read_index => |ctx| {
                try read_module.register(node, ctx);
                read_module.ask_if_due(node);
            },
            .snapshot_saved => |index| {
                try snapshot_module.saved(node, index);
                // ADR-009: the driver asserts a save's Effects empty. A due owed now (applied
                // moved past the saved index) is emitted by the next step instead.
                assert(node.effects_len == 0);
                return .{ .items = node.effects[0..0] };
            },
            .snapshot_abandoned => |index| {
                try snapshot_module.abandoned(node, index);
                assert(node.effects_len == 0);
                return .{ .items = node.effects[0..0] };
            },
        }
        commit_module.apply_ready(node); // After every send, before any `leader_changed`.
        reconfigure.step_end(node); // A removed leader steps down once the change committed.
        read_module.emit(node); // After apply, so `applied >= index` holds at the driver.
        snapshot_module.emit_due(node); // Last: the snapshot phase follows notify.

        assert(node.effects_len <= node.effects.len);
        return .{ .items = node.effects[0..node.effects_len] };
    }

    pub fn status(node: *const Node) Status {
        assert(node.log.count <= node.log.entries.len);
        assert(node.config.id != .none);
        return .{
            .role = node.role,
            .term = node.term,
            .vote = node.vote,
            .leader = node.leader,
            .commit_index = node.commit_index,
            .applied_index = node.applied_index,
            .last_index = node.log.last_index(),
            .snapshot_index = node.snapshot_index,
            .configuration_index = node.configuration_index,
            .reads_pending = node.reads.len,
        };
    }

    /// The nodes that a leader has replication state for, in no order; none on any other node.
    /// `peers_max` of `out` are enough.
    pub fn peers_progress(node: *const Node, out: *[peers_max]Peer) []Peer {
        for (0..node.progress_len, out[0..node.progress_len]) |slot, *peer| peer.* = .{
            .id = node.peers[slot],
            .matched = node.progress[slot].match,
            .silent_ticks = node.rounds.ticks - node.rounds.heard[slot],
        };
        assert(node.role == .leader or node.progress_len == 0);
        return out[0..node.progress_len];
    }

    /// The snapshot that the node waits for, or null: the last `snapshot_due`, until it is saved,
    /// abandoned, or a leader's snapshot has taken its place. Borrowed until the next `step()`.
    pub fn snapshot_awaited(node: *Node) ?SnapshotDue {
        return snapshot_module.awaited(node);
    }

    /// Whether the log has little room left, so that a snapshot is due however few entries it
    /// covers.
    pub fn log_is_tight(node: *const Node) bool {
        return node_init.log_is_tight(node);
    }

    /// The configuration in force (it takes effect on append); borrowed until the next step.
    pub fn configuration_current(node: *const Node) Configuration {
        assert(node.configuration.voters.len > 0);
        return node.configuration;
    }

    /// The voters that do not depend on a change that is under way (`reconfigure.voters_settled`).
    pub fn voters_settled(node: *Node, buffer: *[types.voters_max]NodeId) []const NodeId {
        return reconfigure.voters_settled(node, buffer);
    }

    /// Borrowed until the next `step()`.
    pub fn entries(node: *const Node) []const Entry {
        assert(node.log.count <= node.log.entries.len);
        assert(node.bytes_used <= node.bytes.len);
        return node.log.entries[0..node.log.count];
    }

    /// Defense-in-depth for the simulator: returns the first violated invariant of a corrupted
    /// node. A node built by `init` and driven by `step` never fails it. A leader's per-peer
    /// `Progress` and round records are checked too (`leader.zig`).
    pub fn check_invariants(node: *const Node) InvariantError!void {
        assert(node.log.count <= node.log.entries.len);
        assert(node.effects_len <= node.effects.len);

        try node.log.validate();
        try node_init.check_invariants_indices(node);
        try node_init.check_invariants_election(node);
        try node_init.check_invariants_bytes(node);
        try leader_module.check_invariants(node);
        try reconfigure.check_invariants(node);
        try read_module.check_invariants(node);
    }

    fn step_message(node: *Node, message: *const Message) StepError!void {
        try message.validate(node.config.message_limits);
        const head = message.header();
        if (head.to != node.config.id) return error.StepMisrouted;
        assert(head.from != node.config.id); // `validate` rejected `from == to`.
        assert(head.term != .zero);

        if (message.* == .append_entries) {
            try reconfigure.receive_check(&node.config, message.append_entries.entries);
        }
        node.effects_len = 0;
        switch (message.*) {
            .request_vote => |*request| node.step_request_vote(request),
            .request_vote_response => |*reply| node.step_vote_response(reply),
            // PreVote (thesis §9.6) never adopts a term on the strength of a would-be term.
            .pre_vote => |*request| node.step_pre_vote(request),
            .pre_vote_response => |*reply| node.step_pre_vote_response(reply),
            // The term rules, the leader claim and the log matching (`follower.zig`).
            .append_entries => |*request| follower_module.step_append(node, request),
            .append_entries_response => |*reply| {
                node.step_term_only(head); // A higher term deposes the leader first.
                if (node.role == .leader and head.term == node.term) {
                    leader_module.step_response(node, reply);
                }
            },
            // InstallSnapshot (`snapshot.zig`, plan 005 item 5).
            .install_snapshot => |*request| try snapshot_module.step_install(node, request),
            .install_snapshot_response => |*reply| {
                node.step_term_only(head);
                if (node.role == .leader and head.term == node.term) {
                    leader_module.step_snapshot_response(node, reply);
                }
            },
            .timeout_now => |*request| {
                node.step_term_only(head);
                if (head.term == node.term) transfer_module.step_timeout_now(node, request);
            },
        }
        assert(node.effects_len <= node.effects.len);
    }

    /// The term rules alone: a stale or current-term message is dropped here, a higher term is
    /// adopted.
    fn step_term_only(node: *Node, head: *const Header) void {
        assert(head.from != node.config.id);
        assert(node.effects_len == 0);
        switch (head.term.order(node.term)) {
            .lt, .eq => {},
            .gt => node.become_follower(head.term),
        }
        assert(node.effects_len <= node.effects.len);
    }

    /// Thesis §3.4 / §5.4.1. A stale term is refused at our term. Otherwise a higher term is
    /// adopted without emitting, the grant is decided, and the term and vote leave in one
    /// `save_hard_state` ahead of the reply. Our configuration has no say in it (§4.1): it may be
    /// older than the one that makes the candidate and this node voters, and only the candidate's
    /// decides whose grants count.
    fn step_request_vote(node: *Node, request: *const VoteRequest) void {
        const head = &request.header;
        assert(head.from != node.config.id);
        assert(node.effects_len == 0);
        if (head.term.order(node.term) == .lt) return node.send_vote_response(head.from, false);

        const bumped = head.term.order(node.term) == .gt;
        const leader_before = if (bumped) node.term_adopt(head.term) else NodeId.none;
        const last = node.log.last_index();
        const free = node.vote == .none or node.vote == head.from;
        const grant = free and election.log_up_to_date(
            last,
            node.log.last_term(),
            request.last_log_index,
            request.last_log_term,
        );
        if (grant) node.vote = head.from;
        if (grant and !bumped) node.election_reset(); // A bump already restarted the timer.
        node.emit_hard_state();
        node.send_vote_response(head.from, grant);
        if (leader_before != .none) node.emit(.{ .leader_changed = .none });

        assert(node.term.order(head.term) != .lt);
        assert(node.role != .leader or head.term == node.term);
    }

    /// Thesis §3.4. A higher term steps down; a stale one is dropped; a current-term grant to a
    /// candidate is tallied if it is of a voter.
    fn step_vote_response(node: *Node, reply: *const VoteResponse) void {
        const head = &reply.header;
        assert(head.from != node.config.id);
        assert(node.effects_len == 0);

        switch (head.term.order(node.term)) {
            .lt => {},
            .gt => node.become_follower(head.term),
            .eq => if (node.role == .candidate and reply.granted) node.tally_grant(head.from),
        }
        assert(node.effects_len <= node.effects.len);
    }

    /// Thesis §9.6. Never adopts a term, persists, votes or resets the timer. Grants a would-be
    /// term above ours to an up-to-date asker, unless we lead or heard from a leader within the
    /// election timeout, so a removed node that still asks disturbs nobody. A refusal carries our
    /// term. As for a vote, our configuration has no say in it.
    fn step_pre_vote(node: *Node, request: *const VoteRequest) void {
        const head = &request.header;
        assert(head.from != node.config.id);
        assert(node.effects_len == 0);

        const last = node.log.last_index();
        const heard = node.role == .leader or
            (node.leader != .none and node.election_elapsed < node.config.election_ticks);
        const log_ok = election.log_up_to_date(
            last,
            node.log.last_term(),
            request.last_log_index,
            request.last_log_term,
        );
        const grant = election.pre_vote_grantable(
            head.term,
            node.term,
            node.role == .leader,
            !heard,
            log_ok,
        );
        const reply_term = if (grant) head.term else node.term;
        node.emit(.{ .send = .{ .pre_vote_response = .{
            .header = node.header_at(head.from, reply_term),
            .granted = grant,
        } } });
        assert(node.effects_len == 1);
        assert(node.role != .leader or !grant);
    }

    /// Thesis §9.6. Only a pre-candidate listens. A grant for exactly our next term is tallied;
    /// a refusal from a higher term steps down; anything else is ignored.
    fn step_pre_vote_response(node: *Node, reply: *const VoteResponse) void {
        const head = &reply.header;
        assert(head.from != node.config.id);
        assert(node.effects_len == 0);
        if (node.role != .pre_candidate) return;

        const next = election.term_next(node.term); // A pre-candidate's term is below the max.
        if (reply.granted) {
            if (head.term == next) node.tally_grant(head.from);
        } else if (head.term.order(node.term) == .gt) {
            node.become_follower(head.term);
        }
        assert(node.effects_len <= node.effects.len);
    }

    /// Counts a current-term (or, for a pre-candidate, next-term) grant from `from` once, and
    /// wins the election, or the pre-vote round and campaigns, at a quorum.
    fn tally_grant(node: *Node, from: NodeId) void {
        assert(node.role == .candidate or node.role == .pre_candidate);
        assert(node.votes_len >= 1);
        const configuration = &node.configuration;
        if (!election.is_voter(configuration.voters, configuration.voters_outgoing, from)) return;
        if (election.contains(node.votes[0..node.votes_len], from)) return;

        assert(node.votes_len < node.votes.len);
        node.votes[node.votes_len] = from;
        node.votes_len += 1;
        if (!node.quorum_held()) return;
        if (node.role == .candidate) return node.become_leader();
        node.campaign();
    }

    fn quorum_held(node: *const Node) bool {
        assert(node.role == .candidate or node.role == .pre_candidate);
        assert(node.votes_len <= node.votes.len);
        return membership.quorum_reached(&node.configuration, node.votes[0..node.votes_len]);
    }

    fn step_tick(node: *Node) void {
        node.effects_len = 0;
        snapshot_module.drop_tail_if_tight(node); // First: effects borrow what it moves.
        node.election_elapsed +|= 1;
        assert(node.election_timeout >= node.config.election_ticks);
        if (node.role == .leader) {
            if (leader_module.is_cut_off(node)) return leader_module.step_down(node);
            const first = node.first_entry_if_due();
            if (reconfigure.leave_if_due(node) or first) commit_module.advance_leader(node);
            return leader_module.tick(node);
        }
        if (node.election_elapsed < node.election_timeout) return;
        // A node already at the largest term cannot go higher: it waits (a leader or a
        // vote can only come from a peer), rather than wrapping the term.
        const term_exhausted = @backingInt(node.term) == std.math.maxInt(u64);
        if (term_exhausted or !reconfigure.may_campaign(node)) return;
        // A candidate whose timer expires campaigns again; a lone voter needs no pre-vote.
        const lone = membership.quorum_reached(&node.configuration, &.{node.config.id});
        if (node.role == .candidate or lone) return node.campaign();
        node.start_pre_vote();
        assert(node.effects_len <= node.effects.len);
    }

    /// Thesis §9.6: probe the cluster before disturbing it. Term, vote and the durable state
    /// stay; the node becomes a pre-candidate with a fresh timer and a tally of itself, and
    /// asks every other voter whether it would grant a vote at `term + 1`.
    fn start_pre_vote(node: *Node) void {
        assert(node.role == .follower or node.role == .pre_candidate);
        assert(node.effects_len == 0);

        const leader_before = node.leader;
        node.role = .pre_candidate;
        node.leader = .none;
        node.election_reset();
        node.votes[0] = node.config.id;
        node.votes_len = 1;
        node.send_vote_requests();
        if (leader_before != .none) node.emit(.{ .leader_changed = .none });
        assert(node.role == .pre_candidate);
        assert(node.effects_len >= 1);
    }

    /// Starts an election: next term, vote for self, a fresh timer and tally, one
    /// `save_hard_state`, then a `request_vote` to every other voter. A lone voter wins at once.
    /// Internal to the raft submodules (`transfer.zig`); not part of the driver-facing surface.
    pub fn campaign(node: *Node) void {
        assert(node.role != .leader);
        assert(node.effects_len == 0);

        const leader_before = node.leader;
        node.term = election.term_next(node.term);
        node.vote = node.config.id;
        node.role = .candidate;
        node.leader = .none;
        node.election_reset();
        node.votes[0] = node.config.id;
        node.votes_len = 1;
        node.emit_hard_state();
        if (node.quorum_held()) return node.become_leader();

        node.send_vote_requests();
        if (leader_before != .none) node.emit(.{ .leader_changed = .none });
        assert(node.role == .candidate);
        assert(node.effects_len >= 2);
    }

    /// One `request_vote` to each voter of both sets other than self, none twice, no learner.
    /// A pre-candidate sends `pre_vote`s at `term + 1`, a candidate `request_vote`s.
    fn send_vote_requests(node: *Node) void {
        const last = node.log.last_index();
        const configuration = &node.configuration;
        assert(node.role == .candidate or node.role == .pre_candidate);
        assert(node.role == .pre_candidate or node.vote == node.config.id);
        for (configuration.voters) |peer| {
            if (peer != node.config.id) node.send_vote_request(peer, last);
        }
        for (configuration.voters_outgoing) |peer| {
            if (peer == node.config.id) continue;
            if (election.contains(configuration.voters, peer)) continue;
            node.send_vote_request(peer, last);
        }
    }

    fn send_vote_request(node: *Node, to: NodeId, last: Index) void {
        assert(to != node.config.id);
        const request: VoteRequest = .{
            .header = node.header_at(to, if (node.role == .pre_candidate)
                election.term_next(node.term)
            else
                node.term),
            .last_log_index = last,
            .last_log_term = node.log.last_term(),
        };
        switch (node.role) {
            .candidate => node.emit(.{ .send = .{ .request_vote = request } }),
            .pre_candidate => node.emit(.{ .send = .{ .pre_vote = request } }),
            .follower, .leader => unreachable, // Only a (pre-)candidate asks for votes.
        }
    }

    fn send_vote_response(node: *Node, to: NodeId, granted: bool) void {
        assert(to != node.config.id);
        assert(!granted or node.vote == to);
        node.emit(.{ .send = .{ .request_vote_response = .{
            .header = node.header_to(to),
            .granted = granted,
        } } });
    }

    /// A header to `to` at the current term; used by `leader.zig`.
    pub fn header_to(node: *const Node, to: NodeId) Header {
        return node.header_at(to, node.term);
    }

    fn header_at(node: *const Node, to: NodeId, at: Term) Header {
        assert(to != .none);
        assert(at != .zero);
        return .{
            .protocol_version = node.config.protocol_version,
            .term = at,
            .from = node.config.id,
            .to = to,
        };
    }

    /// Leader only: appends the empty `.normal` entry of its term (§5.4.2) if there is none yet.
    /// Returns whether it did. With a full log it stays due and every tick tries again: proposals
    /// leave slots for it (`slots_reserved`), and a snapshot makes more.
    fn first_entry_if_due(node: *Node) bool {
        assert(node.role == .leader);
        if (node.log.last_term() == node.term) return false; // Only a leader appends at its term.
        const count_before = node.log.count;
        node_init.log_append(node, node.term, .normal, "") catch |err| switch (err) {
            error.LogFull => return false,
        };
        node.emit(.{ .append = node.log.entries[count_before..node.log.count] });
        assert(node.log.last_term() == node.term);
        return true;
    }

    /// Wins the election: leader at the current term, its first entry appended unless the log is
    /// full, then `leader_changed(self)`. The leader then starts its send side.
    fn become_leader(node: *Node) void {
        assert(node.role == .candidate);
        assert(node.vote == node.config.id);

        node.role = .leader;
        node.leader = node.config.id;
        const last_before = node.log.last_index();
        _ = node.first_entry_if_due();
        leader_module.start(node, last_before);
        // A lone voter commits its own entry at once (a no-op with voter peers), ahead of every
        // send, so no send precedes the `save_hard_state` it may emit.
        const commit_before = node.commit_index;
        commit_module.advance_leader(node);
        if (node.commit_index != commit_before) {
            assert(node.progress_len == node.configuration.learners.len);
        }
        leader_module.send_all(node);
        node.emit(.{ .leader_changed = node.config.id });

        assert(node.role == .leader);
        assert(node.leader == node.config.id);
    }

    fn step_propose(node: *Node, data: []const u8) ProposeError!void {
        if (node.role != .leader) return error.ProposeNotLeader;
        assert(node.leader == node.config.id);
        if (data.len > node.config.message_limits.entry_bytes_max) return error.ProposeTooLarge;
        const slots_free = node.log.entries.len - node.log.count;
        if (slots_free <= node_init.slots_reserved(&node.config)) return error.ProposeLogFull;

        node_init.log_append(node, node.term, .normal, data) catch |err| switch (err) {
            error.LogFull => return error.ProposeLogFull,
        };
        node.effects_len = 0;
        const last = node.log.count;
        node.emit(.{ .append = node.log.entries[last - 1 .. last] });
        commit_module.advance_leader(node); // A lone voter commits at once, ahead of any send.
        leader_module.send_all(node);
        assert(node.effects_len >= 1);
        assert(node.log.last_index().order(node.commit_index) != .lt);
    }

    /// Adopts a strictly higher `new_term`: follower, vote cleared, leader unknown, one
    /// `save_hard_state`, and `leader_changed(.none)` only if a leader was known.
    fn become_follower(node: *Node, new_term: Term) void {
        assert(new_term.order(node.term) == .gt);
        assert(node.effects_len == 0);

        const leader_before = node.term_adopt(new_term);
        node.emit_hard_state();
        if (leader_before != .none) node.emit(.{ .leader_changed = .none });

        assert(node.role == .follower);
        assert(node.vote == .none);
        assert(node.effects_len >= 1);
    }

    /// Adopts a strictly higher `new_term` in memory only: follower, vote cleared, leader
    /// unknown, timer restarted. Emits nothing, so the caller can still decide a vote and
    /// persist term and vote together. Returns the leader known before.
    /// Internal to the raft submodules (`follower.zig`); not part of the driver-facing surface.
    pub fn term_adopt(node: *Node, new_term: Term) NodeId {
        assert(new_term.order(node.term) == .gt);
        assert(node.effects_len == 0);

        const leader_before = node.leader;
        node.term = new_term;
        node.vote = .none;
        node.role = .follower;
        node.leader = .none;
        leader_module.reset(node);
        node.election_reset();

        assert(node.role == .follower);
        assert(node.vote == .none);
        return leader_before;
    }

    /// Restarts the election timer with a fresh timeout draw. Internal to the raft submodules
    /// (`follower.zig`, `leader.zig`); not part of the driver-facing surface.
    pub fn election_reset(node: *Node) void {
        node.election_elapsed = 0;
        const ticks = node.config.election_ticks;
        node.election_timeout = node_init.election_timeout_draw(node.rng, ticks);
        assert(node.election_elapsed == 0);
        assert(node.election_timeout < 2 * @as(u64, node.config.election_ticks));
    }

    /// Emits `save_hard_state` unless it equals the last one emitted.
    /// Internal to the raft submodules (`follower.zig`); not part of the driver-facing surface.
    pub fn emit_hard_state(node: *Node) void {
        const hard_state: HardState = .{
            .term = node.term,
            .vote = node.vote,
            .commit_index = node.commit_index,
        };
        assert(hard_state.term.order(node.hard_state_saved.term) != .lt);
        assert(hard_state.commit_index.order(node.hard_state_saved.commit_index) != .lt);
        if (hard_state.eql(&node.hard_state_saved)) return;

        node.emit(.{ .save_hard_state = hard_state });
        node.hard_state_saved = hard_state;
    }

    /// Appends one effect (also used by `leader.zig`). Preconditions: a free slot, and
    /// `effect.phase()` not below the phase of the previous effect (the ADR-007 ordering).
    pub fn emit(node: *Node, effect: Effect) void {
        assert(node.effects_len < node.effects.len);
        if (node.effects_len > 0) {
            const previous = node.effects[node.effects_len - 1].phase();
            assert(@backingInt(previous) <= @backingInt(effect.phase()));
        }
        node.effects[node.effects_len] = effect;
        node.effects_len += 1;
        assert(node.effects_len <= node.effects.len);
    }
};

test {
    _ = @import("node_test.zig");
    _ = @import("node_step_test.zig");
    _ = @import("node_election_test.zig");
    _ = @import("node_prevote_test.zig");
    _ = @import("node_transfer_test.zig");
    _ = @import("node_invariants_test.zig");
}

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commit_module = @import("commit.zig");
const contract = @import("contract.zig");
const election = @import("election.zig");
const follower_module = @import("follower.zig");
const interfaces = @import("../interfaces.zig");
const leader_module = @import("leader.zig");
const log_module = @import("../log.zig");
const membership = @import("membership.zig");
const node_init = @import("node_init.zig");
const read_module = @import("read.zig");
const reconfigure = @import("reconfigure.zig");
const snapshot_module = @import("snapshot.zig");
const transfer_module = @import("transfer.zig");
const types = @import("../types.zig");

const ConfError = types.ConfError;
const Configuration = types.Configuration;
const Entry = types.Entry;
const EntryKind = types.EntryKind;
const HardState = types.HardState;
const Header = types.Header;
const Index = types.Index;
const Message = types.Message;
const MessageError = types.MessageError;
const NodeId = types.NodeId;
const Progress = @import("progress.zig").Progress;
const Rng = interfaces.Rng;
const Term = types.Term;
const VoteRequest = types.VoteRequest;
const VoteResponse = types.VoteResponse;
