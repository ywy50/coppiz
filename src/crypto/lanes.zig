//! `basemul.zig`'s multiplication on AVX-512 IFMA (x86-64: Zen 4, Ice Lake
//! and newer), in constant time.
//!
//! A vector holds one limb for eight lanes. A single scalar puts the four
//! coordinates of its even sum in lanes 0..3 and those of its odd sum in
//! lanes 4..7. Several scalars get a lane each, eight at a time.

const std = @import("std");
const builtin = @import("builtin");
const basemul = @import("basemul.zig");
const Fe = basemul.Fe;
const Point = basemul.Point;
const Row = basemul.Row;
const Table = basemul.Table;
const mask51 = basemul.mask51;
const rows = basemul.rows;

/// Whether this copy of the file is for a CPU with the instructions. The
/// self-hosted backend cannot assemble them.
pub const compiled = builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm and
    builtin.cpu.hasAll(.x86, &.{ .avx512f, .avx512dq, .avx512ifma });

/// points[i] = [scalars[i]]B.
pub fn multiplyAll(table: *align(64) const Table, scalars: []const u256, points: []Point) void {
    if (!compiled) unreachable; // and nothing below is analyzed
    var i: usize = 0;
    // Eight lanes cost about as much as three lone scalars.
    while (scalars.len - i > 3) {
        const n = @min(8, scalars.len - i);
        multiplyEight(table, scalars[i..][0..n], points[i..][0..n]);
        i += n;
    }
    for (scalars[i..], points[i..]) |s, *p| p.* = multiplyOne(table, s);
}

// ---------------------------------------------------------------------------
// Field
// ---------------------------------------------------------------------------

const V = @Vector(8, u64);
/// Limb i of every lane in element i. A factor has limbs below 2^52, all the
/// multiplier reads. A *raw* product has limbs below 267 * 2^52 < 2^60.1.
const Wide = [5]V;
const Lanes = @Vector(8, bool);

inline fn splat(x: u64) V {
    return @splat(x);
}

inline fn maddLow(acc: V, x: V, y: V) V {
    return asm ("vpmadd52luq %[y], %[x], %[out]"
        : [out] "=v" (-> V),
        : [_] "0" (acc),
          [x] "v" (x),
          [y] "v" (y),
    );
}

inline fn maddHigh(acc: V, x: V, y: V) V {
    return asm ("vpmadd52huq %[y], %[x], %[out]"
        : [out] "=v" (-> V),
        : [_] "0" (acc),
          [x] "v" (x),
          [y] "v" (y),
    );
}

/// a * b before any carry. A 104-bit product splits at bit 52, one above the
/// limb size, so high halves count double in the next column.
inline fn mulRaw(a: Wide, b: Wide) Wide {
    @setEvalBranchQuota(100_000);
    var column: [10]V = @splat(splat(0));
    inline for (a, 0..) |x, i| inline for (b, 0..) |y, j| {
        column[i + j + 1] = maddHigh(column[i + j + 1], x, y);
    };
    inline for (column[1..]) |*c| c.* +%= c.*;
    inline for (a, 0..) |x, i| inline for (b, 0..) |y, j| {
        column[i + j] = maddLow(column[i + j], x, y);
    };
    var r: Wide = undefined;
    // 19 = 16 + 2 + 1. The 64-bit vector multiply is slow on Intel.
    inline for (&r, column[0..5], column[5..]) |*out, low, high|
        out.* = low +% high +% (high +% high) +% (high << @splat(4));
    return r;
}

/// One carry out of every limb at once: limbs below 2^63 become limbs below
/// 2^51 + 19 * 2^12, a factor again.
inline fn carryWide(a: Wide) Wide {
    var r: Wide = undefined;
    inline for (&r, a) |*limb, x| limb.* = x & splat(mask51);
    inline for (1..5) |i| r[i] +%= a[i - 1] >> @splat(51);
    r[0] = maddLow(r[0], a[4] >> @splat(51), splat(19));
    return r;
}

// ---------------------------------------------------------------------------
// Table
// ---------------------------------------------------------------------------

/// Entry index[j] of `entries` in lane j. Both halves are read in full and the
/// choice is made between registers.
inline fn lookup(entries: *align(64) const [16]u64, index: V) V {
    const low: V = entries[0..8].*;
    const high: V = entries[8..16].*;
    return asm ("vpermt2q %[high], %[index], %[out]"
        : [out] "=v" (-> V),
        : [_] "0" (low),
          [index] "v" (index),
          [high] "v" (high),
    );
}

