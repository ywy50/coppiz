//! Eight signatures at a time with AVX-512 IFMA (x86_64: Zen 4, Ice Lake and
//! newer), chosen at run time by `supported`. `edwards.zig` is the portable
//! route and the reference these kernels are tested against. Like it, this is
//! VARIABLE TIME and only for public data.
//!
//! Releases target the baseline CPU, for which the compiler emits no 512-bit
//! code, so the kernels are inline assembly. Their text is generated at
//! compile time by the short emitters below.
//!
//! Bounds. A field element is five 51-bit limbs per lane, and the multiply
//! instructions read only the low 52 bits of a limb, so every factor must
//! have limbs below 2^52. A *raw* product, before `carry`, has limbs of at
//! most 267 * 2^52 < 2^60.1 (its largest column sums 1 low half and 19 times
//! 4 low and 5 doubled high halves). Differences add 1024p, whose limbs are at
//! least 2^61 - 2^15, so nothing goes negative, and twice a raw product plus
//! that stays below 2^63. `carry` of such a value adds at most 19 * 2^12 to a
//! 51-bit limb: below 2^51 + 2^17, hence *tight*, and again a valid factor.

const std = @import("std");
const builtin = @import("builtin");
const edwards = @import("edwards.zig");

/// The self-hosted backend's assembler has no AVX-512, so a plain Debug build
/// takes the portable route; build.zig tests these kernels through LLVM.
pub const compiled = builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm;

/// One 64-bit word for each of the eight lanes.
pub const Lanes = [8]u64;
/// Eight field elements, limb by limb.
pub const Fe8 = [5]Lanes;

pub var support: std.atomic.Value(u8) = .init(0);

/// Whether this CPU and OS run the kernels. CPUID traps under virtualization,
/// so the answer is kept.
pub inline fn supported() bool {
    if (!compiled) return false;
    const known = support.load(.monotonic);
    if (known != 0) return known == 2;
    const yes = detect();
    support.store(if (yes) 2 else 1, .monotonic);
    return yes;
}

fn cpuid(leaf: u32) [3]u32 {
    var a: u32 = undefined;
    var b: u32 = undefined;
    var c: u32 = undefined;
    var d: u32 = undefined;
    asm volatile ("cpuid"
        : [a] "={eax}" (a),
          [b] "={ebx}" (b),
          [c] "={ecx}" (c),
          [d] "={edx}" (d),
        : [l] "{eax}" (leaf),
          [s] "{ecx}" (@as(u32, 0)),
    );
    return .{ a, b, c };
}

fn detect() bool {
    if (cpuid(0)[0] < 7) return false;
    if (cpuid(1)[2] >> 27 & 1 == 0) return false; // OSXSAVE: XGETBV works
    const xcr0 = asm volatile ("xgetbv"
        : [r] "={eax}" (-> u32),
        : [i] "{ecx}" (@as(u32, 0)),
        : .{ .edx = true });
    if (xcr0 & 0xe6 != 0xe6) return false; // the OS saves all of zmm and k
    const leaf7 = cpuid(7);
    // AVX-512 F, DQ, IFMA and BW; then VBMI for byte permutes and VBMI2 for
    // the 64-bit funnel shift.
    const ebx = 1 << 16 | 1 << 17 | 1 << 21 | 1 << 30;
    const ecx = 1 << 1 | 1 << 6;
    return leaf7[1] & ebx == ebx and leaf7[2] & ecx == ecx;
}

/// Everything one run of `addEntries` touches, behind one pointer.
pub const Work = extern struct {
    /// Eight points. X, Y and Z are raw products, T is tight.
    x: Fe8 align(64),
    y: Fe8,
    z: Fe8,
    t: Fe8,
    // Intermediate values of a step.
    f: Fe8,
    g: Fe8,
    s: Fe8,
    address: Lanes,
    /// The table row each lane reads next, for the even and the odd steps.
    row: [2]Lanes,
    /// Bytes from a row to the next one of the same parity.
    stride: u64,
    /// The signed table index each lane adds at each step.
    digit: [128][8]i8,

    /// Puts every lane at the identity.
    pub fn reset(w: *Work) void {
        w.x = @splat(@splat(0));
        w.y = one8;
        w.z = one8;
        w.t = @splat(@splat(0));
    }

    /// One lane's point, once X, Y and Z are tight.
    pub fn point(w: *const Work, i: usize) edwards.Point {
        return .{
            .x = laneOf(&w.x, i),
            .y = laneOf(&w.y, i),
            .z = laneOf(&w.z, i),
            .t = laneOf(&w.t, i),
        };
    }
};

const one8: Fe8 = .{@as(Lanes, @splat(1))} ++ @as([4]Lanes, @splat(@splat(0)));

const Constants = extern struct {
    mask: u64 = edwards.mask51,
    nineteen: u64 = 19,
    /// 1024p: limb 0, then the others.
    bias0: u64 = 1024 * (edwards.mask51 - 18),
    bias1: u64 = 1024 * edwards.mask51,
    /// 2048p, for a difference whose subtrahend is a sum of two products.
    big0: u64 = 2048 * (edwards.mask51 - 18),
    big1: u64 = 2048 * edwards.mask51,
    /// 2p, the largest multiple with 52-bit limbs: limb 0, then the others.
    twice0: u64 = 2 * (edwards.mask51 - 18),
    twice1: u64 = 2 * edwards.mask51,
    entry_size: u64 = @sizeOf(edwards.Niels),
};
const constants: Constants = .{};

// Register numbers. `mulRaw` writes only `raw` and `spare`; `carry` writes
// only its operand, `top` and `tmp`; `sub` only its result and `tmp`.
const Regs = [5]u8;
const left: Regs = .{ 0, 1, 2, 3, 4 };
const right: Regs = .{ 5, 6, 7, 8, 9 };
const raw: Regs = .{ 10, 11, 12, 13, 14 };
const spare: Regs = .{ 15, 16, 17, 18, 19 };
const kept: Regs = .{ 20, 21, 22, 23, 28 };
const even_row = 24;
const odd_row = 25;
const top = 26;
const tmp = 27;
const nineteen = 30;
const mask = 31;

/// One instruction, with each `#` replaced by the next zmm register.
fn ins(comptime format: []const u8, comptime regs: anytype) []const u8 {
    comptime {
        var out: []const u8 = "";
        var used = 0;
        var start = 0;
        for (format, 0..) |c, at| if (c == '#') {
            out = out ++ format[start..at] ++ std.fmt.comptimePrint("%%zmm{d}", .{regs[used]});
            used += 1;
            start = at + 1;
        };
        return out ++ format[start..] ++ "\n";
    }
}

fn mem(comptime base: []const u8, comptime offset: usize) []const u8 {
    return std.fmt.comptimePrint("{d}({s})", .{ offset, base });
}

fn work(comptime name: []const u8) []const u8 {
    return mem("%[w]", @offsetOf(Work, name));
}

fn constant(comptime name: []const u8) []const u8 {
    return mem("%[c]", @offsetOf(Constants, name));
}

fn loadFrom(comptime to: Regs, comptime base: []const u8, comptime offset: usize) []const u8 {
    comptime {
        var s: []const u8 = "";
        for (to, 0..) |r, i|
            s = s ++ ins("vmovdqu64 " ++ mem(base, offset + 64 * i) ++ ", #", .{r});
        return s;
    }
}

