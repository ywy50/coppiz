# Research - What a command costs: v0.12.0 against the next version

## Status

Counts and [wall-clock times](#wall-clock-results) measured 2026-12-24.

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
- **10,000 entries in groups take 583 system calls instead of 23,900.** The
  number of syncs is the same, 40 - `high`.
- **A single append still waits for two syncs.** Fewer instructions do not make
  that wait shorter - `high`.
- **Reading 50,000 entries needs 7 to 8 MiB instead of 43 MiB** - `medium`, see the
  note on peaks below.
- **Small commands peak slightly higher than before:** 1.6 MiB instead of 0.8 MiB
  for one append to an empty journal. Most of the difference is program code that
  is mapped from the larger executable - `high`.
- **`coppiz init` makes nine syncs instead of five.** Four of them make directory
  names durable, and so does one more per new segment and per compaction
  ([ADR 0014](../adrs/0014-keep-the-generation-whose-records-reach-furthest.md)).

## Harness

- **Old:** the published `coppiz_0.12.0_linux_amd64`.
- **New:** this tree at `7879e8a`, built the way a release is built.
- **New without detection:** the same tree with `ask` in `src/crypto/cpu.zig` and
  `supported` in `src/crypto/ifma.zig` made to answer "nothing", so that only the
  portable routines run. It stands in for an old processor. It is not one.
- **Machine:** AMD Ryzen 9 7950X, Linux 7.3.10, transparent huge pages set to
  `always`, busy with other work.

Instructions and syncs do not depend on the load. System calls include a few dozen
futex calls that do. Peaks differ between runs of the same executable, by up to
1.5 MiB on long journals. The script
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
| append 1 to an empty journal | 15 | 3.0 | 5x | 4.9 | 3x |
| append 1 to 10,000 x 256 B | 28,028 | 244 | 115x | 3,037 | 9x |
| append 200 x 256 B, each acknowledged | 1,042 | 49 | 21x | 198 | 5x |
| groups, 10,000 x 256 B | 51,677 | 794 | 65x | 6,232 | 8x |
| groups, 2,000 x 8 KiB | 12,240 | 277 | 44x | 3,201 | 4x |
| `head` on 10,000 x 256 B | 28,023 | 242 | 116x | 3,061 | 9x |
| read 1 of 10,000 x 256 B | 28,024 | 242 | 116x | 3,036 | 9x |
| read 10,000 x 256 B | 28,085 | 259 | 108x | 3,082 | 9x |
| read 50,000 x 256 B | 140,395 | 1,251 | 112x | 15,268 | 9x |
| read 4,000 x 8 KiB | 13,549 | 233 | 58x | 3,598 | 4x |

System calls, syncs and peak memory, old then new:

| Workload | Calls | | Syncs | | Peak MiB | |
|---|---|---|---|---|---|---|
| `--version` | 27 | 7 | 0 | 0 | 0.5 | 0.5 |
| `init` | 64 | 55 | 5 | 9 | 0.8 | 1.3 |
| append 1 to an empty journal | 95 | 58 | 2 | 2 | 0.8 | 1.6 |
| append 1 to 10,000 x 256 B | 513 | 164 | 2 | 2 | 12.9 | 7.4 |
| append 200 x 256 B, each acknowledged | 1,410 | 1,256 | 400 | 400 | 1.1 | 2.6 |
| groups, 10,000 x 256 B | 23,900 | 583 | 40 | 40 | 7.0 | 4.3 |
| groups, 2,000 x 8 KiB | 10,401 | 446 | 8 | 8 | 9.4 | 8.8 |
| `head` on 10,000 x 256 B | 511 | 162 | 0 | 0 | 12.7 | 7.4 |
| read 1 of 10,000 x 256 B | 504 | 180 | 0 | 0 | 13.1 | 8.3 |
| read 10,000 x 256 B | 1,221 | 230 | 0 | 0 | 13.1 | 8.0 |
| read 50,000 x 256 B | 5,669 | 579 | 0 | 0 | 42.8 | 7.4 |
| read 4,000 x 8 KiB | 4,283 | 918 | 0 | 0 | 38.3 | 8.6 |

`coppiz follow` on 10,000 entries of 256 B with nothing new, stopped after ten
seconds: 361 million instructions now. v0.12.0 took 511,000 and 731,000 million in
two runs, depending on how many looks it finished in that time. About 242
million of those are the first verification. This was counted by hand with
`perf stat`, not by the script.

## Wall-clock results

Both executables were built for this processor and took turns, seven runs each. The best
run is the one that was disturbed least. The medians give the same picture.

| Command | v0.12.0 | Now | Faster |
|---|---:|---:|---:|
| `read`, 50,000 entries of 256 B | 1,231.9 ms | 31.5 ms | 39x |
| `head`, 10,000 entries | 229.8 ms | 6.5 ms | 35x |
| `read`, 10,000 entries of 256 B | 251.4 ms | 8.0 ms | 31x |
| `read`, 4,000 entries of 8 KB | 262.8 ms | 16.3 ms | 16x |
| `append` to a journal of 10,000 entries | 246.1 ms | 16.6 ms | 15x |
| `append-batch --group`, 10,000 entries of 256 B | 1,629.8 ms | 271.4 ms | 6x |
| `append-batch --group`, 2,000 entries of 8 KB | 437.6 ms | 84.6 ms | 5x |
| `append` to an empty journal | 11.3 ms | 10.8 ms | 1.1x |

Times shrink less than instructions, because the disk's syncs and the start of a process
stay. An append to an empty journal is almost only those.

Signing a group's slots during the queue sync pays off. Without it, the best of 15 runs
took 314.0 ms instead of 272.1 ms for 10,000 entries of 256 B, and 91.7 ms instead of
86.3 ms for 2,000 of 8 KB.

Not measured: a processor without AVX-512 IFMA, Arm64 and macOS.

## Analysis

Almost all the work in v0.12.0 was checking signatures, so that is where the
instructions went. With tables per key, a journal by one author is the best
case. A journal whose entries come from more than eight busy authors gets
smaller tables for the rest and gains less. That case was not measured.

What is left of a short append is the disk: two syncs, one for the queue and one
for the journal ([ADR 0008](../adrs/0008-storage-fsync-governs-the-queue.md)).
Groups are the way to share them.

The coordinator of this work split the 1.6 MiB of a small append: 456 KiB are
private memory, against 376 KiB with v0.12.0, and the rest is mapped program code.
An earlier state of this version peaked at 3.3 to 3.8 MiB, because its zeroed tables
earned a 2 MiB huge page from the kernel. They are now mapped when a key first
needs one.

**In a cluster**, from the author of those changes, per append of 256 bytes and not
repeated here. Counts are taken on the leader, with v0.12.0 first:

| Load | Million instructions | System calls | Syncs |
|---|---|---|---|
| 1 client, 1 node | 4.43, 0.23 | 20.3, 11.4 | 2.0, 2.0 |
| 16 clients, 1 node | 4.44, 0.09 | 18.3, 6.2 | 2.0, 1.19 |
| 16 clients, 3 nodes | 4.44, 0.09 | 20.7, 8.4 | 2.0, 1.20 |

An idle single node makes 42 system calls in five seconds instead of 609. A joiner
still makes one sync per entry it fetches.

## What would change the answer

- A processor without the special instructions, which the third column only
  imitates.
- Journals with many authors.

## References

- `scripts/compare-builds.py`
- [Research 0003](0003-fsync-default-measurement.md) - what one sync costs
- [Research 0009](0009-memory-bound.md) - what bounds a process's memory