inline fn aligned(row: *const Row, comptime word: usize) *align(64) const [16]u64 {
    return @alignCast(&row[word]);
}

/// Digits `basemul.digits` gave, one per lane.
const Digits = struct {
    index: V,
    negative: Lanes,

    inline fn of(b: V) Digits {
        const negative = b < splat(16);
        return .{ .negative = negative, .index = @select(u64, negative, b ^ splat(15), b) };
    }
};

/// Words to limbs, with the lanes that `keep` clears set to zero.
inline fn unpackWide(w: [4]V, keep: V) Wide {
    return .{
        w[0] & keep,
        (w[0] >> @splat(51) | w[1] << @splat(13)) & keep,
        (w[1] >> @splat(38) | w[2] << @splat(26)) & keep,
        (w[2] >> @splat(25) | w[3] << @splat(39)) & keep,
        (w[3] >> @splat(12)) & keep,
    };
}

inline fn negateWide(a: Wide, where: Lanes) Wide {
    var r: Wide = undefined;
    inline for (&r, a, 0..) |*out, x, i| {
        const twice_p = splat(2 * (if (i == 0) mask51 - 18 else mask51));
        out.* = @select(u64, where, twice_p -% x, x);
    }
    return r;
}

// ---------------------------------------------------------------------------
// One scalar: four coordinates of two sums
// ---------------------------------------------------------------------------

inline fn shuffle(v: V, comptime order: [4]i32) V {
    const both = order ++ [4]i32{ order[0] + 4, order[1] + 4, order[2] + 4, order[3] + 4 };
    return @shuffle(u64, v, undefined, both);
}

/// a + b, a - b or a per lane, as `signs` says. A difference adds 1024p, more
/// than any raw `b`; two of them on top of 2^62 stay below 2^63.
inline fn addSub(a: Wide, b: Wide, comptime signs: [4]i32) Wide {
    const s = comptime signs ++ signs;
    var r: Wide = undefined;
    inline for (&r, a, b, 0..) |*out, x, y, i| {
        const negated = splat(1024 * (if (i == 0) mask51 - 18 else mask51)) -% y;
        const either = @shuffle(u64, y, negated, pick(s));
        out.* = x +% only(either, .{ s[0] != 0, s[1] != 0, s[2] != 0, s[3] != 0 });
    }
    return r;
}

/// `v` with the unnamed lanes cleared.
inline fn only(v: V, comptime wanted: [4]bool) V {
    return @select(u64, @as(@Vector(8, bool), wanted ++ wanted), v, splat(0));
}

/// Lane j is lane j of the first operand, or of the second for a minus sign.
fn pick(signs: [8]i32) [8]i32 {
    var r: [8]i32 = undefined;
    for (&r, signs, 0..) |*out, sign, j| out.* = if (sign < 0) ~@as(i32, j) else j;
    return r;
}

inline fn permuteWide(a: Wide, comptime order: [4]i32) Wide {
    var r: Wide = undefined;
    inline for (&r, a) |*out, x| out.* = shuffle(x, order);
    return r;
}

/// (X, Y, Z, T) raw to tight (Y-X, Y+X, Z, T).
inline fn crossed(p: Wide) Wide {
    return carryWide(addSub(
        permuteWide(p, .{ 1, 1, 2, 3 }),
        permuteWide(p, .{ 0, 0, 2, 3 }),
        .{ -1, 1, 0, 0 },
    ));
}

/// The sum whose products (Y-X, Y+X, Z, T) * (y-x, y+x, 2, 2dxy) are given.
inline fn addProducts(abdc: Wide) Wide {
    // (E, H, F, G) = (B-A, B+A, D-C, D+C)
    return finishLanes(carryWide(addSub(
        permuteWide(abdc, .{ 1, 1, 2, 2 }),
        permuteWide(abdc, .{ 0, 0, 3, 3 }),
        .{ -1, 1, -1, 1 },
    )));
}

/// (E, H, F, G) to (EF, GH, FG, EH).
inline fn finishLanes(ehfg: Wide) Wide {
    return mulRaw(permuteWide(ehfg, .{ 0, 3, 2, 0 }), permuteWide(ehfg, .{ 2, 1, 3, 1 }));
}

