# Bug - On macOS a sync does not reach past the drive's cache

## TL;DR

- **What failed:** coppiz acknowledges an entry after `fsync`. On macOS that call
  hands the data to the drive and does not make the drive write it down. There is
  a separate call for that, `fcntl` with `F_FULLFSYNC`. Both statements are common
  knowledge about macOS; Apple's manual was not read again for this report.
- **Impact:** a power loss on macOS may lose entries that were acknowledged. A
  crash of the process or of the system does not, as long as the drive keeps its
  power.
- **Resolution:** open. Present in v0.12.0 and on the current branch.

## Status

Open - 2026-12-24. Found by reading the library. Not tested, and no loss was
observed.

## Symptom and impact

After a power loss the journal could end before the last acknowledged entry, or
hold a hole. `storage.fsync = every` promises that this does not happen. On Linux
`fsync` itself asks the drive to flush.

## Reproduction

None. It takes a Mac and a cut of the power to the drive.

## Root cause

`std.Io.File.sync` in Zig 0.17.1 calls plain `fsync` on every POSIX system
(`lib/std/Io/Threaded.zig`). The library knows the constant `FULLFSYNC` but does
not use it there. All syncs in coppiz go through `std.Io.File.sync`.

## Resolution

None yet. `fcntl(fd, F_FULLFSYNC)` behind one function on macOS would do it. What
that costs per append has to be measured first.

## Verification

Read on 2026-12-24: the library function, and that no file under `src/` calls
`fcntl` with `F_FULLFSYNC`.

## Follow-up

The release checks run an ordinary round trip on macOS. They cannot show this.

## References

- Investigation: none
- Code: `src/journal/queue.zig`, `src/journal/store.zig` (every `sync`)
- Spec: [PRD 0001](../../prds/0001-journal-core.md) G4
