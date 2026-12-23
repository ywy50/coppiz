//! Edwards25519 arithmetic for signature verification, tuned for speed.
//!
//! Everything here is VARIABLE TIME: tables are indexed and branches taken by
//! the scalar. Verification only ever handles public data, so nothing leaks.
//! Never pass a secret (a signing key or a signing nonce) to this file.
//!
//! A field element is five 51-bit limbs. `mul` and `sq` accept limbs below
//! 2^54 and return *tight* limbs, below 2^51 + 2^13. `add` and `sub` do not
//! carry: of tight inputs they give at most 2^52.1 and 2^53.4, so one or two
//! of them may sit between multiplications. The kernels run without runtime
//! safety outside Debug because those bounds rule out overflow; Debug builds
//! (the test suite) keep the checks on and would trap a wrong bound.

const std = @import("std");
const builtin = @import("builtin");

const checked = builtin.mode == .debug;
const StdFe = std.crypto.ecc.Edwards25519.Fe;

pub const Fe = [5]u64;
pub const mask51: u64 = (1 << 51) - 1;
pub const zero: Fe = .{ 0, 0, 0, 0, 0 };
pub const one: Fe = .{ 1, 0, 0, 0, 0 };
pub const d2: Fe = StdFe.edwards25519d2.limbs;

pub inline fn add(a: Fe, b: Fe) Fe {
    @setRuntimeSafety(checked);
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2], a[3] + b[3], a[4] + b[4] };
}

/// a - b, as a + 4p - b so no limb goes negative. `b` stays below 2^52.9.
pub inline fn sub(a: Fe, b: Fe) Fe {
    @setRuntimeSafety(checked);
    const p0 = 4 * (mask51 - 18);
    const p1 = 4 * mask51;
    return .{
        a[0] + p0 - b[0],
        a[1] + p1 - b[1],
        a[2] + p1 - b[2],
        a[3] + p1 - b[3],
        a[4] + p1 - b[4],
    };
}

inline fn m(a: u64, b: u64) u128 {
    @setRuntimeSafety(checked);
    return @as(u128, a) * b;
}

/// r >> 51. The truncation, exact by the bound below, spares a 128-bit carry.
inline fn high(r: u128) u64 {
    if (checked) std.debug.assert(r >> 115 == 0);
    return @truncate(r >> 51);
}

/// Limbs of `r` stay below 2^115, so every carry fits 64 bits; `r[4]` has no
/// factor 19 and stays below 2^111, so 19 times its carry does too.
inline fn carryWide(r: [5]u128) Fe {
    @setRuntimeSafety(checked);
    const r1 = r[1] + high(r[0]);
    const r2 = r[2] + high(r1);
    const r3 = r[3] + high(r2);
    const r4 = r[4] + high(r3);
    const l0 = (@as(u64, @truncate(r[0])) & mask51) + 19 * high(r4);
    return .{
        l0 & mask51,
        (@as(u64, @truncate(r1)) & mask51) + (l0 >> 51),
        @as(u64, @truncate(r2)) & mask51,
        @as(u64, @truncate(r3)) & mask51,
        @as(u64, @truncate(r4)) & mask51,
    };
}

pub inline fn mul(a: Fe, b: Fe) Fe {
    @setRuntimeSafety(checked);
    const b1 = 19 * b[1];
    const b2 = 19 * b[2];
    const b3 = 19 * b[3];
    const b4 = 19 * b[4];
    return carryWide(.{
        m(a[0], b[0]) + m(a[1], b4) + m(a[2], b3) + m(a[3], b2) + m(a[4], b1),
        m(a[0], b[1]) + m(a[1], b[0]) + m(a[2], b4) + m(a[3], b3) + m(a[4], b2),
        m(a[0], b[2]) + m(a[1], b[1]) + m(a[2], b[0]) + m(a[3], b4) + m(a[4], b3),
        m(a[0], b[3]) + m(a[1], b[2]) + m(a[2], b[1]) + m(a[3], b[0]) + m(a[4], b4),
        m(a[0], b[4]) + m(a[1], b[3]) + m(a[2], b[2]) + m(a[3], b[1]) + m(a[4], b[0]),
    });
}

