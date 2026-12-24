//! The journal node: the library API at tier 0 and the state owned by a
//! cluster member (PRD 0001 phase 4).
//!
//! One process is a complete journal and its own leader: `open` folds every
//! chain from the store, `append` runs the PRD write path (durable
//! unslotted queue, then slot as leader, then trim), and reads are always
//! local. At that tier the epoch is 1 and the leader is this member. The
//! cluster node uses the replicated-slot, control-entry, and re-fold seams
//! below to apply the same journal state after election and replication.
//!
//! The clock is injectable (`now`), which is what makes slot-stamping and
//! read visibility deterministic in tests; the default is the wall clock.

const std = @import("std");
const crypto = std.crypto;
/// Re-exported so a host reaching this module through the library root can
/// name entry and slot types without importing files directly.
pub const entry = @import("entry.zig");
pub const slot = @import("slot.zig");
pub const store = @import("store.zig");
const chain = @import("chain.zig");
const membership = @import("../cluster/membership.zig");
pub const signing = @import("../crypto/sign.zig");
const queue = @import("queue.zig");
const segment = @import("segment.zig");
const schema = @import("../settings/schema.zig");
const validate = @import("../settings/validate.zig");
const settings_fold = @import("../settings/fold.zig");
const expiry = @import("expiry.zig");
const config = @import("../config/local.zig");
pub const Parked = @import("parked.zig").Parked;

/// How an entry is acknowledged. At n = 1 both coincide (the local member is
/// the leader, so `local` and `slotted` resolve in one call); the split
/// exists for the multi-member write path (OQ 3).
pub const Ack = enum { local, slotted };

/// The wall clock in milliseconds since the epoch, read through the io
/// (0.16's clock API is io-based). The node's default; tests inject a fake.
pub fn wallClock(io: std.Io) i64 {
    const ts = std.Io.Timestamp.now(io, .real);
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms));
}

pub const OpenOptions = struct {
    streaming: bool = false,
    /// Injectable wall clock (ms since epoch) for slot stamps and read
    /// visibility.
    now: *const fn (std.Io) i64 = wallClock,
    /// The unslotted-queue bound; defaults to the provisional value.
    unslotted_max_bytes: u64 = config.provisional_unslotted_max_bytes,
    fsync: store.Fsync = .every,
    /// Cluster-node restarts re-*forward* queued entries to the leader
    /// instead of slotting them locally (a follower re-slotting its own
    /// queue would fork the chain — PRD 0003 *Write path*). Tier-0 keeps
    /// the local replay.
    replay_forward: bool = false,
    /// False leaves the folds' `entries` empty, most of a node's memory, for
    /// a process that only appends and reads ranges and never looks at the
    /// table. `readById`, `markStale` and checkpoints then panic. A journal
    /// that cannot be read without the table gets it all the same.
    keep_entries: bool = true,
};

pub const OpenError = error{
    NoMemberKey,
    CorruptChain,
    NotGenesisFound,
} || store.OpenError;

/// A follower: pushed every new slot of its journal from its cursor.
pub const Follower = struct {
    journal_id: [16]u8,
    /// The next position to deliver (inclusive).
    next: slot.Position,
    ctx: *anyopaque,
    on_slot: *const fn (
        ctx: *anyopaque,
        journal_id: [16]u8,
        sl: *const slot.Slot,
        en: ?*const entry.Entry,
    ) void,
};

const JournalState = struct {
    fold: chain.FoldState,
};

