<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo-dark.svg">
    <img src="assets/logo-light.svg" alt="coppiz" width="420">
  </picture>
</p>

<p align="center">
  <em>A replicated, append-only store in Zig you embed like SQLite - from one
  process to a fleet, with no quorum, no sidecar, and optional TTL for
  rolling-window state.</em>
</p>

<p align="center">
  <img alt="Zig" src="https://img.shields.io/badge/Zig-0.17.1-%23f7a41d">
  <img alt="standard library only" src="https://img.shields.io/badge/std%20library%20only-no%20dependencies-%23f7a41d">
  <img alt="platforms" src="https://img.shields.io/badge/platform-linux%20%7C%20macOS-lightgrey">
</p>

## Quick start

**Get the CLI.** [Install a verified Linux or macOS 15+ binary](RELEASES.md#install-the-cli)
or build from this checkout with Zig 0.17.1.

```bash
zig build -Doptimize=ReleaseSafe
export PATH="$PWD/zig-out/bin:$PATH"
```

**Run a journal.** One process is enough. These commands create a fresh
directory, initialize the member key and genesis, append a message and
read it back. The final command prints the journal position `1:1`.

```bash
data=$(mktemp -d)
coppiz init --dir "$data" --journal main
coppiz append --dir "$data" --journal main --payload "hello"
coppiz read --dir "$data" --journal main
coppiz head --dir "$data" --journal main
```

**Or embed the library.** The API is pre-1.0 - [PRD
0005](docs/prds/0005-embedding-the-library-as-the-product.md) pins the shape,
names will move. The SQLite case: a data directory, an allocator, an `std.Io`,
and a node:

```zig
const std = @import("std");
const coppiz = @import("coppiz");

const gpa = std.heap.page_allocator;
var io_state = std.Io.Threaded.init(gpa, .{});
const io = io_state.io();
var data_dir = try std.Io.Dir.cwd().openDir(io, "data/coppiz", .{ .iterate = true });

try coppiz.journal.init(gpa, io, data_dir, &.{}, "events", coppiz.journal.wallClock);
data_dir = try std.Io.Dir.cwd().openDir(io, "data/coppiz", .{ .iterate = true });
const node = try coppiz.journal.Node.open(gpa, io, data_dir, .{});
defer node.deinit();

const events = node.journalIdByName("events").?;
_ = try node.append(events, "hello coppiz", 0);

var found = false;
try node.readRange(events, null, null, false, false, &found, struct {
    fn on(s: *bool, _: *const coppiz.journal.slot.Slot, _: ?*const coppiz.journal.entry.Entry) anyerror!void {
        s.* = true;
    }
}.on);
```

The directory `data/coppiz` has to exist. `init` runs once per directory. Both
`init` and `open` take over the handle and close it, so each gets its own.

In a cluster, a host writes through the loop of its own member -
`cluster.ClusterNode.localAppend` queues, forwards to the leader and blocks
until the slot folds back - and reads the same way
(`cluster.ClusterNode.localReadRange` runs the read through the loop), or
over the wire as a client to the local member, while the loop runs. The
four host shapes are `examples/`, built and tested by `zig build examples`.

The design starts at [docs/README.md](docs/README.md). Everything below is
detail.

## Using coppiz from another language

Check the installed CLI before opening a journal. Each probe exits with
status zero and writes only its result to stdout. Help also accepts `-h`
or `help`. The version is a single SemVer line without a leading `v`.

```sh
coppiz --help
coppiz --version
coppiz --capabilities
```

The capability probe returns one JSON object. `version` is the same version
string and `features` is an array of stable, case-sensitive identifiers.
Ignore unknown fields and feature names. Check membership before writing.
If discovery fails or the feature is missing, use a regular file instead
of trying an append and retrying it.

| Feature | CLI behavior |
| --- | --- |
| `append.stdin` | `append --payload-file -` reads standard input |
| `append.batch` | `append-batch` accepts framed payloads and flushes one ID per entry |
| `append.batch.ready` | `append-batch --ready` signals completed startup |
| `append.batch.checkpoint` | `--checkpoint` and `--resume-file` verify a saved boundary and stream the suffix |
| `append.batch.checkpoint.prefix` | A checkpoint writer can also serve full live prefix checks |
| `append.batch.group` | `append-batch --group` shares durability barriers across frames |
| `append.batch.prefix` | `append-batch --prefix` and `verify-prefix` check live history |
| `append.batch.read-first` | `--ready --read-first` streams history before readiness |
| `read.length-prefixed` | `read --length-prefixed` writes binary frames |
| `follow` | `follow` streams new records |
| `follow.length-prefixed` | `follow --length-prefixed` writes binary frames |
| `mark-stale` | `mark-stale` can retire an author's entry |
| `settings.local-journal` | Journal settings can change offline |
| `status.local` | `status` can read an offline directory |

Append one binary payload from standard input to the quick-start journal.
Coppiz reads until EOF before acquiring the CLI lock. An empty input appends
an empty payload. Use `--payload-file ./-` for a file literally named `-`.

```sh
printf 'first line\nsecond line' | coppiz append --dir "$data" --journal main --payload-file -
```

For short commands, use one data directory per node. Concurrent CLI calls
take turns through `CLI.LOCK`. The store still has one owner. Leave both lock
files in place. If `serve` holds the store, commands use its configured
operator connection. `status` works offline. Use `status --served` when
checking that a server is ready.

To stream the journal created in the quick start, run the following command.
It starts at the beginning, prints existing records, and then checks for new
ones every 100 ms. Between two looks it holds no lock, so a local writer can run.
Each look compares every byte of the directory with what it verified before and
checks only new records, so damage to an old record still ends the command.
Interrupt it to stop, or pass `--limit N` to exit after N records.

```sh
coppiz follow --dir "$data" --journal main --length-prefixed
```

Both `read` and `follow` accept an inclusive `--from EPOCH:SEQ`, a limit,
`--include-stale`, `--include-expired` and `--length-prefixed`. The default
text output ends each record with a newline. For arbitrary bytes, read four
bytes as an unsigned big-endian length, then read exactly that many bytes.
The body contains the position, author ID with sequence, kind and payload
separated by single spaces. Split only at the first three spaces. There is
no trailing delimiter. A removed record may have just a position and
`(removed)`. Check the kind for `data` before decoding application bytes.
Settings and stale records can contain arbitrary binary payloads.

### Appending a batch or keeping a writer open

Check for `append.batch` in `--capabilities`. The local single-member
command opens the journal once and holds its locks until exit. Stop
`serve` first. Other local CLI commands wait while the writer is open.

Send two records to the quick-start journal on standard input.

```sh
printf '\000\000\000\003one\000\000\000\003two' | coppiz append-batch --dir "$data" --journal main --payload-file -
```

For a file, replace the final dash with its path. Each frame starts with a
four-byte unsigned big-endian payload length followed by exactly that many
raw bytes. Zero means an empty entry. Strip any position, ID and kind
from framed read output before encoding the payload. Each entry uses the
journal's configured durability and no explicit TTL.

For a long-lived writer, send a frame, flush stdin and read one newline-ended
`AUTHOR:SEQ` from stdout. The process flushes each ID before reading another
frame. Drain stdout as you write to avoid filling the pipe. Close stdin at
a frame boundary and check the exit status. Empty input succeeds with no IDs.

**Recovery.** Each complete frame commits independently. A short header,
short body or excessive length stops the command with a nonzero exit
before that record is appended. Earlier appends remain. An I/O failure
or lost acknowledgement can leave the last attempted entry committed.
Reconcile against a fresh read before retrying. For a restore, write to
a fresh staging directory, verify every entry and publish only on success.
Discard a failed staging directory instead of replaying into it.

### Sharing durability costs across a burst

Check for `append.batch.group` and enable `append-batch --group` on a
single-member writer with the default `storage.fsync = every`. Other sync
policies are refused before readiness. The option works alongside
`--ready`, `--read-first` and `--prefix`.

Send the four bytes `ff ff ff fe`, a four-byte unsigned big-endian count
(1 to 1,024), then that many ordinary length-prefixed frames. Limit total
payload to 16 MiB. Each entry must fit the journal limit and the encoded
group must fit the unslotted queue. Send the entire group before waiting
for IDs. Control requests are only valid between groups.

The writer validates all input, syncs the queued group, slots the entries
in order and syncs the journal before returning one ID per line in input
order. All IDs of a group leave in one write. Ordinary frames outside a group still commit individually. For a
time-sensitive grant, drain all preceding replies, sample a fresh clock
and send the grant as an ordinary frame.

**Recovery.** A short group ends the command without writing that group.
Earlier commits stand. A group shares syncs but can recover partially.
After a write failure or lost reply, stop the writer and reopen so queue
replay finishes. Read from the last confirmed position and compare IDs,
order and payloads against the proposed sequence. Resume only after an
exact prefix match, sending just the missing suffix. Stop on a mismatch
or a failed read. Even zero replies can mean the full group landed. Reopening
also repairs a segment in which a power loss left a hole, as long as the queue
still holds everything from the hole on and no other member ever joined.

### Waiting for a writer to open

Check for `append.batch.ready` before passing `--ready` to `append-batch`.
The writer acquires the locks, opens and replays the single-member node,
checks leadership and verifies that the journal exists and allows appends.
It then flushes exactly `READY` followed by LF to stdout before reading
the first frame. Sample a lease clock after receiving this line. The signal
writes no journal entry and makes no guarantee about a future write.
Without `--ready` or `--prefix`, stdout contains only entry IDs.

To read and then write without a second replay, check for
`append.batch.read-first` and pass both `--ready --read-first`. Consume
stdout before sending the first frame. The writer sends the same binary
frames as `read --length-prefixed --include-stale --include-expired`,
followed by four zero bytes and the readiness line. Read lengths and
bodies exactly until the zero length. Never search payloads for the marker.
Zero length here ends the history even for an empty journal. A zero-length
**input** frame still appends an empty entry.

If verification fails, close stdin without writing. If stdout ends before
the readiness line, treat startup as failed and inspect stderr and the exit
status. The writer holds both locks through the entire session.

### Checking a live writer's history

A single-member host can keep appending during a fresh disk check. Check
for `append.batch.prefix` and start `append-batch` with `--prefix`. Startup
reads the existing segments to initialize rolling hashes. The readiness
and initial history options work as before.

1. Between frames, send four bytes of value `0xff` with no body. With
   `--prefix` this reserved length requests a boundary without appending.
   Read one flushed line beginning with `PREFIX EPOCH:SEQ `. The position
   is inclusive (`0:0` for empty history). Save the entire line unchanged
   and the corresponding host history. The writer can resume immediately.
2. In a separate process run `verify-prefix` with the same `--dir` and
   `--journal`. Pass the line via `--token-file PATH` or use
   `--token-file -` and close stdin after the line. Use a token directly
   from your trusted writer. The token itself is unsigned.
3. Compare the length-prefixed records against the saved history, using
   the same framing and visibility as `--read-first`. Require four zero
   bytes, then `VERIFIED EPOCH:SEQ` with LF matching the requested position,
   then EOF and exit status zero. Discard partial output on any failure.

The verifier opens files read-only, checks segment hashes and replays
the control and selected data journal through the captured boundaries.
It neither locks nor repairs the live store. Later writes fall outside
the check. Verification still costs a full replay and uses a separate
process's memory. Keep the writer open and avoid compaction until done.

### Restarting from a trusted host snapshot

Probe for `append.batch.checkpoint`. Use this mode for a single member
with one append-only data journal, the original epoch, default `every`
syncs and a single control segment. The data journal must contain only
complete data entries with no TTL and dense, matching author and slot
sequences starting at one. Settings, stale marks and compaction require
the ordinary writer. This mode supports `--group` and live full audits.

1. Start `append-batch --checkpoint --ready --read-first` with the usual
   directory, journal and payload file arguments. With no saved checkpoint
   the writer verifies and streams all history before the zero frame and
   `READY` line. Compare those records with your trusted history.
2. After draining all outstanding IDs, send four bytes `ff ff ff fd` with
   no body. The writer flushes a signed `CHECKPOINT EPOCH:SEQ …` line
   without appending. Save that entire line with the corresponding verified
   host snapshot. The position is inclusive, or `0:0` for empty history.
   Publish the pair together. Keep the latest trusted pair outside the
   journal and protect it from rollback.
3. On restart add `--resume-file PATH` pointing to that line. Restore the
   matching snapshot, then consume only records **after** its position.
   Require the zero frame and `READY` before using the result. Compare
   the suffix against all known acknowledgements before writing. A valid
   old checkpoint cannot prove that a later acknowledged tail still exists.

The signed line fits in 4 KiB. It binds the journal, control bytes, last
slot and entry hashes, timestamp, segment offset and digest, and the
ordered lengths and seals of earlier segments. Startup checks the control
history, archive headers and seals, and the exact bytes up to the boundary
in its segment. It verifies every suffix record. It retains one active
data file, one control file and at most one window of data entry metadata.
It visits each old segment but trusts the payloads behind old seals.

**Live full audits.** Check for `append.batch.checkpoint.prefix` on the
writer and verifier before combining `--checkpoint` and `--prefix`.
The two individual capabilities alone are insufficient. Add `--prefix`
at startup, with or without a resume file. After readiness use the
[ordinary live check protocol](#checking-a-live-writers-history).
Request a fresh `PREFIX` line with `ff ff ff ff` and pass it unchanged
to `verify-prefix`. The signed restart line has a different purpose.

The verifier reads every original data record starting at the first,
including payloads in old sealed files. It checks seals and the archive
digest, then reads the captured byte range of the active segment even
if that segment has since rolled over. Later records stay outside the
audit. Buffer or stage the result until the final position, terminator,
success marker and process exit all check out. Discard the entire output
on failure, even if earlier frames looked valid.

**Full audit and recovery.** Keep every segment. After closing the writer,
use ordinary `read` or `--read-first` without checkpoint mode to recheck
all payloads and compare the entire backup. A changed control history,
mismatched boundary, pending queue, malformed suffix or missing segment
prevents readiness. Discard partial output. Investigate against a trusted
backup before normal recovery and make a fresh snapshot after a full
comparison. A checkpoint is neither a backup nor a host state snapshot.

### Verification on multicore machines

Every open checks two signatures and the payload hash of each record. For a long
journal of a single member, coppiz spreads that over up to eight threads, the
caller included. The same goes for a live prefix check, a resumed writer and a
large group.

- A record counts as two signatures, and each 4 KiB of payload as one more. A
  second thread starts at 1,024 signatures, which is 512 small records, and one
  more for every further 512. Shorter journals use one thread.
- The threads last for that one open or group and are gone before the command
  goes on. If none can start, the caller checks everything itself.
- Only the caller advances the chain, record by record. It checks a failed
  record again at its turn, so the first error is always the same one.
- Control records and the journals of a cluster are checked by one thread.

Group replies still wait for the durable journal, and a live check still stops
at the captured end.

**What a command costs.** Counted against the v0.12.0 download on a processor
with AVX-512 IFMA, and with all special instructions switched off:

| Command | v0.12.0 | v0.13.0 | Without special instructions |
|---|---|---|---|
| `head`, journal of 10,000 x 256 B | 28,023 M instructions | 242 M | 3,061 M |
| `read`, 50,000 x 256 B | 140,395 M, 43 MiB | 1,251 M, 7 MiB | 15,268 M, 7 MiB |
| 10,000 x 256 B in groups | 51,677 M, 23,900 system calls | 794 M, 583 calls | 6,232 M, 585 calls |

In time, best of seven runs, both versions built for this processor:

| Command | v0.12.0 | v0.13.0 |
|---|---|---|
| `head`, journal of 10,000 x 256 B | 230 ms | 6.5 ms |
| `read`, 50,000 x 256 B | 1,232 ms | 32 ms |
| `append` to a journal of 10,000 x 256 B | 246 ms | 17 ms |
| 10,000 x 256 B in groups | 1,630 ms | 271 ms |
| `append` to an empty journal | 11.3 ms | 10.8 ms |

Appends gain less, because they wait for the disk: a single append for two syncs, a
group for two in all. A short command peaks at 1.6 MiB of memory where it used to need
0.8. All workloads and the commands to repeat them are in
[research 0011](docs/research/0011-cost-of-a-command.md).

### Retention

Enable per-entry expiry and author retirement on the quick-start journal.
Journal settings work offline or on a serving leader. Cluster settings
still go through a server.

```sh
coppiz settings set --dir "$data" --journal main --key ttl.enforce --value per_entry
coppiz settings set --dir "$data" --journal main --key stale.enforce --value author
```

A positive `--ttl` now fails before append if the receiving node has TTL
disabled. Omit it or pass zero for no explicit TTL. To retire an entry
early, pass its append result back to the same author. A serving node must
be the leader to issue the mark. History readers can use `--include-stale`.

```sh
id=$(coppiz append --dir "$data" --journal main --ttl 60000 --payload "temporary")
coppiz mark-stale --dir "$data" --journal main --id "$id"
```

### What is in a data directory

| Name | What it is |
|---|---|
| `member.key` | this member's identity. Nobody can restore it, and whoever has it can write as this member |
| a directory of 32 hexadecimal digits | one journal: numbered segment files `seg-…`, and sometimes `last-seq` |
| `unslotted.queue` | accepted entries that have no position yet |
| `aside` | only while a cluster settles a split: entries that this member is about to get back from the others |
| `pending.admit` | newcomers that wait for `coppiz admit` |
| `coppiz.toml` | your local configuration |
| `LOCK`, `CLI.LOCK` | locks. They hold no data, but leave them in place |

**Never delete `aside` or `unslotted.queue`.** Each can hold the only copy of an
acknowledged entry on this machine. The member removes or empties them itself.

**To back up a directory,** stop the process and copy all of it. For a single member that
cannot stop, use a [live check](#checking-a-live-writers-history) and save what it prints.
[What to do when members of a cluster disagree](docs/runbooks/members-disagree-after-a-split.md)
has its own page.

### Experimental single-member C adapter

Build the shared library and header into `zig-out/lib` and `zig-out/include`.

```sh
zig build embed-c -Doptimize=ReleaseSafe
```

The [header](examples/embed-c/coppiz.h) describes lifetime and ownership.
The adapter uses default storage options, opens one journal per handle and
returns only data entries. Serialize access to a handle. The handle keeps
the store lock until close. The adapter has no network or cluster support.

On Linux with Go and cgo installed, run the [Go smoke test](examples/embed-c/smoke.go)
to exercise persistence and binary reads in process.

```sh
CGO_LDFLAGS="-L$PWD/zig-out/lib -lcoppiz" LD_LIBRARY_PATH="$PWD/zig-out/lib" go run examples/embed-c/smoke.go
```

## Status

Working today: a single process is a complete journal (append, read, follow,
restart), and a cluster replicates for real - the pure membership fold,
election and epoch/merge rules, the node loop over the wire, and settings,
TTL and checkpoint cleanup all in the chain. A host embeds the library and
writes through its member's loop. Not yet: federation
([PRD 0006](docs/prds/0006-scaling-to-groups-sharding-and-parity.md)), the
first host integration, and the service API. The full narrative is in
*[Status and where things are](#status-and-where-things-are)* below, and
what ships in what order in [docs/ROADMAP.md](docs/ROADMAP.md).

Known defects are in the [reports](docs/reports/README.md). Two things to know before
you rely on it:

- **v0.12.0 and earlier can lose or double acknowledged writes in a cluster** that was
  split or had a failover
  ([report](docs/reports/bugs/2026-12-24-members-lose-acknowledged-writes-when-a-leader-returns.md)).
  v0.13.0 fixes it, and only if every member runs it.
  [Upgrade while the cluster is whole](docs/runbooks/members-disagree-after-a-split.md#upgrading-a-cluster-that-runs-v0120).
- On macOS a sync may stop at the drive's cache, so a power loss there may lose
  acknowledged entries
  ([report](docs/reports/bugs/2026-12-24-macos-sync-stops-at-the-drive-cache.md)).

## Overview

**What it is.** coppiz is a replicated, append-only store for Zig programs: a
library you link and give a data directory, with storage, replication,
election and cleanup inside it - nothing to install or run beside it. Entries
are signed, hash-chained, and replicated in full to every member of the
group. One process is a complete, working store (the SQLite shape); a fleet
needs no quorum, no odd member count, and no redeploy; and past one group the
same code composes groups instead of growing one ([ADR
0003](docs/adrs/0003-batteries-included-no-external-infrastructure-at-any-size.md),
[PRD 0006](docs/prds/0006-scaling-to-groups-sharding-and-parity.md)).

**How it works, at a glance.** The design rests on one separation and one
rule ([PRD 0001](docs/prds/0001-journal-core.md)):

- **Entry versus slot.** An *entry* is what an author writes - immutable,
  author-signed, identified by `(author, author_seq)`. A *slot* is where the
  journal put it - `(epoch, seq)`, assigned and signed by the leader of that
  epoch, hash-chained to the previous slot. Content never changes; order can
  heal after a partition by re-slotting unchanged entries.
- **Everything the journal knows about itself is in the chain.** Membership,
  leadership terms, settings, and cleanup are control entries in the same
  chain as data, validated by every member with the same pure rule and folded
  deterministically into state. That is what makes join order unspoofable
  ([RFC 0002](docs/rfcs/0002-how-join-order-is-made-unspoofable.md)),
  settings impossible to disagree on
  ([PRD 0004](docs/prds/0004-settings.md)), and expiry deterministic across N
  clocks ([PRD 0002](docs/prds/0002-ttl-and-staleness.md)).
- **Writes go through the leader; reads are always local.** Every member
  holds the group's journals in full, so a read never leaves the process:

```
client ─append─▶ local member ──forward──▶ leader ──(slot, entry)──▶ every member
                    │ unslotted queue         │ assigns (epoch, seq),       │ validates chain + signatures,
                    │ (durable)               │ stamps slot_ts_ms, signs    │ appends, folds
                    ◀──────────────── read / follow: always local ─────────┘
```

- **Leadership without quorum.** There is no vote: `leader(mode, settings,
  members, liveness)` is a pure function every member evaluates over its
  fold. `seniority` (earliest join - unspoofable, because join order *is*
  chain position), an operator's `configured` authority list (name one of
  two members, or an odd subset of six), or `combined` - all well-defined at
  1, 2, and any even count, and switchable at runtime when the cluster
  allows it. A partition under `seniority` yields a leader per side and a
  deterministic merge on heal
  ([PRD 0003](docs/prds/0003-membership-and-leadership.md)).
- **Scaling by recursion.** A cluster is a group. Past `max_members` the
  system grows by more groups, not a bigger one: groups elect with the same
  function, a journal is owned by one group and routed from the others, and
  cold segments can be stored k-of-m across groups
  ([PRD 0006](docs/prds/0006-scaling-to-groups-sharding-and-parity.md)).

## What it is meant to be

- **Append-only entries**, author-signed and hash-chained, replicated in
  full to every member of its group. No update, no delete; the only
  mutations are TTL expiry and an author marking *its own* entries stale,
  both opt-in per journal and off by default
  ([ADR 0002](docs/adrs/0002-entries-are-immutable-ttl-and-author-staleness-are-the-only-mutations.md),
  [PRD 0002](docs/prds/0002-ttl-and-staleness.md)).
- **TTL with policy**: enforcement off, per entry, or for every entry in the
  journal; expiry marks stale or deletes; deletion is deterministic across
  members because it is itself a journal event
  ([PRD 0002](docs/prds/0002-ttl-and-staleness.md)).
- **Settings live in the journal**, not in per-member config files, so two
  members cannot run different rules on one journal
  ([PRD 0004](docs/prds/0004-settings.md)).
- **Batteries included**: storage, replication, failure detection, election
  and cleanup are inside the library; no coordinator, daemon or broker beside
  it, at any size
  ([ADR 0003](docs/adrs/0003-batteries-included-no-external-infrastructure-at-any-size.md)).
- **Embeddable first**: a Zig library any host links, with the standalone
  `coppiz` node built from the same tree for hosts that would rather talk to a
  process
  ([PRD 0005](docs/prds/0005-embedding-the-library-as-the-product.md),
  [RFC 0001](docs/rfcs/0001-library-first-or-service-first.md)).

## Who it is for

Any program that needs a durable, replicated, append-only record shared
across processes or machines, and finds the existing answers don't fully
cut it: the server-shaped stores (etcd, Postgres, NATS) want a cluster stood
up first; the Raft stores (rqlite, dqlite) want a quorum and an odd member
count, so two nodes can't elect; the gossip/CRDT stores converge but don't
order. coppiz is for the gap between "write files and hope" and "run
infrastructure" - slim at size 1, expandable by settings as members are
added ([ADR 0003](docs/adrs/0003-batteries-included-no-external-infrastructure-at-any-size.md)).
It is general-purpose: not built for any one host.

## Build and test

`zig build test` is the merge gate ([ADR 0010](docs/adrs/0010-verify-packaged-executables-on-each-release-platform.md)): it
builds and runs the unit tests plus the analysis gates - formatting (`zig fmt
--check --ast-check`), the 100-column cap, test registration and forced
declaration analysis, and gate-coverage completeness. The tests of the AVX-512 and
AES code run in extra builds, on processors that have those instructions:

```bash
zig build test
```

Run the analysis gates alone:

```bash
zig build lint
```

Check the documentation: links, headings, paragraph length and the index. This
needs `python3`:

```bash
zig build docs-check
```

Regenerate `docs/configuration.md` after a change to the settings schema, and
`docs/INDEX.md` after a change to a record:

```bash
zig build docs
scripts/docs-index.sh
```

Compare two executables after a change that must not alter behaviour. The script
counts instructions, system calls, syncs and memory, then lets each build extend
a journal the other wrote and compares every answer. It needs Linux with `perf`,
`strace` and GNU `time`. Put the older executable at `./coppiz-old` first:

```bash
zig build -Doptimize=ReleaseSafe
uv run --no-project scripts/compare-builds.py ./coppiz-old zig-out/bin/coppiz
```

## Status and where things are

**Shipped (2026-08-27): the single-member core, the pure cluster core, the
cluster node loop, TTL cleanup end to end, and the embedded-host write
path.** One process is a complete journal - append, read, follow, restart -
with settings, TTL and checkpoint cleanup in the chain.

On top of that sits
the cluster core of [PRD 0003](docs/prds/0003-membership-and-leadership.md):
the pure membership fold, election and epoch/merge rules (driven by the
deterministic simulator, [OQ 27](docs/prds/0003-membership-and-leadership.md)), and the node
loop over the wire - failure detection, election → epoch, admission
(allowlist/open/prompt), and forward/broadcast/backfill, so real processes
replicate: `coppiz serve` runs a node, members join live, appends through a
follower replicate to the leader and back, and a healed partition merges
deterministically and without dropping an acknowledged entry
([ADR 0018](docs/adrs/0018-settle-a-split-without-dropping-anything-first.md)).

The leader's checkpoint cadence ([PRD
0002](docs/prds/0002-ttl-and-staleness.md) phases 4–5) keeps every member's
payloads dropping at the same chain position.

A host embeds the library and
writes through its member's loop (`cluster.ClusterNode.localAppend`), and
`examples/` - `embed-single`, `embed-cluster`, `sidecar`, `short-process` -
builds and tests each host shape ([PRD 0005](docs/prds/0005-embedding-the-library-as-the-product.md)).

`coppiz append`, `read`, `follow` and `head` talk to a serving node over the wire
when the data directory is locked ([OQ 47](docs/rfcs/0006-multi-process-one-data-directory.md)).
`append-batch` and `verify-prefix` work on the directory itself. `mark-stale`,
`status`, `members`, `doctor`, `settings set` and `admit` round out the CLI. The product is named `coppiz`
([ADR 0004](docs/adrs/0004-the-product-is-named-coppiz.md)).

The full design lives in `docs/` - this table is the map; the detail is in
the records, not here.

| Path | What |
|---|---|
| [docs/README.md](docs/README.md) | architecture overview and the documentation taxonomy |
| [docs/prds/](docs/prds/) | what each part is meant to be |
| [docs/rfcs/](docs/rfcs/) | decisions still open, with recommendations |
| [docs/adrs/](docs/adrs/) | decisions made |
| [docs/research/](docs/research/) | evidence, with read dates; open measurement questions live here too |
| [docs/runbooks/](docs/runbooks/) | what to do now when something went wrong |
| [docs/glossary.md](docs/glossary.md) | every term, defined once |
| [docs/ROADMAP.md](docs/ROADMAP.md) | what ships in what order |
| [CHANGELOG.md](CHANGELOG.md), [RELEASES.md](RELEASES.md) | consumer-visible changes; version and release policy |
| `src/journal/`, `src/settings/`, `src/config/` | the single-member core: codecs, chain, segments, store, schema, local config |
| `src/crypto/` | signatures, hashes and checksums, with the CPU's own instructions where it has them |
| `src/net/` | the wire: framing, messages, TCP and in-memory transport, the CLI's client |
| `src/cluster/`, `src/sim/` | membership, election, epochs, merge and the node loop (pure core + `node.zig`); the deterministic simulator |
| `examples/` | one host per shape (embed-single, embed-cluster, sidecar, short-process) - built by `zig build examples`, each a test; `embed-c` is the experimental C adapter |
| `scripts/` | documentation index and checks, release build, comparison of two builds |
| `src/root.zig`, `src/main.zig` | the library; the node binary |

## Origin

coppiz was founded from clanker's
[RFC 0019](https://github.com/maci0/clanker/blob/main/docs/rfcs/0019-shared-state-store.md)
("the spine"),
which surveyed seventeen candidates (stores and log/CRDT libraries alike),
found no general-purpose Zig-native
replicated store, and recorded the decision to build one as a standalone
public project for anyone with the same problem. What that survey
established, and what coppiz inherits from it, is in
[research 0001](docs/research/0001-evidence-carried-from-the-state-store-survey.md);
one worked example of embedding the library is spelled out in
[PRD 0005](docs/prds/0005-embedding-the-library-as-the-product.md).
