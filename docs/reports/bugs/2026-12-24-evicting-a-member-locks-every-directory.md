# Bug - Evicting a member that ever wrote an entry locks every directory of the cluster

## TL;DR

- **What failed:** when a member left the cluster, its public key left the member
  table. The next open checks the signatures of all entries against that table and
  no longer knew who had signed the entries of the member that was gone.
- **Impact:** every member that had stored the `leave` refused every command with
  `UnknownAuthor` after its next restart, and a new member could not fetch the
  journal. Nothing was deleted. It takes `membership.evict_after_ms`, which is off
  by default, and a member that had written an entry or led a term.
- **Resolution:** fixed in v0.13.0. Present in v0.12.0. Locked directories open
  again.

## Status

Fixed in v0.13.0 - 2026-12-24. Confirmed with the published v0.12.0 binary.

## Reproduction

1. Start a cluster of two members with `membership.evict_after_ms = 3000` and
   `cluster.suspect_after_ms = 1200` in the genesis settings.
2. Append an entry on the follower and one on the leader.
3. Stop the follower, wait six seconds, and stop the leader.
4. Read the journal in the leader's directory.

Expected: both entries. Actual with v0.12.0: `error: UnknownAuthor`.

## Root cause

A data journal is folded after the whole control chain, so it sees the members of
today, not those of the time when an entry was slotted.

## Resolution

The fold keeps the keys of members that have left. They are used to check what is
slotted already. A new entry has to come from a present member: the leader refuses
others with `UnknownAuthor`, also when they admit somebody. The list follows from
the control chain, so there is nothing new in the files, and it is not part of the
fold's hash.

## Verification

- The steps above: both entries.
- `what a member wrote and slotted is still there after it has left` in
  `src/journal/journal.zig`, `a member that has left admits nobody` in
  `src/cluster/node.zig`.

## References

- Code: `src/journal/chain.zig` (`former`, `memberEver`), `src/cluster/membership.zig`
