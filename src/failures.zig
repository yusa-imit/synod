//! `synod_failures`: runs three servers as a group, and stops the one that leads again and again
//! while clients work. For the tests of programs that use synod (ADR-016).
//!
//!     PROGRAM-failures SERVER kill|freeze|cut|slow|power|stop [TURNS [OPTIONS...]]
//!
//! `kill` is `kill -9`, and the server starts again later. Now and then a second one goes with it,
//! or it stays away until it can only go on from the data of another one. `freeze` stops all of a
//! process in the middle of what it does, and lets it go on when another one leads: it still
//! believes that it does, and must not answer with what it knows. `cut` takes away the network
//! between it and the others, in one direction or in both, while clients still reach it. `slow` is
//! `kill` in a network where an answer takes longer than the leader waits before it asks again.
//! `power` cuts the power, of all three at once every other time: what no sync had brought to a
//! disk may be gone there. SERVER has to be a program that `power.run` runs then. `stop` tells
//! the server to end, as for an update: it should give its place to another one first, and the
//! test says how long nobody led.
//!
//! What a client is told has to be true from then on, whoever leads, and in the end all three have
//! the same data. `Program` says how to start a server and to ask it something. `Work` is what the
//! clients do, and how they notice that something is wrong:
//!
//!     fn init(cluster: *Cluster) Work
//!     fn deinit(work: *Work) void
//!     /// Before the clients start and before anything goes wrong.
//!     fn prepare(work: *Work) !void
//!     /// What client `number` of `clients_count` does while `Cluster.goes_on`.
//!     fn run(work: *Work, number: usize) !void
//!     /// Change more than the log holds, while one of the servers is away.
//!     fn fill(work: *Work) !void
//!     /// When all clients have ended. Whatever they were told is true.
//!     fn check(work: *Work) !void

const std = @import("std");
const cluster_mod = @import("failures/cluster.zig");
const say = cluster_mod.say;

pub const Cluster = cluster_mod.Cluster;
pub const Connection = @import("failures/connection.zig").Connection;
pub const Node = cluster_mod.Node;
pub const Numbers = @import("failures/numbers.zig").Numbers;
pub const Program = cluster_mod.Program;
pub const Start = cluster_mod.Start;
pub const Wire = @import("failures/wire.zig").Wire;
pub const nodes_count = cluster_mod.nodes_count;
pub const now_ms = cluster_mod.now_ms;
pub const patience_ms = cluster_mod.patience_ms;
pub const server_listen = cluster_mod.server_listen;
/// Needs the module `strata`, which whoever uses it adds to this one.
pub const power = @import("failures/power.zig");

const Io = std.Io;

/// How long everything takes from one server to another with `slow`.
const slow_ms = 20;
/// A power cut can also take what a server had made when it started for the first time, so there
/// are new servers after so many of them.
const power_cuts_max = 10;

pub const Failure = enum { kill, freeze, cut, slow, power, stop };

const Totals = struct { lasted_ms: u64 = 0, done_count: u64 = 0, leaderless_ms: u64 = 0 };

/// The main function of a test.
pub fn run(comptime Work: type, program: *const Program, init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.Usage;
    const failure = std.meta.stringToEnum(Failure, args[2]) orelse return error.Usage;
    const turns_count = if (args.len > 3) try std.fmt.parseInt(u32, args[3], 10) else 100;
    var totals: Totals = .{};
    var turns_left = turns_count;
    while (turns_left > 0) {
        const count = if (failure == .power) @min(turns_left, power_cuts_max) else turns_left;
        const trial: Trial = .{
            .init = init,
            .exe = args[1],
            .options = if (args.len > 4) args[4..] else &.{},
            .failure = failure,
            .turns_count = count,
        };
        try trial_run(Work, program, &trial, &totals);
        turns_left -= count;
    }
    say(init.io, "{t}: {d} turns in {d} s, {d} replies\n", .{
        failure, turns_count, totals.lasted_ms / 1000, totals.done_count,
    });
    if (failure == .stop and turns_count > 0) {
        say(init.io, "stop: another one led after {d} ms on average\n", .{
            totals.leaderless_ms / turns_count,
        });
    }
}

/// Three servers from their first start to their end.
const Trial = struct {
    init: std.process.Init,
    exe: []const u8,
    options: []const []const u8,
    failure: Failure,
    turns_count: u32,
};

