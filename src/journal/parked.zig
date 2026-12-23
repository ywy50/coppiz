//! A verified node kept between two looks at a directory that other
//! processes write to.
//!
//! `coppiz follow` used to open the directory ten times a second and verify
//! the whole journal each time, changed or not. A `Parked` node gives the
//! directory back between looks but keeps everything it has verified:
//!
//! - No file changed: every check would repeat on the same bytes with the
//!   same result, so there is nothing to do.
//! - Only the last segment of a data journal grew: the bytes verified before
//!   must still hash to the same digest, and the new records then pass every
//!   check that an open applies to them.
//! - Anything else, any refusal included: the node is given up. The caller
//!   opens the directory again, and that open recovers or reports.
//!
//! "Changed" means the inode, link count, size, modification time or status
//! change time that the file system reports.

const std = @import("std");
const segment = @import("segment.zig");
const queue = @import("queue.zig");
const journal = @import("journal.zig");

/// Only compared with itself, so the fastest collision-resistant hash in std.
const Digest = std.crypto.hash.Blake3;
const chunk_len = 256 * 1024;

/// What the file system says about one file; all zero when it is missing.
const Mark = struct {
    inode: u64 = 0,
    links: u64 = 0,
    size: u64 = 0,
    modified: i96 = 0,
    changed: i96 = 0,

    fn of(stat: anytype) !Mark {
        const st = stat catch |err| return if (err == error.FileNotFound) .{} else err;
        return .{
            .inode = @intCast(st.inode),
            .links = @intCast(st.nlink),
            .size = st.size,
            .modified = st.mtime.nanoseconds,
            .changed = st.ctime.nanoseconds,
        };
    }
};

/// The segment a data journal appends to, and the digest of its header and
/// of all its verified records.
const Head = struct {
    id: [16]u8,
    mark: Mark,
    digest: Digest,
};

