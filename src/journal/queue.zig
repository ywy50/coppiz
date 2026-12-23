//! The unslotted queue: a member's durable list of locally authored entries
//! that have no slot yet (PRD 0001 *Write path*).
//!
//! An append writes the entry to this file first (durably, so a crash does
//! not lose an acknowledged-as-accepted write), forwards it to the leader,
//! and removes it once the slot lands. At the single-member milestone the
//! leader is the local member, so the queue is written and drained within
//! one append call; its replay on restart is what makes the crash-then-reslot
//! path safe (a redelivered entry is idempotent in the fold).
//!
//! The file is a header plus length-prefixed CRC-checked records of entry
//! bytes, bounded by `sync.unslotted_max_bytes` (local config, provisional
//! default in the node): an append past the bound refuses with
//! `queue_full` rather than evicting anything (OQ 55 overflow behaviour
//! choice). A torn tail is truncated at open — an unacknowledged entry;
//! mid-file corruption is refused (bug 2026-08-28-queue-open-truncates-on-corruption).

const std = @import("std");
const entry = @import("entry.zig");
const store = @import("store.zig");

pub const magic: [4]u8 = "CPPQ".*;
pub const version: u16 = 1;
pub const header_len = 4 + 2;
pub const record_prefix_len = 8; // len u32 | crc u32

pub const QueueError = error{
    QueueFull,
    OutOfMemory,
    Corrupt,
    Truncated,
    BadMagic,
    UnsupportedVersion,
    InputOutput,
};