pub const Node = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *store.Store,
    queue: *queue.Queue,
    keypair: crypto.sign.Ed25519.KeyPair,
    /// `keypair`, expanded for signing by the first use of `key`.
    signer: ?signing.Signer = null,
    member_id: [16]u8,
    now: *const fn (std.Io) i64,
    /// The control journal's genesis entry hash — the group identity (PRD
    /// 0006): the value every segment header names and the value a follower
    /// uses when a replicated `create_journal` needs its store directory.
    group_hash: [32]u8,
    /// Data journals fold without their table of entries.
    lean: bool = false,
    /// The control journal's fold: members, epoch, cluster settings,
    /// journal registry.
    control: chain.FoldState,
    /// Data journal folds, keyed by journal id.
    journals: std.AutoHashMap([16]u8, *JournalState),
    followers: std.ArrayListUnmanaged(Follower),
    /// `applyReplicated` leaves the queue alone: the caller syncs the store
    /// later and removes the entry after that.
    keep_queued: bool = false,
    /// The data record `applyReplicated` is given has passed
    /// `chain.FoldState.verifyAhead` under the control chain as it is now.
    checked: bool = false,
    /// The record `applyReplicated` is given is one this member slots as the
    /// leader, not one the leader took before.
    slotting: bool = false,

    // -- open/close ---------------------------------------------------------

    /// Opens the data directory (locking it), loads the member key, folds
    /// every chain from the store, and replays the unslotted queue.
    pub fn open(
        allocator: std.mem.Allocator,
        io: std.Io,
        data_dir: std.Io.Dir,
        options: OpenOptions,
    ) anyerror!*Node {
        const st = try store.Store.open(allocator, io, data_dir, .{
            .fsync = options.fsync,
            .streaming = options.streaming,
            .queue_replays = !options.replay_forward,
        });
        errdefer st.deinit();
        const bound = options.unslotted_max_bytes;
        const fsync = options.fsync;
        const q_value = queue.Queue.open(allocator, io, data_dir, bound, fsync) catch |err| blk: {
            // A power loss before the sync that a group shares can leave a gap
            // in it. A member that was always alone tells nobody of an entry
            // before its slot is stored, so it owes none that is only here.
            if (err != error.Corrupt or !try st.aloneEver(@splat(0))) return err;
            try queue.cutAtGap(allocator, io, data_dir);
            break :blk try queue.Queue.open(allocator, io, data_dir, bound, fsync);
        };
        const q = try allocator.create(queue.Queue);
        q.* = q_value;
        errdefer {
            q.deinit();
            allocator.destroy(q);
        }

        const keypair = loadMemberKey(allocator, io, data_dir) catch |err| switch (err) {
            error.FileNotFound => return error.NoMemberKey,
            else => return err,
        };

        const node = try allocator.create(Node);
        errdefer allocator.destroy(node);
        node.* = .{
            .allocator = allocator,
            .io = io,
            .store = st,
            .queue = q,
            .keypair = keypair,
            .member_id = chain.deriveMemberId(keypair.public_key.toBytes()),
            .now = options.now,
            .group_hash = @as([32]u8, @splat(0)),
            .control = try chain.FoldState.init(allocator, true, @as([16]u8, @splat(0))),
            .journals = std.AutoHashMap([16]u8, *JournalState).init(allocator),
            .followers = .empty,
            // What a crash left in the queue is looked up in the table.
            .lean = !options.keep_entries and q.queued_bytes == 0,
        };
        errdefer {
            // `foldAll` allocates one JournalState per data journal (each
            // holding a FoldState); an open failure after it — a store read
            // error in `replayQueue`, a failed group lookup — must not leak
            // them (bug 2026-08-30-node-open-leaks-folded-journals).
            var it = node.journals.valueIterator();
            while (it.next()) |js_ptr| {
                const js = js_ptr.*;
                js.fold.deinit();
                allocator.destroy(js);
            }
            node.control.deinit();
            node.journals.deinit();
            node.followers.deinit(allocator);
        }

        node.foldAll() catch |err| switch (err) {
            error.NeedsEntries => {
                node.lean = false;
                try node.refold();
            },
            else => return err,
        };
        if (std.mem.eql(u8, &node.control.journal_id, &(@as([16]u8, @splat(0))))) {
            node.group_hash = @as([32]u8, @splat(0));
        } else {
            node.group_hash = try node.store.groupIdOf(node.control.journal_id);
        }
        if (options.streaming) {
            if (q.queued_bytes != 0) return error.RecoveryRequired;
            if (node.control.journals.count() != 1) return error.UnsupportedHistory;
            var it = node.control.journals.keyIterator();
            const jid = it.next().?.*;
            const js = try allocator.create(JournalState);
            errdefer allocator.destroy(js);
            js.fold = try chain.FoldState.init(allocator, false, jid);
            errdefer js.fold.deinit();
            try node.journals.put(jid, js);
        } else {
            try node.requeueSkipped();
            if (!options.replay_forward) try node.replayQueue();
        }
        return node;
    }

    pub fn deinit(self: *Node) void {
        var it = self.journals.valueIterator();
        while (it.next()) |js_ptr| {
            const js = js_ptr.*;
            js.fold.deinit();
            self.allocator.destroy(js);
        }
        self.journals.deinit();
        self.followers.deinit(self.allocator);
        self.control.deinit();
        self.queue.deinit();
        self.allocator.destroy(self.queue);
        self.store.deinit();
        self.allocator.destroy(self);
    }

    /// The member id (derived from the key) and the folded leader.
    pub fn id(self: *const Node) [16]u8 {
        return self.member_id;
    }

    /// The control chain's epoch leader; null before any epoch entry has
    /// folded — a chainless directory holding only member.key (bug
    /// 2026-08-28-sweep3-cmdadmit-chainless-panic).
    pub fn leader(self: *const Node) ?[16]u8 {
        return if (self.control.epoch) |ep| ep.leader else null;
    }

    /// The cluster's current epoch number; null before any epoch entry has
    /// folded, exactly as `leader` is (bug
    /// 2026-08-29-chainless-member-null-epoch-panic).
    pub fn epoch(self: *const Node) ?u64 {
        return if (self.control.epoch) |ep| ep.number else null;
    }

    /// The cluster-scoped settings.
    pub fn settings(self: *const Node) *const schema.SettingsState {
        return &self.control.settings;
    }

    /// A journal's settings: cluster scope merged over journal scope.
    pub fn journalSettings(self: *const Node, journal_id: [16]u8) ?*const schema.SettingsState {
        const js = self.journals.get(journal_id) orelse return null;
        return &js.fold.settings;
    }

    /// The cluster-scoped settings as they stood at `at` (PRD 0004 *Reading
    /// settings*). `settings()` reads the live fold at the head; this
    /// re-folds the control chain from the start and stops after the last
    /// slot at or before `at`, so a caller can answer "what was
    /// `cluster.admission` when this slot was written?" without standing up
    /// a second node. A position before the genesis yields the schema
    /// defaults, and a position past the head yields the head state.
    ///
    /// The caller owns the returned state and must `deinit` it. Cost is one
    /// full scan of the control chain, so this is a diagnostic path, not a
    /// hot one.
    pub fn settingsAt(self: *Node, at: slot.Position) !schema.SettingsState {
        if (std.mem.eql(u8, &self.control.journal_id, &(@as([16]u8, @splat(0))))) {
            // A chainless member has folded nothing; the defaults are the
            // only honest answer, and they are what a fresh fold starts from.
            return schema.SettingsState.initDefaults(self.allocator);
        }
        var fold = try chain.FoldState.init(self.allocator, true, self.control.journal_id);
        defer fold.deinit();
        try self.foldThrough(&fold, self.control.journal_id, at);
        return fold.settings.clone();
    }

    /// A journal's settings (cluster scope merged over journal scope) as they
    /// stood at `at` in that journal's own chain - the historical twin of
    /// `journalSettings`. Null when the journal is unknown.
    ///
    /// Journal-scoped `settings` entries live in the data journal, so the
    /// position is a position in *that* chain, not the control chain. The
    /// records are validated against the current control fold, exactly as
    /// `foldJournal` does at open: the historical view is of the settings,
    /// not of the membership that authorised them.
    ///
    /// The caller owns the returned state and must `deinit` it.
    pub fn journalSettingsAt(
        self: *Node,
        journal_id: [16]u8,
        at: slot.Position,
    ) !?schema.SettingsState {
        if (!self.journals.contains(journal_id)) return null;
        var fold = try chain.FoldState.init(self.allocator, false, journal_id);
        defer fold.deinit();
        try self.foldThrough(&fold, journal_id, at);
        return try fold.settings.clone();
    }

    /// Replays `journal_id` into `fold`, stopping after the last slot at or
    /// before `at`. Neither replay has an early exit, so the stop is a
    /// sentinel error swallowed here; every other error propagates.
    fn foldThrough(
        self: *Node,
        fold: *chain.FoldState,
        journal_id: [16]u8,
        at: slot.Position,
    ) !void {
        const Ctx = struct { fold: *chain.FoldState, at: slot.Position };
        var ctx = Ctx{ .fold = fold, .at = at };
        const result = if (fold.is_control) self.store.scan(journal_id, &ctx, struct {
            fn cb(c: *Ctx, sl: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
                if (sl.position().order(c.at) == .gt) return error.ScanPastPosition;
                try c.fold.applyControl(sl, en orelse return c.fold.advanceHead(sl));
            }
        }.cb) else self.store.replayChunks(
            fold,
            &self.control,
            store.Store.replay_chunk,
            at,
        );
        result catch |err| switch (err) {
            error.ScanPastPosition => {},
            else => return err,
        };
    }

    /// Resolves a journal name to its id (the control fold's registry).
    pub fn journalIdByName(self: *const Node, name: []const u8) ?[16]u8 {
        // "__cluster__" is the control journal's canonical name (the CLI's
        // convention); the control journal is not in its own registry.
        if (std.mem.eql(u8, name, "__cluster__")) return self.control.journal_id;
        var it = self.control.journals.iterator();
        while (it.next()) |kv| {
            if (std.mem.eql(u8, kv.value_ptr.name, name)) return kv.key_ptr.*;
        }
        return null;
    }

    /// The head position of a journal (or the control journal when the id
    /// names it).
    pub fn head(self: *const Node, journal_id: [16]u8) ?slot.Position {
        if (std.mem.eql(u8, &journal_id, &self.control.journal_id)) {
            return self.control.head;
        }
        const js = self.journals.get(journal_id) orelse return null;
        return js.fold.head;
    }

    /// This member's next author_seq in a fold (author_seq is per
    /// (author, journal) and covers control entries too). The cluster node
    /// layers its queued-but-unslotted count on top of this.
    pub fn nextAuthorSeq(self: *const Node, fold: *const chain.FoldState) u64 {
        const last = if (fold.authors.get(self.member_id)) |author| author.last_seq else 0;
        return @max(last, self.store.lastSeq(fold.journal_id)) + 1;
    }

    // -- write path ---------------------------------------------------------

    /// Appends a payload to a journal and returns its entry id. The write
    /// path is PRD 0001's: queue durably, slot as leader, trim the queue.
    pub fn append(
        self: *Node,
        journal_id: [16]u8,
        payload: []const u8,
        ttl_ms: u64,
    ) !entry.Id {
        const js = self.journals.get(journal_id) orelse return error.UnknownJournal;
        const fold = &js.fold;

        // Both bounds are mirrored from the fold's own rules and checked
        // before anything is queued or stored: this path stores the record
        // before it folds, so a refusal that only fired in the fold would
        // leave the segment one record ahead of it.
        if (!fold.settings.getBool(schema.keyIndex("journal.allow_append").?)) {
            return error.JournalFrozen;
        }
        const max_bytes = fold.settings.getU64(schema.keyIndex("journal.max_entry_bytes").?);
        if (payload.len > max_bytes) return error.TooLarge;

        const en = try self.signData(journal_id, payload, ttl_ms, self.nextAuthorSeq(fold));

        // 1. Durable local queue (bounded; refuses queue_full, OQ 55).
        const alone = self.queue.queued_bytes == 0;
        try self.queue.append(&en);
        errdefer self.queue.remove(journal_id, en.id()) catch {};

        // 2. Slot as leader and append to the store.
        const sl = try self.slotFor(fold, &en);
        const facts = try fold.admitData(&self.control, &sl, &en, .live, false);
        try self.store.append(journal_id, &sl, &en);
        fold.registerData(&sl, &en, &facts) catch |err| {
            self.store.broken = true;
            return err;
        };
        // An open leaves entries there that it could not slot.
        if (alone) try self.queue.clear() else try self.queue.remove(journal_id, en.id());
        self.notifyFollowers(journal_id, &sl, &en);
        return en.id();
    }

    /// The key to sign with, which is always `keypair`'s.
    pub fn key(self: *Node) signing.Error!*const signing.Key {
        if (self.signer == null) self.signer = try .init(self.keypair);
        return self.signer.?.of(&self.keypair);
    }

    fn signData(
        self: *Node,
        journal_id: [16]u8,
        payload: []const u8,
        ttl_ms: u64,
        author_seq: u64,
    ) !entry.Entry {
        var en = self.unsealedData(journal_id, payload, ttl_ms, author_seq);
        en.payload_hash = entry.payloadHash(payload);
        en.signature = (try entry.signWith(try self.key(), &en)).toBytes();
        return en;
    }

    /// A data entry that still lacks its payload hash and signature.
    fn unsealedData(
        self: *Node,
        journal_id: [16]u8,
        payload: []const u8,
        ttl_ms: u64,
        author_seq: u64,
    ) entry.Entry {
        return .{
            .kind = .data,
            .journal = journal_id,
            .author = self.member_id,
            .author_seq = author_seq,
            .author_ts_ms = @intCast(@max(@as(i64, 0), self.now(self.io))),
            .ttl_ms = ttl_ms,
            .payload_hash = undefined,
            .payload_len = @intCast(payload.len),
            .payload_omitted = false,
            .signature = undefined,
            .payload = payload,
        };
    }

    /// Exclusive single-member CLI only. On failure close the node and
    /// reopen for queue recovery before accepting further input.
    pub fn appendGroup(
        self: *Node,
        jid: [16]u8,
        payloads: []const []const u8,
        ids: []entry.Id,
    ) !void {
        if (self.control.members.items.len != 1) return error.RequiresSingleMember;
        const owner = self.leader() orelse return error.NoLeader;
        if (!std.mem.eql(u8, &owner, &self.member_id)) return error.NotLeader;
        if (self.store.fsync != .every) return error.RequiresEvery;
        if (payloads.len == 0 or payloads.len > 1024 or ids.len != payloads.len)
            return error.BadGroup;
        const js = self.journals.get(jid) orelse return error.UnknownJournal;
        const fold = &js.fold;
        if (!fold.settings.getBool(schema.keyIndex("journal.allow_append").?))
            return error.JournalFrozen;
        const limit = fold.settings.getU64(schema.keyIndex("journal.max_entry_bytes").?);
        const entries = try self.allocator.alloc(entry.Entry, ids.len);
        defer self.allocator.free(entries);
        const first = self.nextAuthorSeq(fold);
        for (payloads, entries, 0..) |payload, *en, i| {
            if (payload.len > limit) return error.TooLarge;
            en.* = self.unsealedData(jid, payload, 0, try std.math.add(u64, first, i));
        }
        try entry.sealMany(try self.key(), entries);
        const records = try self.allocator.alloc(@import("segment.zig").Record, ids.len);
        defer self.allocator.free(records);
        // One buffer serves both files in turn.
        var bytes: usize = 0;
        for (payloads) |payload| bytes +|= segment.record_head_len + payload.len;
        const buf = try self.allocator.alloc(u8, @min(bytes, store.write_buffer_max));
        defer self.allocator.free(buf);
        try self.queue.stage(entries, buf);
        // The queue holds no slots, so a large group signs them while the
        // disk works. Neither the fold nor the segment sees any of it until
        // the sync has returned.
        var staged: std.Io.Future(std.Io.File.SyncError!void) = if (ids.len >= 64)
            self.io.async(queue.Queue.sync, .{self.queue})
        else
            .{ .any_future = null, .result = self.queue.sync() };
        defer staged.await(self.io) catch {};
        var cursor = SlotCursor.from(fold);
        for (entries, ids, records) |*en, *result, *rec| {
            const sl = try self.slotAfter(cursor, en);
            rec.* = .{ .slot = sl, .entry = en.*, .next_offset = 0 };
            cursor = .{
                .head = sl.position(),
                .last_slot_ts_ms = sl.slot_ts_ms,
                .head_slot_hash = slot.slotHash(&sl),
            };
            result.* = en.id();
        }
        try staged.await(self.io);
        // Failure closes this exclusive writer. The synced queue recovers
        // any suffix missing from the segment on the next open.
        errdefer self.store.broken = true;
        try fold.applyBatch(&self.control, records, .group);
        try self.store.appendGroup(jid, records, buf);
        try self.queue.clear();
    }

    /// Creates a journal: a leader-authored `create_journal` entry in the
    /// control chain plus the journal's store directory and fold. Returns
    /// the new journal's id.
    pub fn createJournal(
        self: *Node,
        name: []const u8,
        initial: []const validate.Change,
    ) ![16]u8 {
        var journal_id: [16]u8 = undefined;
        self.io.random(&journal_id);
        const payload = try self.allocator.alloc(
            u8,
            chain.createJournalPayloadLen(.{
                .journal_id = journal_id,
                .name = name,
                .changes = initial,
            }),
        );
        defer self.allocator.free(payload);
        try chain.encodeCreateJournalPayload(
            .{ .journal_id = journal_id, .name = name, .changes = initial },
            payload,
        );
        const group_id = self.group_hash;

        try self.appendControl(.create_journal, payload, &self.control);
        try self.store.createJournal(journal_id, group_id);

        var js = try self.allocator.create(JournalState);
        errdefer self.allocator.destroy(js);
        js.fold = try chain.FoldState.init(self.allocator, false, journal_id);
        errdefer js.fold.deinit();
        try self.journals.put(journal_id, js);
        return journal_id;
    }

    /// Changes settings: a leader-authored `settings` entry in the control
    /// chain (cluster scope) or a data journal's chain (journal scope).
    pub fn changeSettings(
        self: *Node,
        journal_id: [16]u8,
        changes: []const validate.Change,
    ) !void {
        const is_control = std.mem.eql(u8, &journal_id, &self.control.journal_id);
        const payload = settings_fold.SettingsPayload{
            .scope = if (is_control) .cluster else .journal,
            .journal_id = if (is_control) @as([16]u8, @splat(0)) else journal_id,
            .changes = changes,
        };
        const buf = try self.allocator.alloc(u8, settings_fold.payloadLen(payload));
        defer self.allocator.free(buf);
        try settings_fold.encodePayload(payload, buf);
        // A name resolves through `control.journals` (the folded registry)
        // while the fold map is built from the store's directories, so the
        // two can name different sets: `init` and `createJournal` append the
        // `create_journal` control record before creating the directory, and
        // `applyReplicated` folds it before `ensureJournalDir`. A crash or an
        // I/O failure in that window leaves a journal the chain knows and the
        // store does not - and the reopen is clean, because discovery
        // enumerates directories. Unwrapping there aborted the process on
        // ordinary input; every sibling (`append`, `markStale`,
        // `checkpointForBroadcast`, `applyReplicated`) already refuses (bug
        // 2026-08-31-change-settings-unwraps-a-missing-journal).
        const target: *chain.FoldState = if (is_control)
            &self.control
        else
            &(self.journals.get(journal_id) orelse return error.UnknownJournal).fold;
        try self.appendControl(.settings, buf, target);
    }

    /// Marks one of this member's own entries stale.
    pub fn markStale(self: *Node, journal_id: [16]u8, target: entry.Id) !void {
        var buf: [24]u8 = undefined;
        chain.encodeStalePayload(.{ .target = target }, &buf);
        const js = self.journals.get(journal_id) orelse return error.UnknownJournal;
        requireEntries(&js.fold);
        try self.appendControl(.stale, &buf, &js.fold);
    }

    /// Appends a checkpoint, then compacts the store (PRD 0002). Refuses to
    /// emit an empty removal set (G7: no checkpoint spam on an idle journal).
    pub fn checkpoint(self: *Node, journal_id: [16]u8) !void {
        if (try self.checkpointForBroadcast(journal_id)) |ckpt| {
            self.allocator.free(ckpt.en.payload);
        }
    }

    /// The leader's checkpoint in one step: builds the entry, refuses an
    /// empty removal set (G7), applies it to the fold, drops the payloads it
    /// names and notifies local followers. Returns the slot and entry so the
    /// caller — the cluster node — can broadcast them to the group; the
    /// single-member node drops the result. The entry's payload is
    /// heap-owned and the caller frees it after the broadcast. The removal
    /// set is computed against the checkpoint's own stamp — the slot's
    /// timestamp, not the raw clock (PRD 0002: the leader's clock chose the
    /// instant once, in the chain).
    pub fn checkpointForBroadcast(self: *Node, journal_id: [16]u8) !?struct {
        sl: slot.Slot,
        en: entry.Entry,
    } {
        const js = self.journals.get(journal_id) orelse return error.UnknownJournal;
        const fold = &js.fold;
        requireEntries(fold);
        const through = fold.head orelse return null;

        // The clock is the host's, so it is read as often and in the order it
        // always was: for the entry, then for the slot.
        const author_ts_ms: u64 = @intCast(@max(@as(i64, 0), self.now(self.io)));
        const now_ms: u64 = @intCast(@max(@as(i64, 0), self.now(self.io)));
        if (self.control.epoch == null) return error.NoEpoch;

        // The removal set is computed against the checkpoint's own stamp —
        // the slot's timestamp, not the raw clock (PRD 0002: the leader's
        // clock chose the instant once, in the chain). The G7 question skips
        // entries an earlier checkpoint already reclaimed, so an idle
        // journal emits nothing (bug
        // 2026-08-30-removed-entries-re-enter-the-removal-set). It is asked
        // before anything is signed, because "nothing" is the usual answer.
        const stamp = @max(now_ms, fold.last_slot_ts_ms);
        const removed = try self.removalIds(fold, through, @intCast(stamp), true);
        defer self.allocator.free(removed);
        if (removed.len == 0) return null; // never emit an empty removal set (G7)

        var buf: [16]u8 = undefined;
        chain.encodeCheckpointPayload(.{ .expire_through = through }, &buf);
        var en = entry.Entry{
            .kind = .checkpoint,
            .journal = journal_id,
            .author = self.member_id,
            .author_seq = self.nextAuthorSeq(fold),
            .author_ts_ms = author_ts_ms,
            .ttl_ms = 0,
            .payload_hash = entry.payloadHash(&buf),
            .payload_len = @intCast(buf.len),
            .payload_omitted = false,
            .signature = undefined,
            .payload = undefined,
        };
        en.payload = try self.allocator.dupe(u8, &buf);
        errdefer self.allocator.free(en.payload);
        en.signature = (try entry.sign(self.keypair, &en)).toBytes();
        const sl = try self.slotAt(SlotCursor.from(fold), &en, now_ms);

        try self.foldAndStore(fold, &sl, &en);
        self.notifyFollowers(journal_id, &sl, &en);
        try self.compactRemoved(fold, removed);
        return .{ .sl = sl, .en = en };
    }

    /// Drops the payloads a checkpoint names, at the same chain position on
    /// every member (PRD 0002 G4): the fold marks removals identically, and
    /// this is what reclaims the bytes, honouring the journal's `ttl.retain`.
    /// Idempotent — the set may name entries an earlier checkpoint already
    /// compacted.
    fn compactAfterCheckpoint(
        self: *Node,
        journal_id: [16]u8,
        through: slot.Position,
        now: i64,
    ) !void {
        const js = self.journals.get(journal_id) orelse return error.UnknownJournal;
        // The reclaim question: entries the fold JUST marked removed must
        // stay in the set, or nothing would ever be compacted (bug
        // 2026-08-30-removed-entries-re-enter-the-removal-set).
        const removed = try self.removalIds(&js.fold, through, now, false);
        defer self.allocator.free(removed);
        if (removed.len == 0) return;
        try self.compactRemoved(&js.fold, removed);
    }

    fn compactRemoved(self: *Node, fold: *const chain.FoldState, removed: []const entry.Id) !void {
        const retain: store.Store.Retain = if (std.mem.eql(
            u8,
            fold.settings.getEnum(schema.keyIndex("ttl.retain").?),
            "none",
        )) .none else .header;
        if (retain == .none) if (fold.authors.get(self.member_id)) |mine| {
            const newest = entry.Id{ .author = self.member_id, .author_seq = mine.last_seq };
            for (removed) |gone| if (std.meta.eql(gone, newest))
                try self.store.keepLastSeq(fold.journal_id, mine.last_seq);
        };
        try self.store.compact(fold.journal_id, removed, retain);
    }

    /// The entries a checkpoint at `head` with stamp `now` would remove —
    /// the same set `applyCheckpoint` will fold, so compaction cannot drop
    /// a payload the fold still treats as present. `skip_removed` selects
    /// the caller's question: the G7 caller ("is there anything left to
    /// do?") skips entries an earlier checkpoint already reclaimed, so an
    /// idle journal stops emitting (bug
    /// 2026-08-30-removed-entries-re-enter-the-removal-set); the reclaim
    /// callers pass false, or nothing would ever be compacted.
    fn removalIds(
        self: *Node,
        fold: *chain.FoldState,
        through: slot.Position,
        now: i64,
        skip_removed: bool,
    ) ![]const entry.Id {
        // Same guard as the fold's applyCheckpoint: under the default
        // settings nothing can ever be removed, so the O(entries) candidates
        // pass is skipped here too (a checkpoint's removal set is computed
        // on this path once per checkpoint per journal per node).
        if (!expiry.canRemoveAnything(
            &fold.settings,
            fold.may_expire_delete,
            fold.may_remove_stale,
        )) return &.{};
        return fold.removalIds(self.allocator, through, @intCast(now), skip_removed);
    }

    /// The entries a checkpoint at `through` with stamp `now` would remove —
    /// public so the cluster leader can refuse an empty removal set (G7)
    /// before the entry reaches the chain. Unfiltered: entries that earlier
    /// checkpoints removed are in it too. The G7 gate is
    /// checkpointForBroadcast's own filtered question, and the leader's byte
    /// probe is `removableBytes`.
    pub fn checkpointRemovalSet(
        self: *Node,
        journal_id: [16]u8,
        through: slot.Position,
        now: i64,
    ) ![]const entry.Id {
        const js = self.journals.get(journal_id) orelse return error.UnknownJournal;
        requireEntries(&js.fold);
        return self.removalIds(&js.fold, through, now, false);
    }

    /// The payload bytes `checkpointRemovalSet` would name at the journal's
    /// head: what the leader weighs against `checkpoint.pending_bytes`.
    pub fn removableBytes(self: *Node, journal_id: [16]u8, now: i64) !u64 {
        const js = self.journals.get(journal_id) orelse return error.UnknownJournal;
        const fold = &js.fold;
        if (!expiry.canRemoveAnything(
            &fold.settings,
            fold.may_expire_delete,
            fold.may_remove_stale,
        )) return 0;
        requireEntries(fold);
        return fold.removableBytes(@intCast(now));
    }

    /// Builds the next slot as the leader: current epoch, next seq, clamped
    /// slot_ts_ms (a backwards clock never moves the chain backwards). The
    /// cluster node's leader path slots forwarded entries with this.
    pub fn slotFor(self: *Node, fold: *chain.FoldState, en: *const entry.Entry) !slot.Slot {
        return self.slotAfter(SlotCursor.from(fold), en);
    }

    const SlotCursor = struct {
        head: ?slot.Position,
        last_slot_ts_ms: u64,
        head_slot_hash: [32]u8,

        fn from(fold: *const chain.FoldState) SlotCursor {
            return .{
                .head = fold.head,
                .last_slot_ts_ms = fold.last_slot_ts_ms,
                .head_slot_hash = fold.head_slot_hash,
            };
        }
    };

    fn slotAfter(self: *Node, fold: SlotCursor, en: *const entry.Entry) !slot.Slot {
        return self.slotAt(fold, en, @intCast(@max(@as(i64, 0), self.now(self.io))));
    }

    fn slotAt(self: *Node, fold: SlotCursor, en: *const entry.Entry, now_ms: u64) !slot.Slot {
        // A member with a key and a queue but no folded epoch cannot slot
        // anything: there is no term to slot into, and unwrapping the epoch
        // here was a panic on the whole write path.
        const current_epoch = self.epoch() orelse return error.NoEpoch;
        // A new epoch's first slot starts a fresh seq: the chain's dense
        // rule (chain.zig checkChainContinuity) demands seq == 1 when the
        // epoch changes, so a post-failover write to a journal that holds
        // pre-failover slots cannot continue the old seq.
        const seq: u64 = if (fold.head) |h|
            if (current_epoch == h.epoch) h.seq + 1 else 1
        else
            1;
        var sl = slot.Slot{
            .epoch = current_epoch,
            .seq = seq,
            .slot_ts_ms = @max(now_ms, fold.last_slot_ts_ms),
            .entry_hash = entry.entryHash(en),
            .prev_slot_hash = fold.head_slot_hash,
            .leader = self.member_id,
            .signature = undefined,
        };
        sl.signature = (try slot.signWith(try self.key(), &sl)).toBytes();
        return sl;
    }

    /// Slots and appends a control entry (genesis excluded — that is
    /// `init`'s job). Public for the cluster node, which authors control
    /// entries (join, epoch, merge, settings) as leader.
    pub fn appendControl(
        self: *Node,
        kind: entry.Kind,
        payload: []const u8,
        fold: *chain.FoldState,
    ) !void {
        var en = entry.Entry{
            .kind = kind,
            .journal = fold.journal_id,
            .author = self.member_id,
            .author_seq = self.nextAuthorSeq(fold),
            .author_ts_ms = @intCast(@max(@as(i64, 0), self.now(self.io))),
            .ttl_ms = 0,
            .payload_hash = entry.payloadHash(payload),
            .payload_len = @intCast(payload.len),
            .payload_omitted = false,
            .signature = undefined,
            .payload = payload,
        };
        en.signature = (try entry.signWith(try self.key(), &en)).toBytes();
        const sl = try self.slotFor(fold, &en);
        try self.foldAndStore(fold, &sl, &en);
        self.notifyFollowers(fold.journal_id, &sl, &en);
    }

    /// For a record whose checks and effects are one step in the fold. On any
    /// error but a refusal the fold may have it, in full or in part, and the
    /// store has not.
    fn foldAndStore(
        self: *Node,
        fold: *chain.FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
    ) !void {
        const folded = if (fold.is_control)
            fold.applyControl(sl, en)
        else
            fold.applyData(&self.control, sl, en);
        folded catch |err| {
            if (chain.refusalName(err) == null) self.store.broken = true;
            return err;
        };
        errdefer self.store.broken = true;
        try self.store.append(fold.journal_id, sl, en);
    }

    // -- open-time folding ---------------------------------------------------

    /// Applies one replicated slot — the single seam every incoming slot
    /// uses, whether a live broadcast or a backfill page. Validates against
    /// this member's fold, writes the record to the store, trims the
    /// unslotted queue when the entry is this member's own, and notifies
    /// local followers. `reslotted` selects the merge re-slot rule for the
    /// control chain (data re-slots use the normal rule; the entries-table
    /// dedup makes them idempotent — OQ 11).
    pub fn applyReplicated(
        self: *Node,
        journal_id: [16]u8,
        sl: *const slot.Slot,
        en: *const entry.Entry,
        reslotted: bool,
        record: ?[]const u8,
    ) !void {
        var apart = false;
        self.foldRecord(journal_id, sl, en, reslotted, record, &apart) catch |err| {
            // Running out of memory can leave part of a record in the fold.
            if (apart or err == error.OutOfMemory) self.store.broken = true;
            return err;
        };
        if (!self.keep_queued and std.mem.eql(u8, &en.author, &self.member_id)) {
            self.queue.remove(journal_id, en.id()) catch {};
        }
        self.notifyFollowers(journal_id, sl, en);
    }

    /// Sets `apart` while one of the two, fold and file, has the record and the
    /// other has not.
    fn foldRecord(
        self: *Node,
        journal_id: [16]u8,
        sl: *const slot.Slot,
        en: *const entry.Entry,
        reslotted: bool,
        record: ?[]const u8,
        apart: *bool,
    ) !void {
        // A member with no chain yet folds its first record — the genesis —
        // into the control fold, which adopts the founder's journal id; a
        // chainless member cannot know the control id before that.
        const control_unset = std.mem.eql(u8, &self.control.journal_id, &(@as([16]u8, @splat(0))));
        const is_control = std.mem.eql(u8, &journal_id, &self.control.journal_id) or
            (control_unset and en.kind == .genesis);
        if (is_control) {
            if (reslotted) {
                try self.control.applyControlReslotted(sl, en);
            } else {
                try self.control.applyControl(sl, en);
            }
            apart.* = true;
            if (en.kind == .genesis) {
                // Bootstrap: this genesis founds the control journal's store
                // directory and names the group (PRD 0006).
                if (!self.store.hasJournal(journal_id)) {
                    const hash = entry.entryHash(en);
                    try self.store.createJournal(journal_id, hash);
                    self.group_hash = hash;
                }
            } else if (en.kind == .create_journal) {
                // A replicated create_journal records the journal in the
                // fold; the store directory and the data fold must exist for
                // its chain to land in.
                const payload = try chain.decodeCreateJournalPayload(self.allocator, en.payload);
                defer payload.deinit(self.allocator);
                try self.ensureJournalDir(payload.journal_id);
                if (!self.journals.contains(payload.journal_id)) {
                    var js = try self.allocator.create(JournalState);
                    errdefer self.allocator.destroy(js);
                    js.fold = try chain.FoldState.init(self.allocator, false, payload.journal_id);
                    errdefer js.fold.deinit();
                    try self.journals.put(payload.journal_id, js);
                }
            }
        } else {
            const js = self.journals.get(journal_id) orelse return error.UnknownJournal;
            if (en.kind == .data) {
                // The file first: a disk that refuses the record then leaves
                // everything as it was, and the next one gets its place.
                const origin: chain.FoldState.Origin = if (reslotted)
                    .reslotted
                else if (record == null or self.slotting)
                    .live
                else
                    .accepted;
                const verified = self.checked and !reslotted;
                const facts = try js.fold.admitData(&self.control, sl, en, origin, verified);
                try self.storeRecord(journal_id, sl, en, record);
                apart.* = true;
                return js.fold.registerData(sl, en, &facts);
            }
            if (reslotted) {
                try js.fold.applyDataReslotted(&self.control, sl, en);
            } else if (self.checked) {
                try js.fold.applyDataVerified(
                    &self.control,
                    sl,
                    en,
                    if (self.slotting) .me else .leader,
                );
            } else if (record != null and !self.slotting) {
                // Bytes from the wire: the leader took this record before.
                try js.fold.applyAccepted(&self.control, sl, en);
            } else {
                try js.fold.applyData(&self.control, sl, en);
            }
            apart.* = true;
            // A re-slotted checkpoint is a no-op (OQ 33): the losing
            // branch's cleanup already served its purpose there, and the
            // survivor's own checkpoint cadence removes the bytes (bug
            // 2026-08-29-merge-data-reslot-refusals).
            if (en.kind == .checkpoint and !reslotted) {
                // The bytes a checkpoint removes drop here, at the same chain
                // position as the fold mark, on every member (PRD 0002 G4).
                // The fold already validated the payload, so the decode
                // cannot fail in practice.
                const payload = chain.decodeCheckpointPayload(en.payload) catch
                    return error.BadControlPayload;
                try self.compactAfterCheckpoint(
                    journal_id,
                    payload.expire_through,
                    @intCast(sl.slot_ts_ms),
                );
            }
        }
        try self.storeRecord(journal_id, sl, en, record);
    }

    /// The store write uses the wire's own record bytes when the caller has
    /// them (a broadcast slot or a sync page carries the exact on-disk form):
    /// appending them verbatim skips a re-encode and its CRC. The local paths
    /// (leader authoring, open-time folds) pass null and encode as before.
    fn storeRecord(
        self: *Node,
        journal_id: [16]u8,
        sl: *const slot.Slot,
        en: *const entry.Entry,
        record: ?[]const u8,
    ) !void {
        if (record) |raw| {
            try self.store.appendRecord(journal_id, sl.position(), raw);
        } else {
            try self.store.append(journal_id, sl, en);
        }
    }

    /// Creates the store directory for a journal the control fold just
    /// recorded (a replicated `create_journal` on a follower), naming the
    /// cluster's group hash exactly as the creator's `createJournal` did.
    pub fn ensureJournalDir(self: *Node, journal_id: [16]u8) !void {
        if (self.store.hasJournal(journal_id)) return;
        try self.store.createJournal(journal_id, self.group_hash);
    }

    /// Re-folds every journal from the store (the OQ 44 re-fold discipline):
    /// after the losing branch truncates its store to the last common slot,
    /// the fold is rebuilt from the surviving chain. The queue is untouched
    /// — the cluster node's replay policy owns it. Callers must hold no
    /// references into the old folds.
    pub fn refold(self: *Node) !void {
        // First, so that running out of memory leaves a fold to tear down.
        const control = try chain.FoldState.init(self.allocator, true, self.control.journal_id);
        var it = self.journals.valueIterator();
        while (it.next()) |js_ptr| {
            const js = js_ptr.*;
            js.fold.deinit();
            self.allocator.destroy(js);
        }
        self.journals.clearRetainingCapacity();
        self.control.deinit();
        self.control = control;
        try self.foldAll();
    }

    /// Whether every record in the store is folded. A refold skips data records
    /// of a term that the control chain does not have, and an append behind
    /// those would not chain to them.
    pub fn foldsAll(self: *const Node) bool {
        var it = self.journals.iterator();
        while (it.next()) |kv| if (self.skips(kv.key_ptr.*, kv.value_ptr.*)) return false;
        return true;
    }

    fn skips(self: *const Node, journal_id: [16]u8, js: *const JournalState) bool {
        const last = self.store.nthPosition(journal_id, self.store.recordCount(journal_id));
        return !std.meta.eql(last, js.fold.head);
    }

    /// Moves the entries of skipped records into the queue, from where they are
    /// slotted again, and cuts the records off. v0.12.0 left some behind when
    /// it stopped during a merge, or between a new term's first write and the
    /// term itself, and then wrote on behind them.
    fn requeueSkipped(self: *Node) !void {
        if (self.foldsAll()) return;
        if (self.lean) {
            // What is queued is looked up in the table.
            self.lean = false;
            try self.refold();
        }
        const bound = self.queue.max_bytes;
        self.queue.max_bytes = std.math.maxInt(u64);
        defer self.queue.max_bytes = bound;
        var it = self.journals.iterator();
        while (it.next()) |kv| {
            if (!self.skips(kv.key_ptr.*, kv.value_ptr.*)) continue;
            const Ctx = struct { node: *Node, folded: slot.Position };
            const folded = kv.value_ptr.*.fold.head orelse slot.Position{ .epoch = 0, .seq = 0 };
            var ctx = Ctx{ .node = self, .folded = folded };
            try self.store.streamFrom(kv.key_ptr.*, folded, &ctx, struct {
                fn cb(c: *Ctx, sl: *const slot.Slot, found: ?*const entry.Entry) anyerror!void {
                    const en = found orelse return;
                    if (slot.Position.order(sl.position(), c.folded) != .gt) return;
                    if (en.kind != .data or en.payload_omitted) return;
                    try c.node.queue.remove(en.journal, en.id());
                    try c.node.queue.append(en);
                }
            }.cb);
            try self.store.truncate(kv.key_ptr.*, folded);
        }
    }

    fn foldAll(self: *Node) anyerror!void {
        const ids = try self.store.journalIds(self.allocator);
        defer self.allocator.free(ids);

        // The control journal is the one whose first record is a genesis
        // entry; every other journal folds as a data journal against the
        // control fold, so the control journal folds first. A member with a
        // key but no chain (a joiner before backfill) has nothing to fold.
        // Discovery reads only each journal's first record — the open fold
        // previously scanned every journal in full to learn what its first
        // record was.
        var control_id: ?[16]u8 = null;
        for (ids) |journal_id| {
            const kind = try self.store.firstRecordKind(journal_id);
            if (kind == .genesis) {
                control_id = journal_id;
                break;
            }
        }
        const cid = control_id orelse {
            self.control.journal_id = @as([16]u8, @splat(0));
            return;
        };
        self.control.journal_id = cid;

        try self.foldControl(&self.control, null);
        // One set of threads serves all data journals if there are several,
        // and is gone before the node is handed to anyone.
        var workers: chain.Workers = .{ .allocator = self.allocator };
        defer workers.deinit();
        for (ids) |journal_id| {
            if (std.mem.eql(u8, &journal_id, &cid)) continue;
            const js = try self.allocator.create(JournalState);
            errdefer self.allocator.destroy(js);
            js.fold = try chain.FoldState.init(self.allocator, false, journal_id);
            // The fold allocates as soon as it is initialised (a settings
            // state per key) and again for every record it folds, so the box
            // is not the only thing to give back: a `foldJournal` refusal or
            // an OOM in `put` used to leak the whole fold, which `Node.open`'s
            // own errdefer cannot reach because this one is not in the map
            // yet (bug 2026-08-31-journal-state-fold-leaks-before-the-put).
            errdefer js.fold.deinit();
            js.fold.lean = self.lean;
            if (ids.len > 2) js.fold.workers = &workers;
            try self.store.replayChunks(
                &js.fold,
                &self.control,
                store.Store.replay_chunk,
                null,
            );
            js.fold.workers = null;
            try self.journals.put(journal_id, js);
        }
    }

    /// Replays the control chain into its fold, one record after the other:
    /// each can change the members and the epoch that the next is checked
    /// against. Data journals fold against the result, in `replayData`.
    fn foldControl(self: *Node, into: *chain.FoldState, until: ?slot.Position) anyerror!void {
        const Ctx = struct { fold: *chain.FoldState, until: ?slot.Position };
        try self.store.scan(into.journal_id, Ctx{ .fold = into, .until = until }, struct {
            fn cb(c: Ctx, sl: *const slot.Slot, en: ?*const entry.Entry) !void {
                if (c.until) |end| if (slot.Position.order(sl.position(), end) == .gt) return;
                // A retain=none removed record: the entry is gone, but
                // the slot is still part of the chain. Advance the fold
                // over it, or the next full record's prev_slot_hash
                // fails against the stale head and the node cannot open
                // (bug 2026-08-28-retain-none-reopen-badprevhash).
                const e = en orelse return c.fold.advanceHead(sl);
                try c.fold.applyControl(sl, e);
            }
        }.cb);
    }

    /// The fold of the control chain up to a record of it; the caller's.
    pub fn controlUntil(self: *Node, until: slot.Position) !chain.FoldState {
        var fold = try chain.FoldState.init(self.allocator, true, self.control.journal_id);
        errdefer fold.deinit();
        try self.foldControl(&fold, until);
        return fold;
    }

    /// How many records of a data journal, from its first on, a control chain
    /// covers: it has the term of each, led by who slotted it, and its author.
    pub fn fitting(self: *Node, journal_id: [16]u8, control: *const chain.FoldState) !usize {
        if (!control.journals.contains(journal_id)) return 0;
        const Ctx = struct { control: *const chain.FoldState, fit: usize = 0, over: bool = false };
        var ctx = Ctx{ .control = control };
        try self.store.streamFrom(journal_id, .{ .epoch = 1, .seq = 1 }, &ctx, struct {
            fn cb(c: *Ctx, sl: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
                if (c.over) return;
                const led = c.control.leaderOfEpoch(sl.epoch);
                c.over = !std.meta.eql(led, @as(?[16]u8, sl.leader)) or
                    (en != null and c.control.memberEver(en.?.author) == null);
                if (!c.over) c.fit += 1;
            }
        }.cb);
        return ctx.fit;
    }

    fn replayQueue(self: *Node) !void {
        // `Queue.open` just read the file: nothing to scan, nothing to trim.
        if (self.queue.queued_bytes == 0) return;
        const Ctx = struct {
            list: *std.ArrayListUnmanaged(entry.Entry),
            allocator: std.mem.Allocator,
        };
        var pending = std.ArrayListUnmanaged(entry.Entry).empty;
        defer {
            for (pending.items) |en| self.allocator.free(en.payload);
            pending.deinit(self.allocator);
        }
        var ctx = Ctx{ .list = &pending, .allocator = self.allocator };
        try self.queue.scan(&ctx, struct {
            fn cb(c: *Ctx, en: *const entry.Entry) anyerror!void {
                // The scan's buffer is freed when it returns; the payload
                // must survive in the collected copy.
                var copy = en.*;
                copy.payload = try c.allocator.dupe(u8, en.payload);
                try c.list.append(c.allocator, copy);
            }
        }.cb);
        // The queue stores borrowed entries; the fold needs the payload
        // while slotted. Re-slot each queued entry that is not already in
        // the chain (a crash after slotting but before the trim redelivers
        // it; the fold's dedup accepts it as a no-op).
        //
        // A single member only leaves several entries behind when a group
        // crashed, so the rest of that group shares one sync here as it did
        // there: the queue keeps every entry until the sync has returned.
        const policy = self.store.fsync;
        if (policy == .every and self.control.members.items.len == 1) self.store.fsync = .batched;
        const shared = self.store.fsync != policy;
        defer self.store.fsync = policy;
        var unsynced: ?[16]u8 = null;
        queue.sortBySeq(pending.items); // see `requeueSkipped`
        var done = std.ArrayListUnmanaged(entry.ScopedId).empty;
        defer done.deinit(self.allocator);
        try done.ensureTotalCapacity(self.allocator, pending.items.len);
        for (pending.items) |en| {
            // One that can not be slotted, or not yet, stays. So the fold comes
            // before the store, where it would be a record that this open and
            // every later one refuses.
            const js = self.journals.get(en.journal) orelse continue;
            // Its number is not free either.
            if (std.mem.eql(u8, &en.author, &self.member_id))
                try self.store.noteLastSeq(en.journal, en.author_seq);
            js.fold.checkAuthorSeq(&en) catch continue;
            if (js.fold.entries.contains(en.id())) {
                done.appendAssumeCapacity(en.scopedId());
                continue;
            }
            const sl = try self.slotFor(&js.fold, &en);
            js.fold.applyData(&self.control, &sl, &en) catch |err| {
                if (chain.refusalName(err) == null) return err;
                continue;
            };
            done.appendAssumeCapacity(en.scopedId());
            if (unsynced) |jid| {
                if (!std.mem.eql(u8, &jid, &en.journal)) try self.store.syncHead(jid);
            }
            try self.store.append(en.journal, &sl, &en);
            if (shared) unsynced = en.journal;
        }
        if (unsynced) |jid| try self.store.syncHead(jid);
        if (done.items.len == pending.items.len) return self.queue.clear();
        try self.queue.exchange(done.items, &.{});
    }

    // -- reads ----------------------------------------------------------------

    /// Reads an entry by id; returns false when the journal does not have
    /// it. The callback receives the slot and (when present) the entry;
    /// removed entries under `retain = none` come with a null entry.
    pub fn readById(
        self: *Node,
        journal_id: [16]u8,
        target: entry.Id,
        include_stale: bool,
        include_expired: bool,
        ctx: anytype,
        comptime on_entry: fn (@TypeOf(ctx), *const slot.Slot, ?*const entry.Entry) anyerror!void,
    ) !bool {
        const fold = self.foldOf(journal_id) orelse return false;
        requireEntries(fold);
        const info = fold.entries.get(target) orelse return false;
        const now_ms = self.now(self.io);
        if (!visible(fold, info, now_ms, include_stale, include_expired)) return false;
        return self.readRecord(journal_id, info, ctx, on_entry);
    }

    /// Which entries a read yields, beyond the slot window and the
    /// visibility flags (PRD 0001 *Read path*). A field left null does not
    /// filter, so `.{}` is the plain range read.
    ///
    /// Both are entry facts rather than slot facts, and the entry header is
    /// already in hand when the filter runs, so filtering costs one
    /// comparison per record and never a second pass.
    pub const Filter = struct {
        /// Only entries whose author is this member id.
        author: ?[16]u8 = null,
        /// Only entries of this kind (`data`, or one of the control kinds).
        kind: ?entry.Kind = null,
    };

    /// Reads slots in `[from, to]`, in chain order. `from` defaults to the
    /// journal's genesis, `to` to its head (inclusive). Walks the store in
    /// chain order (one region read per segment) instead of sorting the
    /// fold's whole entries map per call; visibility is the fold's, as
    /// before, with a single `now` sampled at the start so one range read is
    /// one consistent snapshot.
    pub fn readRange(
        self: *Node,
        journal_id: [16]u8,
        from: ?slot.Position,
        to: ?slot.Position,
        include_stale: bool,
        include_expired: bool,
        ctx: anytype,
        comptime on_entry: fn (@TypeOf(ctx), *const slot.Slot, ?*const entry.Entry) anyerror!void,
    ) !void {
        return self.readWhere(
            journal_id,
            from,
            to,
            .{},
            include_stale,
            include_expired,
            ctx,
            on_entry,
        );
    }

    /// Every entry `author` wrote to this journal, in chain order (PRD 0001
    /// *Read path*: "by author"). Same window and visibility rules as
    /// `readRange` over the whole chain.
    ///
    /// The author is the entry's, not the slot leader's: a re-slotted entry
    /// still belongs to whoever wrote it, which is the point of separating
    /// entry from slot.
    pub fn readByAuthor(
        self: *Node,
        journal_id: [16]u8,
        author: [16]u8,
        include_stale: bool,
        include_expired: bool,
        ctx: anytype,
        comptime on_entry: fn (@TypeOf(ctx), *const slot.Slot, ?*const entry.Entry) anyerror!void,
    ) !void {
        return self.readWhere(
            journal_id,
            null,
            null,
            .{ .author = author },
            include_stale,
            include_expired,
            ctx,
            on_entry,
        );
    }

    /// Every entry of `kind` in this journal, in chain order (PRD 0001 *Read
    /// path*: "by kind"). `.data` on a data journal skips that journal's own
    /// `settings`, `stale` and `checkpoint` records; a control kind reads
    /// them, which is how a host inspects what the chain did to itself
    /// without folding it again.
    pub fn readByKind(
        self: *Node,
        journal_id: [16]u8,
        kind: entry.Kind,
        include_stale: bool,
        include_expired: bool,
        ctx: anytype,
        comptime on_entry: fn (@TypeOf(ctx), *const slot.Slot, ?*const entry.Entry) anyerror!void,
    ) !void {
        return self.readWhere(
            journal_id,
            null,
            null,
            .{ .kind = kind },
            include_stale,
            include_expired,
            ctx,
            on_entry,
        );
    }

    /// `readRange` for a caller that is done with a payload when `on_entry`
    /// returns, which spares it a whole segment of memory.
    pub fn streamRange(
        self: *Node,
        journal_id: [16]u8,
        from: ?slot.Position,
        include_stale: bool,
        include_expired: bool,
        ctx: anytype,
        comptime on_entry: fn (@TypeOf(ctx), *const slot.Slot, ?*const entry.Entry) anyerror!void,
    ) !void {
        return self.walk(
            .streamFrom,
            journal_id,
            from,
            null,
            .{},
            include_stale,
            include_expired,
            ctx,
            on_entry,
        );
    }

    /// The one read walk: slot window, then `filter`, then the fold's
    /// visibility. `readRange`, `readByAuthor` and `readByKind` are all this
    /// with a different `filter`, so there is one place where "what a read
    /// hides" is decided.
    pub fn readWhere(
        self: *Node,
        journal_id: [16]u8,
        from: ?slot.Position,
        to: ?slot.Position,
        filter: Filter,
        include_stale: bool,
        include_expired: bool,
        ctx: anytype,
        comptime on_entry: fn (@TypeOf(ctx), *const slot.Slot, ?*const entry.Entry) anyerror!void,
    ) !void {
        return self.walk(
            .scanFrom,
            journal_id,
            from,
            to,
            filter,
            include_stale,
            include_expired,
            ctx,
            on_entry,
        );
    }

    fn walk(
        self: *Node,
        comptime source: enum { scanFrom, streamFrom },
        journal_id: [16]u8,
        from: ?slot.Position,
        to: ?slot.Position,
        filter: Filter,
        include_stale: bool,
        include_expired: bool,
        ctx: anytype,
        comptime on_entry: fn (@TypeOf(ctx), *const slot.Slot, ?*const entry.Entry) anyerror!void,
    ) !void {
        const fold = self.foldOf(journal_id) orelse return;
        // Appended to since the replay, with entries that can expire.
        if (fold.hidesEntries()) requireEntries(fold);
        const start = from orelse slot.Position{ .epoch = 1, .seq = 1 };
        const end = to orelse fold.head orelse return;

        const ScanCtx = struct {
            fold: *const chain.FoldState,
            start: slot.Position,
            end: slot.Position,
            now: i64,
            filter: Filter,
            include_stale: bool,
            include_expired: bool,
            all_visible: bool,
            user_ctx: @TypeOf(ctx),
        };
        var c = ScanCtx{
            .fold = fold,
            .start = start,
            .end = end,
            .now = self.now(self.io),
            .filter = filter,
            .include_stale = include_stale,
            .include_expired = include_expired,
            // Only a stamped expiry or a stale mark can hide an entry or have
            // a checkpoint remove it, and the fold remembers if it ever saw
            // one. As many entries as records means that none was skipped,
            // for a record adds one entry at most.
            .all_visible = fold.lean or (!fold.may_expire_delete and !fold.may_remove_stale and
                fold.entries.count() == self.store.recordCount(journal_id)),
            .user_ctx = ctx,
        };
        const Dispatch = struct {
            fn cb(cc: *ScanCtx, sl: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
                // A non-indexed start falls back to a full scan; the window
                // filter still applies.
                if (slot.Position.order(sl.position(), cc.start) == .lt) return;
                if (slot.Position.order(sl.position(), cc.end) == .gt) return error.EndOfRange;
                // A slot-only record is a removed entry, which is invisible
                // under every flag — the fold filter below already excludes
                // it, and without an entry its id is not derivable.
                const e = en orelse return;
                if (cc.filter.author) |a| {
                    if (!std.mem.eql(u8, &e.author, &a)) return;
                }
                if (cc.filter.kind) |k| {
                    if (e.kind != k) return;
                }
                if (!cc.all_visible) {
                    const info = cc.fold.entries.get(e.id()) orelse return;
                    if (!visible(cc.fold, info, cc.now, cc.include_stale, cc.include_expired))
                        return;
                }
                try on_entry(cc.user_ctx, sl, en);
            }
        };
        @field(store.Store, @tagName(source))(
            self.store,
            journal_id,
            start,
            &c,
            Dispatch.cb,
        ) catch |err| switch (err) {
            error.EndOfRange => {},
            else => return err,
        };
    }

    /// The control journal, or a data journal this node has folded.
    fn foldOf(self: *Node, journal_id: [16]u8) ?*chain.FoldState {
        if (std.mem.eql(u8, &journal_id, &self.control.journal_id)) {
            return &self.control;
        }
        const js = self.journals.get(journal_id) orelse return null;
        return &js.fold;
    }

    fn readRecord(
        self: *Node,
        journal_id: [16]u8,
        info: chain.EntryInfo,
        ctx: anytype,
        comptime on_entry: fn (@TypeOf(ctx), *const slot.Slot, ?*const entry.Entry) anyerror!void,
    ) !bool {
        const size = storeRecordSizeFor(info);
        const buf = try self.allocator.alloc(u8, size);
        defer self.allocator.free(buf);
        const rec = (try self.store.read(journal_id, info.position, buf)) orelse return false;
        try on_entry(ctx, &rec.slot, if (rec.entry) |*en| en else null);
        return true;
    }

    // -- follow ---------------------------------------------------------------

    /// Registers a follower: delivers every slot of `journal_id` from
    /// `cursor` (existing ones first, then new ones as they land), then
    /// keeps pushing. Follow is push-on-append in this single-threaded
    /// milestone; background delivery lands with the node loop (PRD 0003).
    pub fn follow(
        self: *Node,
        journal_id: [16]u8,
        cursor: slot.Position,
        ctx: *anyopaque,
        on_slot: *const fn (
            ctx: *anyopaque,
            journal_id: [16]u8,
            sl: *const slot.Slot,
            en: ?*const entry.Entry,
        ) void,
    ) !void {
        const Init = struct {
            jid: [16]u8,
            ctx: *anyopaque,
            on_slot: *const fn (
                ctx: *anyopaque,
                journal_id: [16]u8,
                sl: *const slot.Slot,
                en: ?*const entry.Entry,
            ) void,
        };
        var init_ctx = Init{ .jid = journal_id, .ctx = ctx, .on_slot = on_slot };
        try self.readRange(journal_id, cursor, null, true, true, &init_ctx, struct {
            fn cb(c: *Init, sl: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
                c.on_slot(c.ctx, c.jid, sl, en);
            }
        }.cb);
        try self.followers.append(self.allocator, .{
            .journal_id = journal_id,
            .next = cursor,
            .ctx = ctx,
            .on_slot = on_slot,
        });
    }

    fn notifyFollowers(
        self: *Node,
        journal_id: [16]u8,
        sl: *const slot.Slot,
        en: *const entry.Entry,
    ) void {
        for (self.followers.items) |*f| {
            if (!std.mem.eql(u8, &f.journal_id, &journal_id)) continue;
            if (slot.Position.order(sl.position(), f.next) == .lt) continue;
            f.on_slot(f.ctx, journal_id, sl, en);
            f.next = sl.position().next();
        }
    }
};

