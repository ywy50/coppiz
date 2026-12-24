# Operational reports

This directory preserves the evidence, diagnosis, resolution, and verification
of bugs and investigations that would otherwise be lost in a run log or a pull
request discussion. It complements PRDs: a PRD describes intended behavior; a
report explains an observed failure and the work that resolved it.

## Start here

- Use [bugs/TEMPLATE.md](bugs/TEMPLATE.md) for a confirmed defect that needs a
  durable record, including its resolution.
- Use [investigations/TEMPLATE.md](investigations/TEMPLATE.md) while tracing a
  symptom, even if the eventual result is "not a bug".
- Every report starts with `## TL;DR`, then gives the detail needed to repeat
  the reasoning without reconstructing it from logs.
- Name reports `YYYY-MM-DD-<short-topic>.md`, keep the file in the matching
  subdirectory, and add it to the inventory below when it is created.
- When an investigation confirms a defect, link its bug report both ways. When
  the defect is resolved, keep the original evidence and add the fix commit,
  tests, and any remaining risk instead of rewriting the incident away.
- When the resolution is a repeatable recovery procedure, create or update its
  companion [runbook](../runbooks/) as well.

Write only what you checked: give the mechanism and the command, not the
motive; mark unverified as unverified, or omit it.

### The 2026-08-29 sweep records: check the tree, not the record

`8893ae1` ("docs(reports): mark the sweep fixes resolved (#116)") flipped 29
bug reports from `Open` to `Resolved` and rewrote each `## Resolution`, in a
commit that touched 29 documents and **no source file**. It left every one of
them with a TL;DR still reading "Still open" and a References line still
reading `Fix: none`.

That contradiction is therefore not a signal either way. Audits of those 29
have found both kinds: records whose named fix never existed in any commit,
and records whose fix is in the tree and named in a code comment. Both look
identical from the front matter.

For any record like these, read the code the Resolution names before acting on
the status: `grep` for the symbol, `git log --all -S<symbol>` for the commit,
and check that a caller can reach the change. Record what you checked in the
record itself.

All 29 have been checked since. Nine were still live when they were marked
resolved, twenty were fixed
([research 0010](../research/0010-sweep-report-audit.md)). Of the older reports,
22 also had a resolved status under a summary that said "Still open". On
2026-12-24 their fixes were found in the tree and the summaries now say so.

## Inventory

### Bugs

