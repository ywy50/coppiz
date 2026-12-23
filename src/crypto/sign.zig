//! Ed25519 signing, constant time, byte for byte what `std` produces.
//!
//! A signature is [r]B, two SHA-512 hashes and a little scalar arithmetic.
//! `basemul.zig` computes [r]B from a table built here at compile time, in the
//! copy that suits the running CPU; the key is expanded once instead of per
//! signature. Signatures are deterministic, so the tests can hold this code
//! to std's exact bytes.
//!
//! The nonce and the scalar are secret: see `basemul.zig` for how the
//! multiplication hides them. The hashes and the scalar arithmetic are std's,
//! or lane-parallel forms without a branch or an index.

const std = @import("std");
const builtin = @import("builtin");
const cpu = @import("cpu.zig");
const basemul = @import("basemul.zig");
/// build.zig compiles these copies of `basemul.zig` for a richer x86-64 than
/// the rest of the binary, so only `cpu.features` may let them run.
const basemul_bmi2 = if (builtin.cpu.arch == .x86_64) @import("basemul_bmi2") else basemul;
const basemul_ifma = if (builtin.cpu.arch == .x86_64) @import("basemul_ifma") else basemul;
const Ed25519 = std.crypto.sign.Ed25519;
const Curve = std.crypto.ecc.Edwards25519;
const Sha512 = std.crypto.hash.sha2.Sha512;

/// 1..16 times 2^(10i)B in row i. 39 KiB, computed with std's arithmetic.
const table: basemul.Table align(64) = table: {
    @setEvalBranchQuota(100_000_000);
    var out: basemul.Table = undefined;
    var step = Curve.basePoint;
    for (&out) |*row| {
        var points: [basemul.half]Curve = undefined;
        var before: [basemul.half]Curve.Fe = undefined;
        var product = Curve.Fe.one;
        for (&points, &before, 0..) |*point, *partial, i| {
            point.* = if (i == 0) step else points[i - 1].add(step);
            partial.* = product;
            product = product.mul(point.z);
        }
        step = points[basemul.half - 1];
        for (0..6) |_| step = step.dbl();
        // One inversion serves the whole row.
        var inverse = product.invert();
        var i: usize = basemul.half;
        while (i > 0) {
            i -= 1;
            const z = inverse.mul(before[i]);
            inverse = inverse.mul(points[i].z);
            const x = points[i].x.mul(z);
            const y = points[i].y.mul(z);
            const t2d = x.mul(y).mul(Curve.Fe.edwards25519d2);
            row[i] = basemul.entry(words(y.sub(x)), words(y.add(x)), words(t2d));
        }
    }
    break :table out;
};

fn words(fe: Curve.Fe) [4]u64 {
    const bytes = fe.toBytes();
    var out: [4]u64 = undefined;
    for (&out, 0..) |*word, i| word.* = std.mem.readInt(u64, bytes[8 * i ..][0..8], .little);
    return out;
}

/// The encoding of [s]B for s < 2^253.
fn encodeMultiple(s: [32]u8) [32]u8 {
    var out: [1][32]u8 = undefined;
    encodeMultiples(&.{s}, &out);
    return out[0];
}

fn encodeMultiples(scalars: []const [32]u8, out: [][32]u8) void {
    const found = cpu.features();
    if (found.ifma) return basemul_ifma.encodeMultiples(&table, scalars, out);
    if (found.bmi2) return basemul_bmi2.encodeMultiples(&table, scalars, out);
    basemul.encodeMultiples(&table, scalars, out);
}

/// A signing key with the parts every signature needs already derived.
pub const Key = struct {
    public: [32]u8,
    scalar: [32]u8,
    prefix: [32]u8,

    /// Refuses, as `KeyPair.sign` does, a pair whose halves disagree.
    pub fn init(pair: Ed25519.KeyPair) error{KeyMismatch}!Key {
        const public = pair.public_key.toBytes();
        if (!std.mem.eql(u8, &pair.secret_key.publicKeyBytes(), &public)) return error.KeyMismatch;
        const expanded = expand(pair.secret_key.seed());
        return .{ .public = public, .scalar = expanded[0..32].*, .prefix = expanded[32..].* };
    }

    /// The signature `KeyPair.sign(msg, null)` returns.
    pub fn sign(key: *const Key, msg: []const u8) error{IdentityElement}!Ed25519.Signature {
        var digest: [64]u8 = undefined;
        var h = Sha512.init(.{});
        h.update(&key.prefix);
        h.update(msg);
        h.final(&digest);
        const nonce = Curve.scalar.reduce64(digest);
        // std refuses the identity, which only a zero nonce gives.
        if (std.mem.allEqual(u8, &nonce, 0)) return error.IdentityElement;
        const r = encodeMultiple(nonce);

        h = Sha512.init(.{});
        h.update(&r);
        h.update(&key.public);
        h.update(msg);
        h.final(&digest);
        const challenge = Curve.scalar.reduce64(digest);
        return .{ .r = r, .s = Curve.scalar.mulAdd(challenge, key.scalar, nonce) };
    }
};

/// `KeyPair.generate`.
pub fn generatePair(io: std.Io) Ed25519.KeyPair {
    var seed: [32]u8 = undefined;
    io.random(&seed);
    return pairFromSeed(seed);
}

