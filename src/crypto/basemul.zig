//! [s]B for the Ed25519 base point B, in constant time.
//!
//! The scalar is a signing nonce or key, so nothing here branches on it or
//! indexes memory by it: a table row is read in full and the wanted entries
//! kept by masks.
//!
//! The scalar's 51 signed base-32 digits split into even and odd ones. Row i
//! of the table holds 1..16 times 2^(10i)B and serves both digits i of a
//! pair, so one pass over 26 rows of 1.5 KiB gives two sums, and
//! [s]B = even + 32 * odd. That is 51 additions and 5 doublings, against 64
//! and 252 in std.
//!
//! This file imports nothing of the project: build.zig also compiles copies
//! of it for x86-64 with BMI2 and with AVX-512 IFMA, and `sign.zig` picks one
//! at run time. With IFMA both sums advance at once, four coordinates each,
//! in the eight lanes of one vector.
//!
//! A field element is five 51-bit limbs. `mul` and `sq` accept limbs below
//! 2^54 and return *tight* limbs, below 2^51 + 2^13; `add` and `sub` do not
//! carry, so at most two of them sit between multiplications. Those bounds
//! rule out overflow, so the kernels skip the runtime checks outside Debug,
//! where the test suite keeps them.

const std = @import("std");
const builtin = @import("builtin");

const checked = builtin.mode == .debug;
/// Whether this copy of the file uses the eight-lane route. The self-hosted
/// backend cannot assemble it.
pub const lanes = builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm and
    builtin.cpu.hasAll(.x86, &.{ .avx512f, .avx512dq, .avx512ifma });

// ---------------------------------------------------------------------------
// Field
// ---------------------------------------------------------------------------

const Fe = [5]u64;
const mask51: u64 = (1 << 51) - 1;
const one: Fe = .{ 1, 0, 0, 0, 0 };

inline fn add(a: Fe, b: Fe) Fe {
    @setRuntimeSafety(checked);
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2], a[3] + b[3], a[4] + b[4] };
}

/// a + 4p - b, so no limb goes below zero.
inline fn sub(a: Fe, b: Fe) Fe {
    @setRuntimeSafety(checked);
    const low = 4 * (mask51 - 18);
    const rest = 4 * mask51;
    return .{
        a[0] + low - b[0],
        a[1] + rest - b[1],
        a[2] + rest - b[2],
        a[3] + rest - b[3],
        a[4] + rest - b[4],
    };
}

inline fn wide(a: u64, b: u64) u128 {
    @setRuntimeSafety(checked);
    return @as(u128, a) * b;
}

/// Every column is below 2^115, so its carry fits 64 bits.
inline fn carry(columns: [5]u128) Fe {
    @setRuntimeSafety(checked);
    var r: Fe = undefined;
    var c: u64 = 0;
    inline for (&r, columns) |*limb, column| {
        const v = column + c;
        limb.* = @as(u64, @truncate(v)) & mask51;
        c = @truncate(v >> 51);
    }
    r[0] += 19 * c;
    r[1] += r[0] >> 51;
    r[0] &= mask51;
    return r;
}

inline fn mul(a: Fe, b: Fe) Fe {
    @setRuntimeSafety(checked);
    const b1 = 19 * b[1];
    const b2 = 19 * b[2];
    const b3 = 19 * b[3];
    const b4 = 19 * b[4];
    return carry(.{
        wide(a[0], b[0]) + wide(a[1], b4) + wide(a[2], b3) + wide(a[3], b2) + wide(a[4], b1),
        wide(a[0], b[1]) + wide(a[1], b[0]) + wide(a[2], b4) + wide(a[3], b3) + wide(a[4], b2),
        wide(a[0], b[2]) + wide(a[1], b[1]) + wide(a[2], b[0]) + wide(a[3], b4) + wide(a[4], b3),
        wide(a[0], b[3]) + wide(a[1], b[2]) + wide(a[2], b[1]) + wide(a[3], b[0]) + wide(a[4], b4),
        wide(a[0], b[4]) + wide(a[1], b[3]) + wide(a[2], b[2]) + wide(a[3], b[1]) +
            wide(a[4], b[0]),
    });
}

