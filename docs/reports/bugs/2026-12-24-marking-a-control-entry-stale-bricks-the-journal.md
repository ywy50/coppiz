# Bug - Marking a settings entry, a mark or a checkpoint stale makes the journal unopenable after the next checkpoint

## TL;DR

- **What failed:** `mark-stale` accepts any entry of the author, also a journal
  setting, an earlier mark or a checkpoint. With `stale.cleanup = delete` the
  next checkpoint dropped that entry's payload like any other. A replay needs
  the payload, so the journal could never be opened again.
- **Impact:** every command failed, with the default `ttl.retain = header` too:
  `BadControlPayload` for a mark, `InvalidSettings` for a setting, and
  `UnknownTarget` for both under `ttl.retain = none`.
- **Resolution:** fixed, unreleased (`ab943e3`): a checkpoint removes data
  entries only. A journal that is already damaged this way is not repaired.

## Status

Fixed, unreleased - 2026-12-24. Confirmed on v0.12.0.

## Symptom and impact

The mark itself succeeds. The damage happens at the next checkpoint and shows
at the next open. It takes an author who passes the id of something other than
a data entry, for example an id copied from `read --include-stale`.

## Reproduction

```sh
data=$(mktemp -d)
printf 'listen = "127.0.0.1:7412"\n' > "$data/coppiz.toml"
coppiz init --dir "$data" --journal main
coppiz settings set --dir "$data" --journal main --key stale.enforce --value author
coppiz settings set --dir "$data" --journal main --key stale.cleanup --value delete
coppiz settings set --dir "$data" --journal main --key checkpoint.every_ms --value 100
id=$(coppiz append --dir "$data" --journal main --payload "marked")
coppiz mark-stale --dir "$data" --journal main --id "$id"
mark=$(coppiz read --dir "$data" --journal main --include-stale | awk '$3 == "stale" { print $2 }')
coppiz mark-stale --dir "$data" --journal main --id "$mark"
timeout 3 coppiz serve --dir "$data"
coppiz head --dir "$data" --journal main
```

Expected: `1:7`. Actual with v0.12.0: `error: BadControlPayload`.

## Root cause

The removal rule looked at expiry and stale marks, not at the kind of the
entry. The fold needs what `settings`, `stale` and `checkpoint` entries say, on
every replay.

## Resolution

The fold records each entry's kind (`EntryInfo.kind`), and only `data` entries
enter the set a checkpoint removes. Marking a control entry is still accepted
and hides it from default reads; its content stays.

A v0.12.0 member of the same cluster still removes marked control entries. The
two then hold different bytes for that entry.

## Verification

- The commands above, on v0.12.0 and on the fix. A directory v0.12.0 had
  already broken stays broken with the fix, as expected: the payload is gone.
- `a checkpoint only ever removes data, and the journal opens after it` in
  `src/journal/journal.zig` marks a data entry, a mark and a setting, under
  both values of `ttl.retain`, and checks that the setting still applies.
- Not run: a cluster of both versions.

## Follow-up

Whether `mark-stale` should refuse a control entry in the first place is not
decided. It would be a new refusal.

## References

- Investigation: none
- Code: `src/journal/chain.zig` (`removedBy`, `Removable.add`, `EntryInfo`)
- Fix: `ab943e3`
- Spec: [PRD 0002](../../prds/0002-ttl-and-staleness.md)
- Related: [an erased target](2026-12-24-erased-stale-target-blocks-every-open.md)
