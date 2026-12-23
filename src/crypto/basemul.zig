//! [s]B for the Ed25519 base point B, in constant time.
//!
//! The scalar is a signing nonce or key, so nothing here branches on it or
//! indexes memory by it: a table row is read in full and the wanted entries
//! kept by masks, or by a permutation of registers.
//!
//! An odd scalar has 52 digits d = -31, -29 .. 31 in base 32, none of them
//! zero; an even one is made odd by adding the order of B. Row i of the table
//! holds 1, 3 .. 31 times 2^(10i)B and serves the digits 2i and 2i+1, so
//! 26 rows and 5 doublings do: [s]B = even + 32 * odd. That is 51 additions,
//! against 64 additions and 252 doublings in std.
//!
//! A field element is five 51-bit limbs. `mul` and `sq` accept limbs below
//! 2^54 and return *tight* limbs, below 2^51 + 2^13; `add` and `sub` do not
//! carry, so at most two of them sit between multiplications. Those bounds
//! rule out overflow, so the kernels skip the runtime checks outside Debug,
//! where the test suite keeps them. `lanes.zig` has the eight-lane route.

const std = @import("std");
const builtin = @import("builtin");
const invert = @import("invert.zig").invert;
const scalar = @import("scalar.zig");
const lanes = @import("lanes.zig");

const checked = builtin.mode == .debug;

// ---------------------------------------------------------------------------
// Field
// ---------------------------------------------------------------------------

pub const Fe = [5]u64;
pub const mask51: u64 = (1 << 51) - 1;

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

pub inline fn mul(a: Fe, b: Fe) Fe {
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

/// The encoding below p, as little-endian words, without a branch.
pub inline fn pack(a: Fe) [4]u64 {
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

pub inline fn unpack(w: [4]u64) Fe {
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

pub const window = 5;
pub const half = 1 << (window - 1);
pub const rows = 26;

/// Entry j of a row is (2j+1) 2^(10i) B as y-x, y+x and 2dxy, four words each.
/// A row is stored by word: element [w][j] is word w of entry j.
pub const Row = [12][half]u64;
pub const Table = [rows]Row;

/// `s` in base 32 with digits 2b - 31, as the numbers b < 32. The digits stand
/// for 2 * (the sum of b 32^i) - (2^260 - 1), so for an odd k below 2^254 they
/// are those of (k + 2^260 - 1) / 2 = (k >> 1) + 2^259. Needs s < 2^253.
pub inline fn digits(s: u256) [2 * rows]u8 {
    const even = scalar.barrier((@as(u64, @truncate(s)) & 1) -% 1);
    const w = scalar.limbs((s +% scalar.orderIf(even)) >> 1);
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
pub const Point = struct { x: Fe, y: Fe, z: Fe, t: Fe };

const Affine = struct { minus: Fe, plus: Fe, t2d: Fe };

/// The entry for a digit. A negative one swaps the first two fields and
/// negates the third.
inline fn select(row: *const Row, b: u8) Affine {
    @setRuntimeSafety(checked);
    const flip = scalar.barrier((@as(u64, b) >> (window - 1)) -% 1); // all ones for b < 16
    const wanted = (b ^ flip) & (half - 1);
    // Vector comparisons and masks: there is nothing to branch on.
    const numbers = std.simd.iota(u32, half);
    const same = numbers == @as(@Vector(half, u32), @splat(@intCast(wanted)));
    const ones: @Vector(half, i32) = @splat(-1);
    const keep: @Vector(half, i64) = @select(i32, same, ones, ~ones);
    var words: [12]u64 = undefined;
    inline for (&words, row) |*word, *entries| {
        const all: @Vector(half, u64) = entries.*;
        word.* = @reduce(.Or, all & @as(@Vector(half, u64), @bitCast(keep)));
    }
    inline for (0..4) |i| {
        const crossed = (words[i] ^ words[4 + i]) & flip;
        words[i] ^= crossed;
        words[4 + i] ^= crossed;
    }
    var t2d = unpack(words[8..12].*);
    const negated = sub(@splat(0), t2d);
    inline for (&t2d, negated) |*limb, other| limb.* ^= (limb.* ^ other) & flip;
    return .{ .minus = unpack(words[0..4].*), .plus = unpack(words[4..8].*), .t2d = t2d };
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

fn multiply(table: *const Table, s: u256) Point {
    const digit = digits(s);
    const q = select(&table[0], digit[1]);
    // The affine point itself, with Z = 4.
    const two: Fe = .{ 2, 0, 0, 0, 0 };
    var p = finish(sub(q.plus, q.minus), two, two, add(q.plus, q.minus));
    for (table[1..], 1..) |*row, i| p = addAffine(&p, select(row, digit[2 * i + 1]));
    for (0..window) |_| p = double(&p);
    for (table, 0..) |*row, i| p = addAffine(&p, select(row, digit[2 * i]));
    return p;
}

// ---------------------------------------------------------------------------
// Encodings
// ---------------------------------------------------------------------------

/// Scalars one call takes. They share one inversion, about a third of the
/// cost of a lone multiplication. More would save little and grow the stack.
pub const batch = 16;

/// out[i] = the encoding of [scalars[i]]B. Every scalar is below 2^253.
pub fn encodeMultiples(table: *align(64) const Table, scalars: []const u256, out: [][32]u8) void {
    if (scalars.len > batch or scalars.len != out.len) @panic("batch of the wrong size");
    // A lone signature may run on a small stack: it gets small buffers.
    if (scalars.len <= 1) return encodeUpTo(1, table, scalars, out);
    encodeUpTo(batch, table, scalars, out);
}

noinline fn encodeUpTo(
    comptime most: usize,
    table: *align(64) const Table,
    scalars: []const u256,
    out: [][32]u8,
) void {
    // Outside Debug this also spares filling the unused part of the buffers.
    @setRuntimeSafety(checked);
    var points: [most]Point = undefined;
    var before: [most]Fe = undefined;
    if (lanes.compiled) {
        lanes.multiplyAll(table, scalars, points[0..scalars.len]);
    } else {
        for (scalars, points[0..scalars.len]) |s, *p| p.* = multiply(table, s);
    }
    if (scalars.len == 0) return;
    // before[i] is the product of every Z ahead of point i.
    var product = points[0].z;
    for (points[1..scalars.len], before[1..scalars.len]) |*p, *partial| {
        partial.* = product;
        product = mul(product, p.z);
    }
    var inverse = unpack(invert(pack(product)));
    var i = scalars.len - 1;
    while (i > 0) : (i -= 1) {
        out[i] = encode(&points[i], mul(inverse, before[i]));
        inverse = mul(inverse, points[i].z);
    }
    out[0] = encode(&points[0], inverse);
}

/// `p` as y and the parity of x, given 1/Z.
fn encode(p: *const Point, z: Fe) [32]u8 {
    @setRuntimeSafety(checked);
    var y = pack(mul(p.y, z));
    y[3] |= pack(mul(p.x, z))[0] << 63;
    var out: [32]u8 = undefined;
    for (y, 0..) |word, j| std.mem.writeInt(u64, out[8 * j ..][0..8], word, .little);
    return out;
}
