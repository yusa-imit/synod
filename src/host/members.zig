//! synod.host.members — How a cluster gets the members that its application wants
//! (`Host.members_want`, ADR-013).
//!
//! The application says on every node of which nodes the cluster should consist. It has that from
//! its own records, so all nodes agree about it sooner or later, and a new leader goes on where the
//! last one has stopped. The one that leads compares it with the configuration whenever no change
//! is under way, and asks for the next one (`Members.next`):
//!
//!   - A new node comes in as a learner. It gets the log, and nothing waits for it.
//!   - It becomes a voter when it has caught up (thesis §4.2.1): it has got, within an election
//!     timeout, what the log had when that round began. If there were only voters, a new one that
//!     has nothing yet could stop all commits, for as long as one of the others is away.
//!   - A node that is not wanted any more goes at once.
//!
//! No change is begun unless a majority of the voters that it leads to has been heard within an
//! election timeout. With fewer the cluster would stop.
//!
//! Allocation: none.

const std = @import("std");
const assert = std.debug.assert;
const raft = @import("../raft.zig");
const types = @import("../types.zig");

const Configuration = types.Configuration;
const Index = types.Index;
const NodeId = types.NodeId;
const Term = types.Term;
const learners_max = types.learners_max;
const voters_max = types.voters_max;

/// What the leader knows when it looks.
pub const Situation = struct {
    /// Settled: no change is under way.
    current: Configuration,
    self: NodeId,
    term: Term,
    last_index: Index,
    peers: []const raft.Peer,
    now_ms: u64,
    election_ms: u64,
    election_ticks: u64,
    /// `raft.Config.learners_max`.
    learners_max: u32,

    fn peer_of(situation: *const Situation, node: NodeId) ?*const raft.Peer {
        for (situation.peers) |*other| if (other.id == node) return other;
        return null;
    }
};

pub const Members = struct {
    /// Ascending. None: as they are.
    wanted: [voters_max]NodeId = undefined,
    wanted_len: usize = 0,
    /// Of the learners, for the leader of `term`.
    rounds: [learners_max]Round = undefined,
    rounds_len: usize = 0,
    term: Term = .zero,
    /// Of what `next` has returned.
    voters: [voters_max]NodeId = undefined,
    learners: [learners_max]NodeId = undefined,

    /// A learner has caught up when it gets to `until` soon enough after `begun_ms`.
    const Round = struct { node: NodeId, until: Index, begun_ms: u64 };

    pub fn want(members: *Members, nodes: []const NodeId) void {
        assert(nodes.len > 0);
        assert(nodes.len <= voters_max);
        assert(nodes[0] != .none);
        for (nodes[1..], nodes[0 .. nodes.len - 1]) |node, before| {
            assert(@backingInt(node) > @backingInt(before));
        }
        @memcpy(members.wanted[0..nodes.len], nodes);
        members.wanted_len = nodes.len;
    }

    /// The configuration to change to now, or null if there is nothing to change or not yet.
    /// Borrowed until the next call.
    pub fn next(members: *Members, situation: *const Situation) ?Configuration {
        const current = &situation.current;
        assert(current.voters_outgoing.len == 0);
        assert(current.voters.len > 0);
        const wanted = members.wanted[0..members.wanted_len];
        if (wanted.len == 0) return null;
        if (current.learners.len == 0 and std.mem.eql(NodeId, current.voters, wanted)) return null;
        members.rounds_tidy(situation);
        const target = members.target_of(situation, wanted);
        const is_same = std.mem.eql(NodeId, target.voters, current.voters) and
            std.mem.eql(NodeId, target.learners, current.learners);
        if (is_same or !can_commit(situation, &target)) return null;
        return target;
    }

    fn target_of(
        members: *Members,
        situation: *const Situation,
        wanted: []const NodeId,
    ) Configuration {
        const current = &situation.current;
        var voters_len: usize = 0;
        var learners_len: usize = 0;
        for (wanted) |node| {
            const is_learner = contains(current.learners, node);
            if (contains(current.voters, node) or
                is_learner and members.has_caught_up(situation, node))
            {
                members.voters[voters_len] = node;
                voters_len += 1;
            } else if (is_learner or
                learners_len + current.learners.len < situation.learners_max)
            {
                members.learners[learners_len] = node;
                learners_len += 1;
            }
        }
        assert(learners_len <= situation.learners_max);
        return .{
            // If all of them are to go, they stay until one of the new ones can take over.
            .voters = if (voters_len == 0) current.voters else members.voters[0..voters_len],
            .voters_outgoing = &.{},
            .learners = members.learners[0..learners_len],
        };
    }

    fn has_caught_up(members: *Members, situation: *const Situation, node: NodeId) bool {
        const found = situation.peer_of(node) orelse return false;
        const now_ms = situation.now_ms;
        const begun: Round =
            .{ .node = node, .until = situation.last_index, .begun_ms = now_ms };
        for (members.rounds[0..members.rounds_len]) |*round| {
            if (round.node != node) continue;
            if (found.matched.order(round.until) == .lt) return false;
            if (now_ms - round.begun_ms <= situation.election_ms) return true;
            round.* = begun; // That took long, and the log has grown meanwhile.
            return false;
        }
        members.rounds[members.rounds_len] = begun;
        members.rounds_len += 1;
        return false;
    }

    /// Forgets the rounds of an earlier leader, and those of nodes that are no learners any more.
    fn rounds_tidy(members: *Members, situation: *const Situation) void {
        if (members.term != situation.term) members.rounds_len = 0;
        members.term = situation.term;
        var kept: usize = 0;
        for (members.rounds[0..members.rounds_len]) |round| {
            if (!contains(situation.current.learners, round.node)) continue;
            members.rounds[kept] = round;
            kept += 1;
        }
        members.rounds_len = kept;
    }
};

