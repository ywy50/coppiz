//! Optional single-member host adapter. Each handle owns its I/O state,
//! directory lock and returned payload. No global signal handlers.
const std = @import("std");
const cp = @import("coppiz");
const journal = cp.journal;
const alloc = std.heap.page_allocator;
const Error = ?[*:0]const u8;
const String = [*:0]const u8;

const Id = extern struct { author: [16]u8, seq: u64 };
const Record = extern struct {
    epoch: u64,
    seq: u64,
    id: Id,
    data: ?[*]const u8,
    len: usize,
};

const Handle = struct {
    io: std.Io.Threaded = .init_single_threaded,
    node: *journal.Node,
    jid: [16]u8,
    bytes: []const u8 = &.{},

    fn open(path: String, name: String) !*Handle {
        const h = try alloc.create(Handle);
        errdefer alloc.destroy(h);
        h.* = .{ .node = undefined, .jid = undefined };
        errdefer h.io.deinit();
        const io = h.io.io();
        const dir = try std.Io.Dir.cwd().openDir(io, std.mem.span(path), .{ .iterate = true });
        h.node = try journal.Node.open(alloc, io, dir, .{});
        errdefer h.node.deinit();
        if (h.node.control.members.items.len != 1) return error.RequiresSingleMember;
        h.jid = h.node.journalIdByName(std.mem.span(name)) orelse return error.UnknownJournal;
        if (h.node.journalSettings(h.jid) == null) return error.UnknownJournal;
        return h;
    }
};

export fn coppiz_init(path: String, name: String) Error {
    var state: std.Io.Threaded = .init_single_threaded;
    defer state.deinit();
    const io = state.io();
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, std.mem.span(path)) catch |err| return @errorName(err);
    const dir = cwd.openDir(io, std.mem.span(path), .{ .iterate = true }) catch |err|
        return @errorName(err);
    journal.init(alloc, io, dir, &.{}, std.mem.span(name), &journal.wallClock) catch |err|
        return @errorName(err);
    return null;
}

export fn coppiz_open(path: String, name: String, out: *?*Handle) Error {
    out.* = null;
    out.* = Handle.open(path, name) catch |err| return @errorName(err);
    return null;
}

export fn coppiz_close(h: *Handle) void {
    alloc.free(h.bytes);
    h.node.deinit();
    h.io.deinit();
    alloc.destroy(h);
}

export fn coppiz_append(h: *Handle, data: ?[*]const u8, len: usize, ttl: u64, out: *Id) Error {
    if (data == null and len != 0) return "InvalidPayload";
    const bytes = if (data) |ptr| ptr[0..len] else "";
    const settings = h.node.journalSettings(h.jid).?;
    const enforce = settings.getEnum(cp.schema.keyIndex("ttl.enforce").?);
    if (ttl != 0 and std.mem.eql(u8, enforce, "off")) return "TtlDisabled";
    const id = h.node.append(h.jid, bytes, ttl) catch |err| return @errorName(err);
    out.* = .{ .author = id.author, .seq = id.author_seq };
    return null;
}

export fn coppiz_set(h: *Handle, key: String, value: String) Error {
    const index = cp.schema.keyIndexRuntime(std.mem.span(key)) orelse return "UnknownKey";
    const parsed = cp.config.parseValue(alloc, index, std.mem.span(value)) catch |err|
        return @errorName(err);
    defer parsed.deinit(alloc);
    h.node.changeSettings(h.jid, &.{.{ .key = index, .value = parsed }}) catch |err|
        return @errorName(err);
    return null;
}

export fn coppiz_mark_stale(h: *Handle, id: *const Id) Error {
    h.node.markStale(h.jid, .{ .author = id.author, .author_seq = id.seq }) catch |err|
        return @errorName(err);
    return null;
}

const Read = struct {
    h: *Handle,
    out: *Record,

    fn visit(ctx: Read, sl: *const journal.slot.Slot, en: ?*const journal.entry.Entry) !void {
        const e = en orelse return;
        ctx.h.bytes = try alloc.dupe(u8, e.payload);
        ctx.out.* = .{
            .epoch = sl.epoch,
            .seq = sl.seq,
            .id = .{ .author = e.author, .seq = e.author_seq },
            .data = ctx.h.bytes.ptr,
            .len = ctx.h.bytes.len,
        };
        return error.Found;
    }
};

export fn coppiz_next(h: *Handle, epoch: u64, seq: u64, flags: u32, out: *Record) Error {
    alloc.free(h.bytes);
    h.bytes = &.{};
    out.* = std.mem.zeroes(Record);
    if (flags > 3) return "InvalidFlags";
    const start = journal.slot.Position{
        .epoch = if (seq == std.math.maxInt(u64)) epoch +| 1 else epoch,
        .seq = if (seq == std.math.maxInt(u64)) 1 else seq + 1,
    };
    if (epoch == std.math.maxInt(u64) and seq == std.math.maxInt(u64)) return null;
    h.node.readWhere(
        h.jid,
        start,
        null,
        .{ .kind = .data },
        flags & 1 != 0,
        flags & 2 != 0,
        Read{ .h = h, .out = out },
        Read.visit,
    ) catch |err| return if (err == error.Found) null else @errorName(err);
    return null;
}

test "a foreign host owns one handle, reads bytes and retires its entry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try std.mem.printSentinel(&buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path}, 0);
    const expect = std.testing.expect;
    try expect(coppiz_init(path, "main") == null);
    var handle: ?*Handle = null;
    try expect(coppiz_open(path, "main", &handle) == null);
    const h = handle.?;
    defer coppiz_close(h);
    var other: ?*Handle = null;
    try expect(coppiz_open(path, "main", &other) != null);
    try expect(other == null);
    var id: Id = undefined;
    const payload = "a\x00b\n";
    try expect(coppiz_append(h, payload, payload.len, 10, &id) != null);
    try expect(coppiz_append(h, payload, payload.len, 0, &id) == null);
    try expect(coppiz_set(h, "stale.enforce", "author") == null);
    try expect(coppiz_mark_stale(h, &id) == null);
    var record: Record = undefined;
    try expect(coppiz_next(h, 0, 0, 0, &record) == null);
    try expect(record.seq == 0);
    try expect(coppiz_next(h, 0, 0, 1, &record) == null);
    try expect(record.seq == 1);
    try std.testing.expectEqualSlices(u8, payload, record.data.?[0..record.len]);
}
