//! A keyed digest at the speed of the memory it reads: AEGIS-128 as a MAC, with
//! the CPU's AES instructions, chosen at run time.
//!
//! It is for comparing content with itself inside one process. The key is
//! random and never leaves the process, so nobody who changes the content can
//! aim for a collision, and a change passes with a probability around 2^-128.
//! Releases target the baseline CPU of each architecture, for which std would
//! compute AES in software. This module asks the running CPU and falls back to
//! keyed BLAKE3. Tags of different paths differ, so a process keeps to one.

const std = @import("std");
const builtin = @import("builtin");
const aegis = std.crypto.auth.aegis;
const Blake3 = std.crypto.hash.Blake3;

const arch = builtin.cpu.arch;
/// Neither the C backend nor the one of Debug builds takes this assembly.
/// build.zig runs the tests of its users in an LLVM build as well.
const has_asm = builtin.zig_backend == .stage2_llvm;

pub const Path = enum {
    /// AEGIS-128X2, two AES blocks per instruction: x86 VAES with AVX2.
    wide,
    /// AEGIS-128L: x86 AES-NI, or the AArch64 AES extension.
    narrow,
    /// BLAKE3, anywhere.
    portable,

    pub fn supported(self: Path) bool {
        return switch (self) {
            .portable => true,
            .narrow => has_asm and switch (arch) {
                .x86_64 => cpuid(1).ecx >> 25 & 1 == 1,
                .aarch64 => builtin.cpu.has(.aarch64, .aes) or
                    (builtin.os.tag == .linux and std.os.linux.getauxval(std.elf.AT.HWCAP) &
                        std.os.linux.HWCAP.AES != 0),
                else => false,
            },
            .wide => has_asm and arch == .x86_64 and blk: {
                const one = cpuid(1);
                // OSXSAVE and AVX, then the OS saving ymm, then AVX2 and VAES.
                if (cpuid(0).eax < 7 or one.ecx >> 27 & 3 != 3 or xgetbv() & 6 != 6)
                    break :blk false;
                const seven = cpuid(7);
                break :blk seven.ebx >> 5 & 1 == 1 and seven.ecx >> 9 & 1 == 1;
            },
        };
    }

    pub fn best() Path {
        for ([_]Path{ .wide, .narrow }) |path| if (path.supported()) return path;
        return .portable;
    }
};

pub const Mac = union(Path) {
    wide: Aegis(2),
    narrow: Aegis(1),
    portable: Blake3,

    pub const Tag = [16]u8;

    /// Copy the result for each message: setting one up costs far more.
    pub fn init(path: Path, key: *const [32]u8) Mac {
        return switch (path) {
            .wide => .{ .wide = .init(key[0..16]) },
            .narrow => .{ .narrow = .init(key[0..16]) },
            .portable => .{ .portable = .init(.{ .key = key.* }) },
        };
    }

    pub fn update(self: *Mac, bytes: []const u8) void {
        switch (self.*) {
            inline else => |*state| state.update(bytes),
        }
    }

    /// The tag so far. More can follow.
    pub fn tag(self: *const Mac) Tag {
        switch (self.*) {
            .portable => |*state| {
                var out: Tag = undefined;
                state.final(&out);
                return out;
            },
            inline else => |*state| return state.tag(),
        }
    }
};

