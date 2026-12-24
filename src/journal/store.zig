//! On-disk storage: one directory per member, one subdirectory per journal
//! (PRD 0001 *Storage*).
//!
//! A journal subdirectory is named for the journal's id in lowercase hex,
//! never for its name: the name is a mutable setting, and keying a
//! directory by a chosen string drags filesystem naming rules into journal
//! identity. Inside it, segments hold slots and entries in chain order;
//! a segment behind the head is **sealed** — a recorded hash, never appended
//! to again — and the head segment carries new appends until it reaches the
//! seal threshold. A torn tail write fails its CRC at open and is truncated
//! there; the entries lost were never acknowledged past `local`.
//!
//! Compaction and truncation write new files beside the old ones and then
//! delete those. After a crash the open keeps the set whose records reach
//! furthest (ADR 0014). Loading and rewriting go through a bounded window,
//! so neither holds a whole segment.
//!
//! The data directory is locked to one process (OQ 47): a `LOCK` file holds
//! an exclusive OS file lock that dies with the process, so a kill -9 does
//! not strand the directory.
//!
//! All file I/O goes through the caller's `std.Io` (the host's event loop or
//! a Threaded instance); operations are synchronous from the caller's
//! perspective at this milestone.

const std = @import("std");
const entry = @import("entry.zig");
const slot = @import("slot.zig");
const segment = @import("segment.zig");
const chain = @import("chain.zig");
const queue = @import("queue.zig");

/// `storage.fsync` (local config): how durably an append is acknowledged.
/// `every` fsyncs each record (the leader default; a single member is its
/// own leader); `batched` fsyncs on close/flush; `never` risks the tail.
pub const Fsync = enum {
    every,
    batched,
    never,
};

/// Record-region size at which the head segment is sealed and a new one
/// starts. Not a settings key (PRD 0004's local-config examples do not name
/// one); constant for now.
pub const seal_threshold_default: u64 = 64 * 1024 * 1024;

/// Owner-only mode for the store's data files (segments, and the queue and
/// pending-admission records the node writes beside them). `default_file`
/// is 0o666 masked by umask, which would leave the journal's contents
/// group- and world-readable — the same exposure `member.key` opts out of.
pub const data_file_perm: std.Io.File.Permissions = .fromMode(0o600);

pub const OpenOptions = struct {
    streaming: bool = false,
    fsync: Fsync = .every,
    seal_threshold: u64 = seal_threshold_default,
    /// The caller slots what the queue file still holds right after the
    /// open. A hole in records that all wait there is then no loss.
    queue_replays: bool = false,
};

/// The store's open can fail with any storage error; the ones the CLI and
/// tests name are `AlreadyOpen`, `Corrupt` (G3), and `UnsupportedVersion`
/// (G5).
pub const OpenError = error{
    AlreadyOpen,
    OutOfMemory,
    Corrupt,
    JournalIdMismatch,
    EmptyJournal,
    BadMagic,
    UnsupportedVersion,
    Truncated,
    InputOutput,
} || std.Io.Dir.OpenError || std.Io.File.OpenError || std.Io.File.LockError;

const Sha256 = @import("../crypto/hash.zig").Sha256;

/// The most a group encodes before it writes. Measured per 4 MiB written:
/// past this size, touching fresh pages costs more than the calls it saves.
pub const write_buffer_max: usize = 256 << 10;

/// A record this large is written straight from its payload: by now the
/// extra call is cheaper than copying the payload next to its neighbours.
pub const write_direct_min: usize = 32 << 10;

/// Writes one record whose payload still sits in the caller's buffer.
pub fn writeRecord(
    file: std.Io.File,
    io: std.Io,
    head: []const u8,
    payload: []const u8,
    offset: u64,
) !void {
    var n: usize = 0;
    while (n < head.len) n += try file.writePositional(io, &.{ head[n..], payload }, offset + n);
    try file.writePositionalAll(io, payload[n - head.len ..], offset + n);
}

/// The window of `streamFrom`.
const walk_len = 256 * 1024;

/// Bytes about to be overwritten by a file read. `alloc` would first fill
/// them with 0xaa in a safe build, which costs as much as the read.
fn rawBytes(allocator: std.mem.Allocator, len: u64) error{OutOfMemory}![]u8 {
    if (len == 0) return &.{};
    const n = std.math.cast(usize, len) orelse return error.OutOfMemory;
    return (allocator.rawAlloc(n, .@"1", @returnAddress()) orelse return error.OutOfMemory)[0..n];
}

/// One open segment file.
const Segment = struct {
    file: std.Io.File,
    ordinal: u64 = 0,
    // Enabled only for a local append-only writer exporting prefix tokens.
    digest: ?Sha256 = null,
    /// Record region size; records start at `segment.header_len`.
    records_len: u64,
    sealed: bool,
};

/// Where a position lives: the segment (by index into `segments`) and the
/// offset of its record within that segment's file. Sealed segments are
/// immutable and the head appends, so an entry never moves — except
/// compaction, which rebuilds the index.
const IndexEntry = struct {
    segment: usize,
    offset: u64,
};

/// Position -> `IndexEntry` in four bytes per record. A chain numbers its
/// slots one by one within an epoch, so consecutive records of one segment
/// share a run: its first position, and each record's distance from the
/// run's first byte. Positions may still arrive in any order (the store
/// indexes what is on disk, the fold judges it), and the latest `put` of a
/// position wins, as in a map.
const PositionIndex = struct {
    const Run = struct { first: slot.Position, at: IndexEntry, start: usize };

    allocator: std.mem.Allocator,
    runs: std.ArrayListUnmanaged(Run) = .empty,
    /// Every run's distances, back to back; a run ends where the next starts.
    offsets: std.ArrayListUnmanaged(u32) = .empty,
    /// Every put so far went past the one before it.
    ordered: bool = true,

    fn init(allocator: std.mem.Allocator) PositionIndex {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *PositionIndex) void {
        self.runs.deinit(self.allocator);
        self.offsets.deinit(self.allocator);
    }

    fn put(self: *PositionIndex, position: slot.Position, at: IndexEntry) !void {
        try self.offsets.ensureUnusedCapacity(self.allocator, 1);
        var ordered = self.ordered;
        if (self.runs.getLastOrNull()) |run| {
            const n = self.offsets.items.len - run.start;
            if (position.epoch == run.first.epoch and position.seq >= run.first.seq and
                position.seq - run.first.seq == n and at.segment == run.at.segment and
                at.offset >= run.at.offset and
                at.offset - run.at.offset <= std.math.maxInt(u32))
            {
                self.offsets.appendAssumeCapacity(@intCast(at.offset - run.at.offset));
                return;
            }
            ordered = ordered and self.follows(position);
        }
        try self.runs.append(self.allocator, .{
            .first = position,
            .at = at,
            .start = self.offsets.items.len,
        });
        self.offsets.appendAssumeCapacity(0);
        self.ordered = ordered;
    }

    fn get(self: *const PositionIndex, position: slot.Position) ?IndexEntry {
        const runs = self.runs.items;
        // In order, only the last run starting at or before the position can
        // hold it. Out of order, the latest run that does is the latest put.
        var i = if (self.ordered) std.sort.upperBound(Run, runs, position, struct {
            fn order(target: slot.Position, run: Run) std.math.Order {
                return target.order(run.first);
            }
        }.order) else runs.len;
        const stop = if (self.ordered) i -| 1 else 0;
        while (i > stop) {
            i -= 1;
            const run = runs[i];
            if (position.epoch != run.first.epoch or position.seq < run.first.seq) continue;
            const end = if (i + 1 < runs.len) runs[i + 1].start else self.offsets.items.len;
            if (position.seq - run.first.seq >= end - run.start) continue;
            const n: usize = @intCast(position.seq - run.first.seq);
            return .{
                .segment = run.at.segment,
                .offset = run.at.offset + self.offsets.items[run.start + n],
            };
        }
        return null;
    }

    /// The first position that is not before `position`, null if all are.
    fn firstFrom(self: *const PositionIndex, position: slot.Position) ?slot.Position {
        if (!self.ordered) return position;
        const runs = self.runs.items;
        const i = std.sort.upperBound(Run, runs, position, struct {
            fn order(target: slot.Position, run: Run) std.math.Order {
                return target.order(run.first);
            }
        }.order);
        if (i != 0) {
            const run = runs[i - 1];
            const end = if (i < runs.len) runs[i].start else self.offsets.items.len;
            if (position.epoch == run.first.epoch and
                position.seq - run.first.seq < end - run.start) return position;
        }
        return if (i < runs.len) runs[i].first else null;
    }

    /// Whether `position` is past the one put last.
    fn follows(self: *const PositionIndex, position: slot.Position) bool {
        const run = self.runs.getLastOrNull() orelse return true;
        const n = self.offsets.items.len - run.start;
        const last = slot.Position{ .epoch = run.first.epoch, .seq = run.first.seq + (n - 1) };
        return last.order(position) == .lt;
    }

    /// Puts everything `later` holds, which is of other segments than these.
    fn absorb(self: *PositionIndex, later: *const PositionIndex) !void {
        if (later.runs.items.len == 0) return;
        const base = self.offsets.items.len;
        try self.runs.ensureUnusedCapacity(self.allocator, later.runs.items.len);
        try self.offsets.ensureUnusedCapacity(self.allocator, later.offsets.items.len);
        self.ordered = self.ordered and later.ordered and
            self.follows(later.runs.items[0].first);
        for (later.runs.items) |run| {
            self.runs.appendAssumeCapacity(.{
                .first = run.first,
                .at = run.at,
                .start = base + run.start,
            });
        }
        self.offsets.appendSliceAssumeCapacity(later.offsets.items);
    }

    /// The nth position put, counted from one.
    fn nth(self: *const PositionIndex, n: usize) ?slot.Position {
        if (n == 0 or n > self.offsets.items.len) return null;
        const i = std.sort.upperBound(Run, self.runs.items, n - 1, struct {
            fn order(target: usize, run: Run) std.math.Order {
                return std.math.order(target, run.start);
            }
        }.order) - 1;
        const run = self.runs.items[i];
        return .{ .epoch = run.first.epoch, .seq = run.first.seq + (n - 1 - run.start) };
    }

    /// The position put last.
    fn newest(self: *const PositionIndex) ?slot.Position {
        const run = self.runs.getLastOrNull() orelse return null;
        const n = self.offsets.items.len - run.start;
        return .{ .epoch = run.first.epoch, .seq = run.first.seq + (n - 1) };
    }

    /// Records indexed; one put twice counts twice.
    fn count(self: *const PositionIndex) u32 {
        return std.math.lossyCast(u32, self.offsets.items.len);
    }
};

/// How much of a segment is held in memory while it is walked end to end.
const segment_window: u64 = 1024 * 1024;

/// How many segments an open walks at the same time, a window each.
const segments_ahead = 8;

/// A bounded view moving forward over part of a segment file, so loading,
/// sealing or rewriting a segment costs one pass and never holds all of it.
/// The buffer grows only for a record larger than itself, and never past
/// what the file still has.
const Window = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// How far the buffer grows for the sake of fewer reads.
    limit: u64,
    file: std.Io.File = undefined,
    /// File offsets: the next byte to read, and where the walk stops.
    pos: u64 = 0,
    end: u64 = 0,
    buf: []u8 = &.{},
    /// Read but not yet taken: `buf[start..stop]`.
    start: usize = 0,
    stop: usize = 0,
    /// Fed every byte read, when set.
    hash: ?Sha256 = null,

    fn deinit(self: *Window) void {
        self.allocator.free(self.buf);
    }

    fn rest(self: *const Window) []u8 {
        return self.buf[self.start..self.stop];
    }

    /// Bytes the next record takes, or a record prefix while that is unread.
    fn need(self: *const Window) usize {
        const bytes = self.rest();
        if (bytes.len < segment.record_prefix_len) return segment.record_prefix_len;
        return @as(usize, std.mem.readInt(u32, bytes[0..4], .little)) + segment.record_prefix_len;
    }

    /// Takes the next record if the buffer holds all of it.
    fn record(self: *Window) ?[]u8 {
        const n = self.need();
        if (n > self.stop - self.start) return null;
        defer self.start += n;
        return self.buf[self.start..][0..n];
    }

    /// Whether what is left of the walk is too short for another record.
    fn done(self: *const Window) bool {
        return self.need() - self.rest().len > self.end - self.pos;
    }

    /// Reads on until at least `n` bytes are untaken, which must be left in
    /// the walk. The first `front` bytes of the buffer are the caller's.
    fn fill(self: *Window, front: usize, n: usize) !void {
        const kept = self.rest();
        const left = kept.len + (self.end - self.pos);
        const want = @max(front + n, @min(front + left, self.limit));
        if (self.buf.len < want) {
            const grown = try self.allocator.alloc(u8, @intCast(want));
            @memcpy(grown[0..front], self.buf[0..front]);
            @memcpy(grown[front..][0..kept.len], kept);
            self.allocator.free(self.buf);
            self.buf = grown;
        } else {
            @memmove(self.buf[front..][0..kept.len], kept);
        }
        self.start = front;
        self.stop = front + kept.len;
        const room = self.buf[self.stop..];
        const fresh = room[0..@intCast(@min(room.len, self.end - self.pos))];
        if (try self.file.readPositionalAll(self.io, fresh, self.pos) != fresh.len)
            return error.Truncated;
        if (self.hash) |*hash| hash.update(fresh);
        self.stop += fresh.len;
        self.pos += fresh.len;
    }

    /// Reads what is left without keeping it: for the hash, or because a
    /// file that can not be read is reported before a record that is wrong.
    fn skim(self: *Window) !void {
        while (self.pos < self.end) {
            self.start = self.stop;
            try self.fill(0, 1);
        }
    }

    /// Starts over at a segment's first record; the first `front` bytes of
    /// the buffer stay the caller's.
    fn source(self: *Window, seg: *const Segment, front: usize) void {
        self.file = seg.file;
        self.pos = segment.header_len;
        self.end = segment.header_len + seg.records_len;
        self.start = front;
        self.stop = front;
    }

    /// The next record of a segment the store has open, null at its end.
    fn next(self: *Window) !?segment.Record {
        while (true) {
            if (self.record()) |bytes| return segment.decodeRecord(bytes) catch |err| {
                try self.skim();
                return err;
            };
            if (self.done()) return self.short();
            try self.fill(0, self.need());
        }
    }

    /// What it means to be `done` with bytes left over: the file no longer
    /// holds what the open found in it.
    fn short(self: *const Window) !?segment.Record {
        if (self.rest().len == 0) return null;
        _ = try segment.decodeRecord(self.rest());
        return error.Truncated;
    }
};

/// Writes a new segment file from the records of old ones, in the buffer
/// they are read into: a rewritten record is never longer than the original,
/// so output gathers in front of the input still to come.
///
/// Until the last write the file ends inside a record. The open-time
/// recovery then sees a torn head, not a complete one, however far a crash
/// let the rewrite get, and keeps the generation it was made from.
const Rewriter = struct {
    /// `w.buf[0..out]` waits to be written at file offset `at`.
    w: Window,
    file: std.Io.File = undefined,
    out: usize = 0,
    at: u64 = 0,

    fn begin(self: *Rewriter, file: std.Io.File, header: segment.Header) !void {
        if (self.w.buf.len < segment.header_len) {
            self.w.buf = try self.w.allocator.realloc(self.w.buf, segment.header_len);
        }
        segment.encodeHeader(header, self.w.buf[0..segment.header_len]);
        self.file = file;
        self.out = segment.header_len;
        self.at = 0;
    }

    /// The source's next record, null at its end. Its payload is only good
    /// until something is written over it with `room`.
    fn next(self: *Rewriter) !?segment.Record {
        while (true) {
            if (self.w.record()) |bytes| return segment.decodeRecord(bytes) catch |err| {
                // What came before it is written first, and may fail first.
                try self.flush(1);
                return err;
            };
            if (self.w.done()) return self.w.short();
            if (self.out > segment.header_len and self.out >= self.w.buf.len / 2)
                try self.flush(1);
            try self.w.fill(self.out, self.w.need());
        }
    }

    /// Room for `n` bytes of output, at most the size of the last record.
    fn room(self: *Rewriter, n: usize) []u8 {
        std.debug.assert(self.out + n <= self.w.start);
        defer self.out += n;
        return self.w.buf[self.out..][0..n];
    }

    /// Outputs the record `next` just returned as it is.
    fn keep(self: *Rewriter, rec: *const segment.Record) void {
        const bytes = self.w.buf[self.w.start - rec.next_offset .. self.w.start];
        @memmove(self.room(bytes.len), bytes);
    }

    /// Writes all but the last `hold` bytes of the output.
    fn flush(self: *Rewriter, hold: usize) !void {
        const n = self.out - hold;
        try self.file.writePositionalAll(self.w.io, self.w.buf[0..n], self.at);
        @memmove(self.w.buf[0..hold], self.w.buf[n..self.out]);
        self.at += n;
        self.out = hold;
    }
};

/// One open journal: its segments in order (last = head), the
/// position -> (segment, offset) index, and the next unused segment
/// ordinal. Ordinals are monotone — a new segment always gets a number
/// no previous file used — because compaction rewrites segments to fresh
/// names and the count-based scheme (`len + 1`) collided with those names
/// (bug 2026-08-28-segment-ordinal-collision-after-compact).
const JournalDir = struct {
    dir: std.Io.Dir,
    segments: std.ArrayListUnmanaged(Segment),
    index: PositionIndex,
    head_records_len: u64,
    next_ordinal: u64,
    /// See `Store.keepLastSeq`; `kept_seq` is the one in the file.
    last_seq: u64 = 0,
    kept_seq: u64 = 0,
};