pub inline fn sq(a: Fe) Fe {
    @setRuntimeSafety(checked);
    const a0 = 2 * a[0];
    const a1 = 2 * a[1];
    const a3 = 19 * a[3];
    const a4 = 19 * a[4];
    return carryWide(.{
        m(a[0], a[0]) + m(a1, a4) + m(2 * a[2], a3),
        m(a[3], a3) + m(a0, a[1]) + m(2 * a[2], a4),
        m(a[1], a[1]) + m(a0, a[2]) + m(2 * a[3], a4),
        m(a[4], a4) + m(a0, a[3]) + m(a1, a[2]),
        m(a[2], a[2]) + m(a0, a[4]) + m(a1, a[3]),
    });
}

fn sqn(a: Fe, n: usize) Fe {
    var r = a;
    for (0..n) |_| r = sq(r);
    return r;
}

/// 1/a, or 0 for a = 0: a^(p-2) by the usual 254-squaring chain.
pub fn invert(a: Fe) Fe {
    const a2 = sq(a);
    const a9 = mul(sqn(a2, 2), a);
    const a11 = mul(a9, a2);
    const e5 = mul(sq(a11), a9); // a^(2^5 - 1), and so on below
    const e10 = mul(sqn(e5, 5), e5);
    const e20 = mul(sqn(e10, 10), e10);
    const e40 = mul(sqn(e20, 20), e20);
    const e50 = mul(sqn(e40, 10), e10);
    const e100 = mul(sqn(e50, 50), e50);
    const e200 = mul(sqn(e100, 100), e100);
    const e250 = mul(sqn(e200, 50), e50);
    return mul(sqn(e250, 5), a11);
}

/// The one encoding below p of a value whose limbs are below 2^54, as four
/// little-endian 64-bit words.
pub inline fn pack(a: Fe) [4]u64 {
    @setRuntimeSafety(checked);
    var l = a;
    // Two passes bring the value below 2^255 + 2^13, so below 2p.
    inline for (0..2) |_| {
        inline for (0..4) |i| {
            l[i + 1] += l[i] >> 51;
            l[i] &= mask51;
        }
        l[0] += 19 * (l[4] >> 51);
        l[4] &= mask51;
    }
    // q = 1 exactly when the value is at least p; then add 19, drop bit 255.
    var q = (l[0] + 19) >> 51;
    inline for (1..5) |i| q = (l[i] + q) >> 51;
    l[0] += 19 * q;
    inline for (0..4) |i| {
        l[i + 1] += l[i] >> 51;
        l[i] &= mask51;
    }
    l[4] &= mask51;
    return .{
        l[0] | l[1] << 51,
        l[1] >> 13 | l[2] << 38,
        l[2] >> 26 | l[3] << 25,
        l[3] >> 39 | l[4] << 12,
    };
}

pub inline fn unpack(w: [4]u64) Fe {
    return .{
        w[0] & mask51,
        (w[0] >> 51 | w[1] << 13) & mask51,
        (w[1] >> 38 | w[2] << 26) & mask51,
        (w[2] >> 25 | w[3] << 39) & mask51,
        (w[3] >> 12) & mask51,
    };
}

