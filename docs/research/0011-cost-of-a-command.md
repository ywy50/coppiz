# Research - What a command costs: v0.12.0 against the next version

## Status

Counts measured 2026-12-24. Wall-clock times are pending, see
[Wall-clock results](#wall-clock-results).

Research is evidence, not a decision: it records what exists, how good it is,
and how confident the finding is. The decisions that rest on it are
[ADR 0011](../adrs/0011-check-and-sign-ed25519-with-our-own-code-judged-by-std.md),
[ADR 0012](../adrs/0012-choose-cpu-instructions-at-run-time.md),
[ADR 0013](../adrs/0013-check-records-ahead-on-threads-and-fold-on-one.md) and
[ADR 0016](../adrs/0016-follow-compares-every-byte-and-verifies-what-is-new.md).

## Question

How many instructions, system calls, syncs and bytes of memory does each command
take, compared with the published v0.12.0? And how much of the difference needs
a recent processor?

## TL;DR

- **Commands that open a long journal take about 110 times fewer instructions**
  on a processor with AVX-512 IFMA, and about 9 times fewer with every special
  instruction switched off - `high`, counted.
- **A group of 10,000 entries takes 584 system calls instead of 23,905.** The
  number of syncs is the same, 40 - `high`.
- **A single append still waits for two syncs.** Fewer instructions do not make
  that wait shorter - `high`.
- **Reading 50,000 entries needs 9.5 MiB instead of 43 MiB** - `medium`, peaks
  vary by a few hundred KiB between runs.
- **Small commands need more memory than before:** 3.8 MiB instead of 0.8 MiB
  for one append to an empty journal. Two of the three extra MiB are one huge
  page the kernel hands out for a table area - `high` for the amount.
- **`coppiz init` makes nine syncs instead of five.** Four of them make directory
  names durable ([ADR 0014](../adrs/0014-keep-the-generation-whose-records-reach-furthest.md)).

## Harness

- **Old:** the published `coppiz_0.12.0_linux_amd64`.
- **New:** this tree at `d3c7a36`, built the way a release is built. The
  replication changes that are still being worked on are not in it.
- **New without detection:** the same tree with `ask` in `src/crypto/cpu.zig` and
  `supported` in `src/crypto/ifma.zig` made to answer "nothing", so that only the
  portable routines run. It stands in for an old processor. It is not one.
- **Machine:** AMD Ryzen 9 7950X, Linux 7.3.10, transparent huge pages set to
  `always`, busy with other work.

Counts do not depend on the load, apart from a few dozen futex calls. The script
runs each workload under `perf stat`, `strace -c` and GNU `time`. It then lets
each build extend a journal the other one wrote and compares every answer.

Build the new version:

```bash
zig build -Doptimize=ReleaseSafe -Dstrip=true -Dtarget=x86_64-linux-musl
```

Compare it with an older executable, here one in the current directory:

```bash
uv run --no-project scripts/compare-builds.py ./coppiz_0.12.0_linux_amd64 zig-out/bin/coppiz
```

`zig build test` puts a debug build at the same place, so build again before
measuring.

## Results

Millions of user-space instructions:

| Workload | v0.12.0 | New | Ratio | New without detection | Ratio |
|---|---|---|---|---|---|
| `--version` | 0.35 | 0.03 | 13x | 0.03 | 13x |
| `init` | 6.3 | 0.28 | 22x | 0.88 | 7x |
| append 1 to an empty journal | 15.3 | 3.0 | 5x | 4.9 | 3x |
| append 1 to 10,000 x 256 B | 28,027 | 242 | 116x | 3,032 | 9x |
| append 200 x 256 B, each acknowledged | 1,042 | 49 | 21x | 197 | 5x |
| groups, 10,000 x 256 B | 51,675 | 794 | 65x | 6,232 | 8x |
| groups, 2,000 x 8 KiB | 12,240 | 278 | 44x | 3,200 | 4x |
| `head` on 10,000 x 256 B | 28,022 | 242 | 116x | 3,034 | 9x |
| read 1 of 10,000 x 256 B | 28,023 | 246 | 114x | 3,031 | 9x |
| read 10,000 x 256 B | 28,084 | 256 | 110x | 3,094 | 9x |
| read 50,000 x 256 B | 140,385 | 1,250 | 112x | 15,270 | 9x |
| read 4,000 x 8 KiB | 13,551 | 235 | 58x | 3,600 | 4x |

System calls, syncs and peak memory, old then new:

| Workload | Calls | | Syncs | | Peak MiB | |
|---|---|---|---|---|---|---|
| `--version` | 27 | 7 | 0 | 0 | 0.5 | 0.5 |
| `init` | 64 | 55 | 5 | 9 | 0.8 | 1.1 |
| append 1 to an empty journal | 95 | 58 | 2 | 2 | 0.8 | 3.8 |
| append 1 to 10,000 x 256 B | 519 | 143 | 2 | 2 | 13.2 | 9.1 |
| append 200 x 256 B, each acknowledged | 1,410 | 1,254 | 400 | 400 | 1.1 | 4.3 |
| groups, 10,000 x 256 B | 23,905 | 584 | 40 | 40 | 6.5 | 7.4 |
| groups, 2,000 x 8 KiB | 10,400 | 451 | 8 | 8 | 9.3 | 10.5 |
| `head` on 10,000 x 256 B | 511 | 152 | 0 | 0 | 12.7 | 9.1 |
| read 1 of 10,000 x 256 B | 518 | 171 | 0 | 0 | 13.0 | 9.5 |
| read 10,000 x 256 B | 1,227 | 223 | 0 | 0 | 13.2 | 8.8 |
| read 50,000 x 256 B | 5,667 | 587 | 0 | 0 | 43.2 | 9.5 |
| read 4,000 x 8 KiB | 4,288 | 994 | 0 | 0 | 38.1 | 9.3 |

`coppiz follow` on 10,000 entries of 256 B with nothing new, stopped after ten
seconds: 511,105 million instructions with v0.12.0, 361 million now. About 242
million of those are the first verification. This was counted by hand with
`perf stat`, not by the script.

## Wall-clock results

Not measured yet. The machine was too busy for times to mean anything. They
belong here, taken on a quiet machine, together with these open points:

- times for every workload above, old and new;
- whether signing a group's slots during the queue sync shortens a group;
- the same on a processor without AVX-512 IFMA, on Arm64 and on macOS.

## Analysis

Almost all the work in v0.12.0 was checking signatures, so that is where the
instructions went. With tables per key, a journal by one author is the best
case. A journal whose entries come from more than eight busy authors gets
smaller tables for the rest and gains less. That case was not measured.

What is left of a short append is the disk: two syncs, one for the queue and one
for the journal ([ADR 0008](../adrs/0008-storage-fsync-governs-the-queue.md)).
Groups are the way to share them.

The extra memory of small commands was traced with `/proc/PID/smaps`: 2,048 KiB
in one transparent huge page, in memory that is zero when the program starts.
With huge pages set to `madvise` or `never` it should not appear. That was not
tried.

## What would change the answer

- The replication changes, once they are merged: run the script again.
- A processor without the special instructions, which the third column only
  imitates.
- Journals with many authors.

## References

- `scripts/compare-builds.py`
- [Research 0003](0003-fsync-default-measurement.md) - what one sync costs
- [Research 0009](0009-memory-bound.md) - what bounds a process's memory