fn storeTo(comptime base: []const u8, comptime offset: usize, comptime from: Regs) []const u8 {
    comptime {
        var s: []const u8 = "";
        for (from, 0..) |r, i| s = s ++ ins("vmovdqu64 #, " ++ mem(base, offset + 64 * i), .{r});
        return s;
    }
}

fn load(comptime to: Regs, comptime name: []const u8) []const u8 {
    return loadFrom(to, "%[w]", @offsetOf(Work, name));
}

fn store(comptime name: []const u8, comptime from: Regs) []const u8 {
    return storeTo("%[w]", @offsetOf(Work, name), from);
}

const load_constants = blk: {
    var s: []const u8 = "";
    for (.{ mask, nineteen }, .{ "mask", "nineteen" }) |r, name|
        s = s ++ ins("vpbroadcastq " ++ constant(name) ++ ", #", .{r});
    break :blk s;
};

fn move(comptime to: Regs, comptime from: Regs) []const u8 {
    comptime {
        var s: []const u8 = "";
        for (to, from) |r, x| s = s ++ ins("vmovdqa64 #, #", .{ x, r });
        return s;
    }
}

fn add(comptime to: Regs, comptime a: Regs, comptime b: Regs) []const u8 {
    comptime {
        var s: []const u8 = "";
        for (to, a, b) |r, x, y| s = s ++ ins("vpaddq #, #, #", .{ y, x, r });
        return s;
    }
}

/// a - b + 1024p. The difference may wrap, the sum cannot.
fn sub(comptime to: Regs, comptime a: Regs, comptime b: Regs) []const u8 {
    return subWith(.{ "bias0", "bias1" }, to, a, b);
}

fn subWith(
    comptime bias: [2][]const u8,
    comptime to: Regs,
    comptime a: Regs,
    comptime b: Regs,
) []const u8 {
    comptime {
        var s: []const u8 = "";
        for (to, a, b, 0..) |r, x, y, i| s = s ++
            ins("vpsubq #, #, #", .{ y, x, tmp }) ++
            ins("vpaddq " ++ constant(bias[@min(i, 1)]) ++ "{1to8}, #, #", .{ tmp, r });
        return s;
    }
}

/// a * b, not yet carried, in `raw`.
fn mulRaw(comptime a: Regs, comptime b: Regs) []const u8 {
    comptime {
        const column = raw ++ spare;
        var s: []const u8 = "";
        for (column) |r| s = s ++ ins("vpxorq #, #, #", .{ r, r, r });
        // A 104-bit product splits at bit 52, one above the limb size, so the
        // high halves count double in the next column.
        for (a, 0..) |x, i| for (b, 0..) |y, j| {
            s = s ++ ins("vpmadd52huq #, #, #", .{ y, x, column[i + j + 1] });
        };
        for (column[1..]) |r| s = s ++ ins("vpaddq #, #, #", .{ r, r, r });
        for (a, 0..) |x, i| for (b, 0..) |y, j| {
            s = s ++ ins("vpmadd52luq #, #, #", .{ y, x, column[i + j] });
        };
        for (raw, spare) |lo, hi| s = s ++
            ins("vpmullq #, #, #", .{ nineteen, hi, hi }) ++
            ins("vpaddq #, #, #", .{ hi, lo, lo });
        return s;
    }
}

/// One carry out of every limb at once.
fn carry(comptime r: Regs) []const u8 {
    comptime {
        var s: []const u8 = ins("vpsrlq $51, #, #", .{ r[4], top }) ++
            ins("vpandq #, #, #", .{ mask, r[4], r[4] });
        for (.{ 3, 2, 1, 0 }) |i| s = s ++
            ins("vpsrlq $51, #, #", .{ r[i], tmp }) ++
            ins("vpandq #, #, #", .{ mask, r[i], r[i] }) ++
            ins("vpaddq #, #, #", .{ tmp, r[i + 1], r[i + 1] });
        return s ++ ins("vpmadd52luq #, #, #", .{ nineteen, top, r[0] });
    }
}

/// The carry rippling from limb 0 to limb 4, whose own carry is left in place.
fn ripple(comptime r: Regs) []const u8 {
    comptime {
        var s: []const u8 = "";
        for (0..4) |i| s = s ++
            ins("vpsrlq $51, #, #", .{ r[i], tmp }) ++
            ins("vpandq #, #, #", .{ mask, r[i], r[i] }) ++
            ins("vpaddq #, #, #", .{ tmp, r[i + 1], r[i + 1] });
        return s;
    }
}

const address_regs = [8][]const u8{
    "%%rax", "%%rcx", "%%rdx", "%%rsi", "%%r8", "%%r9", "%%r10", "%%r11",
};

/// One coordinate of the eight addressed entries as four registers of words.
fn gather(comptime to: [4]u8, comptime t: [4]u8, comptime name: []const u8) []const u8 {
    comptime {
        const offset = @offsetOf(edwards.Niels, name);
        var s: []const u8 = "";
        for ([4][2]u8{ .{ 0, 2 }, .{ 1, 3 }, .{ 4, 6 }, .{ 5, 7 } }, to) |lane, r| s = s ++
            std.fmt.comptimePrint("vmovdqu64 {s}, %%ymm{d}\n", .{
                mem(address_regs[lane[0]], offset), r,
            }) ++
            ins("vinserti64x4 $1, " ++ mem(address_regs[lane[1]], offset) ++ ", #, #", .{ r, r });
        return s ++
            ins("vpunpcklqdq #, #, #", .{ to[1], to[0], t[0] }) ++
            ins("vpunpckhqdq #, #, #", .{ to[1], to[0], t[1] }) ++
            ins("vpunpcklqdq #, #, #", .{ to[3], to[2], t[2] }) ++
            ins("vpunpckhqdq #, #, #", .{ to[3], to[2], t[3] }) ++
            ins("vshufi64x2 $0x88, #, #, #", .{ t[2], t[0], to[0] }) ++
            ins("vshufi64x2 $0x88, #, #, #", .{ t[3], t[1], to[1] }) ++
            ins("vshufi64x2 $0xdd, #, #, #", .{ t[2], t[0], to[2] }) ++
            ins("vshufi64x2 $0xdd, #, #, #", .{ t[3], t[1], to[3] });
    }
}

/// Four 64-bit words to five limbs. `to` may start with the registers of `w`.
fn unpack(comptime to: Regs, comptime w: [4]u8) []const u8 {
    comptime {
        var s: []const u8 = ins("vpsrlq $12, #, #", .{ w[3], to[4] }) ++
            ins("vpshrdq $25, #, #, #", .{ w[3], w[2], to[3] }) ++
            ins("vpshrdq $38, #, #, #", .{ w[2], w[1], to[2] }) ++
            ins("vpshrdq $51, #, #, #", .{ w[1], w[0], to[1] }) ++
            ins("vpandq #, #, #", .{ mask, w[0], to[0] });
        for (to[1..4]) |r| s = s ++ ins("vpandq #, #, #", .{ mask, r, r });
        return s;
    }
}