pub const Parked = struct {
    node: *journal.Node,
    path: []const u8,
    /// The clock at the last read. An entry that was expired then can only
    /// come back when the clock goes behind it.
    read_at: i64,
    /// Files that must not change at all, and those that may.
    fixed: std.ArrayListUnmanaged(Mark) = .empty,
    heads: std.ArrayListUnmanaged(Head) = .empty,
    dir: Mark = .{},
    queued: Mark = .{},
    /// The lock file that the caller may keep open over a `release`.
    cli_lock: Mark = .{},

    pub const Wake = enum {
        /// Nothing to read. The directory is released again.
        idle,
        /// The node is current and holds the directory until `release`.
        ready,
        /// The node must be given up.
        gone,
    };

    /// Takes over a node opened from `path`, and releases its directory.
    /// `since` is the wall clock just before that open: a file changed since
    /// then may differ from what was verified. Null leaves the node with the
    /// caller, who must open again anyway.
    pub fn init(node: *journal.Node, path: []const u8, since: i96, read_at: i64) !?Parked {
        var self = Parked{ .node = node, .path = path, .read_at = read_at };
        errdefer self.forget();
        const st = node.store;
        var it = st.journals.iterator();
        while (it.next()) |kv| {
            const segments = kv.value_ptr.*.segments.items;
            const head = segments[segments.len - 1];
            if (head.sealed or !node.journals.contains(kv.key_ptr.*)) continue;
            var digest = Digest.init(.{});
            try digestFile(node, head.file, segment.header_len + head.records_len, &digest);
            const mark = try Mark.of(head.file.stat(node.io));
            try self.heads.append(node.allocator, .{
                .id = kv.key_ptr.*,
                .mark = mark,
                .digest = digest,
            });
        }
        try self.survey(&self.fixed);
        self.dir = try self.dirMark();
        self.queued = try self.nameMark("unslotted.queue");
        self.cli_lock = try self.nameMark("CLI.LOCK");
        var settled = self.dir.changed < since;
        for (self.fixed.items) |mark| settled = settled and mark.changed < since;
        for (self.heads.items) |head| settled = settled and head.mark.changed < since;
        if (!settled) {
            self.forget();
            return null;
        }
        self.release();
        return self;
    }

    fn forget(self: *Parked) void {
        self.fixed.deinit(self.node.allocator);
        self.heads.deinit(self.node.allocator);
    }

    pub fn deinit(self: *Parked) void {
        self.forget();
        self.node.deinit();
        self.* = undefined;
    }

    /// Gives the directory to other processes until the next `wake`.
    pub fn release(self: *Parked) void {
        self.node.store.lock_file.unlock(self.node.io);
    }

    /// Takes the directory back and brings the node up to date.
    pub fn wake(self: *Parked) Wake {
        const io = self.node.io;
        if (!(self.node.store.lock_file.tryLock(io, .exclusive) catch false)) return .gone;
        const changed = self.catchUp() catch return .gone;
        const now = self.node.now(io);
        if (!changed and now >= self.read_at) {
            self.release();
            return .idle;
        }
        self.read_at = now;
        return .ready;
    }

    /// The directory itself changes whenever anything is created in it.
    fn dirMark(self: *Parked) !Mark {
        const cwd = std.Io.Dir.cwd();
        return Mark.of(cwd.statFile(self.node.io, self.path, .{}));
    }

    fn nameMark(self: *Parked, name: []const u8) !Mark {
        return Mark.of(self.node.store.data_dir.statFile(self.node.io, name, .{}));
    }

    /// Marks every file an open reads, except the queue and the heads.
    fn survey(self: *Parked, marks: *std.ArrayListUnmanaged(Mark)) !void {
        const io = self.node.io;
        const gpa = self.node.allocator;
        const st = self.node.store;
        for ([_][]const u8{ "coppiz.toml", "member.key" }) |name|
            try marks.append(gpa, try self.nameMark(name));
        var it = st.journals.iterator();
        while (it.next()) |kv| {
            const jd = kv.value_ptr.*;
            try marks.append(gpa, try Mark.of(jd.dir.stat(io)));
            const all = jd.segments.items;
            const rest = if (self.headOf(kv.key_ptr.*) == null) all else all[0 .. all.len - 1];
            for (rest) |seg| try marks.append(gpa, try Mark.of(seg.file.stat(io)));
        }
    }

    fn headOf(self: *Parked, id: [16]u8) ?*Head {
        for (self.heads.items) |*head| if (std.mem.eql(u8, &head.id, &id)) return head;
        return null;
    }

    /// Whether anything changed, once the node accounts for it. Every error
    /// means that only a new open can tell what the directory holds.
    fn catchUp(self: *Parked) !bool {
        var now = std.ArrayListUnmanaged(Mark).empty;
        defer now.deinit(self.node.allocator);
        try now.ensureTotalCapacity(self.node.allocator, self.fixed.items.len);
        try self.survey(&now);
        for (self.fixed.items, now.items) |old, new|
            if (!std.meta.eql(old, new)) return error.Reopen;

        const dir = try self.dirMark();
        if (!std.meta.eql(dir, self.dir)) {
            // A lock file that was replaced no longer keeps anyone out.
            const cli_lock = try self.nameMark("CLI.LOCK");
            if (dir.inode != self.dir.inode or cli_lock.inode != self.cli_lock.inode)
                return error.Reopen;
            try self.sameJournals();
            self.dir = dir;
        }
        const queued = try self.nameMark("unslotted.queue");
        if (!std.meta.eql(queued, self.queued)) {
            if (queued.inode != self.queued.inode) return error.Reopen;
            try self.emptyQueue();
            self.queued = queued;
        }
        var grew = false;
        for (self.heads.items) |*head| {
            const segments = self.node.store.journals.get(head.id).?.segments.items;
            const file = segments[segments.len - 1].file;
            const mark = try Mark.of(file.stat(self.node.io));
            if (std.meta.eql(mark, head.mark)) continue;
            if (mark.links != head.mark.links) return error.Reopen;
            try self.extend(head, mark.size);
            head.mark = mark;
            grew = true;
        }
        return grew;
    }

    /// An open loads every directory named like a journal.
    fn sameJournals(self: *Parked) !void {
        const st = self.node.store;
        var found: usize = 0;
        var it = st.data_dir.iterate();
        while (try it.next(self.node.io)) |item| {
            if (item.kind != .directory or item.name.len != 32) continue;
            var id: [16]u8 = undefined;
            _ = std.fmt.hexToBytes(&id, item.name) catch continue;
            if (!st.journals.contains(id)) return error.Reopen;
            found += 1;
        }
        if (found != st.journals.count()) return error.Reopen;
    }

    /// Queued entries are for an open to slot. Every append passes through
    /// the queue, so finding it changed but empty is the ordinary case.
    fn emptyQueue(self: *Parked) !void {
        var bytes: [queue.header_len + 1]u8 = undefined;
        const n = try self.node.queue.file.readPositionalAll(self.node.io, &bytes, 0);
        if (n != queue.header_len or !std.mem.eql(u8, bytes[0..4], &queue.magic) or
            std.mem.readInt(u16, bytes[4..6], .little) != queue.version) return error.Reopen;
    }

    /// Folds what was appended to a head, after proving that the bytes in
    /// front of it are the ones this node verified.
    fn extend(self: *Parked, head: *Head, size: u64) !void {
        const node = self.node;
        const jd = node.store.journals.get(head.id).?;
        const seg = &jd.segments.items[jd.segments.items.len - 1];
        const known = segment.header_len + seg.records_len;
        if (size < known) return error.Reopen;
        var digest = Digest.init(.{});
        try digestFile(node, seg.file, known, &digest);
        if (!std.mem.eql(u8, &finish(&digest), &finish(&head.digest))) return error.Reopen;

        const bytes = try node.allocator.alloc(u8, @intCast(size - known));
        defer node.allocator.free(bytes);
        if (try seg.file.readPositionalAll(node.io, bytes, known) != bytes.len)
            return error.Reopen;
        // Maybe a seal, maybe a payload that looks like one.
        if (bytes.len >= segment.seal_len and
            std.mem.startsWith(u8, bytes[bytes.len - segment.seal_len ..], &segment.seal_magic))
            return error.Reopen;
        var off: usize = 0;
        while (off < bytes.len) {
            const rec = try segment.decodeRecord(bytes[off..]);
            try jd.index.put(rec.slot.position(), .{
                .segment = jd.segments.items.len - 1,
                .offset = known + off,
            });
            off += rec.next_offset;
        }
        const fold = &node.journals.get(head.id).?.fold;
        try fold.replayData(&node.control, bytes, .reopen);
        seg.records_len += bytes.len;
        jd.head_records_len = seg.records_len;
        digest.update(bytes);
        head.digest = digest;
    }
};

