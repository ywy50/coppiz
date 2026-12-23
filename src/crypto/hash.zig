//! SHA-256 and CRC-32 with the CPU's own instructions, chosen at run time.
//!
//! Releases target the baseline CPU of each architecture, and std picks its
//! SHA-NI and AArch64 paths at compile time, so a shipped binary never ran
//! them; its CRC-32 is one table lookup per byte everywhere. This module asks
//! the running CPU once and falls back to std, which is also what the tests
//! compare every path against. The digests are the standard ones.

const std = @import("std");
const builtin = @import("builtin");

const StdSha256 = std.crypto.hash.sha2.Sha256;
const StdCrc32 = std.hash.Crc32;

// ---------------------------------------------------------------------------
// CPU detection
// ---------------------------------------------------------------------------

const Features = packed struct(u8) {
    /// x86 SHA-NI with SSSE3 and SSE4.1, or the AArch64 SHA-256 extension.
    sha256: bool = false,
    /// x86 PCLMULQDQ, or the AArch64 CRC-32 extension.
    crc32: bool = false,
    _: u5 = 0,
    probed: bool = true,
};

const arch = builtin.cpu.arch;
/// The C backend cannot pass vectors to inline assembly.
const has_asm = builtin.zig_backend != .stage2_c;

/// Racing first callers probe twice and store the same byte.
var cached: std.atomic.Value(u8) = .init(0);

inline fn features() Features {
    const known = cached.load(.monotonic);
    return if (known != 0) @bitCast(known) else probe();
}

noinline fn probe() Features {
    const found = ask();
    cached.store(@bitCast(found), .monotonic);
    return found;
}

fn ask() Features {
    if (!has_asm) return .{};
    switch (arch) {
        .x86_64 => {
            if (cpuid(0).eax < 7) return .{};
            const one = cpuid(1);
            const ssse3 = one.ecx >> 9 & 1 == 1;
            const sse4_1 = one.ecx >> 19 & 1 == 1;
            return .{
                .sha256 = cpuid(7).ebx >> 29 & 1 == 1 and ssse3 and sse4_1,
                .crc32 = one.ecx >> 1 & 1 == 1,
            };
        },
        .aarch64 => {
            var found: Features = .{
                .sha256 = builtin.cpu.has(.aarch64, .sha2),
                .crc32 = builtin.cpu.has(.aarch64, .crc),
            };
            if (builtin.os.tag == .linux) {
                const linux = std.os.linux;
                const caps = linux.getauxval(std.elf.AT.HWCAP);
                if (caps & linux.HWCAP.SHA2 != 0) found.sha256 = true;
                if (caps & linux.HWCAP.CRC32 != 0) found.crc32 = true;
            }
            return found;
        },
        else => return .{},
    }
}

fn cpuid(leaf: u32) struct { eax: u32, ebx: u32, ecx: u32 } {
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={eax}" (eax),
          [_] "={ebx}" (ebx),
          [_] "={ecx}" (ecx),
        : [_] "{eax}" (leaf),
          [_] "{ecx}" (@as(u32, 0)),
        : .{ .edx = true });
    return .{ .eax = eax, .ebx = ebx, .ecx = ecx };
}

// ---------------------------------------------------------------------------
// SHA-256
// ---------------------------------------------------------------------------

