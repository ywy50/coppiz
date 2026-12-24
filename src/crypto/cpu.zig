//! What the running CPU can do beyond the baseline the binary is built for.

const std = @import("std");
const builtin = @import("builtin");

const arch = builtin.cpu.arch;
/// The C backend cannot pass vectors to inline assembly.
pub const has_asm = builtin.zig_backend != .stage2_c;
/// Whether this build has code for `Features.sha256` and `Features.crc32`.
pub const has_sha256 = has_asm and builds(.{ .sha, .ssse3, .sse4_1 });
pub const has_crc32 = has_asm and builds(.{.pclmul});

/// Zig's own x86-64 backend, which Debug builds use, assembles an instruction
/// only if the target has it, and a module it builds for a richer CPU than the
/// rest crashes. A named target is a baseline CPU, so there a Debug build takes
/// the portable code.
fn builds(comptime wanted: anytype) bool {
    return arch != .x86_64 or builtin.zig_backend == .stage2_llvm or
        std.Target.x86.featureSetHasAll(builtin.cpu.features, wanted);
}

pub const Features = packed struct(u8) {
    /// x86 SHA-NI with SSSE3 and SSE4.1, or the AArch64 SHA-256 extension.
    sha256: bool = false,
    /// x86 PCLMULQDQ, or the AArch64 CRC-32 extension.
    crc32: bool = false,
    /// x86 BMI1, BMI2 and AVX2, with ymm state saved by the OS.
    bmi2: bool = false,
    /// `bmi2`, AVX-512 F, DQ, CD, BW, VL, IFMA and VBMI2, and VPCLMULQDQ, with
    /// zmm state saved.
    ifma: bool = false,
    _: u3 = 0,
    probed: bool = true,
};

/// Racing first callers probe twice and store the same byte.
var cached: std.atomic.Value(u8) = .init(0);

pub inline fn features() Features {
    const known = cached.load(.monotonic);
    return if (known != 0) @bitCast(known) else probe();
}

/// CPUID traps under virtualization, so its answer is kept.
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
            const seven = cpuid(7);
            var found: Features = .{
                .sha256 = has_sha256 and hasAll(one.ecx, &.{ 9, 19 }) and
                    hasAll(seven.ebx, &.{29}),
                .crc32 = has_crc32 and hasAll(one.ecx, &.{1}),
            };
            if (hasAll(one.ecx, &.{27})) { // OSXSAVE, so XGETBV works
                const saved = xgetbv();
                // The features build.zig gives these copies of the kernel.
                const bmi2 = comptime builds(.{ .bmi, .bmi2, .avx2 });
                const ifma = comptime builds(.{ .avx512f, .avx512dq, .avx512cd, .avx512bw }) and
                    builds(.{ .avx512vl, .avx512ifma, .avx512vbmi2, .vpclmulqdq });
                found.bmi2 = bmi2 and hasAll(saved, &.{ 1, 2 }) and
                    hasAll(one.ecx, &.{28}) and hasAll(seven.ebx, &.{ 3, 5, 8 });
                found.ifma = ifma and found.bmi2 and hasAll(saved, &.{ 5, 6, 7 }) and
                    hasAll(seven.ebx, &.{ 16, 17, 21, 28, 30, 31 }) and
                    hasAll(seven.ecx, &.{ 6, 10 });
            }
            return found;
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

fn hasAll(register: u32, comptime bits: []const u5) bool {
    comptime var wanted: u32 = 0;
    inline for (bits) |bit| wanted |= 1 << bit;
    return register & wanted == wanted;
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
