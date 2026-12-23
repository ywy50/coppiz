# Bug - A crash while a compaction deletes the old files makes the next open delete the complete journal

## TL;DR

- **What failed:** a compaction writes a complete new set of segment files and
  then deletes the old ones. If the process died after the first deletion, the
  next open kept the leftover old files and deleted the new, complete set.
- **Impact:** permanent data loss in a journal of two or more segments (64 MiB
  each). Every record of the deleted old files was gone, and the journal
  usually refused to open afterwards (`BadPrevHash`). Only journals that
  compact are affected: a TTL with `ttl.action = delete`, or
  `stale.cleanup = delete`.
- **Resolution:** fixed, unreleased (`915d40d`). Present in v0.12.0.

## Status

Fixed, unreleased - 2026-12-24. Confirmed on the published v0.12.0 executable.

## Symptom and impact

After a crash during a checkpoint's compaction, commands end in `BadPrevHash`
or, in a program that uses the store directly, the journal is shorter. The
files that held the rest have been deleted by that open. In a cluster the other
members still hold the records. A single member has no other copy.

## Reproduction

The commands build a journal of three segments, let a server compact it, and
then put back the two old files that a crash after the first deletion leaves
behind. They need about 500 MB in the temporary directory and port 7413.

```sh
data=$(mktemp -d)
old=$(mktemp -d)
printf 'listen = "127.0.0.1:7413"\n' > "$data/coppiz.toml"
coppiz init --dir "$data" --journal main
coppiz settings set --dir "$data" --journal main --key stale.enforce --value author
coppiz settings set --dir "$data" --journal main --key stale.cleanup --value delete
coppiz settings set --dir "$data" --journal main --key checkpoint.every_ms --value 100
id=$(coppiz append --dir "$data" --journal main --payload "marked")
for i in $(seq 15); do head -c 10485760 /dev/zero | coppiz append --dir "$data" --journal main --payload-file - > /dev/null; done
coppiz mark-stale --dir "$data" --journal main --id "$id"
segments=$(dirname "$data"/*/seg-00000003)
cp "$segments"/seg-* "$old"
timeout 10 coppiz serve --dir "$data"
coppiz head --dir "$data" --journal main
cp "$old/seg-00000002" "$old/seg-00000003" "$segments"
coppiz head --dir "$data" --journal main
ls "$segments"
```

| | First `head` | Second `head` | Files left |
|---|---|---|---|
| v0.12.0 | `1:21` | `error: BadPrevHash` | `seg-00000002`, `seg-00000003` |
| fixed | `1:21` | `1:21` | `seg-00000004` to `seg-00000006` |

Below the command line, a store of 25 records in many small segments opened
with 20, 17, 14, 11, 8, 5 or 2 records, depending on how many old files were
already gone.

## Root cause

Both sets are on the disk while the old one is being deleted, and the open has
to choose. It took the newer set for complete only if it had as many files as
the older one. That rule came from
[an earlier fix](2026-08-30-generation-recovery-partial-new.md) for the crash
*before* the new set is complete. Once a deletion has happened the older set
has fewer files, so the complete one no longer matched and was deleted.

## Resolution

The open now reads what the files hold
([ADR 0014](../../adrs/0014-keep-the-generation-whose-records-reach-furthest.md)).
It keeps the newer set if its records reach at least as far as the older set's,
or if the older set is missing files. It deletes the other set only after the
kept one has loaded. The names of the new files are synced before the first
old file goes, and the newest old file goes first.

An already damaged directory is not repaired: the records are gone.

## Verification

- The commands above, on the published v0.12.0 executable and on the fix.
- `a crash while the old files are deleted never loses the rewritten journal`
  in `src/journal/store.zig`: every subset of the old files left behind, for a
  fresh compaction and for one that was appended to since.
- `an open that is refused deletes nothing`, same file.
- Not tested: a real power loss.

## Follow-up

None for this window. The neighbouring ones have their own reports:
[a rewrite cut behind a record](2026-12-24-rewrite-cut-behind-a-record-taken-for-complete.md)
and [the leftovers of a failed rewrite](2026-12-24-leftovers-of-a-failed-rewrite-read-as-records.md).

## References

- Investigation: none
- Code: `src/journal/store.zig` (`compact`, `loadJournal`, `supersedes`,
  `deleteReplaced`)
- Fix: `915d40d`
