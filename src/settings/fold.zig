//! The settings entry payload and how a fold applies it (PRD 0004 phases 1
//! and 3).
//!
//! A `settings` entry's payload names a scope, a journal id (journal scope
//! only), and an ordered list of `(key, value)` changes. Every member
//! decodes and applies it with the same pure rule, so settings cannot be
//! disagreed on: keys must exist and parse, must be live-changeable in the
//! state before the entry, and the resulting state must be valid as a
//! whole. Application is copy -> validate -> commit, so a refused entry
//! leaves the state untouched.
//!
//! Payload layout (all little-endian):
//!
//!   scope u8 | journal_id 16 | count u16 | (key u16, value_len u16, value)*

const std = @import("std");
const schema = @import("schema.zig");
const validate = @import("validate.zig");

/// A decoded settings entry payload. Owns its changes.
pub const SettingsPayload = struct {
    scope: schema.Scope,
    journal_id: [16]u8,
    /// Owned after decode (the changes are freed by deinit); callers may
    /// borrow when encoding.
    changes: []const validate.Change,

    pub fn deinit(self: SettingsPayload, allocator: std.mem.Allocator) void {
        for (self.changes) |change| change.deinit(allocator);
        allocator.free(self.changes);
    }
};

/// Encoded size of a change list: the count plus each (key, value_len,
/// value) tuple.
pub fn changesLen(changes: []const validate.Change) usize {
    var n: usize = 2;
    for (changes) |change| n += 2 + 2 + schema.valueLen(change.value);
    return n;
}

/// Encodes a change list (count + tuples) into `buf`, which must hold
/// `changesLen`. Refuses a change list the wire format cannot carry: the
/// count and every value length are u16 fields, so a larger list cannot be
/// encoded without corrupting the length prefix (bug
/// 2026-08-28-settings-codec-u16-overflow).
pub fn encodeChanges(changes: []const validate.Change, buf: []u8) SettingsTooLargeError!void {
    if (changes.len > std.math.maxInt(u16)) return error.SettingsTooLarge;
    std.mem.writeInt(u16, buf[0..2], @intCast(changes.len), .little);
    var off: usize = 2;
    var len_buf: [2]u8 = undefined;
    for (changes) |change| {
        std.mem.writeInt(u16, &len_buf, change.key, .little);
        @memcpy(buf[off .. off + 2], &len_buf);
        const vlen = schema.valueLen(change.value);
        if (vlen > std.math.maxInt(u16)) return error.SettingsTooLarge;
        std.mem.writeInt(u16, &len_buf, @intCast(vlen), .little);
        @memcpy(buf[off + 2 .. off + 4], &len_buf);
        try schema.encodeValue(change.value, buf[off + 4 .. off + 4 + vlen]);
        off += 4 + vlen;
    }
}

