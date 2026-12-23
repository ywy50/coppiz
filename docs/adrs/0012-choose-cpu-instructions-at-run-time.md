# ADR 0012 - Choose CPU instructions at run time, and keep one executable per platform

## Status

Accepted - 2026-12-24.

## Context

Releases are built for the oldest processor of each architecture, so that one
file runs everywhere ([ADR 0010](0010-verify-packaged-executables-on-each-release-platform.md)).
The standard library picks its SHA-256 and AES code when it is compiled. A
downloaded executable therefore never used the SHA, carry-less multiply or
AVX-512 instructions of the machine it ran on.

Separate downloads per processor generation would put the choice on the reader
and multiply the release tests. Raising the minimum processor would stop the
program from starting on older ones.

## Decision

The library asks the processor once per process and picks a routine from the
answer. Every routine has a portable version, and the results are the same.

| Work | Uses | Otherwise |
|---|---|---|
| SHA-256 | SHA-NI, AArch64 SHA2 | `std` |
| CRC-32 | PCLMULQDQ or VPCLMULQDQ, AArch64 CRC32 | `std` |
| signing | AVX-512 IFMA, or BMI2 with AVX2 | portable |
| checking signatures | AVX-512 IFMA | portable |
| the digest behind `follow` | VAES, AES-NI, AArch64 AES | keyed BLAKE3 |

Wide registers are used only if the operating system saves them.

## Consequences

- **Executables are larger.** Stripped, against v0.12.0: 1,807,720 bytes instead
  of 1,019,624 for x86-64 Linux, 1,149,160 instead of 836,328 for Arm64 Linux.
  The signing kernel is in the x86-64 file three times.
- **A build without our `build.zig` needs two more modules.** On x86-64,
  `src/crypto/sign.zig` imports `kernel_bmi2` and `kernel_ifma`, as
  `src/root.zig` has always imported `build_options`. Fetching coppiz as a
  dependency is not affected. [PRD 0005](../prds/0005-embedding-the-library-as-the-product.md)
  *Building without our build script* has the steps.
- **Debug builds do not cover everything.** Zig's own backend cannot assemble
  the AVX-512 and AES code, so `zig build test` compiles those tests again
  with LLVM. They run only on a processor that has the instructions.
- The routines for Intel processors with AVX-512, for AArch64 and for macOS
  have not run on such hardware: AArch64 ran under emulation, macOS was
  compiled only.

## References

- Code: `src/crypto/cpu.zig`, `src/crypto/kernel.zig`, `src/crypto/hash.zig`,
  `src/crypto/mac.zig`, `addKernels` in `build.zig`
- Measurement: [research 0011](../research/0011-cost-of-a-command.md) compares
  the same build with and without the detection
