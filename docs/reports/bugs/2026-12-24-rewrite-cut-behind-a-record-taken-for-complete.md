# Bug - A rewrite cut off exactly behind a record is taken for complete, and the end of the journal is deleted

## TL;DR

- **What failed:** a compaction or truncation that was killed while it wrote
  its last file could leave that file ending exactly behind a record. The next
  open took it for complete and deleted the old files, which held the rest.
- **Impact:** permanent loss of every record after the cut, without an error:
  the journal opened and was simply shorter.
- **Resolution:** fixed, unreleased (`915d40d`). Present in v0.12.0.

## Status

Fixed, unreleased - 2026-12-24. Confirmed on the published v0.12.0 executable
with a file cut by hand.

## Symptom and impact

`head` goes back to an earlier position after a crash. A single member has no
other copy. v0.12.0 wrote each record with a call of its own, so a kill between
any two calls left such a file. It needed no power loss.

## Reproduction

Run the commands of
[the neighbouring report](2026-12-24-crash-during-compaction-deletes-the-complete-journal.md#reproduction)
up to and including the first `coppiz head`. Then put all old files back and
cut the last new one behind its first record, which is 54 bytes of header plus
a record of 10,486,100 bytes.

```sh
cp "$old"/seg-* "$segments"
truncate -s 10486154 "$segments/seg-00000006"
coppiz head --dir "$data" --journal main
ls "$segments"
```

| | `head` | Files left |
|---|---|---|
| v0.12.0 | `1:19`, two records lost | `seg-00000004` to `seg-00000006` |
| fixed | `1:20`, everything the old files held | `seg-00000001` to `seg-00000003` |

## Root cause

The open called a new set complete when it had as many files as the old one
and every record in its last file decoded. A file that ends behind a record
passes both tests.

## Resolution

Two changes, each enough for a killed process:

- The open compares how far the records of both sets reach, so a shorter set
  never replaces a longer one
  ([ADR 0014](../../adrs/0014-keep-the-generation-whose-records-reach-furthest.md)).
- A rewrite now leaves its file ending inside a record until its last write.

## Verification

- The commands above, on the published v0.12.0 executable and on the fix.
- `a crash at any byte of a rewrite keeps every record of the old files` and
  `a kill between any two writes of a rewrite loses no record`, both in
  `src/journal/store.zig`.
- Not tested: a real power loss.

## Follow-up

None.

## References

- Investigation: none
- Code: `src/journal/store.zig` (`Rewriter`, `supersedes`, `reach`)
- Fix: `915d40d`