/// Decodes a change list, validating each key index and value. Owns the
/// values. The same encoding carries the `settings` entry's changes, a
/// genesis's initial settings, and a create_journal's journal settings;
/// `scope_filter` enforces that every key belongs to the declared scope
/// (the settings entry's scope, or cluster for genesis / journal for
/// create_journal).
pub fn decodeChanges(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    scope_filter: ?schema.Scope,
) DecodeError![]validate.Change {
    if (bytes.len < 2) return error.InvalidLength;
    const count = std.mem.readInt(u16, bytes[0..2], .little);
    // Size the allocation against what the body could actually hold, not
    // against the count it claims. Each change carries at least its two
    // u16 length fields, so a body shorter than `2 + count * 4` is
    // malformed however the rest of it decodes - and the per-change bounds
    // check below would reach that conclusion anyway, after allocating for
    // up to 65,535 changes on the strength of two bytes.
    const min_bytes = 2 + @as(usize, count) * 4;
    if (bytes.len < min_bytes) return error.InvalidLength;
    const changes = try allocator.alloc(validate.Change, count);
    var filled: usize = 0;
    errdefer {
        for (changes[0..filled]) |change| change.deinit(allocator);
        allocator.free(changes);
    }
    var off: usize = 2;
    var len_buf: [2]u8 = undefined;
    for (0..count) |i| {
        if (off + 4 > bytes.len) return error.InvalidLength;
        @memcpy(&len_buf, bytes[off .. off + 2]);
        const key = std.mem.readInt(u16, &len_buf, .little);
        @memcpy(&len_buf, bytes[off + 2 .. off + 4]);
        const vlen = std.mem.readInt(u16, &len_buf, .little);
        off += 4;
        if (key >= schema.key_count) return error.UnknownKey;
        if (scope_filter) |filter| {
            if (schema.keys[key].scope != filter) return error.ScopeMismatch;
        }
        if (off + vlen > bytes.len) return error.InvalidLength;
        const value = try schema.decodeValue(allocator, key, bytes[off .. off + vlen]);
        off += vlen;
        changes[i] = .{ .key = key, .value = value };
        filled += 1;
    }
    if (off != bytes.len) return error.InvalidLength;
    return changes;
}

pub fn payloadLen(payload: SettingsPayload) usize {
    return 1 + 16 + changesLen(payload.changes);
}

/// The error an encode refusals reports: the wire format's u16 length and
/// count fields cannot carry the value (bug
/// 2026-08-28-settings-codec-u16-overflow).
pub const SettingsTooLargeError = error{SettingsTooLarge};

/// Encodes a payload into `buf`, which must hold `payloadLen`.
pub fn encodePayload(payload: SettingsPayload, buf: []u8) SettingsTooLargeError!void {
    buf[0] = @backingInt(payload.scope);
    buf[1..17].* = payload.journal_id;
    try encodeChanges(payload.changes, buf[17..]);
}

pub const DecodeError = error{
    InvalidLength,
    InvalidScope,
    UnknownKey,
    ScopeMismatch,
    InvalidValue,
    OutOfMemory,
};

/// Decodes a payload, validating as it goes: the scope byte must be a known
/// scope, the journal id must be zero exactly when the scope is not
/// journal, every key must exist and belong to the entry's scope, and every
/// value must parse against its key's type.
pub fn decodePayload(
    allocator: std.mem.Allocator,
    bytes: []const u8,
) DecodeError!SettingsPayload {
    if (bytes.len < 1 + 16 + 2) return error.InvalidLength;
    const scope_int = bytes[0];
    const max_scope = @backingInt(schema.Scope.federation);
    if (scope_int > max_scope) return error.InvalidScope;
    const scope: schema.Scope = @fromBackingInt(@intCast(scope_int));
    const journal_id: [16]u8 = bytes[1..17].*;
    const id_is_zero = std.mem.allEqual(u8, &journal_id, 0);
    if (scope == .journal and id_is_zero) return error.InvalidScope;
    if (scope != .journal and !id_is_zero) return error.InvalidScope;

    const changes = try decodeChanges(allocator, bytes[17..], scope);
    return .{ .scope = scope, .journal_id = journal_id, .changes = changes };
}

/// Applies a settings entry to `state` (PRD 0004 validation order):
/// live-changeability of every key in the state before the entry, then the
/// whole-state rules on the resulting state, then commit. A refusal leaves
/// `state` untouched and names the failing check. `members` is the member
/// table the authority-resolvability rule needs (validate.zig); the journal
/// scope has no leadership keys, so an empty slice is fine there.
pub fn applySettings(
    state: *schema.SettingsState,
    payload: SettingsPayload,
    member_count: u32,
    members: []const validate.MemberView,
) !void {
    for (payload.changes) |change| {
        if (!validate.isLiveChangeable(change.key, state)) return error.NotLiveChangeable;
    }
    try commitChanges(state, payload.changes, member_count, members);
}

