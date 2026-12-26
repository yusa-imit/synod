# ADR-011: Messages on a wire

## Status

Accepted. Fixes the format that ADR-005 left to adapters.

## Context

Messages went from node to node only inside the simulator, as values. Between machines they need
bytes: with a version, so that nodes of two releases can talk during an upgrade, and with a
checksum, since TCP's is 16 bits wide and lets a damaged packet through now and then. An entry that
changed on its way would be stored, acknowledged and applied, and the nodes would differ for good.

The bytes come from a socket, so nothing about them can be assumed.

## Decision

**One frame per message** (`src/wire.zig` has the layout): 40 bytes of header, with the length of
the frame, the protocol version, the kind, an XXH64 checksum over everything else, term, sender and
receiver, and a body with fixed fields for each kind. Integers are little-endian.

- **An own layout and not MessagePack or CBOR**, both of which sigil has. There are eight messages
  with fixed fields, so a format that describes itself has nothing to describe, and it would allow
  many encodings of one message, each a case for the decoder. `synod` also depends on nothing
  (ADR-001). In return a layout must be kept by hand; a test has the bytes of a frame in it.
- **The length comes first.** A reader knows from four bytes how much to wait for, and refuses a
  length that no message within its `Message.Limits` has before it stores anything.
- **An entry does not carry its index.** It follows from `prev_log_index`, so entries that are not
  contiguous cannot be written down.
- **One message has one frame.** A flag is 0 or 1, unused bytes are zero, and nothing may follow the
  body. What `decode` accepts can be encoded again to the same bytes, and that is what is tested.

**`decode` checks the form, the node the meaning.** `decode` never reads outside the frame,
allocates nothing, and returns an error for whatever is not a frame. Terms, versions and
configurations go through `Message.validate`, which every node calls on every message already.

**A new version** changes `protocol_version_current`, and the layout of the body if it must. The
header stays, because it holds the version. A node refuses versions outside
`protocol_version_min..protocol_version_current`, so a release that sends a new version comes after
one that understands it.

**The checksum is XXH64**, the one that strata has in its log. The XXH3 of Zig 0.17.1 and its CRCs
read 0.45 GB/s on the machine where they were measured, less than a fast network brings, and XXH64
reads 7 GB/s or more.

**The checksum is against accidents.** It is not a secret, so whoever can write to a node's port can
speak for any other node. Nodes belong on a network of their own until messages are authenticated.

## Consequences

- 40 bytes for each message and 13 for each entry. A heartbeat is 76 bytes.
- Entries longer than 4 GiB do not exist; `Message.Limits.entry_bytes_max` is a `u32` anyway. A
  snapshot has to fit into one frame, as it has to fit into memory (ADR-009).
