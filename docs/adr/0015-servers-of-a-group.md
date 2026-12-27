# ADR-015: The servers of a group

## Status

Accepted. Stands on ADR-013 (`Host.members_want`).

## Context

`Host.members_want` changes a cluster to a list of numbers. A server that people run needs more than
that. Its clients ask where the leader is, an administrator puts a new machine in the place of a
broken one, and all the servers must agree on the answers. zoltraak had 300 lines for that, and
silica needs the same.

## Decision

`synod.group` has what is the same for both.

**The list is data of the program** (`Nodes`). It has the number and the two addresses of each
server: the one for clients and the one for the others. It goes into the log as one record, or as a
part of one, and into snapshots. So a server that was away learns of a change like of any other, and
nobody has to edit a file on each machine. `synod.group` only says what the next list is; how it
gets into the log is up to the program.

**A server is told of the list once.** It writes the first one next to its log (`first_nodes`) and
goes by that at every start, until the log says something else. If it went by what its settings say
now, a typing error could make a second group out of some of the servers.

**A number is used once** (`id_last`). A server that comes back without its log has forgotten its
votes, so it has to come back as another one. The list remembers the highest number there has been.

**A server goes in two steps.** First it is marked: from then on the host does without it. When the
cluster has changed, the leader takes it off the list. If it went off the list at once, the others
would stop sending to it, and it would never hear that it is out.

**A server that comes** is told of the servers that are in the group now. It answers only those: it
has no address of another one before it has the data.

**No change without a majority.** `without_node` refuses if most of the voters that would stay are
not there. The host would wait for them, and an administrator should learn at once that the wrong
server is about to go.

## Consequences

- The port for the others is that for clients plus 10,000 if nobody says anything else, as in Redis
  Cluster. PostgreSQL's 5432 becomes 15432.
- A group has at most 7 servers. More would make each commit wait for more disks and gain nothing.
