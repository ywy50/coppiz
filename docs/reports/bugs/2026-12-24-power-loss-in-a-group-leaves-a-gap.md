# Bug - A power loss while a group is written can leave a gap that refuses the open

## TL;DR

- **What failed:** a group's records reach the segment file in several writes
  before one shared sync. A file system may store later ones first. After a
  power loss the file can hold a hole with valid records behind it, and the
  open refuses that as damage (`Corrupt`).
- **Impact:** the journal does not open, although nothing is lost: the synced
  queue still holds every entry of the group.
- **Resolution:** open. Present in v0.12.0 and on the current branch.

## Status

Open - 2026-12-24. The refusal is reproduced with a hole made by hand. That a
real power loss leaves such a hole is inferred from how file systems order
writes; none was observed.

## Symptom and impact

Only `append-batch --group` and `Node.appendGroup` share a sync between
records. The group was never acknowledged at that point, but everything before
it was, and that part cannot be read either while the journal refuses to open.

## Reproduction

1. Append a group of 5 records, then one of 60.
2. Overwrite 4,096 bytes of the segment with zeros, starting 4,096 bytes into
   the second group. Later records of the group stay valid.
3. Put the 60 entries back into `unslotted.queue`, as the queue sync had left
   them.
4. Run `coppiz head`.

Expected: the open cuts the segment at the hole and takes the rest from the
queue. Actual: `error: Corrupt`.

## Root cause

The open tells a torn tail from damage by what follows. If a valid record comes
after the break, it is damage, and cutting there could delete good records.
That rule is right for single appends, where each record is synced before the
next is written. A group breaks the assumption.

## Resolution

None yet. The queue holds what is needed to tell the cases apart: if every
record behind the hole is also in the synced queue, cutting loses nothing.

## Verification

The steps above, on v0.12.0 and on the current branch, with the same result.
The undamaged file opened with all 67 records before and after.

## Follow-up

Until this is fixed, a directory in this state needs a backup or a manual cut
of the segment at the hole. Neither has a runbook.

## References

- Investigation: none
- Code: `src/journal/store.zig` (`appendGroup`, `cutTornTail`,
  `findValidRecordAfter`), `src/journal/journal.zig` (`appendGroup`)
- Related: [mid-file corruption in the queue](2026-08-28-queue-open-truncates-on-corruption.md)