pub const Store = struct {
    streaming: bool = false,
    archive: [32]u8 = @splat(0),
    control_digest: [32]u8 = @splat(0),
    allocator: std.mem.Allocator,
    io: std.Io,
    data_dir: std.Io.Dir,
    fsync: Fsync,
    seal_threshold: u64,
    lock_file: std.Io.File,
    /// No file is open any more: see `detach`.
    detached: bool = false,
    journals: std.AutoHashMap([16]u8, *JournalDir),
    queue_replays: bool = false,
    /// A fold and its file have gone apart: one has a record that the other
    /// has not. What was written now would chain to a record that is not there,
    /// and no open would take the journal again. So nothing is, until an open
    /// has read the files.
    broken: bool = false,
    /// Tests shrink this to put a window's edge inside every record.
    window: u64 = segment_window,

    /// Opens the data directory and locks it to this process. Takes
    /// ownership of the already-open directory (the caller opens it, e.g.
    /// via `openDirAbsolute` from a CLI path, or `openDir` in tests) from
    /// the moment it is called: `deinit` closes it on success, and every
    /// refusal here closes it too.
    pub fn open(
        allocator: std.mem.Allocator,
        io: std.Io,
        data_dir: std.Io.Dir,
        options: OpenOptions,
    ) anyerror!*Store {
        // Ownership starts here, not at the successful return: every refusal
        // below left the caller's handle open with nobody left to close it,
        // and `Node.open` (which documents the same ownership) has no
        // fallback of its own (bug
        // 2026-08-31-store-open-leaks-the-data-dir-on-refusal).
        errdefer data_dir.close(io);
        const lock_file = data_dir.createFile(io, "LOCK", .{
            .read = true,
            .truncate = false,
        }) catch |err| blk: {
            if (err != error.PathAlreadyExists) return err;
            break :blk try data_dir.openFile(io, "LOCK", .{});
        };
        errdefer lock_file.close(io);
        if (!try lock_file.tryLock(io, .exclusive)) return error.AlreadyOpen;

        const store = try allocator.create(Store);
        errdefer allocator.destroy(store);
        store.* = .{
            .allocator = allocator,
            .io = io,
            .data_dir = data_dir,
            .fsync = options.fsync,
            .queue_replays = options.queue_replays,
            .seal_threshold = options.seal_threshold,
            .lock_file = lock_file,
            .journals = std.AutoHashMap([16]u8, *JournalDir).init(allocator),
        };
        errdefer store.destroyJournals();

        store.streaming = options.streaming;
        if (store.streaming) try store.loadControlOnly() else try store.loadAll(data_dir);
        return store;
    }

    /// Opens the data directory at `data_dir_path` and hands it to `open`.
    /// Convenience for callers that have a path; the returned store borrows
    /// nothing the caller must keep, so this form is self-contained.
    pub fn openPath(
        allocator: std.mem.Allocator,
        io: std.Io,
        data_dir_path: []const u8,
        options: OpenOptions,
    ) anyerror!*Store {
        // No errdefer here: `open` owns the handle from the moment it is
        // handed over, on its refusal paths too, so closing it again would
        // close a descriptor the allocator's own file operations may already
        // have recycled.
        const data_dir = try std.Io.Dir.openDirAbsolute(io, data_dir_path, .{ .iterate = true });
        return open(allocator, io, data_dir, options);
    }

    /// Closes every file and releases the directory lock.
    /// Releases every loaded journal - segment descriptors, index, the
    /// directory handle and the struct - and the map itself. Shared with
    /// `open`'s error path, which would otherwise free the map's table and
    /// leak every journal already loaded when a later one refuses.
    fn destroyJournals(self: *Store) void {
        var it = self.journals.valueIterator();
        while (it.next()) |jd_ptr| {
            const jd = jd_ptr.*;
            if (!self.detached) for (jd.segments.items) |seg| seg.file.close(self.io);
            jd.segments.deinit(self.allocator);
            jd.index.deinit();
            if (!self.detached) jd.dir.close(self.io);
            self.allocator.destroy(jd);
        }
        self.journals.deinit();
    }

    pub fn deinit(self: *Store) void {
        self.destroyJournals();
        if (!self.detached) {
            self.lock_file.unlock(self.io);
            self.lock_file.close(self.io);
            self.data_dir.close(self.io);
        }
        self.allocator.destroy(self);
    }

    /// Indexes records that another process appended to the head segment. On
    /// an error the store has to be opened again.
    pub fn acceptTail(self: *Store, journal_id: [16]u8, records: []const u8) !void {
        const jd = self.journals.get(journal_id) orelse return error.UnknownJournal;
        var off: usize = 0;
        while (off < records.len) {
            const rec = try segment.decodeRecord(records[off..]);
            try jd.index.put(rec.slot.position(), .{
                .segment = jd.segments.items.len - 1,
                .offset = segment.header_len + jd.head_records_len + off,
            });
            off += rec.next_offset;
        }
        jd.head_records_len += records.len;
        jd.segments.items[jd.segments.items.len - 1].records_len = jd.head_records_len;
    }

    /// Closes every file and releases the directory lock, but keeps what is
    /// known about the journals. Until `deinit`, a segment can only be read
    /// after its file has been set again.
    pub fn detach(self: *Store) void {
        var it = self.journals.valueIterator();
        while (it.next()) |jd| {
            for (jd.*.segments.items) |seg| seg.file.close(self.io);
            jd.*.dir.close(self.io);
        }
        self.lock_file.unlock(self.io);
        self.lock_file.close(self.io);
        self.data_dir.close(self.io);
        self.detached = true;
    }

    pub fn hasJournal(self: *const Store, journal_id: [16]u8) bool {
        return self.journals.contains(journal_id);
    }

    /// How many journals the directory already holds. `init` uses it to tell
    /// a fresh data directory from one that has already been bootstrapped.
    pub fn journalCount(self: *const Store) usize {
        return self.journals.count();
    }

    /// How many records a journal's index knows; 0 for an unknown journal.
    pub fn nthPosition(self: *const Store, journal_id: [16]u8, n: usize) ?slot.Position {
        return if (self.journals.get(journal_id)) |jd| jd.index.nth(n) else null;
    }

    /// Where a walk of all records from `position` on starts, null if there are
    /// none. `scanFrom` does not know a position that is not in the journal, and
    /// then reads all of it.
    pub fn firstFrom(
        self: *const Store,
        journal_id: [16]u8,
        position: slot.Position,
    ) ?slot.Position {
        return if (self.journals.get(journal_id)) |jd| jd.index.firstFrom(position) else null;
    }

    /// The slot of the record at a position, without its entry.
    pub fn slotAt(self: *const Store, journal_id: [16]u8, position: slot.Position) !?slot.Slot {
        const jd = self.journals.get(journal_id) orelse return error.UnknownJournal;
        const where = jd.index.get(position) orelse return null;
        var buf: [slot.encoded_len]u8 = undefined;
        const at = where.offset + segment.record_prefix_len;
        const file = jd.segments.items[where.segment].file;
        if (try file.readPositionalAll(self.io, &buf, at) != buf.len) return error.Truncated;
        return slot.decode(&buf);
    }

    pub fn recordCount(self: *const Store, journal_id: [16]u8) usize {
        return if (self.journals.get(journal_id)) |jd| jd.index.count() else 0;
    }

    /// Every journal id the store holds, for the node's open fold.
    pub fn journalIds(self: *const Store, allocator: std.mem.Allocator) ![][16]u8 {
        const ids = try allocator.alloc([16]u8, self.journals.count());
        var i: usize = 0;
        var it = self.journals.keyIterator();
        while (it.next()) |id| {
            ids[i] = id.*;
            i += 1;
        }
        return ids;
    }

    /// Creates a journal's directory and first segment. The journal is
    /// empty (no records); the fold accepts its first slot against
    /// `genesis_prev`.
    pub fn createJournal(self: *Store, journal_id: [16]u8, group_id: [32]u8) !void {
        const name = try journalDirName(self.allocator, journal_id);
        defer self.allocator.free(name);
        // Whether the directory could be made only matters if it is not there.
        const made = self.data_dir.createDir(self.io, name, .default_dir);
        const sub = self.data_dir.openDir(self.io, name, .{ .iterate = true }) catch |err| {
            if (err == error.FileNotFound) try made;
            return err;
        };
        errdefer sub.close(self.io);

        var header_buf: [segment.header_len]u8 = undefined;
        segment.encodeHeader(.{ .journal_id = journal_id, .group_id = group_id }, &header_buf);
        const first_file = try sub.createFile(self.io, "seg-00000001", .{
            .read = true,
            .truncate = false,
            .permissions = data_file_perm,
        });
        errdefer first_file.close(self.io);
        try first_file.writePositionalAll(self.io, &header_buf, 0);
        if (self.fsync != .never) {
            try first_file.sync(self.io);
            try syncDir(sub, self.io);
            try syncDir(self.data_dir, self.io);
        }

        const jd = try self.allocator.create(JournalDir);
        errdefer self.allocator.destroy(jd);
        jd.* = .{
            .dir = sub,
            .segments = .empty,
            .index = .init(self.allocator),
            .head_records_len = 0,
            .next_ordinal = 2,
        };
        try jd.segments.append(self.allocator, .{
            .file = first_file,
            .ordinal = 1,
            .records_len = 0,
            .sealed = false,
        });
        try self.journals.put(journal_id, jd);
    }

    /// Appends one record to the journal's head segment, sealing it first
    /// if it has crossed the threshold. Honors the fsync policy.
    pub fn append(
        self: *Store,
        journal_id: [16]u8,
        sl: *const slot.Slot,
        en: *const entry.Entry,
    ) !void {
        if (self.broken) return error.StoreBroken;
        const jd = self.journals.get(journal_id) orelse return error.UnknownJournal;
        if (jd.head_records_len >= self.seal_threshold) try self.sealHead(jd);

        const head = &jd.segments.items[jd.segments.items.len - 1];
        const size = segment.recordSize(sl, en);
        var record_head: [segment.record_head_len]u8 = undefined;
        segment.encodeRecordHead(sl, en, &record_head);

        const offset = segment.header_len + jd.head_records_len;
        errdefer self.takeBack(head.file, offset);
        try writeRecord(head.file, self.io, &record_head, en.payload, offset);
        if (self.fsync == .every) try head.file.sync(self.io);
        if (!self.streaming) try jd.index.put(sl.position(), .{
            .segment = jd.segments.items.len - 1,
            .offset = offset,
        });
        if (head.digest) |*hash| {
            hash.update(&record_head);
            hash.update(en.payload);
        }
        jd.head_records_len += size;
        head.records_len = jd.head_records_len;
    }

    /// Takes away what an append that failed has left in the file, also when it
    /// was the sync that did: the disk may then never get those bytes, and
    /// the next sync would not say so. The next append writes all of them anew.
    fn takeBack(self: *Store, file: std.Io.File, len: u64) void {
        file.setLength(self.io, len) catch {
            self.broken = true;
        };
    }

    /// Appends consecutive records with the bytes, segment rolls and index
    /// `append` would produce one by one, but as few writes as `buf` allows
    /// and, under `every`, one sync after the last of them.
    ///
    /// A crash can only tear this the way it tears the same records written
    /// singly before their shared sync: the file ends inside some record,
    /// and the next open truncates to the last complete one. A failed write
    /// leaves none of its records in the index, so the caller must close
    /// the store and reopen it (`Node.appendGroup`).
    pub fn appendGroup(
        self: *Store,
        journal_id: [16]u8,
        records: []const segment.Record,
        buf: []u8,
    ) !void {
        if (self.broken) return error.StoreBroken;
        const jd = self.journals.get(journal_id) orelse return error.UnknownJournal;
        const policy = self.fsync;
        if (policy == .every) self.fsync = .batched;
        defer self.fsync = policy;
        var i: usize = 0;
        while (i < records.len) {
            if (jd.head_records_len >= self.seal_threshold) try self.sealHead(jd);
            const first = i;
            var used: usize = 0;
            while (i < records.len) : (i += 1) {
                // The record that crosses the threshold still belongs to
                // this segment; the one after it opens the next.
                if (used != 0 and jd.head_records_len + used >= self.seal_threshold) break;
                const rec = &records[i];
                const size = segment.recordSize(&rec.slot, &rec.entry.?);
                if (size > buf.len - used or size >= write_direct_min) break;
                segment.encodeRecord(&rec.slot, &rec.entry.?, buf[used..][0..size]);
                used += size;
            }
            if (used == 0) {
                try self.append(journal_id, &records[i].slot, &records[i].entry.?);
                i += 1;
                continue;
            }
            const head = &jd.segments.items[jd.segments.items.len - 1];
            var offset = segment.header_len + jd.head_records_len;
            try head.file.writePositionalAll(self.io, buf[0..used], offset);
            if (head.digest) |*hash| hash.update(buf[0..used]);
            jd.head_records_len += used;
            head.records_len = jd.head_records_len;
            if (self.streaming) continue;
            for (records[first..i]) |*rec| {
                try jd.index.put(rec.slot.position(), .{
                    .segment = jd.segments.items.len - 1,
                    .offset = offset,
                });
                offset += segment.recordSize(&rec.slot, &rec.entry.?);
            }
        }
        if (policy == .every) try self.syncHead(journal_id);
    }

    /// Appends a pre-encoded record (len | crc | slot | entry) verbatim:
    /// the bytes a peer sent over the wire are already the store's on-disk
    /// format, so replicating them skips a re-encode and its CRC per slot.
    /// `position` must be the record's own slot position — the index keys on
    /// it. The record's length prefix must agree with the slice length.
    pub fn appendRecord(
        self: *Store,
        journal_id: [16]u8,
        position: slot.Position,
        record: []const u8,
    ) !void {
        if (self.broken) return error.StoreBroken;
        const jd = self.journals.get(journal_id) orelse return error.UnknownJournal;
        if (record.len < segment.record_prefix_len) return error.BadRecord;
        // usize arithmetic: `record_prefix_len` is a comptime_int, so a bare
        // sum computes in u32 and a length prefix near max u32 wraps past the
        // equality check (bug 2026-08-29-entry-decode-payload-len-overflow).
        const size = @as(usize, std.mem.readInt(u32, record[0..4], .little)) +
            segment.record_prefix_len;
        if (size != record.len) return error.BadRecord;
        if (jd.head_records_len >= self.seal_threshold) try self.sealHead(jd);

        const head = &jd.segments.items[jd.segments.items.len - 1];
        const offset = segment.header_len + jd.head_records_len;
        errdefer self.takeBack(head.file, offset);
        try head.file.writePositionalAll(self.io, record, offset);
        if (self.fsync == .every) try head.file.sync(self.io);
        try jd.index.put(position, .{
            .segment = jd.segments.items.len - 1,
            .offset = offset,
        });
        if (head.digest) |*hash| hash.update(record);
        jd.head_records_len += size;
        head.records_len = jd.head_records_len;
    }

    /// Seals the head segment (recorded hash) and opens the next one.
    fn sealHead(self: *Store, jd: *JournalDir) !void {
        const head = &jd.segments.items[jd.segments.items.len - 1];
        const hash = try self.hashRecords(head);
        var seal_buf: [segment.seal_len]u8 = undefined;
        segment.encodeSeal(hash, &seal_buf);
        try head.file.writePositionalAll(
            self.io,
            &seal_buf,
            segment.header_len + head.records_len,
        );
        if (self.fsync != .never) try head.file.sync(self.io);
        head.sealed = true;

        // A fresh ordinal, never a number an existing file already uses:
        // compaction renames segments to high ordinals, so the segment
        // count no longer bounds the names (bug
        // 2026-08-28-segment-ordinal-collision-after-compact). The ordinal
        // is consumed even if the create fails below — skipping a number is
        // harmless, reusing one is data loss. Only once the file of a step
        // that failed is gone does its number come back: left there, without
        // records or even a header, it would stand between two segments.
        const ordinal = jd.next_ordinal;
        jd.next_ordinal += 1;
        const name_buf = try std.fmt.allocPrint(self.allocator, "seg-{d:0>8}", .{ordinal});
        defer self.allocator.free(name_buf);
        const file = try jd.dir.createFile(self.io, name_buf, .{
            .read = true,
            .permissions = data_file_perm,
        });
        errdefer if (jd.dir.deleteFile(self.io, name_buf)) {
            jd.next_ordinal = ordinal;
        } else |_| {
            self.broken = true;
        };
        errdefer file.close(self.io);

        const header = try self.readSegmentHeader(&jd.segments.items[0]);
        var header_buf: [segment.header_len]u8 = undefined;
        segment.encodeHeader(header, &header_buf);
        try file.writePositionalAll(self.io, &header_buf, 0);
        if (self.fsync != .never) {
            try file.sync(self.io);
            try syncDir(jd.dir, self.io);
        }

        var digest: ?Sha256 = null;
        if (head.digest != null) {
            digest = Sha256.init(.{});
            digest.?.update(&header_buf);
        }
        try jd.segments.append(self.allocator, .{
            .file = file,
            .ordinal = ordinal,
            .digest = digest,
            .records_len = 0,
            .sealed = false,
        });
        jd.head_records_len = 0;
        if (self.streaming) {
            self.archiveSeal(hash, segment.header_len + jd.segments.items[0].records_len);
            const old = jd.segments.orderedRemove(0);
            old.file.close(self.io);
        }
    }

    /// sealHead syncs each closed segment under the batched policy.
    pub fn syncHead(self: *Store, id: [16]u8) !void {
        const jd = self.journals.get(id) orelse return error.UnknownJournal;
        try jd.segments.items[jd.segments.items.len - 1].file.sync(self.io);
    }

    /// Makes sure of what an earlier process wrote. If it was killed before its
    /// last sync, the records are there, but a power loss could still take them.
    pub fn syncHeads(self: *Store) !void {
        if (self.fsync == .never) return;
        var it = self.journals.keyIterator();
        while (it.next()) |id| try self.syncHead(id.*);
    }

    /// Hash the initial file bytes once. Later appends extend the hash from
    /// the bytes written, so capturing a prefix never rescans old records.
    pub fn trackPrefix(self: *Store, id: [16]u8) !void {
        const jd = self.journals.get(id) orelse return error.UnknownJournal;
        var largest: u64 = 0;
        for (jd.segments.items) |seg| largest = @max(largest, segment.header_len + seg.records_len);
        const buf = try self.allocator.alloc(u8, @intCast(@min(largest, write_buffer_max)));
        defer self.allocator.free(buf);
        for (jd.segments.items) |*seg| {
            const size = segment.header_len + seg.records_len;
            var hash = Sha256.init(.{});
            var offset: u64 = 0;
            while (offset < size) {
                const part = buf[0..@intCast(@min(buf.len, size - offset))];
                if (try seg.file.readPositionalAll(self.io, part, offset) != part.len)
                    return error.Truncated;
                hash.update(part);
                offset += part.len;
            }
            seg.digest = hash;
        }
    }

    pub fn capturePrefix(self: *Store, id: [16]u8) ![]PrefixSegment {
        const jd = self.journals.get(id) orelse return error.UnknownJournal;
        const parts = try self.allocator.alloc(PrefixSegment, jd.segments.items.len);
        errdefer self.allocator.free(parts);
        for (jd.segments.items, parts) |seg, *part| {
            // Finalize a copy so the writer can extend this segment.
            var hash = seg.digest orelse return error.UntrackedSegment;
            part.* = .{
                .ordinal = seg.ordinal,
                .size = segment.header_len + seg.records_len,
                .sealed = seg.sealed,
                .digest = hash.finalResult(),
            };
        }
        return parts;
    }

    /// Reads one record by position, or null when the position is not
    /// indexed. `buf` must hold the record's bytes (a caller may size it by
    /// the entry's max bytes); the returned record borrows it.
    pub fn read(
        self: *const Store,
        journal_id: [16]u8,
        position: slot.Position,
        buf: []u8,
    ) !?segment.Record {
        const jd = self.journals.get(journal_id) orelse return error.UnknownJournal;
        const where = jd.index.get(position) orelse return null;
        const seg = jd.segments.items[where.segment];
        var prefix: [segment.record_prefix_len]u8 = undefined;
        const n = try seg.file.readPositionalAll(self.io, &prefix, where.offset);
        if (n != prefix.len) return error.Truncated;
        const body_len = std.mem.readInt(u32, prefix[0..4], .little);
        const total = @as(usize, body_len) + segment.record_prefix_len;
        if (buf.len < total) return error.BufferTooSmall;
        const m = try seg.file.readPositionalAll(self.io, buf[0..total], where.offset);
        if (m != total) return error.Truncated;
        // The position is indexed, so the record was intact at open; a
        // record that no longer decodes is corruption, not absence.
        return segment.decodeRecord(buf[0..total]) catch return error.Corrupt;
    }

    /// Keep each region alive until the caller joins its verification workers.
    pub fn replayData(
        self: *const Store,
        fold: *@import("chain.zig").FoldState,
        control: *const @import("chain.zig").FoldState,
    ) !void {
        const jd = self.journals.get(fold.journal_id) orelse return error.UnknownJournal;
        for (jd.segments.items) |seg| {
            const records = try self.readRecordRegion(&seg, 0, seg.records_len);
            defer self.allocator.free(records);
            try fold.replayData(control, records, .reopen);
        }
    }

    /// Enough grains in flight that threads seldom run dry, at 2 MiB in all.
    pub const replay_chunk = 512 * 1024;

    /// `replayData` for a node's open: folds from a few buffers in turn, so
    /// that records are checked while the next are read and memory does not
    /// grow with the journal, unless a single record needs more. The outcome
    /// is that of reading each segment whole before folding it. `chunk` holds
    /// at least the length prefix of a record. The replay ends at `until`
    /// (see `Replay.until`), and at `NeedsEntries` if the fold is `lean`.
    pub fn replayChunks(
        self: *const Store,
        fold: *chain.FoldState,
        control: *const chain.FoldState,
        chunk: u32,
        until: ?slot.Position,
    ) !void {
        const jd = self.journals.get(fold.journal_id) orelse return error.UnknownJournal;
        const all = jd.index.count();
        const count = if (until) |end| @min(all, end.seq) else all;
        var own: chain.Workers = .{ .allocator = self.allocator };
        defer own.deinit();
        // Raw, because `alloc` and `free` would fill the buffers each time.
        var bufs: [4][]u8 = @splat(&.{});
        defer for (bufs) |buf| if (buf.len != 0)
            self.allocator.rawFree(buf, .of(u8), @returnAddress());
        var bytes: u64 = 0;
        for (jd.segments.items) |seg| bytes += seg.records_len;
        const work = chain.Replay.workOf(@intCast(count), @intCast(bytes));
        var replay = try chain.Replay.init(fold, control, .reopen, &own, work);
        defer replay.deinit();
        replay.until = until;
        replay.plain_only = fold.lean;
        var marks: [bufs.len]u32 = @splat(replay.fed());
        var turn: usize = 0;
        for (jd.segments.items) |*seg| {
            const start = replay.fed();
            var off: u64 = 0;
            var want: u64 = chunk;
            while (off < seg.records_len) {
                const len: usize = @intCast(@min(want, seg.records_len - off));
                // Records that still wait for their turn borrow the buffer.
                replay.foldThrough(marks[turn]) catch |err|
                    return self.unlessUnreadable(seg, off, replay.passed(start), err);
                if (bufs[turn].len < len) {
                    const old = bufs[turn];
                    bufs[turn] = &.{};
                    if (old.len != 0) self.allocator.rawFree(old, .of(u8), @returnAddress());
                    const new = self.allocator.rawAlloc(len, .of(u8), @returnAddress());
                    bufs[turn] = (new orelse return error.OutOfMemory)[0..len];
                }
                const buf = bufs[turn][0..len];
                self.readRecords(seg, off, buf) catch |err| {
                    // Before anything in this segment, after all before it.
                    try replay.foldThrough(start);
                    return err;
                };
                const last = off + len == seg.records_len;
                const used = replay.feed(buf, last) catch |err|
                    return self.unlessUnreadable(seg, off + len, replay.passed(start), err);
                if (used == 0) {
                    want = chain.Replay.recordLen(buf).?;
                    continue;
                }
                marks[turn] = replay.fed();
                turn = (turn + 1) % bufs.len;
                off += used;
                want = chunk;
            }
        }
        try replay.finish();
    }

    /// `refusal`, or the error of reading on from `off` when the refused
    /// record is in this segment: a segment that cannot be read to its end is
    /// reported as that, whatever its records are.
    fn unlessUnreadable(
        self: *const Store,
        seg: *const Segment,
        off: u64,
        in_segment: bool,
        refusal: chain.Replay.Error,
    ) !void {
        var buf: [16 * 1024]u8 = undefined;
        var at = off;
        while (in_segment and at < seg.records_len) {
            const part = buf[0..@intCast(@min(buf.len, seg.records_len - at))];
            try self.readRecords(seg, at, part);
            at += part.len;
        }
        return refusal;
    }

    fn readRecords(self: *const Store, seg: *const Segment, off: u64, buf: []u8) !void {
        const n = try seg.file.readPositionalAll(self.io, buf, segment.header_len + off);
        if (n != buf.len) return error.Truncated;
    }

    /// Iterates every record of a journal in chain order, for the open fold.
    /// A compacted record under `retain = none` has no entry; the callback
    /// receives `null` then.
    pub fn scan(
        self: *const Store,
        journal_id: [16]u8,
        ctx: anytype,
        comptime on_record: fn (@TypeOf(ctx), *const slot.Slot, ?*const entry.Entry) anyerror!void,
    ) !void {
        const jd = self.journals.get(journal_id) orelse return error.UnknownJournal;
        for (jd.segments.items) |seg| {
            const records = try self.readRecordRegion(&seg, 0, seg.records_len);
            defer self.allocator.free(records);
            var off: usize = 0;
            while (off < records.len) {
                const rec = try segment.decodeRecord(records[off..]);
                try on_record(ctx, &rec.slot, if (rec.entry) |*en| en else null);
                off += rec.next_offset;
            }
        }
    }

    /// Iterates from `from` when it names an indexed record. A sync cursor
    /// always does after its first page, so later pages avoid rereading the
    /// journal prefix. An arbitrary non-indexed cursor retains `scan`'s
    /// full traversal semantics for callers that need to find the next slot.
    pub fn scanFrom(
        self: *const Store,
        journal_id: [16]u8,
        from: slot.Position,
        ctx: anytype,
        comptime on_record: fn (@TypeOf(ctx), *const slot.Slot, ?*const entry.Entry) anyerror!void,
    ) !void {
        const jd = self.journals.get(journal_id) orelse return error.UnknownJournal;
        const start = jd.index.get(from) orelse return self.scan(journal_id, ctx, on_record);
        for (jd.segments.items[start.segment..], start.segment..) |seg, seg_index| {
            const offset = if (seg_index == start.segment)
                start.offset - segment.header_len
            else
                0;
            const records = try self.readRecordRegion(&seg, offset, seg.records_len - offset);
            defer self.allocator.free(records);
            var off: usize = 0;
            while (off < records.len) {
                const rec = try segment.decodeRecord(records[off..]);
                try on_record(ctx, &rec.slot, if (rec.entry) |*en| en else null);
                off += rec.next_offset;
            }
        }
    }

    /// `scanFrom` for a caller that is done with a payload when `on_record`
    /// returns: it holds one bounded window, or one record when that is
    /// larger, instead of a segment of up to 64 MiB.
    pub fn streamFrom(
        self: *const Store,
        journal_id: [16]u8,
        from: slot.Position,
        ctx: anytype,
        comptime on_record: fn (@TypeOf(ctx), *const slot.Slot, ?*const entry.Entry) anyerror!void,
    ) !void {
        const jd = self.journals.get(journal_id) orelse return error.UnknownJournal;
        const start: IndexEntry = jd.index.get(from) orelse
            .{ .segment = 0, .offset = segment.header_len };
        for (jd.segments.items[start.segment..], start.segment..) |seg, i| {
            const offset = if (i == start.segment) start.offset else segment.header_len;
            try self.streamSegment(&seg, offset, ctx, on_record);
        }
    }

    fn streamSegment(
        self: *const Store,
        seg: *const Segment,
        offset: u64,
        ctx: anytype,
        comptime on_record: fn (@TypeOf(ctx), *const slot.Slot, ?*const entry.Entry) anyerror!void,
    ) !void {
        var pos = offset;
        const end = segment.header_len + seg.records_len;
        if (pos == end) return;
        var buf = try rawBytes(self.allocator, @min(walk_len, end - pos));
        defer self.allocator.rawFree(buf, .@"1", @returnAddress());
        // Every byte has to be readable before the first record is handed
        // out, as when the segment is held whole.
        if (end - pos > buf.len) try self.readThrough(seg.file, buf, pos, end);
        var off: usize = 0; // buf[off..have] is read but not decoded
        var have: usize = 0;
        while (off != have or pos != end) {
            const tail = buf[off..have];
            const need = if (tail.len < segment.record_prefix_len)
                segment.record_prefix_len
            else
                @as(usize, std.mem.readInt(u32, tail[0..4], .little)) + segment.record_prefix_len;
            // A record that claims more than the segment holds is refused by
            // the decoder, without making room for its claim.
            const left = tail.len + (end - pos);
            if (tail.len < need and need <= left) {
                if (need > buf.len) {
                    const bigger = try rawBytes(self.allocator, @min(left, need * 2));
                    @memcpy(bigger[0..tail.len], tail);
                    self.allocator.rawFree(buf, .@"1", @returnAddress());
                    buf = bigger;
                } else @memmove(buf[0..tail.len], tail);
                have = tail.len;
                off = 0;
                const fresh = buf[have..][0..@intCast(@min(buf.len - have, end - pos))];
                if (try seg.file.readPositionalAll(self.io, fresh, pos) != fresh.len)
                    return error.Truncated;
                have += fresh.len;
                pos += fresh.len;
                continue;
            }
            const rec = try segment.decodeRecord(tail);
            try on_record(ctx, &rec.slot, if (rec.entry) |*en| en else null);
            off += rec.next_offset;
        }
    }

    /// Reads a range for nothing but the errors, eight buffers per call that
    /// are all the same one.
    fn readThrough(self: *const Store, file: std.Io.File, buf: []u8, from: u64, end: u64) !void {
        var pos = from;
        while (pos != end) {
            var parts: [8][]u8 = undefined;
            var left = end - pos;
            for (&parts) |*part| {
                part.* = buf[0..@intCast(@min(buf.len, left))];
                left -= part.len;
            }
            const n = try file.readPositional(self.io, &parts, pos);
            if (n == 0) return error.Truncated;
            pos += n;
        }
    }

    /// The kind of a journal's first record (null when the journal holds no
    /// records). The open fold's control-journal discovery needs only the
    /// first record — a genesis — to tell the control journal from data
    /// journals, and previously scanned the whole chain to find it.
    pub fn firstRecordKind(self: *const Store, journal_id: [16]u8) !?entry.Kind {
        const jd = self.journals.get(journal_id) orelse return error.UnknownJournal;
        const seg = &jd.segments.items[0];
        if (seg.records_len == 0) return null;
        // One read is enough for a record that ends in the file's first page.
        var page: [4096 - segment.header_len]u8 = undefined;
        const there = page[0..@intCast(@min(page.len, seg.records_len))];
        const n = try seg.file.readPositionalAll(self.io, there, segment.header_len);
        if (n < segment.record_prefix_len) return error.Truncated;
        const body_len = std.mem.readInt(u32, page[0..4], .little);
        const total = @as(usize, body_len) + segment.record_prefix_len;
        if (total <= n) {
            const rec = try segment.decodeRecord(page[0..total]);
            const e = rec.entry orelse return null;
            return e.kind;
        }
        const buf = try self.allocator.alloc(u8, total);
        defer self.allocator.free(buf);
        const m = try seg.file.readPositionalAll(self.io, buf, segment.header_len);
        if (m != total) return error.Truncated;
        const rec = try segment.decodeRecord(buf);
        const e = rec.entry orelse return null; // a slot-only first record is not a genesis
        return e.kind;
    }

    const last_seq_name = "last-seq";

    /// The highest number this member is known to have given an entry of the
    /// journal that is erased now, 0 for none.
    pub fn lastSeq(self: *const Store, journal_id: [16]u8) u64 {
        return if (self.journals.get(journal_id)) |jd| jd.last_seq else 0;
    }

    /// Remembers the number of an entry of this member that nothing here will
    /// show after a restart: one that a compaction is about to erase together
    /// with its header, or one that is only on its way to the leader. The
    /// members that know the entry would never slot another one with that
    /// number.
    pub fn keepLastSeq(self: *Store, journal_id: [16]u8, seq: u64) !void {
        const jd = self.journals.get(journal_id) orelse return error.UnknownJournal;
        if (seq <= jd.kept_seq) return;
        const tmp_name = last_seq_name ++ ".tmp";
        {
            const file = try jd.dir.createFile(self.io, tmp_name, .{
                .permissions = data_file_perm,
            });
            defer file.close(self.io);
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, seq, .little);
            try file.writePositionalAll(self.io, &buf, 0);
            if (self.fsync != .never) try file.sync(self.io);
        }
        try std.Io.Dir.rename(jd.dir, tmp_name, jd.dir, last_seq_name, self.io);
        if (self.fsync != .never) try syncDir(jd.dir, self.io);
        jd.kept_seq = seq;
        jd.last_seq = @max(jd.last_seq, seq);
    }

    /// The same for as long as the store is open: the queue has the entry.
    pub fn noteLastSeq(self: *Store, journal_id: [16]u8, seq: u64) !void {
        const jd = self.journals.get(journal_id) orelse return error.UnknownJournal;
        jd.last_seq = @max(jd.last_seq, seq);
    }

    /// What a checkpoint compaction keeps for a removed entry (PRD 0002
    /// `ttl.retain`): the entry header (with payload hash) and its slot, or
    /// only the slot.
    pub const Retain = enum { header, none };

    /// Rewrites the journal's segments dropping the payloads (and under
    /// `retain = none`, the headers) of the removed entries. The chain is
    /// untouched — slots are rewritten verbatim — so it still verifies after
    /// compaction, under either retain value. Rebuilds the index.
    pub fn compact(
        self: *Store,
        journal_id: [16]u8,
        removed: []const entry.Id,
        retain: Retain,
    ) !void {
        const jd = self.journals.get(journal_id) orelse return error.UnknownJournal;
        const old_count = jd.segments.items.len;
        // Fresh names start at the next unused ordinal; every existing file
        // has a lower ordinal, so the createFile below can never truncate a
        // segment this store has open (bug
        // 2026-08-28-segment-ordinal-collision-after-compact).
        const first_new = jd.next_ordinal;
        var removed_set = std.AutoHashMap(entry.Id, void).init(self.allocator);
        defer removed_set.deinit();
        try removed_set.ensureTotalCapacity(@intCast(removed.len));
        for (removed) |id| removed_set.putAssumeCapacity(id, {});

        const header = try self.readSegmentHeader(&jd.segments.items[0]);
        var new_segments = std.ArrayListUnmanaged(Segment).empty;
        // The files are owned by `new_segments` until the swap adopts them
        // into `jd.segments`; after that an error is this store's problem,
        // not the errdefer's — it must not close (or free the backing of)
        // segments `jd.segments` now owns.
        var adopted = false;
        errdefer {
            if (!adopted) {
                for (new_segments.items) |seg| seg.file.close(self.io);
                new_segments.deinit(self.allocator);
                // The store goes on with the old files. Left there, these
                // would be read as a second copy of their records.
                var ordinal = first_new + old_count;
                while (ordinal > first_new) {
                    ordinal -= 1;
                    var buf: [32]u8 = undefined;
                    const name = std.fmt.bufPrint(&buf, "seg-{d:0>8}", .{ordinal}) catch
                        unreachable;
                    jd.dir.deleteFile(self.io, name) catch {};
                }
            }
        }
        var rw = Rewriter{ .w = self.newWindow() };
        defer rw.w.deinit();

        for (jd.segments.items) |old| {
            const ordinal = first_new + new_segments.items.len;
            const name_buf = try std.fmt.allocPrint(self.allocator, "seg-{d:0>8}", .{ordinal});
            defer self.allocator.free(name_buf);
            self.compactSegment(
                jd.dir,
                &old,
                name_buf,
                ordinal,
                header,
                &removed_set,
                retain,
                &rw,
                &new_segments,
            ) catch |err| {
                // An old segment that can not be read to its end refuses
                // before anything is made of it.
                _ = self.hashRecords(&old) catch |first| {
                    jd.dir.deleteFile(self.io, name_buf) catch {};
                    return first;
                };
                return err;
            };
        }

        // Swap: adopt the new segments in memory first — the swap has no
        // failure points, so `jd.segments` can never be left empty (the
        // append panic, bug 2026-08-29-compact-not-crash-atomic) — then
        // delete the stale old files. A delete failure leaves the store in
        // the new state with stale files on disk; a crash in any window
        // leaves both generations, which the open-time run recovery resolves
        // (the new one has the higher ordinals). The closed old handles are
        // no longer owned — an error later in this call (the delete walk,
        // the index rebuild) must not leave them for deinit to close again;
        // truncate follows the same rule.
        for (jd.segments.items) |old| old.file.close(self.io);
        jd.segments.deinit(self.allocator);
        jd.segments = new_segments;
        jd.head_records_len = jd.segments.items[jd.segments.items.len - 1].records_len;
        jd.next_ordinal = first_new + old_count;
        adopted = true;
        const deleted = self.deleteReplaced(jd.dir, first_new);
        try self.rebuildIndex(jd);
        return deleted;
    }

    /// Writes one segment of a compaction's new generation.
    fn compactSegment(
        self: *Store,
        dir: std.Io.Dir,
        old: *const Segment,
        name: []const u8,
        ordinal: u64,
        header: segment.Header,
        removed: *const std.AutoHashMap(entry.Id, void),
        retain: Retain,
        rw: *Rewriter,
        new_segments: *std.ArrayListUnmanaged(Segment),
    ) !void {
        // Truncate: a later compaction reuses these ordinals, and a
        // shorter rewrite over the old bytes would leave a stale tail
        // that the next open scans as records.
        const file = try dir.createFile(self.io, name, .{
            .read = true,
            .truncate = true,
            .permissions = data_file_perm,
        });
        // Adopt immediately: `compact`'s errdefer closes every segment in
        // the list once, whichever one errored.
        try new_segments.append(self.allocator, .{
            .file = file,
            .ordinal = ordinal,
            .records_len = 0,
            .sealed = old.sealed,
        });
        const new = &new_segments.items[new_segments.items.len - 1];
        try rw.begin(file, header);
        rw.w.source(old, rw.out);
        while (try rw.next()) |rec| {
            // Encoding what was decoded gives the same bytes, so a record
            // with nothing left to drop is copied like one that stays.
            const least = if (rec.entry != null and retain == .header)
                segment.headerOnlyRecordSize()
            else
                segment.slotOnlyRecordSize();
            if (rec.next_offset == least or !removed.contains(rec.entry.?.id())) {
                rw.keep(&rec);
            } else if (retain == .header) {
                // Keep the slot and the entry header; drop the payload.
                segment.encodeHeaderOnlyRecord(&rec.slot, &rec.entry.?, rw.room(least));
            } else {
                segment.encodeSlotOnlyRecord(&rec.slot, rw.room(least));
            }
        }
        try rw.flush(0);
        new.records_len = rw.at - segment.header_len;
        if (old.sealed) {
            // The rewritten segment is sealed too, with a fresh hash of what
            // its file holds.
            var seal_buf: [segment.seal_len]u8 = undefined;
            segment.encodeSeal(try self.hashRecords(new), &seal_buf);
            try file.writePositionalAll(self.io, &seal_buf, rw.at);
        }
        if (self.fsync != .never) try file.sync(self.io);
    }

    /// The group id a journal's segments name (PRD 0006): the header of its
    /// first segment. For the control journal this is the cluster's genesis
    /// entry hash — the value a follower must use when a replicated
    /// `create_journal` needs its store directory.
    pub fn groupIdOf(self: *const Store, journal_id: [16]u8) ![32]u8 {
        const jd = self.journals.get(journal_id) orelse return error.UnknownJournal;
        const header = try self.readSegmentHeader(&jd.segments.items[0]);
        return header.group_id;
    }

    /// Truncates a journal's chain to `position` (inclusive): every record
    /// past it is dropped and the segments are rebuilt from the kept prefix.
    /// Raw record bytes are copied verbatim, so compacted records (payload
    /// or header dropped) survive byte-for-byte. This is the OQ 44 re-fold
    /// discipline's storage half: the losing branch discards its tail and
    /// folds the merged chain from the last common slot. Rare (heal-time), so
    /// a full rebuild is fine.
    pub fn truncate(self: *Store, journal_id: [16]u8, position: slot.Position) !void {
        const jd = self.journals.get(journal_id) orelse return error.UnknownJournal;
        // Check the records to keep, in chain order, before making a file:
        // damage leaves everything as it is. Positions are dense and
        // ordered, so the first record past the target ends the set.
        var rw = Rewriter{ .w = self.newWindow() };
        defer rw.w.deinit();
        check: for (jd.segments.items) |*seg| {
            rw.w.source(seg, 0);
            while (try rw.w.next()) |rec| {
                if (slot.Position.order(rec.slot.position(), position) != .gt) continue;
                try rw.w.skim();
                break :check;
            }
        }

        // Rebuild: write the fresh head segment before touching anything, so
        // an error or a crash leaves either the old state or the new one —
        // never a half-deleted directory (bug
        // 2026-08-29-compact-not-crash-atomic). The fresh name is the next
        // monotone ordinal, which no existing file uses at runtime.
        const header = try self.readSegmentHeader(&jd.segments.items[0]);
        const fresh_ordinal = jd.next_ordinal;
        const fresh_name = try std.fmt.allocPrint(self.allocator, "seg-{d:0>8}", .{fresh_ordinal});
        defer self.allocator.free(fresh_name);
        const file = try jd.dir.createFile(self.io, fresh_name, .{
            .read = true,
            .permissions = data_file_perm,
        });
        // The fresh head file is adopted into jd.segments below; an errdefer
        // must not close it after adoption (Store.deinit closes it again —
        // bug 2026-08-28-sweep3-truncate-errdefer-double-close).
        var adopted = false;
        errdefer if (!adopted) {
            file.close(self.io);
            // The store goes on with the old files: see `compact`.
            jd.dir.deleteFile(self.io, fresh_name) catch {};
        };
        try rw.begin(file, header);
        outer: for (jd.segments.items) |*seg| {
            rw.w.source(seg, rw.out);
            while (try rw.next()) |rec| {
                if (slot.Position.order(rec.slot.position(), position) == .gt) break :outer;
                rw.keep(&rec);
            }
        }
        try rw.flush(0);
        if (self.fsync != .never) try file.sync(self.io);

        // The in-memory swap has no failure points (bug
        // 2026-08-29-compact-not-crash-atomic): the list already has room.
        for (jd.segments.items) |old| old.file.close(self.io);
        jd.head_records_len = rw.at - segment.header_len;
        jd.segments.clearRetainingCapacity();
        jd.segments.appendAssumeCapacity(.{
            .file = file,
            .ordinal = fresh_ordinal,
            .records_len = jd.head_records_len,
            .sealed = false,
        });
        jd.next_ordinal = fresh_ordinal + 1;
        adopted = true;

        // Everything but the fresh file is stale. A crash from here on leaves
        // files that the open-time recovery sorts out.
        const deleted = self.deleteReplaced(jd.dir, fresh_ordinal);
        try self.rebuildIndex(jd);
        return deleted;
    }

    // -- changing over to another chain --
    //
    // A member whose chain gives way cuts it back to what both chains share and
    // fetches the rest of the other. In between it would lack entries it had,
    // its own among them, and the member it fetches from may be gone before it
    // is done. So what is cut off stays in one file until all of it has come
    // back with the other chain, and is put back in any other case, by the next
    // open if this one did not get that far. The file names every journal, so
    // the change is made or undone as a whole.

    const aside_name = "aside";
    const aside_magic = "COPZASD1".*;
    /// Journal id, the last position kept, and the length of the records.
    const aside_part_len = 16 + 8 + 8 + 8;

    /// Where to cut a journal: its first `keep` records stay.
    pub const Cut = struct { journal_id: [16]u8, keep: usize };

    /// Cuts journals back and sets aside what is cut off. After an error
    /// `takeAsideBack` leaves everything as it was.
    pub fn setAside(self: *Store, cuts: []const Cut) !void {
        const tmp_name = aside_name ++ ".tmp";
        const file = try self.data_dir.createFile(self.io, tmp_name, .{
            .permissions = data_file_perm,
        });
        errdefer self.data_dir.deleteFile(self.io, tmp_name) catch {};
        {
            defer file.close(self.io);
            try self.writeAside(file, cuts);
            if (self.fsync != .never) try file.sync(self.io);
        }
        try std.Io.Dir.rename(self.data_dir, tmp_name, self.data_dir, aside_name, self.io);
        if (self.fsync != .never) try syncDir(self.data_dir, self.io);
        for (cuts) |cut| try self.cutTo(
            cut.journal_id,
            self.nthPosition(cut.journal_id, cut.keep) orelse .{ .epoch = 0, .seq = 0 },
        );
    }

    fn writeAside(self: *Store, file: std.Io.File, cuts: []const Cut) !void {
        const buf = try self.allocator.alloc(u8, write_buffer_max);
        defer self.allocator.free(buf);
        try file.writePositionalAll(self.io, &aside_magic, 0);
        var at: u64 = aside_magic.len;
        var it = self.journals.iterator();
        while (it.next()) |kv| {
            const jd = kv.value_ptr.*;
            const keep = for (cuts) |cut| {
                if (std.mem.eql(u8, &cut.journal_id, kv.key_ptr)) break cut.keep;
            } else jd.index.count();
            const part = at;
            at += aside_part_len;
            if (jd.index.nth(keep + 1)) |position| {
                const first = jd.index.get(position).?;
                for (jd.segments.items[first.segment..], first.segment..) |seg, i| {
                    var from = if (i == first.segment) first.offset else segment.header_len;
                    const end = segment.header_len + seg.records_len;
                    while (from < end) {
                        const bytes = buf[0..@intCast(@min(buf.len, end - from))];
                        if (try seg.file.readPositionalAll(self.io, bytes, from) != bytes.len)
                            return error.Truncated;
                        try file.writePositionalAll(self.io, bytes, at);
                        from += bytes.len;
                        at += bytes.len;
                    }
                }
            }
            const shared = jd.index.nth(keep) orelse slot.Position{ .epoch = 0, .seq = 0 };
            var head: [aside_part_len]u8 = undefined;
            head[0..16].* = kv.key_ptr.*;
            std.mem.writeInt(u64, head[16..24], shared.epoch, .little);
            std.mem.writeInt(u64, head[24..32], shared.seq, .little);
            std.mem.writeInt(u64, head[32..40], at - part - aside_part_len, .little);
            try file.writePositionalAll(self.io, &head, part);
        }
    }

    /// Walks the file `setAside` wrote.
    const Aside = struct {
        file: std.Io.File,
        io: std.Io,
        at: u64 = aside_magic.len,
        end: u64,

        const Part = struct { journal_id: [16]u8, shared: slot.Position };

        /// Null if nothing is set aside.
        fn open(self: *const Store) !?Aside {
            const file = self.data_dir.openFile(self.io, aside_name, .{
                .mode = .read_write,
            }) catch |err| return if (err == error.FileNotFound) null else err;
            errdefer file.close(self.io);
            // Emptied means dropped: see `drop`.
            const end = try file.length(self.io);
            var magic = aside_magic;
            if (end != 0 and try file.readPositionalAll(self.io, &magic, 0) != magic.len)
                return error.Truncated;
            if (!std.mem.eql(u8, &magic, &aside_magic)) return error.BadMagic;
            return .{ .file = file, .io = self.io, .end = end };
        }

        /// The next journal; `w` then walks what was cut off it.
        fn next(self: *Aside, w: *Window) !?Part {
            if (self.at >= self.end) return null;
            var head: [aside_part_len]u8 = undefined;
            if (try self.file.readPositionalAll(self.io, &head, self.at) != head.len)
                return error.Truncated;
            w.file = self.file;
            w.pos = self.at + head.len;
            w.end = w.pos + std.mem.readInt(u64, head[32..40], .little);
            w.start = 0;
            w.stop = 0;
            self.at = w.end;
            return .{ .journal_id = head[0..16].*, .shared = .{
                .epoch = std.mem.readInt(u64, head[16..24], .little),
                .seq = std.mem.readInt(u64, head[24..32], .little),
            } };
        }

        /// Back to the records of the part that `next` found at `at`.
        fn again(self: *const Aside, at: u64, w: *Window) void {
            w.pos = at + aside_part_len;
            w.end = self.at;
            w.start = 0;
            w.stop = 0;
        }

        /// Emptied first, because the name may come back after a power loss.
        fn drop(self: *Aside, store: *Store) !void {
            try self.file.setLength(self.io, 0);
            if (store.fsync != .never) try self.file.sync(self.io);
            try store.data_dir.deleteFile(self.io, aside_name);
        }
    };

    /// Makes the journals what they were before `setAside`, if they are not. A
    /// crash on the way leaves the file, and the next open starts over.
    pub fn takeAsideBack(self: *Store) !void {
        var aside = try Aside.open(self) orelse return;
        defer aside.file.close(self.io);
        if (aside.end != 0) {
            // One sync for each journal, behind all of its records.
            const policy = self.fsync;
            if (policy == .every) self.fsync = .batched;
            defer self.fsync = policy;
            var had: std.AutoHashMapUnmanaged([16]u8, void) = .empty;
            defer had.deinit(self.allocator);
            var w = self.newWindow();
            defer w.deinit();
            while (try aside.next(&w)) |part| {
                try had.put(self.allocator, part.journal_id, {});
                try self.cutTo(part.journal_id, part.shared);
                while (try w.next()) |rec| try self.appendRecord(
                    part.journal_id,
                    rec.slot.position(),
                    w.buf[w.start - rec.next_offset .. w.start],
                );
                if (policy != .never) try self.syncHead(part.journal_id);
            }
            var it = self.journals.keyIterator();
            while (it.next()) |id| {
                if (!had.contains(id.*)) try self.cutTo(id.*, .{ .epoch = 0, .seq = 0 });
            }
        }
        try aside.drop(self);
    }

    /// Drops what is set aside if the journals hold every entry of it again,
    /// whatever its new slot, but for those that `may_lack` accepts. False if
    /// they do not.
    pub fn dropAside(
        self: *Store,
        ctx: anytype,
        comptime may_lack: fn (
            @TypeOf(ctx),
            *const slot.Slot,
            *const entry.Entry,
        ) anyerror!bool,
    ) !bool {
        var aside = try Aside.open(self) orelse return true;
        defer aside.file.close(self.io);
        var missing: std.AutoHashMapUnmanaged([32]u8, void) = .empty;
        defer missing.deinit(self.allocator);
        var w = self.newWindow();
        defer w.deinit();
        while (true) {
            const part_at = aside.at;
            const part = try aside.next(&w) orelse break;
            while (try w.next()) |rec| {
                // Without an entry it is one a checkpoint had erased.
                if (rec.entry == null) continue;
                try missing.put(self.allocator, rec.slot.entry_hash, {});
            }
            if (missing.count() != 0) {
                try self.streamFrom(part.journal_id, part.shared, &missing, struct {
                    fn cb(
                        left: *std.AutoHashMapUnmanaged([32]u8, void),
                        sl: *const slot.Slot,
                        _: ?*const entry.Entry,
                    ) anyerror!void {
                        _ = left.remove(sl.entry_hash);
                    }
                }.cb);
                if (missing.count() != 0) {
                    aside.again(part_at, &w);
                    while (try w.next()) |rec| {
                        const en = if (rec.entry) |*e| e else continue;
                        if (missing.contains(rec.slot.entry_hash) and
                            !try may_lack(ctx, &rec.slot, en)) return false;
                    }
                    missing.clearRetainingCapacity();
                }
            }
            if (self.fsync != .never) try self.syncHead(part.journal_id);
        }
        try aside.drop(self);
        return true;
    }

    /// `truncate`, where there is something to cut.
    fn cutTo(self: *Store, journal_id: [16]u8, position: slot.Position) !void {
        const jd = self.journals.get(journal_id) orelse return error.UnknownJournal;
        const newest = jd.index.newest() orelse return;
        if (slot.Position.order(newest, position) == .gt) try self.truncate(journal_id, position);
    }

    /// Rebuilds the position index from the rewritten segments. This reads
    /// them back, so it is also what notices a rewrite that did not reach
    /// its file as intended.
    fn rebuildIndex(self: *Store, jd: *JournalDir) !void {
        jd.index.deinit();
        jd.index = .init(self.allocator);
        var w = self.newWindow();
        defer w.deinit();
        for (jd.segments.items, 0..) |*seg, seg_idx| {
            w.source(seg, 0);
            var off: u64 = segment.header_len;
            while (try w.next()) |rec| : (off += rec.next_offset) {
                try jd.index.put(rec.slot.position(), .{ .segment = seg_idx, .offset = off });
            }
        }
    }

    fn newWindow(self: *const Store) Window {
        return .{ .allocator = self.allocator, .io = self.io, .limit = self.window };
    }

    /// The seal hash of a segment, from the bytes in its file.
    fn hashRecords(self: *const Store, seg: *const Segment) ![32]u8 {
        var w = self.newWindow();
        defer w.deinit();
        w.source(seg, 0);
        w.hash = .init(.{});
        try w.skim();
        return w.hash.?.finalResult();
    }

    /// The journal's record region for an open segment; `offset` is within
    /// the record region (0 = first record), `len` its size.
    fn readRecordRegion(
        self: *const Store,
        seg: *const Segment,
        offset: u64,
        len: u64,
    ) ![]u8 {
        const buf = try rawBytes(self.allocator, len);
        errdefer self.allocator.free(buf);
        const n = try seg.file.readPositionalAll(
            self.io,
            buf,
            segment.header_len + offset,
        );
        if (n != buf.len) return error.Truncated;
        return buf;
    }

    /// The byte length of one segment file, without adopting it.
    fn segmentFileLen(self: *Store, sub: std.Io.Dir, seg_name: []const u8) !u64 {
        const file = try sub.openFile(self.io, seg_name, .{ .mode = .read_only });
        defer file.close(self.io);
        return file.length(self.io);
    }

    fn readSegmentHeader(self: *const Store, seg: *const Segment) !segment.Header {
        var buf: [segment.header_len]u8 = undefined;
        const n = try seg.file.readPositionalAll(self.io, &buf, 0);
        if (n != buf.len) return error.Truncated;
        return segment.decodeHeader(&buf);
    }

    /// Loads every journal subdirectory, scanning segments, building the
    /// index and truncating torn tails. A wrong segment version is refused
    /// (G5); a byte flip fails the CRC at the offending position (G3).
    // Streaming writers keep one active data file. Older files stay in
    // place for ordinary cold reads and full audits.
    /// `dir` must be freshly opened.
    fn segmentCount(self: *Store, dir: std.Io.Dir) !u64 {
        var count: u64 = 0;
        var highest: u64 = 0;
        var it = dir.iterateAssumeFirstIteration();
        while (try it.next(self.io)) |item| {
            if (!std.mem.startsWith(u8, item.name, "seg-")) continue;
            if (item.kind != .file) return error.BadArchive;
            const n = try std.fmt.parseUnsigned(u64, item.name[4..], 10);
            var buf: [32]u8 = undefined;
            const canonical = try std.fmt.bufPrint(&buf, "seg-{d:0>8}", .{n});
            if (n == 0 or !std.mem.eql(u8, item.name, canonical)) return error.BadArchive;
            highest = @max(highest, n);
            count += 1;
        }
        if (count == 0 or highest != count) return error.BadArchive;
        return count;
    }

    fn loadControlOnly(self: *Store) !void {
        var it = self.data_dir.iterate();
        var count: usize = 0;
        while (try it.next(self.io)) |item| {
            if (std.mem.eql(u8, item.name, aside_name)) return error.UnsupportedHistory;
            if (item.kind != .directory) continue;
            const id = hexToJournalId(item.name) catch continue;
            count += 1;
            const dir = try self.data_dir.openDir(self.io, item.name, .{ .iterate = true });
            defer dir.close(self.io);
            const file = try dir.openFile(self.io, "seg-00000001", .{});
            defer file.close(self.io);
            // Locate genesis without reading any archived data payload.
            const offset = segment.header_len + segment.record_prefix_len + slot.encoded_len;
            var kind: [2]u8 = undefined;
            if (try file.readPositionalAll(self.io, &kind, offset + 6) != kind.len) continue;
            if (std.mem.readInt(u16, &kind, .little) != @backingInt(entry.Kind.genesis))
                continue;
            if (try self.segmentCount(dir) != 1 or self.journals.count() != 0)
                return error.UnsupportedHistory;
            // Validate before the ordinary loader can attempt tail recovery.
            const end = try file.length(self.io);
            if (end < segment.header_len or end > seal_threshold_default)
                return error.UnsupportedHistory;
            const data = try self.allocator.alloc(u8, @intCast(end));
            defer self.allocator.free(data);
            if (try file.readPositionalAll(self.io, data, 0) != end) return error.Truncated;
            const header = try segment.decodeHeader(data[0..segment.header_len]);
            const first = try segment.decodeRecord(data[segment.header_len..]);
            const en = first.entry orelse return error.Corrupt;
            if (en.kind != .genesis or !std.mem.eql(u8, &header.group_id, &entry.entryHash(&en)))
                return error.Corrupt;
            var rest = data[segment.header_len..];
            while (rest.len != 0) {
                const r = try segment.decodeRecord(rest);
                const e = r.entry orelse return error.Corrupt;
                if (!std.mem.eql(u8, &r.slot.entry_hash, &entry.entryHash(&e)))
                    return error.Corrupt;
                rest = rest[r.next_offset..];
            }
            self.control_digest = segment.recordsHash(data);
            try self.loadJournal(self.data_dir, id);
        }
        if (count != 2 or self.journals.count() != 1) return error.UnsupportedHistory;
    }

    fn archiveSeal(self: *Store, hash: [32]u8, size: u64) void {
        self.archive = extendArchive(self.archive, hash, size);
    }

    pub fn streamTail(
        self: *Store,
        id: [16]u8,
        group: [32]u8,
        start: ?PrefixSegment,
        expected_archive: [32]u8,
        ctx: anytype,
    ) !void {
        if (!self.streaming or self.hasJournal(id)) return error.UnsupportedHistory;
        const name = try journalDirName(self.allocator, id);
        defer self.allocator.free(name);
        const dir = try self.data_dir.openDir(self.io, name, .{ .iterate = true });
        errdefer dir.close(self.io);
        const count = try self.segmentCount(dir);
        const boundary = if (start) |part| part.ordinal else 1;
        if (boundary == 0 or boundary > count) return error.BadCheckpoint;
        const jd = try self.allocator.create(JournalDir);
        errdefer self.allocator.destroy(jd);
        jd.* = .{
            .dir = dir,
            .segments = .empty,
            .index = .init(self.allocator),
            .head_records_len = 0,
            .next_ordinal = count + 1,
        };
        errdefer jd.segments.deinit(self.allocator);
        var ordinal: u64 = 1;
        while (ordinal <= count) : (ordinal += 1) {
            var buf: [32]u8 = undefined;
            const path = try std.fmt.bufPrint(&buf, "seg-{d:0>8}", .{ordinal});
            const file = try dir.openFile(self.io, path, .{
                .mode = if (ordinal == count) .read_write else .read_only,
            });
            var adopted = false;
            defer if (!adopted) file.close(self.io);
            const end = try file.length(self.io);
            if (end < segment.header_len or end > seal_threshold_default + 18 * 1024 * 1024)
                return error.BadArchive;
            var raw: [segment.header_len]u8 = undefined;
            if (try file.readPositionalAll(self.io, &raw, 0) != raw.len) return error.Truncated;
            const header = try segment.decodeHeader(&raw);
            if (!std.mem.eql(u8, &header.journal_id, &id) or
                !std.mem.eql(u8, &header.group_id, &group)) return error.BadArchive;
            var size = end;
            var seal: ?[32]u8 = null;
            if (ordinal < count) {
                var trailer: [segment.seal_len]u8 = undefined;
                if (end < segment.header_len + trailer.len) return error.Truncated;
                size -= trailer.len;
                if (try file.readPositionalAll(self.io, &trailer, size) != trailer.len)
                    return error.Truncated;
                seal = try segment.decodeSeal(&trailer);
            }
            if (ordinal < boundary) {
                self.archiveSeal(seal.?, size);
                continue;
            }
            const bytes = try self.allocator.alloc(u8, @intCast(size));
            defer self.allocator.free(bytes);
            if (try file.readPositionalAll(self.io, bytes, 0) != size) return error.Truncated;
            var skip: usize = segment.header_len;
            // The checkpoint's own digest is the start of the head's running
            // one, so the bytes before it are hashed once.
            var digest = Sha256.init(.{});
            var hashed: usize = 0;
            if (ordinal == boundary) {
                if (!std.mem.eql(u8, &self.archive, &expected_archive)) return error.BadArchive;
                if (start) |part| {
                    if (part.sealed or part.size < skip or part.size > size)
                        return error.BadCheckpoint;
                    skip = @intCast(part.size);
                    digest.update(bytes[0..skip]);
                    hashed = skip;
                    var saved = digest;
                    if (!std.mem.eql(u8, &part.digest, &saved.finalResult()))
                        return error.BadCheckpoint;
                }
            }
            if (seal) |hash| {
                if (!std.mem.eql(u8, &hash, &segment.recordsHash(bytes[segment.header_len..])))
                    return error.Corrupt;
                self.archiveSeal(hash, size);
            }
            try ctx.consume(bytes[skip..]);
            if (ordinal == count) {
                digest.update(bytes[hashed..]);
                jd.head_records_len = size - segment.header_len;
                try jd.segments.append(self.allocator, .{
                    .file = file,
                    .ordinal = ordinal,
                    .records_len = jd.head_records_len,
                    .sealed = false,
                    .digest = digest,
                });
                try self.journals.put(id, jd);
                adopted = true;
            }
        }
    }

    fn loadAll(self: *Store, data_dir: std.Io.Dir) !void {
        var it = data_dir.iterate();
        var aside = false;
        while (try it.next(self.io)) |dirent| {
            if (dirent.kind != .directory) {
                if (std.mem.eql(u8, dirent.name, aside_name)) aside = true;
                continue;
            }
            // Journal dirs are 32 lowercase hex chars; anything else (the
            // operator's own files) is not ours to manage.
            const journal_id = hexToJournalId(dirent.name) catch continue;
            try self.loadJournal(data_dir, journal_id);
        }
        if (aside and !try self.dropAside({}, struct {
            fn no(_: void, _: *const slot.Slot, _: *const entry.Entry) anyerror!bool {
                return false;
            }
        }.no)) try self.takeAsideBack();
    }

    fn loadJournal(self: *Store, _: std.Io.Dir, journal_id: [16]u8) !void {
        const name = try journalDirName(self.allocator, journal_id);
        defer self.allocator.free(name);
        const sub = try self.data_dir.openDir(self.io, name, .{ .iterate = true });
        errdefer sub.close(self.io);

        const jd = try self.allocator.create(JournalDir);
        errdefer self.allocator.destroy(jd);
        jd.* = .{
            .dir = sub,
            .segments = .empty,
            .index = .init(self.allocator),
            .head_records_len = 0,
            .next_ordinal = 0,
        };
        // Everything below fills `jd` in place, and several steps refuse:
        // a corrupt or truncated segment (G3/G5) is a supported outcome, not
        // an exotic one. Without this the index table, the segment list and
        // the descriptors of the segments already adopted are all lost. The
        // directory handle is not closed here - the `errdefer sub.close`
        // above owns it, and `jd.dir` is the same handle.
        errdefer {
            for (jd.segments.items) |seg| seg.file.close(self.io);
            jd.segments.deinit(self.allocator);
            jd.index.deinit();
        }

        // Collect segment files in name order (zero-padded: lexicographic
        // equals numeric).
        var names = std.ArrayListUnmanaged(Listed).empty;
        defer {
            for (names.items) |n| self.allocator.free(n.name);
            names.deinit(self.allocator);
        }
        // Most journals have one segment. Its file is opened once and kept.
        var lone: ?std.Io.File = null;
        errdefer if (lone) |file| file.close(self.io);
        var it = sub.iterateAssumeFirstIteration();
        while (try it.next(self.io)) |f| {
            if (f.kind != .file) continue;
            if (!std.mem.startsWith(u8, f.name, "seg-")) {
                if (!std.mem.eql(u8, f.name, last_seq_name)) continue;
                var buf: [8]u8 = undefined;
                const bytes = try sub.readFile(self.io, last_seq_name, &buf);
                if (bytes.len == buf.len) jd.kept_seq = std.mem.readInt(u64, &buf, .little);
                jd.last_seq = jd.kept_seq;
                continue;
            }
            if (lone) |file| {
                lone = null;
                file.close(self.io);
            }
            // A crash between `createFile` and the header write — the
            // window every segment writer has (createJournal, sealHead,
            // compact, truncate) — leaves a file shorter than one header.
            // It carries no header and no records, so there is nothing to
            // load and nothing to lose: drop it, and let the ordinal be
            // reused. Loading it instead refuses the open with `Truncated`
            // for a file that provably holds no data.
            if (names.items.len == 0)
                lone = sub.openFile(self.io, f.name, .{ .mode = .read_write }) catch null;
            const len = if (lone) |file|
                try file.length(self.io)
            else
                try self.segmentFileLen(sub, f.name);
            if (len < segment.header_len) {
                sub.deleteFile(self.io, f.name) catch {};
                continue;
            }
            // The dupe is its own step: as an argument it is evaluated
            // before the call, so an OutOfMemory in the list's growth left it
            // owned by nobody - the `defer` above frees `names.items`, which
            // a failed append never joined (bug
            // 2026-08-31-segment-name-dupe-leaks-on-append).
            const dup = try self.allocator.dupe(u8, f.name);
            errdefer self.allocator.free(dup);
            try names.append(self.allocator, .{ .name = dup, .len = len });
        }
        std.mem.sort(Listed, names.items, {}, struct {
            fn lt(_: void, a: Listed, b: Listed) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lt);
        if (names.items.len == 0) return error.EmptyJournal;

        // A generation's first file always opens with the chain start (prev
        // = genesis_prev), so a later file whose first record starts the
        // chain means a crashed compaction left an older generation on disk
        // ahead of the newer one — compact writes the new generation at the
        // next monotone ordinals, contiguous with the old, so the two are
        // indistinguishable by name alone (bug
        // 2026-08-29-compact-not-crash-atomic). Keep the newest generation
        // that is *complete* and delete the stale files before it; the
        // common single-generation case never pays for the recovery.
        //
        // What the files hold decides, not how many there are. The newer
        // generation is kept when it reaches as far as the older one, or when
        // the older one is missing files, which only happens once the newer
        // one was complete and synced. Counting files instead lost journals
        // in both directions: the only complete copy when a crash hit between
        // two deletions, and the end of the old one when a rewrite was cut
        // off right behind a record.
        //
        // Finding that out means reading every segment. The first slot of a
        // segment that continues a chain rules it out, so a journal with no
        // second start anywhere gets by with that.
        const several = for (names.items[1..]) |n| {
            if (self.mayStartChain(sub, n.name) catch true) break true;
        } else false;
        var winner_start: usize = 0;
        var winner_end: usize = names.items.len;
        if (several) {
            const spans = try self.allocator.alloc(Span, names.items.len);
            defer self.allocator.free(spans);
            for (names.items, spans) |n, *span| span.* = try self.fileSpan(sub, n.name);
            winner_end = generationEnd(spans, 0);
            var start = winner_end;
            while (start < spans.len) {
                const end = generationEnd(spans, start);
                if (supersedes(spans[start..end], spans[winner_start..winner_end])) {
                    winner_start = start;
                    winner_end = end;
                }
                start = end;
            }
        }

        // Keep the original allocation intact for deferred cleanup.
        const winning_names = names.items[winner_start..winner_end];
        var later: []const Listed = if (several) &.{} else names.items[1..];
        self.loadSegments(jd, winning_names, journal_id, &lone, &later) catch |err| {
            try self.readLater(sub, &later);
            return err;
        };
        // Everything outside the winner's generation is stale: older ones,
        // and a newer one that a crash cut short, which would fold on top of
        // the winner. It goes only now that the winner has loaded, so a
        // refused open leaves every copy on the disk. A file that cannot be
        // deleted refuses the open too: the next segment could reuse its name.
        if (winner_start > 0 or winner_end < names.items.len) {
            // A killed process may have written them and not synced them yet.
            if (self.fsync != .never) {
                for (jd.segments.items) |seg| try seg.file.sync(self.io);
                try syncDir(sub, self.io);
            }
            var i = names.items.len;
            while (i > 0) {
                i -= 1;
                if (i >= winner_start and i < winner_end) continue;
                try deleteIfThere(sub, self.io, names.items[i].name);
            }
        }

        // Fresh segment names start one past the highest loaded ordinal.

        const last_name = winning_names[winning_names.len - 1].name;
        jd.next_ordinal =
            (try std.fmt.parseUnsigned(u64, last_name["seg-".len..], 10)) + 1;

        try self.journals.put(journal_id, jd);
    }

    const Listed = struct { name: []u8, len: u64 };

    /// What one segment file says about its place in a chain.
    const Span = struct {
        /// The slot hash its first record continues; null if none decodes.
        after: ?[32]u8 = null,
        /// The last record that decodes from the start of the file.
        last: slot.Position = .{ .epoch = 0, .seq = 0 },
        last_hash: [32]u8 = undefined,
        /// Every byte belongs to a record that decodes, or to a valid seal.
        whole: bool = false,

        fn starts(self: *const Span) bool {
            const after = self.after orelse return false;
            return std.mem.eql(u8, &after, &slot.genesis_prev);
        }
    };

    fn fileSpan(self: *Store, sub: std.Io.Dir, name: []const u8) !Span {
        const file = try sub.openFile(self.io, name, .{ .mode = .read_write });
        defer file.close(self.io);
        const len = try file.length(self.io);
        if (len < segment.header_len) return .{};
        const seal = try self.sealStatus(file, len);
        const seal_len: u64 = if (seal == .valid) segment.seal_len else 0;
        var w = self.newWindow();
        defer w.deinit();
        w.source(&.{
            .file = file,
            .records_len = len - segment.header_len - seal_len,
            .sealed = seal == .valid,
        }, 0);
        var span = Span{};
        while (w.next() catch |err| switch (err) {
            error.BadCrc,
            error.BadMagic,
            error.TrailingBytes,
            error.Truncated,
            error.UnknownKind,
            error.UnsupportedVersion,
            => return span,
            else => return err,
        }) |rec| {
            if (span.after == null) span.after = rec.slot.prev_slot_hash;
            span.last = rec.slot.position();
            span.last_hash = slot.slotHash(&rec.slot);
        }
        span.whole = seal != .corrupt;
        return span;
    }

    /// Where the generation that starts at `start` ends: at the next file
    /// that starts a chain of its own.
    fn generationEnd(spans: []const Span, start: usize) usize {
        var end = start + 1;
        while (end < spans.len and !spans[end].starts()) end += 1;
        return end;
    }

    /// Whether the newer of two generations is the one to keep.
    fn supersedes(newer: []const Span, older: []const Span) bool {
        // Files are missing: its start, or one between two that remain. Only
        // records that decode prove that; a damaged file is not a missing one.
        var damaged = false;
        for (older, 0..) |*span, i| {
            const after = span.after orelse {
                damaged = damaged or !span.whole;
                continue;
            };
            if (i == 0) {
                if (!span.starts()) return true;
            } else if (older[i - 1].whole and older[i - 1].after != null and
                !std.mem.eql(u8, &after, &older[i - 1].last_hash)) return true;
            damaged = damaged or !span.whole;
        }
        // How far the damaged one reached is not known. A rewrite that got as
        // many files whole was made from it before the damage.
        if (damaged) return newer.len == older.len and newer[newer.len - 1].whole;
        return reach(newer).order(reach(older)) != .lt;
    }

    /// The last record of a generation that all before it lead up to.
    fn reach(spans: []const Span) slot.Position {
        var before = &spans[0];
        for (spans[1..]) |*span| {
            // v0.12.0 could leave a file without records between two others.
            if (span.after == null and span.whole) continue;
            const after = span.after orelse break;
            if (before.after == null or !before.whole) break;
            if (!std.mem.eql(u8, &after, &before.last_hash)) break;
            before = span;
        }
        return before.last;
    }

    fn deleteIfThere(dir: std.Io.Dir, io: std.Io, name: []const u8) !void {
        dir.deleteFile(io, name) catch |err| if (err != error.FileNotFound) return err;
    }

    /// Deletes the files a rewrite replaced, all segments below `first_new`.
    /// Their replacements' names are made durable first. The newest goes
    /// first, so that a crash leaves a chain with its start, and one file that
    /// cannot be deleted does not keep the others.
    fn deleteReplaced(self: *Store, dir: std.Io.Dir, first_new: u64) !void {
        if (self.fsync != .never) try syncDir(dir, self.io);
        var old = std.ArrayListUnmanaged(u64).empty;
        defer old.deinit(self.allocator);
        var it = dir.iterate();
        while (try it.next(self.io)) |f| {
            if (f.kind != .file or !std.mem.startsWith(u8, f.name, "seg-")) continue;
            const ordinal = std.fmt.parseUnsigned(u64, f.name["seg-".len..], 10) catch continue;
            if (ordinal < first_new) try old.append(self.allocator, ordinal);
        }
        std.mem.sort(u64, old.items, {}, std.sort.desc(u64));
        var failed: ?anyerror = null;
        for (old.items) |ordinal| {
            var buf: [32]u8 = undefined;
            const name = std.fmt.bufPrint(&buf, "seg-{d:0>8}", .{ordinal}) catch unreachable;
            deleteIfThere(dir, self.io, name) catch |err| {
                failed = failed orelse err;
            };
        }
        if (failed) |err| return err;
    }

    /// Makes the names in a directory durable: a synced file is no use after
    /// a power loss that forgot what it was called. A file system that cannot
    /// sync a directory keeps names in its own order.
    fn syncDir(dir: std.Io.Dir, io: std.Io) !void {
        if (@import("builtin").os.tag == .windows) return;
        const file = std.Io.File{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
        file.sync(io) catch |err| switch (err) {
            error.InputOutput, error.NoSpaceLeft, error.DiskQuota, error.Canceled => return err,
            else => {},
        };
    }

    /// Reads the segments after the first the way the search for a second
    /// generation does. A file that can not be read refuses the open there,
    /// before damage in any segment is judged or a torn tail is cut, so when
    /// the search was skipped this comes first. Once is enough.
    fn readLater(self: *Store, sub: std.Io.Dir, later: *[]const Listed) !void {
        const listed = later.*;
        later.* = &.{};
        for (listed) |l| _ = try self.fileStartsChain(sub, l.name);
    }

    /// Checks, repairs and adopts a journal's segments in order.
    fn loadSegments(
        self: *Store,
        jd: *JournalDir,
        all: []const Listed,
        journal_id: [16]u8,
        lone: *?std.Io.File,
        later: *[]const Listed,
    ) !void {
        var window = self.newWindow();
        defer window.deinit();
        var total: u64 = 0;
        for (all) |l| total += l.len;
        // Small files are walked before a thread would have started.
        const batch: usize = if (total >= self.seal_threshold / 8) segments_ahead else 1;
        var ahead: [segments_ahead]Ahead = undefined;
        while (jd.segments.items.len < all.len) {
            const first = jd.segments.items.len;
            const listed = all[first..][0..@min(batch, all.len - first)];
            var opened: usize = 0;
            defer for (ahead[0..opened]) |*a| a.index.deinit();
            // Files a refusal below leaves with nobody to close them.
            errdefer for (ahead[jd.segments.items.len - first .. opened]) |*a|
                a.file.close(self.io);
            // A file that does not open waits for the segments before it:
            // damage in one of those is what the open reports.
            const refused: ?anyerror = for (listed) |*l| {
                // Read-write: the open scan may need to truncate a torn tail.
                const file = lone.* orelse
                    jd.dir.openFile(self.io, l.name, .{ .mode = .read_write }) catch |err|
                    break err;
                lone.* = null;
                ahead[opened] = .{
                    .file = file,
                    .len = l.len,
                    .index = .init(std.heap.page_allocator),
                    .segment = first + opened,
                };
                opened += 1;
            } else null;
            if (opened > 1) {
                var group: std.Io.Group = .init;
                for (ahead[1..opened]) |*a|
                    group.async(self.io, Ahead.walk, .{ a, self, journal_id });
                ahead[0].walk(self, journal_id);
                try group.await(self.io);
            }
            for (ahead[0..opened], listed[0..opened]) |*a, *l| {
                const walked = if (a.whole) |whole| blk: {
                    try jd.index.absorb(&a.index);
                    break :blk whole;
                } else try self.walkSegment(
                    &jd.index,
                    a.segment,
                    a.file,
                    a.len,
                    journal_id,
                    &window,
                );
                if (walked.good != walked.end) {
                    try self.readLater(jd.dir, later);
                    const last = jd.index.newest();
                    const newest = first + opened == all.len and a.segment + 1 == all.len;
                    try self.cutTornTail(a.file, walked, journal_id, last, newest);
                }
                jd.head_records_len = walked.good - segment.header_len;
                try jd.segments.append(self.allocator, .{
                    .file = a.file,
                    .ordinal = try std.fmt.parseUnsigned(u64, l.name["seg-".len..], 10),
                    .records_len = jd.head_records_len,
                    .sealed = walked.sealed,
                });
            }
            if (refused) |err| return err;
        }
    }

    /// A segment walked beside others, before its turn. It touches nothing
    /// shared: its memory comes from the system, and it only reads the file.
    /// `whole` stays null unless there is nothing to decide about it, and
    /// then it is walked again once the segments before it are in.
    const Ahead = struct {
        file: std.Io.File,
        len: u64,
        index: PositionIndex,
        segment: usize,
        whole: ?Walked = null,

        fn walk(self: *Ahead, store: *const Store, journal_id: [16]u8) void {
            var w = store.newWindow();
            w.allocator = self.index.allocator;
            defer w.deinit();
            const walked = store.walkSegment(
                &self.index,
                self.segment,
                self.file,
                self.len,
                journal_id,
                &w,
            ) catch return;
            if (walked.good == walked.end) self.whole = walked;
        }
    };

    const Walked = struct {
        /// File offsets: past the last good record, and past all records.
        good: u64,
        end: u64,
        sealed: bool,
        /// It ends in a seal that does not match: damage, unless the seal
        /// was still being written.
        bad_seal: bool = false,
    };

    /// Settles what a walk stopped at: damage refuses the open and a torn tail
    /// is cut off. Neither needs what came before the break again.
    /// Whether every record from the break on still waits in the queue.
    ///
    /// A group shares one sync. When the power fails before it returns, the
    /// disk may hold any of the pages written, also some behind a hole. The
    /// queue was synced before the first of them and is only emptied after
    /// that sync, so it has the whole group, and none of it was acknowledged.
    /// The records that did land say where the group began: the first one
    /// missing must not be older, or cutting would lose it.
    ///
    /// Slotting the group again signs new slots for the same positions, so
    /// nobody else may ever have had the old ones.
    fn queueCovers(
        self: *Store,
        file: std.Io.File,
        walked: Walked,
        journal_id: [16]u8,
        last: ?slot.Position,
    ) !bool {
        if (!self.queue_replays) return false;
        var waiting = std.AutoHashMap(entry.Id, u64).init(self.allocator);
        defer waiting.deinit();
        if (!try self.readQueue(journal_id, &waiting) or waiting.count() == 0) return false;
        const tail = try self.allocator.alloc(u8, @intCast(walked.end - walked.good));
        defer self.allocator.free(tail);
        if (try file.readPositionalAll(self.io, tail, walked.good) != tail.len)
            return error.Truncated;
        var began: ?slot.Position = null;
        var off: usize = 0;
        while (findValidRecord(tail, off)) |found| {
            const rec = segment.decodeRecord(tail[found..]) catch unreachable;
            const en = rec.entry orelse return false;
            const nth = waiting.get(en.id()) orelse return false;
            if (rec.slot.seq <= nth) return false;
            const first = slot.Position{ .epoch = rec.slot.epoch, .seq = rec.slot.seq - nth };
            if (began) |b| if (b.order(first) != .eq) return false;
            began = first;
            off = found + rec.next_offset;
        }
        // Nothing landed whole behind the break, so nothing says where the
        // group began: with a seal in the way this stays damage.
        const first = began orelse return false;
        if (!try self.aloneEver(journal_id)) return false;
        const next: slot.Position = if (last) |l|
            .{ .epoch = l.epoch, .seq = l.seq + 1 }
        else
            .{ .epoch = 1, .seq = 1 };
        return next.order(first) != .lt;
    }

    /// Whether the break lies behind the last record that `aside` says both chains
    /// share. Then nothing behind it is lost with it: `aside` has what was cut off
    /// there, and whatever came since came from the other chain. `takeAsideBack`
    /// puts many records under one sync, so a power loss can leave a hole there.
    fn asideCovers(self: *Store, journal_id: [16]u8, last: ?slot.Position) !bool {
        var aside = try Aside.open(self) orelse return false;
        defer aside.file.close(self.io);
        var w = self.newWindow();
        defer w.deinit();
        const good = last orelse slot.Position{ .epoch = 0, .seq = 0 };
        while (try aside.next(&w)) |part| {
            if (std.mem.eql(u8, &part.journal_id, &journal_id))
                return slot.Position.order(good, part.shared) != .lt;
        }
        return false;
    }

    /// Whether no other member ever joined, as far as the files say. False if
    /// one of them cannot be read to its end. `mending` has the hole; members
    /// are never recorded there, for only data waits in the queue.
    pub fn aloneEver(self: *Store, mending: [16]u8) !bool {
        // A handle of its own: the open is still walking the store's.
        const data = try self.data_dir.openDir(self.io, ".", .{ .iterate = true });
        defer data.close(self.io);
        var dirs = data.iterate();
        while (try dirs.next(self.io)) |found| {
            if (found.kind != .directory) continue;
            const id = hexToJournalId(found.name) catch continue;
            if (std.mem.eql(u8, &id, &mending)) continue;
            const dir = try self.data_dir.openDir(self.io, found.name, .{ .iterate = true });
            defer dir.close(self.io);
            var files = dir.iterate();
            while (try files.next(self.io)) |f| {
                if (f.kind != .file or !std.mem.startsWith(u8, f.name, "seg-")) continue;
                if (!try self.fileHasNoJoin(dir, f.name)) return false;
            }
        }
        return true;
    }

    fn fileHasNoJoin(self: *Store, dir: std.Io.Dir, name: []const u8) !bool {
        const file = try dir.openFile(self.io, name, .{ .mode = .read_write });
        defer file.close(self.io);
        const len = try file.length(self.io);
        if (len < segment.header_len) return false;
        const sealed = try self.sealStatus(file, len) == .valid;
        var w = self.newWindow();
        defer w.deinit();
        w.source(&.{
            .file = file,
            .records_len = len - segment.header_len - if (sealed) @as(u64, segment.seal_len) else 0,
            .sealed = sealed,
        }, 0);
        while (w.next() catch return false) |rec| {
            const en = rec.entry orelse continue; // erased, so it was data
            if (en.kind == .join) return false;
        }
        return true;
    }

    /// The journal's entries in the queue file, by their place in it. False
    /// if the file is not whole.
    fn readQueue(
        self: *Store,
        journal_id: [16]u8,
        waiting: *std.AutoHashMap(entry.Id, u64),
    ) !bool {
        const file = self.data_dir.openFile(self.io, "unslotted.queue", .{}) catch |err|
            return if (err == error.FileNotFound) false else err;
        defer file.close(self.io);
        const bytes = try self.allocator.alloc(u8, @intCast(try file.length(self.io)));
        defer self.allocator.free(bytes);
        if (try file.readPositionalAll(self.io, bytes, 0) != bytes.len) return false;
        var it = queue.Records.of(bytes) orelse return false;
        while (it.next() catch return false) |en| {
            if (!std.mem.eql(u8, &en.journal, &journal_id)) return false;
            try waiting.put(en.id(), waiting.count());
        }
        return true;
    }

    fn cutTornTail(
        self: *Store,
        file: std.Io.File,
        walked: Walked,
        journal_id: [16]u8,
        last: ?slot.Position,
        newest: bool,
    ) !void {
        const left = walked.end - walked.good;
        // Whether the break is a torn tail (truncate) or mid-file
        // corruption (refuse, named by position, G3) is decided by what
        // follows: a valid record later in the file means the break is
        // not a crash's tail. One is usually near, if there is one.
        var size = @min(left, self.window);
        while (true) : (size = left) {
            const tail = try self.allocator.alloc(u8, @intCast(size));
            defer self.allocator.free(tail);
            if (try file.readPositionalAll(self.io, tail, walked.good) != tail.len)
                return error.Truncated;
            if (walked.bad_seal or findValidRecordAfter(tail, 0)) {
                if (newest and (try self.asideCovers(journal_id, last) or
                    try self.queueCovers(file, walked, journal_id, last))) break;
                return error.Corrupt;
            }
            if (size == left) break;
        }
        // A torn tail: truncate at the last good record.
        try file.setLength(self.io, walked.good);
        if (self.fsync != .never) try file.sync(self.io);
    }

    /// Checks and indexes one segment in a single pass: the header, every
    /// record's CRC and, for a sealed segment, the hash over the same bytes.
    fn walkSegment(
        self: *const Store,
        index: *PositionIndex,
        n: usize,
        file: std.Io.File,
        len: u64,
        journal_id: [16]u8,
        w: *Window,
    ) !Walked {
        w.file = file;
        w.pos = 0;
        w.end = len;
        w.start = 0;
        w.stop = 0;
        w.hash = null;
        if (len < segment.header_len) return error.Truncated;
        // The header is judged first, also when the file is not readable
        // much further.
        const filled = w.fill(0, segment.header_len);
        const header = if (filled) |_|
            try segment.decodeHeader(w.buf[0..segment.header_len])
        else |_|
            try self.readSegmentHeader(&.{ .file = file, .records_len = 0, .sealed = false });
        if (!std.mem.eql(u8, &header.journal_id, &journal_id)) return error.JournalIdMismatch;
        try filled;
        w.start = segment.header_len;

        // The file is header + records (+ a seal trailer when sealed).
        var seal: ?[32]u8 = null;
        if (len >= segment.header_len + segment.seal_len) {
            var trailer: [segment.seal_len]u8 = undefined;
            const at = len - segment.seal_len;
            if (w.pos == len) {
                trailer = w.buf[w.stop - segment.seal_len ..][0..segment.seal_len].*;
            } else if (try file.readPositionalAll(self.io, &trailer, at) != trailer.len) {
                return error.Truncated;
            }
            seal = segment.decodeSeal(&trailer) catch null;
            if (seal != null) {
                w.end = at;
                w.stop -= @intCast(w.pos -| at);
                w.pos = @min(w.pos, at);
                w.hash = .init(.{});
                w.hash.?.update(w.rest());
            }
        }

        var off: u64 = segment.header_len;
        while (true) {
            const bytes = w.record() orelse {
                if (w.done()) break;
                try w.fill(0, w.need());
                continue;
            };
            const rec = segment.decodeRecord(bytes) catch break;
            try index.put(rec.slot.position(), .{ .segment = n, .offset = off });
            off += bytes.len;
        }
        // The seal covers every record, also past one that is broken, and a
        // file that can not be read refuses before a broken record does.
        try w.skim();
        var sealed = false;
        if (seal) |want| {
            sealed = std.mem.eql(u8, &want, &w.hash.?.finalResult());
            if (!sealed) {
                // Damage, unless the trailer is no trailer but the end of the
                // last record's payload (see `sealStatus`). Then the walk
                // stopped short of that record, and it ends with the file.
                w.* = .{
                    .allocator = w.allocator,
                    .io = w.io,
                    .limit = w.limit,
                    .file = file,
                    .buf = w.buf,
                    .pos = off,
                    .end = len,
                };
                try w.fill(0, segment.record_prefix_len);
                const bad = Walked{ .good = off, .end = len, .sealed = false, .bad_seal = true };
                if (w.need() != len - off) return bad;
                try w.fill(0, w.need());
                const rec = segment.decodeRecord(w.rest()) catch return bad;
                try index.put(rec.slot.position(), .{ .segment = n, .offset = off });
                off = len;
            }
        }
        return .{
            .good = off,
            .end = @max(off, w.end),
            .sealed = sealed,
        };
    }

    const SealStatus = enum { absent, valid, corrupt };

    /// Whether the file ends in a valid seal trailer, and that its hash
    /// verifies against the records. `file_len` is the full file size.
    /// `absent` means the file is too short for a trailer or its last bytes
    /// are not a seal (a torn record tail); `corrupt` means a seal trailer
    /// is present but its hash does not verify — the sealed (acknowledged)
    /// prefix is damaged, and treating the trailer as records would silently
    /// truncate it (bug 2026-08-28-sweep3-hasseal-conflation).
    fn sealStatus(self: *Store, file: std.Io.File, file_len: u64) !SealStatus {
        if (file_len < segment.header_len + segment.seal_len) return .absent;
        const records_len = file_len - segment.header_len - segment.seal_len;
        var buf: [segment.seal_len]u8 = undefined;
        const n = try file.readPositionalAll(self.io, &buf, segment.header_len + records_len);
        if (n != buf.len) return .absent;
        const hash = segment.decodeSeal(&buf) catch return .absent;
        // Verify the seal against the records.
        const records = try self.allocator.alloc(u8, @intCast(records_len));
        defer self.allocator.free(records);
        const m = try file.readPositionalAll(self.io, records, segment.header_len);
        if (m != records.len) return .absent;
        if (!std.mem.eql(u8, &hash, &segment.recordsHash(records))) {
            // A trailer that does not verify is only evidence of damage if
            // it is a trailer at all. A record ends with its entry's
            // payload, and payload bytes are author-chosen, so an unsealed
            // segment whose last entry ends in 38 bytes spelling `CPST |
            // version | 32` is byte-identical here to a sealed segment
            // whose seal was corrupted. Calling that damage refuses the
            // open forever - and, since replication writes the same record
            // bytes everywhere, on every member of the group.
            //
            // A genuine trailer is written *past* the last record, so the
            // records region excluding it decodes as a whole number of
            // records and the region including it does not. A payload tail
            // is the other way round: the whole region decodes exactly and
            // the region short of 38 bytes cuts the last record. That is
            // the discriminator.
            if (try self.recordsDecodeExactly(file, file_len - segment.header_len)) {
                return .absent;
            }
            return .corrupt;
        }
        return .valid;
    }

    /// Whether `len` bytes of records, read from just past the segment
    /// header, decode as a whole number of records. `decodeRecord` bounds
    /// every step against the slice it is given, so a walk that never
    /// refuses has consumed exactly `len`.
    fn recordsDecodeExactly(self: *Store, file: std.Io.File, len: u64) !bool {
        if (len == 0) return true;
        const records = try self.allocator.alloc(u8, @intCast(len));
        defer self.allocator.free(records);
        const n = try file.readPositionalAll(self.io, records, segment.header_len);
        if (n != records.len) return false;
        var off: usize = 0;
        while (off < records.len) {
            const rec = segment.decodeRecord(records[off..]) catch return false;
            off += rec.next_offset;
        }
        return true;
    }

    /// Whether `fileStartsChain` can say yes, from the first slot alone: not
    /// for a file too short for one, nor when it names a predecessor.
    fn mayStartChain(self: *Store, sub: std.Io.Dir, seg_name: []const u8) !bool {
        const file = try sub.openFile(self.io, seg_name, .{ .mode = .read_write });
        defer file.close(self.io);
        const at = segment.header_len + segment.record_prefix_len;
        var first: [slot.encoded_len]u8 = undefined;
        if (try file.readPositionalAll(self.io, &first, at) != first.len) return false;
        return std.mem.eql(u8, &slot.decode(&first).prev_slot_hash, &slot.genesis_prev);
    }

    /// Whether the file's first record starts the chain (its prev hash is
    /// the genesis prev) — the signal the open-time generation recovery uses
    /// (see loadJournal). A torn or empty file is not a generation start.
    fn fileStartsChain(
        self: *Store,
        sub: std.Io.Dir,
        seg_name: []const u8,
    ) !bool {
        const file = try sub.openFile(self.io, seg_name, .{ .mode = .read_write });
        defer file.close(self.io);
        const len = try file.length(self.io);
        // Shorter than a header: no records, and `records_len` below would
        // underflow. loadJournal drops such a file before it gets here; the
        // guard keeps the function total for any other caller.
        if (len < segment.header_len) return false;
        const seal = try self.sealStatus(file, len);
        if (seal == .corrupt) return false;
        const sealed = seal == .valid;
        const records_len = len - segment.header_len -
            if (sealed) @as(u64, segment.seal_len) else 0;
        if (records_len == 0) return false;
        const records = try self.allocator.alloc(u8, @intCast(records_len));
        defer self.allocator.free(records);
        const n = try file.readPositionalAll(self.io, records, segment.header_len);
        if (n != records.len) return false;
        const rec = segment.decodeRecord(records) catch return false;
        return std.mem.eql(u8, &rec.slot.prev_slot_hash, &slot.genesis_prev);
    }
};

/// Whether any valid record begins at or after `from` — the test that tells
/// a torn tail (nothing valid follows; the crash's partial write is the
/// file's end) from mid-file corruption (valid data follows; refusing beats
/// truncating away good records, PRD 0001 G3). Byte-wise because a torn
/// write can start at any byte; bounded by the record region size.
fn findValidRecordAfter(records: []const u8, from: usize) bool {
    return findValidRecord(records, from) != null;
}

fn findValidRecord(records: []const u8, from: usize) ?usize {
    // Any record that decodes cleanly at or after the break is a record the
    // writer completed, so the break is corruption, not a crash's partial
    // tail. (A torn write is a partial record at the file's very end:
    // nothing valid can follow it.)
    var off = from;
    while (off < records.len) : (off += 1) {
        // Only a slot alone or an entry's magic after the slot can decode.
        // Asking first keeps a payload that looks like many long records
        // from costing a CRC over each of them.
        const rest = records[off..];
        if (rest.len < segment.slotOnlyRecordSize()) return null;
        const entry_at = rest[segment.slotOnlyRecordSize()..];
        if (std.mem.readInt(u32, rest[0..4], .little) != slot.encoded_len and
            !std.mem.startsWith(u8, entry_at, &entry.magic)) continue;
        _ = segment.decodeRecord(rest) catch continue;
        return off;
    }
    return null;
}

fn extendArchive(previous: [32]u8, hash: [32]u8, size: u64) [32]u8 {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, size, .big);
    return segment.recordsHash(&(previous ++ length ++ hash));
}

