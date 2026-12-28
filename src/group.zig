//! synod.group — The servers of a group: which ones there are, where, and how one comes or goes
//! (ADR-015).
//!
//! A program that is replicated by a `Host` has clients who want to know where the leader is, and
//! somebody who puts a new server in the place of a broken one. For both the servers have to agree
//! on who they are. So the list of them (`Nodes`) is a part of the program's data: it goes into the
//! log and into snapshots like the rest. This is what a program does with that list:
//!
//!     // The leader, when somebody asks for a change.
//!     var nodes = try group.with_node(&node);       // Or `without_node(id)`.
//!     // Put `nodes.record(&buffer)` into the log.
//!
//!     // Every server, when it applies that record, or gets a snapshot with another list.
//!     try group.follow(nodes);
//!
//! `follow` tells the host of which nodes the cluster should consist, and the transport where they
//! are. A server that is to go stays in the list until the others do without it, so that it hears
//! of that. Now and then the leader asks `without_gone` whether it can be forgotten.
//!
//! Nothing here is locked. The program calls all of it with the lock of its application held.
//!
//! Allocation: the list, whenever it changes.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const host_module = @import("host.zig");
const nodes_module = @import("group/nodes.zig");
const raft = @import("raft.zig");
const tcp = @import("tcp.zig");
const types = @import("types.zig");

const Configuration = types.Configuration;
const Host = host_module.Host;
const NodeId = types.NodeId;

pub const Node = nodes_module.Node;
pub const Nodes = nodes_module.Nodes;
pub const nodes_max = nodes_module.nodes_max;

pub fn node_id(id: u32) NodeId {
    assert(id != 0);
    return @fromBackingInt(@as(u64, id));
}

pub const FirstError = error{
    /// The list does not have this server.
    NodeMissing,
    /// Another server than this one is to come later, or one is to go.
    NodeNotMember,
    /// All are to come later.
    NoMember,
};

/// Whether server `id` can start with a list that somebody has written: all the others are in the
/// group, and this one is, or is to come into it later. Returns this one.
pub fn first_check(nodes: *const Nodes, id: u32) FirstError!*const Node {
    const own = nodes.find(id) orelse return error.NodeMissing;
    const joining_count = nodes.count(.joining);
    if (joining_count > @intFromBool(own.state == .joining)) return error.NodeNotMember;
    if (nodes.count(.leaving) > 0) return error.NodeNotMember;
    if (nodes.count(.member) == 0) return error.NoMember;
    return own;
}

/// The configuration for `Host.init`. It borrows `buffer`.
pub fn first_configuration(nodes: *const Nodes, buffer: *[nodes_max]NodeId) Configuration {
    return .{
        .voters = members_of(nodes, buffer),
        .voters_outgoing = &.{},
        .learners = &.{},
    };
}

/// Ascending, as the list is.
fn members_of(nodes: *const Nodes, buffer: *[nodes_max]NodeId) []const NodeId {
    var len: usize = 0;
    for (nodes.all()) |*node| {
        if (node.state != .member) continue;
        buffer[len] = node_id(node.id);
        len += 1;
    }
    assert(len > 0);
    return buffer[0..len];
}

pub const RememberError = error{
    /// The log belongs to a server with another number.
    AnotherNode,
    /// The file is damaged.
    InvalidNodes,
    TooManyNodes,
    OutOfMemory,
    FirstNodesFailed,
} || Io.Cancelable;

const first_name = "server";
const first_name_new = "server.tmp";

/// The list with which server `id` started for the first time, as a file in `dir` says, which was
/// opened to be iterated. If there is none this is the first time, and `nodes` is written there.
/// What the user says later does not count: it would make a group of its own out of some of the
/// servers.
pub fn first_nodes(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    id: u32,
    nodes: *const Nodes,
) RememberError!Nodes {
    var buffer: [16 + Nodes.record_len_max]u8 = undefined;
    const found = dir.readFile(io, first_name, &buffer) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.FileNotFound => {
            var record: [Nodes.record_len_max]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "{d} {s}", .{
                id, nodes.record(&record),
            }) catch unreachable; // proof: a number has at most 10 digits.
            first_write(io, dir, text) catch |write_err| return switch (write_err) {
                error.Canceled => error.Canceled,
                else => error.FirstNodesFailed,
            };
            return nodes.clone(gpa);
        },
        else => return error.FirstNodesFailed,
    };
    const space = std.mem.findScalar(u8, found, ' ') orelse return error.InvalidNodes;
    const known = std.fmt.parseInt(u32, found[0..space], 10) catch return error.InvalidNodes;
    if (known != id) return error.AnotherNode;
    return Nodes.parse_record(gpa, found[space + 1 ..]);
}

