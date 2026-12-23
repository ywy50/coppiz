# ADR 0017 - The node and the read client use a frame's bytes in place; `decode` keeps handing out copies

## Status

Accepted - 2026-12-24. Decides [RFC 0005](../rfcs/0005-decode-ownership.md) as
option B, for the two callers that need it.

## Context

Decoding a message copied every variable-length part out of the frame. The node
did that for each replicated record although the frame stays in memory until the
record is handled. The RFC preferred to borrow only the records and to measure
first.

## Decision

`message.decodeBorrowed` returns a message whose parts point into the frame. The
node's loop and the client's page reader use it. Both keep the frame until they
are done and copy what they keep longer. `message.decode` still returns copies,
and is what everybody else calls.

One parser serves both, so checks, refusals and their order are the same.

Borrowing every part instead of only the records turned out to be the smaller
change: one switch in the parser instead of a rule per field.

## Consequences

- A handler that keeps a part of a message must copy it. A forgotten copy is a
  use after free, not a compile error.
- Handling frames on several threads would have to revisit this.
- Encoding and decoding an append of 256 bytes takes about 180 instructions
  instead of 960, in a benchmark of the codec alone. The effect on a whole
  cluster has not been measured here.

## References

- Code: `parse` and `decodeBorrowed` in `src/net/message.zig`, `onFrame` in
  `src/cluster/node.zig`, `read` in `src/net/client.zig`