/// Twice (X, Y, Z, anything), raw.
inline fn doubleLanes(p: Wide) Wide {
    // (X, Y, Z, X+Y) squared = (XX, YY, ZZ, S)
    const tight = carryWide(addSub(
        permuteWide(p, .{ 0, 1, 2, 0 }),
        permuteWide(p, .{ 0, 1, 2, 1 }),
        .{ 0, 0, 0, 1 },
    ));
    const squares = mulRaw(tight, tight);
    // E = S-XX-YY, H = XX+YY, F = 2ZZ+XX-YY, G = YY-XX
    var ehfg: Wide = undefined;
    inline for (&ehfg, squares) |*out, x| out.* =
        only(shuffle(x, .{ 3, 3, 2, 2 }), .{ true, false, true, false }) +%
        only(x, .{ false, false, true, false });
    ehfg = addSub(ehfg, permuteWide(squares, .{ 0, 0, 0, 0 }), .{ -1, 1, 1, -1 });
    ehfg = addSub(ehfg, permuteWide(squares, .{ 1, 1, 1, 1 }), .{ -1, 1, -1, 1 });
    return finishLanes(carryWide(ehfg));
}

/// The entries for two digits as limbs of (y-x, y+x, 2, 2dxy), the even one's
/// in lanes 0..3.
inline fn selectTwo(row: *const Row, even: u8, odd: u8) Wide {
    const first: Lanes = .{ true, true, true, true, false, false, false, false };
    const digit: Digits = .of(@select(u64, first, splat(even), splat(odd)));
    // Lane 0 takes y-x and lane 1 y+x, or the other way round.
    const plus = digit.negative != Lanes{ false, true, false, false, false, true, false, false };
    const last: Lanes = .{ false, false, false, true, false, false, false, true };
    var w: [4]V = undefined;
    inline for (&w, 0..) |*word, i| {
        const difference = lookup(aligned(row, i), digit.index);
        const sum = lookup(aligned(row, 4 + i), digit.index);
        const t2d = lookup(aligned(row, 8 + i), digit.index);
        word.* = @select(u64, last, t2d, @select(u64, plus, sum, difference));
    }
    const m = mask51;
    var q = unpackWide(w, .{ m, m, 0, m, m, m, 0, m });
    q[0] |= V{ 0, 0, 2, 0, 0, 0, 2, 0 };
    const none: Lanes = @splat(false);
    return negateWide(q, @select(bool, last, digit.negative, none));
}

fn multiplyOne(table: *align(64) const Table, s: u256) Point {
    const digit = basemul.digits(s);
    // The sum of the identity and an entry has these products.
    const first = selectTwo(&table[0], digit[0], digit[1]);
    var p = addProducts(onlyWide(first, .{ true, true, true, false }));
    for (table[1..], 1..) |*row, i|
        p = addProducts(mulRaw(crossed(p), selectTwo(row, digit[2 * i], digit[2 * i + 1])));
    // even + 32 * odd, with the odd sum as (Y-X, Y+X, 2Z, 2dT).
    var odd = p;
    for (0..basemul.window) |_| odd = doubleLanes(odd);
    var factor: Wide = undefined;
    inline for (&factor, d2, 0..) |*limb, d, i| {
        const unit: u64 = @intFromBool(i == 0);
        limb.* = .{ unit, unit, 2 * unit, d, unit, unit, 2 * unit, d };
    }
    odd = carryWide(mulRaw(crossed(odd), factor));
    inline for (&odd) |*limb|
        limb.* = @shuffle(u64, limb.*, undefined, [8]i32{ 4, 5, 6, 7, 4, 5, 6, 7 });
    const sum = carryWide(addProducts(mulRaw(crossed(p), odd)));
    return .{ .x = lane(sum, 0), .y = lane(sum, 1), .z = lane(sum, 2), .t = lane(sum, 3) };
}

const d2 = std.crypto.ecc.Edwards25519.Fe.edwards25519d2.limbs;

inline fn onlyWide(a: Wide, comptime wanted: [4]bool) Wide {
    var r: Wide = undefined;
    inline for (&r, a) |*out, x| out.* = only(x, wanted);
    return r;
}

inline fn lane(a: Wide, comptime j: usize) Fe {
    var r: Fe = undefined;
    inline for (&r, a) |*limb, v| limb.* = v[j];
    return r;
}

// ---------------------------------------------------------------------------
// Eight scalars: one coordinate of eight sums
// ---------------------------------------------------------------------------