fn first_write(io: Io, dir: Io.Dir, text: []const u8) !void {
    {
        const file = try dir.createFile(io, first_name_new, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, text);
        try file.sync(io);
    }
    try dir.rename(first_name_new, dir, first_name, io);
    if (@import("builtin").os.tag == .windows) return;
    const itself: Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    try itself.sync(io);
}

/// What the group knows of one of its servers.
pub const Membership = enum {
    /// It has a vote, and the group can go on with it in the place of another one.
    voter,
    /// It gets the data, and becomes a voter when it has caught up. That takes the majority of
    /// those that were there before: until it is one, none of them can go for its sake.
    joining,
    /// The others are about to do without it.
    leaving,
};

/// Another server, as the one that leads sees it.
pub const Other = struct {
    node: *const Node,
    /// How much of the log it has on its disk.
    matched_index: u64,
    silent_ms: u64,
    /// Whether it has said something within an election timeout.
    is_there: bool,
};

pub const OthersBuffer = [nodes_max]Other;

pub const ChangeError = error{
    /// The number 0.
    InvalidNumber,
    /// Another server leads.
    NotLeader,
    TooManyNodes,
    /// Another server has that address.
    AddressTaken,
    /// No new server gets this number: some server had it, or a higher one, before.
    NumberUsed,
    /// It is on its way out.
    NodeLeaving,
    UnknownNode,
    /// Without it, most of the ones that stay would not be there.
    NoMajority,
    OutOfMemory,
};

