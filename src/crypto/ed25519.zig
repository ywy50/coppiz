//! Ed25519 verification that accepts exactly what `std.crypto` accepts, for a
//! small fraction of the work, the more so the more signatures share a key -
//! and in a journal nearly all of them share one or two.
//!
//! What std checks, for a signature (R, s) by A over M, with k = H(R, A, M):
//! s is canonical; A and R decode, R canonically; neither has x = 0; A is not
//! of small order; and 8sB = 8kA + 8R. The factor 8 (cofactored verification)
//! forgives a small-order difference only a crafted signature has.
//!
//! What this file checks: s is canonical, A decodes and 8A is not the
//! identity, and the canonical encoding of P = sB - kA is, byte for byte, R,
//! with x(P) != 0. Then R is canonical and decodes to P, so R + kA = sB and
//! every std condition above holds. `accept` says yes on nothing weaker, and
//! `verify` hands whatever it does not accept to std, which decides and names
//! the error. So the two never differ in outcome, only in speed: an ordinary
//! signature never reaches std, a broken or crafted one costs both checks.
//!
//! k may be any integer congruent to H(R, A, M) mod L in that argument: 8A has
//! order L, so from R + k'A = sB follows 8R + 8kA = 8sB.
//!
//! The work goes into tables per key (`edwards.Wide`) that reduce a
//! verification to 64 additions, one field inversion shared by a batch in
//! place of a square root per signature, and eight lanes where the CPU has
//! them (`ifma.zig`). All of it is VARIABLE TIME, which is fine because
//! signatures, keys and messages are public. Never use it on secrets.

const std = @import("std");
const edwards = @import("edwards.zig");
const ifma = @import("ifma.zig");
const Ed25519 = std.crypto.sign.Ed25519;
const Curve = std.crypto.ecc.Edwards25519;

/// One signature to check. The pointers only need to live for the call.
pub const Item = struct {
    signature: *const [64]u8,
    message: []const u8,
    key: *const [32]u8,
};

/// `signature.verify(message, key)`: the same verdicts and the same errors.
pub fn verify(
    signature: Ed25519.Signature,
    message: []const u8,
    key: Ed25519.PublicKey,
) Ed25519.Signature.VerifyError!void {
    const bytes = signature.toBytes();
    var ok: [1]bool = undefined;
    accept(&.{.{ .signature = &bytes, .message = message, .key = &key.bytes }}, &ok);
    if (!ok[0]) try signature.verify(message, key);
}

/// Sets ok[i] when item i is certainly valid. False means "ask std": the
/// signature is bad, or is one of the crafted kinds only std's check settles.
pub fn accept(items: []const Item, ok: []bool) void {
    std.debug.assert(items.len == ok.len);
    var at: usize = 0;
    while (items.len - at > short) {
        const n = @min(batch, items.len - at);
        acceptBatch(batch, items[at..][0..n], items[at..], ok[at..][0..n]);
        at += n;
    }
    if (at < items.len) acceptBatch(short, items[at..], items[at..], ok[at..]);
}

/// Signatures that share an inversion, which costs them about four
/// additions each. Safe builds fill a batch's stack with a pattern first, so
/// a short call uses the smaller size.
const batch = 256;
const short = 8;

/// Not inline: together, a call for one signature gets the stack of both.
noinline fn acceptBatch(
    comptime cap: usize,
    items: []const Item,
    rest: []const Item,
    ok: []bool,
) void {
    var ks: [cap][32]u8 = undefined;
    challenges(items, ks[0..items.len]);

    var memo: Memo = .{};
    var jobs: [cap]Job = undefined;
    var wide: usize = 0;
    var points: [cap]edwards.Point = undefined;
    var owner: [cap]u8 = undefined;
    var count: usize = 0;
    var groups: Groups(cap) = .{};
    var run: SmallRun = .{};
    defer run.releaseAll();
    for (items, ok, ks[0..items.len], 0..) |*item, *o, *k, i| {
        o.* = false;
        const s = item.signature[32..64];
        // Below 2^252 is below L; only the rare rest needs the full compare.
        if (s[31] >= 0x10 and std.mem.readInt(u256, s, .little) >= Curve.scalar.field_order)
            continue;
        if (memo.table(item.key, rest[i..])) |table| {
            jobs[wide] = .{
                .s = edwards.digits(s.*),
                .k = edwards.digits(k.*),
                .table = table,
                .item = @intCast(i),
            };
            wide += 1;
        } else {
            const slot = acquire(item.key) orelse continue;
            if (ifma.supported()) {
                run.add(slot, s.*, k.*, @intCast(i));
                if (run.len == 8) run.run(&groups);
            } else {
                defer release(slot);
                points[count] = edwards.doubleScalar(s.*, k.*, &slot.odd);
                owner[count] = @intCast(i);
                count += 1;
            }
        }
    }
    if (run.len > 0) run.run(&groups);
    // With lanes, a few signatures alone spread over all of them; any more
    // take one lane each.
    if (ifma.supported() and (wide > 4 or (wide > 0 and groups.len > 0))) {
        wideLanes(cap, &groups, jobs[0..wide]);
    } else if (ifma.supported()) {
        if (wide > 0) sumWide(&groups, jobs[0..wide]);
    } else {
        for (jobs[0..wide]) |*job| {
            points[count] = .identity;
            edwards.addWide(&points[count], base_table, &job.s);
            edwards.addWide(&points[count], job.table, &job.k);
            owner[count] = job.item;
            count += 1;
        }
    }
    groups.finish(items, ok);
    if (count == 0) return;
    // One inversion for all, by Montgomery's trick.
    var before: [cap]edwards.Fe = undefined;
    var acc = edwards.one;
    for (points[0..count], before[0..count]) |*p, *b| {
        b.* = acc;
        acc = edwards.mul(acc, p.z);
    }
    // Z is never 0 for these complete formulas; if it were, accept nothing.
    if (@as(u256, @bitCast(edwards.pack(acc))) == 0) return;
    acc = edwards.invert(acc);
    while (count > 0) {
        count -= 1;
        const p = &points[count];
        const inverse = edwards.mul(acc, before[count]);
        acc = edwards.mul(acc, p.z);
        const x = edwards.mul(p.x, inverse);
        const y = edwards.mul(p.y, inverse);
        ok[owner[count]] = edwards.onCurve(x, y) and
            encodes(items[owner[count]].signature[0..32], edwards.pack(y), edwards.pack(x)[0]);
    }
}