- [2026-08-28 - `zig build test` is red: the CLI test root uses `std.c.getpid()` without linking libc](bugs/2026-08-28-build-test-red-libc-getpid.md)
- [2026-08-28 - `zig build test` is red: `Hub.deinit(self, io)` called with no arguments at three test sites](bugs/2026-08-28-build-test-red-hub-deinit-arity.md)
- [2026-08-28 - segment ordinal arithmetic collides after compaction; `sealHead` truncates the journal's own first segment](bugs/2026-08-28-segment-ordinal-collision-after-compact.md)
- [2026-08-28 - settings codec truncates u16 length fields: a value ≥ 64 KiB panics the leader in debug builds](bugs/2026-08-28-settings-codec-u16-overflow.md)
- [2026-08-28 - the `coppiz.toml` subset parser is quote-unaware: `#` and `,` inside quoted values silently corrupt them](bugs/2026-08-28-toml-parser-quote-unaware.md)
- [2026-08-28 - simulator `growLinks` reopens a closed partition every time a member joins](bugs/2026-08-28-sim-growlinks-reopens-partition.md)
- [2026-08-28 - `ttl.retain = none` compaction makes a journal unfoldable on reopen](bugs/2026-08-28-retain-none-reopen-badprevhash.md)
- [2026-08-28 - the checkpoint merge-settle rule reads the data fold's `last_merge`, which is never set](bugs/2026-08-28-merge-settle-rule-dead.md)
- [2026-08-28 - a re-slotted `create_journal` is always refused: the merge stalls](bugs/2026-08-28-reslotted-create-journal-refused.md)
- [2026-08-28 - `ClusterNode.localAppend` completions are lost during backfill/merge: the embedded host's write blocks forever](bugs/2026-08-28-localappend-completion-lost.md)
- [2026-08-28 - a follower that misses one data-journal broadcast is permanently behind (silent stale reads)](bugs/2026-08-28-follower-data-gap-stale.md)
- [2026-08-28 - hub `connectFn`/`listen` errdefer double-free on allocation failure](bugs/2026-08-28-hub-errdefer-double-free.md)
- [2026-08-28 - `Hub.listen` on a duplicate address silently replaces the first endpoint](bugs/2026-08-28-hub-listen-duplicate-address.md)
- [2026-08-28 - `Queue.open` truncates the queue on any decode failure, dropping acknowledged entries](bugs/2026-08-28-queue-open-truncates-on-corruption.md)
- [2026-08-28 - `applySettings` can commit part of a settings entry before failing: the replicated fold diverges on OOM](bugs/2026-08-28-settings-apply-partial-commit.md)
- [2026-08-28 - `cmdServe` silently drops a malformed `[[peers]] public_key` from the allowlist](bugs/2026-08-28-cmdserve-silent-allowlist-drop.md)
- [2026-08-28 - the process-level e2e tests race the install step](bugs/2026-08-28-process-tests-race-install.md)
- [2026-08-28 - one process-level e2e test hardcodes a port, defeating the pid-derived port design](bugs/2026-08-28-e2e-hardcoded-port.md)
- [2026-08-28 - a join can silently strand the cluster leaderless: `configured` + `stall` with empty authorities](bugs/2026-08-28-join-can-strand-cluster-leaderless.md)
- [2026-08-28 - a re-slot redelivery lowers `authors.last_seq`, bypassing the `DuplicateConflict` rule](bugs/2026-08-28-redelivery-lowers-author-seq.md)
- [2026-08-28 - `Direction.readInto` frees an interior pointer on a partial read (latent)](bugs/2026-08-28-direction-partial-read-free.md)
- [2026-08-28 - `HubListener.closeFn` writes `endpoint.closed` without the endpoint mutex (latent)](bugs/2026-08-28-hub-listener-close-race.md)
- [2026-08-28 - PR #19's install-only-coppiz wiring broke the G2 sidecar test; `zig build test` was red on `main` again](bugs/2026-08-28-g2-sidecar-needs-install.md)
- [2026-08-28 - `ServingProc.stop` burns 5 s per killed serve: the process-level tests spent ~60 s of the gate on zombie polls](bugs/2026-08-28-servingproc-stop-zombie-poll.md)
- [2026-08-29 - `reforwardQueue`'s leader-slot branches never complete `pending_locals`: an embedded host's `localAppend` hangs forever on election](bugs/2026-08-29-reforward-queue-loses-local-completion.md)
- [2026-08-29 - merge data re-slots refuse `settings`/`checkpoint`/`stale` records: the heal never completes (and a `leave` before data can lose the branch)](bugs/2026-08-29-merge-data-reslot-refusals.md)
- [2026-08-29 - `zig build test` randomly hangs: the e2e cluster tests fsync every record onto the host filesystem, and a stalled fsync blocks the suite forever](bugs/2026-08-29-e2e-fsync-stall-hang.md)
- [2026-08-30 - an authority array item with a trailing bare token is stored verbatim, quotes included](bugs/2026-08-30-config-array-trailing-token.md)
- [2026-08-30 - `SettingsState.clone` leaks already-cloned values when a later clone fails](bugs/2026-08-30-settings-clone-leak.md)
- [2026-08-30 - `tcpListen` leaks the listening socket when the listener allocation fails](bugs/2026-08-30-tcp-listen-fd-leak-on-oom.md)
- [2026-08-30 - the hub's dropped-edge check overflows its fixed buffer for long address pairs](bugs/2026-08-30-hub-dropped-edge-long-address.md)
- [2026-08-30 - the loop sim's fixed convergence window flakes: the threaded io's completion ordering is not fixed](bugs/2026-08-30-loopworld-convergence-window.md)
- [2026-08-30 - a suspected member is never redialed: the suspect branch shadows the dial branch](bugs/2026-08-30-lost-member-never-redialed.md)
- [2026-08-30 - the open-time generation recovery deletes the complete old generation for a partial new one](bugs/2026-08-30-generation-recovery-partial-new.md)
- [2026-08-30 - a crash in the fresh queue header window bricks the file with BadMagic forever](bugs/2026-08-30-queue-fresh-header-window.md)
- [2026-08-30 - a `Node.open` failure after the fold leaks every folded journal](bugs/2026-08-30-node-open-leaks-folded-journals.md)
- [2026-08-30 - the sidecar example deadlocks on 1-CPU hosts](bugs/2026-08-30-sidecar-async-limit.md)
- [2026-08-30 - a lost sync response strands the member's catch-up forever](bugs/2026-08-30-sync-in-flight-stuck.md)
- [2026-08-30 - the merge settle rule bricks the reopen for a pre-merge checkpoint](bugs/2026-08-30-merge-settle-bricks-reopen.md)
- [2026-08-30 - the queue's `remove` rewrite is not atomic: a crash mid-write bricks the file](bugs/2026-08-30-queue-remove-not-atomic.md)
- [2026-08-30 - the wire encoders cast a journal name's length to u16 unchecked: a 64 KiB name panics the CLI](bugs/2026-08-30-wire-name-len-unchecked.md)
- [2026-08-29 - a chainless member panics on a peer's control record: the fold unwraps a null epoch](bugs/2026-08-29-chainless-member-null-epoch-panic.md)
- [2026-08-29 - `zig build test` is red on main: a crashed-compaction test builds its path out of an undefined buffer tail](bugs/2026-08-29-store-recovery-test-undefined-path.md)
- [2026-08-29 - the now-live merge settle rule kills the leader's checkpoint cadence: `MergeSettling` is fatal to the loop after every heal](bugs/2026-08-29-settle-rule-kills-checkpoint-cadence.md)
- [2026-08-29 - the re-slotted `create_journal` variant is reachable live: any member can create journals via the forward path](bugs/2026-08-29-live-create-journal-bypass.md)
- [2026-08-29 - `parsePeerKey` frees the old `public_key` before validating the new one: a malformed second key is a double-free](bugs/2026-08-29-parse-peer-key-double-free.md)
- [2026-08-29 - `Node.createJournal` is a dead public API with a latent compile error](bugs/2026-08-29-node-createjournal-compile-error.md)
- [2026-08-29 - a write that the disk refuses leaves the fold one record ahead of the file, and the journal does not open again](bugs/2026-08-29-fold-before-store-order.md) - fixed in v0.13.0
- [2026-08-29 - wire reads silently drop compacted (retain=none) records; the local read shows them as `(removed)` - **reopened**, its recorded fix is unreachable](bugs/2026-08-29-wire-read-drops-compacted-slots.md)
- [2026-08-29 - merge re-slots do not clamp the slot timestamp: a clock regression stalls the heal with `BadTimestamp`](bugs/2026-08-29-merge-reslot-timestamp-unclamped.md)
- [2026-08-29 - TCP accept/connect leak the OS socket when the `TcpConn` allocation fails](bugs/2026-08-29-tcp-conn-fd-leak-on-oom.md)
- [2026-08-29 - `decodeValue` string_list leaks already-duped items on its error paths](bugs/2026-08-29-decode-value-string-list-leak.md)
- [2026-08-29 - the quote-aware TOML scanner ignores the `\"` escape and accepts unterminated quotes](bugs/2026-08-29-toml-parser-escapes-and-unterminated.md)
- [2026-08-29 - `encodeCreateJournalPayload` writes the journal name with an unchecked u16 cast: a 64 KiB name panics in debug](bugs/2026-08-29-create-journal-name-codec-overflow.md)
- [2026-08-29 - `compact` is not crash-atomic: an interrupted compaction leaves duplicate segments and the journal refuses to reopen](bugs/2026-08-29-compact-not-crash-atomic.md)
- [2026-08-29 - the simulator's `heal` discards losing-side messages still in inboxes](bugs/2026-08-29-sim-heal-drops-inbox.md)
- [2026-08-29 - `zig build test` never finishes: three-node tests deadlock the `Io` thread pool](bugs/2026-08-29-embed-cluster-async-limit-deadlock.md)
- [2026-08-29 - length-prefix arithmetic computes in the prefix's own narrow type: a peer-chosen `payload_len` panics the decoder](bugs/2026-08-29-entry-decode-payload-len-overflow.md)
- [2026-08-29 - `coppiz init` on an already-initialized directory replaces `member.key` and writes a second control chain](bugs/2026-08-29-init-overwrites-member-key.md)
- [2026-08-29 - `cmdInit`'s `errdefer data_dir.close(io)` closes a descriptor the store already closed](bugs/2026-08-29-init-data-dir-double-close.md)
- [2026-08-29 - `Hub.drop` leaks the edge key every time an already-dropped edge is dropped again](bugs/2026-08-29-hub-drop-duplicate-edge-key-leak.md)
- [2026-08-29 - the wire client asserts on the peer's read cursor: a non-advancing `next` panics or loops forever](bugs/2026-08-29-client-read-cursor-assert.md)
- [2026-08-29 - wire length checks compute in the peer's own narrow int type: an 84-byte hello aborts an unadmitted node](bugs/2026-08-29-wire-length-checks-narrow-int.md)
- [2026-08-29 - a deferred `leave` that refuses leaves a freed payload in the merge list, and the next free of it is a double free](bugs/2026-08-29-merge-deferred-leaves-double-free.md)
- [2026-08-29 - `TcpConn.recvFrame` throws away every byte the socket read past the current frame](bugs/2026-08-29-tcp-recvframe-drops-buffered-bytes.md)
- [2026-08-29 - three cluster allocations are owned by nobody when the step after them fails](bugs/2026-08-29-cluster-alloc-ownership-error-paths.md)
- [2026-08-28 - sweep3: a chainless joiner whose first tick fires before admission never backfills](bugs/2026-08-28-sweep3-joiner-syncing-race.md)
- [2026-08-28 - sweep3: an accepted append between ~8 MB and 16 MB can never be replicated](bugs/2026-08-28-sweep3-oversized-entry-unreplicable.md)
- [2026-08-28 - sweep3: `decodeRecord` length-prefix arithmetic overflows u32 - remote crash](bugs/2026-08-28-sweep3-record-length-overflow.md)
- [2026-08-28 - sweep3: header-only (`payload_omitted`) records accepted as live entries](bugs/2026-08-28-sweep3-header-only-entry-accepted.md)
- [2026-08-28 - sweep3: `hasSeal` conflates "seal invalid" with "no seal" - sealed data silently truncated](bugs/2026-08-28-sweep3-hasseal-conflation.md)
- [2026-08-28 - sweep3: the `freshest` tiebreak is dead; node/simulator survivors can disagree](bugs/2026-08-28-sweep3-freshest-tiebreak-dead.md)
- [2026-08-28 - sweep3: pre-failover journal `settings`/`checkpoint` records refuse on reopen](bugs/2026-08-28-sweep3-pre-failover-settings-replay.md)
- [2026-08-28 - sweep3: backfill over a `retain = none` chain never terminates](bugs/2026-08-28-sweep3-backfill-compacted-chain-loop.md)
- [2026-08-28 - sweep3: a hello landing on a non-leader is answered "admitted", then refused forever](bugs/2026-08-28-sweep3-follower-admitter-join-fails.md)
- [2026-08-28 - sweep3: members learned from the fold after startup are never dialed (star topology)](bugs/2026-08-28-sweep3-fold-members-never-dialed.md)
- [2026-08-28 - sweep3: `truncate`'s errdefer double-closes the adopted segment on `rebuildIndex` failure](bugs/2026-08-28-sweep3-truncate-errdefer-double-close.md)
- [2026-08-28 - sweep3: a non-empty authority list matching no member strands the cluster](bugs/2026-08-28-sweep3-ghost-authority-strand.md)
- [2026-08-28 - sweep3: 8695ee1's test waits read node-loop state cross-thread (data race)](bugs/2026-08-28-sweep3-test-waits-cross-thread-race.md)
- [2026-08-28 - sweep3: the simulator's `heal` truncates a side whose leader crashed mid-partition](bugs/2026-08-28-sweep3-sim-heal-crashed-leader.md)
- [2026-08-28 - sweep3: `leaderHex` makes a single un-retried status call (flaky suite)](bugs/2026-08-28-sweep3-leaderhex-flaky-status.md)
- [2026-08-28 - sweep3: `coppiz admit` panics on a chainless directory](bugs/2026-08-28-sweep3-cmdadmit-chainless-panic.md)
- [2026-08-28 - sweep3: wire read of an unknown journal silently succeeds with empty output](bugs/2026-08-28-sweep3-wire-read-unknown-journal.md)
- [2026-08-28 - sweep3: duplicate top-level `coppiz.toml` keys leak the previous value](bugs/2026-08-28-sweep3-duplicate-toml-key-leak.md)
- [2026-08-28 - sweep3: settings/join/create-journal decode OOM folded into a normal refusal](bugs/2026-08-28-sweep3-decode-oom-mapped-to-refusal.md)
- [2026-08-28 - sweep3: `slotQueuedEntries` propagates a per-entry refusal to `fatal()`](bugs/2026-08-28-sweep3-slotqueued-refusal-fatal.md)
- [2026-08-29 - the in-memory hub's `pipes` list is appended without a lock: concurrent dials leak its backing buffer](bugs/2026-08-29-hub-pipes-append-unsynchronised.md)
- [2026-08-29 - the 1 -> 2 -> 3 growth e2e intermittently times out waiting for the last replicated entry](bugs/2026-08-29-growth-e2e-last-broadcast-timeout.md)
- [2026-08-29 - a backfilling member drops the newest broadcast and never asks for it again](bugs/2026-08-29-syncing-drops-the-newest-broadcast.md)
- [2026-08-29 - `onMergeAck` truncates every data journal for any peer that asks](bugs/2026-08-29-merge-ack-unauthenticated.md)
- [2026-08-29 - a `slot` whose record carries trailing junk decodes as valid, and the follower's fold advances past the store write that refuses it](bugs/2026-08-29-slot-record-trailing-bytes.md)
- [2026-08-29 - `onSlot` swallows a refused store write, leaving the fold ahead of the segment file](bugs/2026-08-29-onslot-swallows-store-write-failure.md)
- [2026-08-29 - an ordinary failover leaves `becomeLoser` truncating a committed suffix](bugs/2026-08-29-branch-facts-never-reset.md)
- [2026-08-29 - `beginMerge` records a merge whose branch request never went out](bugs/2026-08-29-begin-merge-commits-on-a-dropped-sync.md)
- [2026-08-29 - four `closeFn`s guard against a second close with a flag that lives in the allocation the first close freed (latent)](bugs/2026-08-29-close-guard-in-freed-allocation.md)
- [2026-08-29 - `readerMain` reads the `conns` map from a pool thread while the loop thread mutates it (latent)](bugs/2026-08-29-readermain-conns-map-race.md)
- [2026-08-30 - a segment file left shorter than its header panics `Store.open`](bugs/2026-08-30-segment-shorter-than-header-panics-open.md)
- [2026-08-30 - a segment header naming another journal closes the file twice](bugs/2026-08-30-journal-id-mismatch-double-close.md)
- [2026-08-30 - the removal-set fast path reads live settings, so turning TTL off strands expired entries forever](bugs/2026-08-30-removal-guard-reads-live-settings.md)
- [2026-08-30 - a member's redial backoff ratchets to 8 s and never comes back down](bugs/2026-08-30-redial-backoff-never-resets.md)
- [2026-08-30 - a `members_page` address at the u16 maximum aborts the node before admission](bugs/2026-08-30-members-page-addr-len-narrow-int.md)
- [2026-08-30 - a member can occupy another member's id-named authority slot by advertising its id as an address](bugs/2026-08-30-authority-address-id-collision.md)
- [2026-08-30 - one `merge_offer` frame aborts a member that has not finished its first backfill](bugs/2026-08-30-chainless-merge-offer-panic.md)
- [2026-08-30 - the survivor broadcasts its merge re-slots as live records, so every other member refuses them](bugs/2026-08-30-merge-data-broadcast-reslotted-false.md)
- [2026-08-30 - shutting the loop down strands every host thread parked on it](bugs/2026-08-30-shutdown-strands-local-completions.md)
- [2026-08-30 - a three-member merge strands the losing branch's follower](bugs/2026-08-30-three-member-merge-strands-the-losing-follower.md)
- [2026-08-30 - a scalar `coppiz.toml` value with unbalanced quotes is stored verbatim, quote included](bugs/2026-08-30-toml-scalar-unbalanced-quote.md)
- [2026-08-30 - an allowlist-only `[[peers]]` entry is dialed forever at the empty address](bugs/2026-08-30-allowlist-only-peer-dialed-forever.md)
- [2026-08-30 - a refused `Store.open` leaks the journal state it had already built](bugs/2026-08-30-store-open-refusal-leaks-journal-state.md)
- [2026-08-30 - an already-removed entry re-enters every later removal set, so an idle journal emits a checkpoint per interval](bugs/2026-08-30-removed-entries-re-enter-the-removal-set.md)
- [2026-08-31 - an allocation failure while judging an epoch is read as a partition](bugs/2026-08-31-epoch-oom-reads-as-disagreement.md)
- [2026-08-31 - a merge re-slot on a data journal cannot be read back off disk](bugs/2026-08-31-data-reslot-cannot-be-replayed.md)
- [2026-08-31 - a `merge_ack` that fails part-way strands the member silently](bugs/2026-08-31-merge-ack-fails-into-silence.md)
- [2026-08-31 - `decodeChanges` sizes its allocation from a count it has not checked](bugs/2026-08-31-settings-count-before-bounds.md)
- [2026-08-31 - closing a hub listener leaves its address taken for the life of the hub](bugs/2026-08-31-hub-listener-never-unregisters.md)
- [2026-08-31 - a frame body is committed from its header, before any of it arrives](bugs/2026-08-31-frame-body-committed-before-delivery.md)
- [2026-08-31 - `decodeValue` sizes a string_list from a count it has not checked](bugs/2026-08-31-settings-value-count-before-bounds.md)
- [2026-08-31 - an entry payload ending in seal-trailer bytes bricks every member's store](bugs/2026-08-31-payload-tail-mimics-seal-trailer.md)
- [2026-08-31 - an allocation failure while folding genesis or create_journal is read as a settings refusal](bugs/2026-08-31-apply-side-oom-read-as-a-refusal.md)
- [2026-08-31 - a `create_journal` fold leaks the journal name when the registry insert fails](bugs/2026-08-31-create-journal-name-leaks-on-put-failure.md)
- [2026-08-31 - a refused `Store.open` leaks the data directory descriptor it was handed](bugs/2026-08-31-store-open-leaks-the-data-dir-on-refusal.md)
- [2026-08-31 - `changeSettings` unwraps a journal the chain names and the store lost](bugs/2026-08-31-change-settings-unwraps-a-missing-journal.md)
- [2026-08-31 - a journal's fold leaks when the open is refused while building it](bugs/2026-08-31-journal-state-fold-leaks-before-the-put.md)
- [2026-08-31 - a segment name leaks when the name list's growth fails](bugs/2026-08-31-segment-name-dupe-leaks-on-append.md)
- [2026-08-31 - the generation recovery re-slices its name list, so `deinit` frees an interior pointer](bugs/2026-08-31-generation-recovery-frees-an-interior-pointer.md)
- [2026-08-31 - the queue's `remove` renames the temp file before its bytes are durable, and leaks its handle](bugs/2026-08-31-queue-remove-publishes-before-durability.md) - **sync fixed in v0.13.0; handle leak open**
- [2026-08-31 - a `join` entry's address length is added in its own u16, so a large value panics every member](bugs/2026-08-31-join-payload-len-overflow.md)
- [2026-08-31 - a joiner heartbeats at the schema default, so a cluster with a short suspect window disconnects every member it admits](bugs/2026-08-31-heartbeat-schedule-stale-interval.md)
- [2026-08-31 - a re-slotted `join` for a member the survivor already holds refuses `AlreadyMember`, and the heal can never complete](bugs/2026-08-31-reslotted-join-already-member.md)
- [2026-08-31 - three wire decoders orphan their first allocation when the second one fails](bugs/2026-08-31-wire-decoder-first-dupe-leak.md)
- [2026-08-31 - one `merge_offer` naming a member's own leader freezes its replication for the life of the connection](bugs/2026-08-31-merge-offer-names-my-own-leader.md)
- [2026-08-31 - a sync page whose cursor does not advance pins a member in `syncing` forever](bugs/2026-08-31-sync-page-cursor-unvalidated.md)
- [2026-08-31 - `Direction.readInto` waits for a frame with no deadline, so a hub read that never arrives hangs the whole test binary](bugs/2026-08-31-hub-read-has-no-deadline.md)
- [2026-08-31 - a cancelled `localReadRange` leaks the whole range the loop copied for it](bugs/2026-08-31-local-read-cancel-leak.md)
- [2026-08-31 - `Direction.push`/`pushFramed` swallow `OutOfMemory`: a hub send reports success for a frame that was never queued](bugs/2026-08-31-hub-push-drops-frame-on-oom.md)
- [2026-08-31 - two journals share entry ids, so one member's pending acks and completions collide](bugs/2026-08-31-entry-id-not-journal-scoped.md)
- [2026-08-31 - `Hub.listen`/`Hub.dialer` allocate from the caller's allocator and free through the hub's (latent)](bugs/2026-08-31-hub-listen-dialer-allocator-mismatch.md)
- [2026-08-31 - the wire client's `recvMessage` has no deadline over TCP: a peer that accepts and then answers nothing parks the caller forever](bugs/2026-08-31-client-recv-has-no-deadline.md)
- [2026-08-31 - a `Hub` listener is destroyed under an in-flight accept: `zig build test` segfaults in `acceptFn` about 1% of runs](bugs/2026-08-31-hub-listener-freed-under-accept.md)
- [2026-12-16 - blocking cluster tasks can run on the event loop](bugs/2026-12-16-blocking-cluster-tasks-can-run-on-the-event-loop.md) - resolved
- [2026-12-16 - redirected CLI output overwrites earlier writes](bugs/2026-12-16-redirected-cli-output-overwrites-earlier-writes.md) - resolved
- [2026-12-24 - a crash while a compaction deletes the old files makes the next open delete the complete journal](bugs/2026-12-24-crash-during-compaction-deletes-the-complete-journal.md) - fixed in v0.13.0
- [2026-12-24 - a rewrite cut off exactly behind a record is taken for complete, and the end of the journal is deleted](bugs/2026-12-24-rewrite-cut-behind-a-record-taken-for-complete.md) - fixed in v0.13.0
- [2026-12-24 - files left by a failed rewrite are read as a second copy of their records](bugs/2026-12-24-leftovers-of-a-failed-rewrite-read-as-records.md) - fixed in v0.13.0
- [2026-12-24 - with `ttl.retain = none`, removing a stale entry makes every later command fail with `UnknownTarget`](bugs/2026-12-24-erased-stale-target-blocks-every-open.md) - fixed in v0.13.0
- [2026-12-24 - marking a settings entry, a mark or a checkpoint stale makes the journal unopenable after the next checkpoint](bugs/2026-12-24-marking-a-control-entry-stale-bricks-the-journal.md) - fixed in v0.13.0
- [2026-12-24 - started without standard descriptors, `read` prints the journal into its own lock file](bugs/2026-12-24-closed-descriptors-print-into-the-cli-lock.md) - **open**
- [2026-12-24 - `checkpoint.pending_bytes` counts entries that earlier checkpoints already removed](bugs/2026-12-24-pending-bytes-counts-removed-entries.md) - **open**
- [2026-12-24 - a power loss while a group is written can leave a gap that refuses the open](bugs/2026-12-24-power-loss-in-a-group-leaves-a-gap.md) - fixed in v0.13.0
- [2026-12-24 - an ordinary open accepts an entry that is not the one its slot was signed for](bugs/2026-12-24-open-accepts-an-entry-its-slot-does-not-name.md) - fixed in v0.13.0
- [2026-12-24 - on macOS a sync does not reach past the drive's cache](bugs/2026-12-24-macos-sync-stops-at-the-drive-cache.md) - **open**
- [2026-12-24 - when a killed leader returns, members lose writes they had acknowledged and stay behind](bugs/2026-12-24-members-lose-acknowledged-writes-when-a-leader-returns.md) - fixed in v0.13.0
- [2026-12-24 - a write sent to a follower without a connection to the leader can wait for ever](bugs/2026-12-24-write-on-a-follower-can-wait-forever.md) - fixed in v0.13.0
- [2026-12-24 - a member whose clock is behind stops instead of taking over as leader](bugs/2026-12-24-slow-clock-stops-the-member-that-takes-over.md) - fixed in v0.13.0
- [2026-12-24 - `merge.settle_ms` refuses checkpoints that are already in the chain](bugs/2026-12-24-settle-rule-refuses-checkpoints-already-in-the-chain.md) - fixed in v0.13.0
- [2026-12-24 - a forwarded write that is dropped can never be slotted once a later one got through](bugs/2026-12-24-dropped-forward-strands-the-write-before-it.md) - fixed in v0.13.0
- [2026-12-24 - a data record of a term the control chain does not have breaks the journal for good](bugs/2026-12-24-data-of-an-unknown-term-breaks-the-journal.md) - fixed in v0.13.0
- [2026-12-24 - after a restart a member gives the number of an erased entry to a new one](bugs/2026-12-24-erased-entrys-number-is-given-out-again.md) - fixed in v0.13.0
- [2026-12-24 - the open writes a queued entry to the journal before it knows that the rules accept it](bugs/2026-12-24-open-stores-a-queued-entry-the-fold-refuses.md) - fixed in v0.13.0
- [2026-12-24 - evicting a member that ever wrote an entry locks every directory of the cluster](bugs/2026-12-24-evicting-a-member-locks-every-directory.md) - fixed in v0.13.0
- [2026-12-24 - a leader that was evicted while it was away does not get in again](bugs/2026-12-24-an-evicted-leader-does-not-get-in-again.md) - **open**
- [2026-12-24 - a write to a frozen journal through a follower gets no answer and closes the connection again and again](bugs/2026-12-24-refused-forward-closes-the-connection-again-and-again.md) - **open**
- [2026-12-24 - an expired entry shows again with an empty payload after a merge](bugs/2026-12-24-erased-entry-shows-again-after-a-merge.md) - **open**
- [2026-12-24 - entries that a merge brings into a frozen journal make the directory unopenable](bugs/2026-12-24-merge-stores-what-the-next-open-refuses.md) - fixed in v0.13.0
- [2026-12-24 - a stale mark that a merge slotted again counts only after a restart](bugs/2026-12-24-merged-stale-mark-counts-only-after-a-restart.md) - fixed in v0.13.0

### Investigations

- [2026-08-29 - the unslotted queue's drain I/O on a confirmation burst](investigations/2026-08-29-queue-drain-burst-io.md)
- [2026-08-29 - OQ 62 defensive hardening: the rebuilt index's fresh map](investigations/2026-08-29-oq62-index-rebuild-hardening.md)
- [2026-08-29 - steady-state allocation churn: heartbeats and per-tick views](investigations/2026-08-29-steady-state-allocations.md)
- [2026-08-29 - the leader encodes each replicated slot twice](investigations/2026-08-29-leader-encode-once.md)
- [2026-08-29 - verification of the test-build speedup reports and their remaining open topics](investigations/2026-08-29-test-build-sweep-verification.md)
- [2026-08-31 - the post-heal window in the three-member scenario proved nothing](investigations/2026-08-31-no-writer-heal-window-proved-nothing.md)
- [2026-08-31 - the writer-less heal was a stale heartbeat schedule, not a missing merge step](investigations/2026-08-31-writer-less-heal-was-a-stale-heartbeat-schedule.md)
- [2026-08-29 - runtime speedup sweep: findings and disposition](investigations/2026-08-29-runtime-sweep-findings.md)
- [2026-08-29 - simulator leader evaluation and TCP page writes](investigations/2026-08-29-runtime-sweep-sim-micro.md)
- [2026-08-29 - write-path data flow: queue drains, replication re-encodes, and per-frame overhead](investigations/2026-08-29-runtime-sweep-queue-wire.md)
- [2026-08-29 - range reads and open-time discovery on the journal read paths](investigations/2026-08-29-runtime-sweep-journal-read.md)
- [2026-08-31 - two sighted hub defects that are not defects: `drop`'s directedness and `isDroppedLocked`'s OOM answer](investigations/2026-08-31-hub-drop-directedness-and-oom-check.md)
- [2026-08-29 - settings key resolution and checkpoint removal sets on the control paths](investigations/2026-08-29-runtime-sweep-settings-checkpoint.md)
- [2026-08-28 - making `zig build test` faster without dropping tests](investigations/2026-08-28-test-suite-quick-wins.md)
- [2026-08-31 - the wire read and the local read still disagree, and one recorded fix cannot run](investigations/2026-08-31-wire-and-local-reads-still-disagree.md)
