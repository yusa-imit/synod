//! Reading a `DiskLog` back: the records of the log, replayed into a `MemoryStore`.
//!
//! A replay does with each record what `DiskLog` did when it wrote it, so it ends with the same
//! store, or with an older one if a crash took the last records. After a compaction it starts in
//! the middle, at the entry that the last snapshot ends with (`DiskLog.save_snapshot`). Until that
//! snapshot comes there is nothing before the entry, and the store is headless
//! (`MemoryStore.start_above`). An older snapshot may come first, if the log was far ahead of
//! what was applied when it was taken; it is passed over. Records that contradict each other are
//! `Corrupted`: only a disk or another program can have made them.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const record = @import("disk_log_record.zig");
const strata = @import("strata");
const synod = @import("synod");
const types = synod.types;

const MemoryStore = synod.store.MemoryStore;
const Lsn = strata.wal.frame.Lsn;
const wal = strata.wal;

pub const Error = wal.recovery.ReplayError || error{LimitsTooSmall} || Allocator.Error;

/// Replays the log in `dir` into `memory`, which is fresh, and puts the LSN of every entry that
/// it holds then into `lsns`. Cuts off a torn tail. On an error `memory` and `lsns` hold anything.
pub fn load(
    io: Io,
    gpa: Allocator,
    dir: Io.Dir,
    options: wal.segment.Options,
    memory: *MemoryStore,
    lsns: []Lsn,
) Error!void {
    assert(memory.last_index() == .zero);
    assert(lsns.len == memory.entries.len);
    const start_lsn = try wal.Recovery.find_start(io, gpa, dir, options);
    const record_bytes_max = @max(
        record.entry_header_size + memory.data.len,
        record.snapshot_header_size_max + memory.snapshot_data.len,
    );
    var loader: Loader = .{
        .memory = memory,
        .lsns = lsns,
        .joiner = .init(gpa, record_bytes_max),
        .is_headless = false,
        .is_too_small = false,
    };
    defer loader.joiner.deinit();

    const target: wal.Apply = .{ .ptr = &loader, .vtable = &Loader.vtable };
    _ = wal.Recovery.replay(io, gpa, dir, target, .{
        .from_lsn = start_lsn orelse 0,
        .segment_options = options,
    }) catch |err| {
        if (loader.is_too_small) return error.LimitsTooSmall;
        return err;
    };
    if (loader.is_headless) return error.Corrupted;
    memory.check_invariants() catch return error.Corrupted;
}

/// `MemoryStore.save_snapshot`, which also moves the LSNs of the entries that stay. Returns the
/// LSN of the entry that the snapshot ends with, or null if the log did not hold that one.
pub fn save_snapshot(
    memory: *MemoryStore,
    lsns: []Lsn,
    snapshot: *const types.Snapshot,
    configuration: *const types.Configuration,
) error{StoreFull}!?Lsn {
    assert(snapshot.index.order(memory.base_index) == .gt);
    assert(lsns.len == memory.entries.len);
    const held = memory.holds_term(snapshot.index, snapshot.term);
    const count = memory.count;
    const dropped = @backingInt(snapshot.index) - @backingInt(memory.base_index);
    try memory.save_snapshot(snapshot, configuration);
    if (!held) return null;
    const last_lsn = lsns[dropped - 1];
    std.mem.copyForwards(Lsn, lsns[0..memory.count], lsns[dropped..count]);
    return last_lsn;
}

const Loader = struct {
    memory: *MemoryStore,
    lsns: []Lsn,
    joiner: wal.Joiner,
    /// The first entry has none before it, and the snapshot that stands for those is to come.
    is_headless: bool,
    /// `memory` has no room for what the log holds.
    is_too_small: bool,

    const vtable: wal.Apply.VTable = .{ .apply = apply };
    const ApplyError = wal.recovery.ApplyError;

    fn apply(ptr: *anyopaque, _: Io, frame: wal.Frame) ApplyError!void {
        const self: *Loader = @ptrCast(@alignCast(ptr));
        const taken = self.joiner.take(frame) catch |err| switch (err) {
            error.Corrupted => return error.Corrupted,
            error.RecordTooLong => return self.too_small(),
            error.OutOfMemory => return error.Failed,
        };
        const found = taken orelse return; // Part of a record, or one of strata's own frames.
        switch (found.frame_type) {
            record.entry_type => try self.apply_entry(found.first_lsn, found.payload),
            record.truncate_type => try self.apply_truncate(found.payload),
            record.hard_state_type => {
                self.memory.hard_state = try record.decode_hard_state(found.payload);
            },
            record.snapshot_type => try self.apply_snapshot(found.payload),
            else => return error.Corrupted, // Of a newer version, or of another program.
        }
    }

    fn apply_entry(self: *Loader, lsn: Lsn, payload: []const u8) ApplyError!void {
        const memory = self.memory;
        const entry = try record.decode_entry(payload);
        const is_fresh = memory.last_index() == .zero;
        if (is_fresh and @backingInt(entry.index) > 1) {
            memory.start_above(@fromBackingInt(@backingInt(entry.index) - 1));
            self.is_headless = true;
        }
        if (entry.index != memory.last_index().next()) return error.Corrupted;
        if (entry.term.order(memory.last_term()) == .lt) return error.Corrupted;
        memory.append(&.{entry}) catch |err| switch (err) {
            error.StoreFull => return self.too_small(),
        };
        self.lsns[memory.count - 1] = lsn;
    }

    fn apply_truncate(self: *Loader, payload: []const u8) ApplyError!void {
        const memory = self.memory;
        const from = try record.decode_truncate(payload);
        if (from.order(memory.base_index) != .gt) return error.Corrupted;
        if (from.order(memory.last_index()) == .gt) return error.Corrupted;
        try memory.truncate(from);
    }

    fn apply_snapshot(self: *Loader, payload: []const u8) ApplyError!void {
        const memory = self.memory;
        var nodes: [record.nodes_max]types.NodeId = undefined;
        const found = try record.decode_snapshot(payload, &nodes);
        if (found.snapshot.index.order(memory.base_index) != .gt) {
            if (!self.is_headless) return error.Corrupted;
            return; // An older one than the snapshot that this start belongs to.
        }
        _ = save_snapshot(
            memory,
            self.lsns,
            &found.snapshot,
            &found.configuration,
        ) catch |err| switch (err) {
            error.StoreFull => return self.too_small(),
        };
        self.is_headless = false;
    }

    fn too_small(self: *Loader) error{Failed} {
        self.is_too_small = true;
        return error.Failed;
    }
};