/// The mixed addition of `edwards.zig`, once per step, in completed form.
const step_text = blk: {
    @setEvalBranchQuota(2_000_000);
    // Entry addresses are row + |digit| * entry_size; k1 marks minus signs.
    // The clobber list cannot name k1, so r12 keeps the caller's.
    var s: []const u8 = "kmovq %%k1, %%r12\n" ++ load_constants ++
        ins("vmovdqu64 " ++ mem("%[w]", @offsetOf(Work, "row")) ++ ", #", .{even_row}) ++
        ins("vmovdqu64 " ++ mem("%[w]", @offsetOf(Work, "row") + 64) ++ ", #", .{odd_row}) ++
        "1:\n" ++
        ins(std.fmt.comptimePrint("vpmovsxbq {d}(%[w],%%rdi), #", .{
            @offsetOf(Work, "digit"),
        }), .{0}) ++
        ins("vpmovq2m #, %%k1", .{0}) ++
        ins("vpabsq #, #", .{ 0, 0 }) ++
        ins("vpmuludq " ++ constant("entry_size") ++ "{1to8}, #, #", .{ 0, 0 }) ++
        ins("vpaddq #, #, #", .{ even_row, 0, 0 }) ++
        ins("vmovdqu64 #, " ++ work("address"), .{0}) ++
        ins("vpaddq " ++ work("stride") ++ "{1to8}, #, #", .{ even_row, tmp }) ++
        ins("vmovdqa64 #, #", .{ odd_row, even_row }) ++
        ins("vmovdqa64 #, #", .{ tmp, odd_row });
    for (address_regs, 0..) |r, lane|
        s = s ++ "movq " ++ mem("%[w]", @offsetOf(Work, "address") + 8 * lane) ++ ", " ++ r ++ "\n";
    // C = T * t2d, t2d negated with the digit. G = 2Z + C, F = 2Z - C.
    s = s ++ gather(raw[0..4].*, spare[0..4].*, "t2d") ++ unpack(right, raw[0..4].*) ++
        ins("vpbroadcastq " ++ constant("twice0") ++ ", #", .{raw[0]}) ++
        ins("vpbroadcastq " ++ constant("twice1") ++ ", #", .{raw[1]});
    for (right, 0..) |r, i|
        s = s ++ ins("vpsubq #, #, #{%%k1}", .{ r, raw[@min(i, 1)], r });
    s = s ++ load(left, "t") ++ mulRaw(left, right) ++
        load(left, "z") ++ add(left, left, left) ++ sub(right, left, raw) ++ add(left, left, raw) ++
        carry(right) ++ carry(left) ++ store("f", right) ++ store("g", left);
    // A = (Y - X) * ym and B = (Y + X) * yp; a minus sign trades yp and ym.
    s = s ++ load(raw, "y") ++ load(spare, "x") ++ sub(left, raw, spare) ++ add(raw, raw, spare) ++
        carry(left) ++ carry(raw) ++ store("s", raw) ++
        gather(.{ 10, 11, 12, 13 }, .{ 5, 6, 7, 8 }, "yp") ++
        gather(.{ 14, 15, 16, 17 }, .{ 5, 6, 7, 8 }, "ym");
    for (0..4) |i| s = s ++
        ins("vpblendmq #, #, #{%%k1}", .{ 10 + i, 14 + i, 5 + i }) ++
        ins("vpblendmq #, #, #{%%k1}", .{ 14 + i, 10 + i, 10 + i });
    s = s ++ unpack(right, .{ 5, 6, 7, 8 }) ++ unpack(kept, .{ 10, 11, 12, 13 }) ++
        mulRaw(left, right) ++ move(right, raw) ++ load(left, "s") ++ mulRaw(left, kept) ++
        // E = B - A and H = B + A, then the four products of the completed
        // form with E in left, H in right and F in kept.
        sub(left, raw, right) ++ add(right, raw, right) ++ carry(left) ++ carry(right) ++
        load(kept, "f") ++
        mulRaw(left, right) ++ carry(raw) ++ store("t", raw) ++
        mulRaw(left, kept) ++ store("x", raw) ++
        load(left, "g") ++ mulRaw(left, right) ++ store("y", raw) ++
        mulRaw(left, kept) ++ store("z", raw);
    break :blk s ++ "addq $8, %%rdi\ncmpq %[end], %%rdi\njne 1b\nkmovq %%r12, %%k1\nvzeroupper\n";
};

/// One doubling of each lane's point, in completed form as `edwards.double`.
/// X, Y and Z may be raw; they come out raw, and T tight when `with_t`.
fn doubleText(comptime with_t: bool) []const u8 {
    comptime {
        @setEvalBranchQuota(2_000_000);
        // Bounds: squares of tight values are raw; 2zz + xx - yy + 1024p and
        // yy - xx + 1024p stay below 2^62.3, ss - (xx + yy) + 2048p below
        // 2^62.5; carry takes any of them to tight.
        var s: []const u8 = load(left, "x") ++ carry(left) ++ load(right, "y") ++ carry(right) ++
            add(kept, left, right) ++ carry(kept) ++
            mulRaw(left, left) ++ store("f", raw) ++
            mulRaw(right, right) ++ store("g", raw) ++
            mulRaw(kept, kept) ++ store("s", raw) ++
            load(left, "z") ++ carry(left) ++ mulRaw(left, left);
        // raw = zz. F = 2zz + xx - yy, G = yy - xx, H = yy + xx, E = ss - H.
        s = s ++ load(spare, "f") ++ load(left, "g") ++
            add(right, raw, raw) ++ add(right, right, spare) ++ sub(right, right, left) ++
            sub(kept, left, spare) ++ add(left, left, spare) ++
            load(raw, "s") ++ subWith(.{ "big0", "big1" }, raw, raw, left) ++
            carry(right) ++ carry(kept) ++ carry(left) ++ carry(raw) ++ store("f", raw);
        // E in memory, F in right, G in kept, H in left.
        s = s ++ mulRaw(kept, left) ++ store("y", raw) ++
            mulRaw(right, kept) ++ store("z", raw) ++
            load(kept, "f") ++ mulRaw(kept, right) ++ store("x", raw);
        if (with_t) s = s ++ mulRaw(kept, left) ++ carry(raw) ++ store("t", raw);
        return s;
    }
}

/// Doubles each lane's point n times.
pub fn double(w: *Work, n: usize) void {
    if (comptime !compiled) unreachable;
    std.debug.assert(n > 0);
    const text = comptime load_constants ++ "testq %%rcx, %%rcx\njz 2f\n1:\n" ++
        doubleText(false) ++ "decq %%rcx\njnz 1b\n2:\n" ++ doubleText(true) ++ "vzeroupper\n";
    _ = asm volatile (text
        : [_] "={rcx}" (-> usize),
        : [w] "r" (w),
          [c] "r" (&constants),
          [_] "{rcx}" (n - 1),
        : clobbers);
}

/// Lane i ^ m, for the three rounds of `fold`, and 2d broadcast.
const fold_constants: extern struct {
    lanes: [3][8]u64 = blk: {
        var r: [3][8]u64 = undefined;
        for (&r, 0..) |*row, round| for (row, 0..) |*x, lane| {
            x.* = lane ^ (1 << round);
        };
        break :blk r;
    },
    d2: [5]u64 = edwards.d2,
} = .{};