/// A point as (X:Y:Z:T), x = X/Z, y = Y/Z, xy = T/Z. Coordinates are tight.
pub const Point = struct {
    x: Fe,
    y: Fe,
    z: Fe,
    t: Fe,

    pub const identity: Point = .{ .x = zero, .y = one, .z = one, .t = zero };

    pub fn fromStd(p: std.crypto.ecc.Edwards25519) Point {
        const o = StdFe.one; // a multiplication by one tightens the limbs
        return .{
            .x = p.x.mul(o).limbs,
            .y = p.y.mul(o).limbs,
            .z = p.z.mul(o).limbs,
            .t = p.t.mul(o).limbs,
        };
    }

    pub fn dbl(p: *const Point) Point {
        return double(p.x, p.y, p.z).point();
    }

    pub fn cached(p: *const Point) Cached {
        return .{
            .yp = add(p.y, p.x),
            .ym = sub(p.y, p.x),
            .z2 = add(p.z, p.z),
            .t2d = mul(p.t, d2),
        };
    }

    /// p + q or p - q.
    pub inline fn addCached(p: *const Point, q: *const Cached, neg: bool) Completed {
        const a = mul(sub(p.y, p.x), if (neg) q.yp else q.ym);
        const b = mul(add(p.y, p.x), if (neg) q.ym else q.yp);
        return finish(a, b, mul(p.t, q.t2d), mul(p.z, q.z2), neg);
    }

    pub inline fn addNiels(p: *const Point, q: *const Niels, neg: bool) Completed {
        const a = mul(sub(p.y, p.x), unpack(if (neg) q.yp else q.ym));
        const b = mul(add(p.y, p.x), unpack(if (neg) q.ym else q.yp));
        return finish(a, b, mul(p.t, unpack(q.t2d)), add(p.z, p.z), neg);
    }

    inline fn finish(a: Fe, b: Fe, c: Fe, d: Fe, neg: bool) Completed {
        const s = add(d, c);
        const f = sub(d, c);
        return .{ .e = sub(b, a), .h = add(b, a), .g = if (neg) f else s, .f = if (neg) s else f };
    }
};

/// A multiple of a point, ready to be added to a `Point`.
pub const Cached = struct { yp: Fe, ym: Fe, z2: Fe, t2d: Fe };

/// An affine point ready to be added: y+x, y-x and 2dxy, each packed.
pub const Niels = extern struct {
    yp: [4]u64,
    ym: [4]u64,
    t2d: [4]u64,

    pub const identity: Niels = .{ .yp = .{ 1, 0, 0, 0 }, .ym = .{ 1, 0, 0, 0 }, .t2d = @splat(0) };
};

/// The factors a sum or doubling ends with: X = ef, Y = gh, Z = fg, T = eh.
/// A doubling does not read T, so one that follows can skip that product.
pub const Completed = struct {
    e: Fe,
    f: Fe,
    g: Fe,
    h: Fe,

    pub inline fn point(c: *const Completed) Point {
        return .{ .x = mul(c.e, c.f), .y = mul(c.g, c.h), .z = mul(c.f, c.g), .t = mul(c.e, c.h) };
    }

    pub inline fn dbl(c: *const Completed) Completed {
        return double(mul(c.e, c.f), mul(c.g, c.h), mul(c.f, c.g));
    }
};

inline fn double(x: Fe, y: Fe, z: Fe) Completed {
    const xx = sq(x);
    const yy = sq(y);
    const zz = sq(z);
    const h = add(yy, xx);
    return .{
        .e = sub(sq(add(x, y)), h),
        .f = sub(add(add(zz, zz), xx), yy),
        .g = sub(yy, xx),
        .h = h,
    };
}

/// Brings points to affine form with one inversion for the whole slice.
/// `scratch` is at least as long as `points`; no Z is zero on this curve.
pub fn normalize(points: []const Point, scratch: []Fe, out: []Niels) void {
    var acc = one;
    for (points, scratch[0..points.len]) |*p, *s| {
        s.* = acc;
        acc = mul(acc, p.z);
    }
    acc = invert(acc);
    var i = points.len;
    while (i > 0) {
        i -= 1;
        const p = &points[i];
        const zi = mul(acc, scratch[i]);
        acc = mul(acc, p.z);
        const x = mul(p.x, zi);
        const y = mul(p.y, zi);
        out[i] = .{
            .yp = pack(add(y, x)),
            .ym = pack(sub(y, x)),
            .t2d = pack(mul(mul(x, y), d2)),
        };
    }
}

