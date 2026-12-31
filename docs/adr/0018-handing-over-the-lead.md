# ADR-0018: Handing over the lead

**Status:** Accepted. Extends ADR-0005, ADR-0007, ADR-0011 and ADR-0012.

## Context

A server that leads is stopped on purpose more often than it dies: for an update, or for work on its
machine. To the others both look the same. They hear nothing for an election timeout, one second or
more in silica and zoltraak, before they elect another leader. Until then nobody takes a write.

Raft has an answer to this (thesis §3.10): the leader tells a node that has its whole log to start an
election at once.

## Decision

**`Input.hand_over` tells one node.** The leader sends `timeout_now` to a voter that has its whole
log and was heard from within an election timeout, and of those to the one that was heard from last.
If there is none it sends nothing, and whoever wants this asks again. The leader does not step down
by itself. It does when it hears of the next term, so nothing is lost if the message is.

**The node that is told campaigns without a pre-vote.** The others would refuse it that, for they
still hear from their leader. It does so only if it follows the sender at that term, has all of the
log that the message speaks of, and may campaign at all.

**`Host.hand_over` is for the program.** While it waits the node takes no new records, and what it
has taken goes into the log first. It returns when another node leads, or after a time limit, and then
the program ends. An application that is ahead (ADR-0013) may have been admitted to do something just
before, which is still taken. That can be lost, as at every change of the leader.

**The protocol version stays 1.** ADR-0005 says that a new kind of message raises it, and ADR-0011
that a release which sends a new version comes after one that accepts it. But this message is a hint.
A node that does not know kind 9 ends the connection, as for any frame that it cannot read, and a new
one is made. It stays a follower, and the group waits for the election timeout, as it does today. So
servers of both kinds can be in a group, and that is what an update of one after the other needs.

## Consequences

- Three journals on one machine, 20 turns of `zig build test-failures -Dfailure=stop` in each of its
  three ways: after a signal to end, another one led after 6 to 7 ms on average. Without the call it
  was 217 to 243 ms, and the election timeout there is much shorter than that of silica and zoltraak.
- `synod_failures` has a sixth way, `stop`, which ends the leader with `SIGTERM` and says how long
  nobody led.
- In a third of its seeds the simulator tells leaders to give their place away. It lets them take
  commands meanwhile, which a host does not.

Rejected:

- **The leader steps down and waits.** Any of the others could win then, but each only after an
  election timeout of its own.
- **`Host.stop` hands over by itself.** It must not wait for others: it is also what ends a node
  whose disk has failed.
