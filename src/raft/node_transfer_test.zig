//! Tests for `transfer.zig` (Raft thesis §3.10, ADR-018): whom a leader tells to lead in its
//! place, and what a node does that is told to.
//!
//! Every step is followed by `check_invariants()` and an effect-order check.

const std = @import("std");
const testing = std.testing;
const fixtures = @import("fixtures.zig");
const node_module = @import("node.zig");
const types = @import("../types.zig");

const Effects = node_module.Effects;
const Message = types.Message;
const NodeId = types.NodeId;
const Rig = fixtures.Rig;
const Role = node_module.Role;

const config = fixtures.config;
const idx = fixtures.idx;
const node_id = fixtures.node_id;
const term = fixtures.term;

const low: u64 = 0; // Election timeout: 10 ticks.

const fresh = fixtures.restore_of(fixtures.hard_state_of(0, 0, 0), &.{});
/// Term 3, log terms 1, 2, 3.
const logged = fixtures.restore_of(fixtures.hard_state_of(3, 0, 0), &fixtures.base_entries);

fn timeout_now(from: u64, to: u64, term_value: u64, last: u64) Message {
    return .{ .timeout_now = .{
        .header = fixtures.header_of(from, to, term_value),
        .last_log_index = idx(last),
    } };
}

/// Whom the leader tells, or null if nobody. It must do nothing else.
fn told(rig: *Rig) !?NodeId {
    const effects = try fixtures.step_checked(rig, .hand_over);
    try testing.expectEqual(Role.leader, rig.node.status().role);
    if (effects.items.len == 0) return null;
    try testing.expectEqual(@as(usize, 1), effects.items.len);
    const request = effects.items[0].send.timeout_now;
    try testing.expectEqual(rig.node.status().term, request.header.term);
    try testing.expectEqual(rig.node.status().last_index, request.last_log_index);
    try testing.expectEqual(node_id(1), request.header.from);
    return request.header.to;
}

test "transfer: a leader tells a voter that has the whole log, and nobody before there is one" {
    var rig: Rig = undefined;
    try rig.init_fixed(testing.allocator, config, &fresh, low);
    defer rig.deinit(testing.allocator);
    // Nothing happens at a node that does not lead.
    const none = try fixtures.step_checked(&rig, .hand_over);
    try testing.expectEqual(@as(usize, 0), none.items.len);

    const first = try fixtures.elect_checked(&rig, &.{ 2, 3 });
    const to_3 = try fixtures.append_to(first, 3);
    try testing.expectEqual(null, try told(&rig));
    _ = try fixtures.accept(&rig, to_3);
    try testing.expectEqual(node_id(3), (try told(&rig)).?);

    // What it proposes then, node 3 does not have yet.
    const effects = try fixtures.step_checked(&rig, .{ .propose = "x" });
    const more = try fixtures.append_to(effects, 3);
    try testing.expectEqual(null, try told(&rig));
    _ = try fixtures.accept(&rig, more);
    try testing.expectEqual(node_id(3), (try told(&rig)).?);
}

test "transfer: of two that have the whole log the one that was heard from last is told" {
    var rig: Rig = undefined;
    try rig.init_fixed(testing.allocator, config, &fresh, low);
    defer rig.deinit(testing.allocator);
    const first = try fixtures.elect_checked(&rig, &.{ 2, 3 });
    _ = try fixtures.accept_each(&rig, first, &.{ 2, 3 });
    var trace: fixtures.Trace = .{};
    try fixtures.drive(&rig, &.{3}, 5, &trace);
    try testing.expectEqual(node_id(3), (try told(&rig)).?);
    // Node 3 falls silent, and is not told once it may be gone.
    try fixtures.drive(&rig, &.{2}, config.election_ticks, &trace);
    try testing.expectEqual(node_id(2), (try told(&rig)).?);
}

