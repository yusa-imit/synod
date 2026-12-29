# ADR-016: Tools to stop the servers of a group

## Status

Accepted. Stands on ADR-012 to ADR-015.

## Context

The simulator shows that the core is right on a network and a disk that are models. Whether a program
on top of it keeps what it has told its clients shows only when its servers run as processes and are
stopped in the middle of what they do. zoltraak has a test for that, silica began with a copy of it,
and both have grown since. The journal in `examples/` had an older one that only knew `kill -9`.

## Decision

`synod_failures` has what is the same for all of them. It is a module of its own, so that no program
has it by accident.

**The module stops servers, the program says what is true.** `Program` says how to start a server, how
to ask whether it leads, and how to write down all its data. `Work` is what the clients do. Each kind
of client goes wrong in a way of its own if something is lost, done twice, done by halves or old, and
only the program can know which ones it needs. `Numbers` helps with those that are given a number.

**The network is in between.** The servers reach each other through a `Wire` for each direction, which
can be slow or cut. Clients still reach a server that is cut off. That is the case in which it might
tell them something old.

**A power cut is a model of the disk** (`power.run`, on the one of strata). The server runs on an `Io`
that tells the model of each change of a file. When the power goes off, the model says what may be on
the disk: what no sync has covered is there or not, by chance. `kill -9` cannot show that, for the
system still has everything then.

**The module needs strata only for that.** Whoever cuts the power adds the import, as for
`synod_strata`.

## Consequences

- The journal was a program that lost its directory of snapshots in a power cut, for it had not synced
  the directory around it. That was found the first time this module cut its power.
- A test takes one to three seconds for each turn, most of it waiting for a new leader. CI stops the
  leader 40 times for each way and each mode of the journal, all ways at the same time.
- It runs three servers. More would need `nodes_count` as a parameter and gain little: all that goes
  wrong between a leader and a majority does so with three.