/// The atomic half both apply paths share. The candidate is a stack copy of
/// the value table that borrows every unchanged value, so the only
/// allocations are the clones the changes themselves need. All of them
/// happen before the validation, and the commit after it cannot fail: a
/// failure part-way through a commit would leave the entry half-applied
/// *and* refused - a replicated fold that silently diverges from every
/// member that did not fail there (bug
/// 2026-08-28-settings-apply-partial-commit).
fn commitChanges(
    state: *schema.SettingsState,
    changes: []const validate.Change,
    member_count: u32,
    members: []const validate.MemberView,
) !void {
    const allocator = state.allocator;
    var values: [schema.key_count]schema.Value = state.values[0..schema.key_count].*;
    // The keys whose entry in `values` is a clone this function owns.
    var changed = std.StaticBitSet(schema.key_count).empty;
    errdefer {
        var it = changed.iterator(.{});
        while (it.next()) |i| values[i].deinit(allocator);
    }
    for (changes) |change| {
        const fresh = try change.value.clone(allocator);
        // A key named twice in one entry: the last value wins.
        if (changed.isSet(change.key)) values[change.key].deinit(allocator);
        values[change.key] = fresh;
        changed.set(change.key);
    }
    const candidate = schema.SettingsState{ .allocator = allocator, .values = &values };
    try validate.validateState(&candidate, member_count, members);
    var it = changed.iterator(.{});
    while (it.next()) |i| {
        state.values[i].deinit(allocator);
        state.values[i] = values[i];
    }
}

