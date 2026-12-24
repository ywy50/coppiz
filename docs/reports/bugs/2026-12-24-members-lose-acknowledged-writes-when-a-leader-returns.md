# Bug - When a killed leader returns, members lose writes they had acknowledged and stay behind

## TL;DR

- **What failed:** in a cluster of three, the leader is killed, the other two
  elect a new one and accept writes, and the old leader comes back. Afterwards one
  or both of those two no longer hold the writes they had acknowledged, and do not
  get later ones either.
- **Impact:** wrong reads on those members that stay wrong. In about a third of
  the runs only the returned leader still held the writes, so there was one copy
  left. In one of 14 runs on v0.12.0 an acknowledged write was on no member at all.
- **Resolution:** fixed, unreleased (`27756f0`, `277f93c`, `dc73a1d`, `492c2fc`).
  Present in v0.12.0. All members have to run the new version.

## Status

Fixed, unreleased - 2026-12-24. Reproduced on the published v0.12.0 executable in
most runs, and on a development build from before the fix.

## Symptom and impact

Nothing reports the state. The members' `head` positions and the length of their
reads differ. In some runs the three never agreed on a leader again, and in some
a write to one of the two got no answer.

## Reproduction

Three `coppiz serve` processes on one machine, `cluster.heartbeat_ms = 300` and
`cluster.suspect_after_ms = 8000`, all killed with SIGKILL when they stop:

1. Write 20 numbered entries through each member and wait until all agree.
2. Kill the leader. The other two agree on a new one.
3. Write 20 more through each of the two and wait until they agree.
4. Start the old leader again and wait up to 30 seconds for one leader.
5. Write 5 more through each member. If one gives no answer within 8 seconds, kill
   and restart it. Wait 8 seconds, stop all three, and compare what `coppiz read`
   prints for each directory. Only acknowledged entries count.

Expected: every acknowledged entry on every member. Actual, 14 runs each:

| Outcome | v0.12.0 | Before the fix |
|---|---|---|
| nothing missing anywhere | 2 | 1 |
| one member lacks the 40 entries from step 3 | 6 | 6 |
| two members lack them, only the returned leader has them | 5 | 4 |
| no agreed leader after 30 seconds, some entries from step 5 missing | 1 | 3 |

The entries from step 1 were never missing. Members that lacked the 40 also lacked
the entries of step 5. In one v0.12.0 run one of those was missing on all three. A
write in step 5 got no answer in 5 of 14 runs with either version.

The second column is a development build that had everything but this fix. The runs
were too few to tell the two apart.

## Root cause

The returning leader outranks the new one, so the other two have to give way and hand
over what they wrote. Four mistakes in how the node loop did that:

- While the leader merged one member's branch, the offer of the second was ignored.
- A branch that two members brought was slotted twice, or without end.
- The giving member could cut its control chain before the leader had read it.
- The point where the chains parted was remembered from the last election, which is
  wrong after a restart or a second split.

There was a fifth, for a moment only: between cutting its chain and fetching the other
one a member lacks its own entries. If the leader disappeared then, it went on without
them.

## Resolution

Nobody drops anything before the leader of the chain that stays has said that it holds
all of it, and what is cut stays in a file until it has come back
([ADR 0018](../../adrs/0018-settle-a-split-without-dropping-anything-first.md)). A leader
that was only away follows first and is then elected again, so this scenario mostly needs
no merge any more.

A cluster in which one member still runs v0.12.0 can lose or double entries in a split.
Upgrade every member while the cluster is whole.

## Verification

@VERIFY@

## Follow-up

None. Clusters of more than five members were not tested.

## References

- Investigation: none
- Code: `src/cluster/node.zig`, section "settling a split"
- Fix: `27756f0`, `277f93c`, `dc73a1d`, `492c2fc`
- Spec: [PRD 0003](../../prds/0003-membership-and-leadership.md) G7
- Related: [a three-member merge strands the losing branch's follower](2026-08-30-three-member-merge-strands-the-losing-follower.md),
  resolved in August
