# Bug - When a killed leader returns, members lose writes they had acknowledged and stay behind

## TL;DR

- **What failed:** in a cluster of three, the leader is killed, the other two
  elect a new one and accept writes, and the old leader comes back. Afterwards one
  or both of those two no longer hold the writes they had acknowledged, and do not
  get later ones either.
- **Impact:** wrong reads on those members that stay wrong. In about a third of
  the runs only the returned leader still held the writes, so there was one copy
  left. In one of 14 runs on v0.12.0 an acknowledged write was on no member at all.
- **Resolution:** open. Present in v0.12.0 and in the unreleased version.

## Status

Open - 2026-12-24. Reproduced on the published v0.12.0 executable and on the
unreleased build, in most runs. The cause is not known.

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

| Outcome | v0.12.0 | Unreleased |
|---|---|---|
| nothing missing anywhere | 2 | 1 |
| one member lacks the 40 entries from step 3 | 6 | 6 |
| two members lack them, only the returned leader has them | 5 | 4 |
| no agreed leader after 30 seconds, some entries from step 5 missing | 1 | 3 |

The entries from step 1 were never missing. Members that lacked the 40 also lacked
the entries of step 5. In one v0.12.0 run one of those was missing on all three. A
write in step 5 got no answer in 5 of 14 runs with either version.

The runs were too few to tell the two versions apart.

## Root cause

Not known. The old leader outranks the new one by seniority, so its return makes
the other two the losing side of a merge: they drop their branch and fetch the
survivor's. The deterministic simulator heals a partition of three members
(`LoopWorld: a three-member partition elects a second leader and heals`). It does
not kill and restart a member.

## Resolution

None yet. Until there is one, compare `coppiz head` on every member after a
failover, and keep the returned leader's directory: it may be the only complete
one. A member that stays behind would have to fetch the journal again as a new
member with an empty directory. That recovery was not tried here.

## Verification

The runs above.

## Follow-up

- The scenario belongs into the simulator, where it is deterministic.
- Whether the missing answers have the cause of
  [the waiting write](2026-12-24-write-on-a-follower-can-wait-forever.md) is not
  established.

## References

- Investigation: none
- Code: `src/cluster/node.zig` (`onDivergence`, `becomeLoser`, `onMergeAck`)
- Spec: [PRD 0003](../../prds/0003-membership-and-leadership.md) G7
- Related: [a three-member merge strands the losing branch's follower](2026-08-30-three-member-merge-strands-the-losing-follower.md),
  resolved in August
