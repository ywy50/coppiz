//! Inversion modulo p = 2^255 - 19 in constant time, by Bernstein and Yang's
//! division steps ("Fast constant-time gcd computation and modular
//! inversion", 2019) with the half-delta variant and the bound that go with
//! it: 590 steps bring any 256-bit g to zero, and f to 1 or -1.
//!
//! A step only looks at the low bits of f and g, so 59 of them run on single
//! words and yield a 2x2 matrix, which then goes over the full numbers. That
//! takes about half the instructions of the 254 squarings of a^(p-2).
//!
//! Which steps swap depends on the input, a secret here. Every choice is a
//! mask, and `scalar.barrier` keeps the compiler from seeing that and turning
//! one back into a branch.

const std = @import("std");
const builtin = @import("builtin");
const scalar = @import("scalar.zig");
const barrier = scalar.barrier;

const checked = builtin.mode == .debug;

/// Five limbs of 62 bits, the top one signed.
const Wide = [5]i64;
const mask62 = (1 << 62) - 1;

/// 2^n times the matrix of n steps: (f, g) becomes ((u, v), (q, r)) (f, g) / 2^n.
const Matrix = struct { u: i64, v: i64, q: i64, r: i64 };

/// `n` <= 20 steps from the low bits of f and g. `zeta` is -(delta + 1/2).
///
/// f and its row (u, v) of the matrix travel in one word as
/// f + 2^41 u + 2^62 v, and likewise g: a step does the same to all three.
/// Halving g halves q and r, multiples of 2^-i after i steps, so n of them
/// leave whole multiples of 2^(41-n) and 2^(62-n). The rows start as -1 rather
/// than 1: a row's entry reaches 1 in size only while f is still its first
/// value, which is not negative, and then the parts still round apart.
inline fn steps(comptime n: comptime_int, zeta: *i64, f_low: u64, g_low: u64) Matrix {
    @setRuntimeSafety(checked);
    var z = zeta.*;
    var f = @as(i64, @intCast(f_low & (1 << 20) - 1)) - (1 << 41);
    var g = @as(i64, @intCast(g_low & (1 << 20) - 1)) - (1 << 62);
    inline for (0..n) |_| {
        const odd = barrier(-(g & 1));
        const positive = barrier(z >> 63); // delta > 0
        g += ((f ^ positive) - positive) & odd;
        const swap = odd & positive;
        f += g & swap; // g - f + f
        z = (z ^ swap) - 1;
        g >>= 1;
    }
    zeta.* = z;
    const top = split(n, f);
    const bottom = split(n, g);
    return .{ .u = top[0], .v = top[1], .q = bottom[0], .r = bottom[1] };
}

inline fn split(comptime n: comptime_int, word: i64) [2]i64 {
    @setRuntimeSafety(checked);
    const b = (word + (1 << (61 - n))) >> (62 - n);
    const a = (word - (b << (62 - n)) + (1 << (40 - n))) >> (41 - n);
    return .{ -a, -b };
}

inline fn after(b: Matrix, a: Matrix) Matrix {
    @setRuntimeSafety(checked);
    return .{
        .u = b.u * a.u + b.v * a.q,
        .v = b.u * a.v + b.v * a.r,
        .q = b.q * a.u + b.r * a.q,
        .r = b.q * a.v + b.r * a.r,
    };
}

/// 59 steps, as 2^62 times their matrix, so that dividing by 2^62 is a shift
/// by a whole limb.
inline fn steps59(zeta: *i64, f: *const Wide, g: *const Wide) Matrix {
    @setRuntimeSafety(checked);
    var f0: u64 = @bitCast(f[0] | f[1] << 62);
    var g0: u64 = @bitCast(g[0] | g[1] << 62);
    var all: Matrix = undefined;
    inline for (.{ 20, 20, 19 }, 0..) |n, i| {
        const m = steps(n, zeta, f0, g0);
        all = if (i == 0) m else after(m, all);
        // 64 good bits, then 44, then 24: enough for the next steps.
        const f1 = @as(u64, @bitCast(m.u)) *% f0 +% @as(u64, @bitCast(m.v)) *% g0;
        const g1 = @as(u64, @bitCast(m.q)) *% f0 +% @as(u64, @bitCast(m.r)) *% g0;
        f0 = f1 >> n;
        g0 = g1 >> n;
    }
    return .{ .u = all.u * 8, .v = all.v * 8, .q = all.q * 8, .r = all.r * 8 };
}

inline fn times(a: i64, b: i64) i128 {
    @setRuntimeSafety(checked);
    return @as(i128, a) * b;
}

/// (u a + v b) / 2^62, which divides exactly.
inline fn combine(u: i64, v: i64, a: *const Wide, b: *const Wide) Wide {
    @setRuntimeSafety(checked);
    var r: Wide = undefined;
    var carry = (times(u, a[0]) + times(v, b[0])) >> 62;
    inline for (0..4) |i| {
        carry += times(u, a[i + 1]) + times(v, b[i + 1]);
        r[i] = @as(i64, @truncate(carry)) & mask62;
        carry >>= 62;
    }
    r[4] = @truncate(carry);
    return r;
}

