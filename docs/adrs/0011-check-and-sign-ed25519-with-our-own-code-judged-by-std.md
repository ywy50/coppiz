# ADR 0011 - Check and sign Ed25519 with our own code, and let the standard library judge whatever it does not accept

## Status

Accepted - 2026-12-24.

## Context

Opening a journal checks two signatures per entry, nearly all by the same one
or two keys. In v0.12.0 more than 95% of the instructions of `head`, `read` and
a one-entry append were Ed25519 field arithmetic in `std.crypto`, which starts
from nothing for every signature.

[ADR 0009](0009-zig-0-17-1.md) allows only the standard library, and `std` has
no verifier that keeps tables per key. The obvious shortcuts were out: storing
the result of a check, sampling, or a batch equation that accepts with high
probability instead of certainty. Each accepts something the journal's rules
refuse.

## Decision

The library carries its own Ed25519 code in `src/crypto/`, with the standard
library as the reference for both directions.

- **Checking.** `ed25519.verify` accepts a signature only when it has shown that
  `std` would. It recomputes the point R from the signature and compares its
  encoding byte for byte. Whatever it does not accept goes to
  `std.crypto.sign.Ed25519`, which decides and names the error. The two can
  differ in speed, never in the verdict.
- **Signing.** `sign.Key` produces the bytes `std` produces, in constant time.
  The key is expanded once instead of for every signature.

The proof of the first point is the header of `src/crypto/ed25519.zig`.

## Consequences

- The verifier (`ed25519.zig`, `edwards.zig`, `ifma.zig`) is variable time. That
  is fine for signatures, keys and messages, which are public. It must never
  see a secret. The signing files say at the top how they stay constant time.
- A key that signs often enough gets a table of 387 KiB, kept for the life of
  the process. At most eight keys do, plus one table for the base point: about
  3.4 MiB, mapped when a key first earns a table. Later keys use small tables,
  which is slower and gives the same verdicts.
- A broken or crafted signature costs both checks.
- About 3,000 lines of arithmetic are now ours to maintain. A change to them
  needs the tests against `std`: random signatures, flipped bits, points of
  small order, non-canonical encodings, and numbers past the group order.
- The expanded signing key stays in memory beside the key pair while a node is
  open. The pair, which holds the seed, was always there. Neither `std` nor
  this code wipes keys.
- Constant time was checked by tracing: instructions in every version, memory
  addresses only in the portable and the BMI2 one. AArch64 ran under emulation.
  No independent review has taken place.

## References

- Code: `src/crypto/ed25519.zig`, `src/crypto/edwards.zig`,
  `src/crypto/ifma.zig`, `src/crypto/sign.zig`, `src/crypto/basemul.zig`
- Measurement: [research 0011](../research/0011-cost-of-a-command.md)
- Related: [ADR 0012](0012-choose-cpu-instructions-at-run-time.md)
