# Bug - A leader that was evicted while it was away does not get in again

## TL;DR

- **What fails:** a leader that is down for longer than
  `membership.evict_after_ms` is removed from the cluster by its successor. When
  it comes back, nobody admits it again.
- **Impact:** writes sent to it get no answer. Writes that it took alone, before
  it met the others, stay in its directory and do not reach them. Nothing is
  deleted. `membership.evict_after_ms` is off by default.
- **Resolution:** **open.** In v0.12.0 the same case adds `merge` entries without
  end, and the others lack what the returning member took.

## Status

Open - 2026-12-24. Reproduced with v0.12.0 and with v0.13.0. An evicted follower
does get in again.

## Reproduction

1. Start a cluster of three with `cluster.heartbeat_ms = 150`,
   `cluster.suspect_after_ms = 1200` and `membership.evict_after_ms = 3000` in the
   genesis settings. Only the followers have the leader in their `[[peers]]`.
2. Append some entries and stop the leader for six seconds.
3. Start it again and append an entry to it.

Expected: a second `join` for it in the control journal, and an ack. Actual with
v0.13.0: it has every entry of the others, there is no `join`, and the append gets
no answer.

## Root cause

- Only a member that receives a `hello` writes a `join`. The others still know the
  address of the evicted leader and connect to it, so it never sends one.
- If it took writes alone, both sides have to agree whose chain stays. The rule
  asks the member table, and the two tables differ: in its own the returning leader
  is the most senior member, in the other it is none.

## Workaround

Leave `membership.evict_after_ms` at 0. Where it is set, choose a time longer than
any planned downtime. A returning leader gets in if another member is in its
`[[peers]]` and it took no writes alone.

## References

- Code: `src/cluster/node.zig` (`onHelloAck`, `admitNewcomer`, `chainThatStays`)
- Related: [evicting a member locked every directory](2026-12-24-evicting-a-member-locks-every-directory.md)
