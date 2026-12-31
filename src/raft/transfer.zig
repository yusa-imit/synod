//! synod.raft.transfer — a leader that is about to stop gives the lead to another node (Raft
//! thesis §3.10, ADR-018), so that the others need not find out that it is gone and wait for an
//! election timeout.
//!
//! The leader tells a voter whose log is as long as its own to ask for votes at once:
//! `timeout_now`. That node skips the pre-vote, which the others would refuse as long as they hear
//! from a leader. It campaigns at the next term, and the old leader steps down as for any higher
//! term.
//!
//! Nothing here is needed for safety. The new leader wins by a majority like every other one, and a
//! `timeout_now` that is lost, late or repeated leaves all as it is, or costs an election at most.
//!
//! Allocation: none.

/// Leader only, otherwise nothing: sends `timeout_now` to the voter that was heard from last of
/// those that have the whole log on their disk. If there is none it sends nothing, and whoever
/// wants this asks again. The leader leads on until it hears of a higher term, and what it appends
/// meanwhile the next leader may not have. So whoever asks for this proposes nothing more.
pub fn hand_over(node: *Node) void {
    assert(node.effects_len == 0);
    assert(node.progress_len <= node.progress.len);
    if (node.role != .leader) return;
    const to = successor(node) orelse return;
    node.emit(.{ .send = .{ .timeout_now = .{
        .header = node.header_to(to),
        .last_log_index = node.log.last_index(),
    } } });
    assert(node.role == .leader);
    assert(node.effects_len == 1);
}

fn successor(node: *const Node) ?NodeId {
    assert(node.role == .leader);
    const last = node.log.last_index();
    var best: ?NodeId = null;
    var best_heard: u64 = 0;
    for (
        node.peers[0..node.progress_len],
        node.progress[0..node.progress_len],
        node.rounds.heard[0..node.progress_len],
    ) |peer, *progress, heard| {
        assert(heard <= node.rounds.ticks);
        // One that is only in the outgoing set is about to go itself.
        if (!election.contains(node.configuration.voters, peer)) continue;
        if (progress.match != last) continue;
        if (node.rounds.ticks - heard >= node.config.election_ticks) continue;
        if (best != null and heard <= best_heard) continue;
        best = peer;
        best_heard = heard;
    }
    assert(best != node.config.id);
    return best;
}

/// The leader of this term, whom this node follows, wants it to lead. Anything else is ignored: a
/// node that has asked for votes already, or one that has just started and knows of no leader.
/// Precondition: the term of `request` is that of the node.
pub fn step_timeout_now(node: *Node, request: *const TimeoutNow) void {
    assert(request.header.term == node.term);
    assert(request.header.from != node.config.id);
    if (node.role != .follower or node.leader != request.header.from) return;
    // It has cut its log since: another node may win, this one would only be in its way.
    if (node.log.last_index().order(request.last_log_index) == .lt) return;
    if (@backingInt(node.term) == std.math.maxInt(u64)) return;
    if (!reconfigure.may_campaign(node)) return;
    node.campaign();
    assert(node.role != .follower);
}

const std = @import("std");
const assert = std.debug.assert;
const election = @import("election.zig");
const reconfigure = @import("reconfigure.zig");
const types = @import("../types.zig");

const Node = @import("node.zig").Node;
const NodeId = types.NodeId;
const TimeoutNow = types.TimeoutNow;
