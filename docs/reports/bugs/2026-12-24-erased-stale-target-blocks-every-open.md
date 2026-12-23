# Bug - With `ttl.retain = none`, removing a stale entry makes every later command fail with `UnknownTarget`

## TL;DR

- **What failed:** with `stale.cleanup = delete` and `ttl.retain = none`, a
  checkpoint erases a marked entry completely, its id included. The mark stays
  in the journal and names an entry that is no longer there, and the next open
  refused the mark.
- **Impact:** `read`, `head`, `append`, `status`, `doctor` and `serve` all ended
  in `UnknownTarget`. The data was intact but out of reach.
- **Resolution:** fixed, unreleased (`ab943e3`). A directory that v0.12.0 left
  in this state opens again with the fix.

## Status

Fixed, unreleased - 2026-12-24. Confirmed on v0.12.0.

## Symptom and impact

A journal with both settings works until the first checkpoint after a mark and
a restart. From then on no command can open it. A new member that fetches the
journal meets the same refusal, by reading the code; that was not run.

## Reproduction

```sh
data=$(mktemp -d)
printf 'listen = "127.0.0.1:7411"\n' > "$data/coppiz.toml"
coppiz init --dir "$data" --journal main
coppiz settings set --dir "$data" --journal main --key stale.enforce --value author
coppiz settings set --dir "$data" --journal main --key stale.cleanup --value delete
coppiz settings set --dir "$data" --journal main --key ttl.retain --value none
coppiz settings set --dir "$data" --journal main --key checkpoint.every_ms --value 100
id=$(coppiz append --dir "$data" --journal main --payload "marked")
coppiz mark-stale --dir "$data" --journal main --id "$id"
timeout 3 coppiz serve --dir "$data"
coppiz head --dir "$data" --journal main
```

Expected: `1:7`, the checkpoint. Actual with v0.12.0: `error: UnknownTarget`.

## Root cause

The rule for a stale mark needs its target in the table of entries. A replay
builds that table from what is on the disk, and there the target has become a
bare slot. So a mark that was valid when it was written failed when it was read
back.

## Resolution

The rule now asks where the mark comes from. For a record the leader accepted
earlier (`FoldState.applyAccepted`: a replay or a peer's record), an unknown
target is allowed if this journal has erased entries. A new mark for an entry
nobody wrote is still refused with `unknown_target`.

## Verification

- The commands above, on v0.12.0 and on the fix, and the fix on a directory
  v0.12.0 had already broken.
- `a checkpoint only ever removes data, and the journal opens after it` in
  `src/journal/journal.zig`, under both values of `ttl.retain`.

## Follow-up

A v0.12.0 executable still refuses such a journal, so going back to it is not
possible once a checkpoint has erased a marked entry.

## References

- Investigation: none
- Code: `src/journal/chain.zig` (`applyStale`, `applyAccepted`)
- Fix: `ab943e3`
- Spec: [PRD 0002](../../prds/0002-ttl-and-staleness.md)
- Related: [a marked control entry](2026-12-24-marking-a-control-entry-stale-bricks-the-journal.md)
