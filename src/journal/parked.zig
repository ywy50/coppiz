//! What `coppiz follow` keeps between two polls of a directory that other
//! processes write to.
//!
//! A poll opens the directory and verifies everything in it, ten times a
//! second. Almost always it finds the bytes of the poll before, for which every
//! signature, hash and chain check has the result it had. So a poll still
//! reads every byte an open reads, from the same names in the same order, but
//! compares it with a keyed digest of what was verified (`crypto/mac.zig`):
//!
//! - The same bytes: the node that verified them still stands.
//! - More records behind the same bytes in the last segment of a data journal:
//!   they pass every check an open applies and join the node.
//! - Anything else, any error included: the node is given up and the caller
//!   opens the directory, which recovers or refuses as it always has.
//!
//! File sizes and time stamps are never taken as a sign that nothing changed.
//! Between two polls no file is open and no lock is held, as ever.

const std = @import("std");
const segment = @import("segment.zig");
const journal = @import("journal.zig");
const crypto = @import("../crypto/mac.zig");

const Mac = crypto.Mac;
const Dir = std.Io.Dir;
const File = std.Io.File;

/// Stays in the second-level cache between being read and being digested.
const window_len = 256 * 1024;

/// One thing an open looks at: a name, and what the file holds.
const Item = struct {
    name: [40]u8 = @splat(0),
    missing: bool = false,
    len: u64 = 0,
    tag: Mac.Tag = @splat(0),
    /// The data journal whose last segment this is, once a node is kept.
    grows: ?[16]u8 = null,
    /// Open during a poll if it is a segment of the followed journal.
    file: ?File = null,

    fn named(name: []const u8) !Item {
        var item = Item{};
        // Longer than any name an open accepts.
        if (name.len > item.name.len) return error.Changed;
        @memcpy(item.name[0..name.len], name);
        return item;
    }
};

