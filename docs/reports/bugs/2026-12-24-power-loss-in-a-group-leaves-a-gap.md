# Bug - A power loss while a group is written can leave a gap that refuses the open

## TL;DR

- **What failed:** a group's records reach the segment file in several writes
  before one shared sync. A file system may store later ones first. After a
  power loss the file can hold a hole with valid records behind it, and the
  open refuses that as damage (`Corrupt`).
- **Impact:** the journal does not open, although nothing is lost: the synced
  queue still holds every entry of the group.
- **Resolution:** fixed, unreleased (`b2a0adf`, `7dd655c`), for a directory no
  other member ever joined: the open cuts at the hole and takes the rest from the
  queue. Present in v0.12.0.

## Status

Fixed, unreleased - 2026-12-24. The refusal is confirmed on the published v0.12.0
executable with a hole made by hand. That a real power loss leaves such a hole
is inferred from how file systems order writes; none was observed.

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
queue, 67 records in all. Actual with v0.12.0: `error: Corrupt`.

## Root cause

The open tells a torn tail from damage by what follows. If a valid record comes
after the break, it is damage, and cutting there could delete good records.
That rule is right for single appends, where each record is synced before the
next is written. A group breaks the assumption.

## Resolution

Before it refuses, the open now looks into the queue. It cuts at the hole only if
every record behind it also waits there, and if the first missing record is not
older than the group. The replay of the queue then slots the entries again.
Damage to an older record is refused as before, whatever the queue holds.

The repair runs only if no other member ever joined, as the control chain on the
disk says. Slotting the queue again signs new slots for the same positions, and
another member, even one that has left, may hold the old ones. There the open
still refuses with `Corrupt`. A serving member does not need the repair: it syncs
every record of a segment before it writes the next.

## Verification

- The steps above: `Corrupt` with v0.12.0, all 67 records with the fix.
- `a hole that a power loss left in an unsynced group is filled from the queue`
  and `damage to an acknowledged record is refused whatever the queue holds`,
  both in `src/journal/journal.zig`, and `a hole is not repaired in a journal that
  another member may hold`, same file. The first puts one or two holes at every
  block of a group.
- The power was never cut. The tests write zeros where a block is missing.

## Follow-up

None.

## References

- Investigation: none
- Code: `src/journal/store.zig` (`appendGroup`, `cutTornTail`,
  `queueCovers`), `src/journal/journal.zig` (`appendGroup`)
- Fix: `b2a0adf`, `7dd655c`
- Related: [mid-file corruption in the queue](2026-08-28-queue-open-truncates-on-corruption.md)