/// A caller that opened with `keep_entries = false` promised not to need
/// the table. Not an error, so that no function's error set grows by it.
fn requireEntries(fold: *const chain.FoldState) void {
    if (fold.lean) @panic("this node was opened with keep_entries = false");
}

/// The size a store record for this entry occupies after any compaction.
fn storeRecordSizeFor(info: chain.EntryInfo) usize {
    // usize arithmetic: the literals are comptime_ints, so a bare sum computes
    // in u32 (`EntryInfo.payload_len`'s type) and a header claiming a
    // payload_len near max u32 overflows it (bug
    // 2026-08-29-entry-decode-payload-len-overflow).
    return @as(usize, info.payload_len) + 8 + slot.encoded_len + entry.header_len;
}

pub fn visible(
    fold: *const chain.FoldState,
    info: chain.EntryInfo,
    now: i64,
    include_stale: bool,
    include_expired: bool,
) bool {
    const now_ms: u64 = @intCast(@max(@as(i64, 0), now));
    const grace = fold.settings.getU64(schema.keyIndex("ttl.grace_ms").?);
    return expiry.isVisible(
        info.removed,
        info.expires_at_ms,
        info.ttl_action,
        info.stale_marked,
        now_ms,
        grace,
        include_stale,
        include_expired,
    );
}

