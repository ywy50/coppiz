# ADR 0018 - Settle a split without dropping anything before the other side holds it

## Status

Accepted - 2026-12-24.

## Context

Parts of a cluster that lose each other each elect a leader and go on writing.
When they meet again, one chain stays and the entries of the other are slotted
behind it ([PRD 0003](../prds/0003-membership-and-leadership.md) *Partition and
merge*). The rule was sound. The way the node loop carried it out was not, and
v0.12.0 [lost acknowledged writes](../reports/bugs/2026-12-24-members-lose-acknowledged-writes-when-a-leader-returns.md)
in most runs in which a killed leader came back:

- a second member that offered its branch during a merge was ignored;
- a branch that two members brought was slotted twice, or without end;
- the giving side could cut its control chain before it had been read;
- the point where the chains parted was remembered from the last election instead
  of looked up, which is wrong after a restart or a second split.

## Decision

One chain still stays, that of the leader the election ranks higher. If one of the
two leaders is gone, the other one's chain stays, because nobody could settle
anything with a leader that is not there. Two rules now cover every step:

1. **Nobody drops anything before the leader of the chain that stays has said that
   it holds all of it.** `merge_ack` says so, and is accepted only as the answer
   to an offer.
2. **Whatever is asked for may be asked for again.** The leader passes over entries
   it has, so a repeated merge writes nothing.

The leader takes one offer after the other:

| Step | What the leader does |
|---|---|
| look | asks whether the other holds all it holds. If so it was only away: it follows, and is elected on top of their chain. Most failovers end here, without a merge |
| seek | finds the last record both chains share, by a search in growing strides and then halves |
| fetch | reads the other's chains from there, control chain first |
| slot | slots what it lacks, in the other's order, and syncs each entry |
| ack | says that it holds all of it |

The member that gives way offers its chain and freezes. It slots nothing and keeps
its chains. If nobody answers three offers, it goes on with its own chain. After the
ack it looks up the last shared record of every journal, sets aside what lies behind
it, cuts that off, and then follows like any member that is behind. The other side can
hold data word for word without the term it was written in. So a data journal is cut
further back if the shorter control chain does not cover its last records.

What it cuts goes into one file, `aside`, in the data directory. The member it
follows may be gone before everything has come back. So the file stays until every
entry in it is in the journals again, and is put back in any other case. An open
that finds the file does the same. What is put back shares one sync. A power loss
can leave a hole in it, so the open also cuts off damage behind the last shared
record while the file is there. While it changes over, the member asks only the one it
follows. A third member may be further ahead on a chain that gives way too.

Storing one page can take longer than `cluster.suspect_after_ms`, because each record
has its own sync. Meanwhile the member goes on sending heartbeats, and it takes nobody
for silent whose messages it has not looked at yet. Without that, a member on a slow
disk put everything back after each page and started over.

## Alternatives considered

- **Keep both chains and pick one when reading.** Every reader and every format
  would have to know about it.
- **Copy the journal directory instead of the part that is cut.** It costs the size
  of the whole journal for every merge.
- **Trust the ack and set nothing aside.** That was the first version of this
  change. The simulator found the gap: the leader disappears between its ack and the
  end of the transfer, and the member goes on without its own entries. The fold
  takes an author's entries in their order only, so they could never be slotted
  again.

## Consequences

- **No acknowledged write is lost or doubled in a split** as far as it was tested:
  - about 39,000 simulated clusters with lost frames, crashes, restarts, expiring and
    stale entries, entries of up to 90 kB, clocks up to 8 seconds apart, members that join
    during the split, and slow lines;
  - 600 real clusters of three on a busy machine, with entries of up to 300 kB and
    settings that differ between the parts.

  Earlier builds had passed 138,745 simulated and 1,000 real clusters with small entries
  and the same settings everywhere. A review then found splits that never ended with
  larger entries and on slow disks. What a check does not vary, it does not test.
- **Every member has to run v0.13.0 or newer.** A v0.12.0 member still drops first. In a
  split of a mixed cluster entries can be lost or doubled: 4 of 30 mixed clusters
  came out right.
- **The data directory has a new file that must never be deleted by hand.** A
  v0.12.0 executable does not know it and would open the directory without the
  entries in it. A copy of the directory needs it too.
- A member that gives way takes no part until it has followed. Writes sent to it
  wait in its queue.
- Without a split nothing costs more: instructions, system calls and syncs per entry are
  what they were before.
- A merge costs disk space for the part that was cut, twice for a moment.
- An entry's position can change at every merge. Its id never does.
- Settings and checkpoints of the chain that gives way still have no effect after a
  merge. Stale marks do since v0.13.0, on every member: their author was told
  that the entry is marked.
- Clusters of more than five members were not tested.

## References

- Code: `src/cluster/node.zig`, section "settling a split" (`Talk`, `Yielding`,
  `Walk`); `src/journal/store.zig`, section "changing over to another chain"
- Tests: `LoopWorld: random splits heal into one chain with every acknowledged entry
  once` in `src/sim/sim.zig`, `what is set aside comes back on the next open, or goes
  once it is back` in `src/journal/store.zig`
- Reports: [lost writes](../reports/bugs/2026-12-24-members-lose-acknowledged-writes-when-a-leader-returns.md),
  [waiting write](../reports/bugs/2026-12-24-write-on-a-follower-can-wait-forever.md)