pub const Parked = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    config_path: []const u8,
    /// A digest that has seen nothing yet.
    fresh: Mac,
    window: []align(64) u8,
    /// What the directory held at the last look, in the order it was met.
    seen: std.ArrayListUnmanaged(Item) = .empty,
    node: ?*journal.Node = null,
    /// Held from `wake` to `release`.
    lock: ?File = null,
    journal_id: [16]u8 = undefined,
    /// The last open found the directory taken, by a node that serves it as a
    /// rule. Set by the caller; there is no point in a look before the next.
    taken: bool = false,
    /// The node's clock at the last read. Entries hidden as expired then come
    /// back if the clock goes behind it.
    read_at: i64 = 0,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !Parked {
        return initWith(gpa, io, path, .best());
    }

    fn initWith(
        gpa: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        digest: crypto.Path,
    ) !Parked {
        var key: [32]u8 = undefined;
        io.random(&key);
        const config_path = try std.fmt.allocPrint(gpa, "{s}/coppiz.toml", .{path});
        errdefer gpa.free(config_path);
        return .{
            .gpa = gpa,
            .io = io,
            .path = path,
            .config_path = config_path,
            .fresh = .init(digest, &key),
            .window = try gpa.alignedAlloc(u8, .@"64", window_len),
        };
    }

    pub fn deinit(self: *Parked) void {
        self.forget();
        self.seen.deinit(self.gpa);
        self.gpa.free(self.window);
        self.gpa.free(self.config_path);
        self.* = undefined;
    }

    /// Gives up the node, and the directory if a poll holds it.
    pub fn forget(self: *Parked) void {
        self.letGo();
        if (self.node) |node| node.deinit();
        self.node = null;
        self.seen.clearRetainingCapacity();
    }

    /// Closes what a poll has open, the lock last.
    fn letGo(self: *Parked) void {
        for (self.seen.items) |*item| {
            if (item.file) |file| file.close(self.io);
            item.file = null;
        }
        if (self.lock) |lock| {
            lock.unlock(self.io);
            lock.close(self.io);
        }
        self.lock = null;
    }

    /// Notes what the directory holds, right before it is opened. What an
    /// open verified is only known by what was there before and after it.
    pub fn note(self: *Parked) void {
        self.forget();
        if (self.taken) return;
        _ = self.look(.note) catch self.seen.clearRetainingCapacity();
    }

    /// Takes over the node of that open and releases the directory, if it
    /// still holds what it held at `note`. Otherwise the caller keeps the node.
    pub fn keep(self: *Parked, node: *journal.Node, journal_id: [16]u8) bool {
        self.taken = false;
        self.read_at = node.now(self.io);
        self.node = node;
        self.journal_id = journal_id;
        if (self.settle()) {
            node.queue.file.close(self.io);
            node.queue.detached = true;
            node.store.detach();
            return true;
        } else |_| {
            self.node = null;
            self.seen.clearRetainingCapacity();
            return false;
        }
    }

    fn settle(self: *Parked) !void {
        const node = self.node.?;
        if (self.seen.items.len == 0) return error.Changed;
        if (try self.look(.compare)) return error.Changed;
        var it = node.journals.keyIterator();
        while (it.next()) |id| {
            const segments = node.store.journals.get(id.*).?.segments.items;
            const last = segments[segments.len - 1];
            if (last.sealed) continue;
            const item = self.find(id.*, last.ordinal) orelse return error.Changed;
            if (item.len != segment.header_len + last.records_len) return error.Changed;
            item.grows = id.*;
        }
    }

    /// The segment files of a journal follow the entry of its directory.
    fn find(self: *Parked, id: [16]u8, ordinal: u64) ?*Item {
        const dir_name = std.fmt.bytesToHex(id, .lower);
        var inside = false;
        for (self.seen.items) |*item| {
            const name = std.mem.sliceTo(&item.name, 0);
            if (!std.mem.startsWith(u8, name, "seg-")) {
                inside = std.mem.eql(u8, name, &dir_name);
            } else if (inside) {
                const n = std.fmt.parseUnsigned(u64, name["seg-".len..], 10) catch continue;
                if (n == ordinal) return item;
            }
        }
        return null;
    }

    pub const Wake = enum {
        /// Nothing to read. The directory is released again.
        idle,
        /// The node is current and holds the directory until `release`.
        ready,
        /// There is no node any more.
        gone,
    };

    /// Takes the directory back and brings the node up to date.
    pub fn wake(self: *Parked) Wake {
        const node = self.node orelse return .gone;
        const fresh = self.look(.follow) catch {
            self.forget();
            return .gone;
        };
        if (fresh or node.now(self.io) < self.read_at) {
            // The files whose content was just compared.
            for (node.store.journals.get(self.journal_id).?.segments.items) |*seg|
                seg.file = self.find(self.journal_id, seg.ordinal).?.file.?;
            return .ready;
        }
        self.letGo();
        return .idle;
    }

    /// Gives the directory to others until the next `wake`, after a read.
    pub fn release(self: *Parked) void {
        self.read_at = self.node.?.now(self.io);
        self.letGo();
    }

    const Mode = enum { note, compare, follow };

    /// Goes through the directory as an open does. Returns whether the
    /// followed journal has new records, which `follow` alone allows.
    fn look(self: *Parked, mode: Mode) !bool {
        const io = self.io;
        var at: usize = 0;
        if (mode == .note) self.seen.clearRetainingCapacity();

        const config = try self.next(mode, &at, .{});
        if (Dir.cwd().openFile(io, self.config_path, .{})) |file| {
            defer file.close(io);
            if (config.missing) return error.Changed;
            _ = try self.content(mode, config, file);
        } else |err| {
            if (err != error.FileNotFound) return err;
            if (mode == .note) config.missing = true;
            if (!config.missing) return error.Changed;
        }

        const dir = try Dir.cwd().openDir(io, self.path, .{ .iterate = true });
        defer dir.close(io);
        // Before and after an open the lock is not this function's business.
        if (mode == .follow) {
            self.lock = try dir.createFile(io, "LOCK", .{ .read = true, .truncate = false });
            if (!try self.lock.?.tryLock(io, .exclusive)) return error.Changed;
        }
        var fresh = false;
        var it = dir.iterate();
        while (try it.next(io)) |found| {
            if (!isJournal(found)) continue;
            _ = try self.next(mode, &at, try .named(found.name));
            if (try self.journalDir(mode, &at, dir, found.name)) fresh = true;
        }
        const waiting = try dir.openFile(io, "unslotted.queue", .{ .mode = .read_write });
        defer waiting.close(io);
        const waiting_item = try self.next(mode, &at, try .named("unslotted.queue"));
        _ = try self.content(mode, waiting_item, waiting);
        const key = try dir.openFile(io, "member.key", .{ .mode = .read_only });
        defer key.close(io);
        _ = try self.content(mode, try self.next(mode, &at, try .named("member.key")), key);
        if (at != self.seen.items.len) return error.Changed;
        if (mode == .follow) {
            // An open that could slot all of it leaves the queue empty by cutting
            // it, needed or not. What it could not slot stays.
            const pending = self.node.?.queue;
            pending.file = waiting;
            if (pending.queued_bytes == 0) try pending.clear();
        }
        return fresh;
    }

    /// The test an open applies: 32 lowercase hexadecimal digits.
    fn isJournal(found: Dir.Entry) bool {
        if (found.kind != .directory or found.name.len != 32) return false;
        for (found.name) |c| switch (c) {
            '0'...'9', 'a'...'f' => {},
            else => return false,
        };
        return true;
    }

    fn journalDir(self: *Parked, mode: Mode, at: *usize, parent: Dir, name: []const u8) !bool {
        const io = self.io;
        const dir = try parent.openDir(io, name, .{ .iterate = true });
        defer dir.close(io);
        const followed = mode == .follow and
            std.mem.eql(u8, name, &std.fmt.bytesToHex(self.journal_id, .lower));
        var fresh = false;
        var it = dir.iterate();
        while (try it.next(io)) |found| {
            if (found.kind != .file or !std.mem.startsWith(u8, found.name, "seg-")) continue;
            const item = try self.next(mode, at, try .named(found.name));
            const file = try dir.openFile(io, found.name, .{ .mode = .read_write });
            defer if (!followed) file.close(io);
            if (followed) item.file = file;
            if (try self.content(mode, item, file)) fresh = true;
        }
        return fresh;
    }

    /// The item to compare with, which has to be the one met last time.
    fn next(self: *Parked, mode: Mode, at: *usize, item: Item) !*Item {
        defer at.* += 1;
        if (mode == .note) {
            try self.seen.append(self.gpa, item);
        } else {
            if (at.* == self.seen.items.len) return error.Changed;
            const was = &self.seen.items[at.*];
            if (!std.mem.eql(u8, &was.name, &item.name)) return error.Changed;
        }
        return &self.seen.items[at.*];
    }

    /// Reads a file to its end, once. Returns whether it gave the followed
    /// journal new records.
    fn content(self: *Parked, mode: Mode, item: *Item, file: File) !bool {
        var mac = self.fresh;
        var pos: u64 = 0;
        while (true) {
            // One byte more than there should be, so that a file that ends
            // where it did takes one call to say so.
            const left = if (mode == .note) std.math.maxInt(u64) else item.len - pos;
            const part = self.window[0..@intCast(@min(self.window.len, left +| 1))];
            const n = try file.readPositional(self.io, &.{part}, pos);
            mac.update(part[0..@intCast(@min(n, left))]);
            pos += @min(n, left);
            if (n > left) {
                if (mode != .follow or !std.mem.eql(u8, &mac.tag(), &item.tag))
                    return error.Changed;
                return self.extend(item, file, &mac);
            }
            if (n < part.len) break;
        }
        const tag = mac.tag();
        if (mode == .note) {
            item.len = pos;
            item.tag = tag;
        }
        if (pos != item.len or !std.mem.eql(u8, &tag, &item.tag)) return error.Changed;
        return false;
    }

    /// Folds what was appended behind the bytes that `mac` has covered.
    fn extend(self: *Parked, item: *Item, file: File, mac: *Mac) !bool {
        const id = item.grows orelse return error.Changed;
        const node = self.node.?;
        const len = try file.length(self.io) - item.len;
        const bytes = try self.gpa.alloc(u8, @intCast(len));
        defer self.gpa.free(bytes);
        if (try file.readPositionalAll(self.io, bytes, item.len) != len) return error.Changed;
        // Maybe a seal, maybe a payload that looks like one.
        if (len >= segment.seal_len and
            std.mem.startsWith(u8, bytes[bytes.len - segment.seal_len ..], &segment.seal_magic))
            return error.Changed;
        try node.store.acceptTail(id, bytes);
        try node.journals.get(id).?.fold.replayData(&node.control, bytes, .reopen);
        mac.update(bytes);
        item.len += len;
        item.tag = mac.tag();
        return std.mem.eql(u8, &id, &self.journal_id);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const test_alloc = std.testing.allocator;
const tio = std.testing.io;
const schema = @import("../settings/schema.zig");
const entry = @import("entry.zig");
const slot = @import("slot.zig");

var test_now: i64 = 1_700_000_000_000;
fn testClock(_: std.Io) i64 {
    return test_now;
}

/// A data directory that a follower and other processes take turns on.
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
        // The first open creates the queue, so no node is kept from that one.
        (try self.node()).deinit();
        return self;
    }

    fn deinit(self: *TestDir) void {
        test_alloc.free(self.path);
        self.tmp.cleanup();
    }

    fn open(self: *const TestDir) !Dir {
        return self.tmp.dir.openDir(tio, "data", .{ .iterate = true });
    }

    fn node(self: *const TestDir) !*journal.Node {
        return journal.Node.open(test_alloc, tio, try self.open(), .{ .now = &testClock });
    }

    fn append(self: *const TestDir, name: []const u8, payloads: []const []const u8) !void {
        const n = try self.node();
        defer n.deinit();
        for (payloads) |payload| _ = try n.append(n.journalIdByName(name).?, payload, 0);
    }

    fn park(self: *const TestDir, digest: crypto.Path) !Parked {
        var parked = try Parked.initWith(test_alloc, tio, self.path, digest);
        errdefer parked.deinit();
        parked.note();
        const n = try self.node();
        if (parked.keep(n, n.journalIdByName("main").?)) return parked;
        n.deinit();
        return error.NotKept;
    }

    /// Every file below the directory, as a path. The caller frees them.
    fn files(self: *const TestDir) !std.ArrayListUnmanaged([]u8) {
        var list = std.ArrayListUnmanaged([]u8).empty;
        const dir = try self.open();
        defer dir.close(tio);
        var walker = try dir.walk(test_alloc);
        defer walker.deinit();
        while (try walker.next(tio)) |found| {
            if (found.kind == .file)
                try list.append(test_alloc, try test_alloc.dupe(u8, found.path));
        }
        return list;
    }
};