pub const Queue = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    /// Bytes currently queued (records only, excluding the header).
    queued_bytes: u64,
    max_bytes: u64,
    /// The append durability policy (RFC 0003, Option A): the queue honors
    /// `storage.fsync` like the store does, so the knob means the same thing
    /// on every component. `clear` never syncs (a lost truncate replays an
    /// idempotent no-op), so the barrier count per append is 2 under
    /// `.every` (queue + store), 1 under `.batched` (queue only, until a
    /// flush point exists), 0 under `.never`.
    fsync: store.Fsync,
    /// The queue file's directory, for the atomic temp-file rename in
    /// `remove` (bug 2026-08-30-queue-remove-not-atomic). Not owned.
    dir: std.Io.Dir,

    /// Opens (or creates) the queue file and recovers a torn tail.
    pub fn open(
        allocator: std.mem.Allocator,
        io: std.Io,
        dir: std.Io.Dir,
        max_bytes: u64,
        fsync: store.Fsync,
    ) anyerror!Queue {
        // truncate=false: an existing queue must survive an open. The
        // created file is opened read-write (createFile's `read` flag is
        // about access, not mode; an existing file is reopened read-write).
        const file = dir.createFile(io, "unslotted.queue", .{
            .read = true,
            .truncate = false,
            .permissions = store.data_file_perm,
        }) catch |err| blk: {
            if (err != error.PathAlreadyExists) return err;
            break :blk try dir.openFile(io, "unslotted.queue", .{ .mode = .read_write });
        };
        errdefer file.close(io);

        var len = try file.length(io);
        if (len < header_len) {
            // A brand-new (or truncated-before-the-header) file: write the
            // header and treat the file as empty.
            try file.setLength(io, header_len);
            var header: [header_len]u8 = undefined;
            writeHeader(&header);
            try file.writePositionalAll(io, &header, 0);
            len = header_len;
        } else {
            var header: [header_len]u8 = undefined;
            const n = try file.readPositionalAll(io, &header, 0);
            if (n != header.len) return error.Truncated;
            if (!std.mem.eql(u8, header[0..4], &magic)) {
                // A file of exactly one header whose magic is wrong is the
                // crash window between `setLength` and the header write
                // below (a fresh file's first-ever open): rewrite it as
                // empty, as the store does for a sub-header segment (bug
                // 2026-08-30-queue-fresh-header-window). Anything larger
                // with a bad magic is genuine corruption.
                if (len > header_len) return error.BadMagic;
                try file.setLength(io, header_len);
                var fresh: [header_len]u8 = undefined;
                writeHeader(&fresh);
                try file.writePositionalAll(io, &fresh, 0);
            } else if (std.mem.readInt(u16, header[4..6], .little) != version) {
                return error.UnsupportedVersion;
            }
        }

        // Scan records; a torn tail is truncated, mid-file corruption is
        // refused (a valid record after the break means the damage is not a
        // crash's partial tail, and truncating would drop acknowledged
        // entries — bug 2026-08-28-queue-open-truncates-on-corruption).
        const records_len = len - header_len;
        const records = try allocator.alloc(u8, @intCast(records_len));
        defer allocator.free(records);
        const m = try file.readPositionalAll(io, records, header_len);
        if (m != records.len) return error.Truncated;
        var off: usize = 0;
        var good: usize = 0;
        while (off < records.len) {
            const rec_len = scanRecord(records[off..]) catch break;
            off += rec_len;
            good = off;
        }
        if (off != records.len) {
            // A torn tail is the crash's partial write at the file's end and
            // may be truncated; a break with valid records after it is
            // mid-file damage, and truncating would silently drop entries
            // that were acknowledged and fsynced (PRD 0001 G3, as
            // `Store.openJournal` does).
            if (findValidRecordAfter(records, off)) return error.Corrupt;
            try file.setLength(io, header_len + good);
        }
        if (len != header_len + good) try file.sync(io);

        return .{
            .allocator = allocator,
            .io = io,
            .file = file,
            .queued_bytes = good,
            .max_bytes = max_bytes,
            .fsync = fsync,
            .dir = dir,
        };
    }

    pub fn deinit(self: *Queue) void {
        self.file.close(self.io);
        self.* = undefined;
    }

    /// Appends one entry to the queue; refuses `queue_full` past the bound.
    pub fn append(self: *Queue, en: *const entry.Entry) !void {
        const size = recordSize(en);
        if (self.queued_bytes + size > self.max_bytes) return error.QueueFull;
        const buf = try self.allocator.alloc(u8, size);
        defer self.allocator.free(buf);
        encodeRecord(en, buf);
        const offset = header_len + self.queued_bytes;
        try self.file.writePositionalAll(self.io, buf, offset);
        self.queued_bytes += size;
        // The append barrier honors the knob (RFC 0003, Option A): `.never`
        // risks the tail the way the store's un-fsynced records do, `.every`
        // and `.batched` (until a flush point exists) sync per append.
        if (self.fsync != .never) try self.file.sync(self.io);
    }

    /// Stage a complete group before any slot is written. A crash after
    /// this barrier is handled by the same ordered replay as single writes.
    pub fn stageGroup(self: *Queue, entries: []const entry.Entry) !void {
        if (self.queued_bytes != 0) return error.PendingEntries;
        var total: usize = 0;
        for (entries) |*en| total = try std.math.add(usize, total, recordSize(en));
        if (total > self.max_bytes) return error.QueueFull;
        const bytes = try self.allocator.alloc(u8, total);
        defer self.allocator.free(bytes);
        var offset: usize = 0;
        for (entries) |*en| {
            const size = recordSize(en);
            encodeRecord(en, bytes[offset..][0..size]);
            offset += size;
        }
        try self.file.writePositionalAll(self.io, bytes, header_len);
        self.queued_bytes = total;
        try self.file.sync(self.io);
    }

    /// Iterates the queued entries (for replay at open and after a crash).
    pub fn scan(
        self: *Queue,
        ctx: anytype,
        comptime on_entry: fn (@TypeOf(ctx), *const entry.Entry) anyerror!void,
    ) !void {
        const len = try self.file.length(self.io);
        const records_len = len - header_len;
        const records = try self.allocator.alloc(u8, @intCast(records_len));
        defer self.allocator.free(records);
        const n = try self.file.readPositionalAll(self.io, records, header_len);
        if (n != records.len) return error.Truncated;
        var off: usize = 0;
        while (off < records.len) {
            const rec_len = try scanRecord(records[off..]);
            var en = try entry.decode(records[off + record_prefix_len .. off + rec_len]);
            try on_entry(ctx, &en);
            off += rec_len;
        }
    }

    /// Removes one queued entry by its journal and id — its slot landed. A
    /// missing entry is a no-op (already trimmed). The queue file is
    /// rewritten without it; kept records are copied verbatim from the on-disk
    /// bytes (the decode→re-encode round-trip produced identical bytes and
    /// was pure CPU on the cluster write path, where one slot lands per
    /// forwarded entry).
    pub fn remove(self: *Queue, journal_id: [16]u8, id: entry.Id) !void {
        const len = try self.file.length(self.io);
        const records_len = len - header_len;
        const records = try self.allocator.alloc(u8, @intCast(records_len));
        defer self.allocator.free(records);
        const m = try self.file.readPositionalAll(self.io, records, header_len);
        if (m != records.len) return error.Truncated;
        var kept = std.ArrayListUnmanaged(u8).empty;
        defer kept.deinit(self.allocator);
        var off: usize = 0;
        while (off < records.len) {
            const rec_len = try scanRecord(records[off..]);
            const body = records[off + record_prefix_len .. off + rec_len];
            // The match key comes from a header-only decode (it borrows the
            // payload — no allocation), which also keeps the old scan's
            // magic/version/kind refusal semantics. Kept records are copied
            // as raw spans: the on-disk bytes are already exactly what the
            // old decode→re-encode round-trip produced.
            var en = try entry.decode(body);
            const matches = std.mem.eql(u8, &en.journal, &journal_id) and
                std.mem.eql(u8, &en.author, &id.author) and
                en.author_seq == id.author_seq;
            if (!matches) {
                try kept.appendSlice(self.allocator, records[off .. off + rec_len]);
            }
            off += rec_len;
        }
        if (kept.items.len == @as(usize, @intCast(self.queued_bytes))) return; // nothing to trim
        // Rewrite atomically: write the kept bytes to a temp file and rename
        // it over the queue file. An in-place rewrite left a crash mid-write
        // with a partial kept prefix followed by intact old records, which
        // the next open refused as mid-file corruption (bug
        // 2026-08-30-queue-remove-not-atomic). No sync, per Option A: a
        // crash before the rename leaves the old file, and the trimmed
        // record's replay is an idempotent no-op.
        var header: [header_len]u8 = undefined;
        writeHeader(&header);
        const tmp = try self.dir.createFile(self.io, "unslotted.queue.tmp", .{
            .read = true,
            .truncate = true,
            .permissions = store.data_file_perm,
        });
        errdefer self.dir.deleteFile(self.io, "unslotted.queue.tmp") catch {};
        try tmp.writePositionalAll(self.io, &header, 0);
        try tmp.writePositionalAll(self.io, kept.items, header_len);
        try std.Io.Dir.rename(
            self.dir,
            "unslotted.queue.tmp",
            self.dir,
            "unslotted.queue",
            self.io,
        );
        // The temp handle now names the queue file; the old handle names an
        // inode the rename unlinked — swap it out and close it.
        const old = self.file;
        self.file = tmp;
        old.close(self.io);
        self.queued_bytes = @intCast(kept.items.len);
    }

    /// `remove` for several entries, with one read and at most one rewrite of
    /// the file. The file ends up as the single removals would leave it.
    pub fn removeAll(self: *Queue, ids: []const entry.ScopedId) !void {
        if (self.queued_bytes == 0 or ids.len == 0) return;
        const len = try self.file.length(self.io);
        const bytes = try self.allocator.alloc(u8, @intCast(len));
        defer self.allocator.free(bytes);
        const records = bytes[header_len..];
        if (try self.file.readPositionalAll(self.io, records, header_len) != records.len)
            return error.Truncated;
        var kept: usize = 0;
        var moved = false;
        var off: usize = 0;
        while (off < records.len) {
            const rec_len = try scanRecord(records[off..]);
            const en = try entry.decode(records[off + record_prefix_len .. off + rec_len]);
            const goes = for (ids) |id| {
                if (std.meta.eql(id, en.scopedId())) break true;
            } else false;
            if (!goes) {
                if (kept != off) {
                    moved = true;
                    @memmove(records[kept..][0..rec_len], records[off..][0..rec_len]);
                }
                kept += rec_len;
            }
            off += rec_len;
        }
        if (kept == records.len) return;
        if (!moved) {
            // Only the end of the file goes; see `clear`.
            try self.file.setLength(self.io, header_len + kept);
            self.queued_bytes = kept;
            return;
        }
        // By rename, for the reason `remove` gives.
        writeHeader(bytes[0..header_len]);
        const tmp = try self.dir.createFile(self.io, "unslotted.queue.tmp", .{
            .read = true,
            .truncate = true,
            .permissions = store.data_file_perm,
        });
        errdefer {
            tmp.close(self.io);
            self.dir.deleteFile(self.io, "unslotted.queue.tmp") catch {};
        }
        try tmp.writePositionalAll(self.io, bytes[0 .. header_len + kept], 0);
        try std.Io.Dir.rename(
            self.dir,
            "unslotted.queue.tmp",
            self.dir,
            "unslotted.queue",
            self.io,
        );
        const old = self.file;
        self.file = tmp;
        old.close(self.io);
        self.queued_bytes = kept;
    }

    /// Empties the queue (all queued entries have been slotted).
    pub fn clear(self: *Queue) !void {
        // No sync (RFC 0003, Option A): the entry is removed from the queue
        // only after the slot is stored, and a crash that loses the truncate
        // just replays an idempotent no-op — the barrier was redundant under
        // every setting.
        try self.file.setLength(self.io, header_len);
        self.queued_bytes = 0;
    }
};

