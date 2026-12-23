//! Ed25519 signing, constant time, byte for byte what `std` produces.
//!
//! A signature is [r]B, two SHA-512 hashes and a little scalar arithmetic.
//! `kernel.zig` computes it from a table built here at compile time, in the
//! copy that suits the running CPU, for several messages at once if there are
//! several. The key is expanded once instead of per signature. Signatures are
//! deterministic, so the tests can hold this code to std's exact bytes.

const std = @import("std");
const builtin = @import("builtin");
const cpu = @import("cpu.zig");
const kernel = @import("kernel.zig");
/// build.zig compiles these copies of `kernel.zig` for a richer x86-64 than
/// the rest of the binary, so only `cpu.features` may let them run.
const kernel_bmi2 = if (builtin.cpu.arch == .x86_64) @import("kernel_bmi2") else kernel;
const kernel_ifma = if (builtin.cpu.arch == .x86_64) @import("kernel_ifma") else kernel;
const basemul = kernel.basemul;
const Ed25519 = std.crypto.sign.Ed25519;
const Curve = std.crypto.ecc.Edwards25519;
const Sha512 = std.crypto.hash.sha2.Sha512;

/// 1, 3 .. 31 times 2^(10i)B in row i. 39 KiB, computed with std's arithmetic.
const table: basemul.Table align(64) = table: {
    @setEvalBranchQuota(100_000_000);
    var out: basemul.Table = undefined;
    var step = Curve.basePoint;
    for (&out) |*row| {
        const twice = step.dbl();
        var points: [basemul.half]Curve = undefined;
        var before: [basemul.half]Curve.Fe = undefined;
        var product = Curve.Fe.one;
        for (&points, &before, 0..) |*point, *partial, i| {
            point.* = if (i == 0) step else points[i - 1].add(twice);
            partial.* = product;
            product = product.mul(point.z);
        }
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
            for (words(y.sub(x)) ++ words(y.add(x)) ++ words(t2d), row) |word, *entries|
                entries[i] = word;
        }
        for (0..2 * basemul.window) |_| step = step.dbl();
    }
    break :table out;
};

fn words(fe: Curve.Fe) [4]u64 {
    const bytes = fe.toBytes();
    var out: [4]u64 = undefined;
    for (&out, 0..) |*word, i| word.* = std.mem.readInt(u64, bytes[8 * i ..][0..8], .little);
    return out;
}

/// What `KeyPair.sign` may return.
pub const Error = std.crypto.errors.IdentityElementError || std.crypto.errors.NonCanonicalError ||
    std.crypto.errors.KeyMismatchError || std.crypto.errors.WeakPublicKeyError;

/// A signing key with the parts every signature needs already derived.
pub const Key = struct {
    public: [32]u8,
    secret: u256,
    prefix: [32]u8,

    /// Refuses, as `KeyPair.sign` does, a pair whose halves disagree.
    pub fn init(pair: Ed25519.KeyPair) Error!Key {
        const public = pair.public_key.toBytes();
        if (!std.mem.eql(u8, &pair.secret_key.publicKeyBytes(), &public)) return error.KeyMismatch;
        const expanded = expand(pair.secret_key.seed());
        return .{
            .public = public,
            .secret = std.mem.readInt(u256, expanded[0..32], .little),
            .prefix = expanded[32..].*,
        };
    }

    /// The signature `KeyPair.sign(message, null)` returns.
    pub fn sign(key: *const Key, message: []const u8) Error!Ed25519.Signature {
        var out: [1][64]u8 = undefined;
        try key.signMany(&.{message}, &out);
        return .fromBytes(out[0]);
    }

    /// The most messages for one `signMany`.
    pub const batch = kernel.batch;

    /// `sign` for each message, sharing work between them.
    pub fn signMany(
        key: *const Key,
        messages: []const []const u8,
        out: [][64]u8,
    ) Error!void {
        const found = cpu.features();
        if (!switch (found.ifma) {
            true => run(kernel_ifma, key, messages, out),
            false => if (found.bmi2)
                run(kernel_bmi2, key, messages, out)
            else
                run(kernel, key, messages, out),
        }) return error.IdentityElement;
    }
};

/// The expanded key of a pair that others may replace at any time.
pub const Signer = struct {
    pair: Ed25519.KeyPair,
    key: Key,

    pub fn init(pair: Ed25519.KeyPair) Error!Signer {
        return .{ .pair = pair, .key = try .init(pair) };
    }

    /// The key of `pair`, expanded again only if it is not the pair of the
    /// last call.
    pub fn of(s: *Signer, pair: *const Ed25519.KeyPair) Error!*const Key {
        const same = std.mem.eql(u8, &s.pair.secret_key.bytes, &pair.secret_key.bytes) and
            std.mem.eql(u8, &s.pair.public_key.bytes, &pair.public_key.bytes);
        if (!same) s.* = try .init(pair.*);
        return &s.key;
    }
};