pub const Archive = struct {
    group: [32]u8,
    digest: [32]u8,

    /// Read every sealed payload. Only the captured head may grow or
    /// acquire a seal during this pass. Never enumerate later files.
    pub fn audit(
        self: Archive,
        allocator: std.mem.Allocator,
        io: std.Io,
        dir: std.Io.Dir,
        id: [16]u8,
        head: PrefixSegment,
        ctx: anytype,
    ) !void {
        if (head.ordinal == 0 or head.sealed) return error.BadPrefix;
        var digest: [32]u8 = @splat(0);
        var ordinal: u64 = 1;
        while (ordinal < head.ordinal) : (ordinal += 1) {
            var buf: [80]u8 = undefined;
            const path = try std.fmt.bufPrint(&buf, "{x}/seg-{d:0>8}", .{ id, ordinal });
            const file = try dir.openFile(io, path, .{ .mode = .read_only });
            defer file.close(io);
            const len = try file.length(io);
            if (len < segment.header_len + segment.seal_len or
                len > seal_threshold_default + 18 * 1024 * 1024) return error.BadArchive;
            const bytes = try allocator.alloc(u8, @intCast(len));
            defer allocator.free(bytes);
            if (try file.readPositionalAll(io, bytes, 0) != len) return error.Truncated;
            const header = try segment.decodeHeader(bytes[0..segment.header_len]);
            if (!std.mem.eql(u8, &id, &header.journal_id) or
                !std.mem.eql(u8, &self.group, &header.group_id)) return error.BadArchive;
            const size = bytes.len - segment.seal_len;
            const seal = try segment.decodeSeal(bytes[size..][0..segment.seal_len]);
            const records = bytes[segment.header_len..size];
            if (!std.mem.eql(u8, &seal, &segment.recordsHash(records))) return error.Corrupt;
            digest = extendArchive(digest, seal, size);
            try ctx.consume(records);
        }
        if (!std.mem.eql(u8, &digest, &self.digest)) return error.BadArchive;
        const bytes = try head.read(allocator, io, dir, id);
        defer allocator.free(bytes);
        try ctx.consume(PrefixSegment.records(bytes));
    }
};