/// (u a + v b + m p) / 2^62 with the m that makes it exact. For a and b in
/// (-2p, p) and |u| + |v| <= 2^62 the result is in (-2p, p) too.
inline fn combineModP(u: i64, v: i64, a: *const Wide, b: *const Wide) Wide {
    @setRuntimeSafety(checked);
    // p is 128 * 2^248 - 19 in limbs. Adding p to a negative input first keeps
    // the range; the rest of m clears the low limb.
    const p_inverse = comptime inverse: {
        var x: u64 = 1; // of -19 modulo 2^62, by Newton's iteration
        for (0..6) |_| x *%= 2 -% x *% (0 -% @as(u64, 19));
        break :inverse x;
    };
    var m = (u & (a[4] >> 63)) + (v & (b[4] >> 63));
    var carry = times(u, a[0]) + times(v, b[0]);
    const sum: u64 = @truncate(@as(u128, @bitCast(carry)));
    const low = p_inverse *% sum +% @as(u64, @bitCast(m));
    m -= @intCast(low & mask62);
    carry = (carry - times(19, m)) >> 62;
    var r: Wide = undefined;
    inline for (0..4) |i| {
        carry += times(u, a[i + 1]) + times(v, b[i + 1]);
        if (i == 3) carry += times(128, m);
        r[i] = @as(i64, @truncate(carry)) & mask62;
        carry >>= 62;
    }
    r[4] = @truncate(carry);
    return r;
}

/// 1/x modulo p, or 0 for 0, in little-endian words. Both are below p.
pub fn invert(x: [4]u64) [4]u64 {
    @setRuntimeSafety(checked);
    var f: Wide = .{ mask62 - 18, mask62, mask62, mask62, 127 };
    var g: Wide = .{
        @intCast(x[0] & mask62),
        @intCast((x[0] >> 62 | x[1] << 2) & mask62),
        @intCast((x[1] >> 60 | x[2] << 4) & mask62),
        @intCast((x[2] >> 58 | x[3] << 6) & mask62),
        @intCast(x[3] >> 56),
    };
    // d x = f and e x = g modulo p throughout.
    var d: Wide = @splat(0);
    var e: Wide = .{ 1, 0, 0, 0, 0 };
    var zeta: i64 = -1;
    for (0..10) |_| {
        const m = steps59(&zeta, &f, &g);
        const d1 = combineModP(m.u, m.v, &d, &e);
        e = combineModP(m.q, m.r, &d, &e);
        d = d1;
        const f1 = combine(m.u, m.v, &f, &g);
        g = combine(m.q, m.r, &f, &g);
        f = f1;
    }
    // f is 1 or -1 (or p for x = 0, with d = 0), so 1/x is d or -d.
    return normalize(&d, f[4] >> 63);
}

/// `d` in (-2p, p), negated if `sign` is -1, brought to 0..p-1.
inline fn normalize(d: *const Wide, sign: i64) [4]u64 {
    @setRuntimeSafety(checked);
    const p = Wide{ -19, 0, 0, 0, 128 };
    var r = d.*;
    // Into (-p, p), then the sign, then into [0, p).
    const first = barrier(r[4] >> 63);
    const flip = barrier(sign);
    inline for (&r, p) |*limb, p_limb| limb.* = ((limb.* + (p_limb & first)) ^ flip) - flip;
    ripple(&r);
    const second = barrier(r[4] >> 63);
    inline for (&r, p) |*limb, p_limb| limb.* += p_limb & second;
    ripple(&r);
    var w: [5]u64 = undefined;
    inline for (&w, r) |*word, limb| word.* = @intCast(limb);
    return .{
        w[0] | w[1] << 62,
        w[1] >> 2 | w[2] << 60,
        w[2] >> 4 | w[3] << 58,
        w[3] >> 6 | w[4] << 56,
    };
}

inline fn ripple(r: *Wide) void {
    @setRuntimeSafety(checked);
    inline for (0..4) |i| {
        r[i + 1] += r[i] >> 62;
        r[i] &= mask62;
    }
}

test "inverses are std's" {
    const Fe = std.crypto.ecc.Edwards25519.Fe;
    const p: u256 = (1 << 255) - 19;
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    for (0..40_000) |i| {
        const x: u256 = switch (i % 8) {
            0 => i / 8,
            1 => p - 1 - i / 8,
            2 => @as(u256, 1) << @intCast(i / 8 % 255),
            3 => ((@as(u256, 1) << @intCast(i / 8 % 255)) -% 1) << @intCast(i / 2048 % 9),
            4 => (random.int(u256) << @intCast(random.uintLessThan(u16, 255))) >> 1,
            else => random.int(u255),
        } % p;
        var bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &bytes, x, .little);
        const want = std.mem.readInt(u256, &Fe.fromBytes(bytes).invert().toBytes(), .little);
        const got = invert(scalar.limbs(x));
        var number: u256 = 0;
        for (got, 0..) |word, j| number |= @as(u256, word) << @intCast(64 * j);
        try std.testing.expectEqual(want, number);
    }
}