/// Each lane adds the point of lane i ^ m: the full addition of `edwards`,
/// with (Y - X), (Y + X), T and Z of the other lane by permutation.
fn foldText(comptime round: usize) []const u8 {
    comptime {
        @setEvalBranchQuota(2_000_000);
        const perm = 29;
        const f = struct {
            fn permute(comptime to: Regs, comptime from: Regs) []const u8 {
                var t: []const u8 = "";
                for (to, from) |r, x| t = t ++ ins("vpermq #, #, #", .{ x, perm, r });
                return t;
            }
        };
        var s: []const u8 = ins(std.fmt.comptimePrint("vmovdqu64 {d}(%[f]), #", .{
            64 * round,
        }), .{perm}) ++
            load(left, "x") ++ carry(left) ++ load(right, "y") ++ carry(right) ++
            sub(kept, right, left) ++ carry(kept) ++ add(left, right, left) ++ carry(left) ++
            store("s", left) ++
            // A = (Y - X)(Y' - X'), then B = (Y + X)(Y' + X').
            f.permute(right, kept) ++ mulRaw(kept, right) ++ store("f", raw) ++
            load(left, "s") ++ f.permute(right, left) ++ mulRaw(left, right) ++
            load(spare, "f") ++ sub(left, raw, spare) ++ add(right, raw, spare) ++
            carry(left) ++ carry(right) ++ store("f", left) ++ store("g", right) ++
            // C = T T' 2d, D = 2 Z Z'; F = D - C, G = D + C.
            load(left, "t") ++ f.permute(right, left) ++ mulRaw(left, right) ++ carry(raw) ++
            move(left, raw);
        for (right, 0..) |r, i| s = s ++
            ins(std.fmt.comptimePrint("vpbroadcastq {d}(%[f]), #", .{
                @offsetOf(@TypeOf(fold_constants), "d2") + 8 * i,
            }), .{r});
        s = s ++ mulRaw(left, right) ++ store("s", raw) ++
            load(left, "z") ++ carry(left) ++ f.permute(right, left) ++ mulRaw(left, right) ++
            add(raw, raw, raw) ++ load(spare, "s") ++ sub(left, raw, spare) ++
            add(right, raw, spare) ++ carry(left) ++ carry(right) ++
            // E in f, H in g, F in left, G in right.
            load(kept, "f") ++ mulRaw(kept, left) ++ store("x", raw) ++
            mulRaw(left, right) ++ store("z", raw) ++
            load(left, "g") ++ mulRaw(right, left) ++ store("y", raw) ++
            mulRaw(kept, left) ++ carry(raw) ++ store("t", raw);
        return s;
    }
}

/// Sums the points of each aligned block of `width` lanes (2, 4 or 8) into
/// every lane of the block. X, Y and Z may be raw; T is tight.
pub fn fold(w: *Work, width: usize) void {
    if (comptime !compiled) unreachable;
    const texts = comptime blk: {
        var t: [3][]const u8 = undefined;
        for (&t, 0..) |*x, round| x.* = load_constants ++ foldText(round) ++ "vzeroupper\n";
        break :blk t;
    };
    inline for (texts, 0..) |text, round| {
        if (width > 1 << round) asm volatile (text
            :
            : [w] "r" (w),
              [c] "r" (&constants),
              [f] "r" (&fold_constants),
            : clobbers);
    }
}

const clobbers: std.lang.assembly.Clobbers = .{
    // zig fmt: off
    .zmm0 = true, .zmm1 = true, .zmm2 = true, .zmm3 = true, .zmm4 = true, .zmm5 = true,
    .zmm6 = true, .zmm7 = true, .zmm8 = true, .zmm9 = true, .zmm10 = true, .zmm11 = true,
    .zmm12 = true, .zmm13 = true, .zmm14 = true, .zmm15 = true, .zmm16 = true, .zmm17 = true,
    .zmm18 = true, .zmm19 = true, .zmm20 = true, .zmm21 = true, .zmm22 = true, .zmm23 = true,
    .zmm24 = true, .zmm25 = true, .zmm26 = true, .zmm27 = true, .zmm28 = true, .zmm29 = true,
    .zmm30 = true, .zmm31 = true, .memory = true, .cc = true,
    // zig fmt: on
};

/// Adds, in each lane, the table entry each of the first `steps` digits
/// selects. Every address read is `row + stride * (step / 2)` plus at most 128
/// entries; the caller vouches for those rows.
pub fn addEntries(w: *Work, steps: usize) void {
    addEntriesFrom(w, 0, steps);
}

/// `addEntries` for the digits of steps `first` to `first + steps - 1`.
pub fn addEntriesFrom(w: *Work, first: usize, steps: usize) void {
    if (comptime !compiled) unreachable;
    std.debug.assert(steps > 0 and first + steps <= w.digit.len);
    comptime var c = clobbers;
    inline for (.{ "rax", "rcx", "rdx", "rsi", "r8", "r9", "r10", "r11", "r12" }) |r|
        @field(c, r) = true;
    _ = asm volatile (step_text
        : [_] "={rdi}" (-> usize),
        : [w] "r" (w),
          [c] "r" (&constants),
          [end] "r" (8 * (first + steps)),
          [_] "{rdi}" (8 * first),
        : c);
}

/// The byte permutations and qword selections of `loadDigits`.
const digit_constants: extern struct {
    /// Lane bytes in step order: s0 k0 s1 k1 ... from s0..s31 k0..k31.
    steps: [64]u8 = blk: {
        var b: [64]u8 = undefined;
        for (&b, 0..) |*x, i| x.* = @intCast(i / 2 + if (i % 2 == 1) 32 else 0);
        break :blk b;
    },
    /// Within 64 bytes, from eight words of one lane each to eight of one
    /// step each.
    lanes: [64]u8 = blk: {
        var b: [64]u8 = undefined;
        for (0..8) |i| for (0..8) |l| {
            b[8 * i + l] = 8 * l + i;
        };
        break :blk b;
    },
    /// vpermi2q indices of the three rounds of an 8 by 8 word transpose.
    pair: [2][8]u64 = .{ .{ 0, 8, 1, 9, 2, 10, 3, 11 }, .{ 4, 12, 5, 13, 6, 14, 7, 15 } },
    quad: [2][8]u64 = .{ .{ 0, 1, 8, 9, 2, 3, 10, 11 }, .{ 4, 5, 12, 13, 6, 7, 14, 15 } },
    half: [2][8]u64 = .{ .{ 0, 1, 2, 3, 8, 9, 10, 11 }, .{ 4, 5, 6, 7, 12, 13, 14, 15 } },
    bias: u64 = 0x8080808080808080,
} = .{};