fn freeAll(list: *std.ArrayListUnmanaged([]u8)) void {
    for (list.items) |path| test_alloc.free(path);
    list.deinit(test_alloc);
}

/// Digests of what reads from the start, the middle and the last record show.
fn shown(node: *journal.Node, id: [16]u8) ![3]Mac.Tag {
    var tags: [3]Mac.Tag = undefined;
    const end = node.head(id).?;
    for (&tags, [_]u64{ 1, end.seq / 2, end.seq }) |*tag, seq| {
        var mac = Mac.init(.portable, &@splat(0));
        try node.streamRange(id, .{ .epoch = end.epoch, .seq = seq }, true, true, &mac, struct {
            fn cb(m: *Mac, sl: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
                m.update(std.mem.asBytes(&sl.seq));
                m.update(en.?.payload);
            }
        }.cb);
        tag.* = mac.tag();
    }
    return tags;
}

/// A node brought up to date is the node that an open would build.
fn expectCurrent(dir: *const TestDir, parked: *Parked, want: Parked.Wake) !void {
    try std.testing.expectEqual(want, parked.wake());
    const id = parked.journal_id;
    const tags = if (want == .ready) try shown(parked.node.?, id) else null;
    if (want == .ready) parked.release();
    const fresh = try dir.node();
    defer fresh.deinit();
    if (tags) |got| try std.testing.expectEqual(try shown(fresh, id), got);
    const kept = parked.node.?;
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
        try std.testing.expectEqual(
            fresh.store.recordCount(kv.key_ptr.*),
            kept.store.recordCount(kv.key_ptr.*),
        );
    }
}

