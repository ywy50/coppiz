# Bug - A write sent to a follower without a connection to the leader can wait for ever

## TL;DR

- **What failed:** a follower that cannot reach the leader keeps a new write in
  its queue and sends it on later. It does so when a connection that *it* dialed
  is answered, but not when the leader dials it.
- **Impact:** the caller gets no answer, not even an error. The entry is safe in
  the queue and is sent at the next occasion, for example a restart.
- **Resolution:** fixed, unreleased (`27756f0`). Present in v0.12.0.

## Status

Fixed, unreleased - 2026-12-24. Found by reading. Not reproduced on its own.

## Symptom and impact

`coppiz append` against a follower hangs until the client's own limit of 120
seconds. A host in `localAppend` waits without a limit. Both need the write to
arrive while the connection between follower and leader is down, and the leader
to be the one that dials again.

## Reproduction

None for this mechanism. Writes without an answer do occur
[after a leader returns](2026-12-24-members-lose-acknowledged-writes-when-a-leader-returns.md),
in 5 of 14 runs. Whether that is the same cause is not established.

## Root cause

`sendForward` returns quietly when no leader is reachable and relies on
`reforwardQueue`. That runs after a finished backfill, when this member becomes
the leader, and in `onHelloAck`, which only the dialing side receives. `onHello`,
the accepting side, does not call it. Of each pair of members only one dials.

## Resolution

A member now compares its journals with every new leader, on a connection that either
side dialed. When that is done it sends its queue again (`compareHeads`). So a waiting
write goes out as soon as the two are connected and agree on their history.

## Verification

By reading: `onHello` and `onHelloAck` both start the comparison. The simulator
(`LoopWorld: random splits heal into one chain with every acknowledged entry once`)
writes to every member during splits and demands an answer in the end.

## Follow-up

Under `configured` leadership with `fallback = stall` a queued write still waits for as
long as there is no leader
([PRD 0003](../../prds/0003-membership-and-leadership.md) G4, "Not covered").

## References

- Investigation: none
- Code: `src/cluster/node.zig` (`sendForward`, `reforwardQueue`, `onHello`,
  `onHelloAck`, `compareHeads`)
- Fix: `27756f0`