/// Whether (x, y) is on the curve, -x^2 + y^2 = 1 + d x^2 y^2. A sum of curve
/// points always is: this only guards against a fault in the code above.
pub fn onCurve(x: Fe, y: Fe) bool {
    const xx = sq(x);
    const yy = sq(y);
    const right = add(one, mul(mul(xx, yy), curve_d));
    return @as(u256, @bitCast(pack(sub(sub(yy, xx), right)))) == 0;
}

pub const curve_d: Fe = StdFe.edwards25519d.limbs;

/// P, 3P, 5P, ... (2n-1)P.
pub fn oddMultiples(p: Point, comptime n: usize) [n]Point {
    const p2 = p.dbl().cached();
    var r: [n]Point = undefined;
    r[0] = p;
    for (1..n) |i| r[i] = r[i - 1].addCached(&p2, false).point();
    return r;
}

/// Every multiple 0..128 of 2^(8i)P for i = 0..31. A 256-bit scalar in signed
/// base-256 digits then costs 32 additions and no doubling. 387 KiB.
pub const Wide = [32][129]Niels;

pub fn buildWide(p: *const Point, out: *Wide) void {
    const bases = rowBases(p);
    for (out, &bases) |*row, *base| buildRow(base, row);
}

/// The point row i of a `Wide` table counts in steps of: 2^(8i) P.
pub fn rowBases(p: *const Point) [32]Point {
    var bases: [32]Point = undefined;
    bases[0] = p.*;
    for (bases[1..], bases[0..31]) |*base, *previous| {
        base.* = previous.*;
        for (0..8) |_| base.* = base.dbl();
    }
    return bases;
}

/// One row of a `Wide` table: the multiples 0 to 128 of its base.
pub fn buildRow(base: *const Point, row: *[129]Niels) void {
    var multiples: [129]Point = undefined;
    var scratch: [129]Fe = undefined;
    const q = base.cached();
    multiples[0] = .identity;
    multiples[1] = base.*;
    for (2..129) |i| multiples[i] = multiples[i - 1].addCached(&q, false).point();
    normalize(&multiples, &scratch, row);
}

/// The digits of `s` in base 256, each biased by +128 from the range
/// -128..127. Requires s < 2^255, so the last carry has room.
pub inline fn digits(s: [32]u8) [32]u8 {
    // s + 0x8080...80 in four words: LLVM's 256-bit code shuffled bytes.
    var out: [32]u8 = undefined;
    var carry: u1 = 0;
    for (0..4) |i| {
        const word = std.mem.readInt(u64, s[8 * i ..][0..8], .little);
        const sum = @addWithOverflow(word, 0x8080808080808080);
        const total = @addWithOverflow(sum[0], carry);
        std.mem.writeInt(u64, out[8 * i ..][0..8], total[0], .little);
        carry = sum[1] | total[1];
    }
    return out;
}

/// p + [digits]P over the table of P.
pub fn addWide(p: *Point, table: *const Wide, scalar: *const [32]u8) void {
    for (table, scalar) |*row, biased| {
        const digit = @as(i32, biased) - 128;
        p.* = p.addNiels(&row[@abs(digit)], digit < 0).point();
    }
}

/// Signed sliding-window digits: every nonzero one is odd, below 2^(w-1) in
/// magnitude, and followed by at least w-1 zeros. Requires s < 2^255.
fn slidingDigits(s: [32]u8, comptime w: u6) [256]i8 {
    var r: [256]i8 = @splat(0);
    var words: [5]u64 = @splat(0);
    for (words[0..4], 0..) |*x, i| x.* = std.mem.readInt(u64, s[8 * i ..][0..8], .little);
    var carry: u64 = 0;
    var pos: usize = 0;
    while (pos < 256) {
        const shift: u6 = @intCast(pos % 64);
        const i = pos / 64;
        const bits = words[i] >> shift |
            if (shift == 0) 0 else words[i + 1] << @intCast(64 - @as(u7, shift));
        const window = carry + (bits & ((1 << w) - 1));
        if (window & 1 == 0) {
            pos += 1;
            continue;
        }
        const sign = window >> (w - 1) & 1;
        r[pos] = @intCast(@as(i64, @intCast(window)) - @as(i64, @intCast(sign << w)));
        carry = sign;
        pos += w;
    }
    return r;
}