fn writeHeader(buf: *[header_len]u8) void {
    buf[0..4].* = magic;
    std.mem.writeInt(u16, buf[4..6], version, .little);
}

fn recordSize(en: *const entry.Entry) usize {
    return record_prefix_len + entry.header_len + en.payload.len;
}

fn encodeRecord(en: *const entry.Entry, buf: []u8) void {
    std.mem.writeInt(u32, buf[0..4], @intCast(buf.len - record_prefix_len), .little);
    var header: [entry.header_len]u8 = undefined;
    entry.encodeHeader(en, &header);
    @memcpy(buf[record_prefix_len .. record_prefix_len + entry.header_len], &header);
    @memcpy(buf[record_prefix_len + entry.header_len ..], en.payload);
    const crc = std.hash.Crc32.hash(buf[record_prefix_len..]);
    std.mem.writeInt(u32, buf[4..8], crc, .little);
}

/// Whether any valid record begins at or after `from` — the test that tells
/// a torn tail (nothing valid follows) from mid-file corruption (valid data
/// follows; refusing beats truncating away good records). Byte-wise because
/// a torn write can start at any byte.
fn findValidRecordAfter(records: []const u8, from: usize) bool {
    var off = from;
    while (off < records.len) : (off += 1) {
        const rec_len = scanRecord(records[off..]) catch continue;
        _ = entry.decode(records[off + record_prefix_len .. off + rec_len]) catch continue;
        return true;
    }
    return false;
}

