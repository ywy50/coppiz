# ADR 0014 - After an interrupted rewrite, keep the segment files whose records reach furthest

## Status

Accepted - 2026-12-24.

## Context

Compaction and truncation write a new set of segment files beside the old one
and then delete the old one. A crash can leave both sets, one and a half, or
parts of each, and the names do not say which file belongs where. The open has
to choose, and the choice deletes the other set.

Until now it compared counts: the newer set was complete if it had as many
files as the older one and its last file was not torn. That lost journals in
both directions, once
[after the first deletion](../reports/bugs/2026-12-24-crash-during-compaction-deletes-the-complete-journal.md)
and once
[when a file ended exactly behind a record](../reports/bugs/2026-12-24-rewrite-cut-behind-a-record-taken-for-complete.md).

A marker file that names the current set would answer the question directly. It
would be a change of the on-disk format, and older versions would ignore it.

## Decision

The open decides by what the files hold. It follows each set's chain of slot
hashes from the start and compares the last record each one leads up to.

| Old set | Kept |
|---|---|
| whole | the new one if its records reach at least as far, else the old one |
| missing files | the new one: old files are deleted only after it was complete |
| damaged | the new one if it has as many files and its last one is whole, else the old one |

Four rules make that reliable:

1. A rewrite's file ends inside a record until its last write.
2. The names of new files are synced before the first old file is deleted, and
   the newest old file goes first.
3. A rewrite that fails deletes the files it made before the store goes on.
4. The open deletes the set it did not choose only after the chosen one has
   loaded. If it cannot delete a file, it refuses the open, because the next
   segment could take that file's name.

## Consequences

- No crash of the process loses a record that was acknowledged. Tests cut a
  rewrite at every byte and leave every subset of the old files behind.
- An open that is refused leaves every copy on the disk.
- An open refuses where it used to ignore a failed deletion, for example in a
  directory it may not write to.
- Directories are now synced when a journal or a segment is created and before
  old files are deleted, unless `storage.fsync = never`. `coppiz init` makes
  nine syncs instead of five. Each new segment and each compaction costs one
  more. An append makes as many as before.
- Reading both sets to compare them costs time, but only after an interrupted
  rewrite. A journal with one set never pays for it.
- A real power loss was not tested.
- This is about whole sets of files. A hole inside the last segment is a separate
  case with a stricter rule: the open fills it from the queue only if everything
  from the hole on waits there and no other member ever joined, because the
  records get new slots
  ([report](../reports/bugs/2026-12-24-power-loss-in-a-group-leaves-a-gap.md)).

## References

- Code: `loadJournal`, `fileSpan`, `supersedes`, `reach`, `deleteReplaced`,
  `syncDir` and `Rewriter` in `src/journal/store.zig`
- Reports: the two above, and
  [the leftovers of a failed rewrite](../reports/bugs/2026-12-24-leftovers-of-a-failed-rewrite-read-as-records.md)
- Spec: [PRD 0001](../prds/0001-journal-core.md) *Storage*