test "a kept node folds exactly what other processes append" {
    for (std.enums.values(crypto.Path)) |digest| {
        if (!digest.supported()) continue;
        var dir = try TestDir.init();
        defer dir.deinit();
        {
            const n = try dir.node();
            defer n.deinit();
            _ = try n.createJournal("other", &.{});
        }
        try dir.append("main", &.{ "a", "b" });
        var parked = try dir.park(digest);
        defer parked.deinit();
        try expectCurrent(&dir, &parked, .idle);

        // Shorter and longer than the window, and ending right at its edge.
        const long = try test_alloc.alloc(u8, 2 * window_len + 77);
        defer test_alloc.free(long);
        @memset(long, 'x');
        const head = blk: {
            const id = parked.journal_id;
            break :blk parked.node.?.store.journals.get(id).?.head_records_len;
        };
        const edge = window_len - segment.header_len - head - segment.headerOnlyRecordSize();
        try dir.append("main", &.{long[0..edge]});
        try expectCurrent(&dir, &parked, .ready);
        try dir.append("main", &.{ "", "c", long });
        try expectCurrent(&dir, &parked, .ready);
        try expectCurrent(&dir, &parked, .idle);
        const many: [70][]const u8 = @splat("many");
        try dir.append("main", &many);
        try expectCurrent(&dir, &parked, .ready);

        // A journal nobody follows is kept up to date all the same.
        try dir.append("other", &.{"elsewhere"});
        try expectCurrent(&dir, &parked, .idle);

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
        try expectCurrent(&dir, &parked, .ready);
        // An idle poll allocates nothing.
        parked.gpa = std.testing.failing_allocator;
        defer parked.gpa = test_alloc;
        try std.testing.expectEqual(Parked.Wake.idle, parked.wake());
    }
}