/// Loads this member's Ed25519 key from `member.key` (the raw 64-byte
/// secret key). `init` writes it; a fresh directory without one cannot open
/// (there is nothing to fold yet — run `coppiz init` first). Public for the
/// wire client, which reads the key while the serving node holds the
/// directory lock.
pub fn loadMemberKeyPublic(
    _: std.mem.Allocator,
    io: std.Io,
    data_dir: std.Io.Dir,
) !crypto.sign.Ed25519.KeyPair {
    const file = try data_dir.openFile(io, "member.key", .{});
    defer file.close(io);
    var buf: [64]u8 = undefined;
    const n = try file.readPositionalAll(io, &buf, 0);
    if (n != buf.len) return error.TruncatedKey;
    const sk = try crypto.sign.Ed25519.SecretKey.fromBytes(buf);
    return signing.pairFromSecretKey(sk);
}

fn loadMemberKey(
    allocator: std.mem.Allocator,
    io: std.Io,
    data_dir: std.Io.Dir,
) !crypto.sign.Ed25519.KeyPair {
    return loadMemberKeyPublic(allocator, io, data_dir);
}

/// Owner-only mode for `member.key`. `default_file` is 0o666 masked by
/// umask, which would leave the secret group- and world-readable.
const member_key_perm: std.Io.File.Permissions = .fromMode(0o600);

/// Whether the data directory already carries a member key - the marker
/// that it has an identity `init` must not replace.
fn memberKeyExists(io: std.Io, data_dir: std.Io.Dir) !bool {
    const file = data_dir.openFile(io, "member.key", .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    file.close(io);
    return true;
}

/// Writes a fresh member key to `member.key`. Used by `init`.
pub fn writeMemberKey(
    _: std.mem.Allocator,
    io: std.Io,
    data_dir: std.Io.Dir,
    keypair: crypto.sign.Ed25519.KeyPair,
) !void {
    const file = data_dir.createFile(io, "member.key", .{
        .read = true,
        .truncate = false,
        .permissions = member_key_perm,
    }) catch |err| blk: {
        if (err != error.PathAlreadyExists) return err;
        break :blk try data_dir.openFile(io, "member.key", .{ .mode = .read_write });
    };
    defer file.close(io);
    try file.setPermissions(io, member_key_perm);
    const bytes = keypair.secret_key.toBytes();
    try file.writePositionalAll(io, &bytes, 0);
    try file.sync(io);
}

/// Bootstraps a cluster: writes the member key and the genesis entry
/// (control journal, epoch 1, founder = this member), then optionally a
/// first data journal. Refuses invalid initial settings before writing
/// anything (PRD 0004 G6), and refuses a directory that has already been
/// bootstrapped with `already_initialized` (bug
/// 2026-08-29-init-overwrites-member-key).
///
/// Takes ownership of `data_dir` on every path: once the store is open it
/// closes the handle, and the refusals before that close it themselves. A
/// caller must not close it (bug 2026-08-29-init-data-dir-double-close).
pub fn init(
    allocator: std.mem.Allocator,
    io: std.Io,
    data_dir: std.Io.Dir,
    initial: []const validate.Change,
    first_journal: ?[]const u8,
    now: *const fn (std.Io) i64,
) !void {
    // Until `Store.open` is *called* the handle is this function's; from the
    // call on, the store owns it - `st.deinit()` closes it on success and
    // `Store.open` closes it on every refusal - so the flag disarms the
    // errdefer rather than closing the same descriptor twice.
    var dir_owned = true;
    errdefer if (dir_owned) data_dir.close(io);

    // Validate the whole-state first: nothing is written until the genesis
    // would fold to a valid state (G6 writes no chain on refusal).
    var probe = try schema.SettingsState.initDefaults(allocator);
    defer probe.deinit();
    try settings_fold.applyGenesis(&probe, initial);

    // A directory that already has a member key has an identity: overwriting
    // it changes this member's derived id, so it is no longer the member its
    // own control fold records, and nothing can restore the old key.
    if (try memberKeyExists(io, data_dir)) return error.AlreadyInitialized;

    dir_owned = false;
    const st = try store.Store.open(allocator, io, data_dir, .{});
    defer st.deinit();
    // A key-less directory can still hold journals (a key removed by hand, a
    // partially rolled-back init): a second genesis would put two control
    // chains in one store, and `foldAll` picks whichever it finds first.
    if (st.journalCount() != 0) return error.AlreadyInitialized;

    var keypair = signing.generatePair(io);
    try writeMemberKey(allocator, io, data_dir, keypair);
    const member_id = chain.deriveMemberId(keypair.public_key.toBytes());

    var control_id: [16]u8 = undefined;
    io.random(&control_id);

    const g_payload_len = chain.genesisPayloadLen(.{
        .founder_key = keypair.public_key.toBytes(),
        .changes = initial,
    });
    const payload = try allocator.alloc(u8, g_payload_len);
    defer allocator.free(payload);
    chain.encodeGenesisPayload(
        .{ .founder_key = keypair.public_key.toBytes(), .changes = initial },
        payload,
    ) catch |e| return e;

    var en = entry.Entry{
        .kind = .genesis,
        .journal = control_id,
        .author = member_id,
        .author_seq = 1,
        .author_ts_ms = @intCast(@max(@as(i64, 0), now(io))),
        .ttl_ms = 0,
        .payload_hash = entry.payloadHash(payload),
        .payload_len = @intCast(payload.len),
        .payload_omitted = false,
        .signature = undefined,
        .payload = payload,
    };
    en.signature = (try entry.sign(keypair, &en)).toBytes();
    var sl = slot.Slot{
        .epoch = 1,
        .seq = 1,
        .slot_ts_ms = @intCast(@max(@as(i64, 0), now(io))),
        .entry_hash = entry.entryHash(&en),
        .prev_slot_hash = slot.genesis_prev,
        .leader = member_id,
        .signature = undefined,
    };
    sl.signature = (try slot.sign(keypair, &sl)).toBytes();

    try st.createJournal(control_id, entry.entryHash(&en));
    try st.append(control_id, &sl, &en);

    if (first_journal) |name| {
        var journal_id: [16]u8 = undefined;
        io.random(&journal_id);
        const cj_payload = try allocator.alloc(
            u8,
            chain.createJournalPayloadLen(.{
                .journal_id = journal_id,
                .name = name,
                .changes = &.{},
            }),
        );
        defer allocator.free(cj_payload);
        chain.encodeCreateJournalPayload(
            .{ .journal_id = journal_id, .name = name, .changes = &.{} },
            cj_payload,
        ) catch |e| return e;
        var cj_en = entry.Entry{
            .kind = .create_journal,
            .journal = control_id,
            .author = member_id,
            .author_seq = 2,
            .author_ts_ms = @intCast(@max(@as(i64, 0), now(io))),
            .ttl_ms = 0,
            .payload_hash = entry.payloadHash(cj_payload),
            .payload_len = @intCast(cj_payload.len),
            .payload_omitted = false,
            .signature = undefined,
            .payload = cj_payload,
        };
        cj_en.signature = (try entry.sign(keypair, &cj_en)).toBytes();
        var cj_sl = slot.Slot{
            .epoch = 1,
            .seq = 2,
            .slot_ts_ms = @intCast(@max(@as(i64, 0), now(io))),
            .entry_hash = entry.entryHash(&cj_en),
            .prev_slot_hash = slot.slotHash(&sl),
            .leader = member_id,
            .signature = undefined,
        };
        cj_sl.signature = (try slot.sign(keypair, &cj_sl)).toBytes();
        try st.append(control_id, &cj_sl, &cj_en);
        try st.createJournal(journal_id, entry.entryHash(&en));
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const test_alloc = std.testing.allocator;
const tio = std.testing.io;

var test_now: i64 = 1_700_000_000_000;

fn fakeClock(_: std.Io) i64 {
    return test_now;
}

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

    fn deinit(self: *TestEnv) void {
        self.tmp.cleanup();
    }
};

fn openNode(env: *TestEnv) !*Node {
    return Node.open(test_alloc, tio, try env.dataDir(), .{ .now = &fakeClock });
}

test "member.key is created owner-readable only" {
    var env = TestEnv.init();
    defer env.deinit();
    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }
    const file = try env.tmp.dir.openFile(tio, "data/member.key", .{});
    defer file.close(tio);
    const st = try file.stat(tio);
    try std.testing.expectEqual(
        @as(std.posix.mode_t, 0o600),
        st.permissions.toMode() & 0o777,
    );
}

test "init, append, read, head, reopen (the single-member journal)" {
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;

    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }

    const main_id = "main".*;
    _ = main_id;

    const jid = blk: {
        var node = try openNode(&env);
        defer node.deinit();
        const j = node.journalIdByName("main").?;
        try std.testing.expect(!std.mem.eql(u8, &j, &@as([16]u8, @splat(0))));

        const id1 = try node.append(j, "hello", 0);
        try std.testing.expectEqual(@as(u64, 1), id1.author_seq);
        const id2 = try node.append(j, "world", 0);
        try std.testing.expectEqual(@as(u64, 2), id2.author_seq);
        try std.testing.expectEqual(@as(?slot.Position, .{ .epoch = 1, .seq = 2 }), node.head(j));

        var seen: usize = 0;
        _ = try node.readById(j, id1, false, false, &seen, struct {
            fn cb(c: *usize, _: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
                try std.testing.expectEqualStrings("hello", en.?.payload);
                c.* += 1;
            }
        }.cb);
        try std.testing.expectEqual(@as(usize, 1), seen);
        break :blk j;
    };

    // A reopen folds the same state from the store.
    var node2 = try openNode(&env);
    defer node2.deinit();
    try std.testing.expectEqual(@as(?slot.Position, .{ .epoch = 1, .seq = 2 }), node2.head(jid));
    var seen2: usize = 0;
    try node2.readRange(jid, null, null, true, true, &seen2, struct {
        fn cb(c: *usize, _: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {
            c.* += 1;
        }
    }.cb);
    try std.testing.expectEqual(@as(usize, 2), seen2);
}

test "Node.createJournal creates and registers a journal" {
    // The dead-API regression: createJournal's body had a field-access
    // compile error (group_id.entry_hash on a [32]u8) that no gate
    // analyzed; this call forces the body through analysis and checks the
    // journal lands in the registry and survives reopen.
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;

    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }
    const jid = blk: {
        var node = try openNode(&env);
        defer node.deinit();
        const id = try node.createJournal("side", &.{});
        try std.testing.expect(!std.mem.eql(u8, &id, &@as([16]u8, @splat(0))));
        try std.testing.expect(node.journalIdByName("side") != null);
        break :blk id;
    };

    var node2 = try openNode(&env);
    defer node2.deinit();
    const side = node2.journalIdByName("side").?;
    try std.testing.expectEqualSlices(u8, &jid, &side);
}

test "follow delivers existing slots from the cursor, then pushes new ones" {
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;

    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }
    var node = try openNode(&env);
    defer node.deinit();
    const jid = node.journalIdByName("main").?;
    _ = try node.append(jid, "one", 0);
    _ = try node.append(jid, "two", 0);

    // Follow from the genesis: the two existing slots are delivered first.
    var delivered = std.ArrayListUnmanaged([]const u8).empty;
    defer delivered.deinit(test_alloc);
    try node.follow(jid, .{ .epoch = 1, .seq = 1 }, &delivered, struct {
        fn on(ctx: *anyopaque, _: [16]u8, _: *const slot.Slot, en: ?*const entry.Entry) void {
            const list: *std.ArrayListUnmanaged([]const u8) = @ptrCast(@alignCast(ctx));
            if (en) |e| list.append(test_alloc, e.payload) catch {};
        }
    }.on);
    try std.testing.expectEqual(@as(usize, 2), delivered.items.len);

    // A new append pushes to the follower.
    _ = try node.append(jid, "three", 0);
    try std.testing.expectEqual(@as(usize, 3), delivered.items.len);
    try std.testing.expectEqualStrings("three", delivered.items[2]);
}

test "settings change live and fold identically across reopen" {
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;

    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }
    var node = try openNode(&env);
    const jid = node.journalIdByName("main").?;

    const ttl_default = schema.keyIndex("ttl.default_ms").?;
    const changes = [_]validate.Change{.{ .key = ttl_default, .value = .{ .u64 = 5000 } }};
    try node.changeSettings(jid, &changes);
    try std.testing.expectEqual(
        @as(u64, 5000),
        node.journalSettings(jid).?.getU64(ttl_default),
    );

    const before = try node.control.hash(test_alloc);
    node.deinit();

    var node2 = try openNode(&env);
    defer node2.deinit();
    try std.testing.expectEqual(
        @as(u64, 5000),
        node2.journalSettings(jid).?.getU64(ttl_default),
    );
    try std.testing.expectEqualSlices(u8, &before, &(try node2.control.hash(test_alloc)));
}

test "a journal the chain names but the store lost is refused, not unwrapped" {
    // Bug 2026-08-31-change-settings-unwraps-a-missing-journal: a name
    // resolves through the folded registry (`control.journals`) while the
    // fold map is built from the store's directories, so the two can name
    // different sets - `init` and `createJournal` append the
    // `create_journal` control record before creating the directory, and
    // `applyReplicated` folds it before `ensureJournalDir`. `changeSettings`
    // was the one method that unwrapped the lookup instead of refusing, so
    // it aborted the process where `append` and `markStale` return
    // `UnknownJournal`.
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;

    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }
    const jid = blk: {
        const node = try openNode(&env);
        defer node.deinit();
        break :blk node.journalIdByName("main").?;
    };

    // The store loses the journal's directory; the control chain still names
    // it. This is the shape a crash in the create window leaves behind, and
    // the reopen is clean because discovery enumerates directories.
    const dir_path = try std.fmt.allocPrint(test_alloc, "data/{x}", .{jid});
    defer test_alloc.free(dir_path);
    try env.tmp.dir.deleteTree(tio, dir_path);

    const node = try openNode(&env);
    defer node.deinit();
    try std.testing.expect(node.journalIdByName("main") != null);
    try std.testing.expectError(error.UnknownJournal, node.append(jid, "x", 0));

    const ttl_default = schema.keyIndex("ttl.default_ms").?;
    const changes = [_]validate.Change{.{ .key = ttl_default, .value = .{ .u64 = 5000 } }};
    try std.testing.expectError(error.UnknownJournal, node.changeSettings(jid, &changes));
}