pub const StreamRecord = segment.Record;

/// An immutable boundary supplied by a trusted running writer. A head may
/// grow or become sealed after capture. Only read its original byte range.
/// Unlike Store.open this path never locks, repairs or truncates the store.
pub const PrefixSegment = struct {
    ordinal: u64,
    size: u64,
    sealed: bool,
    digest: [32]u8,

    pub fn read(
        part: PrefixSegment,
        allocator: std.mem.Allocator,
        io: std.Io,
        dir: std.Io.Dir,
        id: [16]u8,
    ) ![]u8 {
        // The CLI seals before the first append past the threshold.
        const max = seal_threshold_default + @as(u64, @import("../net/framing.zig").max_body_bytes);
        if (part.size < segment.header_len or part.size > max) return error.BadPrefix;
        var path_buf: [80]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{x}/seg-{d:0>8}", .{ id, part.ordinal });
        const file = try dir.openFile(io, path, .{ .mode = .read_only });
        defer file.close(io);
        const bytes = try allocator.alloc(u8, @intCast(part.size));
        errdefer allocator.free(bytes);
        if (try file.readPositionalAll(io, bytes, 0) != part.size) return error.Truncated;
        if (!std.mem.eql(u8, &segment.recordsHash(bytes), &part.digest)) return error.Corrupt;
        const header = try segment.decodeHeader(bytes[0..segment.header_len]);
        if (!std.mem.eql(u8, &id, &header.journal_id)) return error.JournalIdMismatch;
        if (part.sealed) {
            var trailer: [segment.seal_len]u8 = undefined;
            if (try file.readPositionalAll(io, &trailer, part.size) != trailer.len)
                return error.Truncated;
            const seal = try segment.decodeSeal(&trailer);
            const region = bytes[segment.header_len..];
            if (!std.mem.eql(u8, &seal, &segment.recordsHash(region))) return error.Corrupt;
        }
        return bytes;
    }

    pub fn records(bytes: []const u8) []const u8 {
        return bytes[segment.header_len..];
    }

    pub fn decode(bytes: []const u8) !segment.Record {
        return segment.decodeRecord(bytes);
    }
};

