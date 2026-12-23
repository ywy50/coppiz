//! The part of signing that profits from a richer CPU than the baseline.
//!
//! build.zig compiles copies of this file and the three it imports with BMI2
//! and with AVX-512 IFMA; `sign.zig` picks a copy at run time. They import
//! nothing else of the project, and only arrays and slices of plain integers
//! cross the boundary, since each copy has types of its own.
//!
//! Constant time throughout: see `basemul.zig`, `sha512.zig`, `scalar.zig`.

const std = @import("std");
const builtin = @import("builtin");
pub const basemul = @import("basemul.zig");
pub const scalar = @import("scalar.zig");
pub const sha512 = @import("sha512.zig");

/// The most messages one call signs. They share a field inversion, and the
/// hashes run side by side where the messages have one length.
pub const batch = basemul.batch;

/// Fills in one signature per message. `secret` is the clamped scalar and
/// `prefix` the other half of the expanded key. False if a nonce is zero mod
/// L, which std refuses: a hash nobody has ever seen.
pub fn sign(
    table: *align(64) const basemul.Table,
    secret: *const u256,
    prefix: *const [32]u8,
    public: *const [32]u8,
    messages: []const []const u8,
    out: [][64]u8,
) bool {
    const n = messages.len;
    if (n > batch or n != out.len) @panic("batch of the wrong size");
    // Safe builds fill undefined memory, here 10 KiB a call. Every slice below
    // is of the first n of `batch` elements.
    @setRuntimeSafety(builtin.mode == .debug);
    var heads: [batch][64]u8 = undefined;
    for (heads[0..n]) |*head| head[0..32].* = prefix.*;
    var nonces: [batch]u256 = undefined;
    hashAll(32, heads[0..n], messages, nonces[0..n]);
    var zero = false;
    for (nonces[0..n]) |nonce| zero = zero or nonce == 0;
    if (zero) return false;

    var points: [batch][32]u8 = undefined;
    basemul.encodeMultiples(table, nonces[0..n], points[0..n]);
    for (heads[0..n], points[0..n]) |*head, *r| {
        head[0..32].* = r.*;
        head[32..].* = public.*;
    }
    var challenges: [batch]u256 = undefined;
    hashAll(64, heads[0..n], messages, challenges[0..n]);
    for (out, points[0..n], challenges[0..n], nonces[0..n]) |*signature, *r, challenge, nonce| {
        signature[0..32].* = r.*;
        const s = scalar.mulAdd(challenge, secret.*, nonce);
        std.mem.writeInt(u256, signature[32..], s, .little);
    }
    return true;
}

/// out[i] = SHA-512(heads[i][0..head] ++ messages[i]) mod L.
fn hashAll(
    comptime head: usize,
    heads: []const [64]u8,
    messages: []const []const u8,
    out: []u256,
) void {
    var i: usize = 0;
    if (sha512.width != 0) while (messages.len - i > 1) {
        // A short group repeats its last message in the lanes left over.
        const n = @min(sha512.width, messages.len - i);
        var h: [sha512.width]*const [head]u8 = undefined;
        var m: [sha512.width][]const u8 = undefined;
        for (&h, &m, 0..) |*lane_head, *message, lane| {
            lane_head.* = heads[i + @min(lane, n - 1)][0..head];
            message.* = messages[i + @min(lane, n - 1)];
        }
        const digests = sha512.hashLanes(head, &h, &m) orelse break;
        for (out[i..][0..n], digests[0..n]) |*x, *digest| x.* = fromDigest(digest);
        i += n;
    };
    for (heads[i..], messages[i..], out[i..]) |*h, message, *x|
        x.* = fromDigest(&sha512.hash(h[0..head], message));
}

/// The digest's bytes are the number's, least significant first.
inline fn fromDigest(digest: *const sha512.Digest) u256 {
    var x: [8]u64 = undefined;
    inline for (&x, digest) |*word, d| word.* = @byteSwap(d);
    return scalar.reduce(x);
}
