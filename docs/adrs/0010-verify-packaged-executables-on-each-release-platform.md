# ADR 0010 - Verify packaged executables on each release platform

## Status

Accepted - 2026-12-16. Resolves [RFC 0036](../rfcs/0036-ci-toolchain-pin.md) and OQ 45.

## Context

Through v0.9.0, a consumer had to install Zig to run the CLI. Cross-building
on one host keeps the compiler and build settings uniform, but a successful
link tells us little about locking, journal creation and writes on another OS.
Separate native builds would require multiple toolchain downloads and make
the output harder to reproduce from one checkout.

## Decision

Use GitHub Actions and [Zig 0.17.1](0009-zig-0-17-1.md) to run the docs
gate and the Linux GNU and musl test suites, including the example tests,
on pull requests and release tags. Cross-build the four ReleaseSafe
executables once, then require each downloaded binary to pass a native
journal round trip before a separate job can publish the set.

## Consequences

One build produces the files listed in [the release guide](../../RELEASES.md).
Each release ties them to a reviewed commit with a manifest and checksums.
Only the tag publication job needs write access. A missing runner can delay
the release of all four executables. A round trip exercises ordinary file
operations but cannot establish power-loss durability or platform-specific
signing and notarization.