pub const Group = struct {
    gpa: Allocator,
    id: u32,
    host: *Host,
    transport: *tcp.Transport,
    /// The servers, as the data says.
    nodes: Nodes,
    /// Where this server is, if the list does not have it any more. It borrows from the caller.
    first: *const Node,

    /// `first` is this server in the list that it was started with. The host and the transport stay
    /// where they are, and get to know `nodes`, which are copied.
    ///
    /// The host need not be made yet, but its application can call `follow` as soon as it is.
    pub fn init(
        group: *Group,
        gpa: Allocator,
        host: *Host,
        transport: *tcp.Transport,
        nodes: *const Nodes,
        first: *const Node,
    ) FollowError!void {
        assert(first.id != 0);
        group.* = .{
            .gpa = gpa,
            .id = first.id,
            .host = host,
            .transport = transport,
            .nodes = try nodes.clone(gpa),
            .first = first,
        };
        errdefer group.nodes.deinit(gpa);
        try group.reach(null);
    }

    pub fn deinit(group: *Group) void {
        group.nodes.deinit(group.gpa);
        group.* = undefined;
    }

    pub const FollowError = tcp.Transport.PeerError || Io.net.HostName.ValidateError ||
        error{OutOfMemory};

    /// The list is `nodes` from now on, also after an error. It belongs to the group then.
    /// Precondition: the host is made, or is just being made.
    pub fn follow(group: *Group, nodes: Nodes) FollowError!void {
        var before = group.nodes;
        defer before.deinit(group.gpa);
        group.nodes = nodes;
        group.tell_host();
        try group.reach(&before);
    }

    /// Tells the host of which nodes the cluster should consist. `follow` does, and whoever makes
    /// the host after `init`.
    pub fn tell_host(group: *Group) void {
        var buffer: [nodes_max]NodeId = undefined;
        group.host.members_want(members_of(&group.nodes, &buffer));
    }

    /// Tells the transport where the others are.
    fn reach(group: *Group, before: ?*const Nodes) FollowError!void {
        if (before) |old| for (old.all()) |*node| {
            if (node.id == group.id or group.nodes.find(node.id) != null) continue;
            group.transport.peer_remove(node_id(node.id));
        };
        for (group.nodes.all()) |*node| {
            if (node.id == group.id) continue;
            const known = if (before) |old| old.find(node.id) else null;
            // To say so once more would end the connection.
            if (known != null and known.?.is_at(node)) continue;
            try group.transport.peer_set(node_id(node.id), try address_of(node));
        }
    }

    fn address_of(node: *const Node) Io.net.HostName.ValidateError!tcp.Address {
        if (Io.net.IpAddress.parse(node.host, node.group_port)) |address| {
            return .{ .ip = address };
        } else |_| {}
        const host = try Io.net.HostName.init(node.host);
        return .{ .name = .{ .host = host, .port = node.group_port } };
    }

    // ---- what the group knows ------------------------------------------------------------------

    /// This server, also if it is not in the group any more.
    pub fn own(group: *const Group) *const Node {
        return group.nodes.find(group.id) orelse group.first;
    }

    /// The server that leads, if this one knows of any.
    pub fn leader(group: *const Group) ?*const Node {
        return group.nodes.find(@backingInt(group.host.leadership().leader));
    }

    pub fn membership_of(group: *const Group, node: *const Node) Membership {
        if (node.state == .leaving) return .leaving;
        var buffer: host_module.MembersBuffer = undefined;
        const now = group.host.members_now(&buffer);
        const id = node_id(node.id);
        const is_voter = std.mem.findScalar(NodeId, now.voters_settled, id) != null;
        return if (is_voter) .voter else .joining;
    }

    /// The other servers, or none if this one does not lead.
    pub fn others(group: *const Group, buffer: *OthersBuffer) []Other {
        var peers_buffer: [raft.peers_max]raft.Peer = undefined;
        const options = &group.host.options;
        var count: usize = 0;
        for (group.host.peers_progress(&peers_buffer)) |*peer| {
            const node = group.nodes.find(@backingInt(peer.id)) orelse continue;
            buffer[count] = .{
                .node = node,
                .matched_index = @backingInt(peer.matched),
                .silent_ms = peer.silent_ticks * options.tick_ms,
                .is_there = peer.silent_ticks < options.raft.election_ticks,
            };
            count += 1;
        }
        return buffer[0..count];
    }

    // ---- changes: the list to put into the log -------------------------------------------------

    /// With a server more, or if it is there already, with its new address. It has a vote when it
    /// has caught up: whoever leads sees to that. The caller frees the list.
    pub fn with_node(group: *const Group, new: *const Node) ChangeError!Nodes {
        assert(new.state == .member);
        if (new.id == 0) return error.InvalidNumber;
        if (!group.host.leads()) return error.NotLeader;
        const nodes = &group.nodes;
        for (nodes.all()) |*node| {
            if (node.id == new.id or !std.mem.eql(u8, node.host, new.host)) continue;
            const is_same = node.port == new.port or node.group_port == new.group_port;
            if (is_same) return error.AddressTaken;
        }
        // The host of `new` may be anywhere, so the list that is returned is a copy of this one.
        var next = nodes.*;
        if (nodes.find(new.id)) |known| {
            if (known.state == .leaving) return error.NodeLeaving;
            for (next.buffer[0..next.len]) |*node| if (node.id == new.id) {
                node.* = new.*;
            };
        } else {
            if (new.id <= next.id_last) return error.NumberUsed;
            if (next.len == nodes_max) return error.TooManyNodes;
            next.buffer[next.len] = new.*;
            next.len += 1;
            next.id_last = new.id;
        }
        return next.clone(group.gpa);
    }

    /// Without server `id`, which can be the one that leads. It stays in the list until the others
    /// do without it. The caller frees the list.
    pub fn without_node(group: *const Group, id: u32) ChangeError!Nodes {
        if (!group.host.leads()) return error.NotLeader;
        const known = group.nodes.find(id) orelse return error.UnknownNode;
        if (known.state == .leaving) return error.NodeLeaving;
        if (!group.has_majority_without(id)) return error.NoMajority;
        var next = group.nodes;
        for (next.buffer[0..next.len]) |*node| if (node.id == id) {
            node.state = .leaving;
        };
        return next.clone(group.gpa);
    }

    /// Whether most of the voters that would stay are there now.
    fn has_majority_without(group: *const Group, id: u32) bool {
        var others_buffer: OthersBuffer = undefined;
        const others_now = group.others(&others_buffer);
        var voters_count: usize = 0;
        var there_count: usize = 0;
        for (group.nodes.all()) |*node| {
            if (node.id == id or group.membership_of(node) != .voter) continue;
            voters_count += 1;
            const is_there = for (others_now) |*other| {
                if (other.node == node) break other.is_there;
            } else node.id == group.id;
            there_count += @intFromBool(is_there);
        }
        return there_count > voters_count / 2;
    }

    /// Without the servers that were to go and that the others do without by now, or null if there
    /// are none. For the leader, now and then. The caller frees the list.
    pub fn without_gone(group: *const Group) error{OutOfMemory}!?Nodes {
        if (group.nodes.count(.leaving) == 0 or !group.host.leads()) return null;
        var buffer: host_module.MembersBuffer = undefined;
        const now = group.host.members_now(&buffer);
        if (!now.is_settled) return null;
        const configuration = &now.configuration;
        var next = group.nodes;
        next.len = 0;
        for (group.nodes.all()) |*node| {
            const id = node_id(node.id);
            const is_gone = node.state == .leaving and
                std.mem.findScalar(NodeId, configuration.voters, id) == null and
                std.mem.findScalar(NodeId, configuration.learners, id) == null;
            if (is_gone) continue;
            next.buffer[next.len] = node.*;
            next.len += 1;
        }
        if (next.len == group.nodes.len) return null;
        return try next.clone(group.gpa);
    }
};

test {
    _ = nodes_module;
    _ = @import("group_test.zig");
}