/// The journal's subdirectory name: its id in lowercase hex.
pub fn journalDirName(allocator: std.mem.Allocator, journal_id: [16]u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{x}", .{journal_id});
}

fn hexToJournalId(name: []const u8) error{ BadHex, WrongLength }![16]u8 {
    if (name.len != 32) return error.WrongLength;
    var out: [16]u8 = undefined;
    for (0..16) |i| {
        out[i] = (try hexNibble(name[i * 2]) << 4) | try hexNibble(name[i * 2 + 1]);
    }
    return out;
}

fn hexNibble(c: u8) error{BadHex}!u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        else => error.BadHex,
    };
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

    fn dataDir(self: *TestEnv) !std.Io.Dir {
        self.tmp.dir.createDir(tio, "data", .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        return self.tmp.dir.openDir(tio, "data", .{ .iterate = true });
    }

    fn openStore(self: *TestEnv) !*Store {
        return Store.open(test_alloc, tio, try self.dataDir(), .{});
    }

    fn deinit(self: *TestEnv) void {
        self.tmp.cleanup();
    }
};

/// The testing io with a trace of the calls durability rests on, and a
/// limit on the bytes the disk still accepts: a write past it is cut short
/// and the next one fails, as on a full disk. One at a time.
pub const TestIo = struct {
    pub const Op = struct { kind: enum { write, sync, truncate }, handle: std.Io.File.Handle };

    pub var room: usize = undefined;
    pub var sync_fails: bool = undefined;
    var ops: [64]Op = undefined;
    var len: usize = undefined;
    var vtable: std.Io.VTable = undefined;

    pub fn init(bytes: usize) std.Io {
        room = bytes;
        sync_fails = false;
        len = 0;
        vtable = tio.vtable.*;
        vtable.fileWritePositional = write;
        vtable.fileSync = sync;
        vtable.fileSetLength = setLength;
        return .{ .userdata = tio.userdata, .vtable = &vtable };
    }

    /// The calls since the last `take`.
    pub fn take() []const Op {
        defer len = 0;
        return ops[0..len];
    }

    fn note(op: Op) void {
        ops[len % ops.len] = op;
        len += 1;
    }

    fn write(
        ctx: ?*anyopaque,
        file: std.Io.File,
        header: []const u8,
        data: []const []const u8,
        splat: usize,
        offset: u64,
    ) std.Io.File.WritePositionalError!usize {
        note(.{ .kind = .write, .handle = file.handle });
        if (room == 0) return error.NoSpaceLeft;
        var total: usize = header.len;
        for (data) |bytes| total += bytes.len;
        const n = if (total <= room)
            try tio.vtable.fileWritePositional(ctx, file, header, data, splat, offset)
        else
            try tio.vtable.fileWritePositional(
                ctx,
                file,
                &.{},
                &.{data[0][0..@min(room, data[0].len)]},
                1,
                offset,
            );
        room -= n;
        return n;
    }

    fn sync(ctx: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
        note(.{ .kind = .sync, .handle = file.handle });
        if (sync_fails) return error.InputOutput;
        return tio.vtable.fileSync(ctx, file);
    }

    fn setLength(ctx: ?*anyopaque, file: std.Io.File, n: u64) std.Io.File.SetLengthError!void {
        note(.{ .kind = .truncate, .handle = file.handle });
        return tio.vtable.fileSetLength(ctx, file, n);
    }
};

/// A synthetic slot chained from the previous one (only seq 1 starts the
/// chain), so the fixtures model a real journal — the open-time generation
/// recovery reads the first record's prev hash, and an all-zeros prev on
/// every slot would make every file look like a generation start.
fn testSlot(seq: u64) slot.Slot {
    return .{
        .epoch = 1,
        .seq = seq,
        .slot_ts_ms = 1000,
        .entry_hash = @as([32]u8, @splat(0xAB)),
        .prev_slot_hash = if (seq > 1) blk: {
            const prev = testSlot(seq - 1);
            break :blk slot.slotHash(&prev);
        } else slot.genesis_prev,
        .leader = "fedcba9876543210".*,
        .signature = @as([64]u8, @splat(0)),
    };
}

fn testEntry(seq: u64, payload: []const u8) entry.Entry {
    return .{
        .kind = .data,
        .journal = "0123456789abcdef".*,
        .author = "fedcba9876543210".*,
        .author_seq = seq,
        .author_ts_ms = 0,
        .ttl_ms = 0,
        .payload_hash = entry.payloadHash(payload),
        .payload_len = @intCast(payload.len),
        .payload_omitted = false,
        .signature = @as([64]u8, @splat(0)),
        .payload = payload,
    };
}

fn appendN(store: *Store, journal_id: [16]u8, n: u64) !void {
    for (1..n + 1) |seq| {
        const sl = testSlot(seq);
        const en = testEntry(seq, "payload");
        try store.append(journal_id, &sl, &en);
    }
}

test "firstFrom finds what a walk of everything would find" {
    var index = PositionIndex.init(test_alloc);
    defer index.deinit();
    const at = IndexEntry{ .segment = 0, .offset = 0 };
    try std.testing.expectEqual(null, index.firstFrom(.{ .epoch = 1, .seq = 1 }));
    const there = [_][2]u64{ .{ 1, 1 }, .{ 1, 2 }, .{ 1, 3 }, .{ 2, 1 }, .{ 4, 1 }, .{ 4, 2 } };
    for (there) |p| try index.put(.{ .epoch = p[0], .seq = p[1] }, at);
    for (0..6) |epoch| for (0..6) |seq| {
        const from = slot.Position{ .epoch = epoch, .seq = seq };
        const want: ?slot.Position = for (there) |p| {
            const position = slot.Position{ .epoch = p[0], .seq = p[1] };
            if (position.order(from) != .lt) break position;
        } else null;
        try std.testing.expectEqual(want, index.firstFrom(from));
    };
}

test "appends survive reopen, in order, and read by position" {
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;
    const group_id = @as([32]u8, @splat(0x77));

    {
        const store = try env.openStore();
        defer store.deinit();
        try store.createJournal(journal_id, group_id);
        try appendN(store, journal_id, 3);
    }

    const store = try env.openStore();
    defer store.deinit();
    try std.testing.expect(store.hasJournal(journal_id));
    var count: usize = 0;
    try store.scan(journal_id, &count, struct {
        fn cb(c: *usize, _: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
            try std.testing.expectEqualStrings("payload", en.?.payload);
            c.* += 1;
        }
    }.cb);
    try std.testing.expectEqual(@as(usize, 3), count);

    var buf: [512]u8 = undefined;
    const rec = (try store.read(journal_id, .{ .epoch = 1, .seq = 2 }, &buf)).?;
    try std.testing.expectEqual(@as(u64, 2), rec.slot.seq);
    try std.testing.expectEqualStrings("payload", rec.entry.?.payload);
}

fn expectSameFiles(a: std.Io.Dir, b: std.Io.Dir) !usize {
    var count: usize = 0;
    var it = a.iterate();
    while (try it.next(tio)) |item| : (count += 1) {
        const want = try a.readFileAlloc(tio, item.name, test_alloc, .unlimited);
        defer test_alloc.free(want);
        const got = try b.readFileAlloc(tio, item.name, test_alloc, .unlimited);
        defer test_alloc.free(got);
        try std.testing.expectEqualSlices(u8, want, got);
    }
    return count;
}

test "a group leaves the files, index and digests of single appends" {
    const id = "0123456789abcdef".*;
    const sizes = [_]usize{ 0, 7, 900, 1, 64, 3000, 12, write_direct_min, 400, 5, 5, 700 };
    const payload: [write_direct_min]u8 = @splat('p');
    var records: [sizes.len]segment.Record = undefined;
    for (&records, sizes, 1..) |*rec, size, seq| rec.* = .{
        .slot = testSlot(seq),
        .entry = testEntry(seq, payload[0..size]),
        .next_offset = 0,
    };
    var buf: [1 << 16]u8 = undefined;
    // From one record per segment to all in one, and from a buffer that
    // holds no record to one that holds the whole group.
    for ([_]u64{ 1, 341, 800, 1500, 5000, 1 << 20 }) |threshold| {
        for ([_]usize{ 0, 340, 347, 1000, 4000, buf.len }) |room| {
            for ([_]bool{ false, true }) |streaming| {
                var single_env = TestEnv.init();
                defer single_env.deinit();
                var group_env = TestEnv.init();
                defer group_env.deinit();
                const options = OpenOptions{ .seal_threshold = threshold, .fsync = .never };
                const single = try Store.open(test_alloc, tio, try single_env.dataDir(), options);
                defer single.deinit();
                const group = try Store.open(test_alloc, tio, try group_env.dataDir(), options);
                defer group.deinit();
                for ([_]*Store{ single, group }) |st| {
                    try st.createJournal(id, @splat(0x77));
                    try st.trackPrefix(id);
                    st.streaming = streaming;
                    try st.append(id, &records[0].slot, &records[0].entry.?);
                }
                for (records[1..]) |*rec| try single.append(id, &rec.slot, &rec.entry.?);
                try group.appendGroup(id, records[1..9], buf[0..room]);
                try group.appendGroup(id, records[9..], buf[0..room]);

                const a = single.journals.get(id).?;
                const b = group.journals.get(id).?;
                try std.testing.expectEqual(a.next_ordinal - 1, try expectSameFiles(a.dir, b.dir));
                try std.testing.expectEqual(a.head_records_len, b.head_records_len);
                try std.testing.expectEqualSlices(u8, &single.archive, &group.archive);
                const want = try single.capturePrefix(id);
                defer test_alloc.free(want);
                const got = try group.capturePrefix(id);
                defer test_alloc.free(got);
                try std.testing.expectEqualDeep(want, got);
                if (streaming) continue;
                var read_buf: [write_direct_min + 512]u8 = undefined;
                for (&records) |*rec| {
                    const found = (try group.read(id, rec.slot.position(), &read_buf)).?;
                    try std.testing.expectEqualDeep(rec.slot, found.slot);
                    try std.testing.expectEqualDeep(rec.entry, found.entry);
                }
            }
        }
    }
}

test "a group syncs its segment once, after its last write" {
    var env = TestEnv.init();
    defer env.deinit();
    const id = "0123456789abcdef".*;
    const store = try Store.open(test_alloc, TestIo.init(1 << 20), try env.dataDir(), .{});
    defer store.deinit();
    try store.createJournal(id, @splat(0));
    var records: [5]segment.Record = undefined;
    for (&records, 1..) |*rec, seq| rec.* = .{
        .slot = testSlot(seq),
        .entry = testEntry(seq, "payload"),
        .next_offset = 0,
    };
    var buf: [4096]u8 = undefined;
    _ = TestIo.take();
    try store.appendGroup(id, &records, &buf);
    const file = store.journals.get(id).?.segments.items[0].file.handle;
    try std.testing.expectEqualDeep(&[_]TestIo.Op{
        .{ .kind = .write, .handle = file },
        .{ .kind = .sync, .handle = file },
    }, TestIo.take());
    try std.testing.expectEqual(Fsync.every, store.fsync);
}