/// Validates one record's prefix and CRC, returning its total length.
fn scanRecord(bytes: []const u8) error{ Truncated, BadCrc }!usize {
    if (bytes.len < record_prefix_len) return error.Truncated;
    const body_len = std.mem.readInt(u32, bytes[0..4], .little);
    if (body_len < entry.header_len) return error.BadCrc;
    // usize arithmetic: `record_prefix_len` is a comptime_int, so a bare
    // `record_prefix_len + body_len` computes in u32 and a body_len near max
    // u32 overflows the sum (bug 2026-08-29-entry-decode-payload-len-overflow,
    // the same shape as 2026-08-28-sweep3-record-length-overflow).
    const total = @as(usize, body_len) + record_prefix_len;
    if (total > bytes.len) return error.Truncated;
    const body = bytes[record_prefix_len..total];
    const want_crc = std.mem.readInt(u32, bytes[4..8], .little);
    if (std.hash.Crc32.hash(body) != want_crc) return error.BadCrc;
    return total;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const test_alloc = std.testing.allocator;
const tio = std.testing.io;

const TestEnv = struct {
    tmp: std.testing.TmpDir,

    fn init() TestEnv {
        return .{ .tmp = std.testing.tmpDir(.{}) };
    }

    fn deinit(self: *TestEnv) void {
        self.tmp.cleanup();
    }
};

fn testEntry(payload: []const u8) entry.Entry {
    return .{
        .kind = .data,
        .journal = "0123456789abcdef".*,
        .author = "fedcba9876543210".*,
        .author_seq = 1,
        .author_ts_ms = 0,
        .ttl_ms = 0,
        .payload_hash = entry.payloadHash(payload),
        .payload_len = @intCast(payload.len),
        .payload_omitted = false,
        .signature = @as([64]u8, @splat(0)),
        .payload = payload,
    };
}

test "queue appends, scans, clears and survives reopen" {
    var env = TestEnv.init();
    defer env.deinit();

    {
        var queue = try Queue.open(test_alloc, tio, env.tmp.dir, 1 << 20, .every);
        defer queue.deinit();
        const one = testEntry("one");
        try queue.append(&one);
        const two = testEntry("two");
        try queue.append(&two);

        var seen: usize = 0;
        try queue.scan(&seen, struct {
            fn cb(c: *usize, en: *const entry.Entry) anyerror!void {
                try std.testing.expectEqualStrings(if (c.* == 0) "one" else "two", en.payload);
                c.* += 1;
            }
        }.cb);
        try std.testing.expectEqual(@as(usize, 2), seen);

        try queue.clear();
        try std.testing.expectEqual(@as(u64, 0), queue.queued_bytes);
    }

    // Reopen: the cleared queue stays empty.
    var queue = try Queue.open(test_alloc, tio, env.tmp.dir, 1 << 20, .every);
    defer queue.deinit();
    var seen: usize = 0;
    try queue.scan(&seen, struct {
        fn cb(c: *usize, _: *const entry.Entry) anyerror!void {
            c.* += 1;
        }
    }.cb);
    try std.testing.expectEqual(@as(usize, 0), seen);
}

test "the queue bound refuses with queue_full and a test trips it (G6)" {
    var env = TestEnv.init();
    defer env.deinit();
    // One 70-byte-payload record is 242 bytes; 250 fits exactly one.
    var queue = try Queue.open(test_alloc, tio, env.tmp.dir, 250, .every);
    defer queue.deinit();

    var big_payload = @as([70]u8, @splat(0x41));
    const one = testEntry(&big_payload);
    try queue.append(&one);
    const two = testEntry(&big_payload);
    try std.testing.expectError(error.QueueFull, queue.append(&two));
    // The queue is unchanged by the refusal.
    try std.testing.expectEqual(@as(u64, 242), queue.queued_bytes);
}

test "a torn tail in the queue is truncated at open" {
    var env = TestEnv.init();
    defer env.deinit();
    {
        var queue = try Queue.open(test_alloc, tio, env.tmp.dir, 1 << 20, .every);
        const one = testEntry("one");
        try queue.append(&one);
        const two = testEntry("two");
        try queue.append(&two);
        queue.deinit();
    }

    // Corrupt the tail by truncating the file mid-record.
    const file = try env.tmp.dir.openFile(tio, "unslotted.queue", .{ .mode = .read_write });
    defer file.close(tio);
    const len = try file.length(tio);
    try file.setLength(tio, len - 10);

    var queue = try Queue.open(test_alloc, tio, env.tmp.dir, 1 << 20, .every);
    defer queue.deinit();
    var seen: usize = 0;
    try queue.scan(&seen, struct {
        fn cb(c: *usize, _: *const entry.Entry) anyerror!void {
            c.* += 1;
        }
    }.cb);
    try std.testing.expectEqual(@as(usize, 1), seen);
}

test "mid-file corruption is refused at open, not truncated away" {
    var env = TestEnv.init();
    defer env.deinit();
    {
        var queue = try Queue.open(test_alloc, tio, env.tmp.dir, 1 << 20, .every);
        const one = testEntry("one");
        try queue.append(&one);
        const two = testEntry("two");
        try queue.append(&two);
        queue.deinit();
    }

    // Flip one payload byte of the first record, leaving the second record
    // intact after it. A torn tail can never have valid data after the
    // break, so opening must refuse instead of silently dropping the
    // acknowledged second entry.
    const file = try env.tmp.dir.openFile(tio, "unslotted.queue", .{ .mode = .read_write });
    defer file.close(tio);
    const pos = header_len + record_prefix_len + entry.header_len + 1;
    var one_byte: [1]u8 = undefined;
    const n = try file.readPositionalAll(tio, &one_byte, pos);
    try std.testing.expectEqual(@as(usize, 1), n);
    one_byte[0] ^= 0x40;
    try file.writePositionalAll(tio, &one_byte, pos);

    try std.testing.expectError(
        error.Corrupt,
        Queue.open(test_alloc, tio, env.tmp.dir, 1 << 20, .every),
    );
}

test "an unknown queue version is refused" {
    var env = TestEnv.init();
    defer env.deinit();
    {
        var queue = try Queue.open(test_alloc, tio, env.tmp.dir, 1 << 20, .every);
        queue.deinit();
    }
    const file = try env.tmp.dir.openFile(tio, "unslotted.queue", .{ .mode = .read_write });
    defer file.close(tio);
    var version_buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &version_buf, version + 1, .little);
    try file.writePositionalAll(tio, &version_buf, 4);

    try std.testing.expectError(
        error.UnsupportedVersion,
        Queue.open(test_alloc, tio, env.tmp.dir, 1 << 20, .every),
    );
}

