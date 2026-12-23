//! SHA-512 for messages of one or two blocks, alone or several at once.
//!
//! With BMI2 a rotation needs no extra move, and with AVX2 or AVX-512 one
//! instruction works on four or eight messages. No branch or index depends on
//! the message, which is part secret when signing.

const std = @import("std");
const builtin = @import("builtin");
const Sha512 = std.crypto.hash.sha2.Sha512;

const x86 = builtin.cpu.arch == .x86_64;
const wide_registers = x86 and builtin.cpu.hasAll(.x86, &.{ .avx512f, .avx512vl });
/// The self-hosted backend is slow at vectors; its builds are for debugging.
const vectors = x86 and builtin.zig_backend == .stage2_llvm and
    builtin.cpu.hasAll(.x86, &.{ .bmi2, .avx2 });

/// Messages `hashLanes` takes, or 0 when it does not pay.
pub const width = if (!vectors) 0 else if (wide_registers) 8 else 4;

pub const Digest = [8]u64;
const iv: Digest = Sha512.init(.{}).s;

/// The longest message two blocks hold with its padding.
pub const max_len = 256 - 17;
/// The shortest that needs two blocks.
const min_two = 128 - 16;

/// `head` then `message`, padded, into zeros. Returns whether that takes two
/// blocks.
inline fn pad(out: *align(64) [256]u8, head: []const u8, message: []const u8) bool {
    const len = head.len + message.len;
    const two = len >= min_two;
    @memcpy(out[0..head.len], head);
    @memcpy(out[head.len..len], message);
    out[len] = 0x80;
    std.mem.writeInt(u16, out[if (two) 254 else 126..][0..2], @intCast(8 * len), .big);
    return two;
}

/// The digest of head ++ message as big-endian words.
pub fn hash(head: []const u8, message: []const u8) Digest {
    if (head.len + message.len > max_len) {
        var h = Sha512.init(.{});
        h.update(head);
        h.update(message);
        var out: [64]u8 = undefined;
        h.final(&out);
        var words: Digest = undefined;
        for (&words, 0..) |*word, i| word.* = std.mem.readInt(u64, out[8 * i ..][0..8], .big);
        return words;
    }
    var buf: [256]u8 align(64) = @splat(0);
    const two = pad(&buf, head, message);
    var state = iv;
    compress(&state, buf[0..128]);
    if (two) compress(&state, buf[128..]);
    return state;
}

const Pair = @Vector(2, u64);

fn compress(state: *Digest, block: *align(64) const [128]u8) void {
    @setRuntimeSafety(false); // fixed sizes and wrapping arithmetic only
    const words: *const [16]u64 = @ptrCast(block);
    var ready: [80]u64 align(16) = undefined; // message schedule plus constants
    if (!vectors) {
        var w: [16]u64 = undefined;
        inline for (&ready, round_constants, 0..) |*out, constant, t| {
            if (t < 16) w[t] = std.mem.bigToNative(u64, words[t]) else w[t % 16] +%=
                small0(w[(t + 1) % 16]) +% w[(t + 9) % 16] +% small1(w[(t + 14) % 16]);
            out.* = w[t % 16] +% constant;
        }
        return rounds(u64, state, &ready);
    }
    var w: [8]Pair = undefined;
    const out: *[40]Pair = @ptrCast(&ready);
    inline for (0..40) |t| {
        if (t < 8) {
            w[t] = @byteSwap(@as(Pair, words[2 * t ..][0..2].*));
        } else {
            const a = w[t % 8];
            const b = w[(t + 1) % 8];
            const across = [2]i32{ 1, ~@as(i32, 0) };
            const seventh = @shuffle(u64, w[(t + 4) % 8], w[(t + 5) % 8], across);
            w[t % 8] = a +% small0(@shuffle(u64, a, b, across)) +% seventh +%
                small1(w[(t + 7) % 8]);
        }
        out[t] = w[t % 8] +% @as(Pair, round_constants[2 * t ..][0..2].*);
    }
    rounds(u64, state, &ready);
}