/// `KeyPair.fromSecretKey`, including its check that the public half is the
/// one the seed gives, which its runtime safety covers in release builds.
pub fn pairFromSecretKey(secret: Ed25519.SecretKey) !Ed25519.KeyPair {
    const pair = pairFromSeed(secret.seed());
    if (std.mem.eql(u8, &pair.secret_key.bytes, &secret.bytes)) return pair;
    // Not the canonical public key: std names what is wrong with it.
    return Ed25519.KeyPair.fromSecretKey(secret);
}

/// `KeyPair.generateDeterministic`. Its one error, a seed whose clamped
/// scalar is zero mod L, cannot happen: that scalar is 8 times a number in
/// 2^251..2^252, and L is a larger prime.
fn pairFromSeed(seed: [32]u8) Ed25519.KeyPair {
    const expanded = expand(seed);
    const public = encodeMultiple(Curve.scalar.reduce(expanded[0..32].*));
    return .{ .public_key = .{ .bytes = public }, .secret_key = .{ .bytes = seed ++ public } };
}

/// SHA-512 of the seed, its first half clamped to a scalar.
fn expand(seed: [32]u8) [64]u8 {
    var out: [64]u8 = undefined;
    Sha512.hash(&seed, &out, .{});
    Curve.scalar.clamp(out[0..32]);
    return out;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Every copy of the kernel this CPU runs.
fn testKernels() []const *const @TypeOf(encodeMultiples) {
    const all = struct {
        fn portable(scalars: []const [32]u8, out: [][32]u8) void {
            basemul.encodeMultiples(&table, scalars, out);
        }
        fn bmi2(scalars: []const [32]u8, out: [][32]u8) void {
            basemul_bmi2.encodeMultiples(&table, scalars, out);
        }
        fn ifma(scalars: []const [32]u8, out: [][32]u8) void {
            basemul_ifma.encodeMultiples(&table, scalars, out);
        }
        const list = [_]*const @TypeOf(encodeMultiples){ portable, bmi2, ifma };
    };
    const found = cpu.features();
    return all.list[0..if (found.ifma) 3 else if (found.bmi2) 2 else 1];
}

test "base point multiples are std's, on every copy of the kernel" {
    const order = Curve.scalar.field_order;
    var scalars: [basemul.batch][32]u8 = undefined;
    var want: [basemul.batch][32]u8 = undefined;
    var got: [basemul.batch][32]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(2);
    for (0..12) |round| {
        for (&scalars, &want, 0..) |*s, *w, i| {
            const v: u256 = switch (round) {
                0 => i + 1,
                1 => order - 1 - i,
                // Every digit the same: 1..7, and -1..-16 below a leading 4.
                2 => if (i < 7) @as(u256, i + 1) * (((1 << 255) - 1) / 31) else (1 << 252) -
                    @as(u256, i % 16 + 1) * (((1 << 250) - 1) / 31),
                3 => @as(u256, 1) << @intCast(4 * i),
                else => prng.random().int(u256) % order,
            };
            std.mem.writeInt(u256, s, v, .little);
            w.* = (try Curve.basePoint.mul(s.*)).toBytes();
        }
        for (testKernels()) |kernel| {
            kernel(&scalars, &got);
            try testing.expectEqualSlices([32]u8, &want, &got);
            // Any number shares the inversion, down to one or none.
            for ([_]usize{ 0, 1, 2, 7 }) |n| {
                @memset(&got, @splat(0));
                kernel(scalars[0..n], got[0..n]);
                try testing.expectEqualSlices([32]u8, want[0..n], got[0..n]);
            }
        }
    }
}

test "key pairs are std's, and a wrong public half gets std's refusal" {
    var prng = std.Random.DefaultPrng.init(3);
    for (0..100) |i| {
        var seed: [32]u8 = undefined;
        prng.random().bytes(&seed);
        const want = try Ed25519.KeyPair.generateDeterministic(seed);
        const got = pairFromSeed(seed);
        try testing.expectEqual(want.secret_key.bytes, got.secret_key.bytes);
        try testing.expectEqual(want.public_key.bytes, got.public_key.bytes);
        try testing.expectEqual(want, try pairFromSecretKey(want.secret_key));

        var broken = want.secret_key;
        if (i < 50) broken.bytes[i] ^= 0x10 else broken.bytes[32..].* = @splat(@intCast(155 + i));
        const refusal = if (Ed25519.KeyPair.fromSecretKey(broken)) |_| unreachable else |err| err;
        try testing.expectError(refusal, pairFromSecretKey(broken));
    }
    var mixed = pairFromSeed(@splat(1));
    mixed.public_key = pairFromSeed(@splat(2)).public_key;
    try testing.expectError(error.KeyMismatch, mixed.sign("", null));
    try testing.expectError(error.KeyMismatch, Key.init(mixed));
}

test "signatures are std's, byte for byte" {
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    var msg: [300]u8 = undefined;
    random.bytes(&msg);
    for (0..301) |len| {
        var seed: [32]u8 = undefined;
        random.bytes(&seed);
        const pair = try Ed25519.KeyPair.generateDeterministic(seed);
        const key = try Key.init(pair);
        const want = try pair.sign(msg[0..len], null);
        const got = try key.sign(msg[0..len]);
        try testing.expectEqual(want.toBytes(), got.toBytes());
    }
}
