# ADR-010: The log on a disk, on strata

## Status

Accepted. Amends ADR-001: `build.zig.zon` has one dependency now, a lazy one that only this
repository's own tests fetch.

## Context

`LogStore` had one implementation, in memory. A node that restarts without its vote can vote twice
in a term, and one without its log can lose what it has acknowledged, so a real cluster needs the
three things on a disk: votes, log, snapshot. strata has a write-ahead log that is tested against
power cuts, and both consumers, zoltraak and silica, have strata in them already.

`synod` itself must not depend on strata (ADR-001). And a program must not end up with two copies
of strata, its own and one that synod brings.

## Decision

**A module of its own.** `synod_strata` (`src/adapters/strata.zig`) is a second module of this
package. It imports `synod` and `strata`, and the program adds the second import itself:

```zig
const disk = synod_dependency.module("synod_strata");
disk.addImport("strata", strata_dependency.module("strata"));
```

The strata in `build.zig.zon` is lazy and asked for only when synod is the root package, so a
consumer never fetches it. A strata whose log has changed its interface fails to compile here.

**One log, one record per change.** `DiskLog` writes each mutation as a record at the end of a
strata log (`src/adapters/disk_log_record.zig` has the layout) and makes it in a `MemoryStore` as
well, which answers every read. Opening it replays the records into a fresh `MemoryStore`. The
node holds the log in memory too, so this is a second copy, of at most `limits`. In return the
store in memory and the one on a disk cannot differ in what they do: they run the same code, in
operation and in a replay, and the shared conformance suite covers both.

**`TailRule.synced_frames`.** A sync covers every record before it, and the log says how far it
was synced. After a crash the records end somewhere behind the last sync; damage before that is
an error and not a tail. That is the durability `LogStore` promises: a crash loses a suffix.

**Dropping the tail** is a record, `truncate from`, and not a cut of the file. Entries that were
replaced stay in the file until the next compaction. A cut would have to be ordered against the
records that follow it, and would need the writer closed.

**Compaction** writes the snapshot like any other record. The next `sync` names, in a `checkpoint`
frame, the LSN where a replay starts from then on, and strata deletes the files before it:

- If the log holds the entry that the snapshot ends with, the start is that entry. All that is
  still needed was written after it. The replay begins without what is before the entry
  (`MemoryStore.start_above`), and the snapshot that follows later in the log fills that in,
  through the same code that compacted the live store.
- Otherwise (a snapshot from the leader) the start is the snapshot.

So no entry is written twice, and the cost of a compaction does not depend on how much stays. The
hard state follows each snapshot, because the last one may be before the new start.

**Failures.** Every error of the disk is `StoreIoFailed`, and the store refuses all changes from
then on; the driver stops. After a failed sync the kernel may have dropped the pages it could not
write, although they still read back. Such a node should not come back with that directory: take
it out of the cluster and add a new one.

## Consequences

- The directory holds up to about twice what `limits` allows, plus the hard states of that time.
- One write per record and one `fdatasync` per `sync`. A caller that wants throughput puts many
  commands into one entry.
- Snapshots go through memory whole, as they do in the driver. State that is too big for that
  needs a snapshot that only names files; that is for the driver's contract first.
- `disk_log_power_test.zig` cuts the power at any write, sync, create or delete, on strata's model
  of a disk, and wants the state after some change that is not older than the last sync.