/// A signature reduced to table lookups: the digits of s over the table of B
/// and of k over the table of -A.
const Job = struct {
    s: [32]u8,
    k: [32]u8,
    table: *const edwards.Wide,
    item: u8,
};

/// Whether `r` is the canonical encoding of (x, y), given y and the word that
/// holds the parity of x, and x != 0, that is, y is neither 1 nor -1.
fn encodes(r: *const [32]u8, y: [4]u64, x0: u64) bool {
    var differs: u64 = (x0 & 1) << 63;
    for (y, 0..) |word, i| differs ^= std.mem.readInt(u64, r[8 * i ..][0..8], .little) ^ word;
    // Only the top word took the sign; the others must match exactly.
    var any: u64 = 0;
    for (y[0..3], 0..) |word, i| any |= std.mem.readInt(u64, r[8 * i ..][0..8], .little) ^ word;
    const v: u256 = @bitCast(y);
    return differs == 0 and any == 0 and v != 1 and v != (1 << 255) - 20;
}

// ---------------------------------------------------------------------------
// The challenge k = H(R, A, M) mod L
// ---------------------------------------------------------------------------

fn challenges(items: []const Item, out: [][32]u8) void {
    var at: usize = 0;
    var padded: [8][2][128]u8 = undefined; // once: safe builds fill it first
    if (ifma.supported()) while (at < items.len) {
        const n = @min(8, items.len - at);
        if (!challengeLanes(items[at..][0..n], out[at..][0..n], &padded)) break;
        at += n;
    };
    for (items[at..], out[at..]) |*item, *k| {
        var h = std.crypto.hash.sha2.Sha512.init(.{});
        h.update(item.signature[0..32]);
        h.update(item.key);
        h.update(item.message);
        k.* = reduce(h.finalResult());
    }
}

/// Up to eight challenges at once, if every message pads to two blocks, as
/// every slot and entry header does.
fn challengeLanes(items: []const Item, out: [][32]u8, padded: *[8][2][128]u8) bool {
    // Lanes past the items hash what they last held, and nobody reads it.
    for (padded[0..items.len], items) |*blocks, *item| {
        const len = 64 + item.message.len;
        if (len < 112 or len > 239) return false;
        const bytes: *[256]u8 = @ptrCast(blocks);
        bytes[0..32].* = item.signature[0..32].*;
        bytes[32..64].* = item.key.*;
        @memcpy(bytes[64..len], item.message);
        @memset(bytes[len..], 0);
        bytes[len] = 0x80;
        std.mem.writeInt(u16, bytes[254..256], @intCast(8 * len), .big);
    }
    const state = ifma.sha512(padded);
    for (out, 0..) |*k, i| {
        var digest: [64]u8 = undefined;
        for (&state, 0..) |*word, n| std.mem.writeInt(u64, digest[8 * n ..][0..8], word[i], .big);
        k.* = reduce(digest);
    }
    return true;
}

/// A number congruent to the little-endian `digest` mod L, below 2^254 + 2^126
/// (which `edwards.digits` needs). With L = 2^252 + c, 2^252 is -c mod L, so
/// the part above bit 252 folds down three times:
///   v = v0 + v1 2^252 = v0 - v1 c = v0 - y0 + y1 c = v0 - y0 + z0 - z1 c
/// with y = v1 c and z = y1 c. 2L covers what is taken off. Explicit 64-bit
/// limbs: LLVM's code for one 512-bit expression was eight times longer.
fn reduce(digest: [64]u8) [32]u8 {
    var v: [8]u64 = undefined;
    for (&v, 0..) |*w, i| w.* = std.mem.readInt(u64, digest[8 * i ..][0..8], .little);
    const y = mulC(5, above252(5, v[3..8].* ++ .{0})); // below 2^385
    const z = mulC(3, above252(3, y[3..7].*)); // below 2^258
    const zc = mulC(1, .{z[3] >> 60 | z[4] << 4}); // below 2^131
    const order: u256 = Curve.scalar.field_order;
    const r = below252(v[0..4].*) + below252(z[0..4].*) + 2 * order -
        below252(y[0..4].*) - limbs256(zc[0..3].* ++ .{0});
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, r, .little);
    return out;
}

const c_limbs: [2]u64 = blk: {
    const c = Curve.scalar.field_order - (1 << 252);
    break :blk .{ @truncate(c), @truncate(c >> 64) };
};