fn run(comptime copy: type, key: *const Key, messages: []const []const u8, out: [][64]u8) bool {
    return copy.sign(&table, &key.secret, &key.prefix, &key.public, messages, out);
}

/// The encoding of [s]B for s < 2^253.
fn encodeMultiple(s: u256) [32]u8 {
    var out: [1][32]u8 = undefined;
    const found = cpu.features();
    if (found.ifma)
        kernel_ifma.basemul.encodeMultiples(&table, &.{s}, &out)
    else if (found.bmi2)
        kernel_bmi2.basemul.encodeMultiples(&table, &.{s}, &out)
    else
        basemul.encodeMultiples(&table, &.{s}, &out);
    return out[0];
}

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
    const secret = std.mem.readInt(u256, expanded[0..32], .little);
    const wide = kernel.scalar.limbs(secret) ++ [4]u64{ 0, 0, 0, 0 };
    const public = encodeMultiple(kernel.scalar.reduce(wide));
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

test {
    _ = @import("hash.zig"); // build.zig tests this file with LLVM, alone
}

/// Every copy of the kernel this CPU runs.
fn testCopies() [3]bool {
    const found = cpu.features();
    return .{ true, found.bmi2, found.ifma };
}
const copies = .{ kernel, kernel_bmi2, kernel_ifma };

test "base point multiples are std's, on every copy of the kernel" {
    const order: u256 = Curve.scalar.field_order;
    var scalars: [basemul.batch]u256 = undefined;
    var want: [basemul.batch][32]u8 = undefined;
    var got: [basemul.batch][32]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(2);
    for (0..48) |round| {
        for (&scalars, &want, round / 12 * basemul.batch..) |*s, *w, i| {
            s.* = switch (round % 12) {
                0 => i + 1,
                1 => order - 1 - i,
                // Every digit the same: 1..7, and -1..-16 below a leading 4.
                2 => if (i < 7) @as(u256, i + 1) * (((1 << 255) - 1) / 31) else (1 << 252) -
                    @as(u256, i % 16 + 1) * (((1 << 250) - 1) / 31),
                3 => @as(u256, 1) << @intCast(4 * i),
                else => prng.random().int(u256) % order,
            };
            var bytes: [32]u8 = undefined;
            std.mem.writeInt(u256, &bytes, s.*, .little);
            w.* = (try Curve.basePoint.mul(bytes)).toBytes();
        }
        inline for (copies, testCopies()) |copy, runs| if (runs) {
            // Any number shares the inversion, down to one or none.
            for ([_]usize{ 0, 1, 2, 7, 11, basemul.batch }) |n| {
                @memset(&got, @splat(0));
                copy.basemul.encodeMultiples(&table, scalars[0..n], got[0..n]);
                try testing.expectEqualSlices([32]u8, want[0..n], got[0..n]);
            }
        };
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

    // A signer follows the pair it is given, and refuses what std refuses.
    const pairs = [_]Ed25519.KeyPair{ pairFromSeed(@splat(3)), pairFromSeed(@splat(4)) };
    var signer = try Signer.init(pairs[0]);
    for ([_]usize{ 0, 0, 1, 0, 1, 1 }) |i| {
        const want = try pairs[i].sign("message", null);
        const got = try (try signer.of(&pairs[i])).sign("message");
        try testing.expectEqual(want.toBytes(), got.toBytes());
        try testing.expectError(error.KeyMismatch, signer.of(&mixed));
    }
}

test "the error set of signing is std's" {
    const std_set = @typeInfo(@TypeOf(Ed25519.KeyPair.sign)).@"fn".return_type.?;
    try testing.expect(@typeInfo(std_set).error_union.error_set == Error);
}

test "signatures are std's, byte for byte, on every copy of the kernel" {
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    var bytes: [kernel.batch + 1000]u8 = undefined;
    random.bytes(&bytes);
    var messages: [kernel.batch][]const u8 = undefined;
    var want: [kernel.batch][64]u8 = undefined;
    var got: [kernel.batch][64]u8 = undefined;
    // Batches of one length, as entries and slots are, then of mixed lengths.
    for (0..340) |round| {
        var seed: [32]u8 = undefined;
        random.bytes(&seed);
        const pair = try Ed25519.KeyPair.generateDeterministic(seed);
        const key = try Key.init(pair);
        const n = 1 + round % kernel.batch;
        for (messages[0..n], want[0..n], 0..) |*message, *w, i| {
            const len = if (round < 301) round else random.uintLessThan(usize, 1000);
            message.* = bytes[i..][0..len];
            w.* = (try pair.sign(message.*, null)).toBytes();
        }
        inline for (copies, testCopies()) |copy, runs| if (runs) {
            try testing.expect(run(copy, &key, messages[0..n], got[0..n]));
            try testing.expectEqualSlices([64]u8, want[0..n], got[0..n]);
        };
        try testing.expectEqual(want[0], (try key.sign(messages[0])).toBytes());
    }
}