fn digestFile(node: *journal.Node, file: std.Io.File, len: u64, digest: *Digest) !void {
    const buf = try node.allocator.alloc(u8, @intCast(@min(chunk_len, len)));
    defer node.allocator.free(buf);
    var pos: u64 = 0;
    while (pos < len) {
        const part = buf[0..@intCast(@min(buf.len, len - pos))];
        if (try file.readPositionalAll(node.io, part, pos) != part.len) return error.Truncated;
        digest.update(part);
        pos += part.len;
    }
}

fn finish(digest: *const Digest) [32]u8 {
    var out: [32]u8 = undefined;
    digest.final(&out);
    return out;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const test_alloc = std.testing.allocator;
const tio = std.testing.io;
const schema = @import("../settings/schema.zig");

var test_now: i64 = 1_700_000_000_000;
fn testClock(_: std.Io) i64 {
    return test_now;
}

const TestDir = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn init() !TestDir {
        test_now = 1_700_000_000_000;
        var tmp = std.testing.tmpDir(.{});
        const root = ".zig-cache/tmp/{s}/data";
        const path = try std.fmt.allocPrint(test_alloc, root, .{&tmp.sub_path});
        try tmp.dir.createDir(tio, "data", .default_dir);
        const self = TestDir{ .tmp = tmp, .path = path };
        try journal.init(test_alloc, tio, try self.open(), &.{}, "main", &testClock);
        return self;
    }

    fn deinit(self: *TestDir) void {
        test_alloc.free(self.path);
        self.tmp.cleanup();
    }

    fn open(self: *const TestDir) !std.Io.Dir {
        return self.tmp.dir.openDir(tio, "data", .{ .iterate = true });
    }

    fn node(self: *const TestDir) !*journal.Node {
        return journal.Node.open(test_alloc, tio, try self.open(), .{ .now = &testClock });
    }

    fn append(self: *const TestDir, payloads: []const []const u8) !void {
        const n = try self.node();
        defer n.deinit();
        const jid = n.journalIdByName("main").?;
        for (payloads) |payload| _ = try n.append(jid, payload, 0);
    }

    /// Every file is older than the open, as for a follower that starts
    /// some time after the last write.
    fn park(self: *const TestDir) !Parked {
        while (true) {
            try std.Io.sleep(tio, .fromMilliseconds(1), .awake);
            const since = std.Io.Timestamp.now(tio, .real).nanoseconds;
            const n = try self.node();
            if (try Parked.init(n, self.path, since, test_now)) |parked| return parked;
            n.deinit();
        }
    }

    /// The head segment of "main".
    fn file(self: *const TestDir, parked: *Parked) !std.Io.File {
        const jid = parked.node.journalIdByName("main").?;
        const name = try std.fmt.allocPrint(test_alloc, "data/{x}/seg-00000001", .{jid});
        defer test_alloc.free(name);
        return self.tmp.dir.openFile(tio, name, .{ .mode = .read_write });
    }
};

