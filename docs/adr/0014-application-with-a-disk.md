# ADR-014: Applications that keep their state on a disk themselves

## Status

Accepted. Amends ADR-013: a snapshot of such an application has nothing of its state in it.

## Context

The host of ADR-013 fits a database that is in memory. Its state is gone when the process ends, so
it starts from a snapshot and the log, and whenever a part of the log has filled up, all of the
state is written into a new file.

silica has its data on a disk and may have more of it than fits into memory. To copy 100 GB
whenever 48 MB of the log have gone by, only because the log has to be cut, would be absurd. Its
files already are what a snapshot is for: the state after some record.

## Decision

`Application.Keep` is for an application that keeps on a disk itself what the records have led to.
It has to do two things.

**It says how far it has come** (`has`). `apply` gives the position of each record, and the
application stores that together with what the record does, in one commit of its own. After a crash
it is at some record; the host begins with the snapshot in the log and does not apply again what the
application has. Positions are in the order of the log: first by term, then by the place in the
stream of that term.

**It makes durable what it has** (`sync`) when the host asks, not with every record. The records are
in the log, on a majority of the disks, so losing the last seconds of the application in a power cut
loses nothing. That saves each node one sync for every commit.

**A snapshot is a few bytes.** When the node wants to cut its log, the host calls `sync` and writes a
file with nothing but the header: the index, where the stream of records was cut, and the last
record before it. The application must have come at least that far when the node starts again. If it
has not, its data was lost or is of an old backup, and the node does not start.

**All of the state is written only for a node that has fallen behind the log.** Then the task that
sends files holds the application as it is at that moment, which may be further than the snapshot,
and writes it into a file of its own with a header that says so. The message to the other node names
that file. The other node becomes what is in it, and skips the records that it has had with it. It
need not sync that at once: as long as its log begins with that file, it can do it again.

**Not ahead.** What a leader has done and nobody else has would have to be taken back from its disk.
Such an application appends first and does what a record says when `apply` gives it back.
On the leader that can be the very transaction that has made the record: `at` tells which.
`append_in` takes the record only if this node has led since that transaction began. If another node
has led in between, what the transaction has read may not be so any more, even if this node leads
again.

**Beginning with data** (`Host.begin`). A database that has been on one machine gets a log that
begins with a snapshot of it, and is the only member of its cluster. The nodes that come in later get
the data like any node that has fallen behind.

**A log that is gone is noticed.** An application that has records without a log to go with them has
lost what its node promised to others: its votes, and what it has acknowledged. It could vote twice.
The host does not start (`LogLost`), and the node has to come back under another number.

## Consequences

- `apply` and `restore` have one more argument for every application.
- The records since the last snapshot are read again at every start, and most are skipped. That
  takes a fraction of a second for a log of 64 MB.
- A file for a node that is behind needs as much room on the disk of the leader as the state, until
  the next snapshot. Sending it without a file would need its hash and its length before.
- The tests with a seed run such an application as one of three ways. Its power goes off at a
  restart: what it applied since the last `sync` is there up to a random record. `zig build
  test-failures` runs the journal with a file of its own (`--own-disk yes`).