/// w.digit from each lane's 32 biased digits of s, then 32 of k: digit 2j of a
/// lane is s_j - 128 and digit 2j + 1 is k_j - 128.
pub fn loadDigits(w: *Work, lanes: *const [8][64]u8) void {
    if (comptime !compiled) unreachable;
    const text = comptime blk: {
        @setEvalBranchQuota(1_000_000);
        const c = struct {
            fn at(comptime name: []const u8, comptime i: usize) []const u8 {
                return mem("%[c]", @offsetOf(@TypeOf(digit_constants), name) + 64 * i);
            }
        }.at;
        var s: []const u8 = ins("vmovdqu64 " ++ c("steps", 0) ++ ", #", .{30}) ++
            ins("vmovdqu64 " ++ c("lanes", 0) ++ ", #", .{31});
        for (0..8) |l| s = s ++ ins("vmovdqu64 " ++ mem("%[in]", 64 * l) ++ ", #", .{l}) ++
            ins("vpermb #, #, #", .{ l, 30, l }) ++
            ins("vpxorq " ++ c("bias", 0) ++ "{1to8}, #, #", .{ l, l });
        // Lane l holds its steps 8t..8t+7 in word t; gather word t of all.
        for (0..2) |h| {
            s = s ++ ins("vmovdqu64 " ++ c("pair", h) ++ ", #", .{24 + h}) ++
                ins("vmovdqu64 " ++ c("quad", h) ++ ", #", .{26 + h}) ++
                ins("vmovdqu64 " ++ c("half", h) ++ ", #", .{28 + h});
        }
        for (0..4) |m| for (0..2) |h| {
            s = s ++ ins("vmovdqa64 #, #", .{ 24 + h, 8 + 2 * m + h }) ++
                ins("vpermi2q #, #, #", .{ 2 * m + 1, 2 * m, 8 + 2 * m + h });
        };
        for (0..2) |n| for (0..2) |h| for (0..2) |g| {
            const to = 16 + 4 * n + 2 * h + g;
            s = s ++ ins("vmovdqa64 #, #", .{ 26 + g, to }) ++
                ins("vpermi2q #, #, #", .{ 10 + 4 * n + h, 8 + 4 * n + h, to });
        };
        for (0..2) |h| for (0..2) |g| for (0..2) |e| {
            const t = 4 * h + 2 * g + e;
            s = s ++ ins("vmovdqa64 #, #", .{ 28 + e, t }) ++
                ins("vpermi2q #, #, #", .{ 20 + 2 * h + g, 16 + 2 * h + g, t }) ++
                ins("vpermb #, #, #", .{ t, 31, t }) ++
                ins("vmovdqu64 #, " ++ mem("%[w]", @offsetOf(Work, "digit") + 64 * t), .{t});
        };
        break :blk s ++ "vzeroupper\n";
    };
    asm volatile (text
        :
        : [w] "r" (w),
          [in] "r" (lanes),
          [c] "r" (&digit_constants),
        : clobbers);
}

/// r = a * b, tight, for factors with limbs below 2^52.
pub fn mul(r: *Fe8, a: *const Fe8, b: *const Fe8) void {
    if (comptime !compiled) unreachable;
    const text = comptime blk: {
        @setEvalBranchQuota(1_000_000);
        break :blk load_constants ++ loadFrom(left, "%[a]", 0) ++ loadFrom(right, "%[b]", 0) ++
            mulRaw(left, right) ++ carry(raw) ++ storeTo("%[r]", 0, raw) ++ "vzeroupper\n";
    };
    asm volatile (text
        :
        : [r] "r" (r),
          [a] "r" (a),
          [b] "r" (b),
          [c] "r" (&constants),
        : clobbers);
}

/// Tightens a raw product.
pub fn tighten(a: *Fe8) void {
    if (comptime !compiled) unreachable;
    const text = comptime blk: {
        @setEvalBranchQuota(1_000_000);
        break :blk load_constants ++ loadFrom(left, "%[a]", 0) ++ carry(left) ++
            storeTo("%[a]", 0, left) ++ "vzeroupper\n";
    };
    asm volatile (text
        :
        : [a] "r" (a),
          [c] "r" (&constants),
        : clobbers);
}

/// The one encoding below p of each lane, as words. Limbs below 2^60.
pub fn pack(r: *[4]Lanes, a: *const Fe8) void {
    if (comptime !compiled) unreachable;
    const text = comptime blk: {
        @setEvalBranchQuota(1_000_000);
        const l = left;
        const q = top;
        // After one ripple and its fold the value is below 2^255 + 2^20 < 2p,
        // so q = floor((value + 19) / 2^255) is 1 exactly when it is >= p.
        var s: []const u8 = load_constants ++ loadFrom(l, "%[a]", 0) ++ ripple(l) ++
            ins("vpsrlq $51, #, #", .{ l[4], q }) ++
            ins("vpandq #, #, #", .{ mask, l[4], l[4] }) ++
            ins("vpmadd52luq #, #, #", .{ nineteen, q, l[0] }) ++
            ins("vpaddq #, #, #", .{ nineteen, l[0], q }) ++
            ins("vpsrlq $51, #, #", .{ q, q });
        for (l[1..]) |r_| s = s ++
            ins("vpaddq #, #, #", .{ r_, q, q }) ++
            ins("vpsrlq $51, #, #", .{ q, q });
        s = s ++ ins("vpmadd52luq #, #, #", .{ nineteen, q, l[0] }) ++ ripple(l) ++
            ins("vpandq #, #, #", .{ mask, l[4], l[4] });
        for ([4][2]u8{ .{ 0, 51 }, .{ 13, 38 }, .{ 26, 25 }, .{ 39, 12 } }, 0..) |shift, i| s = s ++
            ins(std.fmt.comptimePrint("vpsrlq ${d}, #, #", .{shift[0]}), .{ l[i], raw[0] }) ++
            ins(std.fmt.comptimePrint("vpsllq ${d}, #, #", .{shift[1]}), .{ l[i + 1], raw[1] }) ++
            ins("vporq #, #, #", .{ raw[1], raw[0], raw[0] }) ++
            ins("vmovdqu64 #, " ++ mem("%[r]", 64 * i), .{raw[0]});
        break :blk s ++ "vzeroupper\n";
    };
    asm volatile (text
        :
        : [r] "r" (r),
          [a] "r" (a),
          [c] "r" (&constants),
        : clobbers);
}

fn laneOf(a: *const Fe8, i: usize) edwards.Fe {
    return .{ a[0][i], a[1][i], a[2][i], a[3][i], a[4][i] };
}

/// `edwards.onCurve` in each lane, for x and y with limbs below 2^52.
pub fn onCurve(x: *const Fe8, y: *const Fe8) [8]bool {
    const V = @Vector(8, u64);
    var xx: Fe8 = undefined;
    var yy: Fe8 = undefined;
    var dxy: Fe8 = undefined;
    mul(&xx, x, x);
    mul(&yy, y, y);
    mul(&dxy, &xx, &yy);
    var d: Fe8 = undefined;
    for (&d, edwards.curve_d) |*limb, v| limb.* = @splat(v);
    mul(&dxy, &dxy, &d);
    // y^2 - x^2 - 1 - d x^2 y^2 + 6p, every term tight, so no lane wraps.
    var diff: Fe8 = undefined;
    for (&diff, yy, xx, dxy, 0..) |*r, a, b, c, i| {
        const six_p: u64 = 6 * (edwards.mask51 - @as(u64, if (i == 0) 18 else 0));
        r.* = @as(V, a) +% @as(V, @splat(six_p)) -% @as(V, b) -% @as(V, c) -%
            @as(V, @splat(@intFromBool(i == 0)));
    }
    var words: [4]Lanes = undefined;
    pack(&words, &diff);
    var on: [8]bool = undefined;
    for (&on, 0..) |*o, lane|
        o.* = words[0][lane] | words[1][lane] | words[2][lane] | words[3][lane] == 0;
    return on;
}

/// out[i] = 1 / z[i] in every lane, with one inversion for all. `z` is tight.
/// False, with `out` unset, if some lane of some z is 0.
pub fn invert(z: []const Fe8, out: []Fe8) bool {
    var acc = one8;
    for (z, out) |*v, *o| {
        o.* = acc;
        mul(&acc, &acc, v);
    }
    var words: [4]Lanes = undefined;
    pack(&words, &acc);
    for (0..8) |lane| {
        if (words[0][lane] | words[1][lane] | words[2][lane] | words[3][lane] == 0) return false;
    }
    acc = invertLanes(&acc);
    var n = z.len;
    while (n > 0) {
        n -= 1;
        mul(&out[n], &acc, &out[n]);
        mul(&acc, &acc, &z[n]);
    }
    return true;
}

