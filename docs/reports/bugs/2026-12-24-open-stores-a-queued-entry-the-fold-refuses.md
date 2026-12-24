# Bug - The open writes a queued entry to the journal before it knows that the rules accept it

## TL;DR

- **What failed:** an open slots what a crash left in the queue. It wrote each entry to
  the journal first and applied the rules afterwards. If the rules refused the entry,
  the record was already in the file.
- **Impact:** that open failed, and so did every later one. It takes a queued entry
  whose number is behind the author's newest one in the journal.
- **Resolution:** fixed, unreleased (`dc73a1d`). Present in v0.12.0.

## Status

Fixed, unreleased - 2026-12-24. Found by the simulator, and confirmed by reading
v0.12.0.

## Symptom and impact

Every command ends in `DuplicateConflict` after a restart.

## Reproduction

With the library: queue an entry with number 2 on a journal whose newest entry of the
same author has number 3, close the node, and open it again.

## Root cause

`replayQueue` called `store.append` before `applyData`. A live append checks what it can
before it writes anything. The replay did not.

## Resolution

The open checks the number before it writes. An entry that cannot be slotted, or not
yet, stays in the queue, and the open goes on.

## Verification

`a queued entry that can not be slotted does not break the journal` in
`src/journal/journal.zig`.

## Follow-up

Such an entry stays in the queue for good. No command shows it.

## References

- Investigation: none
- Code: `src/journal/journal.zig` (`replayQueue`)
- Fix: `dc73a1d`
