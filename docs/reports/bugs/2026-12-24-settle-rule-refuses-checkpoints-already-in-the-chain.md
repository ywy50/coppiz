# Bug - `merge.settle_ms` refuses checkpoints that are already in the chain

## TL;DR

- **What failed:** no checkpoint may be written until `merge.settle_ms` (30 s) after a
  merge. The rule was also applied to checkpoints that a member reads back, at an
  open or while it catches up, and judged them by a merge that came later.
- **Impact:** a member could not open its directory any more, or could not catch up:
  `MergeSettling`. It takes a merge, a journal with checkpoints, and clocks that
  differ between members.
- **Resolution:** fixed, unreleased (`277f93c`). Present in v0.12.0.

## Status

Fixed, unreleased - 2026-12-24. Found by the simulator, and confirmed by reading
v0.12.0. Not reproduced with real processes.

## Symptom and impact

After a healed split, a restarted member refuses its own journal, or a member that is
behind closes its connection again and again.

## Reproduction

In the simulator: a split with expiring entries and clocks that differ, then a restart.

## Root cause

An open folds the control chain first, so the merge is known before the data journal
is read. Only time stamps say whether a checkpoint came before that merge, and they
come from the clocks of different members. The
[first fix](2026-08-30-merge-settle-bricks-reopen.md) excused checkpoints stamped
before the merge. A checkpoint written before it by a member whose clock is ahead was
still refused.

## Resolution

The rule binds only the leader that is about to write a checkpoint. One that is in the
chain has passed it there.

## Verification

`a checkpoint inside merge.settle_ms of a real merge entry is refused` in
`src/journal/chain.zig` checks both sides, and the worlds with checkpoints in
`LoopWorld: random splits heal into one chain with every acknowledged entry once`.

## Follow-up

A v0.12.0 member still refuses such a checkpoint.

## References

- Investigation: none
- Code: `src/journal/chain.zig` (`applyCheckpoint`)
- Fix: `277f93c`
- Spec: [PRD 0002](../../prds/0002-ttl-and-staleness.md) *Interaction with merges*