const base_odd: [64]Niels = blk: {
    @setEvalBranchQuota(1_000_000);
    const points = oddMultiples(.fromStd(.basePoint), 64);
    var scratch: [64]Fe = undefined;
    var out: [64]Niels = undefined;
    normalize(&points, &scratch, &out);
    break :blk out;
};

pub const Odd = [8]Cached;

/// The multiples 0 to 8 of a point, for signed four-bit digits.
pub const Small = [9]Niels;

pub fn buildSmall(p: Point) Small {
    var multiples: [9]Point = undefined;
    multiples[0] = .identity;
    multiples[1] = p;
    const q = p.cached();
    for (2..9) |i| multiples[i] = multiples[i - 1].addCached(&q, false).point();
    var scratch: [9]Fe = undefined;
    var out: Small = undefined;
    normalize(&multiples, &scratch, &out);
    return out;
}

pub const base_small: Small = blk: {
    @setEvalBranchQuota(1_000_000);
    break :blk buildSmall(.fromStd(.basePoint));
};

/// The digits of `s` in base 16, each in -8..8. Requires s < 2^255.
pub fn radix16(s: [32]u8) [64]i8 {
    var e: [64]i8 = undefined;
    for (s, 0..) |byte, i| {
        e[2 * i] = @intCast(byte & 15);
        e[2 * i + 1] = @intCast(byte >> 4);
    }
    var carry: i8 = 0;
    for (e[0..63]) |*x| {
        x.* += carry;
        carry = (x.* + 8) >> 4;
        x.* -= carry * 16;
    }
    e[63] += carry;
    return e;
}

pub fn buildOdd(p: Point) Odd {
    var r: Odd = undefined;
    for (&oddMultiples(p, 8), &r) |*q, *c| c.* = q.cached();
    return r;
}

