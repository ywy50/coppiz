//! Arithmetic modulo L, the order of the Ed25519 base point, in constant
//! time: no branch and no index depends on a value.
//!
//! L = 2^252 + c with c below 2^125, so 2^252 is -c mod L: whatever lies
//! above bit 252 folds into the rest with a multiplication by two words.

const std = @import("std");

const order = std.crypto.ecc.Edwards25519.scalar.field_order;
const c: [2]u64 = .{ (order - (1 << 252)) & (1 << 64) - 1, (order - (1 << 252)) >> 64 };
const low252: u256 = (1 << 252) - 1;

pub inline fn limbs(v: u256) [4]u64 {
    return .{ @truncate(v), @truncate(v >> 64), @truncate(v >> 128), @truncate(v >> 192) };
}

/// `x`, which the compiler then knows nothing about: it cannot see that a mask
/// is all or nothing and trade the arithmetic for a branch.
pub inline fn barrier(x: anytype) @TypeOf(x) {
    return asm (""
        : [out] "=r" (-> @TypeOf(x)),
        : [_] "0" (x),
    );
}

inline fn number(w: [4]u64) u256 {
    return w[0] | @as(u256, w[1]) << 64 | @as(u256, w[2]) << 128 | @as(u256, w[3]) << 192;
}

/// L if `mask` is all ones, 0 if it is 0.
pub inline fn orderIf(mask: u64) u256 {
    const w = comptime limbs(order);
    return number(.{ w[0] & mask, w[1] & mask, 0, w[3] & mask });
}

inline fn product(comptime n: usize, comptime m: usize, a: [n]u64, b: [m]u64) [n + m]u64 {
    var r: [n + m]u64 = @splat(0);
    inline for (a, 0..) |x, i| {
        var carry: u64 = 0;
        inline for (b, 0..) |y, j| {
            // (2^64-1)^2 + 2(2^64-1) is exactly 2^128-1.
            const t = @as(u128, x) * y +% r[i + j] +% carry;
            r[i + j] = @truncate(t);
            carry = @truncate(t >> 64);
        }
        r[i + m] = carry;
    }
    return r;
}

/// The number from bit 252 of `x` on.
inline fn above(comptime n: usize, x: [n]u64) [n - 3]u64 {
    var r: [n - 3]u64 = undefined;
    inline for (&r, 3..) |*word, i|
        word.* = x[i] >> 60 | if (i + 1 < n) x[i + 1] << 4 else 0;
    return r;
}

/// x mod L, below L.
pub inline fn reduce(x: [8]u64) u256 {
    // x = x0 - y, y = y0 - z, z = z0 - w, each split at bit 252.
    const y = product(5, 2, above(8, x), c); // below 2^385
    const z = product(4, 2, above(7, y), c)[0..5].*; // below 2^258
    const w = product(2, 2, above(5, z), c); // below 2^131
    // Between 0 and 4L: 2L outweighs the two terms taken away.
    const v = (number(x[0..4].*) & low252) +% (number(z[0..4].*) & low252) +% 2 * order -%
        (number(y[0..4].*) & low252) -% number(w);
    // v / 2^252 is the quotient by L or one more; the borrow tells which.
    const q: u64 = @truncate(v >> 252);
    const qc = product(1, 2, .{q}, c);
    const r = (v & low252) -% number(qc ++ [1]u64{0});
    return r +% orderIf(barrier(0 -% @as(u64, @truncate(r >> 255))));
}

/// (a * b + d) mod L for a and d below 2^255 and any b.
pub inline fn mulAdd(a: u256, b: u256, d: u256) u256 {
    var x = product(4, 4, limbs(a), limbs(b));
    var carry: u64 = 0;
    const addend = limbs(d) ++ [4]u64{ 0, 0, 0, 0 };
    inline for (&x, addend) |*word, more| {
        const t = @as(u128, word.*) + more + carry;
        word.* = @truncate(t);
        carry = @truncate(t >> 64);
    }
    return reduce(x);
}

test "reduction and multiply-add agree with std" {
    const std_scalar = std.crypto.ecc.Edwards25519.scalar;
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    const wide: u512 = order;
    const edges = [_]u512{
        0,                       1,                              order - 1,
        order,                   order + 1,                      2 * order - 1,
        2 * order,               (1 << 252) - 1,                 1 << 252,
        (1 << 256) - 1,          (1 << 512) - 1,                 wide * wide,
        wide * wide - 1,         ((1 << 512) - 1) / wide * wide, (1 << 511) + wide,
        ((1 << 512) - 1) ^ wide, wide << 252,                    (wide << 259) - 1,
        ((1 << 512) - 1) >> 7,   ((1 << 260) - 1) << 252,        (1 << 504) - 1,
    };
    for (0..20_000) |i| {
        const x: u512 = if (i < edges.len) edges[i] else random.int(u512) >>
            @intCast(random.uintLessThan(u16, 260));
        var bytes: [64]u8 = undefined;
        std.mem.writeInt(u512, &bytes, x, .little);
        var words: [8]u64 = undefined;
        for (&words, 0..) |*word, j| word.* = std.mem.readInt(u64, bytes[8 * j ..][0..8], .little);
        const got = reduce(words);
        try std.testing.expectEqual(@as(u256, @intCast(x % order)), got);
        var got_bytes: [32]u8 = undefined;
        std.mem.writeInt(u256, &got_bytes, got, .little);
        try std.testing.expectEqual(std_scalar.reduce64(bytes), got_bytes);

        const a: u256 = @truncate(x % order);
        const b: u256 = random.int(u256) | 1 << 254 & ~@as(u256, 1 << 255);
        const d = random.int(u256) % order;
        const want = (@as(u512, a) * b + d) % order;
        try std.testing.expectEqual(@as(u256, @intCast(want)), mulAdd(a, b, d));
    }
}
