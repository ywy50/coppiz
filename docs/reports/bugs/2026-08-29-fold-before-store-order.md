# Bug - A write that the disk refuses leaves the fold one record ahead of the file, and the journal does not open again

## TL;DR

- **What failed:** a member took a record into its memory (the fold) before it
  wrote the record to the segment. When the disk refused the write, the member
  went on with a record that the file did not have.
- **Impact:** everything stored behind it chained to the missing record. The
  writes were acknowledged, and the next open refused the whole journal with
  `BadPrevHash`. One write that does not fit on a nearly full disk was enough.
- **Resolution:** fixed in v0.13.0. Present in v0.12.0.

## Status

Fixed in v0.13.0 - 2026-12-24. Confirmed with the published v0.12.0 binary.

This report was first recorded on 2026-08-29, wrongly marked as resolved, and
reopened on 2026-08-31 because the fix it named did not exist.

## Symptom and impact

A leader answers the write that does not fit with `failed`, and later smaller
ones with an ack. Its reads show them. After a restart no command opens the
journal, and followers do not have the acknowledged writes either.

A follower stops when it cannot store a record, but took the records that
already waited in its mailbox first, with the same result.

With `storage.fsync = every` a failing sync had a second effect. The refused
record stayed in the segment, though the disk may never get its bytes: after a
failed sync, Linux reports the next one as good.

## Reproduction

1. Start `coppiz serve` with a file size limit of 60,000 bytes (`RLIMIT_FSIZE`,
   with `SIGXFSZ` ignored). It stands for a full disk.
2. Append ten entries of 4,000 bytes, one of 30,000 and six of 10.
3. Stop the member and read the journal.

Expected: sixteen entries, all but the large one. Actual with v0.12.0:
`error: BadPrevHash`.

For the follower, set the limit on a running follower with `prlimit` and append
the large entry and twenty small ones at the leader in one go. With v0.12.0 the
follower's journal did not open again in 3 of 8 runs.

## Root cause

`Node.applyReplicated`, `appendControl` and `checkpointForBroadcast` changed the
fold and then called the store. Only `Node.append` had the other order. Nothing
undid the first step when the second failed, and a leader did not stop either.

## Resolution

- For a `data` entry, the fold checks the record, the store writes it, and only
  then does the fold take it. A write that fails leaves both as they were.
- An append that fails, in the write or in the sync, cuts the file back to where
  it was. The next one writes all of its bytes anew. The same holds for the
  queue and for the file of a new segment.
- For all other kinds the check and the effect are one step, so the fold still
  comes first. If the store then fails, it refuses every further write
  (`StoreBroken`), and the member stops. The next start reads the files.
- A leader does not slot a queued entry before an earlier one that the disk
  refused.

## Verification

- The steps above: all acknowledged entries are there, in 1 of 1 and 8 of 8 runs.
- `src/journal/store.zig`: `an append that the disk fails leaves the store as it
  was`, `a segment that the disk does not let start leaves no file between two
  others`.
- `src/cluster/node.zig`: `what a leader acknowledges behind a write the disk
  refused is in the journal`, `a control record the disk refuses ends the
  member, and the journal opens again`, `a queued entry the disk refuses is not
  passed by the ones behind it`, `a write whose sync fails is in neither file,
  and the ones behind it are done`.

## References

- Code: `src/journal/journal.zig` (`applyReplicated`, `foldAndStore`),
  `src/journal/store.zig` (`takeBack`, `broken`), `src/journal/chain.zig`
  (`admitData`, `registerData`), `src/cluster/node.zig` (`loopMain`)
- Related: [a follower that swallowed the failure](2026-08-29-onslot-swallows-store-write-failure.md)