inline fn sq(a: Fe) Fe {
    @setRuntimeSafety(checked);
    const twice0 = 2 * a[0];
    const twice1 = 2 * a[1];
    const twice2 = 2 * a[2];
    const a3 = 19 * a[3];
    const a4 = 19 * a[4];
    return carry(.{
        wide(a[0], a[0]) + wide(twice1, a4) + wide(twice2, a3),
        wide(a[3], a3) + wide(twice0, a[1]) + wide(twice2, a4),
        wide(a[1], a[1]) + wide(twice0, a[2]) + wide(2 * a[3], a4),
        wide(a[4], a4) + wide(twice0, a[3]) + wide(twice1, a[2]),
        wide(a[2], a[2]) + wide(twice0, a[4]) + wide(twice1, a[3]),
    });
}

fn sqn(a: Fe, n: usize) Fe {
    var r = a;
    for (0..n) |_| r = sq(r);
    return r;
}

/// a^(p-2), so 1/a.
fn invert(a: Fe) Fe {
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

/// The encoding below p, as little-endian words, without a branch.
inline fn pack(a: Fe) [4]u64 {
    @setRuntimeSafety(checked);
    var l = a;
    inline for (0..2) |_| {
        inline for (0..4) |i| {
            l[i + 1] += l[i] >> 51;
            l[i] &= mask51;
        }
        l[0] += 19 * (l[4] >> 51);
        l[4] &= mask51;
    }
    // Now below 2p. `over` is 1 exactly when the value is at least p.
    var over = (l[0] + 19) >> 51;
    inline for (1..5) |i| over = (l[i] + over) >> 51;
    l[0] += 19 * over;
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

inline fn unpack(w: [4]u64) Fe {
    return .{
        w[0] & mask51,
        (w[0] >> 51 | w[1] << 13) & mask51,
        (w[1] >> 38 | w[2] << 26) & mask51,
        (w[2] >> 25 | w[3] << 39) & mask51,
        (w[3] >> 12) & mask51,
    };
}

// ---------------------------------------------------------------------------
// Table and digits
// ---------------------------------------------------------------------------

const window = 5;
pub const half = 1 << (window - 1);
pub const rows = 26;

/// An affine point as y-x, y+x and 2dxy, four words each. The order of the
/// words is what spares the vector route shuffles.
pub const Entry = [12]u64;
pub const Table = [rows][half]Entry;
const at_minus = [4]u8{ 0, 4, 8, 10 };
const at_plus = [4]u8{ 1, 5, 9, 11 };
const at_t2d = [4]u8{ 3, 7, 2, 6 };

pub fn entry(minus: [4]u64, plus: [4]u64, t2d: [4]u64) Entry {
    var e: Entry = undefined;
    for (minus, at_minus) |word, at| e[at] = word;
    for (plus, at_plus) |word, at| e[at] = word;
    for (t2d, at_t2d) |word, at| e[at] = word;
    return e;
}

/// The digits of `s`, each biased by +16 out of -16..15; digit 51 is always
/// zero. Needs s < 2^253: with the bias it stays below 2^255, 51 digits.
inline fn digits(s: *const [32]u8) [2 * rows]u8 {
    const bias: u256 = comptime bias: {
        var all: u256 = 0;
        for (0..2 * rows - 1) |i| all += half << (window * i);
        break :bias all;
    };
    const v = std.mem.readInt(u256, s, .little) +% bias;
    const w: [4]u64 = @bitCast(v);
    var out: [2 * rows]u8 = undefined;
    inline for (out[0 .. 2 * rows - 1], 0..) |*digit, i| {
        const low = window * i / 64;
        const shift = window * i % 64;
        const bits = w[low] >> shift | if (shift > 64 - window) w[low + 1] << (64 - shift) else 0;
        digit.* = @intCast(bits & (2 * half - 1));
    }
    out[2 * rows - 1] = half;
    return out;
}

// ---------------------------------------------------------------------------
// One coordinate at a time
// ---------------------------------------------------------------------------

/// Extended coordinates: x = X/Z, y = Y/Z, xy = T/Z.
const Point = struct { x: Fe, y: Fe, z: Fe, t: Fe };

const Affine = struct { minus: Fe, plus: Fe, t2d: Fe };

/// The entry for a biased digit. A negative digit swaps the first two fields
/// and negates the third; a zero digit gives the identity.
inline fn select(row: *const [half]Entry, biased: u8) Affine {
    @setRuntimeSafety(checked);
    const negative = (@as(u64, biased) ^ half) >> (window - 1);
    const flip = 0 -% negative;
    const magnitude = ((@as(u64, biased) -% half) ^ flip) +% negative;

    const Third = @Vector(4, u64);
    var kept: [3]Third = @splat(@splat(0));
    for (row, 1..) |*e, multiple| {
        // All ones when the numbers match: only then does 0 - 1 borrow.
        const mask: Third = @splat(0 -% (((magnitude ^ multiple) -% 1) >> 63));
        inline for (&kept, 0..) |*k, i| k.* |= mask & @as(Third, e[4 * i ..][0..4].*);
    }
    const e: Entry = @bitCast(kept);
    var minus: [4]u64 = undefined;
    var plus: [4]u64 = undefined;
    var t2d: [4]u64 = undefined;
    inline for (0..4) |i| {
        const crossed = (e[at_minus[i]] ^ e[at_plus[i]]) & flip;
        minus[i] = e[at_minus[i]] ^ crossed;
        plus[i] = e[at_plus[i]] ^ crossed;
        t2d[i] = e[at_t2d[i]];
    }
    const none = (magnitude -% 1) >> 63;
    minus[0] |= none;
    plus[0] |= none;
    var t = unpack(t2d);
    const negated = sub(@splat(0), t);
    inline for (&t, negated) |*limb, other| limb.* ^= (limb.* ^ other) & flip;
    return .{ .minus = unpack(minus), .plus = unpack(plus), .t2d = t };
}

inline fn finish(e: Fe, f: Fe, g: Fe, h: Fe) Point {
    return .{ .x = mul(e, f), .y = mul(g, h), .z = mul(f, g), .t = mul(e, h) };
}

/// Complete on this curve: the identity and equal points need no care.
inline fn addAffine(p: *const Point, q: Affine) Point {
    const a = mul(sub(p.y, p.x), q.minus);
    const b = mul(add(p.y, p.x), q.plus);
    const c = mul(p.t, q.t2d);
    const d = add(p.z, p.z);
    return finish(sub(b, a), sub(d, c), add(d, c), add(b, a));
}

fn double(p: *const Point) Point {
    const xx = sq(p.x);
    const yy = sq(p.y);
    const zz = sq(p.z);
    const h = add(yy, xx);
    const f = sub(add(add(zz, zz), xx), yy);
    return finish(sub(sq(add(p.x, p.y)), h), f, sub(yy, xx), h);
}

fn multiply(table: *const Table, s: *const [32]u8) Point {
    const digit = digits(s);
    const q = select(&table[0], digit[1]);
    // The affine point itself, with Z = 4.
    const e = sub(q.plus, q.minus);
    const h = add(q.plus, q.minus);
    const two: Fe = .{ 2, 0, 0, 0, 0 };
    var p = finish(e, two, two, h);
    for (table[1 .. rows - 1], 1..) |*row, i| p = addAffine(&p, select(row, digit[2 * i + 1]));
    for (0..window) |_| p = double(&p);
    for (table, 0..) |*row, i| p = addAffine(&p, select(row, digit[2 * i]));
    return p;
}

// ---------------------------------------------------------------------------
// Eight lanes: four coordinates of two points
// ---------------------------------------------------------------------------

/// The even digits' sum lives in lanes 0..3, the odd digits' in lanes 4..7.
const V = @Vector(8, u64);
/// Limb i of every lane in element i. A factor has limbs below 2^52, all the
/// multiplier reads. A *raw* product has limbs below 267 * 2^52 < 2^60.1.
const Wide = [5]V;

inline fn splat(x: u64) V {
    return @splat(x);
}

inline fn shuffle(v: V, comptime order: [4]i32) V {
    const both = order ++ [4]i32{ order[0] + 4, order[1] + 4, order[2] + 4, order[3] + 4 };
    return @shuffle(u64, v, undefined, both);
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

/// (X, Y, Z, T) raw plus (y-x, y+x, 2, 2dxy) or, for a point that is not
/// affine, (Y-X, Y+X, 2Z, 2dT).
inline fn addLanes(p: Wide, q: Wide) Wide {
    // (Y-X, Y+X, Z, T) * q = (A, B, D, C)
    const left = carryWide(addSub(
        permuteWide(p, .{ 1, 1, 2, 3 }),
        permuteWide(p, .{ 0, 0, 2, 3 }),
        .{ -1, 1, 0, 0 },
    ));
    const abdc = mulRaw(left, q);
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

/// For each of the row's 24 vectors, the multiple every word belongs to.
const labels: [24]V = labels: {
    var r: [24][8]u64 = undefined;
    for (0..24 * 8) |i| r[i / 8][i % 8] = i / 12 + 1;
    var v: [24]V = undefined;
    for (&v, r) |*out, x| out.* = x;
    break :labels v;
};

/// Reads the row once and returns the entries for two biased digits: even in
/// lanes 0..3, odd in lanes 4..7, as limbs of (y-x, y+x, 2, 2dxy).
inline fn selectLanes(row: *align(64) const [half]Entry, even: u8, odd: u8) Wide {
    var found: [2][3]V = @splat(@splat(splat(0)));
    const digit = [2]u64{ even, odd };
    var wanted: [2]V = undefined;
    var negative: [2]u64 = undefined;
    inline for (0..2) |i| {
        negative[i] = (digit[i] ^ half) >> (window - 1);
        wanted[i] = splat(((digit[i] -% half) ^ (0 -% negative[i])) +% negative[i]);
    }
    const vectors: *const [24]V = @ptrCast(row);
    inline for (vectors, labels, 0..) |*vector, label, i| {
        // Loaded whole into a register, whatever the digits are.
        const v = asm volatile ("vmovdqa64 (%[in]), %[out]"
            : [out] "=v" (-> V),
            : [in] "r" (vector),
        );
        inline for (0..2) |k|
            found[k][i % 3] = @select(u64, label == wanted[k], v, found[k][i % 3]);
    }
    // An odd multiple sits in words 0..11 of the three vectors, an even one in
    // words 12..23. The place it is not in holds zeros.
    var low: [2]V = undefined; // words 0..7: minus, plus, t2d[2], t2d[0], ...
    var high: [2]V = undefined; // words 8..11, then rubbish
    inline for (0..2) |k| {
        const f = found[k];
        low[k] = f[0] | @shuffle(u64, f[1], f[2], [8]i32{ 4, 5, 6, 7, -1, -2, -3, -4 });
        high[k] = f[1] | @shuffle(u64, f[2], undefined, [8]i32{ 4, 5, 6, 7, 0, 1, 2, 3 });
    }
    // Word i of every coordinate; lane 2 is cleared or set below.
    var w: [4]V = undefined;
    w[0] = @shuffle(u64, low[0], low[1], [8]i32{ 0, 1, 2, 3, -1, -2, -3, -4 });
    w[1] = @shuffle(u64, low[0], low[1], [8]i32{ 4, 5, 6, 7, -5, -6, -7, -8 });
    const top = @shuffle(u64, high[0], high[1], [8]i32{ 0, 1, 2, 3, -1, -2, -3, -4 });
    w[2] = @shuffle(u64, top, w[0], [8]i32{ 0, 1, 2, -3, 4, 5, 6, -7 });
    w[3] = @shuffle(u64, top, w[1], [8]i32{ 2, 3, 2, -3, 6, 7, 6, -7 });
    // A negative digit swaps lanes 0 and 1.
    const swap = V{ 1, 1, 0, 0, 0, 0, 0, 0 } * splat(negative[0]) |
        V{ 0, 0, 0, 0, 1, 1, 0, 0 } * splat(negative[1]);
    const order = V{ 0, 1, 2, 3, 4, 5, 6, 7 } ^ swap;
    inline for (&w) |*x| x.* = asm ("vpermq %[v], %[order], %[out]"
        : [out] "=v" (-> V),
        : [order] "v" (order),
          [v] "v" (x.*),
    );
    // A zero digit found nothing: y-x = y+x = 1.
    const none = @select(u64, V{ 0, 0, 0, 0, 1, 1, 1, 1 } == splat(0), wanted[0], wanted[1]) ==
        splat(0);
    w[0] |= @select(u64, none, V{ 1, 1, 0, 0, 1, 1, 0, 0 }, splat(0));

    const keep = V{ mask51, mask51, 0, mask51, mask51, mask51, 0, mask51 };
    var q = Wide{
        w[0] & keep,
        (w[0] >> @splat(51) | w[1] << @splat(13)) & keep,
        (w[1] >> @splat(38) | w[2] << @splat(26)) & keep,
        (w[2] >> @splat(25) | w[3] << @splat(39)) & keep,
        (w[3] >> @splat(12)) & keep,
    };
    q[0] |= V{ 0, 0, 2, 0, 0, 0, 2, 0 };
    // And negates lane 3.
    const minus = @shuffle(u64, swap, undefined, [8]i32{ 2, 2, 2, 0, 6, 6, 6, 4 }) != splat(0);
    inline for (&q, 0..) |*limb, i| {
        const twice_p = splat(2 * (if (i == 0) mask51 - 18 else mask51));
        limb.* = @select(u64, minus, twice_p -% limb.*, limb.*);
    }
    return q;
}

fn multiplyLanes(table: *align(64) const Table, s: *const [32]u8) Point {
    const digit = digits(s);
    var p: Wide = @splat(splat(0));
    p[0] = .{ 0, 1, 1, 0, 0, 1, 1, 0 };
    for (table, 0..) |*row, i|
        p = addLanes(p, selectLanes(@alignCast(row), digit[2 * i], digit[2 * i + 1]));
    // even + 32 * odd, with the odd sum as (Y-X, Y+X, 2Z, 2dT).
    var o = p;
    for (0..window) |_| o = doubleLanes(o);
    const d2 = std.crypto.ecc.Edwards25519.Fe.edwards25519d2.limbs;
    var factor: Wide = undefined;
    inline for (&factor, d2, 0..) |*limb, d, i| {
        const unit: u64 = @intFromBool(i == 0);
        limb.* = .{ unit, unit, 2 * unit, d, unit, unit, 2 * unit, d };
    }
    var odd = carryWide(addSub(
        permuteWide(o, .{ 1, 1, 2, 3 }),
        permuteWide(o, .{ 0, 0, 2, 3 }),
        .{ -1, 1, 0, 0 },
    ));
    odd = carryWide(mulRaw(odd, factor));
    inline for (&odd) |*limb|
        limb.* = @shuffle(u64, limb.*, undefined, [8]i32{ 4, 5, 6, 7, 4, 5, 6, 7 });
    const all = carryWide(addLanes(p, odd));
    var r: Point = undefined;
    inline for (.{ &r.x, &r.y, &r.z, &r.t }, 0..) |coordinate, lane|
        inline for (coordinate, all) |*limb, v| {
            limb.* = v[lane];
        };
    return r;
}

// ---------------------------------------------------------------------------
// Encodings
// ---------------------------------------------------------------------------

/// Scalars one call takes. They share one inversion, about half the cost of
/// a lone multiplication.
pub const batch = 64;

/// out[i] = the encoding of [scalars[i]]B. Every scalar is below 2^253.
pub fn encodeMultiples(table: *align(64) const Table, scalars: []const [32]u8, out: [][32]u8) void {
    if (scalars.len > batch or scalars.len != out.len) @panic("batch of the wrong size");
    // Outside Debug this also spares filling the unused part of the buffers.
    @setRuntimeSafety(checked);
    var points: [batch]Point = undefined;
    var before: [batch]Fe = undefined;
    var product = one;
    for (scalars, points[0..scalars.len], before[0..scalars.len]) |*s, *p, *partial| {
        p.* = if (lanes) multiplyLanes(table, s) else multiply(table, s);
        partial.* = product;
        product = mul(product, p.z);
    }
    var inverse = invert(product);
    var i = scalars.len;
    while (i > 0) {
        i -= 1;
        const p = &points[i];
        const z = mul(inverse, before[i]);
        inverse = mul(inverse, p.z);
        var y = pack(mul(p.y, z));
        y[3] |= pack(mul(p.x, z))[0] << 63;
        for (y, 0..) |word, j| std.mem.writeInt(u64, out[i][8 * j ..][0..8], word, .little);
    }
}