/// a times c, for c = L - 2^252 below 2^125.
fn mulC(comptime n: usize, a: [n]u64) [n + 2]u64 {
    var r: [n + 2]u64 = @splat(0);
    for (c_limbs, 0..) |c, j| {
        var carry: u64 = 0;
        for (a, 0..) |x, i| {
            const t = @as(u128, x) * c + r[i + j] + carry;
            r[i + j] = @truncate(t);
            carry = @truncate(t >> 64);
        }
        r[n + j] = carry;
    }
    return r;
}

/// The limbs of x >> 252, for the n limbs of x from the one holding bit 252.
fn above252(comptime n: usize, x: [n + 1]u64) [n]u64 {
    var r: [n]u64 = undefined;
    for (&r, 0..) |*w, i| w.* = x[i] >> 60 | x[i + 1] << 4;
    return r;
}

fn below252(x: [4]u64) u256 {
    return limbs256(.{ x[0], x[1], x[2], x[3] & (1 << 60) - 1 });
}

fn limbs256(x: [4]u64) u256 {
    return @as(u256, x[3]) << 192 | @as(u256, x[2]) << 128 | @as(u256, x[1]) << 64 | x[0];
}

// ---------------------------------------------------------------------------
// The keys seen lately
// ---------------------------------------------------------------------------

/// A key's decoded point and the small table that serves any key at once.
const Slot = struct {
    /// Holders, or -1 while the slot changes to another key.
    refs: std.atomic.Value(i32),
    /// `tagOf` the key, so a search rarely touches other keys' slots. Zero in
    /// an empty slot, which no key's tag is.
    tag: std.atomic.Value(usize),
    last_use: std.atomic.Value(u32),
    /// What the small tables have cost since the key took the slot, in
    /// thousands of instructions: the rent `lookup` weighs against a table.
    spent: std.atomic.Value(u32),
    // Written while refs is -1, read while holding a reference.
    key: [32]u8,
    minus_a: edwards.Point,
    odd: edwards.Odd,
    small: edwards.Small,
};

/// A key that has a large table, which it keeps for the life of the process.
const Wide = struct {
    build: Build,
    key: [32]u8,
};

/// A table that every thread waiting for it helps to build.
const Build = struct {
    state: std.atomic.Value(u8),
    /// Units of work handed out, and finished: rows, or groups of 8 rows.
    next: std.atomic.Value(u32),
    done: std.atomic.Value(u32),
    lanes: bool,
    // Written before the state turns `shared`.
    bases: [32]edwards.Point,
    entries: [32]edwards.Niels,

    fn units(b: *const Build) u32 {
        return if (b.lanes) 4 else 32;
    }

    fn unit(b: *const Build, u: u32, out: *edwards.Wide) void {
        if (b.lanes) ifma.buildRows(&b.entries, u, out) else edwards.buildRow(&b.bases[u], &out[u]);
    }
};

const absent = 0;
const building = 1;
const shared = 2;
const ready = 3;

// All zero: no space in the executable, and no memory until a slot or table
// is first written.
// ponytail: the first eight keys to sign enough keep a 387 KiB table each for
// good, so a long-lived node whose busy keys change goes back to the small
// tables; evict tables by reference count if that shows up.
var slots: [32]Slot = std.mem.zeroes([32]Slot);
var wides: [8]Wide = std.mem.zeroes([8]Wide);
var wide_count: std.atomic.Value(usize) = .init(0);
/// Mapped when a key first earns one. As plain globals these 3.4 MiB made the
/// kernel back their neighbours with a 2 MiB page in every short command.
var tables: [8]*edwards.Wide = undefined;
var base_table: *edwards.Wide = undefined;
var base_mapped: bool = false;

/// Not filled first, as `create` would do in a safe build: every entry is
/// written before `ready` is set.
fn mapTable() ?*edwards.Wide {
    const alignment: std.mem.Alignment = .of(edwards.Wide);
    const bytes = std.heap.page_allocator.rawAlloc(
        @sizeOf(edwards.Wide),
        alignment,
        @returnAddress(),
    ) orelse return null;
    return @ptrCast(@alignCast(bytes));
}
var base_build: Build = std.mem.zeroes(Build);
var clock: std.atomic.Value(u32) = .init(0);
/// Serializes changes of key and the assignment of tables.
var changing: std.atomic.Value(bool) = .init(false);

fn lock() void {
    var spins: u32 = 0;
    while (changing.swap(true, .acquire)) pause(&spins);
}

fn unlock() void {
    changing.store(false, .release);
}

/// Waits a little for another thread: a table takes milliseconds to build.
fn pause(spins: *u32) void {
    spins.* +|= 1;
    if (spins.* < 1 << 20) std.atomic.spinLoopHint() else std.Thread.yield() catch {};
}

/// The large tables of the keys one batch has seen, so most signatures find
/// theirs with one comparison.
const Memo = struct {
    keys: [8][32]u8 = undefined,
    tables: [8]?*const edwards.Wide = undefined,
    len: usize = 0,
    next: usize = 0,

    fn table(memo: *Memo, key: *const [32]u8, rest: []const Item) ?*const edwards.Wide {
        for (memo.keys[0..memo.len], memo.tables[0..memo.len]) |*k, t| {
            if (std.mem.eql(u8, k, key)) return t;
        }
        const t = lookup(key, rest);
        const at = memo.next % memo.keys.len;
        memo.keys[at] = key.*;
        memo.tables[at] = t;
        memo.next += 1;
        memo.len = @min(memo.len + 1, memo.keys.len);
        return t;
    }
};