test "remove trims exactly one queued entry by journal and id" {
    var env = TestEnv.init();
    defer env.deinit();
    var queue = try Queue.open(test_alloc, tio, env.tmp.dir, 1 << 20, .every);
    defer queue.deinit();

    const jid = "0123456789abcdef".*;
    const other_jid = "fedcba9876543210".*;
    var one = testEntry("one");
    one.journal = jid;
    one.author_seq = 1;
    var two = testEntry("two");
    two.journal = jid;
    two.author_seq = 2;
    // A second journal can carry the same (author, author_seq) pair; the
    // journal is part of the key.
    var other = testEntry("other");
    other.journal = other_jid;
    other.author_seq = 2;
    try queue.append(&one);
    try queue.append(&two);
    try queue.append(&other);

    try queue.remove(jid, one.id());
    var seen = std.ArrayListUnmanaged([]const u8).empty;
    defer {
        for (seen.items) |item| test_alloc.free(item);
        seen.deinit(test_alloc);
    }
    try queue.scan(&seen, struct {
        fn cb(list: *std.ArrayListUnmanaged([]const u8), en: *const entry.Entry) anyerror!void {
            try list.append(test_alloc, try test_alloc.dupe(u8, en.payload));
        }
    }.cb);
    try std.testing.expectEqual(@as(usize, 2), seen.items.len);
    try std.testing.expectEqualStrings("two", seen.items[0]);
    try std.testing.expectEqualStrings("other", seen.items[1]);

    // Removing again is a no-op; the same id in the other journal survives.
    try queue.remove(jid, one.id());
    var count: usize = 0;
    try queue.scan(&count, struct {
        fn cb(c: *usize, _: *const entry.Entry) anyerror!void {
            c.* += 1;
        }
    }.cb);
    try std.testing.expectEqual(@as(usize, 2), count);
}

