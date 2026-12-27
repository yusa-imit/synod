//! synod.tcp.hello — The first bytes on a connection between two nodes (ADR-011).
//!
//! A connection carries messages or a file one way, from the node that made it. That node begins
//! with a hello, and the other answers with one byte before anything else goes over it:
//!
//!      0  magic     8 bytes, "synodtcp"
//!      8  version   u32, `version`
//!     12  kind      u32, `Kind`
//!     16  cluster   u64
//!     24  from      u64
//!     32  to        u64
//!
//! So a node that has been given a wrong address, or the address of another cluster, learns it
//! at once, and no message ever goes to the wrong one.
//!
//! Allocation: none.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../types.zig");

const NodeId = types.NodeId;

pub const size: u32 = 40;
/// Of the hello, the pings and the answers to them. That of the messages is in each of them.
pub const version: u32 = 1;
const magic = "synodtcp";

/// What comes after the hello: frames (`link.zig`), or one file (`file.zig`).
pub const Kind = enum(u32) { messages = 0, file = 1 };

pub const Hello = struct {
    cluster: u64,
    from: NodeId,
    to: NodeId,
    kind: Kind,
};

/// The byte that answers a hello.
pub const Answer = enum(u8) {
    accepted = 1,
    /// The other side speaks another version, or it is no node at all.
    version = 2,
    /// It belongs to another cluster.
    cluster = 3,
    /// It is not the node that was asked for.
    node = 4,
};

pub fn encode(hello: *const Hello) [size]u8 {
    assert(hello.from != .none);
    assert(hello.to != .none);
    var bytes: [size]u8 = @splat(0);
    @memcpy(bytes[0..magic.len], magic);
    std.mem.writeInt(u32, bytes[8..12], version, .little);
    std.mem.writeInt(u32, bytes[12..16], @backingInt(hello.kind), .little);
    std.mem.writeInt(u64, bytes[16..24], hello.cluster, .little);
    std.mem.writeInt(u64, bytes[24..32], @backingInt(hello.from), .little);
    std.mem.writeInt(u64, bytes[32..40], @backingInt(hello.to), .little);
    return bytes;
}

/// Null if the bytes are not a hello of this version.
pub fn decode(bytes: *const [size]u8) ?Hello {
    if (!std.mem.eql(u8, bytes[0..magic.len], magic)) return null;
    if (std.mem.readInt(u32, bytes[8..12], .little) != version) return null;
    const kind = std.enums.fromInt(Kind, std.mem.readInt(u32, bytes[12..16], .little)) orelse
        return null;
    return .{
        .kind = kind,
        .cluster = std.mem.readInt(u64, bytes[16..24], .little),
        .from = @fromBackingInt(std.mem.readInt(u64, bytes[24..32], .little)),
        .to = @fromBackingInt(std.mem.readInt(u64, bytes[32..40], .little)),
    };
}

/// What the node `self` of `cluster` answers to `bytes`.
pub fn answer(bytes: *const [size]u8, cluster: u64, self: NodeId) Answer {
    assert(self != .none);
    const hello = decode(bytes) orelse return .version;
    if (hello.cluster != cluster) return .cluster;
    if (hello.to != self) return .node;
    if (hello.from == .none or hello.from == self) return .node;
    return .accepted;
}

test "hello: comes back as it was, and anything else is refused" {
    const testing = std.testing;
    const hello: Hello = .{
        .cluster = 7,
        .from = @fromBackingInt(1),
        .to = @fromBackingInt(2),
        .kind = .file,
    };
    const bytes = encode(&hello);
    try testing.expectEqualDeep(@as(?Hello, hello), decode(&bytes));
    const two: NodeId = @fromBackingInt(2);
    try testing.expectEqual(Answer.accepted, answer(&bytes, 7, two));
    try testing.expectEqual(Answer.cluster, answer(&bytes, 8, two));
    try testing.expectEqual(Answer.node, answer(&bytes, 7, @fromBackingInt(3)));
    // Its own address among those of the others.
    try testing.expectEqual(Answer.node, answer(&bytes, 7, @fromBackingInt(1)));
    for (0..16) |at| {
        var changed = bytes;
        changed[at] ^= 2; // Neither of the two kinds becomes the other.
        try testing.expectEqual(Answer.version, answer(&changed, 7, two));
    }
}