test "reads filter by author and by kind (PRD 0001 read path)" {
    // PRD 0001 *Read path* lists what the read API exposes: "by slot range
    // within an epoch, by entry id, by author, by kind, from a cursor with
    // follow". The range, the id and the cursor shipped with the core;
    // `readByAuthor` and `readByKind` did not exist, so the PRD named an API
    // the tree did not have. Both are entry facts the scan already holds, so
    // they are one comparison inside the existing walk rather than a
    // second pass.
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;

    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }
    var node = try openNode(&env);
    defer node.deinit();
    const jid = node.journalIdByName("main").?;

    _ = try node.append(jid, "one", 0);
    _ = try node.append(jid, "two", 0);
    // A journal-scoped settings entry lands in this journal's own chain, so
    // the data journal holds two kinds.
    const ttl_default = schema.keyIndex("ttl.default_ms").?;
    const changes = [_]validate.Change{.{ .key = ttl_default, .value = .{ .u64 = 5000 } }};
    try node.changeSettings(jid, &changes);

    const Count = struct {
        n: usize = 0,
        fn cb(c: *@This(), _: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {
            c.n += 1;
        }
    };

    // The unfiltered read is the baseline: three records in the chain.
    var all = Count{};
    try node.readRange(jid, null, null, false, false, &all, Count.cb);
    try std.testing.expectEqual(@as(usize, 3), all.n);

    // By kind, both ways round: the data entries without the settings
    // record, and the settings record without the data entries.
    var data_only = Count{};
    try node.readByKind(jid, .data, false, false, &data_only, Count.cb);
    try std.testing.expectEqual(@as(usize, 2), data_only.n);
    var settings_only = Count{};
    try node.readByKind(jid, .settings, false, false, &settings_only, Count.cb);
    try std.testing.expectEqual(@as(usize, 1), settings_only.n);
    // A kind this journal never carries yields nothing rather than
    // everything - the filter is applied, not ignored when it matches no
    // record.
    var none_of_kind = Count{};
    try node.readByKind(jid, .join, false, false, &none_of_kind, Count.cb);
    try std.testing.expectEqual(@as(usize, 0), none_of_kind.n);

    // By author. A single-member journal has one author, so the two sides
    // that matter are "this member" (everything) and "some other member"
    // (nothing); the negative half is what shows the comparison runs.
    var mine = Count{};
    try node.readByAuthor(jid, node.id(), false, false, &mine, Count.cb);
    try std.testing.expectEqual(@as(usize, 3), mine.n);
    var stranger = Count{};
    try node.readByAuthor(jid, @as([16]u8, @splat(0xAA)), false, false, &stranger, Count.cb);
    try std.testing.expectEqual(@as(usize, 0), stranger.n);

    // The control journal is read the same way: its genesis is one record of
    // kind `genesis`, whatever else the chain has accumulated.
    var genesis_count = Count{};
    try node.readByKind(
        node.control.journal_id,
        .genesis,
        false,
        false,
        &genesis_count,
        Count.cb,
    );
    try std.testing.expectEqual(@as(usize, 1), genesis_count.n);
}

test "stale marks hide the entry from default reads; include_stale shows it (G5, G7)" {
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;

    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }
    var node = try openNode(&env);
    defer node.deinit();
    const jid = node.journalIdByName("main").?;

    // With stale.enforce = off (the default), a stale mark is refused.
    const id = try node.append(jid, "to be marked", 0);
    try std.testing.expectError(error.StalenessDisabled, node.markStale(jid, id));

    const stale_enforce = schema.keyIndex("stale.enforce").?;
    const changes = [_]validate.Change{
        .{
            .key = stale_enforce,
            .value = .{ .enum_value = schema.enumValue(stale_enforce, "author").? },
        },
    };
    try node.changeSettings(jid, &changes);
    _ = try node.markStale(jid, id);

    var default_seen: usize = 0;
    _ = try node.readById(jid, id, false, false, &default_seen, struct {
        fn cb(c: *usize, _: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {
            c.* += 1;
        }
    }.cb);
    try std.testing.expectEqual(@as(usize, 0), default_seen);

    var with_stale: usize = 0;
    _ = try node.readById(jid, id, true, false, &with_stale, struct {
        fn cb(c: *usize, _: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
            try std.testing.expectEqualStrings("to be marked", en.?.payload);
            c.* += 1;
        }
    }.cb);
    try std.testing.expectEqual(@as(usize, 1), with_stale);
}

test "checkpoint removes expired entries and compaction keeps the chain verifiable" {
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;

    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }
    const s = blk: {
        var node = try openNode(&env);
        defer node.deinit();
        const j = node.journalIdByName("main").?;
        const enforce = schema.keyIndex("ttl.enforce").?;
        const ttl_default = schema.keyIndex("ttl.default_ms").?;
        const ttl_action = schema.keyIndex("ttl.action").?;
        const changes = [_]validate.Change{
            .{ .key = enforce, .value = .{ .enum_value = schema.enumValue(enforce, "all").? } },
            .{ .key = ttl_default, .value = .{ .u64 = 1000 } },
            .{
                .key = ttl_action,
                .value = .{ .enum_value = schema.enumValue(ttl_action, "delete").? },
            },
        };
        // Everything happens on one timeline: the settings entry (t=2000)
        // sets the chain's clock, so later slots are stamped from there.
        test_now = 2_000;
        try node.changeSettings(j, &changes);

        // "expiring" is slotted at t=2000 and expires at 3000.
        const expiring = try node.append(j, "expiring", 0);

        // An empty removal set emits no checkpoint (G7): at t=2500 nothing
        // has expired (the checkpoint would stamp 2500), so the head does
        // not move.
        test_now = 2_500;
        try node.checkpoint(j);
        try std.testing.expectEqual(@as(?slot.Position, .{ .epoch = 1, .seq = 2 }), node.head(j));

        // "staying" is slotted at t=3500 and expires at 4500, after the
        // checkpoint that removes "expiring".
        test_now = 3_500;
        _ = try node.append(j, "staying", 0);
        const staying = entry.Id{ .author = node.member_id, .author_seq = 3 };

        // Past "expiring"'s instant: the checkpoint removes and compacts.
        test_now = 4_000;
        try node.checkpoint(j);
        const info = node.journals.get(j).?.fold.entries.get(expiring).?;
        try std.testing.expect(info.removed);
        // The live entry is untouched by the checkpoint.
        const staying_info = node.journals.get(j).?.fold.entries.get(staying).?;
        try std.testing.expect(!staying_info.removed);

        // The store now holds a header-only record for the removed entry.
        var buf: [512]u8 = undefined;
        const rec = (try node.store.read(j, info.position, &buf)).?;
        const removed_en = rec.entry.?;
        try std.testing.expect(removed_en.payload_omitted);
        try std.testing.expectEqual(@as(usize, 0), removed_en.payload.len);
        try std.testing.expectEqual(@as(u32, 8), removed_en.payload_len);
        // The chain verifies and the fold state is stable across a reopen.
        const fold_hash = try node.journals.get(j).?.fold.hash(test_alloc);
        break :blk .{ .jid = j, .expiring = expiring, .fold_hash = fold_hash };
    };

    var node2 = try openNode(&env);
    defer node2.deinit();
    const info2 = node2.journals.get(s.jid).?.fold.entries.get(s.expiring).?;
    try std.testing.expect(info2.removed);
    const fold_hash2 = try node2.journals.get(s.jid).?.fold.hash(test_alloc);
    try std.testing.expectEqualSlices(u8, &s.fold_hash, &fold_hash2);
}

fn tickingClock(_: std.Io) i64 {
    test_now += 1;
    return test_now;
}

test "a checkpoint reads the host's clock for its entry and then for its slot" {
    // A clock can move on every call, as a simulator's does, and its values
    // end up in the chain. One call more or less would change them all.
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;
    try init(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock);
    const node = try openNode(&env);
    defer node.deinit();
    const jid = node.journalIdByName("main").?;
    const enforce = expiry.k_ttl_enforce;
    try node.changeSettings(jid, &.{
        .{
            .key = enforce,
            .value = .{ .enum_value = schema.enumValue(enforce, "per_entry").? },
        },
        .{
            .key = expiry.k_ttl_action,
            .value = .{ .enum_value = schema.enumValue(expiry.k_ttl_action, "delete").? },
        },
    });
    _ = try node.append(jid, "expires", 10);
    node.now = &tickingClock;

    var before = test_now;
    try std.testing.expect(try node.checkpointForBroadcast(jid) == null);
    try std.testing.expectEqual(before + 2, test_now);

    test_now += 100;
    before = test_now;
    const done = (try node.checkpointForBroadcast(jid)).?;
    defer test_alloc.free(done.en.payload);
    try std.testing.expectEqual(before + 2, test_now);
    try std.testing.expectEqual(@as(u64, @intCast(before + 1)), done.en.author_ts_ms);
    try std.testing.expectEqual(@as(u64, @intCast(before + 2)), done.sl.slot_ts_ms);
}

test "an entry stamped delete is still removable after ttl.enforce goes back to off" {
    // Bug 2026-08-30-removal-guard-reads-live-settings: the fast path that
    // skips the removal-set computation read ttl.enforce from the current
    // settings, while removalSet decides from the expires_at/ttl_action
    // stamped on each entry when it was slotted. Turning enforcement off
    // after an entry was stamped therefore made that entry permanently
    // expired-but-never-removed: hidden from every default read, its bytes
    // never reclaimed, and no checkpoint ever emitted for the journal.
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;
    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }
    var node = try openNode(&env);
    defer node.deinit();
    const j = node.journalIdByName("main").?;
    const enforce = schema.keyIndex("ttl.enforce").?;
    const ttl_default = schema.keyIndex("ttl.default_ms").?;
    const ttl_action = schema.keyIndex("ttl.action").?;

    test_now = 2_000;
    try node.changeSettings(j, &[_]validate.Change{
        .{ .key = enforce, .value = .{ .enum_value = schema.enumValue(enforce, "all").? } },
        .{ .key = ttl_default, .value = .{ .u64 = 1000 } },
        .{
            .key = ttl_action,
            .value = .{ .enum_value = schema.enumValue(ttl_action, "delete").? },
        },
    });
    // Stamped at t=2000 with expires_at = 3000 and ttl_action = delete.
    const expiring = try node.append(j, "expiring", 0);

    // The operator turns enforcement off. The entry's stamp does not move:
    // reads still hide it as expired.
    test_now = 2_500;
    try node.changeSettings(j, &[_]validate.Change{
        .{ .key = enforce, .value = .{ .enum_value = schema.enumValue(enforce, "off").? } },
    });

    test_now = 4_000;
    const before = node.head(j).?;
    try node.checkpoint(j);
    const info = node.journals.get(j).?.fold.entries.get(expiring).?;
    try std.testing.expect(info.removed);
    try std.testing.expect(slot.Position.order(node.head(j).?, before) == .gt);

    // And the fast path still holds for a journal that never had a TTL: no
    // stamp can be acted on, so no checkpoint is emitted.
    const other = try node.createJournal("plain", &.{});
    _ = try node.append(other, "kept", 0);
    const other_head = node.head(other).?;
    test_now = 5_000;
    try node.checkpoint(other);
    try std.testing.expectEqual(other_head, node.head(other).?);
}

test "a frozen journal refuses appends and keeps serving reads (RFC 0019)" {
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;
    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }
    const allow_append = schema.keyIndex("journal.allow_append").?;
    {
        var node = try openNode(&env);
        defer node.deinit();
        const j = node.journalIdByName("main").?;
        _ = try node.append(j, "before the freeze", 0);
        const head_before = node.head(j).?;

        try node.changeSettings(j, &[_]validate.Change{
            .{ .key = allow_append, .value = .{ .boolean = false } },
        });

        // Refused before the queue and the store are touched: this path
        // writes the record before folding, so the fold's refusal alone
        // would leave the segment ahead of the fold.
        try std.testing.expectError(error.JournalFrozen, node.append(j, "after", 0));
        try std.testing.expectEqual(
            @as(?slot.Position, .{ .epoch = 1, .seq = head_before.seq + 1 }),
            node.head(j),
        );

        // Reads are unaffected: freezing stops writing, not reading. The
        // range also carries the journal-scoped `settings` record that did
        // the freezing - it lives in this journal's own chain (PRD 0004) -
        // so only the data entries are counted.
        var seen: usize = 0;
        try node.readRange(j, null, null, false, false, &seen, struct {
            fn on(
                c: *usize,
                _: *const slot.Slot,
                en: ?*const entry.Entry,
            ) anyerror!void {
                const e = en orelse return;
                if (e.kind != .data) return;
                try std.testing.expectEqualStrings("before the freeze", e.payload);
                c.* += 1;
            }
        }.on);
        try std.testing.expectEqual(@as(usize, 1), seen);
    }

    // The freeze is chain state, so it survives a reopen, and unfreezing is
    // an ordinary settings change.
    {
        var node = try openNode(&env);
        defer node.deinit();
        const j = node.journalIdByName("main").?;
        try std.testing.expect(!node.journals.get(j).?.fold.settings.getBool(allow_append));
        try std.testing.expectError(error.JournalFrozen, node.append(j, "still frozen", 0));

        try node.changeSettings(j, &[_]validate.Change{
            .{ .key = allow_append, .value = .{ .boolean = true } },
        });
        _ = try node.append(j, "thawed", 0);
    }
}

test "a checkpoint only ever removes data, and the journal opens after it" {
    // A mark, a settings entry or a checkpoint can be marked stale like any
    // entry. A checkpoint then dropped its payload, or all of it, and the
    // journal could never be opened again: the fold needs what these say.
    // With `ttl.retain = none` marking plain data was enough, because the
    // mark itself then names an entry that is no longer there.
    const key = struct {
        fn of(comptime name: []const u8) u16 {
            return schema.keyIndex(name).?;
        }
        fn choice(comptime name: []const u8, value: []const u8) validate.Change {
            const k = of(name);
            return .{ .key = k, .value = .{ .enum_value = schema.enumValue(k, value).? } };
        }
    };
    for ([_][]const u8{ "header", "none" }) |retain| {
        var env = TestEnv.init();
        defer env.deinit();
        test_now = 1_700_000_000_000;
        try init(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock);
        var kept: entry.Id = undefined;
        const author = blk: {
            var node = try openNode(&env);
            defer node.deinit();
            const j = node.journalIdByName("main").?;
            try node.changeSettings(j, &.{
                key.choice("stale.enforce", "author"),
                key.choice("stale.cleanup", "delete"),
                key.choice("ttl.retain", retain),
            });
            const gone = try node.append(j, "marked", 0);
            kept = try node.append(j, "kept", 0);
            const fold = &node.journals.get(j).?.fold;
            try node.changeSettings(j, &.{
                .{ .key = key.of("journal.max_entry_bytes"), .value = .{ .u64 = 100 } },
            });
            const setting = entry.Id{
                .author = node.member_id,
                .author_seq = node.nextAuthorSeq(fold) - 1,
            };
            try node.markStale(j, gone);
            const mark = entry.Id{ .author = setting.author, .author_seq = setting.author_seq + 1 };
            try node.markStale(j, mark);
            try node.markStale(j, setting);
            test_now += 1000;
            try node.checkpoint(j);
            try std.testing.expect(fold.entries.get(gone).?.removed);
            try std.testing.expect(!fold.entries.get(mark).?.removed);
            try std.testing.expect(!fold.entries.get(setting).?.removed);
            break :blk node.member_id;
        };
        for (0..2) |_| {
            var node = try openNode(&env);
            defer node.deinit();
            const j = node.journalIdByName("main").?;
            const fold = &node.journals.get(j).?.fold;
            try std.testing.expect(fold.entries.contains(kept));
            try std.testing.expectEqual(
                @as(u64, 100),
                fold.settings.getU64(key.of("journal.max_entry_bytes")),
            );
            // A new mark for something nobody ever wrote is still refused.
            try std.testing.expectError(
                error.UnknownTarget,
                node.markStale(j, .{ .author = author, .author_seq = 999 }),
            );
            _ = try node.append(j, "more", 0);
        }
    }
}

const initJournal = init;

/// A single member's journal as a power loss during its last group leaves it:
/// the queue synced with the whole group, the segment not yet.
const Outage = struct {
    env: TestEnv,
    path: [64]u8 = undefined,
    path_len: usize = 0,
    bytes: []u8,
    /// Where the group starts in the segment.
    start: usize,
    /// Where the last record before it starts.
    before: usize,
    group: usize,

    fn init(count: usize, size: usize) !Outage {
        var self = Outage{ .env = .init(), .bytes = &.{}, .start = 0, .before = 0, .group = count };
        errdefer self.env.deinit();
        test_now = 1_700_000_000_000;
        try init_(&self.env);
        const node = try openNode(&self.env);
        defer node.deinit();
        const j = node.journalIdByName("main").?;
        _ = try node.append(j, "acknowledged", 0);
        const seg = &node.store.journals.get(j).?.segments.items[0];
        self.before = segment.header_len + @as(usize, @intCast(seg.records_len));
        _ = try node.append(j, "acknowledged last", 0);
        self.start = segment.header_len + @as(usize, @intCast(seg.records_len));
        const payload = try test_alloc.alloc(u8, size);
        defer test_alloc.free(payload);
        @memset(payload, 'g');
        const payloads = try test_alloc.alloc([]const u8, count);
        defer test_alloc.free(payloads);
        @memset(payloads, payload);
        const ids = try test_alloc.alloc(entry.Id, count);
        defer test_alloc.free(ids);
        try node.appendGroup(j, payloads, ids);
        const end = segment.header_len + @as(usize, @intCast(seg.records_len));
        self.bytes = try test_alloc.alloc(u8, end);
        errdefer test_alloc.free(self.bytes);
        _ = try seg.file.readPositionalAll(tio, self.bytes, 0);
        const name = try std.fmt.bufPrint(&self.path, "data/{x}/seg-00000001", .{j});
        self.path_len = name.len;
        return self;
    }

    fn init_(env: *TestEnv) !void {
        try initJournal(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock);
    }

    fn deinit(self: *Outage) void {
        test_alloc.free(self.bytes);
        self.env.deinit();
    }

    /// Puts the segment and the queue back, with these holes.
    fn put(self: *Outage, holes: []const [2]usize) !void {
        const file = try self.env.tmp.dir.createFile(tio, self.path[0..self.path_len], .{});
        defer file.close(tio);
        try file.writePositionalAll(tio, self.bytes, 0);
        for (holes) |hole| {
            const zeros: [4096]u8 = @splat(0);
            try file.writePositionalAll(tio, zeros[0 .. hole[1] - hole[0]], hole[0]);
        }
        const dir = try self.env.dataDir();
        defer dir.close(tio);
        var q = try queue.Queue.open(test_alloc, tio, dir, 1 << 30, .never);
        defer q.deinit();
        try q.clear();
        var off = self.start;
        while (off < self.bytes.len) {
            const rec = try segment.decodeRecord(self.bytes[off..]);
            try q.append(&rec.entry.?);
            off += rec.next_offset;
        }
    }

    fn expectAll(self: *Outage) !void {
        for (0..2) |_| {
            // The state is made by hand, so nothing has to reach the disk.
            const node = try Node.open(test_alloc, tio, try self.env.dataDir(), .{
                .now = &fakeClock,
                .fsync = .never,
            });
            defer node.deinit();
            var seen: usize = 0;
            const j = node.journalIdByName("main").?;
            try node.readRange(j, null, null, true, true, &seen, struct {
                fn cb(n: *usize, _: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
                    if (en.?.kind == .data) n.* += 1;
                }
            }.cb);
            try std.testing.expectEqual(2 + self.group, seen);
        }
    }
};

test "a hole that a power loss left in an unsynced group is filled from the queue" {
    // One sync covers the group, and until it returns the disk may have any
    // of its pages. The open took a record behind a hole for proof of damage
    // and refused, with every entry of the group safe in the queue.
    var outage = try Outage.init(9, 700);
    defer outage.deinit();
    const size = 512;
    const count = (outage.bytes.len - outage.start + size - 1) / size;
    for (0..count) |a| {
        for (a..count) |b| {
            if (b != a and (a * 7 + b) % 5 != 0) continue; // a fifth of the pairs
            var holes: [2][2]usize = undefined;
            for (&holes, [_]usize{ a, b }) |*hole, i| {
                const from = outage.start + i * size;
                hole.* = .{ from, @min(from + size, outage.bytes.len) };
            }
            try outage.put(&holes);
            try outage.expectAll();
        }
    }
}

