# Bug - Blocking cluster tasks can run on the event loop

## TL;DR

On a small CPU allocation, starting a cluster node or serving a request
could block the caller indefinitely. Coppiz now requires concurrent
execution for the tasks that must keep running beside the caller.

## Status

Resolved in v0.10.0.

## Symptom and impact

The release rehearsal stopped in the Linux tests. Under four-CPU
affinity, a local reproduction showed a live server and a client waiting
for `status --served`. The same command timed out after three seconds
with v0.9.0 on one through four CPUs. It succeeded with five and eight.
The five dispatch sites used `Group.async` from v0.1.0 through v0.9.0.
Local operations on an unserved journal do not start this loop.

## Reproduction

On Linux with CPUs 0 through 3 available, limit the full suite to them.
Use a fresh checkout to avoid reusing a cached successful test.

```sh
timeout 240 taskset -c 0-3 zig build test -Dtarget=x86_64-linux-gnu --summary all
```

The regression test `the loop serves a wire client over the hub without
async slots` reproduces the failure on larger machines too. Before the
fix it timed out in isolation.

## Root cause

Zig 0.17.1 defaults the threaded async limit to the CPU count minus one.
When the budget fills, `Group.async` can run its task immediately on the
caller. The node needs a loop, a timer, an accept task and one reader per
connection. With three available async slots, the first reader ran on the
loop itself. The reader waited for the client's next frame while the loop
could no longer answer the previous one.

## Resolution

Use `Group.concurrent` for the loop, timer, accept, dial and reader tasks.
Start the loop last and cancel any partial group if startup fails.
`ClusterNode.startChecked` returns the error to the host. The original
`start` signature remains available and leaves a failed node stopped.
An unavailable reader closes its connection. A failed dial enters the
existing retry path. No settings or journal migration is needed.

## Verification

The corrected Linux tests passed on one CPU with musl and four CPUs
with GNU. The no-async-slot test completed a hello, append and read.
Separate tests cover a partial start, refusal of local work after failed
startup, dropping a connection without a reader and retrying a dial.
Real `status --served` requests also succeeded on one through four CPUs.

## Follow-up

A host can still exhaust its configured concurrency budget. Check
`startChecked` for `error.ConcurrencyUnavailable` when startup failure
needs reporting.

## References

- [Cluster startup and dispatch](../../../src/cluster/node.zig)
- [Embedding contract](../../prds/0005-embedding-the-library-as-the-product.md)

https://github.com/ywy50/coppiz/pull/243
