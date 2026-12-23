# ADR 0013 - Check journal records ahead on threads, and fold and refuse on one

## Status

Accepted - 2026-12-24. Replaces the windows of v0.9.0, which had no record.

## Context

A replay has to name the first record that is wrong, by the first rule it
breaks. Members of a cluster refuse the same record for the same reason only if
that order is fixed. Checking signatures takes almost all of the time and does
not depend on the order.

v0.9.0 split the two by reading up to 1,024 records, starting threads for that
window, and folding it when all of them were done. The threads were started and
joined again for every window, and they waited while the next one was read.

## Decision

One thread, the caller's, folds every record in order and is the only one that
refuses. Up to seven others work ahead of it and only ever say "this record's
signatures and payload hash are valid".

- Records are handed over in pieces of 64, or fewer when they hold 64 KiB.
- A record nobody vouched for is checked again when its turn comes. That check
  names the refusal, so its place among the other rules is the old one.
- An unreadable or undecodable record also waits for its turn.
- The caller helps with checking instead of waiting. If no thread can start, it
  does all the work.
- Threads start only when a replay is worth it. A record counts as two
  signatures, and 4 KiB of payload as one more. The first thread starts at 1,024
  signatures (512 small records), and each further 512 add one.
- They last for one open, one group, one resume from a checkpoint or one
  archive audit, and are gone before the call returns.
- Only journals of a single member use threads, as in v0.9.0.

## Consequences

- The outcome cannot depend on the number of threads or their timing. Tests
  compare it with a one-record-at-a-time replay for 15 kinds of damage.
- Memory for a replay is a few buffers of 512 KiB and does not grow with the
  journal, unless one record is larger.
- The threads come from `std.Thread`, not from the host's `std.Io`. A host that
  opens a long journal sees them for the length of the call
  ([PRD 0005](../prds/0005-embedding-the-library-as-the-product.md), goal 5).
- A cluster's journals are still checked by one thread. Lifting that is one
  condition in `Workers.prepare`, and needs its own measurement.
- The node loop uses the same split without threads: records that arrive together
  have their signatures checked in one batch (`FoldState.verifyAhead`) and are then
  folded one by one. A record the batch does not accept is checked again at its
  turn.

## References

- Code: `Workers`, `Grain` and `Replay` in `src/journal/chain.zig`,
  `replayChunks` in `src/journal/store.zig`