/// The key's large table, built now if what is left to check repays it.
fn lookup(key: *const [32]u8, rest: []const Item) ?*const edwards.Wide {
    if (readyTable(key)) |t| return t;
    const slot = acquire(key) orelse return null;
    defer release(slot);
    var n: u32 = 0;
    for (rest) |*item| n += @intFromBool(std.mem.eql(u8, item.key, key));
    const lanes = ifma.supported();
    // Measured costs: a lane run of up to eight, a portable signature, and
    // the large tables, in thousands of instructions.
    const rent = if (lanes) 300 * ((n + 7) / 8) else 450 * n;
    const one: u32 = if (lanes) 3_000 else 16_000;
    const buy = if (base_build.state.load(.monotonic) == ready) one else 2 * one;
    if (slot.spent.fetchAdd(rent, .monotonic) +| rent < buy) return null;
    return widen(slot);
}

fn readyTable(key: *const [32]u8) ?*const edwards.Wide {
    const count = wide_count.load(.acquire);
    for (wides[0..count], tables[0..count]) |*w, t| {
        if (w.build.state.load(.acquire) == ready and std.mem.eql(u8, &w.key, key)) return t;
    }
    return null;
}

/// The slot key's table, built with whichever threads want it too. Null when
/// every table belongs to another key.
fn widen(slot: *const Slot) ?*const edwards.Wide {
    lock();
    const count = wide_count.load(.monotonic);
    const index = for (wides[0..count], 0..) |*w, i| {
        if (std.mem.eql(u8, &w.key, &slot.key)) break i;
    } else if (count < wides.len) count else {
        unlock();
        return null;
    };
    if (index == count) {
        // Without memory the small tables go on serving the key.
        if (!base_mapped) base_table = mapTable() orelse {
            unlock();
            return null;
        };
        base_mapped = true;
        tables[index] = mapTable() orelse {
            unlock();
            return null;
        };
        wides[index].key = slot.key;
        wide_count.store(count + 1, .release);
    }
    unlock();
    obtain(&base_build, &base_point, base_table);
    obtain(&wides[index].build, &slot.minus_a, tables[index]);
    return tables[index];
}

const base_point: edwards.Point = .fromStd(Curve.basePoint);

/// Returns once the table is built, having built part of it.
fn obtain(b: *Build, p: *const edwards.Point, out: *edwards.Wide) void {
    if (b.state.load(.acquire) == ready) return;
    if (b.state.cmpxchgStrong(absent, building, .acquire, .monotonic) == null) {
        b.lanes = ifma.supported();
        b.bases = edwards.rowBases(p);
        if (b.lanes) {
            var scratch: [32]edwards.Fe = undefined;
            edwards.normalize(&b.bases, &scratch, &b.entries);
        }
        b.state.store(shared, .release);
    }
    var spins: u32 = 0;
    while (b.state.load(.acquire) == building) pause(&spins);
    while (true) {
        const u = b.next.fetchAdd(1, .monotonic);
        if (u >= b.units()) break;
        b.unit(u, out);
        if (b.done.fetchAdd(1, .acq_rel) + 1 == b.units()) b.state.store(ready, .release);
    }
    while (b.state.load(.acquire) != ready) pause(&spins);
}

/// A reference to the key's slot, or null for a key std refuses or may
/// refuse, or when other threads hold every slot.
fn acquire(key: *const [32]u8) ?*Slot {
    const slot = find(key) orelse insert(key) orelse return null;
    slot.last_use.store(clock.fetchAdd(1, .monotonic), .monotonic);
    return slot;
}

fn release(slot: *Slot) void {
    _ = slot.refs.fetchSub(1, .release);
}

fn tagOf(key: *const [32]u8) usize {
    return @truncate(std.mem.readInt(u64, key[0..8], .little) | 1);
}

fn find(key: *const [32]u8) ?*Slot {
    const tag = tagOf(key);
    for (&slots) |*slot| {
        if (slot.tag.load(.monotonic) != tag) continue;
        var refs = slot.refs.load(.monotonic);
        while (refs >= 0) {
            refs = slot.refs.cmpxchgWeak(refs, refs + 1, .acquire, .monotonic) orelse {
                if (std.mem.eql(u8, &slot.key, key)) return slot;
                release(slot);
                break;
            };
        }
    }
    return null;
}

/// Puts the key in the slot idle the longest.
fn insert(key: *const [32]u8) ?*Slot {
    const a = Curve.fromBytes(key.*) catch return null;
    a.clearCofactor().rejectIdentity() catch return null;
    const minus_a: edwards.Point = .fromStd(a.neg());
    const odd = edwards.buildOdd(minus_a);
    const fours = edwards.buildSmall(minus_a);
    lock();
    defer unlock();
    if (find(key)) |slot| return slot; // another thread was first
    const now = clock.load(.monotonic);
    var victim: ?*Slot = null;
    for (&slots) |*slot| {
        if (slot.refs.load(.monotonic) != 0) continue;
        if (victim) |v| if (now -% slot.last_use.load(.monotonic) <=
            now -% v.last_use.load(.monotonic)) continue;
        victim = slot;
    }
    const slot = victim orelse return null;
    if (slot.refs.cmpxchgStrong(0, -1, .acquire, .monotonic) != null) return null;
    slot.tag.store(tagOf(key), .monotonic);
    slot.spent.store(0, .monotonic);
    slot.key = key.*;
    slot.minus_a = minus_a;
    slot.odd = odd;
    slot.small = fours;
    slot.refs.store(1, .release);
    return slot;
}

// ---------------------------------------------------------------------------
// sB - kA from the large tables
// ---------------------------------------------------------------------------

