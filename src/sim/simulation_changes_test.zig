//! Tests for membership changes, ReadIndex reads and `settle` in `sim/simulation.zig` (plan 005
//! item 10). The seed sweep (`tools/sim.zig`) runs all of them together with crashes, partitions
//! and snapshots; these are the single steps, on a healthy network.
//!
//! Allocation: `std.testing.allocator` and `std.testing.io` throughout; a leak fails the test.

const std = @import("std");
const testing = std.testing;
const fx = @import("fixtures.zig");
const simulation_module = @import("simulation.zig");
const types = @import("../types.zig");

const NodeId = types.NodeId;
const Options = simulation_module.Options;
const Report = simulation_module.Report;
const Simulation = simulation_module.Simulation;

const io = testing.io;
const gpa = testing.allocator;

fn ids(comptime values: []const u64) [values.len]NodeId {
    var result: [values.len]NodeId = undefined;
    for (&result, values) |*id, value| id.* = @fromBackingInt(value);
    return result;
}

const id1 = ids(&.{1});
const id2 = ids(&.{2});
const ids23 = ids(&.{ 2, 3 });
const ids123 = ids(&.{ 1, 2, 3 });

fn target_of(voters: []const NodeId, learners: []const NodeId) types.Configuration {
    return .{ .voters = voters, .voters_outgoing = &.{}, .learners = learners };
}

/// Three healthy nodes of which `voters_first` vote. No change is asked for but by the test.
fn members(seed: u64, voters_first: u8) Options {
    var options = fx.sim_quiet(seed, 3);
    options.reconfigure(1, voters_first);
    options.changes.interval_ms_max = 0;
    return options;
}

/// The slot of the node that leads after a second.
fn leader_of(simulation: *Simulation) !u8 {
    try simulation.run_until(io, 1_000);
    for (0..3) |slot| {
        const status = simulation.status(@intCast(slot)) orelse continue;
        if (status.role == .leader) return @intCast(slot);
    }
    return error.TestUnexpectedResult;
}

fn expect_members(simulation: *Simulation, slot: u8, target: types.Configuration) !void {
    const current = simulation.nodes[slot].driver.node.configuration_current();
    try testing.expectEqualSlices(NodeId, target.voters, current.voters);
    try testing.expectEqualSlices(NodeId, target.voters_outgoing, current.voters_outgoing);
    try testing.expectEqualSlices(NodeId, target.learners, current.learners);
}

test "changes: two nodes join a lone voter that they have never heard of" {
    const options = members(1, 1);
    var simulation: Simulation = undefined;
    try simulation.init(io, gpa, &options);
    defer simulation.deinit(io, gpa);
    try testing.expectEqual(@as(u8, 0), try leader_of(&simulation)); // The only voter.
    try testing.expectEqual(types.Index.zero, simulation.status(1).?.last_index);

    const target = target_of(&ids123, &.{});
    try simulation.nodes[0].driver.conf_change(io, &target);
    try simulation.settle(io, 5_000);
    for (0..3) |slot| {
        try expect_members(&simulation, @intCast(slot), target);
        const applied = simulation.status(@intCast(slot)).?.applied_index;
        try testing.expectEqual(simulation.status(0).?.last_index, applied);
    }
}

test "changes: a leader that a change leaves out steps down, and the others go on without it" {
    const options = members(2, 3);
    var simulation: Simulation = undefined;
    try simulation.init(io, gpa, &options);
    defer simulation.deinit(io, gpa);
    const old = try leader_of(&simulation);
    var rest: [2]NodeId = undefined;
    var count: usize = 0;
    for (ids123, 0..) |id, slot| {
        if (slot == old) continue;
        rest[count] = id;
        count += 1;
    }
    const target = target_of(&rest, &.{});
    try simulation.nodes[old].driver.conf_change(io, &target);
    try simulation.settle(io, 5_000);
    try testing.expect(simulation.status(old).?.role != .leader);
    for (rest) |id| try expect_members(&simulation, @intCast(@backingInt(id) - 1), target);
}