fn can_commit(situation: *const Situation, target: *const Configuration) bool {
    var there: [voters_max]NodeId = undefined;
    var there_len: usize = 0;
    for (target.voters) |node| {
        if (node != situation.self) {
            // Nothing has come from a node that is no peer yet.
            const found = situation.peer_of(node) orelse continue;
            if (found.silent_ticks >= situation.election_ticks) continue;
        }
        there[there_len] = node;
        there_len += 1;
    }
    return raft.membership.quorum_reached(target, there[0..there_len]);
}

fn contains(nodes: []const NodeId, node: NodeId) bool {
    return std.mem.findScalar(NodeId, nodes, node) != null;
}

// ---- tests ----------------------------------------------------------------------------------

const testing = std.testing;

fn ids(comptime numbers: anytype) []const NodeId {
    const all = comptime all: {
        var list: [numbers.len]NodeId = undefined;
        for (&list, numbers) |*id, number| id.* = @fromBackingInt(number);
        break :all list;
    };
    return &all;
}

fn peer(number: u64, matched: u64, silent_ticks: u64) raft.Peer {
    return .{
        .id = @fromBackingInt(number),
        .matched = @fromBackingInt(matched),
        .silent_ticks = silent_ticks,
    };
}

fn situation_of(voters: []const NodeId, learners: []const NodeId) Situation {
    return .{
        .current = .{ .voters = voters, .voters_outgoing = &.{}, .learners = learners },
        .self = @fromBackingInt(1),
        .term = @fromBackingInt(3),
        .last_index = @fromBackingInt(100),
        .peers = &.{},
        .now_ms = 1_000,
        .election_ms = 200,
        .election_ticks = 10,
        .learners_max = 1,
    };
}

fn expect(
    found: ?Configuration,
    voters: []const NodeId,
    learners: []const NodeId,
) !void {
    const target = found orelse return error.TestNothingToChange;
    try testing.expectEqualSlices(NodeId, voters, target.voters);
    try testing.expectEqualSlices(NodeId, learners, target.learners);
    try target.validate();
}

