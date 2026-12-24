# Glossary

Terms are defined once, here, and used with exactly these meanings in every
record. When a PRD needs a new term, add it here in the same commit.

| Term | Meaning | Defined in |
|---|---|---|
| **cluster** | the set of members that share journals; created by one `genesis` entry | PRD 0003 |
| **member** | a node admitted to the cluster: an Ed25519 keypair, a member id derived from the public key, and an address | PRD 0003 |
| **node** | one running process holding a data directory; a node that has been admitted is a member | PRD 0005 |
| **frame** | the wire unit: a length-prefixed body whose first bytes name the wire version and the message kind; the slot/entry records inside `slot`, `sync_page` and `read_page` reuse the on-disk segment record codec | PRD 0003, OQ 19 |
| **wire client** | the CLI's short-lived connection to a serving node, used when the data-directory lock keeps the CLI out (OQ 47); the client dials with the node's own key, and the node admits it as its operator channel without a join | PRD 0003, OQ 19 |
| **founder** | the member whose `genesis` created the cluster; seniority 0 | PRD 0003 |
| **genesis** | the control entry that creates the cluster and its first journal; carries the initial settings and the founder's key; its slot gives the founder seniority 0 | PRD 0001 |
| **journal** | one named, append-only sequence of slots with its own settings ("schema"); a cluster holds many; a log of slots, not a financial ledger - consumers fold it into whatever view they need. Renamed from "ledger" 2026-08-27; the brief's word, kept there and in verbatim citations | PRD 0001 |
| **entry** | what an author writes: a fixed, author-signed header plus an opaque payload; immutable; identified by `(author, author_seq)` | PRD 0001 |
| **entry id** | `(author, author_seq)`; stable forever, across merges and restarts. Unique within one journal, not across them: `author_seq` counts per (author, journal), so one author's first entry in every journal shares the id `(author, 1)` | PRD 0001 |
| **journal-scoped entry id** | an entry id with the journal it belongs to; the identity anything spanning a member's journals must key on (`entry.ScopedId`). Nothing on the wire or on disk carries it - both already name the journal beside the id | PRD 0001 |
| **author** | the member that signed an entry | PRD 0001 |
| **author_seq** | the author's per-journal counter; gives the entry its id | PRD 0001 |
| **payload** | the bytes a consumer stores; coppiz never interprets them | PRD 0001 |
| **slot** | where the journal put an entry: `(epoch, seq)`, leader-signed, hash-chained to the previous slot | PRD 0001 |
| **position** | synonym for a slot's `(epoch, seq)` | PRD 0001 |
| **chain** | the sequence of slots linked by `prev_slot_hash`; one per journal as drafted (OQ 7) | PRD 0001 |
| **fold** | the deterministic computation of state (members, settings, leader, stale/expired sets) from the chain alone | PRD 0001 |
| **control entry** | an entry whose kind is not `data`: `genesis`, `create_journal`, `join`, `leave`, `epoch`, `merge`, `settings`, `stale`, `checkpoint` | PRD 0001 |
| **frozen journal** | a journal with `journal.allow_append = false`: it takes no new `data` entries and is refused `journal_frozen`, while its `settings`, `stale` and `checkpoint` entries still fold, so it can wind down and be unfrozen. When a split ends, it still gets what the other side had taken. A journal's end state, since coppiz has no drop | PRD 0001, RFC 0019 |
| **validation** | the pure rule every member applies to a `(slot, entry)` before accepting it; a refusal names its reason | PRD 0001 |
| **unslotted queue** | a member's durable list of entries it authored or received that have no slot yet | PRD 0001 |
| **group append** | up to 1,024 entries that a single member writes with the syncs of one; not to be confused with a *group* of members | PRD 0001 |
| **replay** | folding a journal's stored records again at an open; every check is repeated | PRD 0001, ADR 0013 |
| **lean node** | a node opened with `keep_entries = false`: it folds without the table of entries, and can only append and read ranges | PRD 0005 |
| **backfill** | a member fetching slots it lacks from any member, verified against the chain | PRD 0001 |
| **cursor** | a read position `(epoch, seq)` from which reads and follows continue | PRD 0001, OQ 42 |
| **follow** | pushing each new slot to a consumer callback as it lands, from a cursor; no polling. The command `coppiz follow` is a separate process and does poll, every 100 ms | PRD 0001, PRD 0005, ADR 0016 |
| **parked node** | the verified node that `coppiz follow` keeps in memory between two looks, without holding a lock or a file | ADR 0016 |
| **snapshot** | a verified fold at a named slot, written so restart or join bounds work instead of replaying from genesis | PRD 0001, OQ 17 |
| **head** | a member's latest verified slot | PRD 0001 |
| **leader** | the member that assigns slots in the current epoch | PRD 0003 |
| **epoch** | a leadership term; opened by an `epoch` control entry; `seq` restarts at 1 | PRD 0003 |
| **election** | the pure function `leader(mode, settings, members, liveness)`; there is no vote | PRD 0003 |
| **handover** | an epoch the *current* leader appends naming a different member as the next leader, rather than the new leader announcing itself; `reason = mode_change` is the live-reconfiguration case | PRD 0003 |
| **seniority** | a member's join position: the slot of its `join` (or `genesis`) entry; earlier = more senior | PRD 0003, RFC 0002 |
| **authorities** | the operator's ordered list of leader candidates under `configured`/`combined` | PRD 0003 |
| **tiebreak** | how `combined` orders eligible authorities: `seniority` or `freshest` | PRD 0003 |
| **freshest** | the eligible member with the highest acknowledged head at election time | PRD 0003, OQ 12 |
| **fallback** | what `configured`/`combined` do with no live authority: `stall` or `seniority` | PRD 0003 |
| **reconfigurable** | the setting that allows `leadership.*` to change by a live `settings` entry | PRD 0003, PRD 0004 |
| **admission** | the receiver-side decision to let a dialing node join: `allowlist`, `prompt`, `open` | PRD 0003 |
| **admitter** | the existing member (normally the leader) that writes a newcomer's `join` entry after admission; it decides when, so it may reorder concurrent joins ([OQ 58](prds/0003-membership-and-leadership.md)), never place anyone before an already-slotted member | PRD 0003, RFC 0002 |
| **member state** | `joining` → `syncing` → `member` ↔ `unreachable` → `left` | PRD 0003 |
| **syncing** | admitted and slotted but not yet at head; never leader-eligible | PRD 0003 |
| **partition** | members that disagree on liveness; each side may elect its own leader | PRD 0003 |
| **AP / CP** | the two partition postures, from CAP: an AP choice keeps accepting writes during a partition and heals the divergence afterwards (merge); a CP choice refuses writes rather than risk two leaders (`stall`) | PRD 0001, PRD 0003 |
| **branch** | the slots one side of a partition produced in its own epoch | PRD 0003 |
| **branch start** | the first slot of a branch - the epoch entry that opened it | PRD 0003 |
| **common tail** | the last slot before a branch started - the shared prefix both sides of a partition have; a losing branch truncates to it and re-folds the survivor's chain from it; found by comparing records, never remembered | PRD 0003, ADR 0018 |
| **surviving branch** | the branch a merge keeps: its leader appends the `merge` entry and the losing branch's entries are re-slotted after it, in that branch's order | PRD 0003 |
| **set aside** | what a member cuts off its chains when its branch gives way: one file, `aside`, in the data directory, kept until every entry in it has come back with the other chain, and put back in any other case | PRD 0001, ADR 0018 |
| **give way** | what the members of a losing branch do: offer their chain, slot nothing until the other leader holds all of it, then cut back and follow | PRD 0003, ADR 0018 |
| **merge** | the control entry and rule by which the surviving branch re-slots the losing branch's entries after it | PRD 0003 |
| **re-slot** | giving an unchanged entry a new slot after a merge; its entry id does not change | PRD 0003 |
| **TTL** | an entry's time to live in ms; 0 = none | PRD 0002 |
| **effective TTL** | the TTL after the journal's `ttl.enforce`, `ttl.default_ms` and `ttl.max_ms` are applied | PRD 0002 |
| **expiry instant** | `slot_ts_ms + effective TTL`; computed from the slot, never from the author's clock | PRD 0002 |
| **stale** | hidden from default reads but physically present; by author mark or by TTL under `mark_stale` | PRD 0002 |
| **expired** | past its expiry instant under `ttl.action = delete`; hidden, awaiting a checkpoint | PRD 0002 |
| **removed** | payload (and under `retain = none`, header) dropped by a checkpoint; the slot stays; only `data` entries are ever removed | PRD 0002 |
| **checkpoint** | the leader's control entry that makes removal deterministic: "drop everything expired/stale through slot X"; stale entries join the removal set only under `stale.cleanup = delete` | PRD 0002 |
| **retain** | what a removal keeps: `header` or `none` | PRD 0002 |
| **grace** | read-side skew tolerance in ms; affects visibility on one member, never bytes | PRD 0002 |
| **archival checkpoint** | a leader-signed root over a chain prefix that lets members drop the slots behind it while keeping verifiability from the root; out of v1, the bound on slot growth | OQ 24 |
| **settings** | journal or cluster behaviour stored in the chain via `genesis`/`settings` entries; never per-member | PRD 0004 |
| **local config** | `coppiz.toml`: paths, identity, peers, fsync - things whose disagreement cannot fork the journal | PRD 0004 |
| **scope** | whether a setting is cluster-wide, per journal, or federation-scoped (reserved, PRD 0006) | PRD 0004 |
| **control journal** | the journal whose chain carries a scope's control entries (membership, settings); whether the cluster's is its own journal or the first data journal is OQ 7 | PRD 0004, PRD 0006 |
| **control chain** | the chain of a control journal: a group's `genesis`, `join`, `leave`, `epoch` and `merge` slots; what federated groups exchange so a representative can be validated against its own chain | PRD 0006 |
| **live-changeable** | a setting that a `settings` entry may alter; may depend on other settings | PRD 0004 |
| **host** | any program that links the coppiz library; the `coppiz` binary, the examples and clanker's `serve` are instances | PRD 0005 |
| **service API** | the optional HTTP surface over the library for non-Zig hosts and operators | PRD 0005, RFC 0001 |
| **observer** | a possible non-authoring client that speaks the replication protocol | RFC 0001 option D |
| **group** | a cluster, seen from the outside: its genesis hash is its identity; the unit of full replication and of federation membership | PRD 0006 |
| **federation** | a cluster whose members are groups; run by the same membership and election code; holds the ownership map | PRD 0006 |
| **representative** | the member that speaks for a group in a federation: whoever the group's own chain currently names leader | PRD 0006 |
| **ownership** | the federation's map `journal id → owning group`; only the owner sequences that journal | PRD 0006 |
| **follower copy** | a read-only replica of a journal kept by a non-owning group; backfilled like a syncing member, never sequencing | PRD 0006 |
| **range key** | the author-id prefix by which one journal is split across groups, keeping each author's stream in one group | PRD 0006 |
| **sharding** | splitting one journal across groups by range key (`journal id + range key → group`), each group sequencing its ranges; distinct from ownership, which assigns whole journals | PRD 0006 |
| **instance** | a running coppiz process - the same thing as a *node*; the unit the tier table counts | PRD 0006, ROADMAP |
| **segment** | one on-disk file of slots and their entries in chain order, each record length-prefixed and CRC-checked; its header carries the format version, the journal id and the id of the group that sequenced it | PRD 0001 |
| **generation** | one complete set of a journal's segment files; compaction and truncation write a new one beside the old one, and after a crash the open keeps the one whose records reach furthest | PRD 0001, ADR 0014 |
| **sealed segment** | a storage segment behind the head that will never be appended to; has a recorded hash; the unit of parity | PRD 0001, PRD 0006 |
| **parity** | k-of-m erasure coding of sealed segments across groups; any k groups reconstruct | PRD 0006 |
| **tier** | which scaling mechanisms are on: 0 (one process), 1 (one group), 2 (groups), 3 (groups of groups), parity | PRD 0006, ROADMAP |
| **OQ n** | the historical ID of an open question from before the register was removed (2026-08-29); the record that settled it names the number - an [RFC](rfcs/), an [ADR](adrs/), a [PRD](prds/), a [research](research/) note, or a [report](reports/README.md) | - |
| **brief** | the operator's founding notes of 2026-08-21, [brief.md](brief.md); records cite them as "the brief"; what was clarified in conversation the same day is recorded in the record that rests on it ([ADR 0003](adrs/0003-batteries-included-no-external-infrastructure-at-any-size.md)) | docs/README.md |
