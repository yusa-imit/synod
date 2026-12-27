//! synod.raft.progress — the leader's per-follower replication tracker (thesis §3.5, §10.2.1):
//! how far a follower is known to match, where to send next, and how many `AppendRequest`s are
//! unacknowledged. Internal to `raft`; `Node` owns the map of these, this file owns the rules.
//!
//! Invariants: `match < next` and `next >= 1`; `inflight_count <= inflight_max`; in `.probe`
//! at most one request is in flight. Every mutator keeps them and `check_invariants` states them.
//!
//! No-allocation contract: `Progress` is a plain value of exactly 32 bytes; nothing here takes an
//! allocator, stores a pointer, or grows. Cost sketch: every function is O(1) with no loops.

/// `.probe`: the follower's log position is unknown, send one request at a time.
/// `.replicate`: the position is known, pipeline up to `inflight_max` requests.
/// `.snapshot`: an `install_snapshot` is in flight (one, counted in `inflight_count`); nothing
/// else is sent until it is acked or its round times out.
pub const State = enum(u8) { probe, replicate, snapshot };

pub const Progress = struct {
    match: Index,
    next: Index,
    state: State,
    inflight_count: u32,
    inflight_max: u32,

    pub const InvariantError = error{ InvariantProgressOrder, InvariantInflightOverflow };

    /// A fresh tracker for a follower of a leader whose log ends at `leader_last_index`: nothing
    /// is known to match, `next` is the entry after the leader's last, and it starts probing.
    /// Preconditions: `inflight_max >= 1`; `leader_last_index < maxInt(u64)` so `next` exists.
    pub fn init(leader_last_index: Index, inflight_max: u32) Progress {
        assert(inflight_max >= 1);
        assert(@backingInt(leader_last_index) < std.math.maxInt(u64));

        const p: Progress = .{
            .match = .zero,
            .next = leader_last_index.next(),
            .state = .probe,
            .inflight_count = 0,
            .inflight_max = inflight_max,
        };
        assert(@backingInt(p.next) > @backingInt(p.match));
        assert(p.inflight_count == 0);
        return p;
    }

    /// Whether the leader may send another `AppendRequest` now: in `.probe` only when nothing
    /// is in flight, in `.replicate` while fewer than `inflight_max` are. Pure; no precondition
    /// beyond a valid `p`.
    pub fn can_send(p: *const Progress) bool {
        assert(p.inflight_max >= 1);
        assert(p.inflight_count <= p.inflight_max);

        return switch (p.state) {
            .probe => p.inflight_count == 0,
            .replicate => p.inflight_count < p.inflight_max,
            .snapshot => false,
        };
    }

    /// Records that a request ending at `last_sent` went out (`last_sent == next - 1` for an
    /// empty heartbeat). Counts it in flight; in `.replicate` moves `next` past `last_sent`
    /// (never lowers it), in `.probe` leaves `next` alone until a response arrives.
    /// Preconditions: `can_send()`; `next - 1 <= last_sent < maxInt(u64)`.
    pub fn on_send(p: *Progress, last_sent: Index) void {
        assert(p.can_send());
        assert(@backingInt(last_sent) >= @backingInt(p.next) - 1);
        assert(@backingInt(last_sent) < std.math.maxInt(u64));

        p.inflight_count += 1;
        switch (p.state) {
            .probe => {},
            .replicate => p.next = last_sent.next(),
            .snapshot => unreachable, // `can_send()` is false in `.snapshot`.
        }
        assert(p.inflight_count <= p.inflight_max);
        assert(@backingInt(p.next) > @backingInt(p.match));
    }

    /// The follower accepted through `matched`. Frees one in-flight slot (saturating, so a
    /// duplicate response cannot underflow), raises `match` to `matched` if higher, keeps
    /// `next > match` without lowering an optimistic `next`, and enters `.replicate`. Returns
    /// whether `match` advanced. Precondition: `matched < maxInt(u64)`.
    ///
    /// The node (plan item 2B-i) must enforce before calling, because `Message.validate` does
    /// not and peer data must never reach the assert: it resolves `prev_log_index` and the last
    /// index sent from its own record of the round, delivers at most one response per round,
    /// and requires `prev_log_index <= matched <= last index of that request` and
    /// `matched < maxInt(u64)`.
    pub fn on_accepted(p: *Progress, matched: Index) bool {
        assert(@backingInt(matched) < std.math.maxInt(u64));
        assert(p.inflight_count <= p.inflight_max);

        const match_before = p.match;
        p.inflight_count -|= 1;
        p.match = @fromBackingInt(@intCast(@max(@backingInt(p.match), @backingInt(matched))));
        p.next = @fromBackingInt(@intCast(@max(@backingInt(p.next), @backingInt(p.match) + 1)));
        p.state = .replicate;

        assert(@backingInt(p.next) > @backingInt(p.match));
        assert(@backingInt(p.match) >= @backingInt(match_before));
        return @backingInt(p.match) > @backingInt(match_before);
    }

    /// Where to resume after a rejection of a request whose `prev_log_index` was `prev_log_index`:
    /// the follower's conflict index clamped to at most `prev_log_index`, or `prev_log_index`
    /// itself when the follower's log was shorter (`conflict.index == .zero`, no hint).
    /// Precondition: `prev_log_index >= 1`. The result is in `[1, prev_log_index]`.
    pub fn backtrack_hint(conflict: Conflict, prev_log_index: Index) Index {
        const prev = @backingInt(prev_log_index);
        assert(prev >= 1);

        const at = @backingInt(conflict.index);
        const result = if (at == 0) prev else @min(at, prev);
        assert(result >= 1);
        assert(result <= prev);
        return @fromBackingInt(@intCast(result));
    }

    /// The follower rejected a request with `prev_log_index`, carrying `conflict`. A stale
    /// rejection changes nothing and returns false: `prev_log_index <= match` (this includes
    /// zero), `prev_log_index >= next` (every live request had `prev_log_index <= next - 1`),
    /// or in `.probe` not the live request `prev_log_index == next - 1`. Otherwise `next`
    /// becomes `max(match + 1, backtrack_hint)`, the state `.probe`, the window is discarded,
    /// and the result is true. Any `prev_log_index` is accepted, including zero.
    ///
    /// The node (plan item 2B-i) must, before calling: resolve `prev_log_index` from its own
    /// record of the round (never from the peer's message), and deliver at most one response
    /// per round.
    pub fn on_rejected(p: *Progress, conflict: Conflict, prev_log_index: Index) bool {
        const prev = @backingInt(prev_log_index);
        assert(@backingInt(p.next) >= 1);
        assert(p.inflight_count <= p.inflight_max);

        if (p.state == .snapshot) return false; // No append is in flight to be rejected.
        if (prev <= @backingInt(p.match)) return false;
        if (prev >= @backingInt(p.next)) return false;
        if (p.state == .probe and prev != @backingInt(p.next) - 1) return false;
        assert(prev >= 1); // prev > match >= 0, so backtrack_hint's precondition holds.

        const hint = @backingInt(backtrack_hint(conflict, prev_log_index));
        p.next = @fromBackingInt(@intCast(@max(@backingInt(p.match) + 1, hint)));
        p.state = .probe;
        p.inflight_count = 0;

        assert(@backingInt(p.next) > @backingInt(p.match));
        assert(p.can_send());
        return true;
    }

    /// A stale rejection (`on_rejected` returned false) of a request the node still holds a
    /// live record for: that one request is answered, so frees its in-flight slot and changes
    /// nothing else. Precondition: at least one request is in flight.
    pub fn on_stale_rejection(p: *Progress) void {
        assert(p.inflight_count >= 1);
        assert(p.inflight_count <= p.inflight_max);

        p.inflight_count -= 1;
        assert(p.inflight_count < p.inflight_max);
        assert(p.next != Index.zero);
    }

    /// An `install_snapshot` at `snapshot_index` went out. `next` moves past it, the state
    /// becomes `.snapshot` and the one message counts in flight. Preconditions: nothing is in
    /// flight and `snapshot_index` is above `match` and below `maxInt(u64)`.
    pub fn on_snapshot_sent(p: *Progress, snapshot_index: Index) void {
        assert(p.inflight_count == 0);
        assert(@backingInt(snapshot_index) > @backingInt(p.match));
        assert(@backingInt(snapshot_index) < std.math.maxInt(u64));

        p.state = .snapshot;
        p.next = snapshot_index.next();
        p.inflight_count = 1;
        assert(p.inflight_count <= p.inflight_max);
        assert(!p.can_send());
    }

    /// The follower acked an installed snapshot at `match_index`. It counts in state `.snapshot`
    /// if it is above `match` and not above the one in flight (`next - 1`). It may be an older
    /// one: a big snapshot takes long to arrive, and the node has taken the next meanwhile. A
    /// snapshot holds only what is committed, so whoever has it has the same log up to there.
    /// Then `match` is `match_index`, `next` the index after it, nothing is in flight and the
    /// state is `.probe`. Anything else changes nothing and returns false.
    pub fn on_snapshot_acked(p: *Progress, match_index: Index) bool {
        assert(@backingInt(p.next) >= 1);
        assert(p.inflight_count <= p.inflight_max);
        if (p.state != .snapshot) return false;
        if (@backingInt(match_index) >= @backingInt(p.next)) return false;
        if (@backingInt(match_index) <= @backingInt(p.match)) return false;

        p.match = match_index;
        p.next = match_index.next();
        p.state = .probe;
        p.inflight_count = 0;
        assert(@backingInt(p.next) > @backingInt(p.match));
        assert(p.can_send());
        return true;
    }

    /// A probe, heartbeat or snapshot round expired with no response. Without this, lost
    /// messages would keep the window full forever. Discards the window and goes back to
    /// `.probe` at `match + 1`, so `can_send()` is true again. Valid in any state, idempotent.
    pub fn on_timeout(p: *Progress) void {
        assert(is_valid(p)); // Caller contract: `p` is a valid tracker.
        assert(p.inflight_count <= p.inflight_max);

        p.state = .probe;
        p.inflight_count = 0;
        p.next = p.match.next();

        assert(is_valid(p)); // match < match + 1 and nothing in flight.
        assert(p.can_send());
    }

    fn is_valid(p: *const Progress) bool {
        assert(p.inflight_max >= 1);
        assert(@backingInt(p.match) < std.math.maxInt(u64)); // A valid match has a next above it.

        p.check_invariants() catch return false;
        return true;
    }

    /// Returns the first violated invariant: `InvariantProgressOrder` when `next` is zero or
    /// not above `match`, `InvariantInflightOverflow` when more requests are in flight than the
    /// window (or than one while probing) allows.
    pub fn check_invariants(p: *const Progress) InvariantError!void {
        assert(p.inflight_max >= 1);

        if (p.next == Index.zero) return error.InvariantProgressOrder;
        if (@backingInt(p.match) >= @backingInt(p.next)) return error.InvariantProgressOrder;
        if (p.inflight_count > p.inflight_max) return error.InvariantInflightOverflow;
        if (p.state != .replicate and p.inflight_count > 1) return error.InvariantInflightOverflow;

        assert(@backingInt(p.next) > @backingInt(p.match)); // Every rule above passed.
        assert(p.state == .replicate or p.inflight_count <= 1);
    }
};

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../types.zig");

const Conflict = types.Conflict;
const Index = types.Index;

comptime {
    assert(@sizeOf(Progress) == 32); // Two u64 indexes, two u32 counters, the state, padding.
}