/// Applies genesis initial settings. Genesis is the offline bootstrap, so
/// the live-changeability gate does not apply - a founder may start frozen
/// (`reconfigurable = false`, a configured authority list) - but the
/// whole-state rules still hold, against the founder's cluster (n = 1).
pub fn applyGenesis(
    state: *schema.SettingsState,
    changes: []const validate.Change,
) !void {
    // Genesis runs at n = 1, where the empty-authority exception exempts the
    // ghost rule too; no member table exists before the founder is appended.
    try commitChanges(state, changes, 1, &.{});
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const test_alloc = std.testing.allocator;

test "settings payload round-trips" {
    const mode = schema.keyIndex("leadership.mode").?;
    const max_journals = schema.keyIndex("cluster.max_journals").?;
    const authorities = schema.keyIndex("leadership.authorities").?;

    // The Value contract: a string_list owns its slices, so build one that
    // does (deinit below frees exactly what we allocated).
    const names = try test_alloc.alloc([]const u8, 2);
    errdefer test_alloc.free(names);
    names[0] = try test_alloc.dupe(u8, "a1b2");
    names[1] = try test_alloc.dupe(u8, "node.example");

    const built = [_]validate.Change{
        .{ .key = mode, .value = .{ .enum_value = schema.enumValue(mode, "combined").? } },
        .{ .key = max_journals, .value = .{ .u32 = 64 } },
        .{ .key = authorities, .value = .{ .string_list = names } },
    };
    const payload = SettingsPayload{
        .scope = .cluster,
        .journal_id = @as([16]u8, @splat(0)),
        .changes = &built,
    };

    const buf = try test_alloc.alloc(u8, payloadLen(payload));
    defer test_alloc.free(buf);
    try encodePayload(payload, buf);
    defer {
        test_alloc.free(names[0]);
        test_alloc.free(names[1]);
        test_alloc.free(names);
    }

    var decoded = try decodePayload(test_alloc, buf);
    defer decoded.deinit(test_alloc);
    try std.testing.expectEqual(schema.Scope.cluster, decoded.scope);
    try std.testing.expectEqual(payload.changes.len, decoded.changes.len);
    for (payload.changes, decoded.changes) |want, got| {
        try std.testing.expectEqual(want.key, got.key);
        try std.testing.expect(want.value.eql(got.value));
    }
}

test "payload decode refuses bad scopes, unknown keys, and scope mismatches" {
    const mode = schema.keyIndex("leadership.mode").?;
    const ttl = schema.keyIndex("ttl.enforce").?;
    var buf = @as([64]u8, @splat(0));

    // Unknown scope byte.
    buf[0] = 9;
    try std.testing.expectError(error.InvalidScope, decodePayload(test_alloc, &buf));

    // Journal scope with a zero id.
    buf[0] = @backingInt(schema.Scope.journal);
    try std.testing.expectError(error.InvalidScope, decodePayload(test_alloc, &buf));

    // Cluster scope with a non-zero id.
    buf[0] = @backingInt(schema.Scope.cluster);
    buf[1] = 1;
    try std.testing.expectError(error.InvalidScope, decodePayload(test_alloc, &buf));
    buf[1] = 0;

    // One change, key beyond the table.
    buf[0] = @backingInt(schema.Scope.cluster);
    std.mem.writeInt(u16, buf[17..19], 1, .little);
    std.mem.writeInt(u16, buf[19..21], 9999, .little);
    try std.testing.expectError(error.UnknownKey, decodePayload(test_alloc, &buf));

    // A journal-scoped key inside a cluster-scoped entry.
    std.mem.writeInt(u16, buf[19..21], ttl, .little);
    try std.testing.expectError(error.ScopeMismatch, decodePayload(test_alloc, &buf));

    // A valid cluster key parses.
    std.mem.writeInt(u16, buf[19..21], mode, .little);
    std.mem.writeInt(u16, buf[21..23], 2, .little);
    std.mem.writeInt(u16, buf[23..25], 1, .little); // enum value "configured"
    var decoded = try decodePayload(test_alloc, buf[0..25]);
    defer decoded.deinit(test_alloc);
    try std.testing.expectEqual(@as(usize, 1), decoded.changes.len);
}

test "applySettings clones-before-commit: a refusal leaves the state intact" {
    var state = try schema.SettingsState.initDefaults(test_alloc);
    defer state.deinit();
    const before = try state.hash(test_alloc);

    // ttl.enforce=all with default 0: cross-key refusal.
    const ttl_enforce = schema.keyIndex("ttl.enforce").?;
    const ttl_default = schema.keyIndex("ttl.default_ms").?;
    var changes = [_]validate.Change{
        .{
            .key = ttl_enforce,
            .value = .{ .enum_value = schema.enumValue(ttl_enforce, "all").? },
        },
    };
    var payload = SettingsPayload{
        .scope = .cluster,
        .journal_id = @as([16]u8, @splat(0)),
        .changes = &changes,
    };
    try std.testing.expectError(
        error.TtlEnforceAllNeedsDefault,
        applySettings(&state, payload, 1, &.{}),
    );
    try std.testing.expectEqualSlices(u8, &before, &(try state.hash(test_alloc)));

    // The same change is accepted once the default is non-zero.
    var good = [_]validate.Change{
        .{ .key = ttl_default, .value = .{ .u64 = 5000 } },
        .{ .key = ttl_enforce, .value = .{ .enum_value = schema.enumValue(ttl_enforce, "all").? } },
    };
    payload.changes = &good;
    try applySettings(&state, payload, 1, &.{});
    try std.testing.expectEqualStrings("all", state.getEnum(ttl_enforce));
    try std.testing.expectEqual(@as(u64, 5000), state.getU64(ttl_default));
}

test "applySettings refuses leadership changes while reconfigurable=false" {
    var state = try schema.SettingsState.initDefaults(test_alloc);
    defer state.deinit();
    const mode = schema.keyIndex("leadership.mode").?;
    const reconfigurable = schema.keyIndex("leadership.reconfigurable").?;
    try state.set(reconfigurable, .{ .boolean = false });

    var changes = [_]validate.Change{
        .{ .key = mode, .value = .{ .enum_value = schema.enumValue(mode, "configured").? } },
    };
    const payload = SettingsPayload{
        .scope = .cluster,
        .journal_id = @as([16]u8, @splat(0)),
        .changes = &changes,
    };
    try std.testing.expectError(error.NotLiveChangeable, applySettings(&state, payload, 1, &.{}));
}

test "applyGenesis may start the cluster frozen" {
    var state = try schema.SettingsState.initDefaults(test_alloc);
    defer state.deinit();
    const reconfigurable = schema.keyIndex("leadership.reconfigurable").?;
    const changes = [_]validate.Change{
        .{ .key = reconfigurable, .value = .{ .boolean = false } },
    };
    try applyGenesis(&state, &changes);
    try std.testing.expect(!state.getBool(reconfigurable));
}

test "a value past the u16 codec cap is refused at encode, not truncated" {
    // Bug 2026-08-28-settings-codec-u16-overflow: the length fields are
    // u16, so a single value whose encoded form reaches 64 KiB used to
    // panic in debug builds via an unchecked @intCast.
    const authorities = schema.keyIndex("leadership.authorities").?;
    const big = try test_alloc.alloc(u8, 65_536);
    defer test_alloc.free(big);
    @memset(big, 'a');
    const items = try test_alloc.alloc([]const u8, 1);
    defer test_alloc.free(items);
    items[0] = big;
    var changes = [_]validate.Change{
        .{ .key = authorities, .value = .{ .string_list = items } },
    };
    try std.testing.expectEqual(@as(usize, 65_546), changesLen(&changes));
    const buf = try test_alloc.alloc(u8, changesLen(&changes));
    defer test_alloc.free(buf);
    try std.testing.expectError(error.SettingsTooLarge, encodeChanges(&changes, buf));

    // The same cap refuses an individual item past 64 KiB.
    items[0] = "";
    items[0] = big;
    try std.testing.expectError(
        error.SettingsTooLarge,
        schema.encodeValue(.{ .string_list = items }, buf),
    );
}

test "applySettings commit is atomic: an OOM on the second change leaves the state untouched" {
    // Bug 2026-08-28-settings-apply-partial-commit: the commit loop
    // re-applied changes one at a time with `set` (which clones and can
    // fail), so an OOM after the first change refused the entry with the
    // state half-applied. A failing allocator at the second change's clone
    // must leave the state byte-identical.
    var state = try schema.SettingsState.initDefaults(test_alloc);
    defer state.deinit();
    const ttl_default = schema.keyIndex("ttl.default_ms").?;
    const authorities = schema.keyIndex("leadership.authorities").?;
    const before = try state.hash(test_alloc);

    const items = try test_alloc.alloc([]const u8, 2);
    defer test_alloc.free(items);
    items[0] = "node-a";
    items[1] = "node-b";

    var changes = [_]validate.Change{
        .{ .key = ttl_default, .value = .{ .u64 = 5000 } },
        .{ .key = authorities, .value = .{ .string_list = items } },
    };
    const payload = SettingsPayload{
        .scope = .cluster,
        .journal_id = @as([16]u8, @splat(0)),
        .changes = &changes,
    };

    // Fail one allocation at a time until applySettings succeeds; every
    // failure must leave the state byte-identical (the pre-fix commit loop
    // applied change 1 before change 2's clone failed, diverging the hash).
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        var failing = std.testing.FailingAllocator.init(test_alloc, .{ .fail_index = i });
        var candidate = schema.SettingsState.initDefaults(failing.allocator()) catch continue;
        defer candidate.deinit();
        if (applySettings(&candidate, payload, 1, &.{})) |_| {
            try std.testing.expectEqual(@as(u64, 5000), candidate.getU64(ttl_default));
            const got = candidate.getList(authorities);
            try std.testing.expectEqual(items.len, got.len);
            for (items, got) |want, have| try std.testing.expectEqualStrings(want, have);
            break;
        } else |_| {
            const after = try candidate.hash(test_alloc);
            try std.testing.expectEqualSlices(u8, &before, &after);
        }
    }
}