/// Same interface and digests as `std.crypto.hash.sha2.Sha256`.
pub const Sha256 = struct {
    pub const block_length = 64;
    pub const digest_length = 32;
    pub const Options = struct {};

    s: [8]u32 = StdSha256.init(.{}).s,
    buf: [64]u8 = undefined,
    buf_len: u8 = 0,
    total_len: u64 = 0,

    pub fn init(_: Options) Sha256 {
        return .{};
    }

    pub fn hash(bytes: []const u8, out: *[32]u8, _: Options) void {
        var state = init(.{}).s;
        const whole = bytes.len & ~@as(usize, 63);
        if (whole != 0) compress(&state, bytes[0..whole]);
        finish(&state, bytes[whole..], bytes.len, out);
    }

    pub fn update(d: *Sha256, bytes: []const u8) void {
        var rest = bytes;
        d.total_len += bytes.len;
        if (d.buf_len != 0) {
            const n = @min(64 - d.buf_len, rest.len);
            @memcpy(d.buf[d.buf_len..][0..n], rest[0..n]);
            d.buf_len += @intCast(n);
            rest = rest[n..];
            if (d.buf_len < 64) return;
            compress(&d.s, &d.buf);
            d.buf_len = 0;
        }
        const whole = rest.len & ~@as(usize, 63);
        if (whole != 0) compress(&d.s, rest[0..whole]);
        const tail = rest[whole..];
        @memcpy(d.buf[0..tail.len], tail);
        d.buf_len = @intCast(tail.len);
    }

    pub fn final(d: *Sha256, out: *[32]u8) void {
        finish(&d.s, d.buf[0..d.buf_len], d.total_len, out);
    }

    /// Pads and hashes the last `tail.len < 64` bytes.
    fn finish(state: *[8]u32, tail: []const u8, total: u64, out: *[32]u8) void {
        var last: [128]u8 = @splat(0);
        @memcpy(last[0..tail.len], tail);
        last[tail.len] = 0x80;
        const end: usize = if (tail.len < 56) 64 else 128;
        std.mem.writeInt(u64, last[0..end][end - 8 ..][0..8], total *% 8, .big);
        compress(state, last[0..end]);
        const words: @Vector(8, u32) = state.*;
        out.* = @bitCast(std.mem.nativeToBig(@Vector(8, u32), words));
    }

    pub fn finalResult(d: *Sha256) [32]u8 {
        var out: [32]u8 = undefined;
        d.final(&out);
        return out;
    }
};

/// `blocks.len` is a nonzero multiple of 64.
inline fn compress(state: *[8]u32, blocks: []const u8) void {
    if (has_asm and (arch == .x86_64 or arch == .aarch64)) {
        if (features().sha256) return compressCpu(state, blocks);
    }
    compressStd(state, blocks);
}

fn compressStd(state: *[8]u32, blocks: []const u8) void {
    var d = StdSha256.init(.{});
    d.s = state.*;
    d.update(blocks);
    state.* = d.s;
}

const compressCpu = if (arch == .aarch64) compressArm else compressShaNi;

const V4 = @Vector(4, u32);

/// One unaligned vector load. Copying the bytes out as an array first makes
/// the compiler assemble the vector one byte at a time.
inline fn load(comptime V: type, bytes: *const [16]u8) V {
    return @as(*align(1) const V, @ptrCast(bytes)).*;
}

const round_constants: [16]V4 = @bitCast([64]u32{
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
});

