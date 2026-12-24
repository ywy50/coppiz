# Bug - A forwarded write that is dropped can never be slotted once a later one got through

## TL;DR

- **What failed:** a member that does not lead passes a forwarded write on to the
  leader. If it knew no leader at that moment, it dropped the write silently, and it
  took the next one. The leader slotted the second write and then refused the first.
  The same happened to the first write of a new member that reached the leader before
  its `join` did, and to members that took a leader's chain for their own because it had
  the same entry at its head, in another slot.
- **Impact:** a write that its author holds in its queue is never slotted, and the
  caller waits. It takes a change of leadership while a member sends several writes.
- **Resolution:** fixed, unreleased (`277f93c`, `f953cef`, `8af024a`). Present in v0.12.0.

## Status

Fixed, unreleased - 2026-12-24. Found by the simulator, and confirmed by reading
v0.12.0. Not reproduced with real processes.

## Symptom and impact

`coppiz append` against a follower gets no answer, and the entry stays in that
member's queue across restarts.

## Reproduction

In the simulator: a split while members take writes, with frames lost on the way.

## Root cause

Each author numbers its entries, and a journal takes them in that order only. A gap
is allowed, but an entry behind the author's last number is taken for a conflicting
copy (`DuplicateConflict`). So a leader that sees number 6 before number 5 can never
take number 5.

## Resolution

Once a forwarded entry was dropped, or could go another way than the ones before it,
the member closes the connection it came on. The author then sends everything that is
not slotted yet again, in order. A member also compares its journals with a new leader
before it sends anything, so that the leader has the earlier entries first. Two chains count as
the same only if the slots are, not just the entries in them. A write whose author the
leader does not know yet is treated like a dropped one.

## Verification

`after a dropped forward nothing is taken from that connection`, `writes wait behind one
whose author is not known yet` and `the same entry in another slot is not the same
record` in `src/cluster/node.zig`, and `LoopWorld: random splits heal into one chain with every
acknowledged entry once`.

## Follow-up

None.

## References

- Investigation: none
- Code: `src/cluster/node.zig` (`onForward`, `goesSameWay`, `forwardConn`)
- Fix: `277f93c`, `f953cef`, `8af024a`