test "one changed byte in any file an open reads ends the kept node at the next poll" {
    // The safeguard of `follow`: a poll knows files by their content alone. It
    // never asks for a size or a time that could say "unchanged", so putting
    // them back, as every edit here does by its nature or could do, is no help.
    var dir = try TestDir.init();
    defer dir.deinit();
    const data = try dir.open();
    defer data.close(tio);
    try data.writeFile(tio, .{ .sub_path = "coppiz.toml", .data = "# nothing set\n" });
    {
        const n = try dir.node();
        defer n.deinit();
        const other = try n.createJournal("other", &.{});
        n.store.seal_threshold = 700;
        const payload: [200]u8 = @splat('p');
        for (0..4) |_| {
            _ = try n.append(n.journalIdByName("main").?, &payload, 0);
            _ = try n.append(other, "payload", 0);
        }
    }
    var paths = try dir.files();
    defer freeAll(&paths);
    for (std.enums.values(crypto.Path)) |digest| {
        if (!digest.supported()) continue;
        var read: usize = 0;
        var sealed: usize = 0;
        for (paths.items) |path| {
            const file = try data.openFile(tio, path, .{ .mode = .read_write });
            defer file.close(tio);
            const len = try file.length(tio);
            if (len == 0) continue; // the two lock files
            read += 1;
            // The first, a middle and the last byte. For a sealed segment
            // the last one belongs to the seal; also take one before it.
            var magic: [4]u8 = undefined;
            const seal = len -| segment.seal_len;
            _ = try file.readPositionalAll(tio, &magic, seal);
            const has_seal = std.mem.eql(u8, &magic, &segment.seal_magic);
            if (has_seal) sealed += 1;
            for ([_]u64{ 0, len / 2, len - 1, if (has_seal) seal - 1 else 0 }) |at| {
                var parked = try dir.park(digest);
                defer parked.deinit();
                try std.testing.expectEqual(Parked.Wake.idle, parked.wake());
                var byte: [1]u8 = undefined;
                try std.testing.expectEqual(1, try file.readPositionalAll(tio, &byte, at));
                byte[0] ^= 1;
                try file.writePositionalAll(tio, &byte, at);
                errdefer std.debug.print("{t}: {s} byte {d}\n", .{ digest, path, at });
                // What the caller does next is an open, so it gets base's
                // answer to the damage by construction.
                try std.testing.expectEqual(Parked.Wake.gone, parked.wake());
                try std.testing.expectEqual(null, parked.node);
                try std.testing.expectEqual(null, parked.lock);
                byte[0] ^= 1;
                try file.writePositionalAll(tio, &byte, at);
            }
        }
        // Configuration, key, queue and control journal, and of the data
        // journals at least a sealed segment and one more in one of them.
        try std.testing.expect(read >= 7 and sealed >= 1);
    }
}

