# Bug - An ordinary open accepts an entry that is not the one its slot was signed for

## TL;DR

- **What failed:** a slot carries the hash of the entry it orders
  (`entry_hash`). An ordinary open checks both signatures and the chain of
  slots, but never compares that hash with the entry stored beside the slot.
- **Impact:** a record that pairs a signed slot with another entry signed by
  the same author opens and reads as if it were the original. The chain then
  does not prove the content, only the order.
- **Resolution:** open. Present in v0.12.0 and on the current branch.

## Status

Open - 2026-12-24. Confirmed with the v0.12.0 library.

## Symptom and impact

There is no symptom, which is the problem. The entry has to carry a valid
signature of a member and fit the author's numbering, so this takes the
author's own key or a mix-up of two entries that author signed. A stranger who
edits the file is still caught by the signatures.

`verify-prefix` and a resumed `append-batch --checkpoint` do make the
comparison and refuse such a record with `Corrupt`.

## Reproduction

With the library, on an open node:

1. Sign two entries with the same author and `author_seq` but different
   payloads, `ordered` and `swapped`.
2. Build the next slot for `ordered` with `node.slotFor`.
3. Store that slot together with `swapped` through `node.store.append`.
4. Close the node and run `coppiz read`.

Expected: the open refuses the record. Actual: `1:2` reads `swapped`.

The same happens without the library: put the entry of the last record under
the slot of the record before it, recompute the CRC, and cut the file there.
`coppiz head` accepts it.

## Root cause

`FoldState.applyRecord` compares the hash only in the mode that `verify-prefix`
and the checkpoint resume use. The rule set for an ordinary open and for
records from a peer never had the comparison.
[PRD 0001](../../prds/0001-journal-core.md) says the chain covers content
through `entry_hash`, so the code falls short of its spec.

## Resolution

None yet. The comparison costs nothing extra, since a replay already computes
the hash. It is a new refusal for journals that open today, so it needs a
decision.

## Verification

Both procedures above, on the v0.12.0 library and on the current branch, with
the same result.

## Follow-up

Records from a peer go through the same rules, by reading the code. That path
was not run.

## References

- Investigation: none
- Code: `src/journal/chain.zig` (`applyRecord`, `applyDataChecked`),
  `src/journal/slot.zig`
- Spec: [PRD 0001](../../prds/0001-journal-core.md) *Slot layout*
