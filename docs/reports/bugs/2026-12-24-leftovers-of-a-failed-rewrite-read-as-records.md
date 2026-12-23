# Bug - Files left by a failed rewrite are read as a second copy of their records

## TL;DR

- **What failed:** when a compaction or truncation failed, for example on a
  full disk, the store went on with its old files and left the half-written
  new ones in the directory. A later open read them as part of the journal.
- **Impact:** the journal refused every command with `BadPrevHash`, also for
  records acknowledged after the failure. The records were still on the disk.
- **Resolution:** fixed, unreleased (`915d40d`). Present in v0.12.0.

## Status

Fixed, unreleased - 2026-12-24. Confirmed with the v0.12.0 library.

## Symptom and impact

It takes a journal of two or more segments, a rewrite that fails after its
first new file, a host that keeps the store open, and a head segment that
fills up before the restart. The first restart after that ends in
`BadPrevHash`.

`coppiz serve` stops when a checkpoint fails, so the state mostly concerns
hosts that embed the library and carry on after the error.

## Reproduction

With the library, on a journal whose segments hold one record each
(`node.store.seal_threshold = 200`):

1. Append four entries, so that the journal has several segments.
2. Create a directory with the name of the third new segment file. It stands
   for a full disk: the rewrite cannot create that file.
3. Call `node.store.compact`. It fails, and two new files stay behind.
4. Remove the directory, append one more entry, and close the node.
5. Open the directory again.

Expected: five records. Actual with v0.12.0: `BadPrevHash`.

## Root cause

The new files had names behind the head segment. When the head filled up, its
successor took the first of those names. The next one was still a copy of an
older segment, and nothing told the open that it was not the continuation.

## Resolution

A rewrite that fails deletes the files it made before the store goes on. A file
that an open cannot delete refuses the open, because the next segment could
take its name.

## Verification

- The steps above, against the v0.12.0 library and against the fix: `1:5`, no
  leftover file.
- `a rewrite that fails leaves nothing behind that a later open could read
  twice` in `src/journal/store.zig`.

## Follow-up

A directory that is already in this state still refuses to open. Its records
are intact in the older files, but no command removes the leftovers.

## References

- Investigation: none
- Code: `src/journal/store.zig` (`compact`, `truncate`)
- Fix: `915d40d`
- Decision: [ADR 0014](../../adrs/0014-keep-the-generation-whose-records-reach-furthest.md)
