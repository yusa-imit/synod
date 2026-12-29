# ADR-0017: One sync for many messages

**Status:** Accepted. It changes "Persist, sync, send, apply" of ADR-0007.

## Context

The driver ran one step after the other, each to its end: write, `sync`, send, apply. A leader under
load sends the next entry before the last one is acknowledged, up to `inflight_max` of them. A
follower took each of these messages by itself and synced once for each. So it was never faster than
its leader, and a queue that had formed on the way stayed: every client waited behind it.

Measured with three Zoltraaks on one machine, where 50 clients send 16 `SET` at a time: 38,000
commands a second, each batch waiting 21 ms, and a sync took about one. The same clients got
250,000 from one server alone.

The leader waited for its own disk before it sent anything, so each entry took two syncs, one after
the other.

## Decision

**What has come together is synced together.** `Driver.receive_more` runs a step and leaves the sync,
and the acks that wait for it, to `Driver.settle`. `Host.turn` takes all messages that are there and
settles once. The transport gives its receiver all messages that one read has brought, up to 64
(`tcp/inbound.zig`): while the host is busy they gather in the socket.

What may not wait:

- **An ack, or any other message that says what this node has, leaves after the sync of that.** Acks
  wait in the driver, at most 64 of them; they are copies and borrow nothing. For the leader it is as
  if the network had taken longer.
- **Nothing is applied that is not synced here** (`Unsynced.may_apply`). Raft would allow it, for the
  entry is on a majority of the disks. But an application with a disk of its own (ADR-0014) would
  have a record then that the log of this node has lost. What is synced is applied at once, also
  while something after it waits.
- **Only `AppendEntries` to a node that does not lead wait.** Before a step with any other message, a
  tick or a call, the driver settles. So the rest of the protocol still sees each step end with its
  sync, and a vote never waits with something else.

**The leader sends an entry before it is on its own disk** (thesis §10.2.1). `AppendEntries` promise
nothing, but for the term in them: they wait if that is not synced. The leader counts itself among
those that have the entry, so it settles before it takes an answer. A majority without the leader
would do for Raft too, which this does not use.

`receive` and `propose` settle at the end, so for whoever calls those nothing has changed.

## Consequences

- Three Zoltraaks on one machine, commands a second: 50 clients that send one `SET` at a time went
  from 11,000 to 29,000, and those that send 16 at a time from 38,000 to 128,000. One client alone
  went from 1,800 to 2,600.
- `tcp.Receiver.receive` gets a slice of messages.
- `Inbound` has room for the entries of eight full messages: 8 * `entries_max` slots for each
  connection.
- A leader whose power fails can have sent an entry that it does not have when it comes back. The
  others have it, or nobody was told of it.
- In half of its seeds the simulator leaves three of four syncs to a later call, and a crash there
  loses what was not synced. It finds an ack that leaves early at seed 4, and a leader that counts
  itself early at seed 2202.

Rejected: a sync in a task of its own while the node goes on. The node would have to know what is
durable, in every step. That is worth it only if one sync takes much longer than all else together.