/// Up to four signatures from the large tables, each spread over two, four
/// or all eight lanes and summed by folding them.
fn sumWide(groups: anytype, jobs: []const Job) void {
    std.debug.assert(jobs.len <= 4);
    const split: usize = if (jobs.len == 1) 8 else if (jobs.len == 2) 4 else 2;
    const rows = 32 / split;
    var w: ifma.Work = undefined;
    startLanes(&w);
    var lanes: [8][64]u8 = undefined;
    for (0..8) |lane| {
        const job = &jobs[@min(lane / split, jobs.len - 1)];
        setLane(&w, &lanes, lane, job, lane % split * rows, rows);
    }
    ifma.loadDigits(&w, &lanes);
    ifma.addEntries(&w, 2 * rows);
    ifma.fold(&w, split);
    var members: [4]u8 = undefined;
    for (jobs, members[0..jobs.len]) |*job, *m| m.* = job.item;
    groups.addSpread(&w, members[0..jobs.len], split);
}

fn startLanes(w: *ifma.Work) void {
    w.reset();
    w.stride = @sizeOf([129]edwards.Niels);
}

/// Gives a lane `rows` rows of the job's digits, from row `first` on.
/// Gives a lane `rows` rows of the job's digits, from row `first` on, for
/// `ifma.loadDigits`.
fn setLane(
    w: *ifma.Work,
    lanes: *[8][64]u8,
    lane: usize,
    job: *const Job,
    first: usize,
    rows: usize,
) void {
    w.row[0][lane] = @intFromPtr(&base_table[first]);
    w.row[1][lane] = @intFromPtr(&job.table[first]);
    if (rows == 32) {
        lanes[lane] = job.s ++ job.k; // fixed size: no call
    } else {
        @memcpy(lanes[lane][0..rows], job.s[first..][0..rows]);
        @memcpy(lanes[lane][32..][0..rows], job.k[first..][0..rows]);
    }
}

/// sB - kA of wide jobs, eight per group.
fn wideLanes(comptime cap: usize, groups: *Groups(cap), jobs: []const Job) void {
    var w: ifma.Work = undefined;
    var lanes: [8][64]u8 = undefined;
    var at: usize = 0;
    while (at < jobs.len) : (at += 8) {
        startLanes(&w);
        var members: [8]u8 = undefined;
        const n = @min(8, jobs.len - at);
        for (0..8) |lane| {
            const job = &jobs[at + @min(lane, n - 1)];
            setLane(&w, &lanes, lane, job, 0, 32);
            members[lane] = job.item;
        }
        ifma.loadDigits(&w, &lanes);
        ifma.addEntries(&w, 64);
        groups.add(&w, members[0..n]);
    }
}

/// Signatures whose key has no large table, up to eight run together in the
/// lanes from the keys' small tables: four doublings and two additions per
/// four bits, the same in every lane.
const SmallRun = struct {
    slots: [8]*Slot = undefined,
    s: [8][64]i8 = undefined,
    k: [8][64]i8 = undefined,
    items: [8]u8 = undefined,
    len: usize = 0,

    /// Takes the slot reference until the run.
    fn add(r: *SmallRun, slot: *Slot, s: [32]u8, k: [32]u8, item: u8) void {
        r.slots[r.len] = slot;
        r.s[r.len] = edwards.radix16(s);
        r.k[r.len] = edwards.radix16(k);
        r.items[r.len] = item;
        r.len += 1;
    }

    fn run(r: *SmallRun, groups: anytype) void {
        var w: ifma.Work = undefined;
        w.reset();
        w.stride = 0;
        for (0..8) |lane| {
            const i = @min(lane, r.len - 1);
            w.row[0][lane] = @intFromPtr(&edwards.base_small);
            w.row[1][lane] = @intFromPtr(&r.slots[i].small);
            for (0..64) |d| {
                w.digit[2 * d][lane] = r.s[i][63 - d];
                w.digit[2 * d + 1][lane] = r.k[i][63 - d];
            }
        }
        ifma.addEntriesFrom(&w, 0, 2);
        for (1..64) |d| {
            ifma.double(&w, 4);
            ifma.addEntriesFrom(&w, 2 * d, 2);
        }
        groups.add(&w, r.items[0..r.len]);
        r.releaseAll();
    }

    fn releaseAll(r: *SmallRun) void {
        for (r.slots[0..r.len]) |slot| release(slot);
        r.len = 0;
    }
};

/// Lane results waiting for one shared inversion and the comparison.
fn Groups(comptime cap: usize) type {
    const most = cap / 8 + 2; // full wide groups, a partial one and a small run
    return struct {
        x: [most]ifma.Fe8 = undefined,
        y: [most]ifma.Fe8 = undefined,
        z: [most]ifma.Fe8 = undefined,
        items: [most][8]u8 = undefined,
        counts: [most]usize = undefined,
        /// Lanes from one member's result to the next.
        spread: [most]usize = undefined,
        len: usize = 0,

        fn add(g: *@This(), w: *const ifma.Work, members: []const u8) void {
            g.addSpread(w, members, 1);
        }

        fn addSpread(g: *@This(), w: *const ifma.Work, members: []const u8, spread: usize) void {
            for ([_]*ifma.Fe8{ &g.x[g.len], &g.y[g.len], &g.z[g.len] }, [_]*const ifma.Fe8{
                &w.x, &w.y, &w.z,
            }) |to, from| {
                to.* = from.*;
                ifma.tighten(to);
            }
            @memcpy(g.items[g.len][0..members.len], members);
            g.counts[g.len] = members.len;
            g.spread[g.len] = spread;
            g.len += 1;
        }

        fn finish(g: *@This(), items: []const Item, ok: []bool) void {
            if (g.len == 0) return;
            var inverse: [most]ifma.Fe8 = undefined;
            if (!ifma.invert(g.z[0..g.len], inverse[0..g.len])) return;
            for (0..g.len) |n| {
                ifma.mul(&g.x[n], &g.x[n], &inverse[n]);
                ifma.mul(&g.y[n], &g.y[n], &inverse[n]);
                const on = ifma.onCurve(&g.x[n], &g.y[n]);
                var px: [4]ifma.Lanes = undefined;
                var py: [4]ifma.Lanes = undefined;
                ifma.pack(&px, &g.x[n]);
                ifma.pack(&py, &g.y[n]);
                for (g.items[n][0..g.counts[n]], 0..) |item, member| {
                    const lane = member * g.spread[n];
                    const words: [4]u64 = .{ py[0][lane], py[1][lane], py[2][lane], py[3][lane] };
                    const r = items[item].signature[0..32];
                    ok[item] = on[lane] and encodes(r, words, px[0][lane]);
                }
            }
        }
    };
}