fn trial_run(
    comptime Work: type,
    program: *const Program,
    trial: *const Trial,
    totals: *Totals,
) !void {
    const io = trial.init.io;
    const arena = trial.init.arena.allocator();
    var seed: u64 = undefined;
    io.random(std.mem.asBytes(&seed));
    var prng = std.Random.DefaultPrng.init(seed);

    const root = try std.fmt.allocPrint(arena, ".zig-cache/tmp/group-{x}", .{seed});
    const is_slow = trial.failure == .slow;
    const cluster = try arena.create(Cluster);
    cluster.* = .{
        .io = io,
        .gpa = trial.init.gpa,
        .program = program,
        .reply_timeout_ms = if (is_slow)
            program.reply_timeout_slow_ms
        else
            program.reply_timeout_ms,
    };
    try cluster.prepare(arena, trial.exe, trial.options, root);
    var wires: Io.Group = .init;
    defer wires.cancel(io);
    for (&cluster.wires, 0..) |*from, index| for (from, 0..) |*wire, other| {
        if (index == other) continue;
        if (is_slow) wire.delay_ms.store(slow_ms, .monotonic);
        try wires.concurrent(io, Wire.carry, .{wire});
    };
    for (&cluster.nodes) |*node| try cluster.start(node);
    defer for (&cluster.nodes) |*node| if (node.child != null) cluster.kill(node) catch {};
    errdefer say(io, "the data and logs of the servers stay in {s}\n", .{root});

    var work: Work = .init(cluster);
    defer work.deinit();
    try work.prepare();
    totals.lasted_ms += try turns_run(cluster, &work, trial, prng.random());
    try work.check();
    try same_check(cluster);
    totals.done_count += cluster.done_count.load(.monotonic);
    totals.leaderless_ms += cluster.leaderless_ms;
    for (&cluster.nodes) |*node| try cluster.kill(node);
    try Io.Dir.cwd().deleteTree(io, root);
}

/// Stops servers while the clients of `work` do what they do. Returns how long that took.
fn turns_run(cluster: *Cluster, work: anytype, trial: *const Trial, random: std.Random) !u64 {
    const io = cluster.io;
    const Work = @TypeOf(work.*);
    const client_run = struct {
        fn run(of: *Work, group: *Cluster, number: usize) anyerror!void {
            of.run(number) catch |err| {
                if (err != error.Canceled) {
                    say(group.io, "client {d}: {t}\n", .{ number, err });
                    group.stopping.store(true, .monotonic);
                }
                return err;
            };
        }
    }.run;
    var clients: [Work.clients_count]Io.Future(anyerror!void) = undefined;
    for (&clients, 0..) |*client, number| {
        client.* = try io.concurrent(client_run, .{ work, cluster, number });
    }
    const start_ms = now_ms(io);
    const result = turns_loop(cluster, work, trial, random);
    const lasted_ms = now_ms(io) - start_ms;
    result catch cluster.status_print();
    cluster.stopping.store(true, .monotonic);
    var failed: ?anyerror = null;
    for (&clients) |*client| client.await(io) catch |err| {
        failed = failed orelse err;
    };
    if (failed) |err| return err;
    try result;
    return lasted_ms;
}

fn turns_loop(cluster: *Cluster, work: anytype, trial: *const Trial, random: std.Random) !void {
    for (0..trial.turns_count) |turn| {
        if (!cluster.goes_on()) return;
        // Now and then the next leader is gone before it has done anything.
        const is_hasty = trial.failure == .cut and random.uintLessThan(u32, 3) == 0;
        try cluster.done_wait(if (is_hasty) 0 else random.uintLessThan(u64, 300));
        const leader = try cluster.leader_wait(null);
        switch (trial.failure) {
            .kill, .slow => try kill_turn(cluster, work, random, leader, turn),
            .freeze => try freeze_turn(cluster, random, leader),
            .cut => try cut_turn(cluster, random, leader),
            .power => try power_turn(cluster, work, random, leader, turn),
            .stop => try stop_turn(cluster, random, leader),
        }
    }
    try cluster.done_wait(500);
}

fn kill_turn(
    cluster: *Cluster,
    work: anytype,
    random: std.Random,
    leader: *Node,
    turn: usize,
) !void {
    try cluster.kill(leader);
    // Now and then another one with it, so that there is no majority for a while.
    const other = &cluster.nodes[leader.number % nodes_count];
    const is_both = turn % 10 == 9;
    if (is_both) try cluster.kill(other);
    const is_away = turn % 10 == 4;
    if (is_away) {
        try work.fill();
    } else if (random.boolean()) {
        try cluster.io.sleep(.fromMilliseconds(random.uintLessThan(u32, 600)), .awake);
    }
    try cluster.start(leader);
    if (is_both) try cluster.start(other);
    if (is_away) if (cluster.program.restored_wait) |wait| try wait(cluster, leader);
}

