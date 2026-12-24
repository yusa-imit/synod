//! synod.raft.election — the pure rules of a Raft election (Raft thesis §3.4, §5.4.1) as free
//! functions over plain values: the up-to-date comparison, set membership and the next term
//! (quorum math lives in `membership.zig`). `Node` owns every state change; this file owns the
//! decisions.
//!
//! Invariants: every function is total over its documented domain, allocates nothing and reads
//! no state beyond its arguments, so the model-based election tests can state the same rules
//! independently and compare.
//!
//! Cost sketch: each function scans at most `2 * types.voters_max` ids twice; no I/O.

/// Whether a candidate whose log ends at (`theirs_index`, `theirs_term`) is at least as up to
/// date as a voter whose log ends at (`ours_index`, `ours_term`): the later last term wins, and
/// on equal last terms the longer (or equal) log wins (§5.4.1).
pub fn log_up_to_date(
    ours_index: Index,
    ours_term: Term,
    theirs_index: Index,
    theirs_term: Term,
) bool {
    assert((ours_index == .zero) == (ours_term == .zero));
    assert((theirs_index == .zero) == (theirs_term == .zero));

    switch (theirs_term.order(ours_term)) {
        .gt => return true,
        .lt => return false,
        .eq => return theirs_index.order(ours_index) != .lt,
    }
}

/// Whether `id` is in `ids`. `id` is a real node.
pub fn contains(ids: []const NodeId, id: NodeId) bool {
    assert(id != .none);
    assert(ids.len <= 2 * types.voters_max);
    for (ids) |candidate| if (candidate == id) return true;
    return false;
}

/// Whether `id` votes in either set of a joint configuration.
pub fn is_voter(voters: []const NodeId, voters_outgoing: []const NodeId, id: NodeId) bool {
    assert(id != .none);
    assert(voters.len + voters_outgoing.len <= 2 * types.voters_max);
    return contains(voters, id) or contains(voters_outgoing, id);
}

/// Thesis §9.6: whether a node grants a pre-vote. The asker's would-be term must exceed ours,
/// its log must be up to date, and we must neither lead nor have heard from a leader within
/// the election timeout (`leader_silent` is false in that case).
pub fn pre_vote_grantable(
    would_be: Term,
    term_own: Term,
    leads: bool,
    leader_silent: bool,
    log_ok: bool,
) bool {
    assert(would_be != .zero);
    if (would_be.order(term_own) != .gt) return false;
    const grant = !leads and leader_silent and log_ok;
    assert(!grant or !leads);
    return grant;
}

/// The term after `current`. Precondition: `current` is below the largest term.
pub fn term_next(current: Term) Term {
    assert(@backingInt(current) < std.math.maxInt(u64));
    const result: Term = @fromBackingInt(@intCast(@backingInt(current) + 1));
    assert(result.order(current) == .gt);
    return result;
}

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../types.zig");

const Index = types.Index;
const NodeId = types.NodeId;
const Term = types.Term;