// ---------------------------------------------------------------------------
// Tests: against std, the reference for every verdict and error
// ---------------------------------------------------------------------------

const testing = std.testing;
const Result = Ed25519.Signature.VerifyError!void;

/// Both routes where the CPU has lanes, else the portable one.
fn modes() []const u8 {
    return if (ifma.supported()) &.{ 2, 1 } else &.{1};
}

fn setMode(mode: u8) void {
    if (ifma.compiled) ifma.support.store(mode, .monotonic);
}

fn restoreMode() void {
    if (ifma.compiled) ifma.support.store(0, .monotonic);
}

/// A signature, its message and key, and std's verdict on them.
const Case = struct {
    signature: [64]u8,
    message: []const u8,
    key: [32]u8,

    fn stdResult(c: *const Case) Result {
        return Ed25519.Signature.fromBytes(c.signature).verify(c.message, .{ .bytes = c.key });
    }

    fn item(c: *const Case) Item {
        return .{ .signature = &c.signature, .message = c.message, .key = &c.key };
    }
};

/// Checks one at a time and as one batch, in every mode, against std.
/// Returns how many the fast route accepted.
fn expectSame(cases: []const Case) !usize {
    const items = try testing.allocator.alloc(Item, cases.len);
    defer testing.allocator.free(items);
    const ok = try testing.allocator.alloc(bool, cases.len);
    defer testing.allocator.free(ok);
    for (items, cases) |*i, *c| i.* = c.item();
    defer restoreMode();
    var fast: usize = 0;
    for (modes()) |mode| {
        setMode(mode);
        for (cases) |*c| {
            const sig = Ed25519.Signature.fromBytes(c.signature);
            try testing.expectEqual(c.stdResult(), verify(sig, c.message, .{ .bytes = c.key }));
        }
        accept(items, ok);
        fast = 0;
        for (ok, cases) |o, *c| if (o) {
            try c.stdResult();
            fast += 1;
        };
    }
    return fast;
}

const Signer = struct {
    a: [32]u8,
    key: [32]u8,
    pair: Ed25519.KeyPair,

    fn init(seed: u8) !Signer {
        const pair = try Ed25519.KeyPair.generateDeterministic(@splat(seed));
        var h: [64]u8 = undefined;
        std.crypto.hash.sha2.Sha512.hash(&pair.secret_key.seed(), &h, .{});
        var a = h[0..32].*;
        Curve.scalar.clamp(&a);
        return .{ .a = Curve.scalar.reduce(a), .key = pair.public_key.bytes, .pair = pair };
    }

    /// A signature by the key plus `ta` whose R is rB plus `tr`, with the
    /// scalar s = r + k a that an honest signer of the prime part computes.
    fn craft(self: Signer, message: []const u8, r_seed: u8, ta: Curve, tr: Curve) !Case {
        const r = Curve.scalar.reduce(@splat(r_seed));
        const key = (try Curve.fromBytes(self.key)).add(ta).toBytes();
        const rb = if (r_seed == 0) Curve.identityElement else try Curve.basePoint.mul(r);
        const big_r = rb.add(tr).toBytes();
        var h = std.crypto.hash.sha2.Sha512.init(.{});
        h.update(&big_r);
        h.update(&key);
        h.update(message);
        const k = Curve.scalar.reduce64(h.finalResult());
        const s = Curve.scalar.mulAdd(k, self.a, r);
        return .{ .signature = big_r ++ s, .message = message, .key = key };
    }
};

/// The eight points of small order, from the torsion part of a random point.
fn torsion() ![8]Curve {
    const l: [32]u8 = @bitCast(std.mem.nativeToLittle(u256, Curve.scalar.field_order));
    var y: [32]u8 = @splat(5);
    while (true) : (y[0] +%= 1) {
        const p = Curve.fromBytes(y) catch continue;
        const t = p.mul(l) catch continue;
        // Order 8 exactly when 4t is not the identity.
        if (std.mem.eql(u8, &t.dbl().dbl().toBytes(), &Curve.identityElement.toBytes())) continue;
        var out: [8]Curve = undefined;
        out[0] = Curve.identityElement;
        for (out[1..], 0..) |*o, i| o.* = out[i].add(t);
        return out;
    }
}