/// `lanes` instances of AEGIS-128 side by side, eight AES blocks of state each.
fn Aegis(comptime lanes: comptime_int) type {
    const width = 16 * lanes;
    const rate = 2 * width;
    return struct {
        const Self = @This();
        const Std = if (lanes == 2) aegis.Aegis128X2Mac_128 else aegis.Aegis128LMac_128;
        const Block = @Vector(2 * lanes, u64);

        s: [8]Block,
        buf: [rate]u8 = undefined,
        used: usize = 0,
        len: u64 = 0,

        fn init(key: *const [16]u8) Self {
            const start = Std.init(key).state.blocks;
            var self = Self{ .s = undefined };
            for (&self.s, start) |*block, from| block.* = @bitCast(from.toBytes());
            return self;
        }

        fn update(self: *Self, bytes: []const u8) void {
            var rest = bytes;
            self.len += bytes.len;
            if (self.used != 0) {
                const n = @min(rate - self.used, rest.len);
                @memcpy(self.buf[self.used..][0..n], rest[0..n]);
                self.used += n;
                rest = rest[n..];
                if (self.used < rate) return;
                absorb(&self.s, &self.buf);
                self.used = 0;
            }
            const whole = rest.len - rest.len % rate;
            absorb(&self.s, rest[0..whole]);
            @memcpy(self.buf[0 .. rest.len - whole], rest[whole..]);
            self.used = rest.len - whole;
        }

        fn tag(self: *const Self) Mac.Tag {
            var s = self.s;
            if (self.used != 0) {
                var pad: [rate]u8 = @splat(0);
                @memcpy(pad[0..self.used], self.buf[0..self.used]);
                absorb(&s, &pad);
            }
            var out = close(&s, self.len * 8);
            if (lanes == 2) {
                // The lanes' own tags are absorbed into the first lane.
                const both = [2]Block{ .{ out[0], out[1], 0, 0 }, .{ out[2], out[3], 0, 0 } };
                absorb(&s, std.mem.asBytes(&both));
                out = close(&s, lanes);
            }
            return @bitCast([2]u64{ out[0], out[1] });
        }

        /// Seven rounds over the third block and `count`, then the sum of the
        /// first seven blocks.
        fn close(s: *[8]Block, count: u64) Block {
            var sizes: [2 * lanes]u64 = undefined;
            for (&sizes, 0..) |*size, i| size.* = if (i % 2 == 0) count else 128;
            const again: [14]Block = @splat(s[2] ^ @as(Block, sizes));
            absorb(s, std.mem.asBytes(&again));
            return s[0] ^ s[1] ^ s[2] ^ s[3] ^ s[4] ^ s[5] ^ s[6];
        }

        /// `bytes.len` is a multiple of `rate`.
        fn absorb(s: *[8]Block, bytes: []const u8) void {
            if (!has_asm) unreachable; // no `Path` leads here
            var rest = bytes;
            // Eight rounds bring every register back to where it started.
            const turns = rest.len / (8 * rate);
            if (turns != 0) {
                run(8, s, rest.ptr, turns);
                rest = rest[turns * 8 * rate ..];
            }
            while (rest.len != 0) : (rest = rest[rate..]) {
                run(1, s, rest.ptr, 1);
                // The one round left block i + 1 in the place of block i.
                const last = s[7];
                std.mem.copyBackwards(Block, s[1..], s[0..7]);
                s[0] = last;
            }
        }

        /// The register that holds a block of the state in a round. A round
        /// sends each block through AES with its successor as the round key.
        /// The result takes the block's register and is the successor.
        fn reg(round: usize, block: usize) usize {
            return (block + 8 - round) % 8;
        }

        fn line(comptime fmt: []const u8, comptime args: anytype) []const u8 {
            return std.fmt.comptimePrint(fmt ++ "\n", args);
        }

        /// `rounds` rounds over `rate` bytes each, `turns` times over.
        inline fn run(
            comptime rounds: comptime_int,
            s: *[8]Block,
            bytes: [*]const u8,
            turns: usize,
        ) void {
            var m = bytes;
            var n = turns;
            var at = s;
            switch (arch) {
                .x86_64 => asm volatile (x86(rounds)
                    : [m] "+r" (m),
                      [n] "+r" (n),
                    : [s] "r" (at),
                    : .{
                      .memory = true,
                      .cc = true,
                      .xmm0 = true,
                      .xmm1 = true,
                      .xmm2 = true,
                      .xmm3 = true,
                      .xmm4 = true,
                      .xmm5 = true,
                      .xmm6 = true,
                      .xmm7 = true,
                      .xmm8 = true,
                      .xmm9 = true,
                    }),
                .aarch64 => asm volatile (arm(rounds)
                    : [m] "+r" (m),
                      [n] "+r" (n),
                      [s] "+r" (at),
                    :
                    : .{
                      .memory = true,
                      .nzcv = true,
                      .v0 = true,
                      .v1 = true,
                      .v2 = true,
                      .v3 = true,
                      .v4 = true,
                      .v5 = true,
                      .v6 = true,
                      .v7 = true,
                      .v8 = true,
                      .v9 = true,
                      .v10 = true,
                    }),
                else => unreachable, // no `Path` leads here
            }
        }

        fn x86(comptime rounds: comptime_int) []const u8 {
            @setEvalBranchQuota(1_000_000);
            const wide = lanes == 2;
            const load = if (wide) "vmovdqu {d}(%[s]), %%ymm{d}" else "movdqu {d}(%[s]), %%xmm{d}";
            const store = if (wide) "vmovdqu %%ymm{d}, {d}(%[s])" else "movdqu %%xmm{d}, {d}(%[s])";
            var c: []const u8 = "";
            for (0..8) |i| c = c ++ line(load, .{ i * width, i });
            c = c ++ "1:\n";
            for (0..rounds) |r| {
                const at = r * rate;
                const first = reg(r, 0);
                const fourth = reg(r, 3);
                const last = reg(r, 7);
                if (wide) {
                    c = c ++ line("vpxor {d}(%[m]), %%ymm{d}, %%ymm8", .{ at, first });
                    for (0..7) |b| {
                        const v = reg(r, b);
                        const key = reg(r, b + 1);
                        c = c ++ line("vaesenc %%ymm{d}, %%ymm{d}, %%ymm{d}", .{ key, v, v });
                    }
                    c = c ++ line("vaesenc %%ymm8, %%ymm{d}, %%ymm{d}", .{ last, last });
                    const second = .{ at + width, fourth, fourth };
                    c = c ++ line("vpxor {d}(%[m]), %%ymm{d}, %%ymm{d}", second);
                } else {
                    c = c ++ line("movdqu {d}(%[m]), %%xmm8", .{at});
                    c = c ++ line("movdqu {d}(%[m]), %%xmm9", .{at + width});
                    c = c ++ line("pxor %%xmm{d}, %%xmm8", .{first});
                    for (0..7) |b| {
                        const key = reg(r, b + 1);
                        c = c ++ line("aesenc %%xmm{d}, %%xmm{d}", .{ key, reg(r, b) });
                    }
                    c = c ++ line("aesenc %%xmm8, %%xmm{d}", .{last});
                    c = c ++ line("pxor %%xmm9, %%xmm{d}", .{fourth});
                }
            }
            c = c ++ line("add ${d}, %[m]", .{rounds * rate}) ++ "dec %[n]\njnz 1b\n";
            for (0..8) |i| c = c ++ line(store, .{ i, i * width });
            return c ++ if (wide) "vzeroupper" else "";
        }

        fn arm(comptime rounds: comptime_int) []const u8 {
            @setEvalBranchQuota(1_000_000);
            var c: []const u8 =
                \\.arch_extension aes
                \\movi v10.16b, #0
                \\ld1 {v0.16b-v3.16b}, [%[s]], #64
                \\ld1 {v4.16b-v7.16b}, [%[s]]
                \\1:
                \\
            ;
            for (0..rounds) |r| {
                const fourth = reg(r, 3);
                c = c ++ "ldp q8, q9, [%[m]], #32\n";
                c = c ++ line("eor v8.16b, v8.16b, v{d}.16b", .{reg(r, 0)});
                for (0..8) |b| {
                    const v = reg(r, b);
                    const key = if (b == 7) 8 else reg(r, b + 1);
                    c = c ++ line("aese v{d}.16b, v10.16b", .{v});
                    c = c ++ line("aesmc v{d}.16b, v{d}.16b", .{ v, v });
                    c = c ++ line("eor v{d}.16b, v{d}.16b, v{d}.16b", .{ v, v, key });
                }
                c = c ++ line("eor v{d}.16b, v{d}.16b, v9.16b", .{ fourth, fourth });
            }
            return c ++
                \\subs %[n], %[n], #1
                \\b.ne 1b
                \\st1 {v4.16b-v7.16b}, [%[s]]
                \\sub %[s], %[s], #64
                \\st1 {v0.16b-v3.16b}, [%[s]]
            ;
        }
    };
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

/// The register states the OS saves.
fn xgetbv() u32 {
    return asm volatile ("xgetbv"
        : [_] "={eax}" (-> u32),
        : [_] "{ecx}" (@as(u32, 0)),
        : .{ .edx = true });
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "every path is the standard algorithm, however the input is cut" {
    var bytes: [5000]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i *% 167 +% (i >> 8));
    const key: [32]u8 = bytes[77..][0..32].*;
    for (std.enums.values(Path)) |path| {
        if (!path.supported()) continue;
        const lens = [_]usize{ 0, 1, 15, 31, 32, 33, 64, 65, 255, 256, 511, 512, 513, 1100, 4999 };
        for (lens) |len| {
            const input = bytes[1..][0..len]; // not aligned
            var want: Mac.Tag = undefined;
            switch (path) {
                .wide => aegis.Aegis128X2Mac_128.create(&want, input, key[0..16]),
                .narrow => aegis.Aegis128LMac_128.create(&want, input, key[0..16]),
                .portable => Blake3.hash(input, &want, .{ .key = key }),
            }
            const start = Mac.init(path, &key);
            var whole = start;
            whole.update(input);
            try std.testing.expectEqual(want, whole.tag());
            for ([_]usize{ 1, 7, 32, 100, 700 }) |step| {
                var parts = start;
                var at: usize = 0;
                while (at < len) : (at += step) {
                    parts.update(input[at..@min(len, at + step)]);
                    _ = parts.tag(); // asking does not disturb it
                }
                try std.testing.expectEqual(want, parts.tag());
            }
        }
    }
}

test "every bit of the input counts" {
    const key: [32]u8 = @splat(9);
    for (std.enums.values(Path)) |path| {
        if (!path.supported()) continue;
        var bytes: [1200]u8 = @splat(0x33);
        const start = Mac.init(path, &key);
        var mac = start;
        mac.update(&bytes);
        const want = mac.tag();
        for (0..bytes.len * 8) |bit| {
            const mask = @as(u8, 1) << @intCast(bit % 8);
            bytes[bit / 8] ^= mask;
            defer bytes[bit / 8] ^= mask;
            var other = start;
            other.update(&bytes);
            try std.testing.expect(!std.mem.eql(u8, &want, &other.tag()));
        }
    }
}