/// 1 / a in each lane, by the chain of `edwards.invert`. `a` is tight.
pub fn invertLanes(a: *const Fe8) Fe8 {
    // In place on five values: safe builds fill every fresh local first.
    var a2: Fe8 = undefined;
    var a9: Fe8 = undefined;
    var a11: Fe8 = undefined;
    var e: Fe8 = undefined;
    var t: Fe8 = undefined;
    squareN(&a2, a, 1);
    squareN(&a9, &a2, 2);
    mul(&a9, &a9, a);
    mul(&a11, &a9, &a2);
    squareN(&e, &a11, 1);
    mul(&e, &e, &a9); // a^(2^5 - 1), and so on below
    squareN(&t, &e, 5);
    mul(&e, &t, &e); // 10
    squareN(&t, &e, 10);
    mul(&t, &t, &e); // 20
    squareN(&a2, &t, 20);
    mul(&t, &a2, &t); // 40
    squareN(&t, &t, 10);
    mul(&e, &t, &e); // 50
    squareN(&t, &e, 50);
    mul(&t, &t, &e); // 100
    squareN(&a2, &t, 100);
    mul(&t, &a2, &t); // 200
    squareN(&t, &t, 50);
    mul(&t, &t, &e); // 250
    squareN(&t, &t, 5);
    mul(&t, &t, &a11);
    return t;
}

/// r = a^(2^n), tight, for a with limbs below 2^52 and n > 0.
pub fn squareN(r: *Fe8, a: *const Fe8, n: usize) void {
    if (comptime !compiled) unreachable;
    std.debug.assert(n > 0);
    const text = comptime blk: {
        @setEvalBranchQuota(1_000_000);
        break :blk load_constants ++ loadFrom(left, "%[a]", 0) ++ "1:\n" ++
            mulRaw(left, left) ++ carry(raw) ++ move(left, raw) ++
            "decq %%rcx\njnz 1b\n" ++ storeTo("%[r]", 0, left) ++ "vzeroupper\n";
    };
    _ = asm volatile (text
        : [_] "={rcx}" (-> usize),
        : [r] "r" (r),
          [a] "r" (a),
          [c] "r" (&constants),
          [_] "{rcx}" (n),
        : clobbers);
}

/// `edwards.buildWide`, eight rows at a time.
pub fn buildWide(p: *const edwards.Point, out: *edwards.Wide) void {
    const bases = edwards.rowBases(p);
    var entries: [32]edwards.Niels = undefined;
    var scratch: [32]edwards.Fe = undefined;
    edwards.normalize(&bases, &scratch, &entries);
    for (0..4) |group| buildRows(&entries, group, out);
}