/// [s]B + [k]P from the odd multiples of P: no large table, for keys that
/// verify only a few signatures.
pub fn doubleScalar(s: [32]u8, k: [32]u8, odd: *const Odd) Point {
    const ds = slidingDigits(s, 8);
    const dk = slidingDigits(k, 5);
    var i: usize = 256;
    while (i > 0 and ds[i - 1] == 0 and dk[i - 1] == 0) i -= 1;
    if (i == 0) return .identity;
    var c: Completed = .{ .e = zero, .f = one, .g = one, .h = one }; // the identity
    while (i > 0) {
        i -= 1;
        c = c.dbl();
        if (dk[i] != 0) c = c.point().addCached(&odd[@abs(dk[i]) / 2], dk[i] < 0);
        if (ds[i] != 0) c = c.point().addNiels(&base_odd[@abs(ds[i]) / 2], ds[i] < 0);
    }
    return c.point();
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const Curve = std.crypto.ecc.Edwards25519;

fn testFe(random: std.Random) Fe {
    // Mostly random limbs, often at the ends of the range `mul` accepts.
    var r: Fe = undefined;
    for (&r) |*l| l.* = switch (random.int(u2)) {
        0 => 0,
        1 => (1 << 54) - 1,
        else => random.int(u54),
    };
    return r;
}

fn encode(p: *const Point) [32]u8 {
    const zi = invert(p.z);
    var w = pack(mul(p.y, zi));
    w[3] |= pack(mul(p.x, zi))[0] << 63;
    return @bitCast(w);
}

test "field kernels agree with std over the whole accepted range" {
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    for (0..2000) |_| {
        const a = testFe(random);
        const b = testFe(random);
        // std's own bound is tighter, so bring its inputs down first.
        const sa = StdFe.fromBytes(@bitCast(pack(a)));
        const sb = StdFe.fromBytes(@bitCast(pack(b)));
        try testing.expectEqual(sa.mul(sb).toBytes(), @as([32]u8, @bitCast(pack(mul(a, b)))));
        try testing.expectEqual(sa.sq().toBytes(), @as([32]u8, @bitCast(pack(sq(a)))));
        for (mul(a, b), sq(a)) |x, y| try testing.expect(@max(x, y) < (1 << 51) + (1 << 13));
        const ta = mul(a, one);
        const tb = mul(b, one);
        try testing.expectEqual(sa.add(sb).toBytes(), @as([32]u8, @bitCast(pack(add(ta, tb)))));
        try testing.expectEqual(sa.sub(sb).toBytes(), @as([32]u8, @bitCast(pack(sub(ta, tb)))));
        const round_trip = pack(unpack(pack(sub(ta, tb))));
        try testing.expectEqual(sa.sub(sb).toBytes(), @as([32]u8, @bitCast(round_trip)));
    }
    const inverse = pack(invert(StdFe.sqrtm1.limbs));
    try testing.expectEqual(StdFe.sqrtm1.invert().toBytes(), @as([32]u8, @bitCast(inverse)));
}

test "base 16 digits sum to the scalar and stay within -8..8" {
    var prng = std.Random.DefaultPrng.init(11);
    for (0..200) |i| {
        var s: [32]u8 = undefined;
        prng.random().bytes(&s);
        s[31] &= 0x7f;
        if (i < 3) s = @splat(@as([3]u8, .{ 0, 0xff, 0x88 })[i]);
        if (i < 3) s[31] &= 0x7f;
        const e = radix16(s);
        var v: i512 = 0;
        var i_: usize = 64;
        while (i_ > 0) {
            i_ -= 1;
            try testing.expect(e[i_] >= -8 and e[i_] <= 8);
            v = v * 16 + e[i_];
        }
        try testing.expectEqual(@as(i512, std.mem.readInt(u256, &s, .little)), v);
    }
}

test "pack is canonical next to the modulus" {
    const p: u256 = (1 << 255) - 19;
    for ([_]u256{ 0, 1, 18, 19, p - 1, p, p + 1, p + 18 }) |v| {
        const limbs = unpack(@bitCast(v));
        try testing.expectEqual(v % p, @as(u256, @bitCast(pack(limbs))));
    }
    // The same values with a limb left unreduced.
    const p_limbs: Fe = .{ mask51 - 18, mask51, mask51, mask51, mask51 };
    try testing.expectEqual(0, @as(u256, @bitCast(pack(p_limbs))));
    try testing.expectEqual(0, @as(u256, @bitCast(pack(sub(zero, zero)))));
}

test "both double-scalar routes agree with std" {
    const wide = try testing.allocator.create([2]Wide);
    defer testing.allocator.destroy(wide);
    var prng = std.Random.DefaultPrng.init(2);
    const random = prng.random();
    const a = try Curve.basePoint.mul(@as([32]u8, @splat(3)));
    buildWide(&.fromStd(.basePoint), &wide[0]);
    buildWide(&.fromStd(a), &wide[1]);
    const odd = buildOdd(.fromStd(a));
    const l = Curve.scalar.field_order;
    for (0..64) |i| {
        var s: [2]u256 = .{ random.int(u256) % l, random.int(u256) % l };
        const runs: u256 = @bitCast(@as([32]u8, @splat(0x7f)));
        const edge = [_]u256{ 0, 1, 127, 128, 129, 255, l - 1, l / 2, runs >> 4, runs >> 5 };
        if (i < edge.len) s[0] = edge[i] else if (i < 2 * edge.len) s[1] = edge[i - edge.len];
        const sb: [32]u8 = @bitCast(s[0]);
        const ka: [32]u8 = @bitCast(s[1]);
        const want = (try Curve.basePoint.mulDoubleBasePublic(sb, a, ka)).toBytes();
        try testing.expectEqual(want, encode(&doubleScalar(sb, ka, &odd)));
        var p: Point = .identity;
        addWide(&p, &wide[0], &digits(sb));
        addWide(&p, &wide[1], &digits(ka));
        try testing.expectEqual(want, encode(&p));
    }
}