test "members: nothing changes unless the application says so" {
    var members: Members = .{};
    var situation = situation_of(ids(.{ 1, 2, 3 }), ids(.{4}));
    try testing.expectEqual(null, members.next(&situation));
    members.want(ids(.{ 1, 2, 3 }));
    situation.peers = &.{ peer(2, 100, 0), peer(3, 100, 0) };
    try expect(members.next(&situation), ids(.{ 1, 2, 3 }), &.{}); // Nobody wants the learner.
    situation.current.learners = &.{};
    try testing.expectEqual(null, members.next(&situation));
}

test "members: a new node votes when it has caught up in time" {
    var members: Members = .{};
    members.want(ids(.{ 1, 2, 3, 4 }));
    var situation = situation_of(ids(.{ 1, 2, 3 }), &.{});
    situation.peers = &.{ peer(2, 100, 0), peer(3, 100, 0) };
    try expect(members.next(&situation), ids(.{ 1, 2, 3 }), ids(.{4}));

    situation.current.learners = ids(.{4});
    situation.peers = &.{ peer(2, 100, 0), peer(3, 100, 0), peer(4, 0, 0) };
    try testing.expectEqual(null, members.next(&situation)); // The round goes to 100.
    situation.now_ms += 1_000;
    situation.last_index = @fromBackingInt(500);
    situation.peers = &.{ peer(2, 500, 0), peer(3, 500, 0), peer(4, 99, 0) };
    try testing.expectEqual(null, members.next(&situation));
    situation.peers = &.{ peer(2, 500, 0), peer(3, 500, 0), peer(4, 100, 0) };
    try testing.expectEqual(null, members.next(&situation)); // It took too long. The next: 500.
    situation.now_ms += 200;
    situation.last_index = @fromBackingInt(510);
    situation.peers = &.{ peer(2, 510, 0), peer(3, 510, 0), peer(4, 499, 0) };
    try testing.expectEqual(null, members.next(&situation));
    situation.peers = &.{ peer(2, 510, 0), peer(3, 510, 0), peer(4, 500, 0) };
    try expect(members.next(&situation), ids(.{ 1, 2, 3, 4 }), &.{});

    situation.term = @fromBackingInt(4); // What an earlier leader has seen does not count.
    try testing.expectEqual(null, members.next(&situation));
}

test "members: no change that a majority of the new voters could not commit" {
    var members: Members = .{};
    members.want(ids(.{ 1, 2 }));
    var situation = situation_of(ids(.{ 1, 2, 3 }), &.{});
    situation.peers = &.{ peer(2, 80, 10), peer(3, 100, 0) };
    try testing.expectEqual(null, members.next(&situation)); // 2 has fallen silent.
    situation.peers = &.{ peer(2, 80, 9), peer(3, 100, 0) };
    try expect(members.next(&situation), ids(.{ 1, 2 }), &.{});
    members.want(ids(.{1}));
    try expect(members.next(&situation), ids(.{1}), &.{});
}

test "members: the old voters stay until one of all the new ones can take over" {
    var members: Members = .{};
    members.want(ids(.{ 4, 5 }));
    var situation = situation_of(ids(.{ 1, 2 }), &.{});
    situation.peers = &.{peer(2, 100, 0)};
    try expect(members.next(&situation), ids(.{ 1, 2 }), ids(.{4})); // One learner at a time.
    situation.current.learners = ids(.{4});
    situation.peers = &.{ peer(2, 100, 0), peer(4, 100, 0) };
    try testing.expectEqual(null, members.next(&situation));
    try expect(members.next(&situation), ids(.{4}), &.{});

    situation = situation_of(ids(.{4}), &.{});
    situation.self = @fromBackingInt(4);
    try expect(members.next(&situation), ids(.{4}), ids(.{5}));
}