fn compressShaNi(state: *[8]u32, blocks: []const u8) void {
    const ni = struct {
        inline fn swap(v: V4) V4 {
            const order: V4 = .{ 0x00010203, 0x04050607, 0x08090a0b, 0x0c0d0e0f };
            return asm ("pshufb %[order], %[out]"
                : [out] "=x" (-> V4),
                : [_] "0" (v),
                  [order] "x" (order),
            );
        }
        inline fn rounds(a: V4, b: V4, wk: V4) V4 {
            return asm ("sha256rnds2 %[b], %[out]"
                : [out] "=x" (-> V4),
                : [_] "0" (a),
                  [b] "x" (b),
                  [_] "{xmm0}" (wk),
            );
        }
        /// The last three words of `c`, then the first of `d`.
        inline fn mid(c: V4, d: V4) V4 {
            return asm ("palignr $4, %[c], %[out]"
                : [out] "=x" (-> V4),
                : [_] "0" (d),
                  [c] "x" (c),
            );
        }
        inline fn msg1(a: V4, b: V4) V4 {
            return asm ("sha256msg1 %[b], %[out]"
                : [out] "=x" (-> V4),
                : [_] "0" (a),
                  [b] "x" (b),
            );
        }
        inline fn msg2(a: V4, b: V4) V4 {
            return asm ("sha256msg2 %[b], %[out]"
                : [out] "=x" (-> V4),
                : [_] "0" (a),
                  [b] "x" (b),
            );
        }
    };
    var abef: V4 = .{ state[5], state[4], state[1], state[0] };
    var cdgh: V4 = .{ state[7], state[6], state[3], state[2] };
    var at: usize = 0;
    while (at < blocks.len) : (at += 64) {
        const block = blocks[at..][0..64];
        const abef_in = abef;
        const cdgh_in = cdgh;
        var w: [4]V4 = undefined;
        inline for (0..16) |i| {
            const v = if (i < 4)
                ni.swap(load(V4, block[16 * i ..][0..16]))
            else next: {
                // w[i % 4] is W[i-4]; the three after it are W[i-3..i].
                const c = w[(i + 2) % 4];
                const d = w[(i + 3) % 4];
                break :next ni.msg2(ni.msg1(w[i % 4], w[(i + 1) % 4]) +% ni.mid(c, d), d);
            };
            w[i % 4] = v;
            const wk = v +% round_constants[i];
            cdgh = ni.rounds(cdgh, abef, wk);
            abef = ni.rounds(abef, cdgh, @shuffle(u32, wk, undefined, [4]i32{ 2, 3, 2, 3 }));
        }
        abef +%= abef_in;
        cdgh +%= cdgh_in;
    }
    state.* = .{ abef[3], abef[2], cdgh[3], cdgh[2], abef[1], abef[0], cdgh[1], cdgh[0] };
}

fn compressArm(state: *[8]u32, blocks: []const u8) void {
    const ce = struct {
        const ext = ".arch_extension sha2\n";
        inline fn hash(abcd: V4, efgh: V4, wk: V4) V4 {
            return asm (ext ++ "sha256h.4s %[out], %[efgh], %[wk]"
                : [out] "=w" (-> V4),
                : [_] "0" (abcd),
                  [efgh] "w" (efgh),
                  [wk] "w" (wk),
            );
        }
        inline fn hash2(efgh: V4, abcd: V4, wk: V4) V4 {
            return asm (ext ++ "sha256h2.4s %[out], %[abcd], %[wk]"
                : [out] "=w" (-> V4),
                : [_] "0" (efgh),
                  [abcd] "w" (abcd),
                  [wk] "w" (wk),
            );
        }
        inline fn su0(a: V4, b: V4) V4 {
            return asm (ext ++ "sha256su0.4s %[out], %[b]"
                : [out] "=w" (-> V4),
                : [_] "0" (a),
                  [b] "w" (b),
            );
        }
        inline fn su1(a: V4, c: V4, d: V4) V4 {
            return asm (ext ++ "sha256su1.4s %[out], %[c], %[d]"
                : [out] "=w" (-> V4),
                : [_] "0" (a),
                  [c] "w" (c),
                  [d] "w" (d),
            );
        }
    };
    var abcd: V4 = state[0..4].*;
    var efgh: V4 = state[4..8].*;
    var at: usize = 0;
    while (at < blocks.len) : (at += 64) {
        const block = blocks[at..][0..64];
        const abcd_in = abcd;
        const efgh_in = efgh;
        var w: [4]V4 = undefined;
        inline for (0..16) |i| {
            const v = if (i < 4)
                @byteSwap(load(V4, block[16 * i ..][0..16]))
            else
                ce.su1(ce.su0(w[i % 4], w[(i + 1) % 4]), w[(i + 2) % 4], w[(i + 3) % 4]);
            w[i % 4] = v;
            const wk = v +% round_constants[i];
            const before = abcd;
            abcd = ce.hash(abcd, efgh, wk);
            efgh = ce.hash2(efgh, before, wk);
        }
        abcd +%= abcd_in;
        efgh +%= efgh_in;
    }
    state[0..4].* = abcd;
    state[4..8].* = efgh;
}

