# Members disagree after a split or a failover

## Quick start

Compare the position of every member. Run this on each machine, with that member's data
directory in `$data`. It works while the member serves:

```bash
coppiz version
coppiz head --dir "$data" --journal main
coppiz members --dir "$data"
```

If all print the same version, position and leader, the cluster is whole and there is
nothing to do. If not, wait a minute and compare again: while members settle a split,
their positions differ for a moment.

## Why they differ

Members that lose each other each go on writing. When they meet again, one chain stays.
The leader of that chain takes over what the others wrote, and only then do the others cut
their chain back and fetch the rest
([ADR 0018](../adrs/0018-settle-a-split-without-dropping-anything-first.md)). Nothing has
to be started by hand, and no member has to be told to give way.

## Do not delete `aside`

While a member changes over to the other chain, the part it cut off is in one file,
`aside`, in its data directory. It can be the only copy of acknowledged entries. The member
removes it once every entry has come back.

This prints nothing when no change is under way:

```bash
find "$data" -maxdepth 1 -name aside
```

If the file stays, look for the member that this one follows. The change goes on when that
member is back. If it does not come back, this member puts the file's content back by
itself and goes on with its own chain. A restart does the same.

## If the positions stay different

1. **Check the versions first.** v0.12.0 and earlier lose or double entries in a split. If
   any member runs one of them, stop all members, so that nothing more is written on
   chains that may be cut.
2. **Copy every data directory** before you change anything. Stop the member, then copy the
   whole directory: the journals, `member.key`, `unslotted.queue`, and `aside` if it is
   there. A copy that leaves one of them out can miss acknowledged entries.
3. **Keep the longest histories.** After a failover with v0.12.0 the member that was away
   can be the only one that holds everything.
4. **Compare what each copy holds.** `read` prints the entry ids. An id is the same on
   every member, a position is not.

```bash
coppiz read --dir "$copy" --journal main --include-stale --include-expired | cut -d ' ' -f 2 | sort > ids
```

There is no tested procedure yet for putting entries that are missing on some members back
into a running cluster. Append them again as new entries if your application allows it.

## Upgrading a cluster that runs v0.12.0

Clusters of both versions work as long as they stay whole. Four mixtures of old and new
members passed a check of backfill, a member that goes away and comes back, and a failover.
In a split a mixed cluster loses or doubles entries: only 4 of 30 came out right. So:

1. Compare the positions as above. Start only if they agree.
2. If `membership.evict_after_ms` is not 0, set it to 0 for the time of the upgrade. A
   member that is down for longer is evicted, and
   [an evicted leader does not get in again by itself](../reports/bugs/2026-12-24-an-evicted-leader-does-not-get-in-again.md).
3. Replace the executable on one member, restart it, and wait until its position agrees.
   Then take the next one, and the leader last. Do not restart a member with v0.12.0
   first: if the cluster has ever evicted a member that wrote something, that version
   [does not open the directory again](../reports/bugs/2026-12-24-evicting-a-member-locks-every-directory.md).
   v0.13.0 does.
4. Do not go back to v0.12.0 on a directory that holds `aside`. That version does not know
   the file, and opens the directory without the entries in it.

The general procedure for upgrades is still open ([RFC 0023](../rfcs/0023-rolling-upgrade.md)).

## What was tested

Settling a split with the new version was tested with about 39,000 simulated and 600 real
clusters. The steps under *If the positions stay different* are ordinary commands and were
not rehearsed on a damaged cluster.

## References

- [Members lose acknowledged writes when a leader returns](../reports/bugs/2026-12-24-members-lose-acknowledged-writes-when-a-leader-returns.md)
- [PRD 0003](../prds/0003-membership-and-leadership.md) *Partition and merge*
