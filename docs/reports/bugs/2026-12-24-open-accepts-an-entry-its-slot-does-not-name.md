# Bug - An ordinary open accepts an entry that is not the one its slot was signed for

## TL;DR

- **What failed:** a slot carries the hash of the entry it orders
  (`entry_hash`). An ordinary open checks both signatures and the chain of
  slots, but never compares that hash with the entry stored beside the slot.
- **Impact:** a record that pairs a signed slot with another entry signed by
  the same author opens and reads as if it were the original. The chain then
  does not prove the content, only the order.
- **Resolution:** fixed, unreleased (`a21be99`): such a record is refused with
  `BadSignature`. Present in v0.12.0.

## Status

Fixed, unreleased - 2026-12-24. Confirmed on the published v0.12.0 executable.

## Symptom and impact

There is no symptom, which is the problem. The entry has to carry a valid
signature of a member and fit the author's numbering, so this takes the
author's own key or a mix-up of two entries that author signed. A stranger who
edits the file is still caught by the signatures.

`verify-prefix` and a resumed `append-batch --checkpoint` made the comparison
already and refuse such a record with `Corrupt`.

## Reproduction

With the library, on an open node:

1. Sign two entries with the same author and `author_seq` but different
   payloads, `ordered` and `swapped`.
2. Build the next slot for `ordered` with `node.slotFor`.
3. Store that slot together with `swapped` through `node.store.append`.
4. Close the node and run `coppiz read`.

Expected: the open refuses the record. Actual with v0.12.0: `1:2` reads
`swapped`.

The same happens without the library: put the entry of the last record under
the slot of the record before it, recompute the CRC, and cut the file there.
`coppiz head` accepts it with v0.12.0 and prints `error: BadSignature` with the
fix.

## Root cause

`FoldState.applyRecord` compared the hash only in the mode that `verify-prefix`
and the checkpoint resume use. The rule set for an ordinary open, for records
from a peer and for the control chain never had the comparison.
[PRD 0001](../../prds/0001-journal-core.md) says the chain covers content
through `entry_hash`, so the code fell short of its spec.

## Resolution

Every record is now held against its slot, in data journals and in the control
chain, at an open and when it arrives from a peer. A replay computes the hash
anyway, so the check costs next to nothing. A journal that holds such a record
opened before and no longer does.

## Verification

- The second procedure, on the published v0.12.0 executable and on the fix.
- `an entry under a slot that was signed for another one is refused` in
  `src/journal/journal.zig`.

## Follow-up

Records from a peer go through the same rules, by reading the code. No test
sends one.

## References

- Investigation: none
- Code: `src/journal/chain.zig` (`applyRecord`, `applyDataChecked`),
  `src/journal/slot.zig`
- Fix: `a21be99`
- Spec: [PRD 0001](../../prds/0001-journal-core.md) *Slot layout*
