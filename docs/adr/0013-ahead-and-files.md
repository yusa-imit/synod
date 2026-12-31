# ADR-013: Applications that are ahead, and snapshots in files

## Status

Accepted. Amends ADR-012: `Application` holds its state instead of writing it, and snapshots are
files. ADR-014 is about applications that have their state on a disk themselves.

## Context

The host of ADR-012 fits a program whose records say everything: apply them in order on each node
and all have the same. A database is not like that. What `INCR`, `SPOP` or an `UPDATE` changes is
known only when it has run, it may ask for the time or for chance, and a Lua script or a trigger can
do anything. Running the command again on every node gives different data sooner or later. So what
goes into the log has to be what the command has changed, and that means: run it first, on the
leader, and append then. MemoryDB, for one, works that way.

And a database has gigabytes. ADR-012 made a snapshot in one buffer, while everything waited, and
sent it in one message.

## Decision

### Ahead (`Options.ahead`)

A task of the application takes the application's own lock, asks `admission`, runs the command, gives
the record to `append_now`, and lets the lock go. It answers its client when `wait` has returned.
`append_now` never waits, so nothing is held up behind the lock by a disk or a network. Because the
record is appended under the same lock, the log has the records in the order in which they were done.

**What this node has done is not applied again.** All that a leader appends in its own term is in
its application already, so `Machine` skips it. The other nodes apply it.

**Taking back.** What a leader has done may never be in the log of the next one. Nobody was told that
it is safe, but the application has it. The first entry of a later term says how much of the stream
of this node made it. If that is all, nothing has to be done, and this is the usual case. If not, the
application starts again from the last snapshot and the log up to there: `restore`, then `apply` for
each record. It costs as much as a restart. Undoing single records would need every command of the
application to know how to be undone.

**Until then others can see it.** So a read is answered as a write is: note `position_now` under the
lock, read, then `wait` for that position, then `read_barrier`. What is not told to anybody can be
taken back.

**An application that did something and could not append it** is no copy of the log any more. If the
node has stopped leading in between, it goes the way above. If it still leads (no memory, or a record
that is too long) only another leader's term takes it back, so it resigns (`Input.resign`, ADR-009)
and takes nothing more from that moment on. The cluster is without a leader for an election timeout
then, so the length of a record should be known before the command changes anything. An application
that does something without leave (`admission`) on a node that has not led is a mistake of its own,
which nothing would ever put right: the host stops with a fault.

### Snapshots

**The state is held, not written.** `hold` returns something that stays as it is while the
application goes on: a copy, a version, or a file system's snapshot. A task of its own writes it into
a file (`Held.write`), and the node waits for nothing but `hold` (`SnapshotLater`, ADR-009). A
leader whose application is ahead does not even wait for that: the task holds the state too, at any
time before the term ends, for the file says how much it has (see below). Copying 1 GB takes longer
than an election timeout.

**A file, and its name in the log.** `Options.raft.message_limits.snapshot_bytes_max` is 40 bytes
now, however long the state is: index, size and hash of a file in a directory that the host has for
itself (`host/files.zig`). A file is written under another name, synced, renamed, and the directory
synced; only then does the log learn of it. So one that has its name is whole. The hash is checked
when it is read. A long file goes to the disk 4 MiB at a time: with one sync at its end the log
waited behind it for 0.8 s, on a machine where three nodes wrote 400 MB each to one disk, and that
is 0.25 s now.

**A snapshot of an application that is ahead has too much in it**: records after the index that it
stands for. The file says up to where (`end`), and a node that starts from it skips those when they
come. But if they are lost the snapshot is of a history that never was. So it is not saved before all
that is in it has been applied, which means that a majority has it. If the term ends before that,
the file is dropped, and the next one is made.

**A file is sent over a connection of its own** (`tcp/file.zig`), for the messages must not wait
behind gigabytes. When the node would send `InstallSnapshot`, the host keeps that back, sends the
file, and lets the message go when the file is on the other disk. Raft sends it again and again
anyway, so nothing has to be remembered but one errand. The other side takes no `InstallSnapshot`
whose file it does not have. One file is sent at a time, and one received.

The other side says that the file is on its disk, and nothing before. A slow disk may take a minute.
But a server that has lost its power looks the same, and no other one would get a file meanwhile. So
the sender also gives up when the connection for the messages, which has pings, has ended.

**No new snapshot while one is sent**, unless the log runs out of room: the node that gets it has to
find the log going on where it ends.

**Room.** The log cannot drop anything while a snapshot is being written, and one of an application
that is ahead waits for records that may still have to be proposed. Those need room, and only that
snapshot makes some. So a log is tight when a quarter of it is left; then ordinary records of such an
application wait, and what the snapshot needs may go on into the last eighth (`room_is_kept`).
`admission` says `wait_for_room` meanwhile, before the application has done anything.

### Members (`Host.members_want`)

The nodes that a cluster should have are data of the application, which has their addresses too: it
appends the new list like any other record, and tells its host when it applies it. So every node
knows of it, nobody has to wait for the change, and a leader that is new goes on with it.

The leader compares that list with the configuration in every turn, and makes the next change if
none is under way (`host/members.zig`). A node that is new is a learner first: with a voter that has
nothing yet, the others could not lose one of them until it has the whole log. It votes when it got,
within an election timeout, what the log had when that round began (thesis §4.2.1). One that is not
wanted goes at once, a leader included, which steps down when the change is committed. No change is
begun unless a majority of its voters has been heard within an election timeout: two of three nodes
cannot become a cluster of their own while one of the two is away.

A new node starts with the configuration of the others and is not in it, so it asks nobody for
votes and waits until the leader sends it something.

## Consequences

- Who leads is for others to know as well: `leadership`, and `leadership_wait` for a task that has to
  do something when that changes. `peers_progress` says how far the other nodes are.
- An application has to have a lock, or one task that does everything, so that `admission`, the
  command and `append_now` happen together. Both databases have that.
- The leader answers after one round trip and a sync on two disks, as before. A failed leader costs
  itself a restore, and nobody else anything.
- Each node needs room on its disk for three snapshots: the current one, the next, and one that it
  receives.
- A node that takes longer to get and load a snapshot than the leader takes to fill its log never
  catches up while that lasts. It needs a longer log (`log_bytes_max`) or less load.
- A snapshot is sent from the beginning if the connection ends.
- `zig build test-failures` runs `examples/journal.zig` both ways. With `--ahead yes` the journal tells
  a client which line its own became, and that has to be true in the end.
- The random test in `host_test.zig` runs three hosts with a clock and a network of its own, and
  compares each snapshot that is saved with the journal that all of them have in the end.
