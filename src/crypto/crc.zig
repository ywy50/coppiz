//! CRC-32/ISO-HDLC, 256 bytes a step, for a CPU with VPCLMULQDQ on 512-bit
//! registers. `hash.zig` decides when to call it and has the other routes.

const std = @import("std");
const builtin = @import("builtin");

/// Whether this copy of the file is for such a CPU.
pub const compiled = builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm and
    builtin.cpu.hasAll(.x86, &.{ .avx512f, .vpclmulqdq });

const V = @Vector(8, u64);
const Half = @Vector(2, u64);

/// `x^n mod P`, bit-reflected and shifted by one: the multiplier that moves
/// a 64-bit half `n` bits along in a reflected carry-less fold.
pub fn foldBy(comptime n: usize) u64 {
    @setEvalBranchQuota(100_000);
    var r: u32 = 0x8000_0000;
    for (0..n) |_| r = (r >> 1) ^ (r & 1) * 0xedb8_8320;
    return @as(u64, r) << 1;
}

/// The multipliers that move each 128-bit lane `bits[lane]` along.
fn lanesBy(comptime bits: [4]usize) V {
    var r: [8]u64 = undefined;
    for (bits, 0..) |n, i| r[2 * i ..][0..2].* = if (n == 0)
        .{ 0, 0 }
    else
        .{ foldBy(n + 32), foldBy(n - 32) };
    return r;
}

inline fn mul(comptime T: type, a: T, b: T, comptime halves: []const u8) T {
    return asm ("vpclmulqdq $" ++ halves ++ ", %[b], %[a], %[out]"
        : [out] "=v" (-> T),
        : [a] "v" (a),
          [b] "v" (b),
    );
}

inline fn fold(x: V, by: V, next: V) V {
    return mul(V, x, by, "0x00") ^ mul(V, x, by, "0x11") ^ next;
}

inline fn load(bytes: *const [64]u8) V {
    return @as(*align(1) const V, @ptrCast(bytes)).*;
}

/// The state after `bytes`, of which there are at least 64, from the state
/// before them. A state is a CRC before its final inversion.
pub fn update(before: u32, bytes: []const u8) u32 {
    if (!compiled) unreachable; // and nothing below is analyzed
    const by4 = comptime lanesBy(@splat(4 * 512));
    const by1 = comptime lanesBy(@splat(512));

    // Zeros ahead of a message do not change its remainder, so the odd bytes
    // go to the end of a block of their own. The state joins the first four.
    var state = before;
    var rest = bytes;
    var odd = rest.len % 64;
    while (odd % 64 != 0 and odd < 4) : (odd -= 1) {
        var one: std.hash.Crc32 = .{ .crc = state };
        one.update(rest[0..1]);
        state = one.crc;
        rest = rest[1..];
    }
    var first: [64]u8 align(64) = @splat(0);
    if (odd != 0) {
        @memcpy(first[64 - odd ..], rest[0..odd]);
        rest = rest[odd..];
    } else {
        first = rest[0..64].*;
        rest = rest[64..];
        odd = 64;
    }
    const start = first[64 - odd ..][0..4];
    std.mem.writeInt(u32, start, std.mem.readInt(u32, start, .little) ^ state, .little);
    var x = load(&first);

    if (rest.len >= 256) {
        var lanes: [4]V = undefined;
        lanes[0] = fold(x, by1, load(rest[0..64]));
        inline for (1..4) |i| lanes[i] = load(rest[64 * i ..][0..64]);
        rest = rest[256..];
        while (rest.len >= 256) : (rest = rest[256..]) {
            inline for (&lanes, 0..) |*lane, i|
                lane.* = fold(lane.*, by4, load(rest[64 * i ..][0..64]));
        }
        x = lanes[0];
        inline for (1..4) |i| x = fold(x, by1, lanes[i]);
    }
    while (rest.len != 0) : (rest = rest[64..]) x = fold(x, by1, load(rest[0..64]));

    // Four lanes to one, then 128 bits to 96, to 64, and to 32 by Barrett.
    const last: V = .{ 0, 0, 0, 0, 0, 0, x[6], x[7] };
    const all = fold(x, comptime lanesBy(.{ 384, 256, 128, 0 }), last);
    const two = @shuffle(u64, all, undefined, [4]i32{ 0, 1, 2, 3 }) ^
        @shuffle(u64, all, undefined, [4]i32{ 4, 5, 6, 7 });
    return reduce(@shuffle(u64, two, undefined, [2]i32{ 0, 1 }) ^
        @shuffle(u64, two, undefined, [2]i32{ 2, 3 }));
}

/// The state that 128 folded bits stand for.
inline fn reduce(folded: Half) u32 {
    const low32: Half = .{ 0xffff_ffff, 0 };
    var x = mul(Half, folded, comptime .{ 0, foldBy(128 - 32) }, "0x10") ^ Half{ folded[1], 0 };
    const upper: Half = .{ x[0] >> 32 | x[1] << 32, x[1] >> 32 };
    x = mul(Half, x & low32, comptime .{ foldBy(64), 0 }, "0x00") ^ upper;
    const barrett: Half = .{ 0x1_db71_0641, 0x1_f701_1641 };
    const q = mul(Half, x & low32, barrett, "0x10");
    x ^= mul(Half, q & low32, barrett, "0x00");
    return @truncate(x[0] >> 32);
}