// ---------------------------------------------------------------------------
// CRC-32
// ---------------------------------------------------------------------------

/// CRC-32/ISO-HDLC, the same value as `std.hash.Crc32.hash`.
pub fn crc32(bytes: []const u8) u32 {
    if (has_asm and (arch == .x86_64 or arch == .aarch64)) {
        if (bytes.len >= 16 and features().crc32) return crc32Cpu(bytes);
    }
    return StdCrc32.hash(bytes);
}

const crc32Cpu = if (arch == .aarch64) crc32Arm else crc32Clmul;

const V2 = @Vector(2, u64);

/// `x^n mod P`, bit-reflected and shifted by one: the multiplier that moves
/// a 64-bit half `n` bits along in a reflected carry-less fold.
fn foldBy(comptime n: usize) u64 {
    @setEvalBranchQuota(4 * n);
    var r: u32 = 0x8000_0000;
    for (0..n) |_| r = (r >> 1) ^ (r & 1) * 0xedb8_8320;
    return @as(u64, r) << 1;
}

/// Folds 64 bytes a step, then 16, then reduces 128 bits to 32 (Gopal et
/// al., "Fast CRC Computation for Generic Polynomials Using PCLMULQDQ").
/// Needs `bytes.len >= 16`.
fn crc32Clmul(bytes: []const u8) u32 {
    const op = struct {
        inline fn mul(a: V2, b: V2, comptime halves: []const u8) V2 {
            return asm ("pclmulqdq $" ++ halves ++ ", %[b], %[out]"
                : [out] "=x" (-> V2),
                : [_] "0" (a),
                  [b] "x" (b),
            );
        }
        inline fn fold(x: V2, by: V2) V2 {
            return mul(x, by, "0x00") ^ mul(x, by, "0x11");
        }
    };
    const by4: V2 = comptime .{ foldBy(4 * 128 + 32), foldBy(4 * 128 - 32) };
    const by1: V2 = comptime .{ foldBy(128 + 32), foldBy(128 - 32) };

    // The odd bytes go first, through the table, so the rest is whole blocks.
    const odd = bytes.len % 16;
    var head = StdCrc32.init();
    head.update(bytes[0..odd]);
    var rest = bytes[odd..];

    var x = load(V2, rest[0..16]) ^ V2{ head.crc, 0 };
    if (rest.len >= 64) {
        var lanes: [4]V2 = undefined;
        lanes[0] = x;
        inline for (1..4) |i| lanes[i] = load(V2, rest[16 * i ..][0..16]);
        rest = rest[64..];
        while (rest.len >= 64) : (rest = rest[64..]) {
            inline for (&lanes, 0..) |*lane, i|
                lane.* = op.fold(lane.*, by4) ^ load(V2, rest[16 * i ..][0..16]);
        }
        x = lanes[0];
        inline for (1..4) |i| x = op.fold(x, by1) ^ lanes[i];
    } else rest = rest[16..];
    while (rest.len != 0) : (rest = rest[16..]) x = op.fold(x, by1) ^ load(V2, rest[0..16]);

    const low32: V2 = .{ 0xffff_ffff, 0 };
    // 128 bits to 96, to 64, then a Barrett reduction to 32.
    x = op.mul(x, by1, "0x10") ^ V2{ x[1], 0 };
    const upper: V2 = .{ x[0] >> 32 | x[1] << 32, x[1] >> 32 };
    x = op.mul(x & low32, comptime .{ foldBy(64), 0 }, "0x00") ^ upper;
    const barrett: V2 = .{ 0x1_db71_0641, 0x1_f701_1641 };
    const q = op.mul(x & low32, barrett, "0x10");
    x ^= op.mul(q & low32, barrett, "0x00");
    return ~@as(u32, @truncate(x[0] >> 32));
}

