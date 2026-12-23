# PRD 0005 - Embedding: the library as the product, the node binary, and hosts (clanker first)

## Status

Shipped (steps 1–3) - 2026-08-27. Draft 2026-08-21, reframed the same day
after the operator clarified that coppiz is for anyone with this class of
problem, not for clanker specifically. Source of truth: `src/root.zig`
(library API), `src/main.zig` (node), `examples/` (one host per shape, and
`embed-c`, an experimental C adapter for a single member);
`src/api/` (a service API) is deferred behind the first non-Zig consumer
([ADR 0007](../adrs/0007-the-library-is-the-primary-surface.md)).

Since v0.10.0 a host can use `ClusterNode.startChecked()` to detect an
unavailable worker. The original `start()` remains available. CLI commands
preserve earlier writes when stdout or stderr is a shared regular file.

The embedded write path shipped with the cluster loop:
`cluster.ClusterNode.localAppend` runs a host's append through the loop -
durable queue, then the leader slots or the follower forwards - so a host
on a follower writes without touching the wire, and the entry replicates
like any other. The embedded *read* path followed: `localReadRange` routes
a host's synchronous read through the loop - the loop runs the range over
its own state (atomic with respect to its own mutations) and copies the
records, and the host's callback replays the copies on its own thread - so
a host thread never touches the folds while the loop runs.

