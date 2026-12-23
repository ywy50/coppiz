# Bug - `checkpoint.pending_bytes` counts entries that earlier checkpoints already removed

## TL;DR

- **What failed:** the leader adds up removable payload and checkpoints early
  once it reaches `checkpoint.pending_bytes` (64 MiB by default). The sum
  includes everything earlier checkpoints have already removed.
- **Impact:** once a journal has reclaimed that much in total, the early
  trigger is always on. The leader then asks for a checkpoint on every tick
  that saw new data instead of once per `checkpoint.every_ms`, and each one
  that finds something expired rewrites the journal on every member.
- **Resolution:** open. Present in v0.12.0 and on the current branch.

## Status

Open - 2026-12-24. The count is measured. The extra checkpoints on a serving
cluster follow from the code and were not measured.

## Symptom and impact

A long-lived journal with expiring entries writes far more checkpoints than its
cadence asks for. No data is wrong: a checkpoint is only written when it has
something to remove.

## Reproduction

With the library: append twenty entries of 1,000 bytes that expire, move the
clock past their expiry and checkpoint. Repeat five times and ask
`Node.checkpointRemovalSet` after each checkpoint, adding up `payload_len`.

| After checkpoint | Bytes counted | Entries still removable |
|---|---|---|
| 1 | 20,000 | 0 |
| 2 | 40,000 | 0 |
| 3 | 60,000 | 0 |
| 4 | 80,000 | 0 |
| 5 | 100,000 | 0 |

Expected: 0 bytes each time.

## Root cause

[The fix for empty checkpoints](2026-08-30-removed-entries-re-enter-the-removal-set.md)
made the question "is there anything left to remove?" skip removed entries. The
byte count was left unfiltered on purpose, because an emission is gated by that
question. The gate stops empty checkpoints. It does not stop the trigger from
staying on.

## Resolution

None yet. Counting only entries that are not removed yet fixes it. It changes
when checkpoints are written, so it needs a decision.

The leader now reads running sums instead of walking the whole journal
(`Node.removableBytes`). The value is deliberately the same as before.

## Verification

The table above comes from a program against the public library API, run against
the v0.12.0 library and the current branch, with the same result.

## Follow-up

The default of 64 MiB is itself a placeholder
([research 0005](../../research/0005-checkpoint-cadence-defaults.md)). A
measurement of the cadence has to account for this defect.

## References

- Investigation: none
- Code: `src/journal/chain.zig` (`removableBytes`), `src/cluster/node.zig`
  (`driveCheckpoints`)
- Spec: [PRD 0002](../../prds/0002-ttl-and-staleness.md)
