# Bug - A stale mark that a merge slotted again counts only after a restart

## TL;DR

- **What failed:** when a merge slotted a stale mark of the other branch again, a
  running member ignored it. A member that read the same record from its disk or from a
  peer applied it. So members of one cluster disagreed about which entries are stale.
- **Impact:** different reads, and with `stale.cleanup = delete` a checkpoint removed
  different entries on different members. Where the target had been erased, a member
  refused its own journal.
- **Resolution:** fixed, unreleased (`cba6246`): the mark counts on every member.
  Present in v0.12.0.

## Status

Fixed, unreleased - 2026-12-24. Found by the simulator, and confirmed by reading
v0.12.0. Not reproduced with real processes.

## Symptom and impact

After a healed split an entry is hidden on one member and shown on another, until the
second one restarts.

## Reproduction

In the simulator: members mark entries during a split, the split heals, and one member
restarts.

## Root cause

The merge rule treated settings, checkpoints and stale marks of the losing branch alike:
slotted again, without effect. A live merge knows that a record is slotted again. A
record on the disk does not say so. For settings and checkpoints the fold can tell from
the author, and for a stale mark it did not try.

## Resolution

A mark counts wherever it is read. Its author was told that the entry is marked, so this
is also the answer it expects. It has no effect where its target is gone or where marks
are switched off. Settings and checkpoints of a losing branch stay without effect.

## Verification

`LoopWorld: random splits heal into one chain with every acknowledged entry once`
compares the whole state of all members, restarted ones included.

## Follow-up

In a cluster of both versions, v0.12.0 members still ignore such a mark while they run.

## References

- Investigation: none
- Code: `src/journal/chain.zig` (`markStale`, `applyDataChecked`)
- Fix: `cba6246`
- Spec: [PRD 0003](../../prds/0003-membership-and-leadership.md) *Partition and merge*
