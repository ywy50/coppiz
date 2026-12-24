# Bug - A member whose clock is behind stops instead of taking over as leader

## TL;DR

- **What failed:** a new leader stamps its `epoch` entry with its own clock. If that
  clock is behind the last entry of the control chain, its own rules refuse the
  entry (`BadTimestamp`), and the member stops.
- **Impact:** the leader is lost, and the member that should replace it stops as
  well. In a cluster of two nobody is left. The clocks only have to differ by more
  than the time since the last control entry.
- **Resolution:** fixed, unreleased (`277f93c`). Present in v0.12.0.

## Status

Fixed, unreleased - 2026-12-24. Found by the simulator, and confirmed by reading
v0.12.0. Not reproduced with real processes.

## Symptom and impact

`coppiz serve` ends on the surviving member shortly after the leader is lost.

## Reproduction

In the simulator: three members whose clocks differ by up to 8 seconds, and the
leader is cut off shortly after a `settings` or `join` entry.

## Root cause

Slot stamps may not go backwards in a chain. Every other path takes the later of
the clock and the last stamp. `appendEpochFor` took the clock alone. The refusal
came out of a tick, and an error there stops the loop.

## Resolution

`appendEpochFor` takes the later of the two as well.

## Verification

`a member whose clock is behind the chain can take over` in `src/cluster/node.zig`,
and the worlds with different clocks in `LoopWorld: random splits heal into one chain
with every acknowledged entry once`.

## Follow-up

None.

## References

- Investigation: none
- Code: `src/cluster/node.zig` (`appendEpochFor`), `src/journal/chain.zig`
  (`checkChainContinuity`)
- Fix: `277f93c`