test "tracking a prefix hashes a segment larger than its read buffer" {
    var env = TestEnv.init();
    defer env.deinit();
    const id = "0123456789abcdef".*;
    const store = try env.openStore();
    defer store.deinit();
    try store.createJournal(id, @splat(0));
    const payload = try test_alloc.alloc(u8, 2 * write_buffer_max + 12345);
    defer test_alloc.free(payload);
    for (payload, 0..) |*byte, i| byte.* = @truncate(i *% 31 >> 3);
    try store.append(id, &testSlot(1), &testEntry(1, payload));
    try store.trackPrefix(id);
    try store.append(id, &testSlot(2), &testEntry(2, "tail"));
    const parts = try store.capturePrefix(id);
    defer test_alloc.free(parts);
    const seg = &store.journals.get(id).?.segments.items[0];
    const bytes = try test_alloc.alloc(u8, segment.header_len + seg.records_len);
    defer test_alloc.free(bytes);
    try std.testing.expectEqual(bytes.len, try seg.file.readPositionalAll(tio, bytes, 0));
    try std.testing.expectEqualSlices(u8, &segment.recordsHash(bytes), &parts[0].digest);
}

test "scanFrom starts at an indexed position" {
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;
    const store = try env.openStore();
    defer store.deinit();
    try store.createJournal(journal_id, @as([32]u8, @splat(0)));
    try appendN(store, journal_id, 3);

    var seen = std.ArrayListUnmanaged(u64).empty;
    defer seen.deinit(test_alloc);
    try store.scanFrom(journal_id, .{ .epoch = 1, .seq = 2 }, &seen, struct {
        fn cb(
            list: *std.ArrayListUnmanaged(u64),
            sl: *const slot.Slot,
            _: ?*const entry.Entry,
        ) !void {
            try list.append(test_alloc, sl.seq);
        }
    }.cb);
    try std.testing.expectEqualSlices(u64, &.{ 2, 3 }, seen.items);
}

test "a stream hands out what a scan does" {
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;
    const store = try env.openStore();
    defer store.deinit();
    store.fsync = .never;
    store.seal_threshold = 3 * walk_len;
    try store.createJournal(journal_id, @as([32]u8, @splat(0)));
    // Around both read sizes, several windows long, and enough small ones to
    // put a record across every kind of boundary.
    const head = segment.record_prefix_len + slot.encoded_len + entry.header_len;
    const sizes = [_]usize{
        0,                     1,             255,                  256,
        64 * 1024 - head,      8192,          64 * 1024 - head + 1, 77_777,
        walk_len - head,       1,             walk_len - head + 1,  0,
        5 * walk_len + 12_345, 256,           2 * walk_len,         64 * 1024,
        walk_len - 1,          3 * 64 * 1024, 100_003,              9,
    };
    const count = 6 * sizes.len;
    const bytes = try test_alloc.alloc(u8, 6 * walk_len);
    defer test_alloc.free(bytes);
    for (bytes, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 8));
    for (1..count + 1) |seq| {
        const sl = testSlot(seq);
        const en = testEntry(seq, bytes[seq..][0..sizes[seq % sizes.len]]);
        try store.append(journal_id, &sl, &en);
    }
    try std.testing.expect(store.journals.get(journal_id).?.segments.items.len > 3);

    const Walk = struct {
        next: u64,
        stop: u64,
        bytes: []const u8,

        fn cb(c: *@This(), sl: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
            if (c.next == c.stop) return error.Stop;
            try std.testing.expectEqual(c.next, sl.seq);
            const want = c.bytes[c.next..][0..sizes[c.next % sizes.len]];
            try std.testing.expect(std.mem.eql(u8, want, en.?.payload));
            c.next += 1;
        }
    };
    var all = Walk{ .next = 1, .stop = 0, .bytes = bytes };
    // {0, 0} names no record: from the start, like `scan`.
    try store.streamFrom(journal_id, .{ .epoch = 0, .seq = 0 }, &all, Walk.cb);
    try std.testing.expectEqual(count + 1, all.next);
    for (1..count + 1) |seq| {
        const from = slot.Position{ .epoch = 1, .seq = seq };
        var tail = Walk{ .next = seq, .stop = 0, .bytes = bytes };
        try store.streamFrom(journal_id, from, &tail, Walk.cb);
        try std.testing.expectEqual(count + 1, tail.next);
        var one = Walk{ .next = seq, .stop = seq + 1, .bytes = bytes };
        const stopped = store.streamFrom(journal_id, from, &one, Walk.cb);
        if (seq == count) try stopped else try std.testing.expectError(error.Stop, stopped);
    }
}

test "a stream of a long segment keeps to its window" {
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;
    const store = try env.openStore();
    defer store.deinit();
    store.fsync = .never;
    try store.createJournal(journal_id, @as([32]u8, @splat(0)));
    const payload: [64 * 1024]u8 = @splat('x');
    var en = testEntry(1, &payload);
    const sl = testSlot(1);
    const count = 70 * walk_len / payload.len;
    for (0..count) |_| try store.append(journal_id, &sl, &en);
    // Room for one window and nothing else.
    const Walk = struct {
        fn cb(c: *usize, _: *const slot.Slot, e: ?*const entry.Entry) anyerror!void {
            try std.testing.expectEqual(64 * 1024, e.?.payload.len);
            c.* += 1;
        }
    };
    const room = try test_alloc.alloc(u8, walk_len);
    defer test_alloc.free(room);
    var fixed = std.heap.FixedBufferAllocator.init(room);
    store.allocator = fixed.allocator();
    defer store.allocator = test_alloc;
    var seen: usize = 0;
    try store.streamFrom(journal_id, .{ .epoch = 0, .seq = 0 }, &seen, Walk.cb);
    try std.testing.expectEqual(count, seen);
}

test "an append that the disk fails leaves the store as it was" {
    const id = "0123456789abcdef".*;
    const payload: [9000]u8 = @splat('x');
    var buf: [10_000]u8 = undefined;
    for ([_]bool{ false, true }) |encoded| for ([_]bool{ false, true }) |on_sync| {
        var env = TestEnv.init();
        defer env.deinit();
        const store = try Store.open(test_alloc, TestIo.init(1 << 20), try env.dataDir(), .{});
        {
            defer store.deinit();
            try store.createJournal(id, @splat(0));
            try store.append(id, &testSlot(1), &testEntry(1, "one"));
            try store.trackPrefix(id);
            const seg = &store.journals.get(id).?.segments.items[0];
            const len = try seg.file.length(tio);
            const big = testEntry(2, &payload);
            const size = segment.recordSize(&testSlot(2), &big);
            segment.encodeRecord(&testSlot(2), &big, buf[0..size]);
            if (on_sync) TestIo.sync_fails = true else TestIo.room = 5000;
            const at = testSlot(2).position();
            const failed = if (encoded)
                store.appendRecord(id, at, buf[0..size])
            else
                store.append(id, &testSlot(2), &big);
            try std.testing.expectError(
                if (on_sync) error.InputOutput else error.NoSpaceLeft,
                failed,
            );
            try std.testing.expectEqual(len, try seg.file.length(tio));
            try std.testing.expectEqual(null, try store.read(id, at, &buf));
            TestIo.sync_fails = false;
            TestIo.room = 1 << 20;
            // Its place, and the running hash, are free for the next one.
            try store.append(id, &testSlot(2), &testEntry(2, "two"));
            const parts = try store.capturePrefix(id);
            defer test_alloc.free(parts);
            const all = try test_alloc.alloc(u8, @intCast(parts[0].size));
            defer test_alloc.free(all);
            try std.testing.expectEqual(all.len, try seg.file.readPositionalAll(tio, all, 0));
            var hash = Sha256.init(.{});
            hash.update(all);
            try std.testing.expectEqualSlices(u8, &hash.finalResult(), &parts[0].digest);
        }
        const again = try env.openStore();
        defer again.deinit();
        try std.testing.expectEqual(2, again.recordCount(id));
        const rec = (try again.read(id, testSlot(2).position(), &buf)).?;
        try std.testing.expectEqualStrings("two", rec.entry.?.payload);
    };
}

test "a segment that the disk does not let start leaves no file between two others" {
    const id = "0123456789abcdef".*;
    for (0..segment.seal_len + segment.header_len + 1) |room| {
        var env = TestEnv.init();
        defer env.deinit();
        {
            const store = try Store.open(test_alloc, TestIo.init(1 << 20), try env.dataDir(), .{
                .seal_threshold = 1000,
            });
            defer store.deinit();
            try store.createJournal(id, @splat(0));
            const payload: [1000]u8 = @splat('x');
            try store.append(id, &testSlot(1), &testEntry(1, &payload));
            TestIo.room = room;
            const second = testEntry(2, "second");
            try std.testing.expectError(error.NoSpaceLeft, store.append(id, &testSlot(2), &second));
            TestIo.room = 1 << 20;
            try store.append(id, &testSlot(2), &second);
            const segments = store.journals.get(id).?.segments.items;
            try std.testing.expectEqual(2, segments.len);
            try std.testing.expectEqual(2, segments[1].ordinal);
        }
        const again = try env.openStore();
        defer again.deinit();
        try std.testing.expectEqual(2, again.recordCount(id));
    }
}

test "a stream refuses a shortened segment before its first record" {
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;
    const store = try env.openStore();
    defer store.deinit();
    try store.createJournal(journal_id, @as([32]u8, @splat(0)));
    const payload: [30_000]u8 = @splat('x');
    for (1..21) |seq| {
        const sl = testSlot(seq);
        const en = testEntry(seq, &payload);
        try store.append(journal_id, &sl, &en);
    }
    const file = store.journals.get(journal_id).?.segments.items[0].file;
    const len = try file.length(tio);
    const start = slot.Position{ .epoch = 1, .seq = 1 };
    var seen: usize = 0;
    const count = struct {
        fn cb(c: *usize, _: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {
            c.* += 1;
        }
    }.cb;
    // A damaged record is refused at its turn, after the ones before it.
    try file.writePositionalAll(tio, "?", len - 1);
    try std.testing.expectError(error.BadCrc, store.streamFrom(journal_id, start, &seen, count));
    try std.testing.expectEqual(19, seen);
    try file.setLength(tio, len - 1);
    seen = 0;
    try std.testing.expectError(error.Truncated, store.streamFrom(journal_id, start, &seen, count));
    try std.testing.expectEqual(0, seen);
}

test "an indexed record with a bad CRC is Corrupt, not missing" {
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;
    const store = try env.openStore();
    defer store.deinit();
    try store.createJournal(journal_id, @as([32]u8, @splat(0)));
    try appendN(store, journal_id, 3);

    const jd = store.journals.get(journal_id).?;
    const where = jd.index.get(.{ .epoch = 1, .seq = 2 }).?;
    const seg = jd.segments.items[where.segment];
    // Flip a body byte (past the len/crc prefix) through the same fd `read` uses.
    const flip_at = where.offset + segment.record_prefix_len + 4;
    var one: [1]u8 = undefined;
    const n = try seg.file.readPositionalAll(tio, &one, flip_at);
    try std.testing.expectEqual(@as(usize, 1), n);
    one[0] ^= 0x40;
    try seg.file.writePositionalAll(tio, &one, flip_at);

    var buf: [512]u8 = undefined;
    try std.testing.expectError(
        error.Corrupt,
        store.read(journal_id, .{ .epoch = 1, .seq = 2 }, &buf),
    );
}

test "a torn tail is truncated at open and the verified head survives (G4 unit half)" {
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;

    {
        const store = try env.openStore();
        defer store.deinit();
        try store.createJournal(journal_id, @as([32]u8, @splat(0)));
        try appendN(store, journal_id, 3);
    }

    // Cut the file mid-record-3: keep the header + 2 full records + half of
    // the third record's body.
    const seg_path = try std.fmt.allocPrint(test_alloc, "data/{x}/seg-00000001", .{journal_id});
    defer test_alloc.free(seg_path);
    const file = try env.tmp.dir.openFile(tio, seg_path, .{ .mode = .read_write });
    defer file.close(tio);
    const len = try file.length(tio);
    try file.setLength(tio, len - 20);

    const store = try env.openStore();
    defer store.deinit();
    var count: usize = 0;
    try store.scan(journal_id, &count, struct {
        fn cb(c: *usize, _: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {
            c.* += 1;
        }
    }.cb);
    try std.testing.expectEqual(@as(usize, 2), count);
}

test "a sealed segment whose seal hash does not verify refuses to open" {
    // Bug 2026-08-28-sweep3-hasseal-conflation: hasSeal reported false for
    // a present-but-invalid seal trailer, so the trailer was scanned as
    // records and the sealed (acknowledged) prefix was silently truncated.
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;

    {
        const data_dir = try env.dataDir();
        const store = try Store.open(test_alloc, tio, data_dir, .{ .seal_threshold = 200 });
        defer store.deinit();
        try store.createJournal(journal_id, @as([32]u8, @splat(0)));
        try appendN(store, journal_id, 3); // the first two appends seal segments
    }

    // Damage the first (sealed) segment's seal trailer hash: the records
    // are intact, but the seal no longer verifies — corruption, not a torn
    // tail, and the open must refuse rather than drop the prefix.
    const seg_path = try std.fmt.allocPrint(test_alloc, "data/{x}/seg-00000001", .{journal_id});
    defer test_alloc.free(seg_path);
    const file = try env.tmp.dir.openFile(tio, seg_path, .{ .mode = .read_write });
    defer file.close(tio);
    const len = try file.length(tio);
    var one: [1]u8 = undefined;
    _ = try file.readPositionalAll(tio, &one, len - 10);
    one[0] ^= 0x40;
    try file.writePositionalAll(tio, &one, len - 10);

    try std.testing.expectError(error.Corrupt, env.openStore());
}

test "an entry payload ending in seal-trailer bytes does not brick the open" {
    // Bug 2026-08-31-payload-tail-mimics-seal-trailer: sealStatus decided
    // "sealed" from the file's last 38 bytes alone, and a record ends with
    // its entry's payload. A payload whose tail spells `CPST | version |
    // 32 bytes` therefore read as a seal whose hash does not verify, which
    // the open reports as Corrupt - permanently, and on every member,
    // because replication writes the same record bytes everywhere.
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;

    var payload = @as([64]u8, @splat(0));
    var seal_buf: [segment.seal_len]u8 = undefined;
    segment.encodeSeal(@as([32]u8, @splat(0xCD)), &seal_buf);
    @memcpy(payload[payload.len - segment.seal_len ..], &seal_buf);

    {
        const store = try env.openStore();
        defer store.deinit();
        try store.createJournal(journal_id, @as([32]u8, @splat(0)));
        const sl = testSlot(1);
        const en = testEntry(1, &payload);
        try store.append(journal_id, &sl, &en);
    }

    const store = try env.openStore();
    defer store.deinit();
    const Seen = struct {
        count: usize = 0,
        payload_len: usize = 0,
    };
    var seen = Seen{};
    try store.scanFrom(journal_id, .{ .epoch = 1, .seq = 1 }, &seen, struct {
        fn cb(s: *Seen, _: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
            s.count += 1;
            if (en) |e| s.payload_len = e.payload.len;
        }
    }.cb);
    try std.testing.expectEqual(@as(usize, 1), seen.count);
    try std.testing.expectEqual(payload.len, seen.payload_len);
}

test "mid-file corruption refuses the open and names the journal (G3)" {
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;

    {
        const store = try env.openStore();
        defer store.deinit();
        try store.createJournal(journal_id, @as([32]u8, @splat(0)));
        try appendN(store, journal_id, 3);
    }

    // Flip one byte inside the second record's body.
    const seg_path = try std.fmt.allocPrint(test_alloc, "data/{x}/seg-00000001", .{journal_id});
    defer test_alloc.free(seg_path);
    const file = try env.tmp.dir.openFile(tio, seg_path, .{ .mode = .read_write });
    defer file.close(tio);
    var one: [1]u8 = undefined;
    const n = try file.readPositionalAll(tio, &one, segment.header_len + 60);
    try std.testing.expectEqual(@as(usize, 1), n);
    one[0] ^= 0x40;
    try file.writePositionalAll(tio, &one, segment.header_len + 60);

    try std.testing.expectError(error.Corrupt, env.openStore());
}

test "a refused open frees the journal state it had already built" {
    // The G3 refusal is a supported outcome, and loadJournal builds the
    // JournalDir in place before it can happen: the index table, the
    // segment list and the descriptors of the segments already adopted were
    // all lost on the way out, and Store.open's own errdefer freed the
    // journals map without its values, so an earlier journal was lost whole.
    // std.testing.allocator reports the leak.
    var env = TestEnv.init();
    defer env.deinit();
    const bad_id = "0123456789abcdef".*;
    const good_id = "fedcba9876543210".*;

    {
        const store = try env.openStore();
        defer store.deinit();
        try store.createJournal(bad_id, @as([32]u8, @splat(0)));
        try appendN(store, bad_id, 3);
        // A second, healthy journal: whichever the directory scan reaches
        // first, one of the two error paths carries it.
        try store.createJournal(good_id, @as([32]u8, @splat(0)));
        try appendN(store, good_id, 2);
    }

    // Flip a byte inside the *second* record, so the scan indexes the first
    // one before it breaks - the index map is allocated by then - and a
    // valid third record after the break makes it mid-file corruption
    // rather than a torn tail.
    const seg_path = try std.fmt.allocPrint(test_alloc, "data/{x}/seg-00000001", .{bad_id});
    defer test_alloc.free(seg_path);
    const record_len = segment.record_prefix_len + slot.encoded_len +
        entry.header_len + "payload".len;
    const at = segment.header_len + record_len + 60;
    {
        const file = try env.tmp.dir.openFile(tio, seg_path, .{ .mode = .read_write });
        defer file.close(tio);
        var one: [1]u8 = undefined;
        const n = try file.readPositionalAll(tio, &one, at);
        try std.testing.expectEqual(@as(usize, 1), n);
        one[0] ^= 0x40;
        try file.writePositionalAll(tio, &one, at);
    }

    try std.testing.expectError(error.Corrupt, env.openStore());
}

test "a newer segment version is refused, not misread (G5)" {
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;

    {
        const store = try env.openStore();
        defer store.deinit();
        try store.createJournal(journal_id, @as([32]u8, @splat(0)));
        try appendN(store, journal_id, 1);
    }

    const seg_path = try std.fmt.allocPrint(test_alloc, "data/{x}/seg-00000001", .{journal_id});
    defer test_alloc.free(seg_path);
    const file = try env.tmp.dir.openFile(tio, seg_path, .{ .mode = .read_write });
    defer file.close(tio);
    var version_buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &version_buf, segment.version + 1, .little);
    try file.writePositionalAll(tio, &version_buf, 4);

    try std.testing.expectError(error.UnsupportedVersion, env.openStore());
}

test "the directory lock excludes a second opener and releases on close" {
    var env = TestEnv.init();
    defer env.deinit();
    const store = try env.openStore();
    try std.testing.expectError(error.AlreadyOpen, env.openStore());
    store.deinit();

    const reopened = try env.openStore();
    defer reopened.deinit();
}

test "a refused open closes the data directory handle it was handed" {
    // Bug 2026-08-31-store-open-leaks-the-data-dir-on-refusal: `open`
    // documents that it takes ownership of the handle, but only `deinit`
    // ever closed it, so every refusal - the LOCK open, `AlreadyOpen`, the
    // struct allocation, any `loadAll` failure - returned with the caller's
    // descriptor still open and nobody left to close it. `Node.open`
    // documents the same ownership and has no fallback of its own, and
    // `error.AlreadyOpen` is a first-class outcome the CLI matches on, so
    // every `coppiz append`/`head`/`read` against a served directory leaked
    // one directory descriptor.
    //
    // POSIX hands out the lowest free descriptor, so the leak is observable
    // without counting fds: if the refused open closed what it was given,
    // the next open of the same directory gets the same number back.
    var env = TestEnv.init();
    defer env.deinit();
    const holder = try env.openStore();
    defer holder.deinit();

    const first = try env.dataDir();
    const handle = first.handle;
    try std.testing.expectError(error.AlreadyOpen, Store.open(test_alloc, tio, first, .{}));

    const second = try env.dataDir();
    defer second.close(tio);
    try std.testing.expectEqual(handle, second.handle);
}

test "a small seal threshold spans segments and reopens cleanly" {
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;

    const data_dir = try env.dataDir();
    const store = try Store.open(test_alloc, tio, data_dir, .{ .seal_threshold = 200 });
    try store.createJournal(journal_id, @as([32]u8, @splat(0)));
    try appendN(store, journal_id, 5);
    store.deinit();

    const store2 = try env.openStore();
    defer store2.deinit();
    var count: usize = 0;
    try store2.scan(journal_id, &count, struct {
        fn cb(c: *usize, _: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {
            c.* += 1;
        }
    }.cb);
    try std.testing.expectEqual(@as(usize, 5), count);
}

test "compact then seal and a second compact never collide with segment names" {
    // Bug 2026-08-28-segment-ordinal-collision-after-compact: sealHead named
    // the next segment from the segment count, which after a compaction
    // equals the journal's own first segment file and truncated it; the
    // second compaction rewrote over the currently-open files.
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;
    const author = "fedcba9876543210".*;

    {
        const data_dir = try env.dataDir();
        const store = try Store.open(test_alloc, tio, data_dir, .{ .seal_threshold = 200 });
        defer store.deinit();
        try store.createJournal(journal_id, @as([32]u8, @splat(0)));
        try appendN(store, journal_id, 5);
        try store.compact(journal_id, &.{
            .{ .author = author, .author_seq = 3 },
        }, .none);
        // The append crosses the threshold and seals the head; before the
        // fix the fresh segment name re-created the journal's own first
        // segment file (truncating it) and the seal failed with Truncated.
        const sl6 = testSlot(6);
        const en6 = testEntry(6, "payload");
        try store.append(journal_id, &sl6, &en6);
        const sl7 = testSlot(7);
        const en7 = testEntry(7, "payload");
        try store.append(journal_id, &sl7, &en7);
        // A second compaction is the rewrite-over-live-files variant.
        try store.compact(journal_id, &.{
            .{ .author = author, .author_seq = 5 },
        }, .none);
    }

    const store = try env.openStore();
    defer store.deinit();
    var seen = std.ArrayListUnmanaged(u64).empty;
    defer seen.deinit(test_alloc);
    try store.scan(journal_id, &seen, struct {
        fn cb(
            list: *std.ArrayListUnmanaged(u64),
            sl: *const slot.Slot,
            en: ?*const entry.Entry,
        ) anyerror!void {
            if (en != null) try list.append(test_alloc, sl.seq);
        }
    }.cb);
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 4, 6, 7 }, seen.items);
}

test "open recovers a crashed compaction: the newer generation wins, stale files are deleted" {
    // Bug 2026-08-29-compact-not-crash-atomic: a crash between writing the
    // compacted generation and deleting the old one leaves both on disk,
    // and loadJournal used to fold both copies of the same slots (refusing
    // the open). The generation recovery keeps the newer generation — the
    // later file whose first record starts the chain — and deletes the
    // stale files before it.
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;

    var snap_names: [8][64]u8 = undefined;
    // The formatted path, not the whole 64-byte buffer: `bufPrint` writes a
    // 50-character path and leaves the tail undefined, and passing the array
    // by pointer handed `createFile` those bytes as part of the name.
    var snap_paths: [8][]const u8 = undefined;
    var snap_bytes: [8][]u8 = undefined;
    var snap_count: usize = 0;
    defer for (snap_bytes[0..snap_count]) |b| test_alloc.free(b);
    {
        const data_dir = try env.dataDir();
        const store = try Store.open(test_alloc, tio, data_dir, .{ .seal_threshold = 200 });
        defer store.deinit();
        try store.createJournal(journal_id, @as([32]u8, @splat(0)));
        try appendN(store, journal_id, 5);
        // Snapshot the pre-compaction generation (ordinals 1..k).
        const jd = store.journals.get(journal_id).?;
        for (jd.segments.items, 0..) |seg, i| {
            const len = try seg.file.length(tio);
            const buf = try test_alloc.alloc(u8, @intCast(len));
            const n = try seg.file.readPositionalAll(tio, buf, 0);
            try std.testing.expectEqual(@as(usize, @intCast(len)), n);
            snap_bytes[i] = buf;
            snap_paths[i] = try std.fmt.bufPrint(
                &snap_names[i],
                "data/{x}/seg-{d:0>8}",
                .{ journal_id, i + 1 },
            );
            snap_count = i + 1;
        }
        // A live compaction rewrites the generation to the next monotone
        // ordinals and deletes the originals. The crash we simulate is the
        // moment between those two steps, so the old generation is written
        // back below.
        try store.compact(journal_id, &.{}, .none);
    }

    for (snap_bytes[0..snap_count], 0..) |bytes, i| {
        const file = try env.tmp.dir.createFile(tio, snap_paths[i], .{
            .read = true,
            .truncate = true,
            .permissions = data_file_perm,
        });
        defer file.close(tio);
        try file.writePositionalAll(tio, bytes, 0);
    }

    // Whoever wrote the newer files was killed, maybe before it synced them.
    const store = try Store.open(test_alloc, TestIo.init(1 << 20), try env.dataDir(), .{});
    var syncs: usize = 0;
    for (TestIo.take()) |op| syncs += @intFromBool(op.kind == .sync);
    // Each file, and their names.
    try std.testing.expectEqual(store.journals.get(journal_id).?.segments.items.len + 1, syncs);
    defer store.deinit();
    var seen = std.ArrayListUnmanaged(u64).empty;
    defer seen.deinit(test_alloc);
    try store.scan(journal_id, &seen, struct {
        fn cb(
            list: *std.ArrayListUnmanaged(u64),
            sl: *const slot.Slot,
            en: ?*const entry.Entry,
        ) anyerror!void {
            if (en != null) try list.append(test_alloc, sl.seq);
        }
    }.cb);
    // Each record folded exactly once — not the double-fold that refused
    // the open before the recovery.
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 3, 4, 5 }, seen.items);
    // The stale old generation was deleted: the on-disk file count equals
    // the surviving generation's segment count.
    const jd = store.journals.get(journal_id).?;
    var file_count: usize = 0;
    var it = jd.dir.iterate();
    while (try it.next(tio)) |f| {
        if (f.kind != .file) continue;
        if (std.mem.startsWith(u8, f.name, "seg-")) file_count += 1;
    }
    try std.testing.expectEqual(jd.segments.items.len, file_count);
}