test "ordinary signatures take the fast route and agree with std, as do their bit flips" {
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    // Lengths for both hash routes: within two blocks, and below and above.
    const lengths = [_]usize{ 104, 100, 0, 47, 48, 175, 176, 300 };
    const n = 3 * lengths.len;
    var messages: [2 * n][300]u8 = undefined; // each message, then a flipped copy
    var cases: [5 * n]Case = undefined;
    const signers = [_]Signer{ try .init(1), try .init(2), try .init(3) };
    for (0..n) |i| {
        const len = lengths[i % lengths.len];
        random.bytes(&messages[i]);
        messages[n + i] = messages[i];
        if (len > 0) messages[n + i][random.uintLessThan(usize, len)] ^= @as(u8, 1) << 3;
        const pair = signers[i % signers.len].pair;
        const message = messages[i][0..len];
        const signature = (try pair.sign(message, null)).toBytes();
        cases[i] = .{ .signature = signature, .message = message, .key = pair.public_key.bytes };
        for (cases[n + 4 * i ..][0..4], 0..) |*c, part| {
            c.* = cases[i];
            const bit = @as(u8, 1) << random.int(u3);
            switch (part) {
                0 => c.signature[random.uintLessThan(usize, 32)] ^= bit,
                1 => c.signature[32 + random.uintLessThan(usize, 32)] ^= bit,
                2 => c.key[random.uintLessThan(usize, 32)] ^= bit,
                else => if (len == 0) {
                    c.signature[63] ^= 0x80;
                } else {
                    c.message = messages[n + i][0..len];
                },
            }
        }
    }
    try testing.expectEqual(n, try expectSame(&cases));
}

test "keys and nonces with a small-order part agree with std" {
    const t = try torsion();
    const honest = try Signer.init(4);
    // A key of small order alone: no secret part at all.
    const identity = Curve.identityElement.toBytes();
    const weak: Signer = .{ .a = @splat(0), .key = identity, .pair = undefined };
    var cases: [4 * 64]Case = undefined;
    var n: usize = 0;
    for (t, 0..) |ta, i| for (t, 0..) |tr, j| for ([_]Signer{ honest, weak }) |signer| {
        // r = 0 makes R the small-order point itself.
        for ([_]u8{ 0, @intCast(8 * i + j + 1) }) |r_seed| {
            cases[n] = try signer.craft("mixed order", r_seed, ta, tr);
            n += 1;
        }
    };
    // The prime-order pair is fast; a multiple of the key's order in k is too.
    try testing.expect(try expectSame(cases[0..n]) >= 1);
}

test "non-canonical and undecodable encodings agree with std" {
    const signer = try Signer.init(5);
    const good = try signer.craft("canonical", 9, Curve.identityElement, Curve.identityElement);
    const l = Curve.scalar.field_order;
    const p: u256 = (1 << 255) - 19;
    var cases: [256]Case = undefined;
    var n: usize = 0;
    const s = std.mem.readInt(u256, good.signature[32..64], .little);
    for ([_]u256{ s + l, s + 2 * l, l, l - 1, l + 1, 0, 1, std.math.maxInt(u256) }) |v| {
        cases[n] = good;
        std.mem.writeInt(u256, cases[n].signature[32..64], v, .little);
        n += 1;
    }
    // R and A with y below 19, written plainly and as y + p, with each sign;
    // then every small-order point with each sign, which covers "negative
    // zero"; and the all-ones string.
    var encodings: [128][32]u8 = undefined;
    var e: usize = 0;
    for (0..19) |y| for ([_]u256{ 0, p }) |plus| {
        std.mem.writeInt(u256, &encodings[e], y + plus, .little);
        e += 1;
    };
    for (try torsion()) |point| {
        encodings[e] = point.toBytes();
        e += 1;
    }
    encodings[e] = @splat(0xff);
    e += 1;
    for (encodings[0..e]) |enc| for ([_]u8{ 0, 0x80 }) |sign| {
        var with_sign = enc;
        with_sign[31] ^= sign;
        cases[n] = good;
        cases[n].signature[0..32].* = with_sign;
        cases[n + 1] = good;
        cases[n + 1].key = with_sign;
        n += 2;
    };
    try testing.expectEqual(0, try expectSame(cases[0..n]));
    try testing.expectEqual(1, try expectSame(&.{good}));
}

test "the encoding check refuses both points with x = 0" {
    const one: [4]u64 = .{ 1, 0, 0, 0 };
    const minus_one: [4]u64 = @bitCast(@as(u256, (1 << 255) - 20));
    try testing.expect(!encodes(&Curve.identityElement.toBytes(), one, 0));
    try testing.expect(!encodes(&@as([32]u8, @bitCast(minus_one)), minus_one, 0));
    const two: [4]u64 = .{ 2, 0, 0, 0 };
    try testing.expect(encodes(&(.{2} ++ @as([31]u8, @splat(0))), two, 0));
    try testing.expect(!encodes(&(.{2} ++ @as([31]u8, @splat(0))), two, 1));
    try testing.expect(encodes(&(.{2} ++ @as([30]u8, @splat(0)) ++ .{0x80}), two, 1));
}

test "the challenge is congruent to std's and small enough for the digits" {
    var prng = std.Random.DefaultPrng.init(8);
    for (0..300) |i| {
        var d: [64]u8 = undefined;
        prng.random().bytes(&d);
        if (i < 3) d = @splat(@as([3]u8, .{ 0, 0xff, 0x80 })[i]);
        const r = std.mem.readInt(u256, &reduce(d), .little);
        try testing.expect(r < (1 << 254) + (1 << 126));
        const want = std.mem.readInt(u256, &Curve.scalar.reduce64(d), .little);
        try testing.expectEqual(want, r % Curve.scalar.field_order);
    }
}