test "queue honors the fsync knob: append and clear work under .never" {
    // RFC 0003 Option A: the queue's append barrier follows `storage.fsync`
    // (nothing under `.never`) and `clear` never syncs. The observable
    // behavior is unchanged — the file is written either way, and the
    // fsync count per knob is strace-verified in the RFC's report.
    var env = TestEnv.init();
    defer env.deinit();

    {
        var queue = try Queue.open(test_alloc, tio, env.tmp.dir, 1 << 20, .never);
        defer queue.deinit();
        try std.testing.expectEqual(store.Fsync.never, queue.fsync);
        const one = testEntry("one");
        try queue.append(&one);
        var seen: usize = 0;
        try queue.scan(&seen, struct {
            fn cb(c: *usize, en: *const entry.Entry) anyerror!void {
                try std.testing.expectEqualStrings("one", en.payload);
                c.* += 1;
            }
        }.cb);
        try std.testing.expectEqual(@as(usize, 1), seen);
        try queue.clear();
        try std.testing.expectEqual(@as(usize, 0), queue.queued_bytes);
    }
    // The file survives reopen under the knob too.
    {
        var queue = try Queue.open(test_alloc, tio, env.tmp.dir, 1 << 20, .batched);
        defer queue.deinit();
        try std.testing.expectEqual(store.Fsync.batched, queue.fsync);
        var count: usize = 0;
        try queue.scan(&count, struct {
            fn cb(c: *usize, _: *const entry.Entry) anyerror!void {
                c.* += 1;
            }
        }.cb);
        try std.testing.expectEqual(@as(usize, 0), count);
    }
}

