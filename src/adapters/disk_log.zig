//! synod_strata.DiskLog — the `LogStore` that keeps votes, log and snapshot in a directory, in
//! the write-ahead log of strata (ADR-010).
//!
//! Every change is one record at the end of the log (`disk_log_record.zig`) and is made in a
//! `MemoryStore` too, which answers all reads. `open` gets that store back by replaying the
//! records (`disk_log_load.zig`). `sync` is one sync of the log. A crash leaves the records up
//! to some point, all that a `sync` covered among them, which is what `LogStore` asks for.
//!
//! Compaction: a snapshot goes into the log like any other change. The next `sync` then names in
//! the log where a replay starts from now on, and deletes the files before that. It starts at the
//! entry the snapshot ends with, because all that is still needed comes after it, or at the
//! snapshot itself if the log did not hold that entry. Nothing is written a second time but the
//! hard state, which may have been saved long before.
//!
//! Limits: `Options.limits` bounds what is held, in memory and in one replay. The files hold what
//! was written since the entry above, so up to about twice that and the votes and commit indices
//! of the time.
//!
//! Failures: an error of the disk is `StoreIoFailed`, `fault` says which one, and every later
//! change fails too. The driver stops then. What a failed sync has covered may not be on the disk
//! although it reads back, so such a node should not be started on this directory again: remove
//! it from the cluster and add a new one. After any other error, a full disk for one, `open` may
//! be called again.
//!
//! Allocation: `open` allocates the memory store, one LSN per entry and the frame buffer of the
//! log, all from `gpa`, plus what the replay needs, which it frees. No change allocates. One
//! thread at a time, and one process per directory: a lock file sees to that.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const load = @import("disk_log_load.zig");
const record = @import("disk_log_record.zig");
const strata = @import("strata");
const synod = @import("synod");
const types = synod.types;

const LogStore = synod.interfaces.LogStore;
const MemoryStore = synod.store.MemoryStore;
const Lsn = strata.wal.frame.Lsn;
const wal = strata.wal;

pub const SyncPolicy = strata.file.file.SyncPolicy;

const lock_name = "lock";
/// More than a log ever has, since each snapshot deletes the old ones. It costs 16 bytes for
/// each while the log is read.
const segments_max: u32 = 1 << 16;

pub const Options = struct {
    /// Most entries, bytes of their data and bytes of a snapshot. A log that holds more than the
    /// limits it is opened with is `error.LimitsTooSmall`.
    limits: synod.store.Options,
    /// How a `sync` reaches the disk. With `.none` a power cut can take what a node has promised.
    sync_policy: SyncPolicy,
    /// A file of the log is not longer than this, unless a single record is.
    segment_bytes_max: u64,
};

pub const OpenError = load.Error || wal.writer.InitError || Io.File.OpenError;

