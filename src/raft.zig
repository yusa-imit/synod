//! synod.raft — Pure state machine: election (PreVote), replication, progress tracking,
//! snapshot, joint-consensus membership, ReadIndex and lease reads.
//!
//! Files (see docs/PRD.md and docs/adr/0007-raft-node-contract.md):
//!   - `raft/node.zig`: implemented (plan 003 item 2A-i): `Node`, `Config`, `Restore`, `Input`,
//!     `Effect`, `Effects`, and the error sets, re-exported below.
//!   - `raft/progress.zig`: implemented (plan 003 item 2C), internal (not re-exported)
//!   - `raft/snapshot.zig`: planned
//!   - `raft/membership.zig`: implemented (plan 005 item 7)
//!   - `raft/read.zig`: planned
//!
//! Status: skeleton. `Node` restores, validates and routes messages, applies the term rules and
//! counts ticks; elections, replication and apply land with the later items of plan 003.

const std = @import("std");

pub const node = @import("raft/node.zig");
pub const membership = @import("raft/membership.zig");
pub const Config = node.Config;
pub const Restore = node.Restore;
pub const Input = node.Input;
pub const Effect = node.Effect;
pub const Effects = node.Effects;
pub const Read = node.Read;
pub const SnapshotDue = node.SnapshotDue;
pub const SnapshotSend = node.SnapshotSend;
pub const Role = node.Role;
pub const Status = node.Status;
pub const Peer = node.Peer;
pub const peers_max = node.peers_max;
pub const Node = node.Node;
pub const InitError = node.InitError;
pub const ReceiveError = node.ReceiveError;
pub const ProposeError = node.ProposeError;
pub const ConfChangeError = node.ConfChangeError;
pub const ReadIndexError = node.ReadIndexError;
pub const StepError = node.StepError;
pub const InvariantError = node.InvariantError;

test "raft: module compiles" {
    std.testing.refAllDecls(@This());
}

test {
    // `progress` is internal (not re-exported), so its tests are pulled in here.
    _ = @import("raft/progress_test.zig");
    // The leader send side lives outside `node.zig` (at its line cap), so it is pulled in here.
    _ = @import("raft/node_leader_test.zig");
    // The leader response side (accepted, rejected, stale rounds) likewise.
    _ = @import("raft/node_leader_response_test.zig");
    // The follower log-matching side (2B-ii) likewise.
    _ = @import("raft/node_follower_test.zig");
    // Commit advancement and apply (2B-iii) likewise.
    _ = @import("raft/node_commit_test.zig");
    // The compaction policy (plan 005 item 3) likewise.
    _ = @import("raft/node_snapshot_test.zig");
    // InstallSnapshot: progress, leader send, follower install, catch-up (plan 005 item 5).
    _ = @import("raft/node_install_test.zig");
    // Peer-reachable paths over a compacted log (review of plan 005 item 3) likewise.
    _ = @import("raft/node_base_test.zig");
    // Conf-change codec and joint quorum rules (plan 005 item 7).
    _ = @import("raft/membership_test.zig");
    // Joint consensus in the node, leader side (plan 005 item 8).
    _ = @import("raft/node_reconfigure_test.zig");
    // Joint consensus in the node, follower, restore and non-voter side (plan 005 item 8).
    _ = @import("raft/node_reconfigure_follower_test.zig");
    // ReadIndex: the pending-read state, the node steps and the invariants (plan 005 item 9).
    _ = @import("raft/read_test.zig");
    _ = @import("raft/node_read_test.zig");
}