/// Rows 8 group to 8 group + 7 of a `Wide` table, from its row bases.
pub fn buildRows(entries: *const [32]edwards.Niels, group: usize, out: *edwards.Wide) void {
    var w: Work = undefined;
    w.stride = 0;
    w.digit[0] = @splat(0); // entry 0 of "row" i is the base itself
    var d2: Fe8 = undefined;
    for (&d2, edwards.d2) |*limb, v| limb.* = @splat(v);
    const chunk = 32; // bounds the stack: 40 KiB of coordinates
    var x: [chunk]Fe8 = undefined;
    var y: [chunk]Fe8 = undefined;
    var z: [chunk]Fe8 = undefined;
    var inverse: [chunk]Fe8 = undefined;
    {
        for (0..8) |i| {
            out[8 * group + i][0] = .identity;
            w.row[0][i] = @intFromPtr(&entries[8 * group + i]);
        }
        w.row[1] = w.row[0];
        w.reset();
        for (0..128 / chunk) |part| {
            for (&x, &y, &z) |*px, *py, *pz| {
                addEntries(&w, 1);
                px.* = w.x;
                py.* = w.y;
                pz.* = w.z;
                tighten(px);
                tighten(py);
                tighten(pz);
            }
            if (!invert(&z, &inverse)) unreachable; // multiples of a point of order L
            for (&x, &y, &inverse, 1..) |*px, *py, *zi, n| {
                mul(px, px, zi);
                mul(py, py, zi);
                var sum: Fe8 = undefined;
                var difference: Fe8 = undefined;
                for (&sum, &difference, px, py, 0..) |*s, *d, *lx, *ly, i|
                    for (s, d, lx, ly) |*sv, *dv, vx, vy| {
                        sv.* = vy + vx;
                        dv.* = vy + 4 * (edwards.mask51 - @as(u64, if (i == 0) 18 else 0)) - vx;
                    };
                mul(px, px, py);
                mul(px, px, &d2);
                var words: [3][4]Lanes = undefined;
                pack(&words[0], &sum);
                pack(&words[1], &difference);
                pack(&words[2], px);
                for (0..8) |i| {
                    const entry: *[3][4]u64 = @ptrCast(&out[8 * group + i][part * chunk + n]);
                    for (entry, &words) |*to, *from| for (to, from) |*word, *l| {
                        word.* = l[i];
                    };
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// SHA-512
// ---------------------------------------------------------------------------

/// The first 64 fractional bits of the `root`-th roots of the first n primes,
/// which is how FIPS 180-4 defines the SHA-512 constants.
fn primeRoots(comptime n: usize, comptime root: usize) [n]u64 {
    @setEvalBranchQuota(1_000_000);
    var out: [n]u64 = undefined;
    var prime: u512 = 1;
    for (&out) |*o| {
        next: while (true) {
            prime += 1;
            var d = 2;
            while (d * d <= prime) : (d += 1) if (prime % d == 0) continue :next;
            break;
        }
        // The largest r with r^root <= prime * 2^(64 root).
        var r: u512 = 0;
        var bit: u512 = 1 << 69;
        while (bit != 0) : (bit >>= 1) {
            const t = r | bit;
            const power = if (root == 2) t * t else t * t * t;
            if (power <= prime << 64 * root) r = t;
        }
        o.* = @truncate(r);
    }
    return out;
}

const round_constants: [80]u64 = primeRoots(80, 3);
const initial_state: [8]Lanes = blk: {
    var s: [8]Lanes = undefined;
    for (&s, primeRoots(8, 2)) |*l, v| l.* = @splat(v);
    break :blk s;
};

/// Byte offsets of the lanes' messages, and the pattern that reverses the bytes
/// of each 64-bit word.
const sha_constants: extern struct {
    lanes: [8]u64 = .{ 0, 256, 512, 768, 1024, 1280, 1536, 1792 },
    swap: [64]u8 = blk: {
        var b: [64]u8 = undefined;
        for (&b, 0..) |*x, i| x.* = @intCast(i - i % 8 + 7 - i % 8);
        break :blk b;
    },
} = .{};

/// Compresses block `b` of each lane's message into `state`. The words are
/// gathered straight from the messages and byte-swapped in registers.
fn compress(state: *[8]Lanes, messages: *const [8][2][128]u8, b: usize) void {
    if (comptime !compiled) unreachable;
    const text = comptime blk: {
        @setEvalBranchQuota(4_000_000);
        // k2 is the gather mask, which the clobber list cannot name either.
        var s: []const u8 = "kmovq %%k2, %%rax\n" ++
            ins("vmovdqu64 0(%[q]), #", .{28}) ++ ins("vmovdqu64 64(%[q]), #", .{29});
        for (0..8) |i| s = s ++ ins("vmovdqu64 " ++ mem("%[s]", 64 * i) ++ ", #", .{i});
        const w = 8; // the message schedule, a ring in registers 8..23
        for (0..16) |i| s = s ++ "kxnorw %%k2, %%k2, %%k2\n" ++
            ins(std.fmt.comptimePrint("vpgatherqq {d}(%[m],#,1), #{{%%k2}}", .{8 * i}), .{
                28, w + i,
            }) ++
            ins("vpshufb #, #, #", .{ 29, w + i, w + i });
        for (0..80) |t| {
            var r: [8]u8 = undefined; // a..h, renamed instead of moved each round
            for (&r, 0..) |*x, i| x.* = (i + 80 - t) % 8;
            const word = w + t % 16;
            var round: []const u8 = "";
            if (t >= 16) {
                for (.{ 1, 14 }, .{ .{ "1", "8", "7" }, .{ "19", "61", "6" } }) |ahead, n| {
                    const x = w + (t + ahead) % 16;
                    round = round ++ ins("vprorq $" ++ n[0] ++ ", #, #", .{ x, 24 }) ++
                        ins("vprorq $" ++ n[1] ++ ", #, #", .{ x, 25 }) ++
                        ins("vpsrlq $" ++ n[2] ++ ", #, #", .{ x, 26 }) ++
                        ins("vpternlogq $0x96, #, #, #", .{ 26, 25, 24 }) ++
                        ins("vpaddq #, #, #", .{ 24, word, word });
                }
                round = round ++ ins("vpaddq #, #, #", .{ w + (t + 9) % 16, word, word });
            }
            round = round ++
                ins("vpaddq " ++ mem("%[k]", 8 * t) ++ "{1to8}, #, #", .{ word, 24 }) ++
                ins("vpaddq #, #, #", .{ 24, r[7], r[7] }) ++
                ins("vprorq $14, #, #", .{ r[4], 24 }) ++
                ins("vprorq $18, #, #", .{ r[4], 25 }) ++
                ins("vprorq $41, #, #", .{ r[4], 26 }) ++
                ins("vpternlogq $0x96, #, #, #", .{ 26, 25, 24 }) ++
                ins("vmovdqa64 #, #", .{ r[4], 27 }) ++
                ins("vpternlogq $0xca, #, #, #", .{ r[6], r[5], 27 }) ++
                ins("vpaddq #, #, #", .{ 24, r[7], r[7] }) ++
                ins("vpaddq #, #, #", .{ 27, r[7], r[7] }) ++
                ins("vpaddq #, #, #", .{ r[7], r[3], r[3] }) ++
                ins("vprorq $28, #, #", .{ r[0], 24 }) ++
                ins("vprorq $34, #, #", .{ r[0], 25 }) ++
                ins("vprorq $39, #, #", .{ r[0], 26 }) ++
                ins("vpternlogq $0x96, #, #, #", .{ 26, 25, 24 }) ++
                ins("vmovdqa64 #, #", .{ r[0], 27 }) ++
                ins("vpternlogq $0xe8, #, #, #", .{ r[2], r[1], 27 }) ++
                ins("vpaddq #, #, #", .{ 24, r[7], r[7] }) ++
                ins("vpaddq #, #, #", .{ 27, r[7], r[7] });
            s = s ++ round;
        }
        for (0..8) |i| s = s ++
            ins("vpaddq " ++ mem("%[s]", 64 * i) ++ ", #, #", .{ i, i }) ++
            ins("vmovdqu64 #, " ++ mem("%[s]", 64 * i), .{i});
        break :blk s ++ "kmovq %%rax, %%k2\nvzeroupper\n";
    };
    comptime var c = clobbers;
    c.rax = true;
    asm volatile (text
        :
        : [s] "r" (state),
          [m] "r" (&messages[0][b]),
          [k] "r" (&round_constants),
          [q] "r" (&sha_constants),
        : c);
}

/// SHA-512 of eight messages already padded to two blocks each. The digest
/// comes back as its eight words, lane by lane.
pub fn sha512(messages: *const [8][2][128]u8) [8]Lanes {
    var state = initial_state;
    compress(&state, messages, 0);
    compress(&state, messages, 1);
    return state;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "eight-lane field kernels agree with the portable ones up to their bounds" {
    if (!supported()) return error.SkipZigTest;
    var prng = std.Random.DefaultPrng.init(3);
    const random = prng.random();
    for (0..500) |_| {
        var in: [2]Fe8 = undefined;
        for (&in) |*fe| for (fe) |*limb| for (limb) |*v| {
            v.* = switch (random.int(u2)) {
                0 => 0,
                1 => (1 << 52) - 1,
                else => random.int(u52),
            };
        };
        var product: Fe8 = undefined;
        mul(&product, &in[0], &in[1]);
        var words: [4]Lanes = undefined;
        pack(&words, &product);
        for (0..8) |i| {
            for (laneOf(&product, i)) |limb| try testing.expect(limb < (1 << 51) + (1 << 17));
            const want = edwards.pack(edwards.mul(laneOf(&in[0], i), laneOf(&in[1], i)));
            for (want, words) |x, word| try testing.expectEqual(x, word[i]);
        }
        // Raw limbs, up to the largest a product leaves.
        for (&in[0]) |*limb| for (limb) |*v| {
            v.* = if (random.boolean()) 267 << 52 else random.int(u60);
        };
        pack(&words, &in[0]);
        var tight = in[0];
        tighten(&tight);
        for (0..8) |i| {
            var value: u512 = 0;
            for (in[0], 0..) |limb, k| value += @as(u512, limb[i]) << @intCast(51 * k);
            const want: [4]u64 = @bitCast(@as(u256, @intCast(value % ((1 << 255) - 19))));
            try testing.expectEqual(want, edwards.pack(laneOf(&tight, i)));
            for (want, words) |x, word| try testing.expectEqual(x, word[i]);
        }
    }
    const p: u256 = (1 << 255) - 19;
    var edge: Fe8 = undefined;
    for ([8]u256{ 0, 1, 18, 19, p - 1, p, p + 1, p + 18 }, 0..) |v, i|
        for (&edge, edwards.unpack(@bitCast(v))) |*limb, l| {
            limb[i] = l;
        };
    var words: [4]Lanes = undefined;
    pack(&words, &edge);
    try testing.expectEqual([8]u64{ 0, 1, 18, 19, words[0][4], 0, 1, 18 }, words[0]);
    try testing.expectEqual(@as(u64, @truncate(p - 1)), words[0][4]);
}

test "the eight-lane table is the portable one" {
    if (!supported()) return error.SkipZigTest;
    const tables = try testing.allocator.create([2]edwards.Wide);
    defer testing.allocator.destroy(tables);
    const p = try std.crypto.ecc.Edwards25519.basePoint.mul(@as([32]u8, @splat(5)));
    edwards.buildWide(&.fromStd(p), &tables[0]);
    buildWide(&.fromStd(p), &tables[1]);
    try testing.expect(std.mem.eql(u8, std.mem.asBytes(&tables[0]), std.mem.asBytes(&tables[1])));
}

test "eight-lane SHA-512 agrees with std" {
    if (!supported()) return error.SkipZigTest;
    var prng = std.Random.DefaultPrng.init(4);
    var padded: [8][2][128]u8 = @splat(@splat(@splat(0)));
    var want: [8][64]u8 = undefined;
    for (&padded, &want, 0..) |*blocks, *w, i| {
        const bytes: *[256]u8 = @ptrCast(blocks);
        const len: usize = @min(239, 112 + 19 * i); // the shortest two-block message to the longest
        prng.random().bytes(bytes[0..len]);
        std.crypto.hash.sha2.Sha512.hash(bytes[0..len], w, .{});
        bytes[len] = 0x80;
        std.mem.writeInt(u64, bytes[248..256], 8 * len, .big);
    }
    const state = sha512(&padded);
    for (&want, 0..) |*w, i| for (state, 0..) |word, n|
        try testing.expectEqual(std.mem.readInt(u64, w[8 * n ..][0..8], .big), word[i]);
}

test "eight lanes double as the portable route does" {
    if (!supported()) return error.SkipZigTest;
    const Curve = std.crypto.ecc.Edwards25519;
    var w: Work = undefined;
    var want: [8]edwards.Point = undefined;
    for (&want, 0..) |*p, lane| {
        const q = try Curve.basePoint.mul(@as([32]u8, @splat(@intCast(3 + lane))));
        p.* = .fromStd(q);
        for ([_]*Fe8{ &w.x, &w.y, &w.z, &w.t }, [_]edwards.Fe{ p.x, p.y, p.z, p.t }) |fe, v|
            for (fe, v) |*limb, l| {
                limb[lane] = l;
            };
    }
    for ([_]usize{ 1, 4, 3 }) |n| {
        double(&w, n);
        for (&want) |*p| for (0..n) |_| {
            p.* = p.dbl();
        };
        for ([_]*Fe8{ &w.x, &w.y, &w.z }) |fe| tighten(fe);
        for (&want, 0..) |*p, lane| {
            const got = w.point(lane);
            const t_got = edwards.mul(got.x, got.y);
            for ([3][2]edwards.Fe{
                .{ p.x, got.x }, .{ p.y, got.y }, .{ edwards.mul(p.x, p.y), t_got },
            }, [3]edwards.Fe{ got.z, got.z, edwards.mul(got.t, got.z) }, [3]edwards.Fe{
                p.z, p.z, edwards.mul(p.t, p.z),
            }) |pair, gz, wz| try testing.expectEqual(
                edwards.pack(edwards.mul(pair[0], gz)),
                edwards.pack(edwards.mul(pair[1], wz)),
            );
        }
    }
}

test "lanes fold into sums and invert as the portable route does" {
    if (!supported()) return error.SkipZigTest;
    const Curve = std.crypto.ecc.Edwards25519;
    for ([_]usize{ 2, 4, 8 }) |width| {
        var w: Work = undefined;
        var points: [8]edwards.Point = undefined;
        for (&points, 0..) |*p, lane| {
            const q = try Curve.basePoint.mul(@as([32]u8, @splat(@intCast(9 + lane))));
            p.* = .fromStd(q);
            for ([_]*Fe8{ &w.x, &w.y, &w.z, &w.t }, [_]edwards.Fe{ p.x, p.y, p.z, p.t }) |fe, v|
                for (fe, v) |*limb, l| {
                    limb[lane] = l;
                };
        }
        fold(&w, width);
        for ([_]*Fe8{ &w.x, &w.y, &w.z }) |fe| tighten(fe);
        for (0..8) |lane| {
            const first = lane - lane % width;
            var want = points[first];
            for (points[first + 1 .. first + width]) |*p| {
                want = want.addCached(&p.cached(), false).point();
            }
            const got = w.point(lane);
            const pairs = [2][2]edwards.Fe{ .{ want.x, got.x }, .{ want.y, got.y } };
            for (pairs) |pair| try testing.expectEqual(
                edwards.pack(edwards.mul(pair[0], got.z)),
                edwards.pack(edwards.mul(pair[1], want.z)),
            );
            try testing.expectEqual(
                edwards.pack(edwards.mul(got.t, got.z)),
                edwards.pack(edwards.mul(got.x, got.y)),
            );
        }
        const inverse = invertLanes(&w.z);
        for (0..8) |lane| try testing.expectEqual(
            edwards.pack(edwards.invert(laneOf(&w.z, lane))),
            edwards.pack(laneOf(&inverse, lane)),
        );
    }
}

test "digits load into step order" {
    if (!supported()) return error.SkipZigTest;
    var prng = std.Random.DefaultPrng.init(10);
    var lanes: [8][64]u8 = undefined;
    prng.random().bytes(std.mem.asBytes(&lanes));
    var w: Work = undefined;
    loadDigits(&w, &lanes);
    for (0..32) |j| for (0..8) |l| {
        try testing.expectEqual(@as(i8, @bitCast(lanes[l][j] ^ 0x80)), w.digit[2 * j][l]);
        try testing.expectEqual(@as(i8, @bitCast(lanes[l][32 + j] ^ 0x80)), w.digit[2 * j + 1][l]);
    };
}

test "eight lanes add signed table entries as the portable route does" {
    if (!supported()) return error.SkipZigTest;
    const tables = try testing.allocator.create([2]edwards.Wide);
    defer testing.allocator.destroy(tables);
    const Curve = std.crypto.ecc.Edwards25519;
    edwards.buildWide(&.fromStd(Curve.basePoint), &tables[0]);
    edwards.buildWide(&.fromStd(try Curve.basePoint.mul(@as([32]u8, @splat(7)))), &tables[1]);
    var prng = std.Random.DefaultPrng.init(6);
    const random = prng.random();
    var w: Work = undefined;
    for (0..20) |round| {
        w.reset();
        w.stride = @sizeOf([129]edwards.Niels);
        var digits: [8][2][32]u8 = undefined;
        for (&digits, 0..) |*d, i| {
            for (d) |*scalar| {
                random.bytes(scalar);
                // Every extreme digit in some lanes: -128, 127, 0 and -1.
                if (round < 4) scalar.* = @splat(@as([4]u8, .{ 0, 255, 128, 127 })[round]);
            }
            w.row[0][i] = @intFromPtr(&tables[0][0]);
            w.row[1][i] = @intFromPtr(&tables[1][0]);
            for (0..32) |n| for (0..2) |t| {
                w.digit[2 * n + t][i] = @bitCast(d[t][n] ^ 0x80);
            };
        }
        addEntries(&w, 64);
        for ([_]*Fe8{ &w.x, &w.y, &w.z }) |fe| tighten(fe);
        for (&digits, 0..) |*d, i| {
            var want: edwards.Point = .identity;
            edwards.addWide(&want, &tables[0], &d[0]);
            edwards.addWide(&want, &tables[1], &d[1]);
            const got = w.point(i);
            // Equal as projective points: x1 z2 = x2 z1 and y1 z2 = y2 z1.
            const pairs = [2][2]edwards.Fe{ .{ want.x, got.x }, .{ want.y, got.y } };
            for (pairs) |pair| try testing.expectEqual(
                edwards.pack(edwards.mul(pair[0], got.z)),
                edwards.pack(edwards.mul(pair[1], want.z)),
            );
        }
    }
}