test "a queue record length near max u32 is Truncated, not a wrap-around slice" {
    // Bug 2026-08-29-entry-decode-payload-len-overflow: `record_prefix_len` is
    // a comptime_int, so the bounds check computed in u32 and a body_len near
    // max u32 wrapped past it. A corrupt queue file must be refused.
    var env = TestEnv.init();
    defer env.deinit();
    {
        var q = try Queue.open(test_alloc, tio, env.tmp.dir, 1 << 20, .every);
        const one = testEntry("one");
        try q.append(&one);
        q.deinit();
    }
    const file = try env.tmp.dir.openFile(tio, "unslotted.queue", .{ .mode = .read_write });
    defer file.close(tio);
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, 0xFFFF_FFF8, .little);
    try file.writePositionalAll(tio, &len_buf, header_len);

    // The single record is now a torn tail: the queue truncates it away
    // instead of panicking on the overflowing sum.
    var q = try Queue.open(test_alloc, tio, env.tmp.dir, 1 << 20, .every);
    defer q.deinit();
    try std.testing.expectEqual(@as(u64, 0), q.queued_bytes);
}

test "removing several entries at once leaves the file that single removals leave" {
    const jid = "0123456789abcdef".*;
    var prng = std.Random.DefaultPrng.init(3);
    const random = prng.random();
    for (0..60) |_| {
        var files: [2][]u8 = undefined;
        const count = 1 + random.uintLessThan(usize, 9);
        const gone = random.int(u16);
        for (&files, 0..) |*file, at_once| {
            var env = TestEnv.init();
            defer env.deinit();
            var queue = try Queue.open(test_alloc, tio, env.tmp.dir, 1 << 20, .never);
            defer queue.deinit();
            var ids: [10]entry.ScopedId = undefined;
            var n: usize = 0;
            for (0..count + 1) |i| {
                var en = testEntry(("payloads" ++ "differ")[0 .. i % 14]);
                en.author_seq = i;
                // The last one is asked for but was never queued.
                if (i < count) try queue.append(&en);
                if (i == count or gone >> @intCast(i) & 1 == 1) {
                    ids[n] = en.scopedId();
                    n += 1;
                }
            }
            if (at_once == 1) {
                try queue.removeAll(ids[0..n]);
            } else for (ids[0..n]) |id| try queue.remove(jid, id.id);
            file.* = try env.tmp.dir.readFileAlloc(tio, "unslotted.queue", test_alloc, .unlimited);
            try std.testing.expectEqual(file.len - header_len, queue.queued_bytes);
        }
        defer for (files) |file| test_alloc.free(file);
        try std.testing.expectEqualSlices(u8, files[0], files[1]);
    }
}