fn crc32Arm(bytes: []const u8) u32 {
    var crc: u32 = 0xffff_ffff;
    var rest = bytes;
    while (rest.len >= 8) : (rest = rest[8..]) {
        crc = asm (
            \\.arch_extension crc
            \\crc32x %[out:w], %[crc:w], %[word]
            : [out] "=r" (-> u32),
            : [crc] "r" (crc),
              [word] "r" (std.mem.readInt(u64, rest[0..8], .little)),
        );
    }
    var tail = StdCrc32.init();
    tail.crc = crc;
    tail.update(rest);
    return tail.final();
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testBytes(buf: []u8, seed: u64) void {
    var prng = std.Random.DefaultPrng.init(seed);
    prng.random().bytes(buf);
}

/// Lengths around every block boundary, then a few large ones.
const test_lens = lens: {
    var out: [304]usize = undefined;
    for (out[0..301], 0..) |*len, i| len.* = i;
    out[301..].* = .{ 4096, 8192 + 13, 70_001 };
    break :lens out;
};

test "crc32 matches std at every length and alignment, on each path" {
    var buf: [70_001 + 16]u8 = undefined;
    testBytes(&buf, 1);
    for (test_lens) |len| for (0..16) |off| {
        const bytes = buf[off..][0..len];
        const want = StdCrc32.hash(bytes);
        try testing.expectEqual(want, crc32(bytes));
        if (len >= 16 and features().crc32) try testing.expectEqual(want, crc32Cpu(bytes));
    };
    try testing.expectEqual(@as(u32, 0xcbf43926), crc32("123456789"));
}

test "crc32 fold multipliers are the published ones" {
    try testing.expectEqual(@as(u64, 0x1_5444_2bd4), comptime foldBy(544));
    try testing.expectEqual(@as(u64, 0x1_c6e4_1596), comptime foldBy(480));
    try testing.expectEqual(@as(u64, 0x1_7519_97d0), comptime foldBy(160));
    try testing.expectEqual(@as(u64, 0x0_ccaa_009e), comptime foldBy(96));
    try testing.expectEqual(@as(u64, 0x1_63cd_6124), comptime foldBy(64));
}

test "sha256 matches std at every length and alignment" {
    var buf: [70_001 + 16]u8 = undefined;
    testBytes(&buf, 2);
    for (test_lens) |len| for ([_]usize{ 0, 1, 3, 8, 15 }) |off| {
        const bytes = buf[off..][0..len];
        var want: [32]u8 = undefined;
        var got: [32]u8 = undefined;
        StdSha256.hash(bytes, &want, .{});
        Sha256.hash(bytes, &got, .{});
        try testing.expectEqual(want, got);
    };
}

test "sha256 matches std for every split of an incremental update" {
    var buf: [300]u8 = undefined;
    testBytes(&buf, 3);
    var want: [32]u8 = undefined;
    StdSha256.hash(&buf, &want, .{});
    for (0..buf.len + 1) |a| {
        var two = Sha256.init(.{});
        two.update(buf[0..a]);
        two.update(buf[a..]);
        try testing.expectEqual(want, two.finalResult());
        var steps = Sha256.init(.{});
        var rest: []const u8 = &buf;
        while (rest.len != 0) {
            const n = @min(a + 1, rest.len);
            steps.update(rest[0..n]);
            rest = rest[n..];
            // A copy finalized midway leaves the running hash alone.
            var copy = steps;
            _ = copy.finalResult();
        }
        try testing.expectEqual(want, steps.finalResult());
    }
}

test "sha256 block functions agree: the CPU's and the portable one" {
    var buf: [64 * 9]u8 = undefined;
    testBytes(&buf, 4);
    for (1..10) |blocks| {
        var want = StdSha256.init(.{});
        want.update(buf[0 .. 64 * blocks]);
        var portable = Sha256.init(.{}).s;
        compressStd(&portable, buf[0 .. 64 * blocks]);
        try testing.expectEqual(want.s, portable);
        if (features().sha256) {
            var cpu = Sha256.init(.{}).s;
            compressCpu(&cpu, buf[0 .. 64 * blocks]);
            try testing.expectEqual(want.s, cpu);
        }
    }
}