/// `hash` for `width` messages at once, or null if some message does not take
/// exactly two blocks.
pub fn hashLanes(
    comptime head: usize,
    heads: *const [width]*const [head]u8,
    messages: *const [width][]const u8,
) ?[width]Digest {
    @setEvalBranchQuota(10_000);
    var blocks: [width][256]u8 align(64) = @splat(@splat(0));
    for (&blocks, heads, messages) |*block, h, message| {
        if (h.len + message.len > max_len) return null;
        if (!pad(@alignCast(block), h, message)) return null;
    }
    var state: [8]Lane = undefined;
    inline for (&state, iv) |*s, start| s.* = @splat(start);
    const words: *const [width][32]u64 = @ptrCast(&blocks);
    for (0..2) |half| compressLanes(&state, words, 16 * half);
    var out: [width]Digest = undefined;
    inline for (state, 0..) |v, i| {
        const lanes: [width]u64 = v;
        inline for (&out, lanes) |*digest, lane| digest[i] = lane;
    }
    return out;
}

const Lane = @Vector(width, u64);

/// One block of every message, from word `first` on. Not inlined: the rounds
/// are 20 KiB of code, and several lengths of head share them.
noinline fn compressLanes(state: *[8]Lane, words: *const [width][32]u64, first: usize) void {
    @setEvalBranchQuota(10_000);
    @setRuntimeSafety(false); // fixed sizes and wrapping arithmetic only
    var w: [16]Lane = undefined;
    var ready: [80]Lane = undefined;
    inline for (0..80) |t| {
        if (t < 16) {
            var column: [width]u64 = undefined;
            inline for (&column, words) |*lane, *message| lane.* = message[first + t];
            w[t] = @byteSwap(@as(Lane, column));
        } else {
            w[t % 16] +%= small0(w[(t + 1) % 16]) +% w[(t + 9) % 16] +%
                small1(w[(t + 14) % 16]);
        }
        ready[t] = w[t % 16] +% @as(Lane, @splat(round_constants[t]));
    }
    rounds(Lane, state, &ready);
}

inline fn rounds(comptime T: type, state: *[8]T, ready: *const [80]T) void {
    @setEvalBranchQuota(10_000);
    var s = state.*;
    var ab_before = s[1] ^ s[2];
    inline for (0..80) |t| {
        // Renaming the registers each round spares moving them.
        const at = struct {
            inline fn of(i: usize) usize {
                return (i + 80 - t) % 8;
            }
        }.of;
        const e = s[at(4)];
        const a = s[at(0)];
        const choice = s[at(6)] ^ (e & (s[at(5)] ^ s[at(6)]));
        const t1 = s[at(7)] +% big1(e) +% choice +% ready[t];
        // The majority of a, b and c, given b ^ c from the round before.
        const ab = a ^ s[at(1)];
        const majority = s[at(1)] ^ (ab & ab_before);
        ab_before = ab;
        s[at(3)] +%= t1;
        s[at(7)] = t1 +% big0(a) +% majority;
    }
    inline for (state, s) |*out, v| out.* +%= v;
}

inline fn small0(x: anytype) @TypeOf(x) {
    return rotr(x, 1) ^ rotr(x, 8) ^ shr(x, 7);
}
inline fn small1(x: anytype) @TypeOf(x) {
    return rotr(x, 19) ^ rotr(x, 61) ^ shr(x, 6);
}
inline fn big0(x: anytype) @TypeOf(x) {
    return rotr(x, 28) ^ rotr(x, 34) ^ rotr(x, 39);
}
inline fn big1(x: anytype) @TypeOf(x) {
    return rotr(x, 14) ^ rotr(x, 18) ^ rotr(x, 41);
}
inline fn rotr(x: anytype, comptime n: comptime_int) @TypeOf(x) {
    return shr(x, n) | if (@TypeOf(x) == u64) x << (64 - n) else x << @splat(64 - n);
}
inline fn shr(x: anytype, comptime n: comptime_int) @TypeOf(x) {
    return if (@TypeOf(x) == u64) x >> n else x >> @splat(n);
}