test "open drops a segment file left shorter than its header by a crashed create" {
    // A crash between createFile and the header write leaves a segment
    // file with fewer than segment.header_len bytes. fileStartsChain
    // computed `len - segment.header_len` before looking at the length, so
    // the open trapped on the unsigned underflow instead of recovering —
    // and even without the trap, loading the file refuses the open with
    // Truncated for a file that holds nothing.
    for ([_]usize{ 0, 20 }) |partial| {
        var env = TestEnv.init();
        defer env.deinit();
        const journal_id = "0123456789abcdef".*;

        var next_ordinal: u64 = undefined;
        {
            const data_dir = try env.dataDir();
            const store = try Store.open(test_alloc, tio, data_dir, .{ .seal_threshold = 200 });
            defer store.deinit();
            try store.createJournal(journal_id, @as([32]u8, @splat(0)));
            try appendN(store, journal_id, 5);
            next_ordinal = store.journals.get(journal_id).?.next_ordinal;
        }

        const path = try std.fmt.allocPrint(
            test_alloc,
            "data/{x}/seg-{d:0>8}",
            .{ journal_id, next_ordinal },
        );
        defer test_alloc.free(path);
        {
            const file = try env.tmp.dir.createFile(tio, path, .{
                .read = true,
                .truncate = true,
                .permissions = data_file_perm,
            });
            defer file.close(tio);
            // `partial` bytes of a header that never finished being written.
            var header_buf: [segment.header_len]u8 = undefined;
            segment.encodeHeader(
                .{ .journal_id = journal_id, .group_id = @as([32]u8, @splat(0)) },
                &header_buf,
            );
            if (partial > 0) try file.writePositionalAll(tio, header_buf[0..partial], 0);
        }

        const store = try env.openStore();
        defer store.deinit();
        var count: usize = 0;
        try store.scan(journal_id, &count, struct {
            fn cb(c: *usize, _: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {
                c.* += 1;
            }
        }.cb);
        try std.testing.expectEqual(@as(usize, 5), count);
        // The unusable file is gone, so its ordinal is free again.
        try std.testing.expectError(
            error.FileNotFound,
            env.tmp.dir.openFile(tio, path, .{ .mode = .read_only }),
        );
    }
}

test "a segment header naming another journal refuses the open once" {
    // The mismatch branch closed the segment file by hand while the
    // errdefer that owns it was still live, so the descriptor was closed
    // twice on the way out - an EBADF the Io layer reports as a
    // non-recoverable OS bug (a panic in debug builds), instead of the
    // JournalIdMismatch the caller should see.
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;
    {
        const data_dir = try env.dataDir();
        const store = try Store.open(test_alloc, tio, data_dir, .{ .seal_threshold = 200 });
        defer store.deinit();
        try store.createJournal(journal_id, @as([32]u8, @splat(0)));
        try appendN(store, journal_id, 2);
    }

    // Rewrite the header's journal id (bytes 6..22) to a different one, as
    // a directory renamed by hand or a segment copied from another journal
    // would look.
    const path = try std.fmt.allocPrint(test_alloc, "data/{x}/seg-00000001", .{journal_id});
    defer test_alloc.free(path);
    {
        const file = try env.tmp.dir.openFile(tio, path, .{ .mode = .read_write });
        defer file.close(tio);
        try file.writePositionalAll(tio, "fedcba9876543210", 6);
    }

    try std.testing.expectError(error.JournalIdMismatch, env.openStore());
}

test "a segment without records between two others does not end a generation" {
    const span = struct {
        fn of(from: u8, to: u8, whole: bool) Store.Span {
            return .{
                .after = if (from == 0) slot.genesis_prev else @splat(from),
                .last = .{ .epoch = 1, .seq = to },
                .last_hash = @splat(to),
                .whole = whole,
            };
        }
    }.of;
    const empty = Store.Span{ .whole = true };
    const older = [_]Store.Span{ span(0, 4, true), empty, span(4, 9, true) };
    // A rewrite that was cut off at record 6 is not the one to keep.
    try std.testing.expect(!Store.supersedes(&.{span(0, 6, true)}, &older));
    try std.testing.expect(Store.supersedes(&.{span(0, 9, true)}, &older));
    try std.testing.expect(!Store.supersedes(&.{ empty, span(4, 9, true) }, &older));
}

test "open keeps the older generation when the newer one is still being written" {
    // Bug 2026-08-29-compact-not-crash-atomic: a crash right after the new
    // generation's first file is created leaves an empty segment ahead of
    // the complete old one. It does not start the chain, so the recovery
    // keeps the old generation and the empty file folds as an empty head.
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;

    var next_ordinal: u64 = undefined;
    const group_id = @as([32]u8, @splat(0));
    {
        const data_dir = try env.dataDir();
        const store = try Store.open(test_alloc, tio, data_dir, .{ .seal_threshold = 200 });
        defer store.deinit();
        try store.createJournal(journal_id, @as([32]u8, @splat(0)));
        try appendN(store, journal_id, 5);
        next_ordinal = store.journals.get(journal_id).?.next_ordinal;
    }

    const path = try std.fmt.allocPrint(
        test_alloc,
        "data/{x}/seg-{d:0>8}",
        .{ journal_id, next_ordinal },
    );
    defer test_alloc.free(path);
    const file = try env.tmp.dir.createFile(tio, path, .{
        .read = true,
        .truncate = true,
        .permissions = data_file_perm,
    });
    defer file.close(tio);
    var header_buf: [segment.header_len]u8 = undefined;
    segment.encodeHeader(.{ .journal_id = journal_id, .group_id = group_id }, &header_buf);
    try file.writePositionalAll(tio, &header_buf, 0);

    const store = try env.openStore();
    defer store.deinit();
    var count: usize = 0;
    try store.scan(journal_id, &count, struct {
        fn cb(c: *usize, _: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {
            c.* += 1;
        }
    }.cb);
    try std.testing.expectEqual(@as(usize, 5), count);
}

test "open keeps the complete old generation when a crash left only the new one's first segment" {
    // Bug 2026-08-30-generation-recovery-partial-new: the recovery kept the
    // last file that started the chain, so a crash after the new
    // generation's first segment (which always starts the chain) was
    // written but before the rest made it delete the complete old
    // generation and keep a one-segment chain — every acknowledged slot in
    // the later segments silently gone. A new generation is kept only when
    // it is complete: same segment count as the old, untorn head.
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;

    var old_names: [8][]const u8 = undefined;
    var old_bytes: [8][]u8 = undefined;
    var old_count: usize = 0;
    var first_new_name: ?[]const u8 = null;
    var first_new_bytes: ?[]u8 = null;
    defer for (old_names[0..old_count]) |n| test_alloc.free(n);
    defer for (old_bytes[0..old_count]) |b| test_alloc.free(b);
    defer if (first_new_bytes) |b| test_alloc.free(b);
    defer if (first_new_name) |n| test_alloc.free(n);
    {
        const data_dir = try env.dataDir();
        const store = try Store.open(test_alloc, tio, data_dir, .{ .seal_threshold = 200 });
        defer store.deinit();
        try store.createJournal(journal_id, @as([32]u8, @splat(0)));
        try appendN(store, journal_id, 5);
        const jd = store.journals.get(journal_id).?;
        // Snapshot the old generation (ordinals 1..k).
        for (jd.segments.items, 0..) |seg, i| {
            const len = try seg.file.length(tio);
            const buf = try test_alloc.alloc(u8, @intCast(len));
            const n = try seg.file.readPositionalAll(tio, buf, 0);
            try std.testing.expectEqual(@as(usize, @intCast(len)), n);
            old_bytes[i] = buf;
            old_names[i] = try std.fmt.allocPrint(
                test_alloc,
                "data/{x}/seg-{d:0>8}",
                .{ journal_id, i + 1 },
            );
            old_count = i + 1;
        }
        // The compacted generation: snapshot only its first segment, which
        // is what a crash after the first write leaves behind.
        try store.compact(journal_id, &.{}, .none);
        const new_first = store.journals.get(journal_id).?.segments.items[0];
        const len = try new_first.file.length(tio);
        first_new_bytes = try test_alloc.alloc(u8, @intCast(len));
        const n = try new_first.file.readPositionalAll(tio, first_new_bytes.?, 0);
        try std.testing.expectEqual(@as(usize, @intCast(len)), n);
        first_new_name = try std.fmt.allocPrint(
            test_alloc,
            "data/{x}/seg-{d:0>8}",
            .{ journal_id, old_count + 1 },
        );
    }
    // The crash state: the complete old generation plus the new
    // generation's first segment.
    for (old_bytes[0..old_count], 0..) |bytes, i| {
        const file = try env.tmp.dir.createFile(tio, old_names[i], .{
            .read = true,
            .truncate = true,
            .permissions = data_file_perm,
        });
        defer file.close(tio);
        try file.writePositionalAll(tio, bytes, 0);
    }
    {
        const file = try env.tmp.dir.createFile(tio, first_new_name.?, .{
            .read = true,
            .truncate = true,
            .permissions = data_file_perm,
        });
        defer file.close(tio);
        try file.writePositionalAll(tio, first_new_bytes.?, 0);
    }

    const store = try env.openStore();
    defer store.deinit();
    var seen = std.ArrayListUnmanaged(u64).empty;
    defer seen.deinit(test_alloc);
    try store.scan(journal_id, &seen, struct {
        fn cb(
            list: *std.ArrayListUnmanaged(u64),
            sl: *const slot.Slot,
            en: ?*const entry.Entry,
        ) anyerror!void {
            if (en != null) try list.append(test_alloc, sl.seq);
        }
    }.cb);
    // Every slot of the old generation survives; the partial new segment
    // was deleted.
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 3, 4, 5 }, seen.items);
    const jd = store.journals.get(journal_id).?;
    var file_count: usize = 0;
    var it = jd.dir.iterate();
    while (try it.next(tio)) |f| {
        if (f.kind != .file) continue;
        if (std.mem.startsWith(u8, f.name, "seg-")) file_count += 1;
    }
    try std.testing.expectEqual(jd.segments.items.len, file_count);
}

test "journal dir names are lowercase hex and round-trip" {
    const id = "0123456789abcdef".*;
    const name = try journalDirName(test_alloc, id);
    defer test_alloc.free(name);
    try std.testing.expectEqualStrings("30313233343536373839616263646566", name);
    const back = try hexToJournalId(name);
    try std.testing.expectEqualSlices(u8, &id, &back);
    try std.testing.expectError(error.BadHex, hexToJournalId("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"));
    try std.testing.expectError(error.WrongLength, hexToJournalId("short"));
}

/// Copies of a journal's segment files, to put a directory into any state a
/// crash could leave.
const Files = struct {
    const Kept = struct { ordinal: u64, bytes: []u8 };
    list: std.ArrayListUnmanaged(Kept) = .empty,

    fn of(store: *Store, journal_id: [16]u8) !Files {
        var files = Files{};
        errdefer files.deinit();
        for (store.journals.get(journal_id).?.segments.items) |seg| {
            const bytes = try test_alloc.alloc(u8, @intCast(try seg.file.length(tio)));
            errdefer test_alloc.free(bytes);
            _ = try seg.file.readPositionalAll(tio, bytes, 0);
            try files.list.append(test_alloc, .{ .ordinal = seg.ordinal, .bytes = bytes });
        }
        return files;
    }

    fn deinit(self: *Files) void {
        for (self.list.items) |f| test_alloc.free(f.bytes);
        self.list.deinit(test_alloc);
    }

    /// These tests make the states a crash leaves themselves, so nothing
    /// has to reach the disk. There are thousands of opens.
    fn open(env: *TestEnv) !*Store {
        return Store.open(test_alloc, tio, try env.dataDir(), .{ .fsync = .never });
    }

    fn clear(env: *TestEnv, journal_id: [16]u8) !void {
        var path: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&path, "data/{x}", .{journal_id});
        const dir = try env.tmp.dir.openDir(tio, name, .{ .iterate = true });
        defer dir.close(tio);
        var names: [32][12]u8 = undefined;
        var n: usize = 0;
        var it = dir.iterate();
        while (try it.next(tio)) |f| : (n += 1) names[n] = f.name[0..12].*;
        for (names[0..n]) |*f| try dir.deleteFile(tio, f);
    }

    /// Writes the first `len` bytes of one file.
    fn put(env: *TestEnv, journal_id: [16]u8, file: Kept, len: usize) !void {
        var path: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(
            &path,
            "data/{x}/seg-{d:0>8}",
            .{ journal_id, file.ordinal },
        );
        const out = try env.tmp.dir.createFile(tio, name, .{ .permissions = data_file_perm });
        defer out.close(tio);
        try out.writePositionalAll(tio, file.bytes[0..len], 0);
    }

    /// Opens the directory and expects exactly the records 1..last, twice:
    /// what the first open tidied up must not change the second.
    fn expect(env: *TestEnv, journal_id: [16]u8, last: u64) !void {
        for (0..2) |_| {
            const store = try open(env);
            defer store.deinit();
            var next: u64 = 1;
            try store.scan(journal_id, &next, struct {
                fn cb(seq: *u64, sl: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
                    try std.testing.expectEqual(seq.*, sl.seq);
                    try std.testing.expect(en != null);
                    seq.* += 1;
                }
            }.cb);
            try std.testing.expectEqual(last + 1, next);
        }
    }
};

