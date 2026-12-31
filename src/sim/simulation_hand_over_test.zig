//! Tests for leaders that give their place away (`Driver.hand_over`, ADR-018) in a simulated
//! cluster.
//!
//! Allocation: `std.testing.allocator` and `std.testing.io` throughout; a leak fails the test.

const std = @import("std");
const testing = std.testing;
const fx = @import("fixtures.zig");
const simulation_module = @import("simulation.zig");

const Options = simulation_module.Options;
const Report = simulation_module.Report;
const Simulation = simulation_module.Simulation;

const io = testing.io;
const gpa = testing.allocator;

/// The slot of the only node that leads, or null.
fn leader_of(simulation: *Simulation) ?u8 {
    var found: ?u8 = null;
    for (0..simulation.options.nodes_count) |slot| {
        const status = simulation.status(@intCast(slot)) orelse continue;
        if (status.role != .leader) continue;
        if (found != null) return null;
        found = @intCast(slot);
    }
    return found;
}

test "hand over: another node leads long before an election timeout" {
    for (0..20) |seed| {
        var options = fx.sim_quiet(seed, if (seed % 2 == 0) 3 else 5);
        var simulation: Simulation = undefined;
        try simulation.init(io, gpa, &options);
        defer simulation.deinit(io, gpa);
        try simulation.run_until(io, 1_000);
        const old = leader_of(&simulation) orelse return error.TestUnexpectedResult;
        const term = simulation.status(old).?.term;
        // The first heartbeat round has told it by now that the others have its first entry.
        try testing.expect(try simulation.nodes[old].driver.hand_over(io));
        // Three messages one after the other, each of which takes 10 ms at most.
        const election_ms = options.tick_ms * options.raft.election_ticks;
        try testing.expectEqual(100, election_ms);
        try simulation.run_until(io, 1_000 + 30);
        const new = leader_of(&simulation) orelse return error.TestUnexpectedResult;
        try testing.expect(new != old);
        try testing.expectEqual(@backingInt(term) + 1, @backingInt(simulation.status(new).?.term));
        try testing.expect(!try simulation.nodes[old].driver.hand_over(io));
    }
}

test "hand over: again and again, with crashes, cuts and changes of the members" {
    var hand_overs: u64 = 0;
    for (0..12) |seed| {
        var options = Options.sweep(seed);
        options.hand_over_interval_ms_max = 200;
        options.faults = .{
            .crash_percent = 30,
            .torn_percent = 30,
            .down_ms_max = 300,
            .partition_percent = 30,
            .partition_ms_max = 300,
            .fault_interval_ms_max = 200,
        };
        var report: Report = undefined;
        const stats = try simulation_module.run_seed(io, gpa, &options, 5_000, &report);
        hand_overs += stats.hand_overs;
    }
    try testing.expect(hand_overs > 50);
}