test "a change count is sized against the body, not trusted from it" {
    // `decodeChanges` read a u16 count and allocated for it before looking
    // at how much body there was to decode. Two bytes claiming 65,535
    // changes committed 65,535 `validate.Change` slots, every one of which
    // the per-change bounds check below the allocation was going to refuse
    // on the first iteration.
    var body: [2]u8 = undefined;
    std.mem.writeInt(u16, &body, std.math.maxInt(u16), .little);

    // With no memory to allocate from, the refusal has to come from the
    // shape of the input rather than from the allocator: the body cannot
    // hold 65,535 changes, and that is knowable before asking for a byte.
    try std.testing.expectError(
        error.InvalidLength,
        decodeChanges(std.testing.failing_allocator, &body, null),
    );

    // A count of one still needs its 4-byte header to be there.
    var short: [4]u8 = undefined;
    std.mem.writeInt(u16, short[0..2], 1, .little);
    std.mem.writeInt(u16, short[2..4], 0, .little);
    try std.testing.expectError(
        error.InvalidLength,
        decodeChanges(test_alloc, short[0..3], null),
    );

    // And an honest empty list still decodes.
    var empty: [2]u8 = undefined;
    std.mem.writeInt(u16, &empty, 0, .little);
    const none = try decodeChanges(test_alloc, &empty, null);
    defer test_alloc.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

const FuzzCtx = struct {
    fn fuzzOne(_: @This(), smith: *std.testing.Smith) anyerror!void {
        // A `settings` entry's payload is peer-supplied and every member
        // decodes it with this one rule (AGENTS.md - untrusted-input
        // decoders get a fuzz test). Any error is acceptable. A success must
        // be canonical: `payloadLen` agrees with the input length and
        // re-encoding reproduces the bytes exactly, since two members that
        // read the same payload as different changes diverge without either
        // refusing anything.
        var buf: [1024]u8 = undefined;
        const len = smith.slice(&buf);
        const payload = decodePayload(test_alloc, buf[0..len]) catch return;
        defer payload.deinit(test_alloc);
        try std.testing.expectEqual(len, payloadLen(payload));
        const round = try test_alloc.alloc(u8, len);
        defer test_alloc.free(round);
        try encodePayload(payload, round);
        try std.testing.expectEqualSlices(u8, buf[0..len], round);
    }
};

test "the settings payload decoder fuzzes over untrusted bytes" {
    try std.testing.fuzz(FuzzCtx{}, FuzzCtx.fuzzOne, .{});
}

/// `applySettings` and `applyGenesis` as they were when the candidate was a
/// heap clone of the whole state, kept as the reference model.
fn referenceApply(
    state: *schema.SettingsState,
    changes: []const validate.Change,
    live: bool,
    member_count: u32,
    members: []const validate.MemberView,
) !void {
    if (live) for (changes) |change| {
        if (!validate.isLiveChangeable(change.key, state)) return error.NotLiveChangeable;
    };
    var candidate = try state.clone();
    defer candidate.deinit();
    for (changes) |change| try candidate.set(change.key, change.value);
    try validate.validateState(&candidate, member_count, members);
    std.mem.swap(schema.SettingsState, state, &candidate);
}

test "applying changes in place answers exactly as the cloned candidate did" {
    var prng = std.Random.DefaultPrng.init(0xf01d);
    const r = prng.random();
    const names = [_][]const u8{ "node-a:1", "node-b:1", "", "11111111111111111111111111111111" };
    const members = [_]validate.MemberView{
        .{ .id = @splat(0x11), .address = "" },
        .{ .id = @splat(0x22), .address = "node-a:1" },
    };
    // Two states run side by side for the whole test, so a difference in one
    // step would also show in every later one.
    var got = try schema.SettingsState.initDefaults(test_alloc);
    defer got.deinit();
    var want = try schema.SettingsState.initDefaults(test_alloc);
    defer want.deinit();
    var applied: usize = 0;
    var refused: usize = 0;
    for (0..3_000) |round| {
        var lists: [6][3][]const u8 = undefined;
        var changes: [6]validate.Change = undefined;
        const n = r.uintAtMost(usize, changes.len);
        for (changes[0..n], lists[0..n]) |*change, *list| {
            // Half the draws come from the keys the whole-state rules read,
            // so refusals and repeated keys are both common.
            const key: u16 = if (r.boolean())
                r.uintLessThan(u16, schema.key_count)
            else
                ([_]u16{
                    schema.keyIndex("leadership.mode").?,
                    schema.keyIndex("leadership.authorities").?,
                    schema.keyIndex("leadership.fallback").?,
                    schema.keyIndex("ttl.enforce").?,
                    schema.keyIndex("ttl.default_ms").?,
                })[r.uintLessThan(usize, 5)];
            change.* = .{
                .key = key,
                .value = switch (schema.keys[key].value_type) {
                    // Turning `reconfigurable` off is final, so it is drawn rarely.
                    .boolean => .{ .boolean = r.uintLessThan(u8, 40) != 0 },
                    .u64 => .{ .u64 = r.uintLessThan(u64, 3) },
                    .u32 => .{ .u32 = r.int(u32) },
                    .u16 => .{ .u16 = r.int(u16) },
                    .string_enum => .{
                        .enum_value = r.uintLessThan(u16, @intCast(schema.keys[key].allowed.len)),
                    },
                    .string_list => blk: {
                        const len = r.uintAtMost(usize, list.len);
                        for (list[0..len]) |*name| name.* = names[r.uintLessThan(usize, names.len)];
                        break :blk .{ .string_list = list[0..len] };
                    },
                },
            };
        }
        const payload = SettingsPayload{
            .scope = .cluster,
            .journal_id = @splat(0),
            .changes = changes[0..n],
        };
        const live = r.uintLessThan(u8, 8) != 0;
        const count: u32 = if (live) r.uintAtMost(u32, 3) else 1;
        const table: []const validate.MemberView =
            if (live) members[0..r.uintAtMost(usize, 2)] else &.{};
        // Every allocation of the step fails once before the step is let
        // through; a failure names OutOfMemory and leaves the state alone.
        if (round % 4 == 0) {
            var fail_index: usize = 0;
            while (true) : (fail_index += 1) {
                var failing = std.testing.FailingAllocator.init(test_alloc, .{
                    .fail_index = fail_index,
                });
                var probe = schema.SettingsState{ .allocator = test_alloc, .values = got.values };
                probe = try probe.clone();
                probe.allocator = failing.allocator();
                defer probe.deinit();
                const result = if (live)
                    applySettings(&probe, payload, count, table)
                else
                    applyGenesis(&probe, payload.changes);
                if (!failing.has_induced_failure) break;
                try std.testing.expectError(error.OutOfMemory, result);
                for (probe.values, got.values) |a, b| try std.testing.expect(a.eql(b));
            }
        }
        const expected = referenceApply(&want, payload.changes, live, count, table);
        const actual = if (live)
            applySettings(&got, payload, count, table)
        else
            applyGenesis(&got, payload.changes);
        if (expected) |_| {
            try actual;
            applied += 1;
        } else |err| {
            try std.testing.expectError(err, actual);
            refused += 1;
        }
        for (want.values, got.values) |a, b| try std.testing.expect(a.eql(b));
        // Once frozen, or stuck invalid, start over from the defaults.
        if (round % 50 == 49) for ([_]*schema.SettingsState{ &got, &want }) |state| {
            state.deinit();
            state.* = try schema.SettingsState.initDefaults(test_alloc);
        };
    }
    try std.testing.expect(applied > 300 and refused > 300);
}
