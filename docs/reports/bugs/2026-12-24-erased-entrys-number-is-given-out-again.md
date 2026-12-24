# Bug - After a restart a member gives the number of an erased entry to a new one

## TL;DR

- **What failed:** a member finds its next entry number by looking at its newest entry
  in the journal. With `ttl.retain = none` a checkpoint erases entries together with
  their numbers. After a restart the member started from an older one and gave a number
  out twice. The same happened with a `join` it had forwarded and not seen slotted yet.
- **Impact:** the new entry is never slotted, or other members take it for the old one.
  It takes a follower whose newest entry was erased, and a restart.
- **Resolution:** fixed, unreleased (`dc73a1d`, `492c2fc`, `8af024a`). Present in v0.12.0.

## Status

Fixed, unreleased - 2026-12-24. Found by the simulator, and confirmed by reading
v0.12.0. Not reproduced with real processes.

## Symptom and impact

A write on that member gets no answer, or the member and the others disagree about an
entry. A single member is not affected: the checkpoint it writes itself is a newer
entry of its own.

## Reproduction

In the simulator: a journal with `ttl.retain = none` and expiring entries, and members
that die and start again.

## Root cause

`nextAuthorSeq` asked the fold only. Under `ttl.retain = none` nothing in the journal
says any more that the number was used.

## Resolution

Before a compaction erases a member's newest entry, its number goes into a small file,
`last-seq`, in the journal's directory. The same is done for a forwarded `join`, and for
an entry that was erased on the other side of a split before this member followed it. The
next number is one more than the higher of the two sources.

## Verification

`the number of an erased entry is known after a reopen` in `src/journal/store.zig`. The
simulator fails if any member gives a number out twice.

## Follow-up

A v0.12.0 executable ignores the file.

## References

- Investigation: none
- Code: `src/journal/store.zig` (`keepLastSeq`), `src/journal/journal.zig`
  (`nextAuthorSeq`, `compactRemoved`)
- Fix: `dc73a1d`, `492c2fc`, `8af024a`
