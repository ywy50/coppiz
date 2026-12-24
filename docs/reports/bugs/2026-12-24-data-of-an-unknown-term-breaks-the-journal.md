# Bug - A data record of a term the control chain does not have breaks the journal for good

## TL;DR

- **What failed:** a member could store a data record of a new term before it had the
  `epoch` entry that opens that term. The next open skipped the record but left it in
  the file, and the next append was written behind it with the wrong predecessor.
- **Impact:** the journal does not open any more: `BadPrevHash`. It takes a crash or a
  damaged control chain at the wrong moment, then one write.
- **Resolution:** fixed, unreleased (`dc73a1d`, `492c2fc`). Present in v0.12.0. The
  open also repairs a directory with such records if nothing was written behind them.

## Status

Fixed, unreleased - 2026-12-24. Found by the simulator, and confirmed by reading
v0.12.0.

## Symptom and impact

Two steps. First the entries of the newest term are missing from reads although they
are on the disk. Then, after the next append, every command ends in `BadPrevHash`.

## Reproduction

Damage or cut the last record of the control chain of a member whose last control
record is an `epoch` entry, on a journal with entries of that term. The comparison of
v0.12.0 with this version does that at 15 places in one file:

| | Entries `read` shows |
|---|---|
| v0.12.0 | the 4 of the first term |
| this version | all 8, the last 4 under new positions |

## Root cause

The rule refused a record of a later term only as the very first record of a journal.
Anywhere else it was folded live, and skipped at an open, because the open knew the
term was missing. The skipped record stayed in the file, and nothing cut it before the
next write.

## Resolution

- A data record of a term the control chain does not have is refused. The control
  chain has to come first.
- An open that finds such records puts their entries into the queue, cuts the records
  off, and slots the entries again.
- A cut during a merge keeps no data that the shortened control chain does not cover.

**Visible difference:** after damage to a last control record that is an `epoch` entry,
`read` shows the entries of that term. v0.12.0 hid them.

## Verification

`data of a term that the control chain lacks is queued again by the open` and `a cut
leaves no data that the control chain does not cover`, both in `src/cluster/node.zig`.

## Follow-up

A journal in which v0.12.0 has already written behind such a record is not repaired.

## References

- Investigation: none
- Code: `src/journal/chain.zig` (`applyDataChecked`), `src/journal/journal.zig`
  (`requeueSkipped`, `fitting`)
- Fix: `dc73a1d`, `492c2fc`