const round_constants = [80]u64{
    0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f, 0xe9b5dba58189dbbc,
    0x3956c25bf348b538, 0x59f111f1b605d019, 0x923f82a4af194f9b, 0xab1c5ed5da6d8118,
    0xd807aa98a3030242, 0x12835b0145706fbe, 0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2,
    0x72be5d74f27b896f, 0x80deb1fe3b1696b1, 0x9bdc06a725c71235, 0xc19bf174cf692694,
    0xe49b69c19ef14ad2, 0xefbe4786384f25e3, 0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65,
    0x2de92c6f592b0275, 0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5,
    0x983e5152ee66dfab, 0xa831c66d2db43210, 0xb00327c898fb213f, 0xbf597fc7beef0ee4,
    0xc6e00bf33da88fc2, 0xd5a79147930aa725, 0x06ca6351e003826f, 0x142929670a0e6e70,
    0x27b70a8546d22ffc, 0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed, 0x53380d139d95b3df,
    0x650a73548baf63de, 0x766a0abb3c77b2a8, 0x81c2c92e47edaee6, 0x92722c851482353b,
    0xa2bfe8a14cf10364, 0xa81a664bbc423001, 0xc24b8b70d0f89791, 0xc76c51a30654be30,
    0xd192e819d6ef5218, 0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8,
    0x19a4c116b8d2d0c8, 0x1e376c085141ab53, 0x2748774cdf8eeb99, 0x34b0bcb5e19b48a8,
    0x391c0cb3c5c95a63, 0x4ed8aa4ae3418acb, 0x5b9cca4f7763e373, 0x682e6ff3d6b2b8a3,
    0x748f82ee5defb2fc, 0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec,
    0x90befffa23631e28, 0xa4506cebde82bde9, 0xbef9a3f7b2c67915, 0xc67178f2e372532b,
    0xca273eceea26619c, 0xd186b8c721c0c207, 0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178,
    0x06f067aa72176fba, 0x0a637dc5a2c898a6, 0x113f9804bef90dae, 0x1b710b35131c471b,
    0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc, 0x431d67c49c100d4c,
    0x4cc5d4becb3e42b6, 0x597f299cfc657e2a, 0x5fcb6fab3ad6faec, 0x6c44198c4a475817,
};

test "digests are std's, alone and in lanes" {
    var prng = std.Random.DefaultPrng.init(1);
    var bytes: [8][600]u8 = undefined;
    prng.random().bytes(std.mem.asBytes(&bytes));
    for (0..536) |len| {
        var want: [8]Digest = undefined;
        for (&want, &bytes) |*words, *b| {
            var out: [64]u8 = undefined;
            Sha512.hash(b[0 .. 64 + len], &out, .{});
            for (words, 0..) |*word, i| word.* = std.mem.readInt(u64, out[8 * i ..][0..8], .big);
            try std.testing.expectEqual(words.*, hash(b[0..64], b[64..][0..len]));
            try std.testing.expectEqual(words.*, hash(b[0..0], b[0 .. 64 + len]));
        }
        if (width != 0) {
            var heads: [width]*const [64]u8 = undefined;
            var messages: [width][]const u8 = undefined;
            for (&heads, &messages, bytes[0..width]) |*h, *m, *b| {
                h.* = b[0..64];
                m.* = b[64..][0..len];
            }
            const got = hashLanes(64, &heads, &messages);
            if (64 + len < min_two or 64 + len > max_len) {
                try std.testing.expectEqual(null, got);
            } else for (want[0..width], got.?) |words, lane|
                try std.testing.expectEqual(words, lane);
        }
    }
}