test "a crash while the old files are deleted never loses the rewritten journal" {
    // The recovery took a new generation for partial when the old one no
    // longer had as many files, kept the leftovers and deleted the only
    // complete copy.
    const id = "0123456789abcdef".*;
    var env = TestEnv.init();
    defer env.deinit();
    var old: Files = undefined;
    var new: Files = undefined;
    var grown: Files = undefined;
    var cut: Files = undefined;
    {
        const dir = try env.dataDir();
        const store = try Store.open(test_alloc, tio, dir, .{
            .seal_threshold = 200,
            .fsync = .never,
        });
        defer store.deinit();
        try store.createJournal(id, @splat(0));
        try appendN(store, id, 5);
        old = try .of(store, id);
        errdefer old.deinit();
        try store.compact(id, &.{}, .none);
        new = try .of(store, id);
        errdefer new.deinit();
        for (6..9) |seq| try store.append(id, &testSlot(seq), &testEntry(seq, "payload"));
        grown = try .of(store, id);
        errdefer grown.deinit();
        try store.truncate(id, .{ .epoch = 1, .seq = 3 });
        cut = try .of(store, id);
    }
    defer for ([_]*Files{ &old, &new, &grown, &cut }) |files| files.deinit();
    const count = old.list.items.len;
    try std.testing.expect(count >= 3);
    // Any of the old files may be left: v0.12.0 deleted them in the order
    // the directory listed them, and a file that cannot be deleted stays.
    for (0..@as(usize, 1) << @intCast(count)) |left| {
        for ([_]struct { *const Files, u64 }{ .{ &new, 5 }, .{ &grown, 8 } }) |case| {
            try Files.clear(&env, id);
            for (old.list.items, 0..) |f, i| {
                if (left >> @intCast(i) & 1 == 1) try Files.put(&env, id, f, f.bytes.len);
            }
            for (case[0].list.items) |f| try Files.put(&env, id, f, f.bytes.len);
            try Files.expect(&env, id, case[1]);
        }
    }
    // A truncation deletes the newest first, so a crash leaves a chain that
    // ends somewhere between the old end and the new one.
    for (0..grown.list.items.len + 1) |left| {
        try Files.clear(&env, id);
        for (grown.list.items[0..left]) |f| try Files.put(&env, id, f, f.bytes.len);
        for (cut.list.items) |f| try Files.put(&env, id, f, f.bytes.len);
        const store = try Files.open(&env);
        defer store.deinit();
        var last: u64 = 0;
        try store.scan(id, &last, struct {
            fn cb(seq: *u64, sl: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {
                try std.testing.expectEqual(seq.* + 1, sl.seq);
                seq.* = sl.seq;
            }
        }.cb);
        try std.testing.expect(last >= 3);
    }
}

test "a crash at any byte of a rewrite keeps every record of the old files" {
    // One segment with several records, then several segments: a new file cut
    // at the end of a record looks whole, but holds less than the old ones.
    const id = "0123456789abcdef".*;
    for ([_]u64{ 1 << 20, 700, 200 }) |threshold| {
        var env = TestEnv.init();
        defer env.deinit();
        var old: Files = undefined;
        var new: Files = undefined;
        {
            const store = try Store.open(
                test_alloc,
                tio,
                try env.dataDir(),
                .{ .seal_threshold = threshold, .fsync = .never },
            );
            defer store.deinit();
            try store.createJournal(id, @splat(0));
            try appendN(store, id, 5);
            old = try .of(store, id);
            errdefer old.deinit();
            try store.compact(id, &.{}, .none);
            new = try .of(store, id);
        }
        defer old.deinit();
        defer new.deinit();
        for (new.list.items, 0..) |torn, whole| {
            for (0..torn.bytes.len + 1) |len| {
                // Every byte of a record would take minutes; its edges matter.
                if (len % 23 != 0 and len + 60 < torn.bytes.len and
                    (len -% segment.header_len) % 300 > 2) continue;
                try Files.clear(&env, id);
                for (old.list.items) |f| try Files.put(&env, id, f, f.bytes.len);
                for (new.list.items[0..whole]) |f| try Files.put(&env, id, f, f.bytes.len);
                try Files.put(&env, id, torn, len);
                try Files.expect(&env, id, 5);
            }
        }
    }
}

test "a rewrite that fails leaves nothing behind that a later open could read twice" {
    const id = "0123456789abcdef".*;
    for ([_]bool{ false, true }) |truncating| {
        var room: usize = 0;
        while (room < 3000) : (room += 61) {
            var env = TestEnv.init();
            defer env.deinit();
            var last: u64 = 8;
            {
                const io = TestIo.init(1 << 30);
                const dir = try env.dataDir();
                const store = try Store.open(test_alloc, io, dir, .{
                    .seal_threshold = 200,
                    .fsync = .never,
                });
                defer store.deinit();
                try store.createJournal(id, @splat(0));
                try appendN(store, id, 5);
                TestIo.room = room;
                const result = if (truncating)
                    store.truncate(id, .{ .epoch = 1, .seq = 3 })
                else
                    store.compact(id, &.{}, .none);
                TestIo.room = 1 << 30;
                const from: u64 = if (result) |_| (if (truncating) 4 else 6) else |err| blk: {
                    try std.testing.expectEqual(error.NoSpaceLeft, err);
                    break :blk 6;
                };
                last = from + 2;
                for (from..from + 3) |seq|
                    try store.append(id, &testSlot(seq), &testEntry(seq, "payload"));
            }
            try Files.expect(&env, id, last);
        }
    }
}

test "an open that is refused deletes nothing" {
    // Damage in the generation that is kept is for a person to look at, with
    // everything that was on the disk still there.
    const id = "0123456789abcdef".*;
    var env = TestEnv.init();
    defer env.deinit();
    var old: Files = undefined;
    var new: Files = undefined;
    {
        const dir = try env.dataDir();
        const store = try Store.open(test_alloc, tio, dir, .{
            .seal_threshold = 200,
            .fsync = .never,
        });
        defer store.deinit();
        try store.createJournal(id, @splat(0));
        try appendN(store, id, 5);
        old = try .of(store, id);
        errdefer old.deinit();
        try store.compact(id, &.{}, .none);
        new = try .of(store, id);
    }
    defer old.deinit();
    defer new.deinit();
    try Files.clear(&env, id);
    for (old.list.items[1..]) |f| try Files.put(&env, id, f, f.bytes.len);
    new.list.items[1].bytes[segment.header_len + 40] ^= 1;
    for (new.list.items) |f| try Files.put(&env, id, f, f.bytes.len);
    try std.testing.expectError(error.Corrupt, Files.open(&env));
    new.list.items[1].bytes[segment.header_len + 40] ^= 1;
    try Files.put(&env, id, new.list.items[1], new.list.items[1].bytes.len);
    try Files.expect(&env, id, 5);
}

test "truncate drops the tail and keeps the prefix readable across a sealed segment" {
    var env = TestEnv.init();
    defer env.deinit();
    const journal_id = "0123456789abcdef".*;
    const group_id = @as([32]u8, @splat(0x77));

    {
        // A tiny seal threshold makes segments seal after every couple of
        // records, so the truncation point lands inside a sealed segment.
        const data_dir = try env.dataDir();
        const store = try Store.open(test_alloc, tio, data_dir, .{ .seal_threshold = 500 });
        defer store.deinit();
        try store.createJournal(journal_id, group_id);
        try appendN(store, journal_id, 5);
        try store.truncate(journal_id, .{ .epoch = 1, .seq = 3 });
    }

    const store = try env.openStore();
    defer store.deinit();
    var seen = std.ArrayListUnmanaged(u64).empty;
    defer seen.deinit(test_alloc);
    try store.scan(journal_id, &seen, struct {
        fn cb(
            list: *std.ArrayListUnmanaged(u64),
            sl: *const slot.Slot,
            en: ?*const entry.Entry,
        ) anyerror!void {
            try std.testing.expect(en != null);
            try list.append(test_alloc, sl.seq);
        }
    }.cb);
    try std.testing.expectEqualSlices(u64, &[_]u64{ 1, 2, 3 }, seen.items);
    try std.testing.expectEqualSlices(u8, &group_id, &(try store.groupIdOf(journal_id)));

    // Appending after the truncation continues the chain from seq 4.
    try store.append(journal_id, &testSlot(4), &testEntry(4, "after"));
    var buf: [512]u8 = undefined;
    const rec = (try store.read(journal_id, .{ .epoch = 1, .seq = 4 }, &buf)).?;
    try std.testing.expectEqualStrings("after", rec.entry.?.payload);
}

test "compact audit reads sealed payloads and stops at a head that has since rolled" {
    var env = TestEnv.init();
    defer env.deinit();
    const id = "0123456789abcdef".*;
    const group: [32]u8 = @splat(0x37);
    const dir = try env.dataDir();
    const store = try Store.open(test_alloc, tio, dir, .{ .seal_threshold = 200 });
    defer store.deinit();
    try store.createJournal(id, group);
    store.streaming = true;
    try store.trackPrefix(id);
    try appendN(store, id, 3);
    const parts = try store.capturePrefix(id);
    defer test_alloc.free(parts);
    try std.testing.expectEqual(1, parts.len);
    try std.testing.expectEqual(3, parts[0].ordinal);
    const archive = Archive{ .group = group, .digest = store.archive };
    try store.append(id, &testSlot(4), &testEntry(4, "later"));

    const Counter = struct {
        count: usize = 0,

        pub fn consume(self: *@This(), bytes: []const u8) !void {
            const rec = try segment.decodeRecord(bytes);
            self.count += 1;
            try std.testing.expectEqual(self.count, rec.slot.seq);
            try std.testing.expectEqualStrings("payload", rec.entry.?.payload);
        }
    };
    var counter = Counter{};
    try archive.audit(test_alloc, tio, store.data_dir, id, parts[0], &counter);
    try std.testing.expectEqual(3, counter.count);

    const path = try std.fmt.allocPrint(test_alloc, "{x}/seg-00000001", .{id});
    defer test_alloc.free(path);
    const file = try store.data_dir.openFile(tio, path, .{ .mode = .read_write });
    defer file.close(tio);
    try file.writePositionalAll(tio, "X", try file.length(tio) - segment.seal_len - 1);
    counter.count = 0;
    try std.testing.expectError(
        error.Corrupt,
        archive.audit(test_alloc, tio, store.data_dir, id, parts[0], &counter),
    );
    try std.testing.expectEqual(0, counter.count);
}

test "the position index answers like a map, in and out of order" {
    var prng = std.Random.DefaultPrng.init(0);
    const rnd = prng.random();
    for (0..200) |round| {
        var index = PositionIndex.init(test_alloc);
        defer index.deinit();
        // The same puts, a segment at a time and then joined.
        var joined = PositionIndex.init(test_alloc);
        defer joined.deinit();
        var part = PositionIndex.init(test_alloc);
        defer part.deinit();
        var model = std.AutoHashMap(slot.Position, IndexEntry).init(test_alloc);
        defer model.deinit();
        var at = IndexEntry{ .segment = 0, .offset = segment.header_len };
        var position = slot.Position{ .epoch = 1, .seq = 1 };
        const steps = rnd.uintLessThan(usize, 60);
        for (0..steps) |_| {
            try index.put(position, at);
            try part.put(position, at);
            try model.put(position, at);
            at.offset += 176 + rnd.uintLessThan(u64, 500);
            switch (rnd.uintLessThan(u8, 12)) {
                0 => {
                    at = .{ .segment = at.segment + 1, .offset = segment.header_len };
                    try joined.absorb(&part);
                    part.deinit();
                    part = .init(test_alloc);
                },
                1 => position = .{ .epoch = position.epoch + 1, .seq = 0 },
                2 => position.seq += rnd.uintLessThan(u64, 3),
                // Too far from the run's start for its four bytes.
                3 => at.offset += std.math.maxInt(u32),
                // Backwards or again: only a damaged file holds these.
                4 => if (round % 2 == 0) {
                    position.epoch -|= rnd.uintLessThan(u64, 2);
                    position.seq = rnd.uintLessThan(u64, position.seq + 1);
                },
                else => {},
            }
            position.seq +%= 1;
        }
        try joined.absorb(&part);
        try std.testing.expectEqualSlices(u32, index.offsets.items, joined.offsets.items);
        try std.testing.expectEqualDeep(index.runs.items, joined.runs.items);
        try std.testing.expectEqual(index.ordered, joined.ordered);
        for (0..14) |epoch| for (0..80) |seq| {
            const p = slot.Position{ .epoch = epoch, .seq = seq };
            try std.testing.expectEqual(model.get(p), index.get(p));
        };
    }
}

/// A segment file of `n` records whose payloads have room for a seal.
fn segmentBytes(env: *TestEnv, id: [16]u8, n: u64) ![]u8 {
    const store = try env.openStore();
    defer store.deinit();
    try store.createJournal(id, @splat(0x77));
    for (1..n + 1) |seq| {
        const sl = testSlot(seq);
        const en = testEntry(seq, &@as([45]u8, @splat(120)));
        try store.append(id, &sl, &en);
    }
    const dir = store.journals.get(id).?.dir;
    return dir.readFileAlloc(tio, "seg-00000001", test_alloc, .unlimited);
}

/// How a segment was loaded before one pass did it all: read whole for the
/// seal, again for the records, and once more when the two disagree. Kept as
/// the reference for what `walkSegment` and `cutTornTail` must decide.
fn loadInPasses(
    self: *Store,
    index: *PositionIndex,
    file: std.Io.File,
) !struct { records_len: u64, sealed: bool } {
    const len = try file.length(self.io);
    const seal = try self.sealStatus(file, len);
    if (seal == .corrupt) return error.Corrupt;
    const records_len = len - segment.header_len -
        if (seal == .valid) @as(u64, segment.seal_len) else 0;
    const records = try self.allocator.alloc(u8, @intCast(records_len));
    defer self.allocator.free(records);
    const n = try file.readPositionalAll(self.io, records, segment.header_len);
    if (n != records.len) return error.Truncated;
    var off: usize = 0;
    while (off < records.len) {
        const rec = segment.decodeRecord(records[off..]) catch break;
        try index.put(rec.slot.position(), .{ .segment = 0, .offset = segment.header_len + off });
        off += rec.next_offset;
    }
    if (off != records.len) {
        for (off..records.len) |at| {
            _ = segment.decodeRecord(records[at..]) catch continue;
            return error.Corrupt;
        }
        try file.setLength(self.io, segment.header_len + off);
    }
    return .{ .records_len = off, .sealed = seal == .valid };
}

test "one pass over a segment decides like several did, wherever it is damaged" {
    const id = "0123456789abcdef".*;
    var env = TestEnv.init();
    defer env.deinit();
    const plain = try segmentBytes(&env, id, 3);
    defer test_alloc.free(plain);
    var seal: [segment.seal_len]u8 = undefined;
    segment.encodeSeal(segment.recordsHash(plain[segment.header_len..]), &seal);
    const sealed = try std.mem.concat(test_alloc, u8, &.{ plain, &seal });
    defer test_alloc.free(sealed);

    const store = try env.openStore();
    defer store.deinit();
    const dir = store.journals.get(id).?.dir;
    const bytes = try test_alloc.alloc(u8, sealed.len + 1);
    defer test_alloc.free(bytes);
    // A segment whose last payload ends like a seal, which it is not.
    const lookalike = try test_alloc.dupe(u8, plain);
    defer test_alloc.free(lookalike);
    {
        const last = store.journals.get(id).?.index.get(.{ .epoch = 1, .seq = 3 }).?.offset;
        const record = lookalike[@intCast(last)..];
        try std.testing.expect(record.len > segment.headerOnlyRecordSize() + seal.len);
        @memcpy(record[record.len - seal.len ..], &seal);
        std.mem.writeInt(u32, record[4..8], std.hash.Crc32.hash(record[8..]), .little);
    }
    const Damage = enum { cut, flip, zero, extend };
    var seen: [4]usize = @splat(0);
    for ([_][]const u8{ plain, sealed, lookalike }) |good| for (0..good.len + 1) |at| {
        for (std.enums.values(Damage)) |damage| {
            @memcpy(bytes[0..good.len], good);
            const len = switch (damage) {
                .cut => at,
                .flip => blk: {
                    if (at == good.len) continue;
                    bytes[at] ^= 0x40;
                    break :blk good.len;
                },
                .zero => blk: {
                    @memset(bytes[at..good.len], 0);
                    break :blk good.len;
                },
                .extend => blk: {
                    if (at != good.len) continue;
                    bytes[at] = 1;
                    break :blk at + 1;
                },
            };
            const file = try dir.createFile(tio, "damaged", .{ .read = true });
            defer file.close(tio);
            try file.writePositionalAll(tio, bytes[0..len], 0);

            var got = PositionIndex.init(test_alloc);
            defer got.deinit();
            // A window's edge falls on every byte of some record.
            store.window = 1 + at % 450;
            var w = store.newWindow();
            defer w.deinit();
            const loaded: anyerror!Store.Walked = if (store.walkSegment(
                &got,
                0,
                file,
                len,
                id,
                &w,
            )) |walked| blk: {
                if (walked.good != walked.end)
                    store.cutTornTail(file, walked, id, null, false) catch |err| break :blk err;
                break :blk walked;
            } else |err| err;
            const left = try file.length(tio);
            // The header is checked before anything else.
            if (len < segment.header_len) {
                try std.testing.expectError(error.Truncated, loaded);
                continue;
            }
            const header = segment.decodeHeader(bytes[0..segment.header_len]) catch |err| {
                try std.testing.expectError(err, loaded);
                continue;
            };
            if (!std.mem.eql(u8, &header.journal_id, &id)) {
                try std.testing.expectError(error.JournalIdMismatch, loaded);
                continue;
            }

            try file.setLength(tio, len);
            try file.writePositionalAll(tio, bytes[0..len], 0);
            var index = PositionIndex.init(test_alloc);
            defer index.deinit();
            const want = loadInPasses(store, &index, file) catch |err| {
                try std.testing.expectError(err, loaded);
                try std.testing.expectEqual(len, left);
                seen[0] += 1;
                continue;
            };
            try std.testing.expectEqual(want.sealed, (try loaded).sealed);
            try std.testing.expectEqual(segment.header_len + want.records_len, (try loaded).good);
            try std.testing.expectEqual(try file.length(tio), left);
            try std.testing.expectEqualSlices(u32, index.offsets.items, got.offsets.items);
            seen[if (left < len) 1 else if (want.sealed) 2 else 3] += 1;
        }
    };
    // Refused, repaired, loaded sealed and loaded as it was.
    for (seen) |n| try std.testing.expect(n > 0);
}

/// The testing io until a set number of writes has gone through; then
/// nothing reaches the disk any more, as after a kill.
const DyingIo = struct {
    var writes_left: usize = 0;
    var vtable: std.Io.VTable = undefined;

    fn init(writes: usize) std.Io {
        writes_left = writes;
        vtable = tio.vtable.*;
        vtable.fileWritePositional = write;
        vtable.fileSync = sync;
        vtable.dirDeleteFile = deleteFile;
        return .{ .userdata = tio.userdata, .vtable = &vtable };
    }

    fn write(
        ctx: ?*anyopaque,
        file: std.Io.File,
        header: []const u8,
        data: []const []const u8,
        splat: usize,
        offset: u64,
    ) std.Io.File.WritePositionalError!usize {
        if (writes_left == 0) return error.InputOutput;
        writes_left -= 1;
        return tio.vtable.fileWritePositional(ctx, file, header, data, splat, offset);
    }

    fn sync(ctx: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
        if (writes_left == 0) return error.InputOutput;
        return tio.vtable.fileSync(ctx, file);
    }

    fn deleteFile(
        ctx: ?*anyopaque,
        dir: std.Io.Dir,
        name: []const u8,
    ) std.Io.Dir.DeleteFileError!void {
        if (writes_left == 0) return error.FileSystem;
        return tio.vtable.dirDeleteFile(ctx, dir, name);
    }
};

test "a kill between any two writes of a rewrite loses no record" {
    const id = "0123456789abcdef".*;
    const Count = struct {
        fn cb(c: *usize, _: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {
            c.* += 1;
        }
    };
    // One segment, and several; small windows make every record its own write.
    for ([_]u64{ seal_threshold_default, 900 }) |threshold| {
        for ([_]enum { compact, truncate }{ .compact, .truncate }) |rewrite| {
            var writes: usize = 0;
            var died = true;
            while (died) : (writes += 1) {
                var env = TestEnv.init();
                defer env.deinit();
                {
                    const store = try Store.open(test_alloc, tio, try env.dataDir(), .{
                        .seal_threshold = threshold,
                    });
                    defer store.deinit();
                    try store.createJournal(id, @splat(0));
                    try appendN(store, id, 8);
                }
                {
                    const store = try Store.open(test_alloc, tio, try env.dataDir(), .{});
                    defer store.deinit();
                    store.window = 400;
                    store.io = DyingIo.init(writes);
                    const result = switch (rewrite) {
                        .compact => store.compact(id, &.{testEntry(2, "").id()}, .header),
                        .truncate => store.truncate(id, .{ .epoch = 1, .seq = 6 }),
                    };
                    died = if (result) false else |_| true;
                    store.io = tio;
                }
                const store = try env.openStore();
                defer store.deinit();
                var n: usize = 0;
                try store.scan(id, &n, Count.cb);
                if (n != 8) {
                    // Only a truncation that got all its writes out may show.
                    try std.testing.expectEqual(.truncate, rewrite);
                    try std.testing.expectEqual(6, n);
                }
            }
            try std.testing.expect(writes > 5);
        }
    }
}

test "sealing hashes in windows and still refuses a file shorter than its records" {
    const id = "0123456789abcdef".*;
    var env = TestEnv.init();
    defer env.deinit();
    const store = try env.openStore();
    defer store.deinit();
    try store.createJournal(id, @splat(0));
    try appendN(store, id, 5);
    const jd = store.journals.get(id).?;
    const file = jd.segments.items[0].file;
    const bytes = try jd.dir.readFileAlloc(tio, "seg-00000001", test_alloc, .unlimited);
    defer test_alloc.free(bytes);
    for ([_]u64{ 1, 7, 64, 1000, bytes.len, segment_window }) |window| {
        store.window = window;
        try std.testing.expectEqual(
            segment.recordsHash(bytes[segment.header_len..]),
            try store.hashRecords(&jd.segments.items[0]),
        );
    }
    try file.setLength(tio, bytes.len - 1);
    try std.testing.expectError(error.Truncated, store.sealHead(jd));
    try std.testing.expectEqual(bytes.len - 1, try file.length(tio));
}

test "segments walked side by side load, refuse and repair as if one by one" {
    const id = "0123456789abcdef".*;
    var env = TestEnv.init();
    defer env.deinit();
    const n = 2 * segments_ahead + 3;
    {
        // The threshold seals after every record.
        const options = OpenOptions{ .seal_threshold = 1, .fsync = .never };
        const store = try Store.open(test_alloc, tio, try env.dataDir(), options);
        defer store.deinit();
        try store.createJournal(id, @splat(0x77));
        try appendN(store, id, n);
    }
    const options = OpenOptions{ .seal_threshold = 1 };
    var buf: [1024]u8 = undefined;
    const last = blk: {
        const store = try Store.open(test_alloc, tio, try env.dataDir(), options);
        defer store.deinit();
        const jd = store.journals.get(id).?;
        try std.testing.expectEqual(n, jd.segments.items.len);
        try std.testing.expectEqual(n, jd.index.count());
        for (jd.segments.items, 1..) |seg, seq| {
            try std.testing.expectEqual(seq, seg.ordinal);
            try std.testing.expectEqual(seq != n, seg.sealed);
            const rec = (try store.read(id, .{ .epoch = 1, .seq = seq }, &buf)).?;
            try std.testing.expectEqual(seq, rec.slot.seq);
        }
        try std.testing.expectEqual(@as([32]u8, @splat(0x77)), try store.groupIdOf(id));
        try std.testing.expectEqual(.data, (try store.firstRecordKind(id)).?);
        break :blk jd.segments.items[n - 1].records_len;
    };
    // A torn head is cut back to its last whole record, here to none.
    {
        const store = try Store.open(test_alloc, tio, try env.dataDir(), options);
        defer store.deinit();
        const file = store.journals.get(id).?.segments.items[n - 1].file;
        try file.setLength(tio, segment.header_len + last - 1);
    }
    {
        const store = try Store.open(test_alloc, tio, try env.dataDir(), options);
        defer store.deinit();
        const jd = store.journals.get(id).?;
        try std.testing.expectEqual(n - 1, jd.index.count());
        try std.testing.expectEqual(0, jd.head_records_len);
        const head = jd.segments.items[n - 1].file;
        try std.testing.expectEqual(segment.header_len, try head.length(tio));
        // The first of two bad segments names the refusal.
        try jd.segments.items[4].file.writePositionalAll(tio, "!", segment.header_len + 100);
        try jd.segments.items[6].file.writePositionalAll(tio, "!", 0);
    }
    try std.testing.expectError(
        error.Corrupt,
        Store.open(test_alloc, tio, try env.dataDir(), options),
    );
}

/// The testing io over a disk that has gone bad in one place.
const BadIo = struct {
    /// Reads of this file fail from `unreadable` on.
    var inode: std.Io.File.INode = undefined;
    var unreadable: u64 = undefined;
    /// The byte written at this offset of any file lands changed.
    var flipped: ?u64 = undefined;
    var vtable: std.Io.VTable = undefined;

    fn init(bad: ?std.Io.File, from: u64, flip: ?u64) !std.Io {
        inode = if (bad) |file| (try file.stat(tio)).inode else 0;
        unreadable = if (bad == null) std.math.maxInt(u64) else from;
        flipped = flip;
        vtable = tio.vtable.*;
        vtable.fileReadPositional = read;
        vtable.fileWritePositional = write;
        return .{ .userdata = tio.userdata, .vtable = &vtable };
    }

    fn read(
        ctx: ?*anyopaque,
        file: std.Io.File,
        data: []const []u8,
        offset: u64,
    ) std.Io.File.ReadPositionalError!usize {
        const stat = file.stat(tio) catch return error.InputOutput;
        if (stat.inode == inode and offset < stat.size and offset + data[0].len > unreadable)
            return error.InputOutput;
        return tio.vtable.fileReadPositional(ctx, file, data, offset);
    }

    fn write(
        ctx: ?*anyopaque,
        file: std.Io.File,
        header: []const u8,
        data: []const []const u8,
        splat: usize,
        offset: u64,
    ) std.Io.File.WritePositionalError!usize {
        const n = try tio.vtable.fileWritePositional(ctx, file, header, data, splat, offset);
        const at = flipped orelse return n;
        if (at < offset or at >= offset + n) return n;
        const byte = [1]u8{data[0][@intCast(at - offset)] ^ 1};
        _ = try tio.vtable.fileWritePositional(ctx, file, &.{}, &.{&byte}, 1, at);
        return n;
    }
};

test "a rewrite reads back what it wrote and refuses what did not land" {
    const id = "0123456789abcdef".*;
    for ([_]u64{ seal_threshold_default, 900 }) |threshold| {
        for ([_]enum { compact, truncate }{ .compact, .truncate }) |rewrite| {
            for ([_]u64{ segment_window, 100 }) |window| {
                var env = TestEnv.init();
                defer env.deinit();
                const options = OpenOptions{ .seal_threshold = threshold };
                const store = try Store.open(test_alloc, tio, try env.dataDir(), options);
                defer store.deinit();
                try store.createJournal(id, @splat(0));
                try appendN(store, id, 8);
                store.window = window;
                store.io = try BadIo.init(null, 0, segment.header_len + 500);
                defer store.io = tio;
                try std.testing.expectError(error.BadCrc, switch (rewrite) {
                    .compact => store.compact(id, &.{testEntry(1, "").id()}, .header),
                    .truncate => store.truncate(id, .{ .epoch = 1, .seq = 6 }),
                });
            }
        }
    }
}

test "an unreadable segment refuses the open before a torn one is cut or damage is judged" {
    const id = "0123456789abcdef".*;
    var env = TestEnv.init();
    defer env.deinit();
    const options = OpenOptions{ .seal_threshold = 900 };
    const store = try Store.open(test_alloc, tio, try env.dataDir(), options);
    defer store.deinit();
    try store.createJournal(id, @splat(0));
    try appendN(store, id, 9);
    const jd = store.journals.get(id).?;
    try std.testing.expectEqual(3, jd.segments.items.len);
    const torn = jd.segments.items[1].file;
    const bad = jd.segments.items[2].file;
    // The middle segment lost its seal and the end of its last record.
    const len = segment.header_len + jd.segments.items[1].records_len - 5;
    try torn.setLength(tio, len);

    const again = try test_alloc.create(Store);
    defer test_alloc.destroy(again);
    for ([_]u64{ 1, segment_window }) |scale| for ([_]bool{ false, true }) |damaged| {
        // Both walks: one segment at a time, and side by side.
        again.* = store.*;
        again.seal_threshold = 900 * scale;
        again.journals = .init(test_alloc);
        again.io = try BadIo.init(bad, segment.header_len + 400, null);
        if (damaged) try jd.segments.items[0].file.writePositionalAll(tio, "!", 200);
        try std.testing.expectError(error.InputOutput, again.loadJournal(again.data_dir, id));
        try std.testing.expectEqual(len, try torn.length(tio));
    };
    // Readable again, the damage in the first is what is found.
    again.io = tio;
    try std.testing.expectError(error.Corrupt, again.loadJournal(again.data_dir, id));
    try std.testing.expectEqual(len, try torn.length(tio));
}

test "a store that is open still reads its first segment to answer about it" {
    const id = "0123456789abcdef".*;
    var env = TestEnv.init();
    defer env.deinit();
    {
        const store = try env.openStore();
        defer store.deinit();
        try store.createJournal(id, @splat(0x77));
        try appendN(store, id, 2);
        try std.testing.expectEqual(.data, (try store.firstRecordKind(id)).?);
    }
    const store = try env.openStore();
    defer store.deinit();
    const file = store.journals.get(id).?.segments.items[0].file;
    try std.testing.expectEqual(@as([32]u8, @splat(0x77)), try store.groupIdOf(id));
    try std.testing.expectEqual(.data, (try store.firstRecordKind(id)).?);
    // One that does not end in the file's first page takes a second read.
    const long = "fedcba9876543210".*;
    try store.createJournal(long, @splat(0x77));
    try std.testing.expectEqual(null, try store.firstRecordKind(long));
    try store.append(long, &testSlot(1), &testEntry(1, &@as([5000]u8, @splat('x'))));
    try std.testing.expectEqual(.data, (try store.firstRecordKind(long)).?);
    try file.writePositionalAll(tio, "!", segment.header_len + 100);
    try std.testing.expectError(error.BadCrc, store.firstRecordKind(id));
    try file.writePositionalAll(tio, "!", 0);
    try std.testing.expectError(error.BadMagic, store.groupIdOf(id));
    try file.setLength(tio, segment.header_len + 100);
    try std.testing.expectError(error.Truncated, store.firstRecordKind(id));
}

test "what is set aside comes back on the next open, or goes once it is back" {
    const id = "0123456789abcdef".*;
    const other = "fedcba9876543210".*;
    const since = "0000111122223333".*;
    var env = TestEnv.init();
    defer env.deinit();
    const options = OpenOptions{ .seal_threshold = 900, .fsync = .every };
    const add = struct {
        fn add(to: *Store, jid: [16]u8, first: u64, last: u64) !void {
            for (first..last + 1) |seq| {
                const en = testEntry(seq, "payload");
                var sl = testSlot(seq);
                sl.entry_hash = entry.entryHash(&en);
                try to.append(jid, &sl, &en);
            }
        }
    }.add;
    const lack = struct {
        fn none(_: void, _: *const slot.Slot, _: *const entry.Entry) anyerror!bool {
            return false;
        }
        fn third(_: void, sl: *const slot.Slot, _: *const entry.Entry) anyerror!bool {
            return sl.seq == 3;
        }
    };
    var before: slot.Slot = undefined;
    {
        const store = try Store.open(test_alloc, tio, try env.dataDir(), options);
        defer store.deinit();
        try store.createJournal(id, @splat(0));
        try store.createJournal(other, @splat(0));
        try add(store, id, 1, 9);
        try add(store, other, 1, 2);
        before = (try store.slotAt(id, .{ .epoch = 1, .seq = 9 })).?;
        try store.setAside(&.{.{ .journal_id = id, .keep = 4 }});
        try std.testing.expectEqual(4, store.recordCount(id));
        try std.testing.expect(!try store.dropAside({}, lack.none));
        // The other chain is longer, and has one more journal.
        try add(store, id, 5, 6);
        try add(store, other, 3, 3);
        try store.createJournal(since, @splat(0));
        try add(store, since, 1, 3);
        try std.testing.expect(!try store.dropAside({}, lack.none));
    }
    {
        // A crash on the way there, or on the way back.
        const store = try Store.open(test_alloc, tio, try env.dataDir(), options);
        defer store.deinit();
        try std.testing.expectEqual(9, store.recordCount(id));
        try std.testing.expectEqual(2, store.recordCount(other));
        try std.testing.expectEqual(0, store.recordCount(since));
        try std.testing.expectEqual(before, (try store.slotAt(id, .{ .epoch = 1, .seq = 9 })).?);
        try store.takeAsideBack(); // nothing to do
        try store.setAside(&.{.{ .journal_id = id, .keep = 0 }});
        try std.testing.expectEqual(0, store.recordCount(id));
        try add(store, id, 1, 11);
        try std.testing.expect(try store.dropAside({}, lack.none));
        // All of it is there, and the crash came before it was dropped.
        try store.setAside(&.{.{ .journal_id = id, .keep = 2 }});
        try add(store, id, 3, 12);
    }
    const store = try Store.open(test_alloc, tio, try env.dataDir(), options);
    defer store.deinit();
    try std.testing.expectEqual(12, store.recordCount(id));
    try std.testing.expectError(error.FileNotFound, store.data_dir.access(tio, "aside", .{}));
    // An entry the caller can explain may stay away, and no other.
    try store.setAside(&.{.{ .journal_id = id, .keep = 2 }});
    for (4..13) |seq| {
        const en = testEntry(seq, "payload");
        var sl = testSlot(seq - 1);
        sl.entry_hash = entry.entryHash(&en);
        try store.append(id, &sl, &en);
    }
    try std.testing.expect(!try store.dropAside({}, lack.none));
    try std.testing.expect(try store.dropAside({}, lack.third));
    try std.testing.expectEqual(11, store.recordCount(id));
}

test "a hole that a power loss left while putting records back does not refuse the open" {
    // They share one sync, and until then the file `aside` has all of them.
    const id = "0123456789abcdef".*;
    for ([_]u64{ 5, 6, 8, 3 }) |lost| {
        var env = TestEnv.init();
        defer env.deinit();
        {
            const store = try env.openStore();
            defer store.deinit();
            try store.createJournal(id, @splat(0));
            for (1..15) |i| {
                if (i == 10) try store.setAside(&.{.{ .journal_id = id, .keep = 4 }});
                const seq = if (i < 10) i else i - 5;
                const en = testEntry(seq, "payload");
                var sl = testSlot(seq);
                sl.entry_hash = entry.entryHash(&en);
                try store.append(id, &sl, &en);
            }
            const jd = store.journals.get(id).?;
            const at = jd.index.get(testSlot(lost).position()).?.offset;
            const zeros: [50]u8 = @splat(0);
            const file = jd.segments.items[jd.segments.items.len - 1].file;
            try file.writePositionalAll(tio, &zeros, at);
        }
        if (lost <= 4) {
            // Nothing but the journal has that one.
            try std.testing.expectError(error.Corrupt, env.openStore());
            continue;
        }
        const store = try env.openStore();
        defer store.deinit();
        try std.testing.expectEqual(9, store.recordCount(id));
        try std.testing.expectError(error.FileNotFound, store.data_dir.access(tio, "aside", .{}));
    }
}

test "the number of an erased entry is known after a reopen" {
    // Under `ttl.retain = none` a follower's newest entry left only its slot,
    // and after a restart its next entry got the same number.
    const id = "0123456789abcdef".*;
    var env = TestEnv.init();
    defer env.deinit();
    {
        const store = try env.openStore();
        defer store.deinit();
        try store.createJournal(id, @splat(0));
        try appendN(store, id, 3);
        try std.testing.expectEqual(0, store.lastSeq(id));
        for ([_]u64{ 3, 2 }) |seq| try store.keepLastSeq(id, seq);
        try store.compact(id, &.{testEntry(3, "").id()}, .none);
    }
    const store = try env.openStore();
    defer store.deinit();
    try std.testing.expectEqual(3, store.lastSeq(id));
    try std.testing.expectEqual(3, store.recordCount(id));
}