test "a kept node gives up on any other change" {
    const Change = enum {
        shorter,
        longer,
        damaged_and_longer,
        torn,
        seal,
        journal,
        orphan,
        config,
        no_key,
        queued,
        locked,
        no_queue,
        no_segment,
        sealed_segment,
        gone,
    };
    for (std.enums.values(Change)) |change| {
        var dir = try TestDir.init();
        defer dir.deinit();
        try dir.append("main", &.{ "first", "second" });
        var parked = try dir.park(.best());
        defer parked.deinit();
        const data = try dir.open();
        defer data.close(tio);
        var name_buf: [64]u8 = undefined;
        const sub = try std.fmt.bufPrint(&name_buf, "{x}", .{parked.journal_id});
        const main_dir = try data.openDir(tio, sub, .{});
        defer main_dir.close(tio);
        const file = try main_dir.openFile(tio, "seg-00000001", .{ .mode = .read_write });
        defer file.close(tio);
        const end = try file.length(tio);
        var other: ?*journal.Node = null;
        defer if (other) |n| n.deinit();
        switch (change) {
            .shorter => try file.setLength(tio, end - 1),
            .longer => try file.writePositionalAll(tio, "\x00", end),
            .damaged_and_longer => {
                try dir.append("main", &.{"third"});
                var byte: [1]u8 = undefined;
                try std.testing.expectEqual(1, try file.readPositionalAll(tio, &byte, end - 1));
                byte[0] ^= 1;
                try file.writePositionalAll(tio, &byte, end - 1);
            },
            .torn => {
                try dir.append("main", &.{"third"});
                try file.setLength(tio, try file.length(tio) - 1);
            },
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
            .no_key => try data.deleteFile(tio, "member.key"),
            .queued => try data.writeFile(tio, .{
                .sub_path = "unslotted.queue",
                .data = "CPPQ\x01\x00\x00",
                .flags = .{ .truncate = false },
            }),
            .locked => other = try dir.node(),
            .no_queue => try data.deleteFile(tio, "unslotted.queue"),
            .no_segment => try main_dir.deleteFile(tio, "seg-00000001"),
            .sealed_segment => {
                const n = try dir.node();
                defer n.deinit();
                n.store.seal_threshold = 1;
                _ = try n.append(parked.journal_id, "third", 0);
            },
            .gone => try Dir.rename(dir.tmp.dir, "data", dir.tmp.dir, "moved", tio),
        }
        errdefer std.debug.print("change: {t}\n", .{change});
        try std.testing.expectEqual(Parked.Wake.gone, parked.wake());
    }
}

test "a directory that was swapped for its own copy is read and written in place of the old one" {
    var dir = try TestDir.init();
    defer dir.deinit();
    try dir.append("main", &.{ "first", "second" });
    var parked = try dir.park(.best());
    defer parked.deinit();
    const top = dir.tmp.dir;
    try Dir.rename(top, "data", top, "old", tio);
    const old = try top.openDir(tio, "old", .{ .iterate = true });
    defer old.close(tio);
    var walker = try old.walk(test_alloc);
    defer walker.deinit();
    try top.createDir(tio, "data", .default_dir);
    const new = try dir.open();
    defer new.close(tio);
    while (try walker.next(tio)) |found| switch (found.kind) {
        .directory => try new.createDir(tio, found.path, .default_dir),
        else => try Dir.copyFile(old, found.path, new, found.path, tio, .{}),
    };
    try std.testing.expectEqual(Parked.Wake.idle, parked.wake());
    try dir.append("main", &.{"only in the copy"});
    try std.testing.expectEqual(Parked.Wake.ready, parked.wake());
    var seen: usize = 0;
    const from = slot.Position{ .epoch = 1, .seq = 3 };
    try parked.node.?.streamRange(parked.journal_id, from, false, false, &seen, struct {
        fn cb(n: *usize, _: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
            try std.testing.expectEqualStrings("only in the copy", en.?.payload);
            n.* += 1;
        }
    }.cb);
    try std.testing.expectEqual(1, seen);
    parked.release();
}

test "a clock that went backwards calls for another read, as an open would do" {
    var dir = try TestDir.init();
    defer dir.deinit();
    var parked = try dir.park(.best());
    defer parked.deinit();
    test_now += 1;
    try std.testing.expectEqual(Parked.Wake.idle, parked.wake());
    test_now -= 2;
    try std.testing.expectEqual(Parked.Wake.ready, parked.wake());
    parked.release();
    try std.testing.expectEqual(Parked.Wake.idle, parked.wake());
}

test "files an open does not read do not concern a kept node" {
    var dir = try TestDir.init();
    defer dir.deinit();
    var parked = try dir.park(.best());
    defer parked.deinit();
    const data = try dir.open();
    defer data.close(tio);
    try data.writeFile(tio, .{ .sub_path = "notes", .data = "x" });
    try data.createDir(tio, "backup", .default_dir);
    try std.testing.expectEqual(Parked.Wake.idle, parked.wake());
}

test "a node is only kept if nothing changed around its open" {
    var dir = try TestDir.init();
    defer dir.deinit();
    var parked = try Parked.init(test_alloc, tio, dir.path);
    defer parked.deinit();
    parked.note();
    try dir.append("main", &.{"in between"});
    const n = try dir.node();
    defer n.deinit();
    const jid = n.journalIdByName("main").?;
    try std.testing.expect(!parked.keep(n, jid));
    // Nor without a look before the open.
    try std.testing.expect(!parked.keep(n, jid));
    try std.testing.expectEqual(Parked.Wake.gone, parked.wake());
}
