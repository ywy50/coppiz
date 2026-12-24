# ADRs - architecture decision records

An ADR records a decision that **has been made**: the constraint that forced
it, the choice, and what that choice costs. The [RFC](../rfcs/) that may
precede it argues the alternatives; this record is the answer. Neither store
requires the other - a decision can be obvious enough to need no RFC, and an
RFC can be withdrawn without ever producing an ADR.

## Quick start

Open a new ADR from the template, numbered after the last in the inventory:

```bash
cp docs/adrs/TEMPLATE.md "docs/adrs/0019-<slug>.md"
```

The title is the **choice**, not the question. Add it to the inventory
below. An ADR is never reversed by editing: mark it Superseded and link
forward to its replacement.

## Inventory

| # | Status | Decision |
|---|---|---|
| [0001](0001-zig-0-16-standard-library-only-for-the-core.md) | Superseded by ADR 0009 | The core is Zig 0.16 with the standard library only |
| [0002](0002-entries-are-immutable-ttl-and-author-staleness-are-the-only-mutations.md) | Accepted | Entries are immutable; TTL expiry and author-marked staleness are the only mutations, and both are opt-in by setting |
| [0003](0003-batteries-included-no-external-infrastructure-at-any-size.md) | Accepted | Batteries included: replication, election and storage ship inside the library, and no external infrastructure is required at any size |
| [0004](0004-the-product-is-named-coppiz.md) | Accepted | The product is named coppiz |
| [0005](0005-join-order-is-slot-position.md) | Accepted | Join order is slot position: a `join` is a chain entry written by the admitter, and seniority is its slot, so it cannot be forged |
| [0006](0006-the-library-is-apache-2-0-licensed.md) | Accepted | The library is Apache-2.0 licensed |
| [0007](0007-the-library-is-the-primary-surface.md) | Accepted | The library is the primary surface; the node binary is its wrapper |
| [0008](0008-storage-fsync-governs-the-queue.md) | Accepted; superseded in part by ADR 0015 | `storage.fsync` governs the queue; the redundant drain barriers (`remove`/`clear`) are dropped |
| [0009](0009-zig-0-17-1.md) | Accepted | Require Zig 0.17.1 and keep the core standard-library only |
| [0010](0010-verify-packaged-executables-on-each-release-platform.md) | Accepted | Verify packaged executables on each release platform |
| [0011](0011-check-and-sign-ed25519-with-our-own-code-judged-by-std.md) | Accepted | Check and sign Ed25519 with our own code, and let the standard library judge whatever it does not accept |
| [0012](0012-choose-cpu-instructions-at-run-time.md) | Accepted | Choose CPU instructions at run time, and keep one executable per platform |
| [0013](0013-check-records-ahead-on-threads-and-fold-on-one.md) | Accepted | Check journal records ahead on threads, and fold and refuse on one |
| [0014](0014-keep-the-generation-whose-records-reach-furthest.md) | Accepted | After an interrupted rewrite, keep the segment files whose records reach furthest |
| [0015](0015-sync-the-rewritten-queue-before-it-takes-the-name.md) | Accepted | Sync the rewritten queue file before it takes the old one's name |
| [0016](0016-follow-compares-every-byte-and-verifies-what-is-new.md) | Accepted | `follow` compares every byte at every poll and verifies only what is new |
| [0017](0017-read-frames-in-place.md) | Accepted | The node and the read client use a frame's bytes in place; `decode` keeps handing out copies |
| [0018](0018-settle-a-split-without-dropping-anything-first.md) | Accepted | Settle a split without dropping anything before the other side holds it |