`examples/`
carries one host per shape - `embed-single` (size 1, no network),
`embed-cluster` (three embedded nodes in one process; a partition and
heal, with the host's writes readable throughout, read through the loop),
`sidecar` (a host speaking to a node over the wire, embedded and, since
the G2 pairing, against a real `coppiz serve` over TCP), and, since
2026-08-30, `short-process` (a command-line tool that opens, appends,
reads and closes once per invocation) - built by `zig
build examples` and each a test run by `zig build test`.

The *Failure modes* row for a host that never calls `run()`/`tick()` is
carried by `coppiz doctor` since 2026-08-31. A directory whose chain names
more than one member, with no node serving it, is the state in which
nothing replicates and no member is watched, and it produces no error
anywhere else - `Node.open` succeeds, appends succeed, reads succeed.
`doctor` now names it, and names an unset `listen` beside it, because a
member peers cannot reach will not replicate once it does serve. At size 1
it stays quiet: a stopped single member is the ordinary resting state.

## Problem

The bar is the one the brief names: SQLite, dqlite, rqlite - "you can just
use those libraries and all the implications are already built in", with no
extra infrastructure to set up. What makes SQLite easy to embed is specific:

- it is a library, linked into the host, with no process to run;
- its whole state is a file the host names;
- the API is small and synchronous from the caller's point of view;
- it needs no network, no identity, no configuration to be useful at size 1;
- several processes on one machine can open the same file.

A replicated journal cannot be *that* simple in every respect - it has peers,
a key, a listener - but it can be that simple *at size 1* and grow from there
by configuration of the same node ([ADR 0003](../adrs/0003-batteries-included-no-external-infrastructure-at-any-size.md)).
The last SQLite property, several processes on one file, is the one coppiz
does not inherit for free and is [OQ 47](../rfcs/0006-multi-process-one-data-directory.md).

Who this is for: any program that needs a durable, replicated, append-only
record shared across processes or machines and finds that the existing
answers either need a cluster stood up first (etcd, Postgres, NATS), need a
quorum and an odd count (Raft stores), or converge without ordering (CRDT
stores) - research 0001 lists what was surveyed. clanker is the first such
host and the one whose constraints are best known; its specifics are an
*example* below, not the design.

## Goals

1. A Zig host adds coppiz as a `build.zig.zon` dependency and opens a journal
   with a data directory and nothing else; no peers means a one-member
   cluster.
2. The same library, wrapped, is the `coppiz` node binary: a host that does
   not want to link it runs it and speaks to it over a small API.
3. Nothing outside the library is required at any size (ADR 0003): no
   coordinator, daemon, broker or discovery service.
4. The library exposes follow/subscribe so a host can react to new slots
   without polling.
5. The host controls threading and I/O: the library spawns nothing the host
   did not ask for and does all I/O through the host's `std.Io`.
6. A host that must keep secrets and sockets out of part of itself (a
   sandbox, a plugin boundary) can do so: the library is reachable through a
   single in-process call that the host can gate however it likes.

## Non-goals

- **No supported language bindings in v1.** `zig build embed-c` builds an
  experimental C adapter for one member. A stable C ABI for clusters is roadmap,
  and the node binary covers other hosts meanwhile.
- **No ORM, no schema on payloads.** Payloads are bytes; a host's JSON lines
  go in as they are.
- **No host-specific code in the library.** Nothing in `src/` knows about
  clanker or any other host; host adapters live in the host.

## Design

**The library API** (sketch, updated 2026-08-29 to the shipped shape; names
may still move):

```zig
const coppiz = @import("coppiz");

var data_dir = try std.Io.Dir.cwd().openDir(io, "data/coppiz", .{ .iterate = true });
try coppiz.journal.init(gpa, io, data_dir, &.{}, "events", &coppiz.journal.wallClock);
data_dir = try std.Io.Dir.cwd().openDir(io, "data/coppiz", .{ .iterate = true });
const node = try coppiz.journal.Node.open(gpa, io, data_dir, .{});
defer node.deinit();

const events = node.journalIdByName("events").?;        // name → id (the control fold's registry)
const id = try node.append(events, "hello coppiz", 0);  // (journal, payload, ttl_ms); blocks until slotted
try node.markStale(events, id);                         // only our own entries

var found = false;
try node.readRange(events, null, null, false, false, &found, struct {
    fn on(s: *bool, _: *const coppiz.journal.slot.Slot, _: ?*const coppiz.journal.entry.Entry) anyerror!void {
        s.* = true;
    }
}.on);                                                  // slots in chain order; visibility folded

try node.follow(events, cursor, ctx, onSlot);           // called on the host's io
_ = node.leader(); _ = node.settings(); _ = node.journalSettings(events);
```

`init` and `open` both take over the directory handle and close it, on an error
too. That is why the sketch opens it twice.

In a cluster, the host writes through its member's loop
(`cluster.ClusterNode.localAppend`) and reads the same way
(`cluster.ClusterNode.localReadRange`) - both block until the loop answers.

The API takes a journal by name or id and never assumes the local group owns
it: when a journal lives in another group ([PRD 0006](0006-scaling-to-groups-sharding-and-parity.md)),
`append` and `read` forward, and the host's code does not change.

`Node.open` alone is the SQLite case: a one-member cluster, the process is its
own leader, every call is local. To make it a cluster member, the host hands the
open node to `cluster.ClusterNode.init`, whose options carry the transport, the
listener, the advertised address, the allowlist and the peers to dial.
`coppiz serve` fills those from `coppiz.toml`; the library does not read that
file by itself.

**Memory of an open node.** The fold keeps one table entry per journal entry,
and that is most of a node's memory. `OpenOptions.keep_entries = false` leaves
the table out, for a process that only appends and reads ranges.

- `readById`, `markStale`, checkpoints and a read of a journal that hides entries
  need the table. Calling one of them without it panics with a message, because
  the caller promised not to.
- A journal that cannot be read without the table gets it anyway: one with
  entries that can expire, stale marks, an entry that comes twice, or entries
  waiting in the queue. The open notices this by itself.
- The default is `true`. The CLI passes `false` for every command that can do
  without.

**Reading long ranges.** `Node.readRange` holds a whole segment (up to 64 MiB)
while it hands out records. `Node.streamRange` is for a callback that is done
with a payload when it returns: it holds 256 KiB, or one record if that is
larger.

**Signing.** `Node.key()` returns the member's key expanded for signing.
`journal.signing` and the `signWith` functions of `journal.entry` and
`journal.slot` sign with it, without expanding the key each time.

**I/O and threads.** The host supplies a `std.Io`. No cluster worker
starts until the host calls `startChecked()` or `start()`. The loop,
timer, optional listener, readers and dials require concurrent execution.
A host can use the default `std.Io.Threaded` even on one CPU.

One exception to "the library spawns nothing": opening a long journal of a
single member starts up to seven threads with `std.Thread` to check signatures.
They are gone before `Node.open` returns
([ADR 0013](../adrs/0013-check-records-ahead-on-threads-and-fold-on-one.md)). An
`appendGroup` of 512 entries or more does the same, and one of 64 or more runs a
sync through `io.async`.

If startup cannot reserve workers, Coppiz cancels the partial group and
leaves the node stopped. `startChecked()` reports
`error.ConcurrencyUnavailable`. The CLI uses this checked form. A reader
that cannot start closes just its connection. Failed dials follow the
normal retry schedule.

**One data directory, one process (v1).** `open` takes an exclusive lock on
`<data_dir>/LOCK`; a second process gets `error.AlreadyOpen`. This is the one SQLite
property coppiz does not have yet: SQLite lets N processes share one file
through file locks and a busy timeout, and a host that runs several short
processes on one machine (clanker's `run`s beside its `serve`) would expect
the same. The v1 answer is "the long-lived process owns the directory, the
short-lived ones talk to it", and [OQ 47](../rfcs/0006-multi-process-one-data-directory.md) asks whether
coppiz should instead support multi-process opens natively.

**Building without our build script.** A host that fetches coppiz as a
dependency gets everything from `build.zig`. One that compiles `src/root.zig`
itself has to supply three modules to it:

| Module | Contents | Needed on |
|---|---|---|
| `build_options` | `pub const version_text: []const u8`, the version from `build.zig.zon` | every target |
| `kernel_bmi2` | a copy of `src/crypto/kernel.zig` and the six files it needs, compiled with `bmi`, `bmi2`, `avx2` | x86-64 |
| `kernel_ifma` | another copy, compiled with those and `avx512f`, `avx512dq`, `avx512cd`, `avx512bw`, `avx512vl`, `avx512ifma`, `avx512vbmi2`, `vpclmulqdq` | x86-64 |

The six files are `basemul.zig`, `crc.zig`, `invert.zig`, `lanes.zig`,
`scalar.zig` and `sha512.zig`. They are copies because Zig lets a file belong to
one module only. The program picks a copy at run time, so the host's own target
does not need these features ([ADR 0012](../adrs/0012-choose-cpu-instructions-at-run-time.md)).
`addKernels` in `build.zig` is the reference.

**The node binary** is `src/main.zig`: the library plus a TOML config, a
CLI (`init`, `serve`, `append`, `append-batch`, `verify-prefix`, `read`,
`follow`, `mark-stale`, `head`, `status`, `members`, `doctor`, `settings`,
`admit`; `settings schema` is PRD 0004's). The
offline `reconfigure` of [OQ 5](../rfcs/0014-offline-reconfigure.md) and the format
`migrate` named in Failure modes are not commands yet. The service API
on a listen address is deferred behind the first non-Zig consumer
([ADR 0007](../adrs/0007-the-library-is-the-primary-surface.md)); its shape when
added is below, and the build makes both from one tree either way.

**Service API shape** (when added): HTTP/1.1 + JSON on a separate port from
replication, for non-Zig hosts, for short-lived processes beside a
long-lived node (the multi-process case above), and for operators. One
resource per journal, cursors as `epoch:seq`, follow as SSE. It is a thin
wrapper that calls the library - never a second implementation of any rule.

**Examples directory.** `examples/` carries one minimal host per shape, each
built by `zig build examples` and each a test: `embed-single/` (size 1, no
network), `embed-cluster/` (three embedded nodes in one test process,
partition and heal), `sidecar/` (a host speaking to a `coppiz` node), and
`short-process/` (a CLI tool in short-lived invocations). `embed-c/` beside them
is not a host but the experimental C adapter, tested by `zig build test` and
installed by `zig build embed-c`. These
are the contract that the library serves hosts in general; a change that
breaks an example breaks the build.

**Host shapes.** The shapes the design is checked against, and the API
property each one puts pressure on ([RFC 0021](../rfcs/0021-host-shapes.md)
option B; the RFC's target-selection half is still open):

| Shape | The host | What it presses on | Example |
|---|---|---|---|
| Embedded, long-lived | clanker: one process owns the directory for its life | size-1 cost, no daemon, the host's own `std.Io` | `embed-single/`, `embed-cluster/` |
| Short process | a CLI tool that runs, does one thing, exits | open/close cost, state that must survive the close (member key, `author_seq`), one-process-per-directory ([OQ 47](../rfcs/0006-multi-process-one-data-directory.md)) | `short-process/` |
| Separate process over the wire | a host that talks to a node it does not embed | the wire being the same library, not a second implementation | `sidecar/` |

The short-process shape is the one clanker does not exercise, which is why
it is the second example host the roadmap promised. It is checked, not
asserted: `short-process/` opens the same directory three times in
sequence and fails the build if a later invocation cannot see an earlier
one's entries, if `author_seq` restarts, or if the head does not advance
by exactly one slot per invocation. What it does *not* cover is two
processes open at once - that is OQ 47's question, and `open` still takes
an exclusive lock.

### Example host: clanker

clanker is the first host and the origin of the project (its RFC 0019). What
it does today, read in its tree on 2026-08-21:

- Per-session state is one SQLite database per conversation
  (`state/sessions/<id>.db`, clanker ADR 0033 / PRD 0044), written **directly
  in-process** by whichever clanker process saves the session - `serve`,
  `run` or `repl` - through a vendored SQLite amalgamation
  (`vendor/sqlite/sqlite3.c`, `src/util/sqlite.zig`). Cross-process
  contention is SQLite's own file locking plus a 5 s busy timeout; `serve`
  additionally holds a per-session lock in-process to avoid a lost update
  between its own threads. There is no shared database reached over loopback.
- Loopback HTTP is clanker's **mesh replication wire**: an owning instance
  ships a session's append-only `events` stream to peers
  (`POST /api/sessions/<id>/events`, backfill with `GET …/events?after=`),
  and a peer accepts a record only at `cursor + 1` into a replica database
  under `state/mesh/<owner>/sessions/`. That is a single-author, cursor-checked,
  append-only stream - the exact shape of a coppiz journal with one author.
- Its other streams (`improvements.jsonl`, `token_stats.jsonl`,
  `autolearn.jsonl`, `reasoning.jsonl`) are JSONL files with no replication.
- Sandboxed WASM guests never touch SQLite or the network directly; they go
  through name-gated host functions (`ck_session`, planned `ck_state`).

How coppiz fits that host, two routes, both speaking to the same library:

| Route | How a guest reaches the journal | clanker change | Trade |
|---|---|---|---|
| **A. library inside `serve`, behind a host function** (clanker RFC 0019 option A + T) | guest calls `ck_state` (name-gated, like `ck_chat`); host calls the library in-process | one host channel + routes; coppiz as a dependency beside the already-vendored SQLite | single static binary kept; keys and sockets never in the sandbox; the path clanker's RFC recommends |
| **B. `coppiz` node beside clanker, guest or host speaks the service API** | a guest or native client speaks loopback HTTP to a `coppiz` process per instance ([RFC 0001](../rfcs/0001-library-first-or-service-first.md) option B) | `network_allow` to loopback | none to the harness - zero harness change, so it works for experiments today; but clanker's `network_allow` cannot scope a guest to one port, and a second daemon is what its PRD 0011 rules out |

What clanker would put in first: the event streams it already replicates by
hand (session `events`, and the JSONL streams that have no replication at
all) - single-author journals, which exercise replication and backfill without
exercising leadership under contention. The ~16 KB of contended documents
(goals, cards) next, as a journal folded into state, which is what clanker's
board already is (its ADR 0001). Session *transcripts* and blobs stay in
SQLite. The multi-process point above matters here: clanker's short-lived
`run`/`repl` processes write session files directly today, and under coppiz
v1 they would append through `serve` instead - or OQ 47 is answered.

**Dependencies.** All other PRDs; RFC 0001; ADR 0003. For the clanker
example: its RFC 0019 and stage-1 spike note.

**Implementation.**

1. `src/root.zig` - the public API surface over `src/journal/` and
   `src/cluster/`; `examples/embed-single/` built by `zig build examples`.
2. `examples/embed-cluster/` once PRD 0003 exists.
3. `src/main.zig` - the node CLI over the library;
   `examples/sidecar/`.
4. `src/api/` - the service API (deferred behind the first non-Zig
   consumer, [ADR 0007](../adrs/0007-the-library-is-the-primary-surface.md)).
5. First host integration, in that host's tree (for clanker: a branch that
   fetches coppiz, adds `ck_state`, routes one stream through it behind a
   flag, measured against its spike note's three journeys - burst, backfill,
   hostile wire).

## Failure modes

| Condition | Behaviour |
|---|---|
| Host opens a data directory another process holds | `open` fails with `AlreadyOpen`; never two nodes on one directory (v1; OQ 47) |
| Host never calls `run()`/`tick()` | local appends work at size 1; with peers, nothing replicates and the failure detector never runs - `doctor` names it |
| Library version and on-disk version differ | `open` refuses unknown newer formats; older formats are migrated only by an explicit `coppiz migrate` |
| Service API reachable without auth | v1 binds loopback by default; a non-loopback bind without the auth setting is a startup warning ([OQ 38](../rfcs/0007-service-api-auth.md)) |

## Acceptance criteria

- [x] (G1) `examples/embed-single/` opens, appends, reads and follows with no
  config beyond a directory; builds from a fresh checkout with
  `zig build examples`.
- [x] (G2) The `coppiz` binary and `examples/sidecar/` replicate to each other
  (one embedded, one standalone) - proof that the two surfaces are one
  library. `examples/sidecar/` speaks the wire to an embedded node behind
  the hub (its own test) and, since 2026-08-28, to a real `coppiz serve`
  over loopback TCP (`zig-out/bin/sidecar --address … --key-dir …`); the
  TCP pairing is an e2e in the node binary's own tests.
- [x] (G3) A fresh checkout's `build.zig.zon` declares no dependencies and
  the examples run with no other process started (a test asserts the
  process table).
- [x] (G4) `follow` delivers a new slot to a callback without the host
  polling.
- [x] (G5) No cluster worker exists before the host calls `start()` or
  `startChecked()`. The size-1 path starts no worker of the host's `std.Io`. It
  does start checking threads for a long journal, which end with the call that
  started them (*I/O and threads*); the test uses a short one and does not count
  them.

  Pinned 2026-08-29 by `(PRD 0005 G5) no thread exists
  before start(), and the size-1 path needs none` in `src/cluster/node.zig`.
  It counts the worker threads of an `Io.Threaded` the test owns
  exclusively, walking the implementation's own `worker_threads` list -
  `std.Thread` enumerates nothing, and no portable OS call does either.

  The test is two-sided: the count is 0 after `journal.Node.open`, an
  append and a read at size 1, and still 0 after `ClusterNode.init`, then
  above 0 once `start()` has run. The size-1 half runs on an `Io` whose
  concurrent and async limits are both `.nothing`.
- [x] The [cluster regression tests](../../src/cluster/node.zig) exercise
  a complete wire round trip without async slots and check cleanup after
  worker allocation fails.
- [x] The [CLI tests](../../src/main.zig) preserve the inherited stdout and
  stderr offsets when the parent redirects several commands to one file.
- [ ] (G6) A host can reach every library call through one function it
  gates itself - the clanker branch's `ck_state` is the first proof, with
  no filesystem grant and no `network_allow` on the guest side.

## Open questions / future work

- Library-first or service-first - decided: option A ([ADR 0007](../adrs/0007-the-library-is-the-primary-surface.md);
  [RFC 0001](../rfcs/0001-library-first-or-service-first.md) decided, [OQ 15](../adrs/0007-the-library-is-the-primary-surface.md) resolved).
- Several processes on one data directory, SQLite-style (OQ 47).
- Which non-clanker hosts are the design targets, and what they need that
  clanker does not (OQ 46).
- Service API auth when bound off loopback (OQ 38).
- A stable C ABI for non-Zig hosts, beyond the experimental single-member
  adapter - roadmap.
- Whether clanker's stage-1 spike code is extracted or the integration starts
  clean (OQ 30).