test "changes: a node that does not lead refuses a change, and so does one that makes another" {
    const options = members(3, 3);
    var simulation: Simulation = undefined;
    try simulation.init(io, gpa, &options);
    defer simulation.deinit(io, gpa);
    const leader = try leader_of(&simulation);
    const target = target_of(&ids23, &id1);
    const other = &simulation.nodes[(leader + 1) % 3].driver;
    try testing.expectError(error.ConfChangeNotLeader, other.conf_change(io, &target));
    const driver = &simulation.nodes[leader].driver;
    try driver.conf_change(io, &target);
    try testing.expectError(error.ConfChangePending, driver.conf_change(io, &target));
}

test "settle: a cluster that hears nothing has no leader" {
    var options = members(4, 3);
    options.network.loss_percent = 100;
    var simulation: Simulation = undefined;
    try simulation.init(io, gpa, &options);
    defer simulation.deinit(io, gpa);
    try testing.expectError(error.NoLeader, simulation.settle(io, 2_000));
}

test "settle: a member that the leader cannot reach is behind" {
    var options = members(5, 1);
    options.network.loss_percent = 100;
    var simulation: Simulation = undefined;
    try simulation.init(io, gpa, &options);
    defer simulation.deinit(io, gpa);
    _ = try leader_of(&simulation);
    try simulation.settle(io, 1_000); // Nobody else is a member.

    const target = target_of(&id1, &id2);
    try simulation.nodes[0].driver.conf_change(io, &target);
    try testing.expectError(error.MemberBehind, simulation.settle(io, 2_000));
}

test "cut: a leader that nobody hears stops leading, and nothing it was given is lost silently" {
    const options = members(8, 3);
    var simulation: Simulation = undefined;
    try simulation.init(io, gpa, &options);
    defer simulation.deinit(io, gpa);
    const leader = try leader_of(&simulation);
    fx.isolate(&simulation, 3, leader);
    const driver = &simulation.nodes[leader].driver;
    const lost = try driver.propose(io, "x"); // It cannot know yet.
    try testing.expectEqual(simulation.status(leader).?.last_index, lost.index);

    // An election timeout is 10 ticks of 10 ms, an answer takes 10 ms at most.
    try simulation.run_until(io, simulation.virtual_clock.time_ms + 130);
    const status = simulation.status(leader).?;
    try testing.expect(status.role != .leader);
    try testing.expectEqual(lost.term, status.term);
    try testing.expectError(error.ProposeNotLeader, driver.propose(io, "y"));

    // The others go on, and what they put there instead has another term.
    try simulation.settle(io, 5_000);
    const node = &simulation.nodes[leader].driver.node;
    try testing.expect(node.status().commit_index.order(lost.index) != .lt);
    try testing.expect(try node.log.term_at(lost.index) != lost.term);
}

test "reads: a get by ReadIndex is answered and leaves no entry in the log" {
    var options = fx.sim_quiet(6, 3);
    options.workload = .{
        .clients_count = 3,
        .keys_count = 2,
        .put_percent = 0,
        .op_interval_ms_max = 40,
        .fault = .none,
        .reads = .index,
    };
    var report: Report = undefined;
    const stats = try simulation_module.run_seed(io, gpa, &options, 3_000, &report);
    try testing.expect(stats.workload.ops_completed > 20);
    // The first entry of each leader's term, and nothing for the reads.
    try testing.expectEqual(@as(u64, stats.leader_terms), stats.committed_max);
}

test "reads and changes: two runs of one seed are the same run" {
    var options = fx.sim_quiet(7, 3);
    options.workload = .{
        .clients_count = 3,
        .keys_count = 2,
        .put_percent = 50,
        .op_interval_ms_max = 100,
        .fault = .none,
        .reads = .index,
    };
    options.compact(16, 4);
    options.reconfigure(300, 2);
    options.settle_ms_max = 5_000;
    var report: Report = undefined;
    const first = try simulation_module.run_seed(io, gpa, &options, 4_000, &report);
    const second = try simulation_module.run_seed(io, gpa, &options, 4_000, &report);
    try testing.expectEqual(first, second);
    try testing.expect(first.changes > 0);
    try testing.expect(first.workload.ops_completed > 0);
}