fn power_turn(
    cluster: *Cluster,
    work: anytype,
    random: std.Random,
    leader: *Node,
    turn: usize,
) !void {
    var nodes: [nodes_count]*Node = undefined;
    for (&nodes, 0..) |*node, index| {
        node.* = &cluster.nodes[(leader.number - 1 + index) % nodes_count];
    }
    const count = if (turn % 2 == 0) nodes_count else random.intRangeAtMost(usize, 1, 2);
    const victims = nodes[0..count];
    try cluster.power_cut(victims, random);
    if (turn % 10 == 5 and count == 1) try work.fill();
    for (victims) |node| try cluster.start(node);
    if (random.uintLessThan(u32, 3) > 0) return;
    // Once more, while they find out what they have.
    try cluster.io.sleep(.fromMilliseconds(random.uintLessThan(u32, 100)), .awake);
    try cluster.power_cut(victims, random);
    for (victims) |node| try cluster.start(node);
}

fn freeze_turn(cluster: *Cluster, random: std.Random, leader: *Node) !void {
    // Then the others cannot tell it at once that they have a new leader. If there is nothing for
    // it to write either, for which it would need them, it does not even suspect that. Whoever
    // only reads may be told something old now.
    const is_alone = random.boolean();
    if (is_alone) {
        cluster.avoided.store(leader.number, .monotonic);
        try cluster.io.sleep(.fromMilliseconds(20), .awake);
        cluster.cut(leader, true, true);
    }
    defer if (is_alone) {
        cluster.cut(leader, false, false);
        cluster.avoided.store(0, .monotonic);
    };
    try Cluster.signal(leader, .STOP);
    {
        errdefer Cluster.signal(leader, .CONT) catch {};
        _ = try cluster.leader_wait(leader);
        try cluster.done_wait(random.uintLessThan(u64, 200));
        // Somebody should have asked it something after others have been told something new.
        const pause_ms = random.uintLessThan(u32, cluster.reply_timeout_ms);
        try cluster.io.sleep(.fromMilliseconds(pause_ms), .awake);
    }
    try Cluster.signal(leader, .CONT);
    const half_ms = cluster.program.election_ms / 2;
    if (is_alone) try cluster.io.sleep(.fromMilliseconds(half_ms), .awake);
}

fn cut_turn(cluster: *Cluster, random: std.Random, leader: *Node) !void {
    const which = random.uintLessThan(u32, 3);
    cluster.cut(leader, which != 1, which != 2);
    defer cluster.cut(leader, false, false);
    _ = try cluster.leader_wait(leader);
    const is_hasty = random.uintLessThan(u32, 3) == 0;
    try cluster.done_wait(if (is_hasty) 0 else random.uintLessThan(u64, 200));
}

fn stop_turn(cluster: *Cluster, random: std.Random, leader: *Node) !void {
    const start_ms = now_ms(cluster.io);
    try Cluster.signal(leader, .TERM);
    _ = try cluster.leader_wait(leader);
    cluster.leaderless_ms += now_ms(cluster.io) - start_ms;
    try cluster.end_wait(leader);
    try cluster.done_wait(random.uintLessThan(u64, 200));
    try cluster.start(leader);
}

/// All servers have the same data, though two of them are a little behind.
fn same_check(cluster: *Cluster) !void {
    var arena_state: std.heap.ArenaAllocator = .init(cluster.gpa);
    defer arena_state.deinit();
    const start_ms = now_ms(cluster.io);
    while (true) {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const describe = cluster.program.describe;
        const want = try describe(cluster, arena, try cluster.leader_wait(null));
        const are_same = for (&cluster.nodes) |*node| {
            if (!std.mem.eql(u8, want, try describe(cluster, arena, node))) break false;
        } else true;
        if (are_same) return;
        if (now_ms(cluster.io) - start_ms > patience_ms) return error.ServersDiffer;
        try cluster.io.sleep(.fromMilliseconds(50), .awake);
    }
}

test {
    _ = @import("failures/numbers.zig");
    _ = @import("failures/connection.zig");
    _ = @import("failures/wire.zig");
    _ = @import("failures/wire_test.zig");
}