test "a gap that a power loss left in the queue ends a group there" {
    var outage = try Outage.init(6, 700);
    defer outage.deinit();
    const record = 700 + queue.record_head_len;
    for ([_]bool{ false, true }) |joined| for ([_]usize{ 0, 1, 4 }) |whole| {
        try outage.put(&.{});
        const dir = try outage.env.dataDir();
        defer dir.close(tio);
        // The group is synced in the queue before the segment sees any of it.
        const seg = try dir.openFile(tio, outage.path["data/".len..outage.path_len], .{
            .mode = .read_write,
        });
        defer seg.close(tio);
        try seg.setLength(tio, outage.start);
        const file = try dir.openFile(tio, "unslotted.queue", .{ .mode = .read_write });
        defer file.close(tio);
        const kept = try test_alloc.alloc(u8, @intCast(try file.length(tio)));
        defer test_alloc.free(kept);
        _ = try file.readPositionalAll(tio, kept, 0);
        if (joined) {
            try file.setLength(tio, queue.header_len);
            const node = try openNode(&outage.env);
            defer node.deinit();
            try joinSomebody(node);
        }
        try file.writePositionalAll(tio, kept, 0);
        const gap: [512]u8 = @splat(0);
        try file.writePositionalAll(tio, &gap, queue.header_len + whole * record + 100);
        if (joined) {
            // Here the queue may be all that is left of an acknowledged entry.
            try std.testing.expectError(error.Corrupt, openNode(&outage.env));
            try std.testing.expectEqual(kept.len, try file.length(tio));
            break;
        }
        const node = try openNode(&outage.env);
        defer node.deinit();
        const j = node.journalIdByName("main").?;
        try std.testing.expectEqual(2 + whole, node.head(j).?.seq);
        try std.testing.expectEqual(0, node.queue.queued_bytes);
    };
}

fn joinSomebody(node: *Node) !void {
    const pair = try crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(7));
    const payload = membership.JoinPayload{
        .member_id = chain.deriveMemberId(pair.public_key.toBytes()),
        .public_key = pair.public_key.toBytes(),
        .address = "127.0.0.1:1",
    };
    var buf: [128]u8 = undefined;
    const bytes = buf[0..membership.joinPayloadLen(payload)];
    membership.encodeJoinPayload(payload, bytes);
    try node.appendControl(.join, bytes, &node.control);
}

test "repairing a hole does not make the open miss the other journals" {
    var outage = try Outage.init(4, 700);
    defer outage.deinit();
    var ids: [12][16]u8 = undefined;
    {
        const node = try openNode(&outage.env);
        defer node.deinit();
        for (&ids, 0..) |*id, i| {
            var name: [8]u8 = undefined;
            id.* = try node.createJournal(try std.fmt.bufPrint(&name, "more{d}", .{i}), &.{});
        }
    }
    try outage.put(&.{.{ outage.start + 512, outage.start + 1024 }});
    const node = try openNode(&outage.env);
    defer node.deinit();
    for (ids) |id| try std.testing.expect(node.journals.contains(id));
    try std.testing.expectEqual(@as(usize, 13), node.journals.count());
}

test "a hole is not repaired in a journal that another member may hold" {
    // Slotting the queue again signs new slots. A second member, even one
    // that has left, may have the old ones for the same positions.
    var outage = try Outage.init(4, 700);
    defer outage.deinit();
    const holes = [_][2]usize{.{ outage.start + 512, outage.start + 1024 }};
    {
        const node = try openNode(&outage.env);
        defer node.deinit();
        try joinSomebody(node);
    }
    try outage.put(&holes);
    try std.testing.expectError(error.Corrupt, openNode(&outage.env));
    // Nothing was cut: with the page back, every record is there.
    try outage.put(&.{});
    try outage.expectAll();
}

test "damage to an acknowledged record is refused whatever the queue holds" {
    var outage = try Outage.init(4, 60);
    defer outage.deinit();
    // The last record before the group: cutting there would lose it.
    try outage.put(&.{.{ outage.before + 200, outage.before + 210 }});
    try std.testing.expectError(error.Corrupt, openNode(&outage.env));
    // And one before that.
    try outage.put(&.{.{ outage.before - 20, outage.before - 10 }});
    try std.testing.expectError(error.Corrupt, openNode(&outage.env));
    try outage.put(&.{});
    try outage.expectAll();
}

test "an entry under a slot that was signed for another one is refused" {
    // Both signatures hold on their own. Only the hash in the slot ties them
    // together, and an ordinary open did not look at it.
    var outage = try Outage.init(2, 60);
    defer outage.deinit();
    const first = try segment.decodeRecord(outage.bytes[outage.start..]);
    const second = try segment.decodeRecord(outage.bytes[outage.start + first.next_offset ..]);
    const swapped = try test_alloc.alloc(u8, outage.start + second.next_offset);
    @memcpy(swapped[0..outage.start], outage.bytes[0..outage.start]);
    segment.encodeRecord(&first.slot, &second.entry.?, swapped[outage.start..]);
    const file = try outage.env.tmp.dir.createFile(tio, outage.path[0..outage.path_len], .{});
    defer file.close(tio);
    try file.writePositionalAll(tio, swapped, 0);
    test_alloc.free(swapped);
    try std.testing.expectError(error.BadSignature, openNode(&outage.env));
}

test "retain = none compaction leaves a journal that folds on reopen" {
    // Bug 2026-08-28-retain-none-reopen-badprevhash: with ttl.retain = none
    // a removal is rewritten as a slot-only record, and the reopen fold
    // skipped it without advancing the chain head — the next full record
    // then failed the prev_slot_hash continuity check and the node could
    // not open.
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;

    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }
    const jid: [16]u8 = blk: {
        var node = try openNode(&env);
        defer node.deinit();
        const j = node.journalIdByName("main").?;
        const enforce = schema.keyIndex("ttl.enforce").?;
        const ttl_default = schema.keyIndex("ttl.default_ms").?;
        const ttl_action = schema.keyIndex("ttl.action").?;
        const ttl_retain = schema.keyIndex("ttl.retain").?;
        const changes = [_]validate.Change{
            .{ .key = enforce, .value = .{ .enum_value = schema.enumValue(enforce, "all").? } },
            .{ .key = ttl_default, .value = .{ .u64 = 1000 } },
            .{
                .key = ttl_action,
                .value = .{ .enum_value = schema.enumValue(ttl_action, "delete").? },
            },
            .{
                .key = ttl_retain,
                .value = .{ .enum_value = schema.enumValue(ttl_retain, "none").? },
            },
        };
        test_now = 2_000;
        try node.changeSettings(j, &changes);
        _ = try node.append(j, "expiring", 0);
        test_now = 3_500;
        _ = try node.append(j, "staying", 0);
        test_now = 4_000;
        try node.checkpoint(j);
        break :blk j;
    };

    // The reopened fold survives the slot-only record and the surviving
    // entry reads back.
    var node2 = try openNode(&env);
    defer node2.deinit();
    var seen: usize = 0;
    _ = try node2.readById(
        jid,
        .{ .author = node2.member_id, .author_seq = 3 },
        false,
        false,
        &seen,
        struct {
            fn cb(c: *usize, _: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
                try std.testing.expectEqualStrings("staying", en.?.payload);
                c.* += 1;
            }
        }.cb,
    );
    try std.testing.expectEqual(@as(usize, 1), seen);
}

test "a queued entry that can not be slotted does not break the journal" {
    // The open wrote it to the store first, and then the fold refused it: that
    // open failed, and so did every later one.
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;
    try init(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock);
    {
        const node = try openNode(&env);
        defer node.deinit();
        const jid = node.journalIdByName("main").?;
        _ = try node.append(jid, "one", 0);
        var late = entry.Entry{
            .kind = .data,
            .journal = jid,
            .author = node.member_id,
            .author_seq = 2,
            .author_ts_ms = 0,
            .ttl_ms = 0,
            .payload_hash = entry.payloadHash("two"),
            .payload_len = 3,
            .payload_omitted = false,
            .signature = undefined,
            .payload = "two",
        };
        late.signature = (try entry.sign(node.keypair, &late)).toBytes();
        try node.store.keepLastSeq(jid, 2);
        try std.testing.expectEqual(3, (try node.append(jid, "three", 0)).author_seq);
        try node.queue.append(&late);
        // The next one is in order, but the journal was frozen after it.
        var next = late;
        next.author_seq = 5;
        next.signature = (try entry.sign(node.keypair, &next)).toBytes();
        const frozen = schema.keyIndex("journal.allow_append").?;
        try node.changeSettings(jid, &.{.{ .key = frozen, .value = .{ .boolean = false } }});
        try node.queue.append(&next);
    }
    for (0..2) |_| {
        const node = try openNode(&env);
        defer node.deinit();
        const jid = node.journalIdByName("main").?;
        try std.testing.expectEqual(3, node.store.recordCount(jid));
        try std.testing.expect(node.queue.queued_bytes != 0);
        // Nobody else gets the number of one that still waits.
        try std.testing.expectEqual(6, node.nextAuthorSeq(&node.journals.get(jid).?.fold));
    }
}

test "a backwards clock is clamped to the previous slot (failure mode)" {
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;

    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }
    var node = try openNode(&env);
    defer node.deinit();
    const jid = node.journalIdByName("main").?;
    _ = try node.append(jid, "first", 0);
    test_now -= 5000;
    _ = try node.append(jid, "second", 0);
    const info = node.journals.get(jid).?.fold.entries.get(.{
        .author = node.member_id,
        .author_seq = 2,
    }).?;
    try std.testing.expectEqual(
        @as(u64, 1_700_000_000_000),
        info.slot_ts_ms,
    );
}

/// One group on disk, and the pieces to put a crashed version of it back.
const GroupFixture = struct {
    env: TestEnv,
    jid: [16]u8,
    /// The segment before the group, holding one acknowledged entry.
    before: []u8,
    /// The segment and the queue once the group is in them.
    after: []u8,
    queued: []u8,

    const payloads = [_][]const u8{ "first", "", "the third and longest payload" };
    const queue_ends = [_]usize{ 177, 349, 550 };
    const segment_ends = [_]usize{ 345, 685, 1054 };

    fn init_(self: *GroupFixture) !void {
        self.env = TestEnv.init();
        test_now = 1_700_000_000_000;
        try init(test_alloc, tio, try self.env.dataDir(), &.{}, "main", &fakeClock);
        {
            const node = try openNode(&self.env);
            defer node.deinit();
            self.jid = node.journalIdByName("main").?;
            _ = try node.append(self.jid, "acknowledged", 0);
        }
        self.before = try self.read(true);
        // A disk that fills up right after the queue holds the group.
        try std.testing.expectError(error.NoSpaceLeft, self.append(queue_ends[2]));
        self.queued = try self.read(false);
        try self.restore(self.before, self.queued[0..queue.header_len]);
        try self.append(1 << 20);
        self.after = try self.read(true);
        try std.testing.expectEqual(segment_ends[2], self.after.len - self.before.len);
        try std.testing.expectEqual(queue_ends[2], self.queued.len - queue.header_len);
    }

    fn deinit(self: *GroupFixture) void {
        test_alloc.free(self.before);
        test_alloc.free(self.after);
        test_alloc.free(self.queued);
        self.env.deinit();
    }

    fn append(self: *GroupFixture, room: usize) !void {
        const node = try Node.open(
            test_alloc,
            store.TestIo.init(room),
            try self.env.dataDir(),
            .{ .now = &fakeClock },
        );
        defer node.deinit();
        var ids: [payloads.len]entry.Id = undefined;
        try node.appendGroup(self.jid, &payloads, &ids);
    }

    fn path(self: *GroupFixture, is_segment: bool, buf: []u8) ![]u8 {
        if (!is_segment) return std.fmt.bufPrint(buf, "data/unslotted.queue", .{});
        return std.fmt.bufPrint(buf, "data/{x}/seg-00000001", .{self.jid});
    }

    fn read(self: *GroupFixture, is_segment: bool) ![]u8 {
        var buf: [80]u8 = undefined;
        const name = try self.path(is_segment, &buf);
        return self.env.tmp.dir.readFileAlloc(tio, name, test_alloc, .unlimited);
    }

    fn restore(self: *GroupFixture, seg: []const u8, queued: []const u8) !void {
        for ([_]bool{ true, false }, [_][]const u8{ seg, queued }) |is_segment, bytes| {
            var buf: [80]u8 = undefined;
            const name = try self.path(is_segment, &buf);
            try self.env.tmp.dir.writeFile(tio, .{ .sub_path = name, .data = bytes });
        }
    }

    /// Opens the two files alone, which decides what `Node.open` replays:
    /// each must be cut back to its complete group records.
    fn expectRepairs(self: *GroupFixture, slotted: usize, staged: usize) !void {
        const st = try store.Store.open(test_alloc, tio, try self.env.dataDir(), .{
            .fsync = .never,
        });
        defer st.deinit();
        var q = try queue.Queue.open(test_alloc, tio, st.data_dir, 1 << 20, .never);
        defer q.deinit();
        const seg = try self.read(true);
        defer test_alloc.free(seg);
        const seg_len = self.before.len + if (slotted == 0) 0 else segment_ends[slotted - 1];
        try std.testing.expectEqualSlices(u8, self.after[0..seg_len], seg);
        const queued = try self.read(false);
        defer test_alloc.free(queued);
        const queue_len = queue.header_len + if (staged == 0) 0 else queue_ends[staged - 1];
        try std.testing.expectEqualSlices(u8, self.queued[0..queue_len], queued);
    }

    /// Reopens after a crash. Replay signs the same slots at the same time,
    /// so the segment must hold exactly the first `kept` group records.
    fn expectRecovers(self: *GroupFixture, kept: usize) !void {
        const node = try Node.open(test_alloc, tio, try self.env.dataDir(), .{
            .now = &fakeClock,
            .fsync = .never,
        });
        try std.testing.expectEqual(1 + kept, node.head(self.jid).?.seq);
        node.deinit();
        const seg = try self.read(true);
        defer test_alloc.free(seg);
        const len = self.before.len + if (kept == 0) 0 else segment_ends[kept - 1];
        try std.testing.expectEqualSlices(u8, self.after[0..len], seg);
        const queued = try self.read(false);
        defer test_alloc.free(queued);
        try std.testing.expectEqualSlices(u8, self.queued[0..queue.header_len], queued);
    }
};

test "a group writes and syncs the queue, then the segment, then trims, once each" {
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;
    try init(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock);
    const io = store.TestIo.init(1 << 20);
    const node = try Node.open(test_alloc, io, try env.dataDir(), .{ .now = &fakeClock });
    defer node.deinit();
    const jid = node.journalIdByName("main").?;
    const q = node.queue.file.handle;
    const s = node.store.journals.get(jid).?.segments.items[0].file.handle;
    const sequence = [_]store.TestIo.Op{
        .{ .kind = .write, .handle = q },
        .{ .kind = .sync, .handle = q },
        .{ .kind = .write, .handle = s },
        .{ .kind = .sync, .handle = s },
        .{ .kind = .truncate, .handle = q },
    };
    _ = store.TestIo.take();
    _ = try node.append(jid, "single", 0);
    try std.testing.expectEqualDeep(&sequence, store.TestIo.take());
    var ids: [100]entry.Id = undefined;
    const payloads: [100][]const u8 = @splat("grouped");
    try node.appendGroup(jid, &payloads, &ids);
    try std.testing.expectEqualDeep(&sequence, store.TestIo.take());
}

test "a group whose queue sync fails never reaches the segment or the fold" {
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;
    try init(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock);
    // Signed in line, and signed while the sync runs.
    for ([_]usize{ 3, 100 }) |n| {
        const before = blk: {
            const io = store.TestIo.init(1 << 20);
            const node = try Node.open(test_alloc, io, try env.dataDir(), .{ .now = &fakeClock });
            defer node.deinit();
            const jid = node.journalIdByName("main").?;
            const head_before = node.head(jid);
            var ids: [100]entry.Id = undefined;
            const payloads: [100][]const u8 = @splat("grouped");
            _ = store.TestIo.take();
            store.TestIo.sync_fails = true;
            try std.testing.expectError(
                error.InputOutput,
                node.appendGroup(jid, payloads[0..n], ids[0..n]),
            );
            const q = node.queue.file.handle;
            try std.testing.expectEqualDeep(&[_]store.TestIo.Op{
                .{ .kind = .write, .handle = q },
                .{ .kind = .sync, .handle = q },
            }, store.TestIo.take());
            try std.testing.expectEqual(head_before, node.head(jid));
            break :blk if (head_before) |h| h.seq else 0;
        };
        // The bytes did reach the file, so the reopen still slots them.
        const node = try openNode(&env);
        defer node.deinit();
        const jid = node.journalIdByName("main").?;
        try std.testing.expectEqual(before + n, node.head(jid).?.seq);
    }
}

test "a group torn at any byte recovers to a prefix that keeps every acknowledged entry" {
    var fx: GroupFixture = undefined;
    try fx.init_();
    defer fx.deinit();
    // Before the queue's sync returns no slot is written: the queue may be
    // torn anywhere, and what it still holds whole is slotted at open.
    var kept: usize = 0;
    var base: usize = 0;
    for (0..fx.queued.len - queue.header_len + 1) |cut| {
        while (kept < 3 and cut >= GroupFixture.queue_ends[kept]) : (kept += 1)
            base = GroupFixture.queue_ends[kept];
        try fx.restore(fx.before, fx.queued[0 .. queue.header_len + cut]);
        if (cut - base < 2) try fx.expectRecovers(kept) else try fx.expectRepairs(0, kept);
    }
    // After it the segment may be torn anywhere, by length or with zeros
    // where data never arrived, and the queue supplies the rest.
    const torn = try test_alloc.dupe(u8, fx.after);
    defer test_alloc.free(torn);
    @memset(torn[fx.before.len..], 0);
    kept = 0;
    base = 0;
    for (0..fx.after.len - fx.before.len + 1) |cut| {
        while (kept < 3 and cut >= GroupFixture.segment_ends[kept]) : (kept += 1)
            base = GroupFixture.segment_ends[kept];
        const end = fx.before.len + cut;
        torn[end - 1] = fx.after[end - 1];
        try fx.restore(torn[0..end], fx.queued);
        if (cut - base < 2) try fx.expectRecovers(3) else try fx.expectRepairs(kept, 3);
        // A record whose lost bytes were zeros anyway is not torn at all.
        var whole = kept;
        for (GroupFixture.segment_ends[kept..]) |n| {
            const to = fx.before.len + n;
            whole += @intFromBool(std.mem.eql(u8, torn[0..to], fx.after[0..to]));
        }
        try fx.restore(torn, fx.queued);
        if (cut - base < 2) try fx.expectRecovers(3) else try fx.expectRepairs(whole, 3);
    }
}

test "a disk that fills up at any byte of a group loses nothing acknowledged" {
    var fx: GroupFixture = undefined;
    try fx.init_();
    defer fx.deinit();
    const total = GroupFixture.queue_ends[2] + GroupFixture.segment_ends[2];
    var room: usize = 0;
    while (room < total) : (room += 97) {
        try fx.restore(fx.before, fx.queued[0..queue.header_len]);
        try std.testing.expectError(error.NoSpaceLeft, fx.append(room));
        var kept: usize = 0;
        while (kept < 3 and room >= GroupFixture.queue_ends[kept]) kept += 1;
        try fx.expectRecovers(kept);
    }
}