/// Eight points with raw coordinates.
const Eight = struct { x: Wide, y: Wide, z: Wide, t: Wide };

inline fn addWide(a: Wide, b: Wide) Wide {
    var r: Wide = undefined;
    inline for (&r, a, b) |*out, x, y| out.* = x +% y;
    return r;
}

/// a - b + 1024p.
inline fn subWide(a: Wide, b: Wide) Wide {
    var r: Wide = undefined;
    inline for (&r, a, b, 0..) |*out, x, y, i|
        out.* = x +% (splat(1024 * (if (i == 0) mask51 - 18 else mask51)) -% y);
    return r;
}

inline fn finishEight(e_raw: Wide, f_raw: Wide, g_raw: Wide, h_raw: Wide) Eight {
    const e = carryWide(e_raw);
    const f = carryWide(f_raw);
    const g = carryWide(g_raw);
    const h = carryWide(h_raw);
    return .{ .x = mulRaw(e, f), .y = mulRaw(g, h), .z = mulRaw(f, g), .t = mulRaw(e, h) };
}

const AffineEight = struct { minus: Wide, plus: Wide, t2d: Wide };

inline fn selectEight(row: *const Row, b: *const [8]u8) AffineEight {
    const digit: Digits = .of(@as(@Vector(8, u8), b.*));
    var minus: [4]V = undefined;
    var plus: [4]V = undefined;
    var t2d: [4]V = undefined;
    inline for (&minus, &plus, &t2d, 0..) |*m, *p, *t, i| {
        const difference = lookup(aligned(row, i), digit.index);
        const sum = lookup(aligned(row, 4 + i), digit.index);
        m.* = @select(u64, digit.negative, sum, difference);
        p.* = @select(u64, digit.negative, difference, sum);
        t.* = lookup(aligned(row, 8 + i), digit.index);
    }
    const all = splat(mask51);
    return .{
        .minus = unpackWide(minus, all),
        .plus = unpackWide(plus, all),
        .t2d = negateWide(unpackWide(t2d, all), digit.negative),
    };
}

inline fn addEight(p: *const Eight, q: AffineEight) Eight {
    const a = mulRaw(carryWide(subWide(p.y, p.x)), q.minus);
    const b = mulRaw(carryWide(addWide(p.y, p.x)), q.plus);
    const c = mulRaw(carryWide(p.t), q.t2d);
    const d = addWide(p.z, p.z);
    return finishEight(subWide(b, a), subWide(d, c), addWide(d, c), addWide(b, a));
}

fn doubleEight(p: *const Eight) Eight {
    const x = carryWide(p.x);
    const y = carryWide(p.y);
    const z = carryWide(p.z);
    const both = carryWide(addWide(p.x, p.y));
    const xx = mulRaw(x, x);
    const yy = mulRaw(y, y);
    const zz = mulRaw(z, z);
    const e = subWide(subWide(mulRaw(both, both), xx), yy);
    const f = subWide(addWide(addWide(zz, zz), xx), yy);
    return finishEight(e, f, subWide(yy, xx), addWide(yy, xx));
}

fn multiplyEight(table: *align(64) const Table, scalars: []const u256, points: []Point) void {
    var digit: [2 * rows][8]u8 = undefined;
    for (0..8) |j| {
        // Lanes without a scalar repeat the first.
        const of = basemul.digits(scalars[if (j < scalars.len) j else 0]);
        for (&digit, of) |*row, b| row[j] = b;
    }
    const q = selectEight(&table[0], &digit[1]);
    var two: Wide = @splat(splat(0));
    two[0] = splat(2);
    var p = finishEight(subWide(q.plus, q.minus), two, two, addWide(q.plus, q.minus));
    for (table[1..], 1..) |*row, i| p = addEight(&p, selectEight(row, &digit[2 * i + 1]));
    for (0..basemul.window) |_| p = doubleEight(&p);
    for (table, 0..) |*row, i| p = addEight(&p, selectEight(row, &digit[2 * i]));
    const x: [5][8]u64 = @bitCast(carryWide(p.x));
    const y: [5][8]u64 = @bitCast(carryWide(p.y));
    const z: [5][8]u64 = @bitCast(carryWide(p.z));
    for (points, 0..) |*point, j| {
        inline for (0..5) |i| {
            point.x[i] = x[i][j];
            point.y[i] = y[i][j];
            point.z[i] = z[i][j];
        }
        point.t = @splat(0); // an encoding does not need it
    }
}