/// A node brought up to date is the node a new open would build.
fn expectCurrent(dir: *const TestDir, parked: *Parked) !void {
    try std.testing.expectEqual(Parked.Wake.ready, parked.wake());
    parked.release();
    const fresh = try dir.node();
    defer fresh.deinit();
    const kept = parked.node;
    try std.testing.expectEqual(
        try fresh.control.hash(test_alloc),
        try kept.control.hash(test_alloc),
    );
    try std.testing.expectEqual(fresh.journals.count(), kept.journals.count());
    var it = fresh.journals.iterator();
    while (it.next()) |kv| {
        const fold = &kept.journals.get(kv.key_ptr.*).?.fold;
        try std.testing.expectEqual(kv.value_ptr.*.fold.head, fold.head);
        try std.testing.expectEqual(
            try kv.value_ptr.*.fold.hash(test_alloc),
            try fold.hash(test_alloc),
        );
        const a = fresh.store.journals.get(kv.key_ptr.*).?;
        const b = kept.store.journals.get(kv.key_ptr.*).?;
        try std.testing.expectEqual(a.head_records_len, b.head_records_len);
        try std.testing.expectEqual(a.next_ordinal, b.next_ordinal);
        try std.testing.expectEqual(a.index.count(), b.index.count());
        var positions = a.index.iterator();
        while (positions.next()) |at|
            try std.testing.expectEqual(at.value_ptr.*, b.index.get(at.key_ptr.*).?);
    }
}

test "a parked node folds exactly what another process appended" {
    var dir = try TestDir.init();
    defer dir.deinit();
    try dir.append(&.{ "a", "b" });
    var parked = try dir.park();
    defer parked.deinit();
    try std.testing.expectEqual(Parked.Wake.idle, parked.wake());
    try std.testing.expectEqual(Parked.Wake.idle, parked.wake());

    const long = try test_alloc.alloc(u8, 2 * chunk_len + 77);
    defer test_alloc.free(long);
    @memset(long, 'x');
    try dir.append(&.{ "", "c", long });
    try expectCurrent(&dir, &parked);
    try std.testing.expectEqual(Parked.Wake.idle, parked.wake());
    try dir.append(&.{"d"});
    try expectCurrent(&dir, &parked);
    const many: [100][]const u8 = @splat("many");
    try dir.append(&many);
    try expectCurrent(&dir, &parked);

    // Settings and marks of a data journal live in the same segment.
    {
        const n = try dir.node();
        defer n.deinit();
        const jid = n.journalIdByName("main").?;
        const key = schema.keyIndex("stale.enforce").?;
        const value = schema.enumValue(key, "author").?;
        try n.changeSettings(jid, &.{.{ .key = key, .value = .{ .enum_value = value } }});
        try n.markStale(jid, .{ .author = n.member_id, .author_seq = 1 });
    }
    try expectCurrent(&dir, &parked);
    try std.testing.expectEqual(Parked.Wake.idle, parked.wake());
}