test "recovering a crashed group shares one sync, and trims only after it" {
    var fx: GroupFixture = undefined;
    try fx.init_();
    defer fx.deinit();
    try fx.restore(fx.before, fx.queued);
    {
        const io = store.TestIo.init(1 << 20);
        const node = try Node.open(test_alloc, io, try fx.env.dataDir(), .{ .now = &fakeClock });
        defer node.deinit();
        const q = node.queue.file.handle;
        const s = node.store.journals.get(fx.jid).?.segments.items[0].file.handle;
        const write = store.TestIo.Op{ .kind = .write, .handle = s };
        try std.testing.expectEqualDeep(&[_]store.TestIo.Op{
            write,                           write,                               write,
            .{ .kind = .sync, .handle = s }, .{ .kind = .truncate, .handle = q },
        }, store.TestIo.take());
        try std.testing.expectEqual(store.Fsync.every, node.store.fsync);
    }
    try fx.expectRecovers(3);
}

test "journal.max_entry_bytes and the queue bound trip at the node (G6)" {
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;

    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }
    _ = blk: {
        var node = try openNode(&env);
        defer node.deinit();
        const j = node.journalIdByName("main").?;

        // max_entry_bytes: an oversized payload refuses before anything is
        // written.
        const max_bytes = schema.keyIndex("journal.max_entry_bytes").?;
        const changes = [_]validate.Change{.{ .key = max_bytes, .value = .{ .u64 = 8 } }};
        try node.changeSettings(j, &changes);
        try std.testing.expectError(
            error.TooLarge,
            node.append(j, "0123456789", 0),
        );
        break :blk j;
    };

    // The queue bound: a node opened with a tiny unslotted-queue bound
    // refuses the append at the queue step (G6 trips the bound).
    const data_dir = try env.dataDir();
    var tiny = try Node.open(test_alloc, tio, data_dir, .{
        .now = &fakeClock,
        .unslotted_max_bytes = 100,
    });
    defer tiny.deinit();
    const main_id = tiny.journalIdByName("main").?;
    try std.testing.expectError(error.QueueFull, tiny.append(main_id, "fits? no", 0));
}

test "slotFor restarts seq at 1 when the cluster epoch advances" {
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;
    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }
    var node = try openNode(&env);
    defer node.deinit();
    const j = node.journalIdByName("main").?;
    _ = try node.append(j, "one", 0);
    try std.testing.expectEqual(@as(u64, 1), node.head(j).?.epoch);
    try std.testing.expectEqual(@as(u64, 1), node.head(j).?.seq);

    var ep = node.control.epoch.?;
    ep.number += 1;
    node.control.epoch = ep;
    const js = node.journals.get(j).?;
    var dummy = entry.Entry{
        .kind = .data,
        .journal = j,
        .author = node.member_id,
        .author_seq = 2,
        .author_ts_ms = 0,
        .ttl_ms = 0,
        .payload_hash = entry.payloadHash("x"),
        .payload_len = 1,
        .payload_omitted = false,
        .signature = @as([64]u8, @splat(0)),
        .payload = "x",
    };
    const sl = try node.slotFor(&js.fold, &dummy);
    try std.testing.expectEqual(@as(u64, 2), sl.epoch);
    try std.testing.expectEqual(@as(u64, 1), sl.seq);
}

test "what a member wrote and slotted is still there after it has left" {
    var env = TestEnv.init();
    defer env.deinit();
    try init(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock);
    const pair = try crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(7));
    const gone = chain.deriveMemberId(pair.public_key.toBytes());
    var left: entry.Entry = undefined;
    {
        const node = try openNode(&env);
        defer node.deinit();
        try joinSomebody(node);
        const jid = node.journalIdByName("main").?;
        const fold = &node.journals.get(jid).?.fold;
        for ([_]u64{ 1, 2 }) |seq| {
            left = node.unsealedData(jid, "theirs", 0, seq);
            left.author = gone;
            left.payload_hash = entry.payloadHash(left.payload);
            left.signature = (try entry.sign(pair, &left)).toBytes();
            if (seq == 2) break;
            const sl = try node.slotFor(fold, &left);
            try node.applyReplicated(jid, &sl, &left, false, null);
        }
        var buf: [16]u8 = undefined;
        membership.encodeLeavePayload(.{ .member_id = gone }, &buf);
        try node.appendControl(.leave, &buf, &node.control);
        // Nothing new from it.
        const sl = try node.slotFor(fold, &left);
        const taken = node.applyReplicated(jid, &sl, &left, false, null);
        try std.testing.expectError(error.UnknownAuthor, taken);
    }
    const again = try openNode(&env);
    defer again.deinit();
    try std.testing.expectEqual(null, again.control.memberById(gone));
    try std.testing.expectEqual(1, again.head(again.journalIdByName("main").?).?.seq);
}

test "an append leaves what the open could not slot in the queue" {
    var env = TestEnv.init();
    defer env.deinit();
    try init(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock);
    var held: u64 = 0;
    {
        const node = try openNode(&env);
        defer node.deinit();
        const frozen = node.journalIdByName("main").?;
        _ = try node.createJournal("other", &.{});
        const en = try node.signData(frozen, "held", 0, 1);
        const off = schema.keyIndex("journal.allow_append").?;
        try node.changeSettings(frozen, &.{.{ .key = off, .value = .{ .boolean = false } }});
        try node.queue.append(&en);
        held = node.queue.queued_bytes;
    }
    const node = try openNode(&env);
    defer node.deinit();
    try std.testing.expectEqual(held, node.queue.queued_bytes);
    _ = try node.append(node.journalIdByName("other").?, "taken", 0);
    try std.testing.expectEqual(held, node.queue.queued_bytes);
}

test "a limit a journal got later takes back nothing that is slotted" {
    // In a merge the leader slots what the other side took under its own
    // settings. Followers and every later open have to take it as well.
    for ([_]validate.Change{
        .{ .key = schema.keyIndex("journal.allow_append").?, .value = .{ .boolean = false } },
        .{ .key = schema.keyIndex("journal.max_entry_bytes").?, .value = .{ .u64 = 8 } },
    }) |change| {
        var env = TestEnv.init();
        defer env.deinit();
        try init(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock);
        var head: slot.Position = undefined;
        {
            const node = try openNode(&env);
            defer node.deinit();
            const jid = node.journalIdByName("main").?;
            try node.changeSettings(jid, &.{change});
            const fold = &node.journals.get(jid).?.fold;
            const en = try node.signData(jid, "from the other side", 0, node.nextAuthorSeq(fold));
            const sl = try node.slotFor(fold, &en);
            // Anew, it is refused.
            try std.testing.expect(chain.refusalName(
                if (node.applyReplicated(jid, &sl, &en, false, null)) error.Taken else |err| err,
            ) != null);
            try node.applyReplicated(jid, &sl, &en, true, null);
            head = sl.position();
        }
        const again = try openNode(&env);
        defer again.deinit();
        try std.testing.expectEqual(head, again.head(again.journalIdByName("main").?).?);
    }
}

test "applyReplicated replays another member's whole store onto a fresh member" {
    var env_a = TestEnv.init();
    defer env_a.deinit();
    var env_b = TestEnv.init();
    defer env_b.deinit();
    test_now = 1_700_000_000_000;

    // A: a founder with one data entry. The node lives for the whole test
    // (the replay borrows its folds).
    {
        const data_dir = try env_a.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }
    var a = try openNode(&env_a);
    defer a.deinit();
    _ = try a.append(a.journalIdByName("main").?, "hello", 0);
    _ = try a.append(a.journalIdByName("main").?, "world", 0);

    // B: a member with a key but no chain (the joiner's pre-backfill state).
    const b_keypair = crypto.sign.Ed25519.KeyPair.generate(tio);
    {
        const data_dir = try env_b.dataDir();
        try writeMemberKey(test_alloc, tio, data_dir, b_keypair);
    }
    var b = try openNode(&env_b);
    defer b.deinit();
    try std.testing.expect(std.mem.eql(u8, &b.control.journal_id, &(@as([16]u8, @splat(0)))));
    try std.testing.expect(b.control.head == null);

    // Replay A's control chain (genesis, create_journal), then the data
    // chain, exactly as a backfill would deliver them.
    const Replay = struct {
        target: *Node,
        journal_id: [16]u8,
        fn cb(r: *@This(), sl: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
            const e = en orelse return; // compacted records have no entry (OQ 43)
            try r.target.applyReplicated(r.journal_id, sl, e, false, null);
        }
    };
    var control_replay = Replay{ .target = b, .journal_id = a.control.journal_id };
    try a.store.scan(a.control.journal_id, &control_replay, Replay.cb);

    const main_id = a.journalIdByName("main").?;
    var data_replay = Replay{ .target = b, .journal_id = main_id };
    try a.store.scan(main_id, &data_replay, Replay.cb);

    // The folds hash-equal and B reads the entry by id.
    const a_hash = try a.control.hash(test_alloc);
    const b_hash = try b.control.hash(test_alloc);
    try std.testing.expectEqualSlices(u8, &a_hash, &b_hash);
    try std.testing.expectEqual(a.head(main_id), b.head(main_id));
    try std.testing.expectEqualSlices(u8, &a.group_hash, &b.group_hash);

    var seen: usize = 0;
    _ = try b.readById(
        main_id,
        .{ .author = a.member_id, .author_seq = 2 },
        true,
        true,
        &seen,
        struct {
            fn cb(c: *usize, _: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
                try std.testing.expectEqualStrings("world", en.?.payload);
                c.* += 1;
            }
        }.cb,
    );
    try std.testing.expectEqual(@as(usize, 1), seen);

    // The merge discipline: truncate B's data chain past seq 1 and re-fold
    // — the losing branch's tail is gone and the head moves back.
    try b.store.truncate(main_id, .{ .epoch = 1, .seq = 1 });
    try b.refold();
    try std.testing.expectEqual(
        @as(?slot.Position, .{ .epoch = 1, .seq = 1 }),
        b.head(main_id),
    );
    try std.testing.expect(b.journals.get(main_id).?.fold.entries.get(.{
        .author = a.member_id,
        .author_seq = 2,
    }) == null);
}

test "a replay in chunks folds and refuses like a scan of whole segments" {
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;
    try init(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock);
    const node = try openNode(&env);
    defer node.deinit();
    const jid = node.journalIdByName("main").?;
    node.store.seal_threshold = 9000;
    var payload: [2048]u8 = undefined;
    @memset(&payload, 'x');
    for (0..40) |i| _ = try node.append(jid, payload[0 .. i * 397 % payload.len], 0);
    const segments = node.store.journals.get(jid).?.segments.items;
    try std.testing.expect(segments.len > 2);

    const Serial = struct {
        fold: chain.FoldState,
        control: *const chain.FoldState,
        until: ?slot.Position,

        fn visit(c: *@This(), sl: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
            if (c.until) |until| {
                if (sl.position().order(until) == .gt) return error.ScanPastPosition;
            }
            try c.fold.applyData(c.control, sl, en.?);
        }
    };
    const Damage = struct {
        /// One changed byte: segment and offset among its records.
        flip: ?struct { usize, u64 } = null,
        /// A segment that ends early, and where.
        cut: ?struct { usize, u64 } = null,
    };
    const records_at = @import("segment.zig").header_len;
    // The untouched journal first. Then a byte in a length prefix, a CRC, a
    // slot, an entry and a payload, at the start of a segment and further in.
    // Then segments that cannot be read to their end: that comes before
    // whatever is wrong with their records, and after the segments before.
    for ([_]Damage{
        .{},
        .{ .flip = .{ 0, 0 } },
        .{ .flip = .{ 0, 3 } },
        .{ .flip = .{ 0, 5 } },
        .{ .flip = .{ 1, 60 } },
        .{ .flip = .{ 1, 200 } },
        .{ .flip = .{ 1, 4000 } },
        .{ .flip = .{ 2, 2 } },
        .{ .flip = .{ 2, 5000 } },
        .{ .cut = .{ 0, 8000 } },
        .{ .cut = .{ 1, 1 } },
        .{ .flip = .{ 0, 60 }, .cut = .{ 0, 8500 } },
        .{ .flip = .{ 0, 60 }, .cut = .{ 1, 3000 } },
        .{ .flip = .{ 1, 60 }, .cut = .{ 1, 8500 } },
        .{ .flip = .{ 1, 4000 }, .cut = .{ 2, 0 } },
        .{ .flip = .{ 2, 2 }, .cut = .{ 1, 6000 } },
    }) |damage| {
        var saved: [2][]u8 = .{ &.{}, &.{} };
        const touched = [_]?usize{
            if (damage.flip) |f| f[0] else null,
            if (damage.cut) |c| c[0] else null,
        };
        for (touched, &saved) |index, *copy| if (index) |i| {
            copy.* = try test_alloc.alloc(u8, @intCast(try segments[i].file.length(tio)));
            _ = try segments[i].file.readPositionalAll(tio, copy.*, 0);
        };
        defer for (touched, saved) |index, copy| if (index) |i| {
            segments[i].file.writePositionalAll(tio, copy, 0) catch unreachable;
            test_alloc.free(copy);
        };
        if (damage.flip) |f|
            try segments[f[0]].file.writePositionalAll(
                tio,
                &.{saved[0][@intCast(records_at + f[1])] ^ 0x11},
                records_at + f[1],
            );
        if (damage.cut) |c| try segments[c[0]].file.setLength(tio, records_at + c[1]);

        for ([_]?u64{ null, 3, 15, 30 }) |stop| {
            const until: ?slot.Position = if (stop) |seq| .{ .epoch = 1, .seq = seq } else null;
            var serial = Serial{
                .fold = try chain.FoldState.init(test_alloc, false, jid),
                .control = &node.control,
                .until = until,
            };
            defer serial.fold.deinit();
            const want: anyerror!void = node.store.scan(jid, &serial, Serial.visit);
            if (damage.flip == null and damage.cut == null and stop == null) try want;
            for ([_]u32{ 8, 500, 3000, 1 << 20 }) |chunk| for ([_]bool{ false, true }) |lean| {
                var fold = try chain.FoldState.init(test_alloc, false, jid);
                defer fold.deinit();
                fold.lean = lean;
                const got: anyerror!void =
                    node.store.replayChunks(&fold, &node.control, chunk, until);
                try std.testing.expectEqual(want, got);
                // A fold that met an unreadable segment is thrown away.
                if (damage.cut != null) continue;
                try std.testing.expectEqual(serial.fold.head, fold.head);
                try std.testing.expectEqual(serial.fold.head_slot_hash, fold.head_slot_hash);
                if (!lean) try std.testing.expectEqual(
                    try serial.fold.hash(test_alloc),
                    try fold.hash(test_alloc),
                );
            };
        }
    }
}

/// What a read of `jid` shows, as text, under each pair of flags.
fn shownBy(node: *Node, jid: [16]u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(test_alloc);
    errdefer out.deinit();
    for ([_]bool{ false, true }) |stale| for ([_]bool{ false, true }) |expired| {
        try out.writer.print("{} {}\n", .{ stale, expired });
        try node.readRange(jid, null, null, stale, expired, &out.writer, struct {
            fn cb(w: *std.Io.Writer, sl: *const slot.Slot, en: ?*const entry.Entry) !void {
                try w.print("{f} {s} {s}\n", .{
                    sl.position(),
                    en.?.kind.name(),
                    if (en.?.kind == .data) en.?.payload else "",
                });
            }
        }.cb);
    };
    return out.toOwnedSlice();
}

test "a node without the entries table shows and appends what a full one does" {
    const Case = enum {
        plain,
        retired_settings,
        expiring,
        checkpoint_header,
        checkpoint_none,
        stale,
        redelivered,
        conflicting,
        later_epoch,
        queued,
    };
    for (std.enums.values(Case)) |case| {
        var env = TestEnv.init();
        defer env.deinit();
        test_now = 1_700_000_000_000;
        try init(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock);
        var jid: [16]u8 = undefined;
        {
            const node = try openNode(&env);
            defer node.deinit();
            jid = node.journalIdByName("main").?;
            const fold = &node.journals.get(jid).?.fold;
            const second = try node.createJournal("second", &.{});
            _ = try node.append(second, "elsewhere", 0);
            const enforce = expiry.k_ttl_enforce;
            const per_entry = validate.Change{
                .key = enforce,
                .value = .{ .enum_value = schema.enumValue(enforce, "per_entry").? },
            };
            const delete = validate.Change{
                .key = expiry.k_ttl_action,
                .value = .{ .enum_value = schema.enumValue(expiry.k_ttl_action, "delete").? },
            };
            const first = try node.append(jid, "first", 5);
            switch (case) {
                .plain => {},
                // Enforcement without an entry that has a TTL.
                .retired_settings => try node.changeSettings(jid, &.{ per_entry, delete }),
                .expiring => {
                    try node.changeSettings(jid, &.{per_entry});
                    _ = try node.append(jid, "gone soon", 5);
                    _ = try node.append(jid, "gone later", 5000);
                },
                .checkpoint_header, .checkpoint_none => {
                    const retain = schema.keyIndex("ttl.retain").?;
                    const kept = if (case == .checkpoint_none) "none" else "header";
                    try node.changeSettings(jid, &.{ per_entry, delete, .{
                        .key = retain,
                        .value = .{ .enum_value = schema.enumValue(retain, kept).? },
                    } });
                    _ = try node.append(jid, "compacted", 5);
                    test_now += 10;
                    try node.checkpoint(jid);
                },
                .stale => {
                    const key = schema.keyIndex("stale.enforce").?;
                    try node.changeSettings(jid, &.{.{
                        .key = key,
                        .value = .{ .enum_value = schema.enumValue(key, "author").? },
                    }});
                    try node.markStale(jid, first);
                },
                .redelivered, .conflicting, .later_epoch => {
                    var en = try node.signData(jid, "again", 0, node.nextAuthorSeq(fold));
                    var sl = try node.slotFor(fold, &en);
                    try node.store.append(jid, &sl, &en);
                    try fold.applyData(&node.control, &sl, &en);
                    // The same author and number, but not the same entry.
                    if (case == .conflicting)
                        en = try node.signData(jid, "other", 0, en.author_seq);
                    // An entry that only its term keeps out of the fold.
                    if (case == .later_epoch)
                        en = try node.signData(jid, "diverged", 0, node.nextAuthorSeq(fold));
                    sl = try node.slotFor(fold, &en);
                    if (case == .later_epoch) {
                        // As a losing branch leaves one behind.
                        sl.epoch += 1;
                        sl.seq = 1;
                        sl.signature = (try slot.sign(node.keypair, &sl)).toBytes();
                    }
                    try node.store.append(jid, &sl, &en);
                },
                .queued => {
                    const en = try node.signData(jid, "queued", 0, node.nextAuthorSeq(fold));
                    try node.queue.append(&en);
                },
            }
            if (case != .later_epoch and case != .redelivered and case != .conflicting)
                _ = try node.append(jid, "last", 0);
            if (case == .queued) {
                // `append` drained the queue; put one back for the open.
                const en = try node.signData(jid, "again", 0, node.nextAuthorSeq(fold));
                try node.queue.append(&en);
            }
        }
        test_now += 100;
        if (case == .conflicting) {
            for ([_]bool{ false, true }) |keep| {
                const refused = Node.open(test_alloc, tio, try env.dataDir(), .{
                    .now = &fakeClock,
                    .keep_entries = keep,
                });
                try std.testing.expectError(error.DuplicateConflict, refused);
            }
            continue;
        }
        // The lean node first: the queue is there only once.
        const lean = try Node.open(test_alloc, tio, try env.dataDir(), .{
            .now = &fakeClock,
            .keep_entries = false,
        });
        // Under `retain = none` nothing is left of an entry that expired.
        const kept = switch (case) {
            .plain, .retired_settings, .checkpoint_none => false,
            else => true,
        };
        try std.testing.expectEqual(!kept, lean.lean);
        const shown = try shownBy(lean, jid);
        defer test_alloc.free(shown);
        const head = lean.head(jid);
        const next = lean.nextAuthorSeq(&lean.journals.get(jid).?.fold);
        lean.deinit();

        const full = try openNode(&env);
        const want = try shownBy(full, jid);
        defer test_alloc.free(want);
        try std.testing.expectEqualStrings(want, shown);
        try std.testing.expectEqual(full.head(jid), head);
        try std.testing.expectEqual(full.nextAuthorSeq(&full.journals.get(jid).?.fold), next);
        full.deinit();
        if (kept) continue;

        // Appending needs no table. Reading back what can expire does, and
        // so do the calls that name an entry.
        const again = try Node.open(test_alloc, tio, try env.dataDir(), .{
            .now = &fakeClock,
            .keep_entries = false,
        });
        const id = try again.append(jid, "through the lean node", 0);
        try std.testing.expectEqual(next, id.author_seq);
        var ids: [2]entry.Id = undefined;
        try again.appendGroup(jid, &.{ "in", "a group" }, &ids);
        const longer = try shownBy(again, jid);
        defer test_alloc.free(longer);
        try std.testing.expect(std.mem.find(u8, longer, "a group") != null);
        try std.testing.expectEqual(0, again.journals.get(jid).?.fold.entries.count());
        _ = try again.append(jid, "with a TTL", 5);
        again.deinit();
        const last = try openNode(&env);
        defer last.deinit();
        try std.testing.expectEqual(next + 4, last.nextAuthorSeq(&last.journals.get(jid).?.fold));
    }
}

