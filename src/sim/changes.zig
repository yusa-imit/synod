//! synod.sim.changes — seeded membership changes (plan 005 item 10): every so often a node that
//! believes it leads is asked to change the cluster to a random set of voters and learners, any of
//! the simulated nodes, itself or not. The nodes run all the time whether they are members or not,
//! as machines do that were removed, or are yet to be added, so the cluster also has to put up with
//! nodes that ask for votes though nobody counts on them.
//!
//! At the start every node knows the same configuration, `Changes.voters_first` voters: a node that
//! joins later has not heard of the entry that adds it, nor of the leader that sends it.
//!
//! Allocation: none.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const driver_module = @import("../driver.zig");
const membership = @import("../raft/membership.zig");
const raft = @import("../raft.zig");
const types = @import("../types.zig");
const prng_module = @import("prng.zig");
const sim_node_module = @import("sim_node.zig");
const simulation_module = @import("simulation.zig");

const Driver = driver_module.Driver;
const NodeId = types.NodeId;
const Prng = prng_module.Prng;
const SimNode = sim_node_module.SimNode;

const nodes_max = simulation_module.nodes_max;

/// Percent of the nodes that a change makes voters, and of the others that it makes learners.
const voter_percent = 60;
const learner_percent = 50;

pub const Changes = struct {
    /// A change is asked for every `[1, interval_ms_max]` ms; 0 for never.
    interval_ms_max: u32,
    /// Nodes `1..=voters_first` vote at the start; 0 for all nodes.
    voters_first: u8,

    pub const none: Changes = .{ .interval_ms_max = 0, .voters_first = 0 };
};

/// What `Driver.conf_change` can return.
pub const Failure = raft.ConfChangeError || Driver.Fault;

pub const Outcome = union(enum) {
    accepted,
    /// Nobody leads, or the leader refused: a change is under way, or its log is full.
    refused,
    /// The node `slot` failed with `err`: the caller decides whether that is a crash.
    failed: struct { slot: u8, err: Failure },
};

/// Bytes of the largest `conf_change` entry a cluster of `nodes_count` nodes logs.
pub fn entry_bytes_max(nodes_count: u8) u32 {
    var ids: [nodes_max]NodeId = undefined;
    assert(nodes_count <= ids.len);
    for (ids[0..nodes_count], 1..) |*id, at| id.* = @fromBackingInt(@intCast(at));
    const all = ids[0..nodes_count];
    const widest: types.ConfChange = .{ .enter_joint = .{
        .voters = all,
        .voters_outgoing = all,
        .learners = all,
    } };
    const bytes = membership.encoded_bytes(&widest);
    assert(bytes <= membership.conf_bytes_max);
    return bytes;
}

/// A seeded one of the nodes that believe they lead, or null if none does.
pub fn draw_leader(nodes: []const SimNode, prng: *Prng) ?u8 {
    assert(nodes.len >= 2);
    assert(nodes.len <= nodes_max);
    var leaders: [nodes_max]u8 = undefined;
    var leaders_count: u8 = 0;
    for (nodes, 0..) |*sim_node, slot| {
        if (sim_node.down or sim_node.driver.node.status().role != .leader) continue;
        leaders[leaders_count] = @intCast(slot);
        leaders_count += 1;
    }
    if (leaders_count == 0) return null;
    return leaders[@intCast(prng.uint_less_than(leaders_count))];
}

/// Asks a seeded node that believes it leads for a seeded change.
pub fn draw(io: Io, nodes: []SimNode, prng: *Prng) Outcome {
    assert(nodes.len >= 2);
    assert(nodes.len <= nodes_max);
    const slot = draw_leader(nodes, prng) orelse return .refused;

    var voters: [nodes_max]NodeId = undefined;
    var learners: [nodes_max]NodeId = undefined;
    var voters_count: usize = 0;
    var learners_count: usize = 0;
    for (1..nodes.len + 1) |id| {
        const voter = prng.chance(voter_percent);
        const learner = prng.chance(learner_percent);
        if (voter) {
            voters[voters_count] = @fromBackingInt(@intCast(id));
            voters_count += 1;
        } else if (learner) {
            learners[learners_count] = @fromBackingInt(@intCast(id));
            learners_count += 1;
        }
    }
    if (voters_count == 0) return .refused; // There is no such cluster.
    const target: types.Configuration = .{
        .voters = voters[0..voters_count],
        .voters_outgoing = &.{},
        .learners = learners[0..learners_count],
    };
    nodes[slot].driver.conf_change(io, &target) catch |err| switch (err) {
        error.ConfChangeNotLeader, error.ConfChangePending, error.ConfChangeLogFull => {
            return .refused;
        },
        else => |failure| return .{ .failed = .{ .slot = slot, .err = failure } },
    };
    return .accepted;
}
