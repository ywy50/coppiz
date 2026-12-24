# Bug - A write to a frozen journal through a follower gets no answer and closes the connection again and again

## TL;DR

- **What fails:** a follower takes a write for a journal that is frozen, queues it
  and forwards it. The leader refuses it and closes the connection. The follower
  connects again and forwards it again.
- **Impact:** the client gets no answer. The two members reconnect about 1.6 times
  a second until the journal accepts entries again. The entry is slotted then,
  though its client may have given up.
- **Resolution:** **open.** v0.12.0 reconnects less often, but there the next open
  of the follower's directory ended in `DuplicateConflict`.

## Status

Open - 2026-12-24. Reproduced with v0.12.0 and v0.13.0.

## Reproduction

1. Start a cluster of two and set `journal.allow_append` to `false`.
2. Append an entry at the follower.

Expected: `journal_frozen` at once, as on the leader. Actual: no answer.

## Root cause

`onAppend` checks the size limit before it queues an entry, and not the freeze.
`refuseWrite` can only close the connection for a forwarded entry, because the
wire has no message that refuses one.

## Possible fix

Refuse `journal_frozen` where `too_large` is refused, in `onAppend` and
`onLocalAppend`. A write that was queued before the freeze still needs an answer to
the forward.

## References

- Code: `src/cluster/node.zig` (`onAppend`, `refuseWrite`)
- Related: [forwards that were dropped](2026-12-24-dropped-forward-strands-the-write-before-it.md)