pub const DiskLog = struct {
    io: Io,
    lock: Io.File,
    /// What the log says, and the source of every read.
    memory: MemoryStore,
    /// `lsns[i]` is where the record of `memory.entries[i]` is, `i < memory.count`.
    lsns: []Lsn,
    log: wal.Writer,
    reclaim: wal.Reclaim,
    /// Where a replay starts once the last snapshot is durable, for the next `sync` to say; 0 if
    /// the log says so already.
    start_lsn: Lsn,
    /// The error behind the first `StoreIoFailed`.
    fault: ?anyerror,

    /// Opens the log in `dir`, or makes one there. `dir` has to be open for iteration and belongs
    /// to the caller, who closes it after `close`. `target` must stay where it is until then. All
    /// that was found is durable once this returns.
    ///
    /// Whoever makes `dir` has to sync the directory it is in, or a power cut can take all of it.
    /// `WouldBlock`: another process has it. `Corrupted`, `ChecksumMismatch`: the files are
    /// damaged where a crash cannot have done it, and nothing was changed. On an error nothing
    /// stays open or allocated.
    pub fn open(
        target: *DiskLog,
        io: Io,
        gpa: Allocator,
        dir: Io.Dir,
        options: Options,
    ) OpenError!void {
        assert(options.limits.entries_max >= 1);
        assert(options.segment_bytes_max > wal.segment.segment_header_size);
        const lock = try dir.createFile(io, lock_name, .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        });
        errdefer lock.close(io);

        try target.memory.init(gpa, options.limits);
        errdefer target.memory.deinit(gpa);

        const lsns = try gpa.alloc(Lsn, options.limits.entries_max);
        errdefer gpa.free(lsns);

        try load.load(io, gpa, dir, .{
            .segments_max = segments_max,
            .sync_policy = options.sync_policy,
            .tail_rule = .synced_frames,
        }, &target.memory, lsns);
        try target.log.init(io, gpa, dir, .{
            .segments_max = segments_max,
            .sync_policy = options.sync_policy,
            .tail_rule = .synced_frames,
            .segment_bytes_max = options.segment_bytes_max,
        });
        target.io = io;
        target.lock = lock;
        target.lsns = lsns;
        target.reclaim = .init(&target.log);
        target.start_lsn = 0;
        target.fault = null;
        assert(target.memory.count <= target.lsns.len);
    }

    /// Closes the files, without a `sync`, and frees what `open` allocated from the same `gpa`.
    pub fn close(self: *DiskLog, gpa: Allocator) void {
        assert(self.lsns.len >= 1);
        assert(self.memory.count <= self.lsns.len);
        self.log.deinit(self.io, gpa);
        gpa.free(self.lsns);
        self.memory.deinit(gpa);
        self.lock.close(self.io);
        self.* = undefined;
    }

    pub fn store(self: *DiskLog) LogStore {
        assert(self.memory.count <= self.lsns.len);
        return LogStore.init(self);
    }

    // -----------------------------------------------------------------------------------
    // LogStore methods (reached through `store`).
    // -----------------------------------------------------------------------------------

    pub fn last_index(self: *DiskLog) types.Index {
        return self.memory.last_index();
    }

    pub fn get(self: *DiskLog, index: types.Index) LogStore.ReadError!types.Entry {
        return self.memory.get(index);
    }

    pub fn load_hard_state(self: *DiskLog) LogStore.ReadError!types.HardState {
        return self.memory.load_hard_state();
    }

    pub fn load_snapshot(
        self: *DiskLog,
    ) LogStore.ReadError!?synod.interfaces.SnapshotRecord {
        return self.memory.load_snapshot();
    }

    pub fn append(self: *DiskLog, entries: []const types.Entry) LogStore.WriteError!void {
        assert(entries.len > 0);
        const position = self.memory.count;
        try self.memory.append(entries); // Changes nothing if there is no room.
        for (entries, self.lsns[position..][0..entries.len]) |*entry, *lsn| {
            const header = record.entry_header(entry);
            lsn.* = try self.write(record.entry_type, &.{ &header, entry.data });
        }
        assert(self.memory.count == position + entries.len);
    }

    pub fn truncate(self: *DiskLog, from: types.Index) LogStore.UpdateError!void {
        if (from == self.memory.last_index().next()) return; // Nothing goes.
        try self.memory.truncate(from);
        _ = try self.write(record.truncate_type, &.{&record.encode_truncate(from)});
        assert(self.memory.last_index().next() == from);
    }

    pub fn save_hard_state(
        self: *DiskLog,
        hard_state: *const types.HardState,
    ) LogStore.UpdateError!void {
        try self.memory.save_hard_state(hard_state);
        _ = try self.write(record.hard_state_type, &.{&record.encode_hard_state(hard_state)});
        assert(self.memory.hard_state.eql(hard_state));
    }

    pub fn save_snapshot(
        self: *DiskLog,
        snapshot: *const types.Snapshot,
        configuration: *const types.Configuration,
    ) LogStore.WriteError!void {
        const kept = try load.save_snapshot(&self.memory, self.lsns, snapshot, configuration);
        var buffer: [record.snapshot_header_size_max]u8 = undefined;
        const header = record.snapshot_header(&buffer, snapshot, configuration);
        const lsn = try self.write(record.snapshot_type, &.{ header, snapshot.data });
        // A replay that starts at the entry `kept` may start after the last hard state.
        const hard_state = record.encode_hard_state(&self.memory.hard_state);
        _ = try self.write(record.hard_state_type, &.{&hard_state});
        self.start_lsn = kept orelse lsn;
        assert(self.start_lsn <= lsn);
    }

    pub fn sync(self: *DiskLog) LogStore.UpdateError!void {
        if (self.fault != null) return error.StoreIoFailed;
        if (self.start_lsn == 0) {
            return self.log.sync(self.io) catch |err| self.fail(err);
        }
        assert(self.start_lsn <= self.log.last_lsn);
        _ = self.reclaim.checkpoint(self.io, self.start_lsn) catch |err| return self.fail(err);
        self.start_lsn = 0;
    }

    /// Appends one record and returns where it starts.
    fn write(
        self: *DiskLog,
        frame_type: wal.frame.Type,
        slices: []const []const u8,
    ) error{StoreIoFailed}!Lsn {
        assert(wal.frame.is_record(frame_type));
        if (self.fault != null) return error.StoreIoFailed;
        const parts_max = wal.frame.part_bytes_max;
        const span = wal.long_record.append(&self.log, self.io, frame_type, slices, parts_max);
        const written = span catch |err| return self.fail(err);
        assert(written.first_lsn >= wal.frame.lsn_first);
        return written.first_lsn;
    }

    fn fail(self: *DiskLog, err: anyerror) error{StoreIoFailed} {
        assert(self.fault == null);
        self.fault = err;
        return error.StoreIoFailed;
    }
};
