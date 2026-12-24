# Bug - An expired entry shows again with an empty payload after a merge

## TL;DR

- **What fails:** with `ttl.action = delete` and `ttl.retain = header`, a member
  keeps the header of an entry that it erased. If its chain gives way in a merge,
  the leader slots that header again and starts its time to live anew.
- **Impact:** until it expires a second time, `read` prints the entry with an empty
  payload. The payload itself stays erased. With `ttl.retain = none` nothing shows.
- **Resolution:** **open.** v0.12.0 does the same.

## Status

Open - 2026-12-24. Reproduced with v0.12.0 and v0.13.0.

## Root cause

The state "removed" comes from the checkpoint that erased the entry. That
checkpoint belongs to the chain that gives way and has no effect in the other one.
The new slot has a new timestamp, from which the expiry is computed.

## Possible fix

Fold a data entry without its payload as removed: only a checkpoint leaves one.

## References

- Code: `src/journal/chain.zig` (`registerHashed`), `src/cluster/node.zig`
  (`takeRecords`)
- [ADR 0018](../../adrs/0018-settle-a-split-without-dropping-anything-first.md):
  checkpoints of the chain that gives way have no effect