test "transfer: a learner is never told" {
    var rig: Rig = undefined;
    const configuration: types.Configuration = .{
        .voters = &.{ node_id(1), node_id(2) },
        .voters_outgoing = &.{},
        .learners = &.{node_id(3)},
    };
    const restore = fixtures.restore_with(configuration, fixtures.hard_state_of(0, 0, 0), &.{});
    try rig.init_fixed(testing.allocator, config, &restore, low);
    defer rig.deinit(testing.allocator);
    const first = try fixtures.elect_checked(&rig, &.{2});
    const to_2 = try fixtures.append_to(first, 2);
    _ = try fixtures.accept(&rig, try fixtures.append_to(first, 3));
    try testing.expectEqual(null, try told(&rig));
    _ = try fixtures.accept(&rig, to_2);
    try testing.expectEqual(node_id(2), (try told(&rig)).?);
}

test "transfer: a node that its leader tells to lead asks for votes at once" {
    var rig: Rig = undefined;
    try rig.init_fixed(testing.allocator, config, &logged, low);
    defer rig.deinit(testing.allocator);
    // It knows of no leader yet, so this can be from anybody.
    const early = timeout_now(2, 1, 3, 3);
    try testing.expectEqual(@as(usize, 0), (try fixtures.receive_checked(&rig, &early)).items.len);
    const heartbeat = fixtures.heartbeat(2, 1, 3);
    _ = try fixtures.receive_checked(&rig, &heartbeat);
    try testing.expectEqual(node_id(2), rig.node.status().leader);

    // From a node that does not lead, of an earlier term, or for a longer log.
    for ([_]Message{
        timeout_now(3, 1, 3, 3),
        timeout_now(2, 1, 2, 3),
        timeout_now(2, 1, 3, 4),
    }) |message| {
        const ignored = try fixtures.receive_checked(&rig, &message);
        try testing.expectEqual(@as(usize, 0), ignored.items.len);
        try testing.expectEqual(Role.follower, rig.node.status().role);
    }

    const effects = try fixtures.receive_checked(&rig, &early);
    try testing.expectEqual(Role.candidate, rig.node.status().role);
    try testing.expectEqual(term(4), rig.node.status().term);
    try testing.expectEqual(node_id(1), effects.items[0].save_hard_state.vote);
    try testing.expectEqual(@as(u32, 2), fixtures.count_effects(effects, .send));
    for (effects.items[1..3]) |effect| {
        const request = effect.send.request_vote; // No pre-vote: they still hear from node 2.
        try testing.expectEqual(term(4), request.header.term);
        try testing.expectEqual(idx(3), request.last_log_index);
    }
    // To be told again changes nothing, and one vote makes it the leader.
    try testing.expectEqual(@as(usize, 0), (try fixtures.receive_checked(&rig, &early)).items.len);
    const grant = fixtures.vote_response(2, 1, 4, true);
    _ = try fixtures.receive_checked(&rig, &grant);
    try testing.expectEqual(Role.leader, rig.node.status().role);
}

test "transfer: the leader of a later term is believed that there is one, and nothing more" {
    var rig: Rig = undefined;
    try rig.init_fixed(testing.allocator, config, &logged, low);
    defer rig.deinit(testing.allocator);
    const heartbeat = fixtures.heartbeat(2, 1, 3);
    _ = try fixtures.receive_checked(&rig, &heartbeat);
    const later = timeout_now(3, 1, 5, 3);
    const effects = try fixtures.receive_checked(&rig, &later);
    try testing.expectEqual(term(5), (try fixtures.only_hard_state(effects)).term);
    try testing.expectEqual(Role.follower, rig.node.status().role);
    try testing.expectEqual(NodeId.none, rig.node.status().leader);
}

test "transfer: a learner that is told to lead does not" {
    var rig: Rig = undefined;
    const configuration: types.Configuration = .{
        .voters = &.{ node_id(2), node_id(3) },
        .voters_outgoing = &.{},
        .learners = &.{node_id(1)},
    };
    const restore = fixtures.restore_with(configuration, fixtures.hard_state_of(3, 0, 0), &.{});
    try rig.init_fixed(testing.allocator, config, &restore, low);
    defer rig.deinit(testing.allocator);
    const heartbeat = fixtures.heartbeat(2, 1, 3);
    _ = try fixtures.receive_checked(&rig, &heartbeat);
    const message = timeout_now(2, 1, 3, 0);
    const effects = try fixtures.receive_checked(&rig, &message);
    try testing.expectEqual(@as(usize, 0), effects.items.len);
    try testing.expectEqual(Role.follower, rig.node.status().role);
}