test "more busy keys than tables, one by one and in batches" {
    var prng = std.Random.DefaultPrng.init(9);
    const keys = wides.len + 3;
    var signers: [keys]Signer = undefined;
    for (&signers, 0..) |*s, i| s.* = try .init(@intCast(100 + i));
    var messages: [120][104]u8 = undefined;
    var cases: [messages.len]Case = undefined;
    for (&messages, &cases, 0..) |*m, *c, i| {
        prng.random().bytes(m);
        const pair = signers[i % keys].pair;
        const sig = (try pair.sign(m, null)).toBytes();
        c.* = .{ .signature = sig, .message = m, .key = pair.public_key.bytes };
    }
    // Keys past the tables use the small ones: slower, still fast.
    for (0..3) |_| try testing.expectEqual(cases.len, try expectSame(&cases));
}

test "threads that share keys agree" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const Worker = struct {
        fn run(seed: u8, failed: *std.atomic.Value(bool)) void {
            var m: [32][100]u8 = undefined;
            var cases: [32]Case = undefined;
            var items: [32]Item = undefined;
            var ok: [32]bool = undefined;
            const signers = [_]Signer{
                Signer.init(200) catch unreachable,
                Signer.init(seed) catch unreachable,
            };
            for (&m, &cases, &items, 0..) |*msg, *c, *it, i| {
                msg.* = @splat(@truncate(i *% seed));
                const pair = signers[i % 2].pair;
                const sig = (pair.sign(msg, null) catch unreachable).toBytes();
                c.* = .{ .signature = sig, .message = msg, .key = pair.public_key.bytes };
                it.* = c.item();
            }
            for (0..4) |_| {
                accept(&items, &ok);
                for (&cases) |*c| {
                    const sig: Ed25519.Signature = .fromBytes(c.signature);
                    const key: Ed25519.PublicKey = .{ .bytes = c.key };
                    verify(sig, c.message, key) catch failed.store(true, .monotonic);
                }
            }
        }
    };
    var failed: std.atomic.Value(bool) = .init(false);
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, i| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{ @as(u8, @intCast(201 + i)), &failed });
    }
    for (threads) |t| t.join();
    try testing.expect(!failed.load(.monotonic));
}

/// Forgets every key and table. Only for tests, with no other thread inside.
fn forgetAll() void {
    slots = std.mem.zeroes(@TypeOf(slots));
    wides = std.mem.zeroes(@TypeOf(wides));
    wide_count.store(0, .monotonic);
    base_build = std.mem.zeroes(Build);
}

test "threads build a new key's tables together and all take the fast route" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const per = 100; // past the thresholds, so every thread wants the tables
    const signer = try Signer.init(250);
    const cases = try testing.allocator.alloc(Case, per);
    defer testing.allocator.free(cases);
    const messages = try testing.allocator.alloc([104]u8, per);
    defer testing.allocator.free(messages);
    for (cases, messages, 0..) |*c, *m, i| {
        m.* = @splat(@truncate(i));
        const sig = (try signer.pair.sign(m, null)).toBytes();
        c.* = .{ .signature = sig, .message = m, .key = signer.key };
    }
    const Worker = struct {
        fn run(list: []const Case, fast: *std.atomic.Value(usize)) void {
            var items: [per]Item = undefined;
            var ok: [per]bool = undefined;
            for (&items, list) |*it, *c| it.* = c.item();
            accept(&items, &ok);
            for (ok) |o| _ = fast.fetchAdd(@intFromBool(o), .monotonic);
        }
    };
    defer restoreMode();
    for (modes()) |mode| {
        setMode(mode);
        forgetAll();
        var fast: std.atomic.Value(usize) = .init(0);
        var threads: [8]std.Thread = undefined;
        for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{ cases, &fast });
        for (threads) |t| t.join();
        try testing.expectEqual(8 * per, fast.load(.monotonic));
        try testing.expect(readyTable(&signer.key) != null);
    }
}

test "an empty slot matches no key, not even all zeros" {
    forgetAll();
    try testing.expectEqual(null, find(&@splat(0)));
    try testing.expectEqual(null, acquire(&@splat(0)));
}

const FuzzCtx = struct {
    fn fuzzOne(_: @This(), smith: *std.testing.Smith) anyerror!void {
        // A valid signature, then one change the fuzzer picks: none, a bit
        // flip anywhere, or its own bytes for R, s or the key.
        var seed: [32]u8 = undefined;
        smith.bytes(&seed);
        var buf: [200]u8 = undefined;
        const len = smith.slice(&buf);
        const pair = Ed25519.KeyPair.generateDeterministic(seed) catch return;
        var c: Case = .{
            .signature = (try pair.sign(buf[0..len], null)).toBytes(),
            .message = buf[0..len],
            .key = pair.public_key.bytes,
        };
        var bytes: [96]u8 = c.signature ++ c.key;
        var raw: [32]u8 = undefined;
        switch (smith.value(u8) % 5) {
            0 => {},
            1 => bytes[smith.value(u8) % 96] ^= @as(u8, 1) << @truncate(smith.value(u8)),
            else => |part| {
                smith.bytes(&raw);
                bytes[32 * (part - 2) ..][0..32].* = raw;
            },
        }
        c.signature = bytes[0..64].*;
        c.key = bytes[64..96].*;
        _ = try expectSame(&.{c});
    }
};

test "verification fuzzes against std" {
    try std.testing.fuzz(FuzzCtx{}, FuzzCtx.fuzzOne, .{});
}
