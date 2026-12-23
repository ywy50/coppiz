# ADR 0015 - Sync the rewritten queue file before it takes the old one's name

## Status

Accepted - 2026-12-24. Supersedes the part of point 2 of
[ADR 0008](0008-storage-fsync-governs-the-queue.md) that says `remove` never
syncs. Everything else in ADR 0008 stands.

## Context

ADR 0008 dropped the sync from both ways to take entries out of the unslotted
queue, `clear` and `remove`. Its argument is that losing such a removal is
harmless: the entry is replayed, and the journal recognises it.

At the time `remove` rewrote the file in place. Since then it writes the
entries that stay to a new file and renames that over the queue. The argument
covers the entry that leaves. It does not cover the ones that stay: they were
synced in the old file, and a power loss after the rename can find the new one
empty.

## Decision

`remove` syncs the new file before the rename, under `storage.fsync = every`
and `batched`. Under `never` it does not, as for every other write.

`clear` still never syncs, and neither does a removal that only cuts the last
record off the file. Both leave the records that stay where they were synced.

## Consequences

- Taking an entry out of the middle of the queue costs one sync. That happens
  in a cluster while several entries wait for their slots. With one entry in
  flight, and on a single member, nothing changes.
- A cluster member drops confirmed entries once per group of events, not once per
  entry (`Queue.exchange`), so a burst pays one rewrite and one sync per group. A
  drain with one confirmation at a time still pays both each time
  ([RFC 0004](../rfcs/0004-queue-drain-shape.md)).
- The same way takes new entries in: three or more waiting writes go into a new
  file that also holds the old entries. It is synced, renamed, and the directory
  is synced before any of them is slotted or forwarded.
- The rule for later changes: a file that replaces another one is synced before
  it takes the name, whatever the reason for the replacement.

## References

- Code: `remove` and `exchange` in `src/journal/queue.zig`
- Report: [the queue's `remove` renames before its bytes are durable](../reports/bugs/2026-08-31-queue-remove-publishes-before-durability.md)
