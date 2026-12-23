# ADR 0016 - `follow` compares every byte at every poll and verifies only what is new

## Status

Accepted - 2026-12-24.

## Context

`coppiz follow` looks for new records every 100 ms and lets other processes
write in between. Each look opened the directory and verified the whole
journal, although nearly always nothing had changed.

The cheap test for "nothing changed" is a file's size and time stamps. It is
wrong for damage that leaves no trace in them, such as a decaying disk or a
tool that restores the times. v0.12.0 notices such damage at the next look, and
that must not get worse.

## Decision

`follow` keeps the verified node in memory between two looks and gives the
directory back. Each look still reads every byte an open reads, from the same
files in the same order, and compares it with a digest of what was verified.

- **The same bytes:** the earlier result stands. Only the signature work on
  identical bytes is skipped.
- **More records behind the same bytes** in the last segment of a data journal:
  they pass every check an open applies and join the node.
- **Anything else,** any error included: the node is dropped and the directory
  is opened from scratch, which recovers or refuses as before.

Sizes and time stamps are never taken as a sign that nothing changed. The
digest is AEGIS-128 or keyed BLAKE3, with a random key that never leaves the
process.

## Consequences

- An idle `follow` costs reading the journal ten times a second from the page
  cache. On a very large journal that is still a lot of memory traffic. Trusting
  the time stamps would avoid it and was turned down for the reason above.
- Damage to an old record is still reported at the next look.
- One narrow case is weaker than before: a file that is damaged while it is
  noted, good while it is verified, and damaged in the same way again before the
  open ends. The next look then sees what it noted.
- `follow` holds the node's memory for as long as it runs.
- `follow` against a serving node is unchanged. It asks the node each time.

## References

- Code: `src/journal/parked.zig`, `src/crypto/mac.zig`, `Records.scan` in
  `src/main.zig`
- Measurement: [research 0011](../research/0011-cost-of-a-command.md)
