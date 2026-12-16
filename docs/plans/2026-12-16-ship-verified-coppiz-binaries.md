# Plan - Ship verified Coppiz binaries

**Date** 2026-12-16

**Status** In progress

**Related** [Release policy](../../RELEASES.md), [Zig toolchain](../adrs/0009-zig-0-17-1.md)

## Outcome

A reader can download one CLI for Linux or macOS on Intel or Arm, check its
digest and run a journal without installing Zig. A maintainer can exercise
the same build before publishing an immutable tag.

## Scope and constraints

Use the existing version in `build.zig.zon`, dated changelog and CLI probes.
Keep storage, API, wire data and library packaging unchanged. Avoid publishing
from a branch, replacing a tag or overwriting an existing release.

## Decisions and unknowns

Use Zig 0.17.1 in ReleaseSafe mode and publish raw executables alongside
checksums, build details and LICENSE. Check all four native runner types
before relying on them for publication.

## Steps

1. Cover mismatched tags, versions and notes, incomplete files and modified
   downloads in focused tests. Verify that the existing tree lacks the release path.
2. Add scripts for local practice, packaging, verification and a real CLI
   journal round trip. Build for both architectures on both systems.
3. Run the checks from a read-only pull request workflow. Permit publication
   only in a separate tag job after the downloaded builds pass native checks.
4. Document installation, source builds and release recovery, then cut a
   dated release from reviewed main and check public downloads.

## Verification

Run script tests, `zig build test`, workflow lint and a local package build.
Validate the checksums and execute a fresh journal round trip on each native
runner. Compare the remote tag, release notes and downloaded files against
the reviewed commit.

## Completion notes

Pending verification.