test "only a clock that went backwards needs a second look at the same files" {
    var dir = try TestDir.init();
    defer dir.deinit();
    var parked = try dir.park();
    defer parked.deinit();
    test_now += 1;
    try std.testing.expectEqual(Parked.Wake.idle, parked.wake());
    test_now -= 2;
    try std.testing.expectEqual(Parked.Wake.ready, parked.wake());
    parked.release();
    try std.testing.expectEqual(Parked.Wake.idle, parked.wake());
}

test "a parked node gives up on any change but an append" {
    const Change = enum {
        prefix,
        prefix_and_append,
        shorter,
        torn,
        garbage,
        seal,
        journal,
        orphan,
        config,
        key,
        queued,
        locked,
        cli_lock,
        sealed_segment,
    };
    for (std.enums.values(Change)) |change| {
        var dir = try TestDir.init();
        defer dir.deinit();
        try dir.append(&.{ "first", "second" });
        var parked = try dir.park();
        defer parked.deinit();
        const file = try dir.file(&parked);
        defer file.close(tio);
        const end = try file.length(tio);
        const data = try dir.open();
        defer data.close(tio);
        var other: ?*journal.Node = null;
        defer if (other) |n| n.deinit();
        switch (change) {
            // A payload byte of the first record, whose CRC then fails.
            .prefix => try file.writePositionalAll(tio, "F", 54 + 340),
            .prefix_and_append => {
                try dir.append(&.{"third"});
                try file.writePositionalAll(tio, "F", 54 + 340);
            },
            .shorter => try file.setLength(tio, end - 1),
            .torn => {
                try dir.append(&.{"third"});
                try file.setLength(tio, try file.length(tio) - 1);
            },
            .garbage => try file.writePositionalAll(tio, "garbage", end),
            .seal => {
                var trailer: [segment.seal_len]u8 = undefined;
                segment.encodeSeal(@splat(0), &trailer);
                try file.writePositionalAll(tio, &trailer, end);
            },
            .journal => {
                const n = try dir.node();
                defer n.deinit();
                _ = try n.createJournal("other", &.{});
            },
            .orphan => try data.createDir(tio, "0123456789abcdef0123456789abcdef", .default_dir),
            .config => try data.writeFile(tio, .{ .sub_path = "coppiz.toml", .data = "" }),
            .key => {
                const key = try data.openFile(tio, "member.key", .{ .mode = .read_write });
                defer key.close(tio);
                var bytes: [64]u8 = undefined;
                _ = try key.readPositionalAll(tio, &bytes, 0);
                try key.writePositionalAll(tio, &bytes, 0);
            },
            .queued => {
                const pending = try data.openFile(tio, "unslotted.queue", .{ .mode = .read_write });
                defer pending.close(tio);
                try pending.writePositionalAll(tio, "\x00", queue.header_len);
            },
            .locked => other = try dir.node(),
            .cli_lock => try data.writeFile(tio, .{ .sub_path = "CLI.LOCK", .data = "" }),
            .sealed_segment => {
                const n = try dir.node();
                defer n.deinit();
                n.store.seal_threshold = 1;
                _ = try n.append(n.journalIdByName("main").?, "third", 0);
            },
        }
        errdefer std.debug.print("change: {t}\n", .{change});
        try std.testing.expectEqual(Parked.Wake.gone, parked.wake());
    }
}

test "an operator's own files do not wake a parked node" {
    var dir = try TestDir.init();
    defer dir.deinit();
    var parked = try dir.park();
    defer parked.deinit();
    const data = try dir.open();
    defer data.close(tio);
    try data.writeFile(tio, .{ .sub_path = "notes", .data = "x" });
    try data.createDir(tio, "backup", .default_dir);
    try std.testing.expectEqual(Parked.Wake.idle, parked.wake());
}

test "a file changed while a node opened keeps it from parking" {
    var dir = try TestDir.init();
    defer dir.deinit();
    try dir.append(&.{"a"});
    const since = std.Io.Timestamp.now(tio, .real).nanoseconds;
    try std.Io.sleep(tio, .fromMilliseconds(20), .awake);
    const n = try dir.node();
    defer n.deinit();
    const jd = n.store.journals.get(n.journalIdByName("main").?).?;
    try jd.segments.items[0].file.writePositionalAll(tio, "C", 0);
    try std.testing.expect(try Parked.init(n, dir.path, since, test_now) == null);
}