test "an open without the entries table gives everything back when it runs out of memory" {
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;
    try init(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock);
    {
        const node = try openNode(&env);
        defer node.deinit();
        const jid = node.journalIdByName("main").?;
        _ = try node.append(jid, "one", 0);
        // The last record makes the replay start over with the table.
        const enforce = expiry.k_ttl_enforce;
        try node.changeSettings(jid, &.{.{
            .key = enforce,
            .value = .{ .enum_value = schema.enumValue(enforce, "per_entry").? },
        }});
        _ = try node.append(jid, "two", 5);
    }
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(test_alloc, .{ .fail_index = i });
        const node = Node.open(fa.allocator(), tio, try env.dataDir(), .{
            .now = &fakeClock,
            .keep_entries = false,
        }) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(fa.allocations, fa.deallocations);
            continue;
        };
        defer node.deinit();
        try std.testing.expect(!node.lean);
        break;
    }
}

test "replay_forward leaves queued entries for the leader instead of local re-slot" {
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;
    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }

    // A follower's durable forward step: queue a signed entry without
    // slotting it (the leader has not answered yet).
    var main_id: [16]u8 = undefined;
    const queued_id = blk: {
        var node = try openNode(&env);
        defer node.deinit();
        main_id = node.journalIdByName("main").?;
        var en = entry.Entry{
            .kind = .data,
            .journal = main_id,
            .author = node.member_id,
            .author_seq = 1,
            .author_ts_ms = @intCast(test_now),
            .ttl_ms = 0,
            .payload_hash = entry.payloadHash("forwarded"),
            .payload_len = 9,
            .payload_omitted = false,
            .signature = undefined,
            .payload = "forwarded",
        };
        en.signature = (try entry.sign(node.keypair, &en)).toBytes();
        try node.queue.append(&en);
        break :blk en.id();
    };

    // Reopen with replay_forward: the entry stays queued (the loop will
    // re-forward it), the data chain is untouched.
    {
        var node = try Node.open(test_alloc, tio, try env.dataDir(), .{
            .now = &fakeClock,
            .replay_forward = true,
        });
        defer node.deinit();
        try std.testing.expectEqual(@as(?slot.Position, null), node.head(main_id));
        var queued: usize = 0;
        try node.queue.scan(&queued, struct {
            fn cb(c: *usize, en: *const entry.Entry) anyerror!void {
                try std.testing.expectEqualStrings("forwarded", en.payload);
                c.* += 1;
            }
        }.cb);
        try std.testing.expectEqual(@as(usize, 1), queued);
        _ = queued_id;
    }

    // Reopen with the tier-0 default: the queued entry is slotted locally.
    {
        var node = try openNode(&env);
        defer node.deinit();
        try std.testing.expectEqual(
            @as(?slot.Position, .{ .epoch = 1, .seq = 1 }),
            node.head(main_id),
        );
        var queued: usize = 0;
        try node.queue.scan(&queued, struct {
            fn cb(c: *usize, _: *const entry.Entry) anyerror!void {
                c.* += 1;
            }
        }.cb);
        try std.testing.expectEqual(@as(usize, 0), queued);
    }
}

fn memberKeyBytes(env: *TestEnv, out: *[64]u8) !void {
    const file = try env.tmp.dir.openFile(tio, "data/member.key", .{});
    defer file.close(tio);
    const n = try file.readPositionalAll(tio, out, 0);
    try std.testing.expectEqual(@as(usize, 64), n);
}

test "init refuses an already-initialized directory instead of replacing its key" {
    // Bug 2026-08-29-init-overwrites-member-key: the second init overwrote
    // member.key, so the member's derived id no longer matched the one its
    // own control fold records, and appended a second control chain.
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;
    try init(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock);

    var before: [64]u8 = undefined;
    try memberKeyBytes(&env, &before);

    try std.testing.expectError(
        error.AlreadyInitialized,
        init(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock),
    );

    var after: [64]u8 = undefined;
    try memberKeyBytes(&env, &after);
    try std.testing.expectEqualSlices(u8, &before, &after);

    // One control chain, one journal - not two of each.
    var node = try openNode(&env);
    defer node.deinit();
    try std.testing.expectEqual(@as(u32, 1), node.control.journals.count());
}

test "a failure after the store opens leaves the data directory usable" {
    // Bug 2026-08-29-init-data-dir-double-close: `init` hands the handle to
    // the store, whose plain `defer st.deinit()` closes it on the error path
    // too, so the caller's errdefer closed the same descriptor a second time.
    // An over-long --journal name is the reachable post-Store.open failure.
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;
    const long_name = try test_alloc.alloc(u8, 70_000);
    defer test_alloc.free(long_name);
    @memset(long_name, 'a');

    try std.testing.expectError(
        error.SettingsTooLarge,
        init(test_alloc, tio, try env.dataDir(), &.{}, long_name, &fakeClock),
    );

    // The genesis landed before the refusal and the directory still opens:
    // the handle was closed exactly once, by the store.
    var node = try openNode(&env);
    defer node.deinit();
    try std.testing.expect(node.leader() != null);
}

test "an open refused part-way through a journal's fold owns nothing" {
    // Bug 2026-08-31-journal-state-fold-leaks-before-the-put: the three sites
    // that build a `JournalState` had `errdefer self.allocator.destroy(js)`
    // and nothing for `js.fold`, which allocates a settings state the moment
    // it is initialised and again for every record it folds. A `foldJournal`
    // refusal or an OOM in `journals.put` therefore leaked the whole fold, and
    // `Node.open`'s own errdefer cannot reach it - the in-flight state is not
    // in the map yet, which is what 2026-08-30-node-open-leaks-folded-journals
    // covered instead.
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;

    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }
    // Two data journals with records in them, so an open has several folds to
    // build and the failure index lands inside one of them.
    {
        const node = try openNode(&env);
        defer node.deinit();
        const main_id = node.journalIdByName("main").?;
        _ = try node.append(main_id, "one", 0);
        const second = try node.createJournal("second", &.{});
        _ = try node.append(second, "two", 0);
    }

    // Sweep the failure index over the whole open. Every refusal must have
    // given back everything it took; the first index that gets through means
    // there are no more failures to induce.
    for (0..400) |i| {
        var fa = std.testing.FailingAllocator.init(test_alloc, .{ .fail_index = i });
        const node = Node.open(
            fa.allocator(),
            tio,
            try env.dataDir(),
            .{ .now = &fakeClock },
        ) catch {
            try std.testing.expectEqual(fa.allocations, fa.deallocations);
            continue;
        };
        node.deinit();
        break;
    }
}

test "a read that needs no visibility check returns what the check would" {
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;
    try init(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock);
    const node = try openNode(&env);
    defer node.deinit();
    const jid = node.journalIdByName("main").?;
    const Seen = struct {
        seqs: [8]u64 = @splat(0),
        n: usize = 0,

        fn cb(c: *@This(), sl: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {
            c.seqs[c.n] = sl.seq;
            c.n += 1;
        }
    };
    const expect = struct {
        fn seqs(n: *Node, id: [16]u8, want: []const u64) !void {
            var seen = Seen{};
            try n.readRange(id, null, null, false, false, &seen, Seen.cb);
            try std.testing.expectEqualSlices(u64, want, seen.seqs[0..seen.n]);
        }
    };
    const first = try node.append(jid, "a", 0);
    _ = try node.append(jid, "b", 0);
    try expect.seqs(node, jid, &.{ 1, 2 });
    // An entry the fold does not know stays hidden, as before.
    const fold = &node.journals.get(jid).?.fold;
    const info = fold.entries.fetchRemove(first).?.value;
    try expect.seqs(node, jid, &.{2});
    try fold.entries.put(first, info);
    const key = schema.keyIndex("stale.enforce").?;
    const value = schema.enumValue(key, "author").?;
    try node.changeSettings(jid, &.{.{ .key = key, .value = .{ .enum_value = value } }});
    try expect.seqs(node, jid, &.{ 1, 2, 3 });
    try node.markStale(jid, first);
    try expect.seqs(node, jid, &.{ 2, 3, 4 });
    const ttl = schema.keyIndex("ttl.enforce").?;
    const per_entry = schema.enumValue(ttl, "per_entry").?;
    try node.changeSettings(jid, &.{.{ .key = ttl, .value = .{ .enum_value = per_entry } }});
    _ = try node.append(jid, "brief", 10);
    try expect.seqs(node, jid, &.{ 2, 3, 4, 5, 6 });
    test_now += 10;
    try expect.seqs(node, jid, &.{ 2, 3, 4, 5 });
}

test "a cursor past the head still walks the journal and refuses damage" {
    // This is how a follower of a serving node learns that old data went bad:
    // the node holds no other check of it once it is open.
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;
    try init(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock);
    const node = try openNode(&env);
    defer node.deinit();
    const jid = node.journalIdByName("main").?;
    for (0..3) |_| _ = try node.append(jid, "x", 0);
    var seen: usize = 0;
    const count = struct {
        fn cb(c: *usize, _: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {
            c.* += 1;
        }
    }.cb;
    const past = slot.Position{ .epoch = 1, .seq = 4 };
    try node.readRange(jid, past, null, true, true, &seen, count);
    const file = node.store.journals.get(jid).?.segments.items[0].file;
    try file.writePositionalAll(tio, "?", 100);
    const read = node.readRange(jid, past, null, true, true, &seen, count);
    try std.testing.expectError(error.BadCrc, read);
    try std.testing.expectEqual(0, seen);
}

test "a chainless node reports no epoch and refuses to slot instead of panicking" {
    // Bug 2026-08-29-chainless-member-null-epoch-panic: `Node.epoch()`
    // unwrapped `control.epoch` while `Node.leader()` guarded it, so every
    // write path aborted on a directory holding only member.key.
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;

    // A joiner's directory: a member key, no chain.
    {
        const data_dir = try env.dataDir();
        defer data_dir.close(tio);
        var io_state = std.Io.Threaded.init(test_alloc, .{});
        defer io_state.deinit();
        const kp = crypto.sign.Ed25519.KeyPair.generate(io_state.io());
        try writeMemberKey(test_alloc, tio, data_dir, kp);
    }

    var node = try openNode(&env);
    defer node.deinit();
    try std.testing.expectEqual(@as(?u64, null), node.epoch());
    try std.testing.expectEqual(@as(?[16]u8, null), node.leader());

    const en = entry.Entry{
        .kind = .data,
        .journal = @as([16]u8, @splat(0)),
        .author = node.member_id,
        .author_seq = 1,
        .author_ts_ms = 0,
        .ttl_ms = 0,
        .payload_hash = entry.payloadHash("x"),
        .payload_len = 1,
        .payload_omitted = false,
        .signature = @as([64]u8, @splat(0)),
        .payload = "x",
    };
    try std.testing.expectError(error.NoEpoch, node.slotFor(&node.control, &en));
}

test "settingsAt reads the settings in force at a slot, not the ones in force now" {
    // PRD 0004 *Reading settings*: `settings()` and `journalSettings()` read
    // the fold at the head; the historical view answers "what was in force
    // when this slot was written?" from the same chain.
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;

    {
        const data_dir = try env.dataDir();
        try init(test_alloc, tio, data_dir, &.{}, "main", &fakeClock);
    }
    var node = try openNode(&env);
    defer node.deinit();
    const jid = node.journalIdByName("main").?;
    const cid = node.control.journal_id;

    // Cluster scope: `allowlist` (the schema default) then `prompt`, with
    // the head captured between the two so the older value is addressable.
    const admission = schema.keyIndex("cluster.admission").?;
    const allowlist = schema.enumValue(admission, "allowlist").?;
    const prompt = schema.enumValue(admission, "prompt").?;
    const before_change = node.head(cid).?;
    try node.changeSettings(cid, &.{.{ .key = admission, .value = .{ .enum_value = prompt } }});
    const after_change = node.head(cid).?;

    try std.testing.expectEqual(prompt, node.settings().get(admission).enum_value);

    var then = try node.settingsAt(before_change);
    defer then.deinit();
    try std.testing.expectEqual(allowlist, then.get(admission).enum_value);

    var now = try node.settingsAt(after_change);
    defer now.deinit();
    try std.testing.expectEqual(prompt, now.get(admission).enum_value);

    // A position past the head is the head state, and one before the genesis
    // is the schema defaults - neither is an error.
    var past = try node.settingsAt(.{ .epoch = after_change.epoch, .seq = after_change.seq + 99 });
    defer past.deinit();
    try std.testing.expectEqual(prompt, past.get(admission).enum_value);
    var pre = try node.settingsAt(.{ .epoch = 0, .seq = 0 });
    defer pre.deinit();
    try std.testing.expectEqual(allowlist, pre.get(admission).enum_value);

    // Journal scope: the same shape in the data journal's own chain.
    const ttl_default = schema.keyIndex("ttl.default_ms").?;
    const before_ttl = node.head(jid) orelse slot.Position{ .epoch = 0, .seq = 0 };
    try node.changeSettings(jid, &.{.{ .key = ttl_default, .value = .{ .u64 = 5000 } }});
    const after_ttl = node.head(jid).?;

    var ttl_then = (try node.journalSettingsAt(jid, before_ttl)).?;
    defer ttl_then.deinit();
    try std.testing.expectEqual(@as(u64, 0), ttl_then.getU64(ttl_default));
    var ttl_now = (try node.journalSettingsAt(jid, after_ttl)).?;
    defer ttl_now.deinit();
    try std.testing.expectEqual(@as(u64, 5000), ttl_now.getU64(ttl_default));

    // An unknown journal is null, not an error.
    try std.testing.expectEqual(
        @as(?schema.SettingsState, null),
        try node.journalSettingsAt(@as([16]u8, @splat(7)), after_ttl),
    );
}

test "a node signs with the key pair it holds now, not the one it opened with" {
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;
    try init(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock);
    const node = try openNode(&env);
    defer node.deinit();
    const jid = node.journalIdByName("main").?;
    const opened = node.keypair;
    for ([_]crypto.sign.Ed25519.KeyPair{ opened, .generate(tio), opened }) |pair| {
        node.keypair = pair;
        const en = try node.signData(jid, "payload", 0, 1);
        try std.testing.expectEqual((try entry.sign(pair, &en)).toBytes(), en.signature);
        try entry.verify(pair.public_key, &en);
    }
}

test "group recovery skips the slotted prefix and drains the remaining queue in order" {
    var env = TestEnv.init();
    defer env.deinit();
    test_now = 1_700_000_000_000;
    try init(test_alloc, tio, try env.dataDir(), &.{}, "main", &fakeClock);
    var jid: [16]u8 = undefined;
    {
        const node = try openNode(&env);
        defer node.deinit();
        jid = node.journalIdByName("main").?;
        const entries = [_]entry.Entry{
            try node.signData(jid, "one", 0, 1),
            try node.signData(jid, "two", 0, 2),
            try node.signData(jid, "three", 0, 3),
        };
        try node.queue.stageGroup(&entries);
        const sl = try node.slotFor(&node.journals.get(jid).?.fold, &entries[0]);
        try node.store.append(jid, &sl, &entries[0]);
    }
    for (0..2) |_| {
        const node = try openNode(&env);
        defer node.deinit();
        try std.testing.expectEqual(3, node.head(jid).?.seq);
        try std.testing.expectEqual(0, node.queue.queued_bytes);
        try std.testing.expectEqual(4, node.nextAuthorSeq(&node.journals.get(jid).?.fold));
    }
}

test "a checkpoint is stamped, and filled, by the clock its slot reads" {
    // The empty-set question is asked before the slot exists, so the clock
    // can move between the two. The set has to be the slot's: what a member
    // folds is computed from the slot's stamp.
    const Clock = struct {
        var at: i64 = 0;
        var step: i64 = 0;
        fn read(_: std.Io) i64 {
            defer at += step;
            return at;
        }
    };
    var env = TestEnv.init();
    defer env.deinit();
    Clock.at = 1000;
    Clock.step = 0;
    try init(test_alloc, tio, try env.dataDir(), &.{}, "main", &Clock.read);
    var node = try Node.open(test_alloc, tio, try env.dataDir(), .{ .now = &Clock.read });
    defer node.deinit();
    const j = node.journalIdByName("main").?;
    const enforce = schema.keyIndex("ttl.enforce").?;
    const ttl_action = schema.keyIndex("ttl.action").?;
    try node.changeSettings(j, &.{
        .{ .key = enforce, .value = .{ .enum_value = schema.enumValue(enforce, "per_entry").? } },
        .{ .key = ttl_action, .value = .{
            .enum_value = schema.enumValue(ttl_action, "delete").?,
        } },
    });
    const first = try node.append(j, "first", 100);
    const second = try node.append(j, "second", 105);
    const fold = &node.journals.get(j).?.fold;

    // Nothing is due yet: no entry is authored and the head stays.
    const head = fold.head;
    Clock.at = 1099;
    try node.checkpoint(j);
    try std.testing.expectEqual(head, fold.head);
    try std.testing.expectEqual(@as(usize, 0), fold.checkpoints.items.len);

    // Only `first` is due when the question is asked, both by the time the
    // slot is stamped. The fold and the compaction both take the slot's.
    Clock.at = 1100;
    Clock.step = 5;
    try node.checkpoint(j);
    Clock.step = 0;
    try std.testing.expectEqual(@as(usize, 1), fold.checkpoints.items.len);
    try std.testing.expect(fold.last_slot_ts_ms >= 1105);
    for ([_]entry.Id{ first, second }) |id| {
        const info = fold.entries.get(id).?;
        try std.testing.expect(info.removed);
        var buf: [512]u8 = undefined;
        const rec = (try node.store.read(j, info.position, &buf)).?;
        try std.testing.expect(rec.entry.?.payload_omitted);
    }
}
