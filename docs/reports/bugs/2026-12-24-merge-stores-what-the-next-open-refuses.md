# Bug - Entries that a merge brings into a frozen journal make the directory unopenable

## TL;DR

- **What failed:** a part of a split cluster froze a journal
  (`journal.allow_append = false`) while the other part went on writing to it.
  When they met, the leader slotted those entries again and stored them, but its
  next open refused them.
- **Impact:** every command on that member ended in `JournalFrozen`. The other
  members refused the same records, so the cluster never agreed again. With a
  lower `journal.max_entry_bytes` instead of a freeze, the leader refused the
  entries for ever and the split did not end.
- **Resolution:** fixed in v0.13.0. Present in v0.12.0.

## Status

Fixed in v0.13.0 - 2026-12-24. Confirmed with the published v0.12.0 binary.

## Reproduction

1. Run a cluster of two members and append an entry.
2. Stop the second member. When the first leads alone, set
   `journal.allow_append` to `false` on it, and stop it.
3. Start the second member and append two entries when it leads alone.
4. Start the first member again, wait for them to agree, stop both, and read the
   journal on each.

Expected: both hold all three entries. Actual with v0.12.0 and with the first
builds of v0.13.0: the member that led the merge ends every command in
`JournalFrozen`.

## Root cause

A freeze and a size limit are for the leader that takes a new entry. In a merge
it slots what the other side took under that side's settings, and passes over the
limits. The record in the file does not say that it came from a merge. So every
follower, every backfill and every open applied the limits to it once more.

## Resolution

Only the leader that slots a new entry applies the two limits. A record that is
slotted was accepted by a leader, and its signature says so. `MergeSettling`
already works this way.

A frozen journal therefore can grow once more when a split ends, by what the
other side had acknowledged.

## Verification

- The steps above, and the same with a lower and a higher
  `journal.max_entry_bytes`: the members agree within 5 seconds, and nothing is
  missing.
- `a limit a journal got later takes back nothing that is slotted` in
  `src/journal/journal.zig`.
- 60 real clusters that were split at random, one in seven of the parts with such
  a setting of its own.

## References

- Code: `src/journal/chain.zig` (`admit`)
- Related: [checkpoints refused by the settle rule](2026-12-24-settle-rule-refuses-checkpoints-already-in-the-chain.md)
