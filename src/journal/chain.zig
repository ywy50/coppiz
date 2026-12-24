//! The fold and its validation rules (PRD 0001 phase 2).
//!
//! Everything the journal knows about itself is in the chain, folded
//! deterministically: membership and the epoch leader live in the cluster's
//! control journal, per-journal settings/stale/expiry in each data journal's
//! chain. `applyControl` and `applyData` are the pure rules every member
//! runs on a `(slot, entry)` pair before accepting it — a refusal names its
//! reason, and a bad entry is refused by every member independently, so a
//! single bad member cannot push it through.
//!
//! Kinds owned by PRD 0003 (`join`, `leave`, `epoch`, `merge`) fold here —
//! the rules live in `src/cluster/` (membership.zig, epoch.zig) and are
//! wired into `applyControl`; in a data journal they are refused
//! `wrong_journal_type` (they belong to the cluster's control chain). The
//! checkpoint settle rule (PRD 0002) refuses a checkpoint inside
//! `merge.settle_ms` of the last merge.
//!
//! `Replay` folds a stored journal. Its `Workers` check signatures and hashes
//! ahead on other threads, but only the folding thread refuses (ADR 0013).

const std = @import("std");
const ed25519 = @import("../crypto/ed25519.zig");
const crypto = std.crypto;
const sha256Many = @import("../crypto/hash.zig").sha256Many;
const entry = @import("entry.zig");
const slot = @import("slot.zig");
const segment = @import("segment.zig");
const schema = @import("../settings/schema.zig");
const validate = @import("../settings/validate.zig");
const settings_fold = @import("../settings/fold.zig");
const SettingsPayload = settings_fold.SettingsPayload;
const expiry = @import("expiry.zig");
const membership = @import("../cluster/membership.zig");
const epoch = @import("../cluster/epoch.zig");

// Read for every record, so found once, at compile time.
const k_max_entry_bytes = schema.keyIndex("journal.max_entry_bytes").?;
const k_allow_append = schema.keyIndex("journal.allow_append").?;

/// The refusals the fold can name. The error name *is* the refusal name;
/// `refusalName` maps it to the lowercase text used in messages and tests.
pub const Refusal = error{
    /// Entry or slot signature does not verify under the claimed author's /
    /// leader's key.
    BadSignature,
    /// Payload bytes do not hash to the signed payload_hash.
    BadPayloadHash,
    /// The slot's leader is not the current leader of its epoch.
    NotLeader,
    /// prev_slot_hash does not chain to this journal's verified head.
    BadPrevHash,
    /// (epoch, seq) continuity broken: a gap within an epoch, a seq that
    /// does not restart at 1 for a new epoch, or a first slot in the wrong
    /// epoch.
    BadPosition,
    /// slot_ts_ms went backwards in the chain.
    BadTimestamp,
    /// author_seq at or below the author's last, with a different hash.
    DuplicateConflict,
    /// The entry's author is not a member of the cluster.
    UnknownAuthor,
    /// The entry names a journal whose id does not match the chain it is in.
    WrongJournal,
    /// A stale mark names an entry this journal has never slotted.
    UnknownTarget,
    /// A stale mark authored by someone other than the target's author.
    NotAuthor,
    /// A stale mark while the journal has stale.enforce = off.
    StalenessDisabled,
    /// A settings entry whose changes fail the cross-key rules.
    InvalidSettings,
    /// A settings entry naming a key the schema does not have.
    UnknownSetting,
    /// A settings entry touching a key that is not live-changeable now.
    NotLiveChangeable,
    /// A settings entry whose key scope does not match its declared scope.
    ScopeMismatch,
    /// A payload larger than journal.max_entry_bytes.
    TooLarge,
    /// A data entry for a journal with journal.allow_append = false: the
    /// journal is frozen (RFC 0019).
    JournalFrozen,
    /// A join naming a key already a member (PRD 0003).
    AlreadyMember,
    /// A malformed join entry: bad payload, or a member id that does not
    /// derive from the claimed key.
    BadJoin,
    /// A malformed leave entry: unknown target, or authored by neither the
    /// target nor the leader.
    BadLeave,
    /// A malformed epoch entry: bad payload, wrong epoch number, or a
    /// claimed leader the chain cannot verify.
    BadEpoch,
    /// A malformed merge entry: bad payload, or a branch the fold cannot
    /// reconcile.
    BadMerge,
    /// A checkpoint within merge.settle_ms of the last merge.
    MergeSettling,
    /// A control-journal-only entry (genesis, create_journal, settings) or a
    /// data entry inside the control journal.
    WrongJournalType,
    /// A create_journal for a journal id the cluster already has.
    JournalExists,
    /// A create_journal with an empty or over-long name.
    BadJournalName,
    /// A create_journal past cluster.max_journals.
    TooManyJournals,
    /// A malformed or misplaced genesis entry.
    BadGenesis,
    /// A checkpoint whose expire_through is past its own slot.
    BadCheckpoint,
    /// A control entry (stale, checkpoint, settings) with a malformed payload.
    BadControlPayload,
    /// A control entry other than the genesis offered to a fold that has no
    /// epoch yet: there is no leader to validate its slot against.
    NoEpoch,
};

pub const ApplyError = error{OutOfMemory} || Refusal;

/// Refusal names, lowercase, for messages, the CLI and the G3 "named by
/// position" reports.
pub fn refusalName(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.BadSignature => "bad_signature",
        error.BadPayloadHash => "bad_payload_hash",
        error.NotLeader => "not_leader",
        error.BadPrevHash => "bad_prev_hash",
        error.BadPosition => "bad_position",
        error.BadTimestamp => "bad_timestamp",
        error.DuplicateConflict => "duplicate_conflict",
        error.UnknownAuthor => "unknown_author",
        error.WrongJournal => "wrong_journal",
        error.UnknownTarget => "unknown_target",
        error.NotAuthor => "not_author",
        error.StalenessDisabled => "staleness_disabled",
        error.InvalidSettings => "invalid_settings",
        error.UnknownSetting => "unknown_setting",
        error.NotLiveChangeable => "not_live_changeable",
        error.ScopeMismatch => "scope_mismatch",
        error.TooLarge => "too_large",
        error.JournalFrozen => "journal_frozen",
        error.AlreadyMember => "already_member",
        error.BadJoin => "bad_join",
        error.BadLeave => "bad_leave",
        error.BadEpoch => "bad_epoch",
        error.BadMerge => "bad_merge",
        error.MergeSettling => "merge_settling",
        error.WrongJournalType => "wrong_journal_type",
        error.JournalExists => "journal_exists",
        error.BadJournalName => "bad_journal_name",
        error.TooManyJournals => "too_many_journals",
        error.BadGenesis => "bad_genesis",
        error.BadCheckpoint => "bad_checkpoint",
        error.BadControlPayload => "bad_control_payload",
        error.NoEpoch => "no_epoch",
        else => null,
    };
}

/// A member's 128-bit id is derived from its Ed25519 public key (first 16
/// bytes of the key's SHA-256), so the id cannot be chosen to collide (PRD
/// 0003 *Identity*).
pub fn deriveMemberId(public_key: [32]u8) [16]u8 {
    var hash: [32]u8 = undefined;
    crypto.hash.sha2.Sha256.hash(&public_key, &hash, .{});
    return hash[0..16].*;
}

/// Upper bound on a journal name (the name is a mutable setting; ids are
/// never names — see PRD 0001 *Storage*).
pub const max_journal_name = 256;

pub const Member = struct {
    id: [16]u8,
    public_key: [32]u8,
    /// The slot of the member's join (or genesis, for the founder); earlier
    /// = more senior. This is the whole unspoofable-join answer (RFC 0002):
    /// seniority is a chain position, never a reported timestamp.
    seniority: slot.Position,
    /// The address the member advertised in its join (owned); the founder
    /// advertises the empty string. An `authorities` entry may name it.
    address: []const u8,
};

pub const EpochState = struct {
    number: u64,
    leader: [16]u8,
    /// Why the epoch opened; "genesis" for epoch 1, otherwise the reason
    /// list PRD 0003 defines. Not owned.
    reason: []const u8,
};

/// One term of the control chain: the epoch number and the member that led
/// it. The control fold keeps the whole sequence, because a data journal's
/// record has to be authorized against the leader of the term *its own slot*
/// names, which the single `epoch` field cannot answer once the term has
/// moved on (bug 2026-08-28-sweep3-pre-failover-settings-replay).
pub const EpochLeader = struct {
    number: u64,
    leader: [16]u8,
};

pub const JournalMeta = struct {
    id: [16]u8,
    name: []const u8, // owned
    created_at: slot.Position,
};

pub const AuthorState = struct {
    /// The highest author_seq this journal has slotted for the author; the
    /// next append uses last_seq + 1. Dedup of redeliveries consults the
    /// entries table, which records every entry's bytes.
    last_seq: u64,
};

/// What the fold knows about one slotted entry. `expires_at_ms` and
/// `ttl_action` are fixed at slotting from the settings in force then (a
/// settings entry takes effect only for slots after it); the `stale_` fields
/// record the author-mark chain event. Everything else a read needs —
/// stale-by-TTL, expired, visible — is derived in expiry.zig from these
/// facts and the read-time clock.
pub const EntryInfo = struct {
    position: slot.Position,
    slot_ts_ms: u64,
    entry_hash: [32]u8,
    payload_len: u32,
    expires_at_ms: ?u64,
    ttl_action: expiry.TtlAction,
    stale_marked: bool,
    stale_position: ?slot.Position,
    removed: bool,
    /// Only data can be removed: the fold needs what the other kinds say.
    kind: entry.Kind = .data,
};

/// The folded state of one journal's chain. The same type serves the
/// cluster's control journal (scope .cluster; members, epoch, journals) and
/// each data journal (scope .journal; journal settings, stale/checkpoint
/// state). Owns everything the chain produced.
pub const FoldState = struct {
    allocator: std.mem.Allocator,
    journal_id: [16]u8,
    is_control: bool,

    head: ?slot.Position,
    head_slot_hash: [32]u8,
    last_slot_ts_ms: u64,

    settings: schema.SettingsState,
    authors: std.AutoHashMap([16]u8, AuthorState),
    entries: std.AutoHashMap(entry.Id, EntryInfo),

    // cluster scope (control journal only):
    members: std.ArrayListUnmanaged(Member),
    epoch: ?EpochState,
    /// Members that have left, without their addresses. What they wrote or
    /// slotted before is still checked with their keys. Not part of `hash`: it
    /// follows from the chain.
    former: std.ArrayListUnmanaged(Member) = .empty,
    /// Every term this control chain has opened, in chain order. Derived
    /// from the chain (so every member that folded it agrees) and therefore
    /// not part of `hash`, exactly as `may_expire_delete` is not.
    epoch_leaders: std.ArrayListUnmanaged(EpochLeader),
    journals: std.AutoHashMap([16]u8, JournalMeta),
    /// The last merge entry's slot, when a merge has happened; the
    /// checkpoint settle rule (PRD 0002) refuses a checkpoint until
    /// merge.settle_ms has passed since it.
    last_merge: ?MergeFact,

    // journal scope (data journals only):
    checkpoints: std.ArrayListUnmanaged(slot.Position),
    /// Whether any entry this fold has seen carries frozen facts a
    /// checkpoint could act on. `removalSet` decides per entry from the
    /// `expires_at`/`ttl_action` stamped at slot time, so the "nothing can
    /// be removed" fast path has to be answered from those stamps and not
    /// from the current settings (bug
    /// 2026-08-30-removal-guard-reads-live-settings). Both are monotone:
    /// once true they stay true, which costs a redundant candidates pass
    /// on a journal whose removable entries are all already removed, and
    /// never skips a pass that would find something. They are derived from
    /// the entries table, so they are not part of `hash`.
    may_expire_delete: bool,
    may_remove_stale: bool,

    /// What checkpoints may still remove. It is built at the first one that
    /// can remove anything, so that a journal without any pays nothing.
    removable: ?Removable = null,

    /// Leaves `entries` empty. That is most of a fold's memory, and as long
    /// as no entry expires, is marked stale or comes twice, the table only
    /// repeats what the journal says. `Replay.plain_only` stops a replay
    /// that meets such a record, to start again with the table.
    lean: bool = false,

    /// Some record had no entry any more, so an id nobody knows may be one
    /// that a checkpoint erased (`ttl.retain = none`).
    erased: bool = false,

    /// Threads that batches of this fold share. Whoever sets it keeps it
    /// alive and clears it first; without it each batch starts its own.
    workers: ?*Workers = null,

    pub const MergeFact = struct {
        position: slot.Position,
        slot_ts_ms: u64,
    };

    pub fn init(allocator: std.mem.Allocator, is_control: bool, journal_id: [16]u8) !FoldState {
        return .{
            .allocator = allocator,
            .journal_id = journal_id,
            .is_control = is_control,
            .head = null,
            .head_slot_hash = slot.genesis_prev,
            .last_slot_ts_ms = 0,
            .settings = try schema.SettingsState.initDefaults(allocator),
            .authors = std.AutoHashMap([16]u8, AuthorState).init(allocator),
            .entries = std.AutoHashMap(entry.Id, EntryInfo).init(allocator),
            .members = .empty,
            .epoch = null,
            .epoch_leaders = .empty,
            .journals = std.AutoHashMap([16]u8, JournalMeta).init(allocator),
            .last_merge = null,
            .checkpoints = .empty,
            .may_expire_delete = false,
            .may_remove_stale = false,
        };
    }

    pub fn deinit(self: *FoldState) void {
        self.settings.deinit();
        self.authors.deinit();
        self.entries.deinit();
        for (self.members.items) |member| self.allocator.free(member.address);
        self.members.deinit(self.allocator);
        self.former.deinit(self.allocator);
        self.epoch_leaders.deinit(self.allocator);
        var journal_it = self.journals.valueIterator();
        while (journal_it.next()) |meta| self.allocator.free(meta.name);
        self.journals.deinit();
        self.checkpoints.deinit(self.allocator);
        if (self.removable) |*removable| removable.deinit(self.allocator);
        self.* = undefined;
    }

    /// The member that led epoch `number`, or null for a term this fold has
    /// not folded an epoch entry for. Null is not a refusal: the caller
    /// treats an unknown term the conservative way it treated a non-current
    /// leader before this list existed.
    pub fn leaderOfEpoch(self: *const FoldState, number: u64) ?[16]u8 {
        for (self.epoch_leaders.items) |term| {
            if (term.number == number) return term.leader;
        }
        return null;
    }

    /// Records the current `epoch` as a term of this chain. Called from the
    /// two places that open one - the genesis and a folded `epoch` entry -
    /// so the list is exactly the chain's terms, in order. Idempotent on the
    /// number, so a redelivered epoch entry does not duplicate a term.
    fn recordEpochLeader(self: *FoldState) ApplyError!void {
        const ep = self.epoch orelse return;
        if (self.leaderOfEpoch(ep.number) != null) return;
        try self.epoch_leaders.append(self.allocator, .{
            .number = ep.number,
            .leader = ep.leader,
        });
    }

    pub fn memberById(self: *const FoldState, id: [16]u8) ?Member {
        for (self.members.items) |member| {
            if (std.mem.eql(u8, &member.id, &id)) return member;
        }
        return null;
    }

    /// A member, or one that has left.
    pub fn memberEver(self: *const FoldState, id: [16]u8) ?Member {
        if (self.memberById(id)) |member| return member;
        for (self.former.items) |member| {
            if (std.mem.eql(u8, &member.id, &id)) return member;
        }
        return null;
    }

    /// The member count the whole-state settings rules see (the
    /// authorities-empty exception at n = 1, PRD 0004).
    pub fn memberCount(self: *const FoldState) u32 {
        return @intCast(self.members.items.len);
    }

    /// The member table as settings whole-state views (id + address), for
    /// the authority-resolvability rule (bug
    /// 2026-08-28-sweep3-ghost-authority-strand). `exclude` drops one member
    /// (the leave path validates the would-be post-removal state). The
    /// caller owns the slice.
    pub fn memberViews(
        self: *const FoldState,
        allocator: std.mem.Allocator,
        exclude: ?[16]u8,
    ) ![]validate.MemberView {
        const excluded = if (exclude) |id| self.memberById(id) != null else false;
        const count = self.members.items.len - @intFromBool(excluded);
        const views = try allocator.alloc(validate.MemberView, count);
        errdefer allocator.free(views);
        var i: usize = 0;
        for (self.members.items) |m| {
            if (exclude) |id| {
                if (std.mem.eql(u8, &m.id, &id)) continue;
            }
            views[i] = .{ .id = m.id, .address = m.address };
            i += 1;
        }
        return views;
    }

    /// Validates and folds one `(slot, entry)` of the control journal's
    /// chain. On refusal, the fold is untouched.
    pub fn applyControl(
        self: *FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
    ) ApplyError!void {
        try self.checkChainContinuity(sl);
        // The leader signed the slot for one entry. Both signatures can hold
        // on their own, so only this ties the two together.
        const bound = std.mem.eql(u8, &sl.entry_hash, &entry.entryHash(en));
        if (en.kind == .genesis) {
            try self.applyGenesis(sl, en);
            return;
        }
        if (!std.mem.eql(u8, &en.journal, &self.journal_id)) return error.WrongJournal;
        // A chainless member's control fold has the zero journal id and no
        // epoch, and the check above passes for a record whose journal id is
        // also all zeros. Unwrapping the epoch there is a panic on bytes a
        // peer chose (bug 2026-08-29-chainless-member-null-epoch-panic): only
        // a genesis, handled above, may fold into an epoch-less control chain.
        const ep = self.epoch orelse return error.NoEpoch;
        const leader = ep.leader;

        // After a merge, the surviving leader re-slots the losing branch's
        // control entries (PRD 0003 *Partition and merge*; OQ 33). Their
        // slots are signed by the current leader, but the entries are not
        // the leader's — or they are the losing branch's `epoch` re-slotted
        // at the current epoch number, which the live epoch rule would
        // refuse as stale. The re-slot rule applies them as no-ops, or with
        // the idempotent join/leave variants. The test is sound by
        // construction: an entry the live rule accepts — leader-authored, or
        // a genuinely new epoch — never matches it, so a merged chain replays
        // identically after a restart without any side channel.
        const reslotted_epoch = en.kind == .epoch and sl.epoch == ep.number;
        const reslotted_entry = en.kind != .epoch and !std.mem.eql(u8, &en.author, &leader);
        if (reslotted_epoch or reslotted_entry) {
            if (!bound) return error.BadSignature;
            try self.applyControlReslotted(sl, en);
            return;
        }

        if (en.kind == .epoch) {
            // The epoch entry opens the new leader's term, so its slot is
            // signed by the *claimed* leader, not the current one (PRD 0003
            // *Epochs*); epoch.zig owns the special path. The liveness
            // half — the claimed leader must be what `leader(...)` returns
            // for the caller's liveness view — is checked by the caller
            // before offering the entry to the fold; a member that disagrees
            // keeps its previous view (that is a partition).
            if (!bound) return error.BadSignature;
            try epoch.applyEpoch(self, sl, en);
            // The term the entry opened, kept for the data journals: their
            // records outlive the term that slotted them (bug
            // 2026-08-28-sweep3-pre-failover-settings-replay). A re-slotted
            // epoch entry is a no-op above and never reaches here, so the
            // losing branch's terms stay out of the list.
            try self.recordEpochLeader();
            return;
        }
        if (!std.mem.eql(u8, &sl.leader, &leader)) return error.NotLeader;
        const leader_member = self.memberById(leader) orelse return error.NotLeader;
        try verifySlotSignature(leader_member, sl);
        try checkEntrySignature(self, en);
        if (!bound) return error.BadSignature;
        try self.checkAuthorSeq(en);
        switch (en.kind) {
            .create_journal => try self.applyCreateJournal(sl, en),
            .settings => try self.applyClusterSettings(sl, en),
            .join => try membership.applyJoin(self, sl, en),
            .leave => try membership.applyLeave(self, en),
            .merge => try epoch.applyMerge(self, sl, en),
            .data, .stale, .checkpoint => return error.WrongJournalType,
            .genesis => unreachable, // handled above
            .epoch => unreachable, // handled above
        }
        try self.registerEntry(sl, en);
    }

    /// Folds one `(slot, entry)` of the control journal as a re-slot after a
    /// merge (PRD 0003 *Partition and merge*): the entry is unchanged and
    /// its id never moves, only its position does. `join` and `leave`
    /// re-slot with their normal validation and effect — the survivor's fold
    /// never saw the losing branch, so it must not accept what it would
    /// refuse live (membership.zig `applyJoinReslotted` /
    /// `applyLeaveReslotted`); `create_journal` with its normal rule;
    /// `data` is refused (the control chain has no data entries).
    /// `settings`, `stale`, `checkpoint`, `epoch` and `merge` re-slot as
    /// no-ops: the survivor's settings value wins (OQ 33), the losing
    /// branch's cleanup and branch mechanics have already served their
    /// purpose, and re-applying them at a new position would be wrong. The
    /// bytes are still validated — signature, payload hash, author — so a
    /// re-slot cannot smuggle anything a normal entry could not.
    pub fn applyControlReslotted(
        self: *FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
    ) ApplyError!void {
        try self.checkChainContinuity(sl);
        if (!std.mem.eql(u8, &en.journal, &self.journal_id)) return error.WrongJournal;
        // Same guard as `applyControl`: a re-slot reaches a chainless fold by
        // the same route (bug 2026-08-29-chainless-member-null-epoch-panic).
        const leader = (self.epoch orelse return error.NoEpoch).leader;
        if (!std.mem.eql(u8, &sl.leader, &leader)) return error.NotLeader;
        const leader_member = self.memberById(leader) orelse return error.NotLeader;
        try verifySlotSignature(leader_member, sl);
        try checkEntrySignature(self, en);
        try self.checkAuthorSeq(en);
        switch (en.kind) {
            .join => try membership.applyJoinReslotted(self, sl, en),
            .leave => try membership.applyLeaveReslotted(self, en),
            .create_journal => try self.applyCreateJournalReslotted(sl, en),
            .settings, .stale, .checkpoint, .epoch, .merge => {},
            .data => return error.WrongJournalType,
            .genesis => return error.BadGenesis,
        }
        try self.registerEntry(sl, en);
    }

    /// Validates and folds one `(slot, entry)` of a data journal's chain.
    /// `cluster` is the control journal's fold, which owns the membership,
    /// the epoch leader and the journal registry.
    pub fn applyData(
        self: *FoldState,
        cluster: *const FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
    ) ApplyError!void {
        try self.applyDataChecked(cluster, sl, en, .live, &Facts.of(sl, en));
    }

    /// `applyData` for a record the leader has already accepted: one from a
    /// peer, or from this member's own store. Such a record may be a stale
    /// mark for an entry that a checkpoint has since erased.
    pub fn applyAccepted(
        self: *FoldState,
        cluster: *const FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
    ) ApplyError!void {
        try self.applyDataChecked(cluster, sl, en, .accepted, &Facts.of(sl, en));
    }

    /// Sets ok[i] where both signatures and the payload hash of records[i]
    /// hold, as `applyData` would find them under this control chain. The
    /// others stay as they are.
    pub fn verifyAhead(
        cluster: *const FoldState,
        records: []const segment.Record,
        ok: []bool,
    ) void {
        verifyRange(cluster, records, ok);
    }

    /// `applyData`, or `applyAccepted` for a record the leader took before,
    /// after `verifyAhead` accepted the record under the same control chain.
    pub fn applyDataVerified(
        self: *FoldState,
        cluster: *const FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
        from: enum { me, leader },
    ) ApplyError!void {
        var facts = Facts.of(sl, en);
        facts.verified = true;
        const origin: Origin = if (from == .me) .live else .accepted;
        try self.applyDataChecked(cluster, sl, en, origin, &facts);
    }

    /// Where a record comes from: just authored, accepted before, or slotted
    /// again after a merge.
    pub const Origin = enum { live, accepted, reslotted };

    /// The merge re-slot rule for data journals (PRD 0003 *Partition and
    /// merge*; OQ 33): `data` folds normally — the entries-table dedup makes
    /// a redelivered re-slot idempotent (OQ 11) — while journal-scoped
    /// `settings`, `checkpoint` and `stale` re-slot as no-ops, mirroring
    /// `applyControlReslotted`: the survivor's journal settings win, and the
    /// losing branch's cleanup records already served their purpose on the
    /// losing side. The author checks cannot hold (the author is the losing
    /// branch's leader), so they are skipped, but the slot signature, entry
    /// signature and bytes are still validated — a re-slot cannot smuggle
    /// anything a normal entry could not (bug
    /// 2026-08-29-merge-data-reslot-refusals).
    pub fn applyDataReslotted(
        self: *FoldState,
        cluster: *const FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
    ) ApplyError!void {
        try self.applyDataChecked(cluster, sl, en, .reslotted, &Facts.of(sl, en));
    }

    const Mode = enum { reopen, prefix, group };
    const window = 1024;

    /// Folds the records of `bytes`, which must stay alive until this returns.
    /// A later decode failure never hides an earlier refusal.
    pub fn replayData(
        self: *FoldState,
        cluster: *const FoldState,
        bytes: []const u8,
        mode: Mode,
    ) (ApplyError || segment.RecordError || error{Corrupt})!void {
        if (bytes.len == 0) return;
        self.replayAll(cluster, bytes, &.{}, mode) catch |err| switch (err) {
            // Only `Store.replayChunks` asks for these.
            error.NeedsEntries, error.ScanPastPosition => unreachable,
            else => |e| return e,
        };
    }

    /// Folds what is given as bytes or as decoded records.
    fn replayAll(
        self: *FoldState,
        cluster: *const FoldState,
        bytes: []const u8,
        records: []const segment.Record,
        mode: Mode,
    ) Replay.Error!void {
        const first = @max(Replay.recordLen(bytes) orelse 0, segment.slotOnlyRecordSize());
        var size = bytes.len;
        for (records) |*rec| size += if (rec.entry) |en| en.payload.len else 0;
        const work = Replay.workOf(records.len + bytes.len / first, size);
        var own: Workers = .{ .allocator = self.allocator };
        defer own.deinit();
        var replay = try Replay.init(self, cluster, mode, &own, work);
        defer replay.deinit();
        _ = try replay.feed(bytes, true);
        var rest = records;
        while (rest.len != 0) {
            var n: usize = 0;
            size = 0;
            while (n < @min(rest.len, replay.workers.grain) and size < Grain.enough) : (n += 1)
                size += if (rest[n].entry) |en| en.payload.len else 0;
            try replay.publish(&.{}, rest[0..n]);
            rest = rest[n..];
        }
        try replay.finish();
    }

    /// Sets ok[i] where `verifySlotSignature` and `checkEntrySignature` would
    /// both pass, checking the signatures in batches.
    fn verifyRange(cluster: *const FoldState, records: []const segment.Record, ok: []bool) void {
        const chunk = 128;
        var payloads: [chunk][]const u8 = undefined;
        var hashes: [chunk][32]u8 = undefined;
        var at: usize = 0;
        while (at < records.len) : (at += chunk) {
            const n = @min(chunk, records.len - at);
            for (records[at..][0..n], payloads[0..n]) |*rec, *payload|
                payload.* = if (rec.entry) |*en| en.payload else "";
            sha256Many(payloads[0..n], hashes[0..n]);
            verifyHashed(chunk, cluster, records[at..][0..n], hashes[0..n], ok[at..][0..n]);
        }
    }

    /// `verifyRange` given the SHA-256 of every payload.
    fn verifyHashed(
        comptime chunk: usize,
        cluster: *const FoldState,
        records: []const segment.Record,
        payload_hashes: []const [32]u8,
        ok: []bool,
    ) void {
        var keys: [chunk][2][32]u8 = undefined;
        var slots: [chunk][slot.encoded_len]u8 = undefined;
        var headers: [chunk][entry.header_len]u8 = undefined;
        var items: [2 * chunk]ed25519.Item = undefined;
        var accepted: [2 * chunk]bool = undefined;
        var index: [chunk]usize = undefined;
        var at: usize = 0;
        while (at < records.len) : (at += chunk) {
            var n: usize = 0;
            for (records[at..@min(at + chunk, records.len)], at..) |*rec, i| {
                const en = if (rec.entry) |*e| e else continue;
                const leader = cluster.memberEver(rec.slot.leader) orelse continue;
                const author = cluster.memberEver(en.author) orelse continue;
                for ([_][32]u8{ leader.public_key, author.public_key }) |key| {
                    _ = crypto.sign.Ed25519.PublicKey.fromBytes(key) catch break;
                } else {
                    if (!en.payload_omitted and
                        !std.mem.eql(u8, &en.payload_hash, &payload_hashes[i]))
                        continue;
                    keys[n] = .{ leader.public_key, author.public_key };
                    slot.encode(&rec.slot, &slots[n]);
                    entry.encodeHeader(en, &headers[n]);
                    items[2 * n] = .{
                        .signature = &rec.slot.signature,
                        .message = slots[n][0..slot.signed_region_len],
                        .key = &keys[n][0],
                    };
                    items[2 * n + 1] = .{
                        .signature = &en.signature,
                        .message = entry.signedRegion(&headers[n]),
                        .key = &keys[n][1],
                    };
                    index[n] = i;
                    n += 1;
                }
            }
            ed25519.accept(items[0 .. 2 * n], accepted[0 .. 2 * n]);
            for (index[0..n], 0..) |i, j| ok[i] = accepted[2 * j] and accepted[2 * j + 1];
        }
    }

    /// Folds records the caller has already decoded, in order.
    pub fn applyBatch(
        self: *FoldState,
        cluster: *const FoldState,
        records: []const segment.Record,
        mode: Mode,
    ) (ApplyError || error{Corrupt})!void {
        if (records.len > window) return error.TooLarge;
        self.replayAll(cluster, &.{}, records, mode) catch |err| switch (err) {
            // Nothing is decoded here, and only `Store.replayChunks` asks
            // for the last two.
            error.BadCrc,
            error.BadMagic,
            error.TrailingBytes,
            error.Truncated,
            error.UnknownKind,
            error.UnsupportedVersion,
            error.NeedsEntries,
            error.ScanPastPosition,
            => unreachable,
            else => |e| return e,
        };
    }

    fn applyRecord(
        self: *FoldState,
        cluster: *const FoldState,
        rec: *const segment.Record,
        facts: *const Facts,
        mode: Mode,
    ) (ApplyError || error{Corrupt})!void {
        const sl = &rec.slot;
        const en = if (rec.entry) |*e| e else {
            try self.checkChainContinuity(sl);
            self.setHead(sl, facts.slot_hash);
            self.erased = true;
            return;
        };
        if (mode == .prefix and !std.mem.eql(u8, &sl.entry_hash, &facts.entry_hash))
            return error.Corrupt;
        if (cluster.epoch == null or sl.epoch > cluster.epoch.?.number) {
            // A losing branch truncates its control fold first; its own data
            // records from the divergent epoch still sit in the store until
            // the survivor fetches them (merge_ack) and re-slots them into
            // the merged chain. A control chain with no epoch entry yet
            // cannot validate data at all, so that is skipped too.
            if (mode == .reopen) return;
            return error.BadPosition;
        }
        const origin: Origin = if (mode == .group) .live else .accepted;
        try self.applyDataChecked(cluster, sl, en, origin, facts);
    }

    /// Whether some entry was ever stamped or marked, so that a read has to
    /// ask the table which ones to show.
    pub fn hidesEntries(self: *const FoldState) bool {
        return self.may_expire_delete or self.may_remove_stale;
    }

    fn applyDataChecked(
        self: *FoldState,
        cluster: *const FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
        origin: Origin,
        facts: *const Facts,
    ) ApplyError!void {
        try self.admit(cluster, sl, en, origin, facts);
        try self.registerHashed(sl, en, facts);
    }

    /// The first half of folding a `data` entry: all that can refuse it. The
    /// fold does not change before `registerData`, so the record can go into
    /// the store in between, and a write that fails leaves both without it.
    /// `verified` says that `verifyAhead` accepted the record.
    pub fn admitData(
        self: *FoldState,
        cluster: *const FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
        origin: Origin,
        verified: bool,
    ) ApplyError!Facts {
        if (en.kind != .data) return error.WrongJournalType;
        var facts = Facts.of(sl, en);
        facts.verified = verified;
        try self.admit(cluster, sl, en, origin, &facts);
        return facts;
    }

    /// The second half. Only running out of memory can stop it.
    pub fn registerData(
        self: *FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
        facts: *const Facts,
    ) ApplyError!void {
        try self.registerHashed(sl, en, facts);
    }

    /// Validates a record, and does what kinds other than `data` do.
    fn admit(
        self: *FoldState,
        cluster: *const FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
        origin: Origin,
        facts: *const Facts,
    ) ApplyError!void {
        const reslotted = origin == .reslotted;
        try self.checkChainContinuity(sl);
        // A future term's record is refused: the control chain has to come
        // first. Taken, it was skipped by the next open, stayed in the file,
        // and the first record after it broke the journal for good. A *past*
        // term's record is the pre-failover data a follower kept when a new
        // leader was elected — it stays valid and folds against the later
        // control.
        if (sl.epoch > cluster.epoch.?.number) return error.BadPosition;
        // The slot's leader must be a member whose signature verifies; it
        // does not have to be the *current* leader, because data written
        // before a failover keeps its original term's leader (the merge
        // re-slots it into the new term). The entry's author is still
        // checked against the member table, so nothing a non-member could
        // sign gets in.
        const slot_leader = cluster.memberEver(sl.leader) orelse return error.NotLeader;
        if (!facts.verified) try verifySlotSignature(slot_leader, sl);
        if (!std.mem.eql(u8, &en.journal, &self.journal_id)) return error.WrongJournal;
        // Only a member writes anything new. What was slotted while its author
        // was one stays: this fold sees the members of today.
        if (origin == .live and cluster.memberById(en.author) == null) return error.UnknownAuthor;
        if (!facts.verified) try checkEntrySignature(cluster, en);
        if (!std.mem.eql(u8, &sl.entry_hash, &facts.entry_hash)) return error.BadSignature;
        try self.checkAuthorSeq(en);
        // These two limits are for the leader that takes a new entry. Its slot
        // says that it did, and in a merge the entry may come from a side where
        // the settings were others: they do not take back what is slotted.
        const max_bytes = self.settings.getU64(k_max_entry_bytes);
        if (origin == .live and en.payload.len > max_bytes) return error.TooLarge;
        if (reslotted) {
            switch (en.kind) {
                // Journal-scoped settings and checkpoints from the losing
                // branch re-slot as no-ops (OQ 33).
                .data, .settings, .checkpoint => {},
                .stale => try self.markStale(sl, en),
                else => return error.WrongJournalType,
            }
        } else {
            switch (en.kind) {
                // A frozen journal (RFC 0019 option A) takes no new data.
                // Only `data` is refused: the freeze has to be reversible,
                // so a `settings` entry must still fold, and the entries
                // already in the journal still have to expire away, which
                // is `stale` and `checkpoint`.
                .data => if (origin == .live and !self.settings.getBool(
                    k_allow_append,
                )) return error.JournalFrozen,
                // A journal-scoped `settings` or `checkpoint` is
                // leader-authored, so the record is live exactly when its
                // author led the term *its own slot* names. `doMergeData`
                // stamps a re-slot with the survivor's current epoch and
                // leaves the losing branch's author alone, so a re-slot
                // never matches.
                //
                // The re-slot has to be inferred here because the wire flag
                // that carries it is not on disk. `applyReplicated` writes a
                // re-slotted record to the store like any other, and every
                // path that reads one back folds it as live: `foldJournal`
                // on open and refold, and `onSyncPage` on backfill. Without
                // the inference the survivor cannot reopen the directory it
                // just wrote, and no peer can backfill the journal (bug
                // 2026-08-31-data-reslot-cannot-be-replayed). `applyControl`
                // infers a control re-slot the same way and for the same
                // reason.
                //
                // The term, not the *current* leader, is what the test has
                // to be against. A data journal is folded against the
                // control fold as it stands at the end of the chain, so
                // after a failover a record a follower wrote before it -
                // its own history, never re-slotted by anyone - has an
                // author who is no longer the leader. Comparing against the
                // current leader read that as a merge re-slot and dropped
                // it, so the settings and checkpoints of every journal
                // silently reverted on the first restart after a failover
                // while members that did not restart kept them (bug
                // 2026-08-28-sweep3-pre-failover-settings-replay).
                //
                // A term this fold has no epoch entry for cannot be
                // authorized at all, so it stays a no-op - the conservative
                // side, and what the current-leader test did for it. The
                // slot signature, the entry signature and the member check
                // above are unchanged, and `leaderOfEpoch` only ever names
                // a member that led a term of this chain, so this admits
                // nothing a re-slot could not already carry: a member that
                // never led cannot reach the apply by self-signing a slot.
                .settings, .checkpoint => {
                    if (cluster.leaderOfEpoch(sl.epoch)) |term_leader| {
                        if (std.mem.eql(u8, &en.author, &term_leader)) {
                            if (en.kind == .settings) {
                                try self.applyJournalSettings(sl, en, cluster, term_leader);
                            } else {
                                try self.applyCheckpoint(sl, en, cluster, term_leader, origin);
                            }
                        }
                        // Otherwise a merge re-slot: a no-op, exactly as
                        // the reslotted branch above.
                    }
                },
                // A leader marks only what it wrote itself, so one by anybody
                // else is a re-slot here too.
                .stale => if (std.meta.eql(
                    cluster.leaderOfEpoch(sl.epoch),
                    @as(?[16]u8, en.author),
                )) try self.applyStale(sl, en, origin) else try self.markStale(sl, en),
                .genesis, .create_journal => return error.WrongJournalType,
                .join, .leave, .epoch, .merge => return error.WrongJournalType,
            }
        }
    }

    pub fn checkChainContinuity(self: *const FoldState, sl: *const slot.Slot) Refusal!void {
        if (!std.mem.eql(u8, &sl.prev_slot_hash, &self.head_slot_hash)) return error.BadPrevHash;
        if (sl.slot_ts_ms < self.last_slot_ts_ms) return error.BadTimestamp;
        if (self.head) |head| {
            const dense = if (sl.epoch == head.epoch)
                sl.seq == head.seq + 1
            else
                sl.epoch > head.epoch and sl.seq == 1;
            if (!dense) return error.BadPosition;
        } else if (sl.seq != 1) {
            return error.BadPosition;
        }
    }

    /// Advances the chain head over a slot-only record — the slot a
    /// `retain = none` compaction keeps when it drops the entry (PRD 0002).
    /// The fold cannot skip it: the next full record chains to this slot's
    /// hash, and a head that never moved would refuse it with BadPrevHash on
    /// reopen (bug 2026-08-28-retain-none-reopen-badprevhash). Only the head
    /// facts move — there is no entry to register.
    pub fn advanceHead(self: *FoldState, sl: *const slot.Slot) Refusal!void {
        try self.checkChainContinuity(sl);
        self.setHead(sl, slot.slotHash(sl));
        self.erased = true;
    }

    fn setHead(self: *FoldState, sl: *const slot.Slot, slot_hash: [32]u8) void {
        self.head = sl.position();
        self.head_slot_hash = slot_hash;
        self.last_slot_ts_ms = sl.slot_ts_ms;
    }

    pub fn verifySlotSignature(member: Member, sl: *const slot.Slot) Refusal!void {
        const pk = crypto.sign.Ed25519.PublicKey.fromBytes(member.public_key) catch
            return error.BadSignature;
        verifySlot(pk, sl) catch return error.BadSignature;
    }

    /// `slot.verify` and `entry.verify` through the faster verifier, whose
    /// verdicts and errors are std's.
    fn verifySlot(pk: crypto.sign.Ed25519.PublicKey, sl: *const slot.Slot) !void {
        var buf: [slot.encoded_len]u8 = undefined;
        slot.encode(sl, &buf);
        const sig = crypto.sign.Ed25519.Signature.fromBytes(sl.signature);
        try ed25519.verify(sig, buf[0..slot.signed_region_len], pk);
    }

    fn verifyEntry(pk: crypto.sign.Ed25519.PublicKey, en: *const entry.Entry) !void {
        var header: [entry.header_len]u8 = undefined;
        entry.encodeHeader(en, &header);
        const sig = crypto.sign.Ed25519.Signature.fromBytes(en.signature);
        try ed25519.verify(sig, entry.signedRegion(&header), pk);
    }

    /// The entry's author must be a member of the cluster, its signature
    /// must verify under that member's key, and the payload must hash to the
    /// signed payload_hash. `cluster` is the control journal's fold; the
    /// author lookup is against the cluster's member table even when `self`
    /// is a data journal (PRD 0003 *Identity*).
    pub fn checkEntrySignature(cluster: *const FoldState, en: *const entry.Entry) Refusal!void {
        const member = cluster.memberEver(en.author) orelse return error.UnknownAuthor;
        const pk = crypto.sign.Ed25519.PublicKey.fromBytes(member.public_key) catch
            return error.BadSignature;
        verifyEntry(pk, en) catch return error.BadSignature;
        // The signature pins payload_hash, but a compacted entry's payload
        // bytes are gone by design (PRD 0002 *retain*): the header —
        // signature and hash included — is what survives and still verifies.
        if (!en.payload_omitted and
            !std.mem.eql(u8, &en.payload_hash, &entry.payloadHash(en.payload)))
        {
            return error.BadPayloadHash;
        }
    }

    /// author_seq is monotone per (author, journal), never dense: a refused
    /// entry consumes a number and a crash after local assignment leaves a
    /// hole (OQ 11, gaps allowed). An entry at or below the author's last
    /// seq is accepted only when it is a byte-identical redelivery of an
    /// entry the journal has already slotted — the dedup that makes the
    /// unslotted queue's replay on restart harmless, and the rule that makes
    /// a merge's re-slots idempotent on the side that already had them. The
    /// entries table is the dedup store (its entry_hash is the recorded
    /// bytes).
    pub fn checkAuthorSeq(self: *const FoldState, en: *const entry.Entry) Refusal!void {
        const author = self.authors.get(en.author) orelse return;
        if (en.author_seq > author.last_seq) return;
        const existing = self.entries.get(en.id()) orelse return error.DuplicateConflict;
        const entry_hash = entry.entryHash(en);
        if (!std.mem.eql(u8, &entry_hash, &existing.entry_hash)) return error.DuplicateConflict;
    }

    pub fn checkAuthorIsLeader(en: *const entry.Entry, leader: [16]u8) Refusal!void {
        if (!std.mem.eql(u8, &en.author, &leader)) return error.NotLeader;
    }

    /// Registers the accepted slot: entry facts, author seq, head. Mutations
    /// happen only after every validation passed; an OutOfMemory here leaves
    /// the fold partially advanced, which the caller treats as fatal (the
    /// node cannot continue folding after an OOM anyway). A redelivered
    /// entry keeps the state facts the chain already recorded for it
    /// (stale/removed), only its slot moves.
    pub fn registerEntry(
        self: *FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
    ) ApplyError!void {
        try self.registerHashed(sl, en, &Facts.of(sl, en));
    }

    fn registerHashed(
        self: *FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
        facts: *const Facts,
    ) ApplyError!void {
        const expires_at = if (en.kind == .data)
            expiry.expiresAt(sl.slot_ts_ms, en.ttl_ms, &self.settings)
        else
            null;
        const ttl_action = if (en.kind == .data) expiry.action(&self.settings) else .mark_stale;
        if (expiry.stampCanExpireDelete(expires_at, ttl_action)) self.may_expire_delete = true;
        if (expiry.stampCanBecomeStale(expires_at, ttl_action)) self.may_remove_stale = true;
        if (!self.lean) {
            const known = try self.entries.getOrPut(en.id());
            const previous = if (known.found_existing) known.value_ptr.* else null;
            known.value_ptr.* = .{
                .position = sl.position(),
                .slot_ts_ms = sl.slot_ts_ms,
                .entry_hash = facts.entry_hash,
                .payload_len = en.payload_len,
                .expires_at_ms = expires_at,
                .ttl_action = ttl_action,
                .stale_marked = if (previous) |p| p.stale_marked else false,
                .stale_position = if (previous) |p| p.stale_position else null,
                .removed = if (previous) |p| p.removed else false,
                .kind = en.kind,
            };
            if (self.removable) |*removable| {
                // Slotted again with the stamp it had, it is still listed.
                const same = if (previous) |p| p.expires_at_ms == expires_at and
                    (expires_at == null or p.ttl_action == ttl_action) else false;
                if (previous != null and !same) removable.restamped = true;
                if (!same) try removable.add(self.allocator, en.id(), known.value_ptr);
            }
        }
        // The author's high-water mark is monotone: a redelivered entry
        // below it must not lower it, or a conflicting entry between the
        // lowered mark and the true last seq would pass the seq check
        // without any dedup comparison (bug
        // 2026-08-28-redelivery-lowers-author-seq).
        const author = try self.authors.getOrPut(en.author);
        author.value_ptr.last_seq = if (author.found_existing)
            @max(author.value_ptr.last_seq, en.author_seq)
        else
            en.author_seq;
        self.setHead(sl, facts.slot_hash);
    }

    // --- control journal kinds ---------------------------------------------

    fn applyGenesis(
        self: *FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
    ) ApplyError!void {
        if (self.head != null) return error.BadGenesis;
        if (sl.epoch != 1 or sl.seq != 1) return error.BadGenesis;
        var payload = decodeGenesisPayload(self.allocator, en.payload) catch |err|
            return decodeCatch(err, error.BadGenesis);
        defer payload.deinit(self.allocator);
        const founder_id = deriveMemberId(payload.founder_key);
        if (!std.mem.eql(u8, &en.author, &founder_id)) return error.BadGenesis;
        if (!std.mem.eql(u8, &sl.leader, &founder_id)) return error.BadGenesis;
        const pk = crypto.sign.Ed25519.PublicKey.fromBytes(payload.founder_key) catch
            return error.BadGenesis;
        verifyEntry(pk, en) catch return error.BadSignature;
        verifySlot(pk, sl) catch return error.BadSignature;
        if (!std.mem.eql(u8, &sl.entry_hash, &entry.entryHash(en))) return error.BadSignature;
        if (!std.mem.eql(u8, &en.payload_hash, &entry.payloadHash(en.payload))) {
            return error.BadPayloadHash;
        }
        // An allocation failure inside the apply must propagate, not become
        // a refusal: a refusal makes this one member reject a genesis every
        // other member accepted (bug
        // 2026-08-31-apply-side-oom-read-as-a-refusal).
        settings_fold.applyGenesis(&self.settings, payload.changes) catch |err|
            return mapSettingsApplyError(err);
        try self.members.append(self.allocator, .{
            .id = founder_id,
            .public_key = payload.founder_key,
            .seniority = sl.position(),
            .address = try self.allocator.dupe(u8, ""),
        });
        self.epoch = .{ .number = 1, .leader = founder_id, .reason = "genesis" };
        try self.recordEpochLeader();
        self.journal_id = en.journal;
        try self.registerEntry(sl, en);
    }

    fn applyCreateJournal(
        self: *FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
    ) ApplyError!void {
        try checkAuthorIsLeader(en, self.epoch.?.leader);
        try self.applyCreateJournalValidated(sl, en);
    }

    /// The re-slotted variant: the entry's author is the losing branch's
    /// leader, never the survivor's, so the author check cannot hold — but
    /// the payload, name and max-journals rules still run, and the bytes
    /// were already signature-checked against the member table (bug
    /// 2026-08-28-reslotted-create-journal-refused).
    fn applyCreateJournalReslotted(
        self: *FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
    ) ApplyError!void {
        try self.applyCreateJournalValidated(sl, en);
    }

    fn applyCreateJournalValidated(
        self: *FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
    ) ApplyError!void {
        var payload = decodeCreateJournalPayload(self.allocator, en.payload) catch |err|
            return decodeCatch(err, error.BadControlPayload);
        defer payload.deinit(self.allocator);
        if (self.journals.contains(payload.journal_id)) return error.JournalExists;
        if (payload.name.len == 0 or payload.name.len > max_journal_name) {
            return error.BadJournalName;
        }
        const max_journals = self.settings.getU32(schema.keyIndex("cluster.max_journals").?);
        if (self.journals.count() >= max_journals) return error.TooManyJournals;
        // The initial journal settings are validated as a whole, like any
        // settings change, against a fresh journal-scoped state.
        // Both steps map their failure rather than flattening it: OOM is
        // fatal here, never a refusal (bug
        // 2026-08-31-apply-side-oom-read-as-a-refusal). `initDefaults`'s
        // other error, `BadSchemaDefault`, is a schema bug a test pins away
        // and keeps its old `InvalidSettings` reading.
        var state = schema.SettingsState.initDefaults(self.allocator) catch |err|
            return mapSettingsApplyError(err);
        defer state.deinit();
        settings_fold.applyGenesis(&state, payload.changes) catch |err|
            return mapSettingsApplyError(err);
        {
            // The name is duped in its own scope, with an errdefer, rather
            // than inline as an argument: an argument is evaluated before
            // the call, so an OutOfMemory in the map's own growth left the
            // dupe owned by nobody (bug
            // 2026-08-31-create-journal-name-leaks-on-put-failure).
            // `membership.applyJoin` already separates the two steps this
            // way. The scope ends once `put` has taken ownership, so a
            // later failure cannot free what the map now holds.
            const name = try self.allocator.dupe(u8, payload.name);
            errdefer self.allocator.free(name);
            try self.journals.put(payload.journal_id, .{
                .id = payload.journal_id,
                .name = name,
                .created_at = sl.position(),
            });
        }
        try self.registerEntry(sl, en);
    }

    fn applyClusterSettings(
        self: *FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
    ) ApplyError!void {
        const leader = self.epoch.?.leader;
        try checkAuthorIsLeader(en, leader);
        var payload = settings_fold.decodePayload(self.allocator, en.payload) catch |err|
            return mapSettingsDecodeError(err);
        defer payload.deinit(self.allocator);
        if (payload.scope != .cluster) return error.ScopeMismatch;
        const views = try self.memberViews(self.allocator, null);
        defer self.allocator.free(views);
        settings_fold.applySettings(&self.settings, payload, self.memberCount(), views) catch |err|
            return mapSettingsApplyError(err);
        try self.registerEntry(sl, en);
    }

    // --- data journal kinds -------------------------------------------------

    /// `term_leader` is the leader of the epoch this record's slot names,
    /// which is the current leader for a live write and an earlier one for a
    /// record replayed across a failover (bug
    /// 2026-08-28-sweep3-pre-failover-settings-replay).
    fn applyJournalSettings(
        self: *FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
        cluster: *const FoldState,
        term_leader: [16]u8,
    ) ApplyError!void {
        try checkAuthorIsLeader(en, term_leader);
        var payload = settings_fold.decodePayload(self.allocator, en.payload) catch |err|
            return mapSettingsDecodeError(err);
        defer payload.deinit(self.allocator);
        if (payload.scope != .journal or
            !std.mem.eql(u8, &payload.journal_id, &self.journal_id))
        {
            return error.ScopeMismatch;
        }
        const views = try cluster.memberViews(self.allocator, null);
        defer self.allocator.free(views);
        settings_fold.applySettings(
            &self.settings,
            payload,
            cluster.memberCount(),
            views,
        ) catch |err| return mapSettingsApplyError(err);
        try self.registerEntry(sl, en);
    }

    fn applyStale(
        self: *FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
        origin: Origin,
    ) ApplyError!void {
        const enforce = self.settings.getEnum(schema.keyIndex("stale.enforce").?);
        if (!std.mem.eql(u8, enforce, "author")) return error.StalenessDisabled;
        const payload = decodeStalePayload(en.payload) catch return error.BadControlPayload;
        if (!std.mem.eql(u8, &payload.target.author, &en.author)) return error.NotAuthor;
        // `ttl.retain = none` erases a target, id and all. The mark did its work
        // before that. Only the leader that takes a new mark says that nobody
        // ever wrote the entry.
        const lost = origin == .accepted and self.erased;
        if (!lost and !self.entries.contains(payload.target)) return error.UnknownTarget;
        try self.markStale(sl, en);
        try self.registerEntry(sl, en);
    }

    /// Marks the target of a stale mark, as a merge re-slots it too: its author
    /// was told that it is marked. It has no effect where marks are off, or
    /// where the target is not there, because the branch had erased it. A merge
    /// does not put that on disk, so a member that reads the record back has to
    /// come to the same.
    fn markStale(
        self: *FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
    ) ApplyError!void {
        const enforce = self.settings.getEnum(schema.keyIndex("stale.enforce").?);
        if (!std.mem.eql(u8, enforce, "author")) return;
        const payload = decodeStalePayload(en.payload) catch return;
        if (!std.mem.eql(u8, &payload.target.author, &en.author)) return;
        const info = self.entries.getPtr(payload.target) orelse return;
        // Idempotent: a mark for an already-stale or removed entry is a
        // no-op (a retried mark is harmless).
        if (info.removed or info.stale_marked) return;
        info.stale_marked = true;
        info.stale_position = sl.position();
        self.may_remove_stale = true;
        if (info.kind == .data) if (self.removable) |*removable| try removable.stale.push(
            self.allocator,
            .{ .at = 0, .id = payload.target },
        );
    }

    /// `term_leader` is the leader of the epoch this record's slot names -
    /// see `applyJournalSettings`.
    fn applyCheckpoint(
        self: *FoldState,
        sl: *const slot.Slot,
        en: *const entry.Entry,
        cluster: *const FoldState,
        term_leader: [16]u8,
        origin: Origin,
    ) ApplyError!void {
        try checkAuthorIsLeader(en, term_leader);
        const payload = decodeCheckpointPayload(en.payload) catch return error.BadControlPayload;
        if (slot.Position.order(payload.expire_through, sl.position()) == .gt) {
            return error.BadCheckpoint;
        }
        // The merge settle rule (PRD 0002): a checkpoint is never emitted
        // for slots newer than the last merge until merge.settle_ms has
        // passed — the conservative rule that keeps a just-healed cluster
        // from deleting the other side's fresh writes on a clock it did not
        // stamp (OQ 60). `merge.settle_ms` is cluster-scoped, so the value
        // comes from the cluster's fold, not this journal's; the merge fact
        // itself lives on the control fold too (a data fold never sees a
        // merge entry — bug 2026-08-28-merge-settle-rule-dead).
        //
        // It binds the leader that is about to emit one. A checkpoint that is
        // in the chain already passed it there: a reopen or a backfill folds
        // the control chain first, with merges in it that came after this
        // checkpoint, and nothing says so but clocks of different members.
        // Judged by those, a member did not open again or catch up any more
        // (bug 2026-08-30-merge-settle-bricks-reopen, and once more with a
        // merge stamped by a clock that was behind).
        if (origin == .live) if (cluster.last_merge) |merge| {
            const settle = cluster.settings.getU64(schema.keyIndex("merge.settle_ms").?);
            if (sl.slot_ts_ms < merge.slot_ts_ms +| settle) return error.MergeSettling;
        };
        // The default configuration removes nothing (ttl.enforce = off,
        // stale.cleanup = keep): skip the O(entries) candidates pass, which
        // would otherwise materialize the whole entries table for an empty
        // set on every checkpoint of every journal.
        if (!expiry.canRemoveAnything(
            &self.settings,
            self.may_expire_delete,
            self.may_remove_stale,
        )) {
            try self.checkpoints.append(self.allocator, sl.position());
            try self.registerEntry(sl, en);
            return;
        }
        const cleanup = expiry.cleansStale(&self.settings);
        const removable = try self.trackRemovable();
        for ([_]*Removable.Queue{ &removable.expiring, &removable.stale }) |queue| {
            if (queue == &removable.stale and !cleanup) break;
            // Due, but slotted or marked past what this checkpoint covers.
            var held = std.ArrayListUnmanaged(Removable.Due).empty;
            defer held.deinit(self.allocator);
            while (queue.peek()) |due| {
                if (due.at > sl.slot_ts_ms) break;
                _ = queue.pop();
                const info = self.entries.getPtr(due.id) orelse continue;
                if (info.removed) {
                    if (queue == &removable.expiring) removable.countExpired(info);
                    continue;
                }
                if (removedBy(info, payload.expire_through, sl.slot_ts_ms, cleanup)) {
                    info.removed = true;
                    removable.countRemoved(info, sl.slot_ts_ms);
                } else try held.append(self.allocator, due);
            }
            try queue.pushSlice(self.allocator, held.items);
        }
        try self.checkpoints.append(self.allocator, sl.position());
        try self.registerEntry(sl, en);
    }

    fn removedBy(
        info: *const EntryInfo,
        through: slot.Position,
        checkpoint_ts_ms: u64,
        cleanup_delete: bool,
    ) bool {
        return info.kind == .data and expiry.removes(
            info.position,
            info.expires_at_ms,
            info.ttl_action,
            info.stale_marked,
            info.stale_position,
            through,
            checkpoint_ts_ms,
            cleanup_delete,
        );
    }

    fn trackRemovable(self: *FoldState) error{OutOfMemory}!*Removable {
        if (self.removable == null) {
            var removable = Removable{};
            errdefer removable.deinit(self.allocator);
            var it = self.entries.iterator();
            while (it.next()) |kv| try removable.add(self.allocator, kv.key_ptr.*, kv.value_ptr);
            self.removable = removable;
        }
        return &self.removable.?;
    }

    /// The ids a checkpoint with these facts names, for the node's
    /// compaction. The rule is `applyCheckpoint`'s, so the set a checkpoint
    /// folds and the set compaction drops can never disagree. With
    /// `skip_removed` only entries that no checkpoint has removed yet, found
    /// without a walk over the whole table; an id can then appear twice.
    /// Caller owns the slice.
    pub fn removalIds(
        self: *FoldState,
        allocator: std.mem.Allocator,
        through: slot.Position,
        checkpoint_ts_ms: u64,
        skip_removed: bool,
    ) ![]entry.Id {
        const cleanup = expiry.cleansStale(&self.settings);
        var ids = std.ArrayListUnmanaged(entry.Id).empty;
        errdefer ids.deinit(allocator);
        if (skip_removed) {
            const removable = try self.trackRemovable();
            var due = Removable.DueIterator{ .now_ms = checkpoint_ts_ms };
            for ([_][]const Removable.Due{
                removable.expiring.items,
                if (cleanup) removable.stale.items else &.{},
            }) |queue| while (due.next(queue)) |item| {
                const info = self.entries.getPtr(item.id) orelse continue;
                if (!info.removed and removedBy(info, through, checkpoint_ts_ms, cleanup))
                    try ids.append(allocator, item.id);
            };
        } else {
            var it = self.entries.iterator();
            while (it.next()) |kv| {
                if (removedBy(kv.value_ptr, through, checkpoint_ts_ms, cleanup))
                    try ids.append(allocator, kv.key_ptr.*);
            }
        }
        return ids.toOwnedSlice(allocator);
    }

    /// The payload bytes of every entry a checkpoint at the head, stamped
    /// `now_ms`, would name, the ones earlier checkpoints removed included:
    /// `removalIds` without `skip_removed`, summed. The leader asks on every
    /// tick that saw data (`checkpoint.pending_bytes`), so it reads the
    /// entries that are due and running sums for the removed ones, not the
    /// whole table.
    pub fn removableBytes(self: *FoldState, now_ms: u64) error{OutOfMemory}!u64 {
        const head = self.head orelse return 0;
        const cleanup = expiry.cleansStale(&self.settings);
        const removable = try self.trackRemovable();
        var total: u64 = 0;
        if (removable.restamped or now_ms < removable.removed_latest_ms) {
            var it = self.entries.valueIterator();
            while (it.next()) |info| {
                if (removedBy(info, head, now_ms, cleanup)) total +|= info.payload_len;
            }
            return total;
        }
        total = removable.removed_delete_bytes;
        if (cleanup) total +|= removable.removed_stale_bytes;
        var due = Removable.DueIterator{ .now_ms = now_ms };
        while (due.next(removable.expiring.items)) |item| {
            const info = self.entries.getPtr(item.id) orelse continue;
            // An entry that went for its author's mark is listed here until
            // its instant. From then on it is named even without the
            // cleanup that removed it, and with it a sum above has it.
            if (info.removed and cleanup) continue;
            if (removedBy(info, head, now_ms, cleanup)) total +|= info.payload_len;
        }
        if (cleanup) while (due.next(removable.stale.items)) |item| {
            const info = self.entries.getPtr(item.id) orelse continue;
            // Marked, and listed for its instant as well: once that has
            // passed, the item for the instant counts it.
            const twice = item.at == 0 and info.expires_at_ms != null and
                info.expires_at_ms.? <= now_ms;
            if (info.removed or twice) continue;
            if (removedBy(info, head, now_ms, cleanup)) total +|= info.payload_len;
        };
        return total;
    }

    /// The fold's entries as expiry candidates, the input of
    /// `expiry.removalSet`. Caller owns the slice.
    pub fn expiryCandidates(
        self: *const FoldState,
        allocator: std.mem.Allocator,
    ) ![]expiry.SlottedEntry {
        var count: usize = 0;
        var infos = self.entries.valueIterator();
        while (infos.next()) |info| count += @intFromBool(info.kind == .data);
        const candidates = try allocator.alloc(expiry.SlottedEntry, count);
        var index: usize = 0;
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            const info = kv.value_ptr.*;
            if (info.kind != .data) continue;
            candidates[index] = .{
                .id = kv.key_ptr.*,
                .position = info.position,
                .slot_ts_ms = info.slot_ts_ms,
                .expires_at = info.expires_at_ms,
                .ttl_action = info.ttl_action,
                .stale_marked = info.stale_marked,
                .stale_position = info.stale_position,
                .removed = info.removed,
            };
            index += 1;
        }
        std.debug.assert(index == candidates.len);
        return candidates;
    }

    /// A deterministic hash of the folded state — the check behind "two
    /// members fold the same log to the same state" (PRD 0001 G2), and the
    /// value the store compares across reopens. Canonical: every component
    /// is emitted in a fixed order (map entries sorted by key), so the hash
    /// never depends on map iteration order.
    pub fn hash(self: *const FoldState, allocator: std.mem.Allocator) ![32]u8 {
        var canon = crypto.hash.sha2.Sha256.init(.{});

        const settings_hash = try self.settings.hash(allocator);
        canon.update(&settings_hash);
        canon.update(&self.head_slot_hash);
        var pos_buf: [16]u8 = undefined;
        if (self.head) |h| {
            std.mem.writeInt(u64, pos_buf[0..8], h.epoch, .little);
            std.mem.writeInt(u64, pos_buf[8..16], h.seq, .little);
        } else {
            @memset(&pos_buf, 0);
        }
        canon.update(&pos_buf);

        // The epoch in force and the last merge — folded state a divergent
        // fold could get wrong even from the same chain (the chain covers
        // the slots; these are what the slots mean), so they are hashed
        // explicitly rather than left to the head hash.
        if (self.epoch) |e| {
            std.mem.writeInt(u64, pos_buf[0..8], e.number, .little);
            canon.update(pos_buf[0..8]);
            canon.update(&e.leader);
            std.mem.writeInt(u16, pos_buf[0..2], @intCast(e.reason.len), .little);
            canon.update(pos_buf[0..2]);
            canon.update(e.reason);
        } else {
            canon.update(&@as([26]u8, @splat(0)));
        }
        if (self.last_merge) |m| {
            std.mem.writeInt(u64, pos_buf[0..8], m.position.epoch, .little);
            std.mem.writeInt(u64, pos_buf[8..16], m.position.seq, .little);
            canon.update(&pos_buf);
            std.mem.writeInt(u64, pos_buf[0..8], m.slot_ts_ms, .little);
            canon.update(pos_buf[0..8]);
        } else {
            canon.update(&@as([24]u8, @splat(0)));
        }

        var count_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &count_buf, @intCast(self.members.items.len), .little);
        canon.update(&count_buf);
        for (self.members.items) |member| {
            canon.update(&member.id);
            std.mem.writeInt(u64, pos_buf[0..8], member.seniority.epoch, .little);
            std.mem.writeInt(u64, pos_buf[8..16], member.seniority.seq, .little);
            canon.update(&pos_buf);
            std.mem.writeInt(u16, pos_buf[0..2], @intCast(member.address.len), .little);
            canon.update(pos_buf[0..2]);
            canon.update(member.address);
        }

        // Journals, sorted by id.
        {
            const ids = try self.sortedJournalIds(allocator);
            defer allocator.free(ids);
            std.mem.writeInt(u32, &count_buf, @intCast(ids.len), .little);
            canon.update(&count_buf);
            for (ids) |id| {
                const meta = self.journals.get(id).?;
                canon.update(&id);
                std.mem.writeInt(u16, pos_buf[0..2], @intCast(meta.name.len), .little);
                canon.update(pos_buf[0..2]);
                canon.update(meta.name);
                std.mem.writeInt(u64, pos_buf[0..8], meta.created_at.epoch, .little);
                std.mem.writeInt(u64, pos_buf[8..16], meta.created_at.seq, .little);
                canon.update(&pos_buf);
            }
        }

        // Entries, sorted by id.
        {
            const ids = try self.sortedEntryIds(allocator);
            defer allocator.free(ids);
            std.mem.writeInt(u32, &count_buf, @intCast(ids.len), .little);
            canon.update(&count_buf);
            for (ids) |id| {
                const info = self.entries.get(id).?;
                canon.update(&id.author);
                std.mem.writeInt(u64, pos_buf[0..8], id.author_seq, .little);
                canon.update(pos_buf[0..8]);
                std.mem.writeInt(u64, pos_buf[0..8], info.position.epoch, .little);
                std.mem.writeInt(u64, pos_buf[8..16], info.position.seq, .little);
                canon.update(&pos_buf);
                canon.update(&info.entry_hash);
                std.mem.writeInt(u64, pos_buf[0..8], info.expires_at_ms orelse 0, .little);
                canon.update(pos_buf[0..8]);
                std.mem.writeInt(u8, pos_buf[0..1], @intFromBool(info.stale_marked), .little);
                std.mem.writeInt(u8, pos_buf[1..2], @intFromBool(info.removed), .little);
                canon.update(pos_buf[0..2]);
            }
        }

        // Authors, sorted by author id.
        {
            const ids = try self.sortedAuthorIds(allocator);
            defer allocator.free(ids);
            std.mem.writeInt(u32, &count_buf, @intCast(ids.len), .little);
            canon.update(&count_buf);
            for (ids) |id| {
                const author = self.authors.get(id).?;
                canon.update(&id);
                std.mem.writeInt(u64, pos_buf[0..8], author.last_seq, .little);
                canon.update(pos_buf[0..8]);
            }
        }

        return canon.finalResult();
    }

    fn sortedEntryIds(self: *const FoldState, allocator: std.mem.Allocator) ![]entry.Id {
        const ids = try allocator.alloc(entry.Id, self.entries.count());
        var i: usize = 0;
        var it = self.entries.keyIterator();
        while (it.next()) |id| {
            ids[i] = id.*;
            i += 1;
        }
        std.mem.sort(entry.Id, ids, {}, idLessThan);
        return ids;
    }

    fn sortedAuthorIds(self: *const FoldState, allocator: std.mem.Allocator) ![][16]u8 {
        const ids = try allocator.alloc([16]u8, self.authors.count());
        var i: usize = 0;
        var it = self.authors.keyIterator();
        while (it.next()) |id| {
            ids[i] = id.*;
            i += 1;
        }
        std.mem.sort([16]u8, ids, {}, id16LessThan);
        return ids;
    }

    fn sortedJournalIds(self: *const FoldState, allocator: std.mem.Allocator) ![][16]u8 {
        const ids = try allocator.alloc([16]u8, self.journals.count());
        var i: usize = 0;
        var it = self.journals.keyIterator();
        while (it.next()) |id| {
            ids[i] = id.*;
            i += 1;
        }
        std.mem.sort([16]u8, ids, {}, id16LessThan);
        return ids;
    }
};

/// Entries that checkpoints may still remove, soonest first, so that one
/// looks at what it removes and not at the whole journal. An entry can be
/// listed twice and stays listed after its facts changed: the table decides.
const Removable = struct {
    const Due = struct { at: u64, id: entry.Id };
    const Queue = std.PriorityQueue(Due, void, struct {
        fn order(_: void, a: Due, b: Due) std.math.Order {
            return std.math.order(a.at, b.at);
        }
    }.order);

    /// The due items of a queue, without looking at the others: it is a
    /// binary heap, so no item is due before its parent. Walks it in
    /// preorder, and is ready for another queue once `next` returned null.
    const DueIterator = struct {
        now_ms: u64,
        index: usize = 0,

        fn next(self: *DueIterator, queue: []const Due) ?Due {
            while (true) {
                const i = self.index;
                if (i < queue.len and queue[i].at <= self.now_ms) {
                    self.index = 2 * i + 1;
                    return queue[i];
                }
                // Up past every right child, then over to the sibling.
                var up = i;
                while (up != 0 and up % 2 == 0) up = (up - 1) / 2;
                if (up == 0) {
                    self.index = 0;
                    return null;
                }
                self.index = up + 1;
            }
        }
    };

    /// Stamped `delete`, by expiry instant.
    expiring: Queue = .empty,
    /// Stamped `mark_stale`, by expiry instant, and marked by the author, at
    /// 0. These go only while `stale.cleanup = delete`.
    stale: Queue = .empty,

    /// Payload bytes of the entries already removed: those that expired
    /// under `delete`, and those only `stale.cleanup = delete` names.
    removed_delete_bytes: u64 = 0,
    removed_stale_bytes: u64 = 0,
    /// The latest instant a checkpoint has acted on. The sums hold for any
    /// clock from there on; a clock that went back before it needs the table.
    removed_latest_ms: u64 = 0,
    /// An entry was slotted again with another stamp, so an entry may be
    /// listed twice in one queue or counted under a stamp it no longer has.
    restamped: bool = false,

    /// A checkpoint stamped `ts_ms` just removed the entry.
    fn countRemoved(self: *Removable, info: *const EntryInfo, ts_ms: u64) void {
        self.removed_stale_bytes += info.payload_len;
        const at = info.expires_at_ms orelse return;
        if (at > ts_ms) return;
        self.removed_latest_ms = @max(self.removed_latest_ms, at);
        if (info.ttl_action == .delete) self.countExpired(info);
    }

    /// A removed entry's `delete` instant has passed: it no longer takes
    /// `stale.cleanup = delete` to name it.
    fn countExpired(self: *Removable, info: *const EntryInfo) void {
        if (self.restamped) return; // the sums are not read any more
        self.removed_latest_ms = @max(self.removed_latest_ms, info.expires_at_ms.?);
        self.removed_stale_bytes -= info.payload_len;
        self.removed_delete_bytes += info.payload_len;
    }

    fn add(
        self: *Removable,
        allocator: std.mem.Allocator,
        id: entry.Id,
        info: *const EntryInfo,
    ) error{OutOfMemory}!void {
        if (info.removed or info.kind != .data) return;
        if (info.expires_at_ms) |at| {
            const queue = if (info.ttl_action == .delete) &self.expiring else &self.stale;
            try queue.push(allocator, .{ .at = at, .id = id });
        }
        if (info.stale_marked) try self.stale.push(allocator, .{ .at = 0, .id = id });
    }

    fn deinit(self: *Removable, allocator: std.mem.Allocator) void {
        self.expiring.deinit(allocator);
        self.stale.deinit(allocator);
    }
};

/// What can be known about one record before its turn to fold.
const Facts = struct {
    /// Both signatures and the payload hash hold. When they do not, the
    /// record is checked again at its turn, which is what names the refusal
    /// and keeps its precedence over the other rules.
    verified: bool,
    entry_hash: [32]u8,
    slot_hash: [32]u8,

    fn of(sl: *const slot.Slot, en: *const entry.Entry) Facts {
        return .{
            .verified = false,
            .entry_hash = entry.entryHash(en),
            .slot_hash = slot.slotHash(sl),
        };
    }
};

/// The records one thread checks at a time: enough signatures to check them
/// together, or enough bytes to hash.
const Grain = struct {
    const len = 64;
    const enough = 64 * 1024;
    const pending = 0;
    const checked = 1;
    /// Pending, and the folding thread sleeps until it is checked.
    const awaited = 2;

    state: std.atomic.Value(u32),
    /// Whole records to decode; empty when `given` holds them instead.
    bytes: []const u8,
    given: []const segment.Record,
    /// Records that decode, and why the one after them does not.
    count: usize,
    err: ?segment.RecordError,
    facts: [len]Facts,

    /// Reads only the grain and the cluster's epoch and members, which do
    /// not change while a data journal folds.
    fn check(self: *Grain, cluster: *const FoldState) void {
        // Safe builds fill a buffer before its first use, so a command that
        // checks a record or two would touch 200 KiB of stack for them. One
        // place more than records fit is for what is left of a cut one.
        const most = @max(self.given.len, self.bytes.len / segment.slotOnlyRecordSize());
        if (most < few) self.checkUpTo(few, cluster) else self.checkUpTo(len, cluster);
    }

    const few = 4;

    noinline fn checkUpTo(self: *Grain, comptime cap: usize, cluster: *const FoldState) void {
        var decoded: [cap]segment.Record = undefined;
        var records = self.given;
        if (self.bytes.len != 0) {
            var n: usize = 0;
            var rest = self.bytes;
            while (rest.len != 0) : (n += 1) {
                decoded[n] = segment.decodeRecord(rest) catch |err| {
                    self.err = err;
                    break;
                };
                rest = rest[decoded[n].next_offset..];
            }
            records = decoded[0..n];
        }
        self.count = records.len;
        if (records.len == 0) return;
        const n = records.len;
        // Every digest of the grain in one call, which hashes two at a time.
        // A record without an entry hashes nothing in the entry's place.
        var slots: [cap][slot.encoded_len]u8 = undefined;
        var headers: [cap][entry.header_len]u8 = undefined;
        var messages: [3 * cap][]const u8 = undefined;
        var digests: [3 * cap][32]u8 = undefined;
        for (records, 0..) |*rec, i| {
            slot.encode(&rec.slot, &slots[i]);
            messages[i] = &slots[i];
            messages[n + i] = "";
            messages[2 * n + i] = "";
            const en = if (rec.entry) |*e| e else continue;
            entry.encodeHeader(en, &headers[i]);
            messages[n + i] = &headers[i];
            messages[2 * n + i] = en.payload;
        }
        sha256Many(messages[0 .. 3 * n], digests[0 .. 3 * n]);
        var ok: [cap]bool = @splat(false);
        // Without an epoch every record is skipped or refused unchecked.
        if (cluster.epoch != null)
            FoldState.verifyHashed(cap, cluster, records, digests[2 * n ..][0..n], ok[0..n]);
        for (self.facts[0..n], ok[0..n], 0..) |*facts, valid, i| facts.* = .{
            .verified = valid,
            .entry_hash = digests[n + i],
            .slot_hash = digests[i],
        };
    }

    /// The record at the start of `bytes`, once `check` has decoded it. This
    /// costs the fold less than keeping every decoded record in the ring.
    fn reread(bytes: []const u8) segment.Record {
        const size = Replay.recordLen(bytes).?;
        const body = bytes[segment.record_prefix_len..size];
        return .{
            .slot = slot.decode(body[0..slot.encoded_len]),
            .entry = if (body.len == slot.encoded_len)
                null
            else
                entry.decode(body[slot.encoded_len..]) catch unreachable,
            .next_offset = size,
        };
    }
};

/// Order of two grain counts that are close together but may have wrapped.
fn before(a: u32, b: u32) bool {
    return @as(i32, @bitCast(b -% a)) > 0;
}

// Only the futex calls are used. They need no state, and a fold has no `Io`
// of its own.
const futex = std.Io.Threaded.global_single_threaded.io();

/// Threads that check grains ahead of the fold. They start when a replay is
/// large enough to repay them, sleep when there is nothing to check, and
/// live until `deinit`, so one value can serve many batches and journals.
///
/// The ring is a queue with one producer, the folding thread. A grain is
/// claimed by moving `claimed` past it, so one thread owns it until it is
/// marked checked, and its place is reused only after it was folded.
pub const Workers = struct {
    allocator: std.mem.Allocator,
    /// Signatures that repay one thread. Starting and joining one costs
    /// about 100 us of CPU, a signature between 1 and 5.
    share: usize = 512,
    /// Records per grain, at most `Grain.len`.
    grain: usize = Grain.len,
    /// Grains in flight, a power of two: enough that a thread always finds
    /// the next one while the caller folds.
    depth: usize = 32,
    cpus: usize = 0,
    wanted: usize = 0,
    started: usize = 0,
    threads: [7]std.Thread = undefined,
    ring: []Grain = &.{},
    cluster: *const FoldState = undefined,
    /// Grains handed over and grains taken, modulo 2^32. Idle threads sleep
    /// on `published`.
    published: std.atomic.Value(u32) = .init(0),
    claimed: std.atomic.Value(u32) = .init(0),
    /// Grains folded; only the folding thread uses it.
    folded: u32 = 0,
    /// At least the threads that sleep and have not been woken: a thread
    /// counts itself first, and whoever wakes it takes it off again.
    sleeping: std.atomic.Value(u32) = .init(0),
    /// Threads end once every grain is taken.
    stop: std.atomic.Value(bool) = .init(false),

    pub fn deinit(self: *Workers) void {
        if (self.started != 0) {
            self.stop.store(true, .release);
            // An empty grain changes the futex word, or a thread that is
            // about to sleep would miss the wake.
            self.push(&.{}, &.{});
            futex.futexWake(u32, &self.published.raw, std.math.maxInt(u32));
            for (self.threads[0..self.started]) |thread| thread.join();
        }
        self.freeRing();
        self.* = undefined;
    }

    fn freeRing(self: *Workers) void {
        if (self.ring.len == 0) return;
        self.allocator.rawFree(std.mem.sliceAsBytes(self.ring), .of(Grain), @returnAddress());
    }

    /// Sizes the pool for a replay of about `work` signatures. The ring is
    /// empty here, so no thread looks at it while it is replaced.
    fn prepare(
        self: *Workers,
        cluster: *const FoldState,
        work: usize,
    ) error{OutOfMemory}!void {
        std.debug.assert(self.folded == self.published.load(.monotonic));
        const shares = work / self.share;
        // Only single-member journals start threads, as documented. With more
        // members the caller checks everything itself.
        const solo = cluster.members.items.len == 1 and cluster.epoch != null;
        if (!@import("builtin").single_threaded and shares > 1 and solo) {
            if (self.cpus == 0) self.cpus = std.Thread.getCpuCount() catch 1;
            const wanted = @min(shares, self.cpus, self.threads.len + 1) - 1;
            self.wanted = @max(self.wanted, wanted);
        }
        const len: usize = if (self.wanted == 0) 1 else self.depth;
        if (self.ring.len < len) {
            // Raw, because `alloc` would fill grains that may never be used.
            const size = len * @sizeOf(Grain);
            const raw = self.allocator.rawAlloc(size, .of(Grain), @returnAddress()) orelse
                return error.OutOfMemory;
            self.freeRing();
            self.ring = @as([*]Grain, @ptrCast(@alignCast(raw)))[0..len];
        }
        self.cluster = cluster;
    }

    /// A check needs under 64 KiB, in Debug under 512. Below 2 MiB with the
    /// thread's static storage the kernel cannot back a stack with a huge
    /// page, which would cost each thread 2 MiB of memory at first touch.
    const stack = 1536 * 1024;

    /// A thread that cannot start is work the others do.
    fn start(self: *Workers) void {
        if (@import("builtin").single_threaded) return;
        while (self.started < self.wanted) : (self.started += 1) {
            const config = std.Thread.SpawnConfig{ .stack_size = stack };
            self.threads[self.started] = std.Thread.spawn(config, run, .{self}) catch {
                self.wanted = self.started;
                return;
            };
        }
    }

    fn run(self: *Workers) void {
        while (true) {
            // In this order: a thread that sees `stop` also sees the last grain.
            const stop = self.stop.load(.acquire);
            const seen = self.published.load(.acquire);
            if (self.checkOne(seen)) continue;
            if (stop) return;
            _ = self.sleeping.fetchAdd(1, .seq_cst);
            futex.futexWaitUncancelable(u32, &self.published.raw, seen);
        }
    }

    /// Hands over a grain. Its place in the ring is free.
    fn push(self: *Workers, bytes: []const u8, records: []const segment.Record) void {
        const next = self.published.raw;
        const grain = self.at(next);
        grain.state = .init(Grain.pending);
        grain.bytes = bytes;
        grain.given = records;
        grain.err = null;
        self.published.store(next +% 1, .seq_cst);
    }

    /// Wakes a sleeping thread per grain that nobody has taken yet. Called
    /// when the caller has handed over all it could and would have to wait,
    /// so that a thread finds a run of grains for one call and not just one.
    fn rouse(self: *Workers) void {
        const idle = self.published.raw -% self.claimed.load(.monotonic);
        const n = @min(idle, self.sleeping.load(.seq_cst));
        if (n == 0) return;
        _ = self.sleeping.fetchSub(n, .monotonic);
        futex.futexWake(u32, &self.published.raw, n);
    }

    /// Claims the oldest grain nobody has taken, if it is before `end`.
    /// `end` may be out of date: `claimed` can already be past it.
    fn claim(self: *Workers, end: u32) ?*Grain {
        var next = self.claimed.load(.monotonic);
        while (before(next, end)) {
            next = self.claimed.cmpxchgWeak(next, next +% 1, .acquire, .monotonic) orelse
                return self.at(next);
        }
        return null;
    }

    fn checkOne(self: *Workers, end: u32) bool {
        const grain = self.claim(end) orelse return false;
        grain.check(self.cluster);
        if (grain.state.swap(Grain.checked, .release) == Grain.awaited)
            futex.futexWake(u32, &grain.state.raw, 1);
        return true;
    }

    fn at(self: *Workers, index: u32) *Grain {
        return &self.ring[index % self.ring.len];
    }

    /// Returns once `grain` is checked, helping with others until then.
    fn wait(self: *Workers, grain: *Grain) void {
        if (grain.state.load(.acquire) == Grain.checked) return;
        self.rouse();
        while (grain.state.load(.acquire) != Grain.checked) {
            if (self.checkOne(self.published.raw)) continue;
            _ = grain.state.cmpxchgStrong(Grain.pending, Grain.awaited, .monotonic, .monotonic);
            futex.futexWaitUncancelable(u32, &grain.state.raw, Grain.awaited);
        }
    }
};

/// One data journal on its way into a fold: bytes go in with `feed`, and the
/// records fold in order on the calling thread while others are checked.
pub const Replay = struct {
    fold: *FoldState,
    cluster: *const FoldState,
    mode: FoldState.Mode,
    workers: *Workers,
    /// The first record past this position ends the replay with
    /// `ScanPastPosition`.
    until: ?slot.Position = null,
    /// Ends the replay with `NeedsEntries`, before anything is refused, at a
    /// record that a `lean` fold cannot take: a skipped one, one that comes
    /// twice, a stale mark, or one that can expire.
    plain_only: bool = false,

    pub const Error = ApplyError || segment.RecordError ||
        error{ Corrupt, NeedsEntries, ScanPastPosition };

    /// The work in a number of records, counted in signatures: two each, and
    /// about as much for hashing 4 KiB.
    pub fn workOf(records: usize, bytes: usize) usize {
        return records *| 2 +| bytes / 4096;
    }

    /// `own` serves when the fold shares no workers. `work` may be an
    /// estimate; it only decides how many threads are worth starting.
    pub fn init(
        fold: *FoldState,
        cluster: *const FoldState,
        mode: FoldState.Mode,
        own: *Workers,
        work: usize,
    ) error{OutOfMemory}!Replay {
        const workers = fold.workers orelse own;
        try workers.prepare(cluster, work);
        return .{ .fold = fold, .cluster = cluster, .mode = mode, .workers = workers };
    }

    /// Nothing borrows the fed bytes after this, also when a record was
    /// refused half way.
    pub fn deinit(self: *Replay) void {
        const w = self.workers;
        const end = w.published.raw;
        while (w.claim(end)) |grain| grain.state.store(Grain.checked, .monotonic);
        while (w.folded != end) : (w.folded +%= 1) w.wait(w.at(w.folded));
    }

    /// Takes the whole records at the start of `bytes` and returns their
    /// length. With `last` nothing follows, so a cut-off record is an error
    /// at its turn instead of a remainder.
    pub fn feed(self: *Replay, bytes: []const u8, last: bool) Error!usize {
        var used: usize = 0;
        while (used < bytes.len) {
            const rest = bytes[used..];
            const n = self.grainBytes(rest, last);
            if (n == 0) break;
            try self.publish(rest[0..n], &.{});
            used += n;
        }
        return used;
    }

    /// The length of the next grain, from the length prefixes alone. A
    /// prefix that cannot be right gets everything left, exactly what
    /// `decodeRecord` needs to name the fault.
    fn grainBytes(self: *const Replay, bytes: []const u8, last: bool) usize {
        var end: usize = 0;
        for (0..self.workers.grain) |_| {
            const rest = bytes[end..];
            if (rest.len == 0 or end >= Grain.enough) break;
            const size = recordLen(rest) orelse return if (last) bytes.len else end;
            if (size < segment.slotOnlyRecordSize()) return bytes.len;
            if (size > rest.len) return if (last) bytes.len else end;
            end += size;
        }
        return end;
    }

    /// The length the record at the start of `bytes` claims, if it is there.
    pub fn recordLen(bytes: []const u8) ?usize {
        if (bytes.len < segment.record_prefix_len) return null;
        return @as(usize, std.mem.readInt(u32, bytes[0..4], .little)) + segment.record_prefix_len;
    }

    /// A mark for `foldThrough`: everything fed so far.
    pub fn fed(self: *const Replay) u32 {
        return self.workers.published.raw;
    }

    /// Folds up to a mark, after which the bytes fed before it are free.
    pub fn foldThrough(self: *Replay, mark: u32) Error!void {
        while (before(self.workers.folded, mark)) try self.foldNext();
    }

    /// Folds the rest. Threads that serve only this replay end when they
    /// find nothing more, instead of going to sleep first.
    pub fn finish(self: *Replay) Error!void {
        if (self.fold.workers == null) self.workers.stop.store(true, .release);
        try self.foldThrough(self.fed());
    }

    fn publish(
        self: *Replay,
        bytes: []const u8,
        records: []const segment.Record,
    ) Error!void {
        const w = self.workers;
        while (w.published.raw -% w.folded == w.ring.len) try self.foldNext();
        w.push(bytes, records);
    }

    /// Whether everything before a mark was folded. After an error this tells
    /// on which side of the mark the refused record is.
    pub fn passed(self: *const Replay, mark: u32) bool {
        return !before(self.workers.folded, mark);
    }

    fn takesPlain(self: *const Replay, rec: *const segment.Record) bool {
        const en = if (rec.entry) |*e| e else return true;
        const ep = self.cluster.epoch orelse return false;
        if (rec.slot.epoch > ep.number or en.kind == .stale) return false;
        const author = self.fold.authors.get(en.author) orelse return true;
        return en.author_seq > author.last_seq;
    }

    fn foldNext(self: *Replay) Error!void {
        const w = self.workers;
        // Threads start here rather than before the first grain, so that
        // they find work instead of going to sleep.
        w.start();
        const grain = w.at(w.folded);
        w.wait(grain);
        var rest = grain.bytes;
        for (grain.facts[0..grain.count], 0..) |*facts, i| {
            const rec = if (rest.len == 0) grain.given[i] else Grain.reread(rest);
            if (self.until) |until| {
                if (rec.slot.position().order(until) == .gt) return error.ScanPastPosition;
            }
            if (self.plain_only and !self.takesPlain(&rec)) return error.NeedsEntries;
            try self.fold.applyRecord(self.cluster, &rec, facts, self.mode);
            if (self.plain_only and self.fold.hidesEntries()) return error.NeedsEntries;
            if (rest.len != 0) rest = rest[rec.next_offset..];
        }
        if (grain.err) |err| return err;
        w.folded +%= 1;
    }
};

fn idLessThan(_: void, a: entry.Id, b: entry.Id) bool {
    return entry.Id.lessThan(a, b);
}

fn id16LessThan(_: void, a: [16]u8, b: [16]u8) bool {
    return std.mem.order(u8, &a, &b) == .lt;
}

/// The decode catch-sites fold a *chain* decode failure into the named
/// refusal, but OutOfMemory must propagate: the apply-side convention
/// treats OOM as fatal (registerEntry), and folding it into a refusal
/// would make the member silently diverge from every member that did not
/// OOM (bug 2026-08-28-sweep3-decode-oom-mapped-to-refusal).
pub fn decodeCatch(err: anyerror, refusal: ApplyError) ApplyError {
    return if (err == error.OutOfMemory) error.OutOfMemory else refusal;
}

fn mapSettingsDecodeError(err: anyerror) ApplyError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnknownKey => error.UnknownSetting,
        error.ScopeMismatch => error.ScopeMismatch,
        else => error.InvalidSettings,
    };
}

fn mapSettingsApplyError(err: anyerror) ApplyError {
    return switch (err) {
        error.NotLiveChangeable => error.NotLiveChangeable,
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidSettings,
    };
}

// --- control entry payloads -------------------------------------------------
//
// Genesis:      founder public key 32 | change list (cluster scope)
// create_journal: journal id 16 | name_len u16 | name | change list (journal)
// stale:        target author 16 | target author_seq 8
// checkpoint:   expire_through epoch 8 | seq 8

pub const GenesisPayload = struct {
    founder_key: [32]u8,
    changes: []const validate.Change,

    pub fn deinit(self: GenesisPayload, allocator: std.mem.Allocator) void {
        for (self.changes) |change| change.deinit(allocator);
        allocator.free(self.changes);
    }
};

pub fn genesisPayloadLen(payload: GenesisPayload) usize {
    return 32 + settings_fold.changesLen(payload.changes);
}

pub fn encodeGenesisPayload(payload: GenesisPayload, buf: []u8) error{SettingsTooLarge}!void {
    buf[0..32].* = payload.founder_key;
    try settings_fold.encodeChanges(payload.changes, buf[32..]);
}

pub fn decodeGenesisPayload(
    allocator: std.mem.Allocator,
    bytes: []const u8,
) !GenesisPayload {
    if (bytes.len < 32) return error.InvalidLength;
    const changes = try settings_fold.decodeChanges(allocator, bytes[32..], .cluster);
    return .{ .founder_key = bytes[0..32].*, .changes = changes };
}

pub const CreateJournalPayload = struct {
    journal_id: [16]u8,
    /// Owned after decode; borrowed by the caller when encoding.
    name: []const u8,
    changes: []const validate.Change,

    pub fn deinit(self: CreateJournalPayload, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        for (self.changes) |change| change.deinit(allocator);
        allocator.free(self.changes);
    }
};

pub fn createJournalPayloadLen(payload: CreateJournalPayload) usize {
    return 16 + 2 + payload.name.len + settings_fold.changesLen(payload.changes);
}

pub fn encodeCreateJournalPayload(
    payload: CreateJournalPayload,
    buf: []u8,
) error{SettingsTooLarge}!void {
    // The name-length field is u16; a longer name cannot round-trip (bug
    // 2026-08-29-create-journal-name-codec-overflow).
    if (payload.name.len > std.math.maxInt(u16)) return error.SettingsTooLarge;
    buf[0..16].* = payload.journal_id;
    std.mem.writeInt(u16, buf[16..18], @intCast(payload.name.len), .little);
    @memcpy(buf[18 .. 18 + payload.name.len], payload.name);
    try settings_fold.encodeChanges(payload.changes, buf[18 + payload.name.len ..]);
}

pub fn decodeCreateJournalPayload(
    allocator: std.mem.Allocator,
    bytes: []const u8,
) !CreateJournalPayload {
    if (bytes.len < 16 + 2) return error.InvalidLength;
    const name_len = std.mem.readInt(u16, bytes[16..18], .little);
    // usize arithmetic: the literal coerces down to the peer type, so a bare
    // `18 + name_len` computes in u16 and a name_len near max u16 overflows
    // the sum — a panic in safe modes, on a payload a peer chose (bug
    // 2026-08-29-entry-decode-payload-len-overflow).
    const name_end = @as(usize, name_len) + 18;
    if (name_end > bytes.len) return error.InvalidLength;
    const name = try allocator.dupe(u8, bytes[18..name_end]);
    errdefer allocator.free(name);
    const changes = try settings_fold.decodeChanges(allocator, bytes[name_end..], .journal);
    return .{ .journal_id = bytes[0..16].*, .name = name, .changes = changes };
}

pub const StalePayload = struct {
    target: entry.Id,
};

pub fn encodeStalePayload(payload: StalePayload, buf: *[24]u8) void {
    buf[0..16].* = payload.target.author;
    std.mem.writeInt(u64, buf[16..24], payload.target.author_seq, .little);
}

pub fn decodeStalePayload(bytes: []const u8) error{InvalidLength}!StalePayload {
    if (bytes.len != 24) return error.InvalidLength;
    return .{
        .target = .{
            .author = bytes[0..16].*,
            .author_seq = std.mem.readInt(u64, bytes[16..24], .little),
        },
    };
}

pub const CheckpointPayload = struct {
    expire_through: slot.Position,
};

pub fn encodeCheckpointPayload(payload: CheckpointPayload, buf: *[16]u8) void {
    std.mem.writeInt(u64, buf[0..8], payload.expire_through.epoch, .little);
    std.mem.writeInt(u64, buf[8..16], payload.expire_through.seq, .little);
}

pub fn decodeCheckpointPayload(bytes: []const u8) error{InvalidLength}!CheckpointPayload {
    if (bytes.len != 16) return error.InvalidLength;
    return .{
        .expire_through = .{
            .epoch = std.mem.readInt(u64, bytes[0..8], .little),
            .seq = std.mem.readInt(u64, bytes[8..16], .little),
        },
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const test_alloc = std.testing.allocator;

/// One cluster's worth of identities for a test: the founder keypair and
/// the ids the fixtures build on.
const Fix = struct {
    io_state: std.Io.Threaded,
    founder: crypto.sign.Ed25519.KeyPair,
    founder_id: [16]u8,
    control_id: [16]u8,
    data_id: [16]u8,

    fn init() Fix {
        var io_state = std.Io.Threaded.init(test_alloc, .{});
        const founder = crypto.sign.Ed25519.KeyPair.generate(io_state.io());
        return .{
            .io_state = io_state,
            .founder = founder,
            .founder_id = deriveMemberId(founder.public_key.toBytes()),
            .control_id = "0123456789abcdef".*,
            .data_id = "abcdef0123456789".*,
        };
    }

    fn entryFor(
        self: *const Fix,
        kind: entry.Kind,
        journal: [16]u8,
        author_seq: u64,
        ttl_ms: u64,
        payload: []const u8,
    ) !entry.Entry {
        var e = entry.Entry{
            .kind = kind,
            .journal = journal,
            .author = self.founder_id,
            .author_seq = author_seq,
            .author_ts_ms = 0,
            .ttl_ms = ttl_ms,
            .payload_hash = entry.payloadHash(payload),
            .payload_len = @intCast(payload.len),
            .payload_omitted = false,
            .signature = undefined,
            .payload = payload,
        };
        e.signature = (try entry.sign(self.founder, &e)).toBytes();
        return e;
    }

    fn slotFor(
        self: *const Fix,
        ep: u64,
        seq: u64,
        entry_hash: [32]u8,
        prev: [32]u8,
        ts: u64,
    ) !slot.Slot {
        var s = slot.Slot{
            .epoch = ep,
            .seq = seq,
            .slot_ts_ms = ts,
            .entry_hash = entry_hash,
            .prev_slot_hash = prev,
            .leader = self.founder_id,
            .signature = undefined,
        };
        s.signature = (try slot.sign(self.founder, &s)).toBytes();
        return s;
    }

    /// Returns the encoded payload too: the entry borrows it, so the
    /// caller keeps it alive until after `applyControl`.
    fn genesisPair(
        self: *const Fix,
        changes: []const validate.Change,
    ) !struct { en: entry.Entry, sl: slot.Slot, payload: []u8 } {
        const payload = try test_alloc.alloc(
            u8,
            genesisPayloadLen(.{
                .founder_key = self.founder.public_key.toBytes(),
                .changes = changes,
            }),
        );
        encodeGenesisPayload(
            .{ .founder_key = self.founder.public_key.toBytes(), .changes = changes },
            payload,
        ) catch |e| return e;
        const en = try self.entryFor(.genesis, self.control_id, 1, 0, payload);
        const sl = try self.slotFor(1, 1, entry.entryHash(&en), slot.genesis_prev, 1000);
        return .{ .en = en, .sl = sl, .payload = payload };
    }
};

fn controlWithGenesis(fix: *const Fix) !FoldState {
    var fold = try FoldState.init(test_alloc, true, @as([16]u8, @splat(0)));
    errdefer fold.deinit();
    const pair = try fix.genesisPair(&.{});
    defer test_alloc.free(pair.payload);
    try fold.applyControl(&pair.sl, &pair.en);
    return fold;
}

/// A cluster whose control journal has genesis + one data journal ("main").
fn clusterWithDataJournal(fix: *const Fix) !struct { control: FoldState, data: FoldState } {
    var control = try FoldState.init(test_alloc, true, @as([16]u8, @splat(0)));
    errdefer control.deinit();
    const g = try fix.genesisPair(&.{});
    defer test_alloc.free(g.payload);
    try control.applyControl(&g.sl, &g.en);

    const payload = try test_alloc.alloc(
        u8,
        createJournalPayloadLen(.{ .journal_id = fix.data_id, .name = "main", .changes = &.{} }),
    );
    defer test_alloc.free(payload);
    encodeCreateJournalPayload(
        .{ .journal_id = fix.data_id, .name = "main", .changes = &.{} },
        payload,
    ) catch |e| return e;
    const en = try fix.entryFor(.create_journal, fix.control_id, 2, 0, payload);
    const sl = try fix.slotFor(1, 2, entry.entryHash(&en), slot.slotHash(&g.sl), 1001);
    try control.applyControl(&sl, &en);

    var data = try FoldState.init(test_alloc, false, fix.data_id);
    errdefer data.deinit();
    return .{ .control = control, .data = data };
}

/// The founder's next author_seq in a journal: one past the last slot it
/// has in that journal's chain (author_seq is per (author, journal) and
/// covers control entries too).
fn nextAuthorSeq(fold: *const FoldState, author: [16]u8) u64 {
    const current = fold.authors.get(author) orelse return 1;
    return current.last_seq + 1;
}

/// Appends a data entry to the data journal. Both counters derive from the
/// fold, so tests never drift: author_seq is the founder's next in this
/// journal, slot_seq the chain's next (they only coincide at n = 1).
/// Folds one journal-scoped `settings` entry onto the data chain. The
/// freeze test changes settings four times; inlining the payload encode
/// each time buries what it is testing.
fn applyJournalSetting(
    fix: *const Fix,
    cluster: anytype,
    changes: []const validate.Change,
    ts: u64,
) !void {
    const pl = SettingsPayload{
        .scope = .journal,
        .journal_id = fix.data_id,
        .changes = changes,
    };
    const buf = try test_alloc.alloc(u8, settings_fold.payloadLen(pl));
    defer test_alloc.free(buf);
    try settings_fold.encodePayload(pl, buf);
    const seq = nextAuthorSeq(&cluster.data, fix.founder_id);
    const en = try fix.entryFor(.settings, fix.data_id, seq, 0, buf);
    const next = (cluster.data.head orelse slot.Position{ .epoch = 1, .seq = 0 }).seq + 1;
    const sl = try fix.slotFor(1, next, entry.entryHash(&en), cluster.data.head_slot_hash, ts);
    try cluster.data.applyData(&cluster.control, &sl, &en);
}

fn appendData(
    fix: *const Fix,
    control: *FoldState,
    data: *FoldState,
    ttl_ms: u64,
    payload: []const u8,
    ts: u64,
) !void {
    const en = try fix.entryFor(
        .data,
        fix.data_id,
        nextAuthorSeq(data, fix.founder_id),
        ttl_ms,
        payload,
    );
    const sl = try fix.slotFor(
        1,
        (data.head orelse slot.Position{ .epoch = 1, .seq = 0 }).seq + 1,
        entry.entryHash(&en),
        data.head_slot_hash,
        ts,
    );
    try data.applyData(control, &sl, &en);
}

/// Appends a control entry (settings/stale/checkpoint) to the data journal.
fn appendControl(
    fix: *const Fix,
    control: *FoldState,
    data: *FoldState,
    kind: entry.Kind,
    payload: []const u8,
    ts: u64,
) !void {
    const en = try fix.entryFor(
        kind,
        fix.data_id,
        nextAuthorSeq(data, fix.founder_id),
        0,
        payload,
    );
    const sl = try fix.slotFor(
        1,
        (data.head orelse slot.Position{ .epoch = 1, .seq = 0 }).seq + 1,
        entry.entryHash(&en),
        data.head_slot_hash,
        ts,
    );
    try data.applyData(control, &sl, &en);
}

/// Builds the next control-journal slot (the caller builds the entry, which
/// needs the entry hash first).
fn nextControlSlot(
    fix: *const Fix,
    fold: *const FoldState,
    entry_hash: [32]u8,
    ts: u64,
) !slot.Slot {
    return fix.slotFor(1, fold.head.?.seq + 1, entry_hash, fold.head_slot_hash, ts);
}

test "genesis folds the founder, epoch 1, and the control journal id" {
    var fix = Fix.init();
    var fold = try controlWithGenesis(&fix);
    defer fold.deinit();

    try std.testing.expectEqual(@as(usize, 1), fold.members.items.len);
    try std.testing.expectEqualSlices(u8, &fix.founder_id, &fold.members.items[0].id);
    try std.testing.expectEqual(@as(u64, 1), fold.epoch.?.number);
    try std.testing.expectEqualSlices(u8, &fix.founder_id, &fold.epoch.?.leader);
    try std.testing.expectEqualSlices(u8, &fix.control_id, &fold.journal_id);
    try std.testing.expectEqual(@as(?slot.Position, .{ .epoch = 1, .seq = 1 }), fold.head);
}

test "genesis is refused when misplaced or forged" {
    var fix = Fix.init();
    {
        // Not the first slot: prev hash not zeros.
        var fold = try FoldState.init(test_alloc, true, @as([16]u8, @splat(0)));
        defer fold.deinit();
        const g = try fix.genesisPair(&.{});
        defer test_alloc.free(g.payload);
        var sl = g.sl;
        sl.prev_slot_hash = @as([32]u8, @splat(1));
        sl.signature = (try slot.sign(fix.founder, &sl)).toBytes();
        try std.testing.expectError(error.BadPrevHash, fold.applyControl(&sl, &g.en));
    }
    {
        // Wrong epoch or seq for a first slot.
        var fold = try FoldState.init(test_alloc, true, @as([16]u8, @splat(0)));
        defer fold.deinit();
        const g = try fix.genesisPair(&.{});
        defer test_alloc.free(g.payload);
        var sl = g.sl;
        sl.epoch = 2;
        sl.signature = (try slot.sign(fix.founder, &sl)).toBytes();
        try std.testing.expectError(error.BadGenesis, fold.applyControl(&sl, &g.en));
    }
    {
        // A second genesis on a live chain is refused.
        var fold = try controlWithGenesis(&fix);
        defer fold.deinit();
        const g = try fix.genesisPair(&.{});
        defer test_alloc.free(g.payload);
        // The genesis slot cannot chain onto a live head: prev must be the
        // head's hash, and genesis only ever sits at the very start.
        try std.testing.expectError(error.BadPrevHash, fold.applyControl(&g.sl, &g.en));
    }
}

test "the control journal holds only control entries" {
    var fix = Fix.init();
    var fold = try controlWithGenesis(&fix);
    defer fold.deinit();
    const en = try fix.entryFor(.data, fix.control_id, 2, 0, "data in the control chain");
    const sl = try fix.slotFor(1, 2, entry.entryHash(&en), fold.head_slot_hash, 1001);
    try std.testing.expectError(error.WrongJournalType, fold.applyControl(&sl, &en));
}

test "create_journal registers the journal and enforces its rules" {
    var fix = Fix.init();
    var fold = try controlWithGenesis(&fix);
    defer fold.deinit();

    const mk_payload = struct {
        fn of(_: *const Fix, id: [16]u8, name: []const u8) ![]u8 {
            const buf = try test_alloc.alloc(
                u8,
                createJournalPayloadLen(.{ .journal_id = id, .name = name, .changes = &.{} }),
            );
            encodeCreateJournalPayload(
                .{ .journal_id = id, .name = name, .changes = &.{} },
                buf,
            ) catch |e| return e;
            return buf;
        }
    }.of;

    {
        const payload = try mk_payload(&fix, fix.data_id, "main");
        defer test_alloc.free(payload);
        const en = try fix.entryFor(.create_journal, fix.control_id, 2, 0, payload);
        const sl = try fix.slotFor(1, 2, entry.entryHash(&en), fold.head_slot_hash, 1001);
        try fold.applyControl(&sl, &en);
        try std.testing.expect(fold.journals.contains(fix.data_id));
    }
    {
        // Duplicate id.
        const payload = try mk_payload(&fix, fix.data_id, "other");
        defer test_alloc.free(payload);
        const en = try fix.entryFor(.create_journal, fix.control_id, 3, 0, payload);
        const sl = try fix.slotFor(1, 3, entry.entryHash(&en), fold.head_slot_hash, 1002);
        try std.testing.expectError(error.JournalExists, fold.applyControl(&sl, &en));
    }
    {
        // Empty name.
        const payload = try mk_payload(&fix, "fedcba9876543210".*, "");
        defer test_alloc.free(payload);
        const en = try fix.entryFor(.create_journal, fix.control_id, 3, 0, payload);
        const sl = try fix.slotFor(1, 3, entry.entryHash(&en), fold.head_slot_hash, 1002);
        try std.testing.expectError(error.BadJournalName, fold.applyControl(&sl, &en));
    }
    {
        // Past cluster.max_journals: lower the cap to 1 with a real
        // settings entry, then a second journal is refused.
        const max_journals = schema.keyIndex("cluster.max_journals").?;
        const changes = [_]validate.Change{.{ .key = max_journals, .value = .{ .u32 = 1 } }};
        const pl = SettingsPayload{
            .scope = .cluster,
            .journal_id = @as([16]u8, @splat(0)),
            .changes = &changes,
        };
        const pl_buf = try test_alloc.alloc(u8, settings_fold.payloadLen(pl));
        defer test_alloc.free(pl_buf);
        try settings_fold.encodePayload(pl, pl_buf);
        const en = try fix.entryFor(.settings, fix.control_id, 3, 0, pl_buf);
        const sl = try fix.slotFor(1, 3, entry.entryHash(&en), fold.head_slot_hash, 1002);
        try fold.applyControl(&sl, &en);

        const payload = try mk_payload(&fix, "fedcba9876543210".*, "second");
        defer test_alloc.free(payload);
        const en2 = try fix.entryFor(.create_journal, fix.control_id, 4, 0, payload);
        const sl2 = try fix.slotFor(1, 4, entry.entryHash(&en2), fold.head_slot_hash, 1003);
        try std.testing.expectError(error.TooManyJournals, fold.applyControl(&sl2, &en2));
    }
}

test "settings: cluster changes apply, frozen leadership refuses, bad keys name themselves" {
    var fix = Fix.init();
    var fold = try controlWithGenesis(&fix);
    defer fold.deinit();

    const mk_settings = struct {
        fn of(
            f: *const Fix,
            seq: u64,
            changes: []const validate.Change,
        ) !struct { payload: []u8, en: entry.Entry, sl: slot.Slot } {
            const pl = SettingsPayload{
                .scope = .cluster,
                .journal_id = @as([16]u8, @splat(0)),
                .changes = changes,
            };
            const buf = try test_alloc.alloc(u8, settings_fold.payloadLen(pl));
            try settings_fold.encodePayload(pl, buf);
            const en = try f.entryFor(.settings, f.control_id, seq, 0, buf);
            // The slot is built by the caller (it needs the fold's head).
            return .{ .payload = buf, .en = en, .sl = undefined };
        }
    }.of;

    // A live change to a non-leadership key is accepted.
    {
        const max_journals = schema.keyIndex("cluster.max_journals").?;
        const changes = [_]validate.Change{.{ .key = max_journals, .value = .{ .u32 = 64 } }};
        const m = try mk_settings(&fix, 2, &changes);
        defer test_alloc.free(m.payload);
        const sl = try fix.slotFor(1, 2, entry.entryHash(&m.en), fold.head_slot_hash, 1001);
        try fold.applyControl(&sl, &m.en);
        try std.testing.expectEqual(@as(u32, 64), fold.settings.getU32(max_journals));
    }

    // An unknown key is refused by name.
    {
        const bad = [_]validate.Change{.{ .key = 9999, .value = .{ .u64 = 1 } }};
        const m = try mk_settings(&fix, 3, &bad);
        defer test_alloc.free(m.payload);
        const sl = try nextControlSlot(&fix, &fold, entry.entryHash(&m.en), 1002);
        try std.testing.expectError(error.UnknownSetting, fold.applyControl(&sl, &m.en));
    }

    // A journal-scoped key inside a cluster-scoped entry refuses by scope.
    {
        const ttl = schema.keyIndex("ttl.enforce").?;
        const changes = [_]validate.Change{
            .{ .key = ttl, .value = .{ .enum_value = schema.enumValue(ttl, "all").? } },
        };
        const m = try mk_settings(&fix, 4, &changes);
        defer test_alloc.free(m.payload);
        const sl = try nextControlSlot(&fix, &fold, entry.entryHash(&m.en), 1003);
        try std.testing.expectError(error.ScopeMismatch, fold.applyControl(&sl, &m.en));
    }

    // leadership.mode changes while reconfigurable=false are refused.
    {
        const reconfigurable = schema.keyIndex("leadership.reconfigurable").?;
        const changes = [_]validate.Change{
            .{ .key = reconfigurable, .value = .{ .boolean = false } },
        };
        const m = try mk_settings(&fix, 5, &changes);
        defer test_alloc.free(m.payload);
        const sl = try nextControlSlot(&fix, &fold, entry.entryHash(&m.en), 1004);
        try fold.applyControl(&sl, &m.en);

        const mode = schema.keyIndex("leadership.mode").?;
        const mode_changes = [_]validate.Change{
            .{ .key = mode, .value = .{ .enum_value = schema.enumValue(mode, "configured").? } },
        };
        const m2 = try mk_settings(&fix, 6, &mode_changes);
        defer test_alloc.free(m2.payload);
        const sl2 = try nextControlSlot(&fix, &fold, entry.entryHash(&m2.en), 1005);
        try std.testing.expectError(error.NotLiveChangeable, fold.applyControl(&sl2, &m2.en));
    }
}

test "decode OutOfMemory propagates as fatal, never a refusal" {
    // mapSettingsDecodeError and the decode catch-sites fold a *chain*
    // decode failure into their named refusal, but OutOfMemory must
    // propagate — the apply side treats OOM as fatal (registerEntry), and
    // folding it into a refusal would make the member silently diverge
    // from every member that did not OOM (bug
    // 2026-08-28-sweep3-decode-oom-mapped-to-refusal).
    try std.testing.expectEqual(
        ApplyError.OutOfMemory,
        mapSettingsDecodeError(error.OutOfMemory),
    );
    try std.testing.expectEqual(
        ApplyError.OutOfMemory,
        decodeCatch(error.OutOfMemory, error.BadGenesis),
    );
    try std.testing.expectEqual(
        ApplyError.OutOfMemory,
        decodeCatch(error.OutOfMemory, error.BadControlPayload),
    );
    try std.testing.expectEqual(
        ApplyError.BadGenesis,
        decodeCatch(error.InvalidLength, error.BadGenesis),
    );
    try std.testing.expectEqual(
        ApplyError.UnknownSetting,
        mapSettingsDecodeError(error.UnknownKey),
    );

    // The fold under a failing allocator: the settings decode's first
    // allocation fails inside applyControl, which must report OutOfMemory —
    // the fatal error — not InvalidSettings (a refusal the broadcast path
    // would swallow as "the chain's rules decide").
    var fix = Fix.init();
    var fa = std.testing.FailingAllocator.init(test_alloc, .{});
    var fold = try FoldState.init(fa.allocator(), true, @as([16]u8, @splat(0)));
    defer fold.deinit();
    const g = try fix.genesisPair(&.{});
    defer test_alloc.free(g.payload);
    try fold.applyControl(&g.sl, &g.en);

    const max_journals = schema.keyIndex("cluster.max_journals").?;
    const changes = [_]validate.Change{.{ .key = max_journals, .value = .{ .u32 = 64 } }};
    const pl = SettingsPayload{
        .scope = .cluster,
        .journal_id = @as([16]u8, @splat(0)),
        .changes = &changes,
    };
    const buf = try test_alloc.alloc(u8, settings_fold.payloadLen(pl));
    defer test_alloc.free(buf);
    try settings_fold.encodePayload(pl, buf);
    const en = try fix.entryFor(.settings, fix.control_id, 2, 0, buf);
    const sl = try fix.slotFor(1, 2, entry.entryHash(&en), fold.head_slot_hash, 1001);
    fa.fail_index = fa.alloc_index;
    try std.testing.expectError(error.OutOfMemory, fold.applyControl(&sl, &en));
}

const PayloadFuzzCtx = struct {
    fn fuzzOne(_: @This(), smith: *std.testing.Smith) anyerror!void {
        // The control-entry payload decoders are an untrusted-input surface:
        // a control entry arrives over the wire or off a peer's segment and
        // every member decodes it with the same rule (AGENTS.md -
        // untrusted-input decoders get a fuzz test; PRD 0001 phase 1). Any
        // error is acceptable. A success must be canonical - the payload's
        // encoded length is the input length and re-encoding reproduces the
        // bytes - because the entry's signature pins those bytes, so a
        // decoder that accepts two spellings of one payload lets two members
        // fold the same signed entry differently.
        var buf: [1024]u8 = undefined;
        const len = smith.slice(&buf);
        const bytes = buf[0..len];

        if (decodeGenesisPayload(test_alloc, bytes)) |payload| {
            defer payload.deinit(test_alloc);
            try std.testing.expectEqual(len, genesisPayloadLen(payload));
            const round = try test_alloc.alloc(u8, len);
            defer test_alloc.free(round);
            try encodeGenesisPayload(payload, round);
            try std.testing.expectEqualSlices(u8, bytes, round);
        } else |_| {}

        if (decodeCreateJournalPayload(test_alloc, bytes)) |payload| {
            defer payload.deinit(test_alloc);
            try std.testing.expectEqual(len, createJournalPayloadLen(payload));
            const round = try test_alloc.alloc(u8, len);
            defer test_alloc.free(round);
            try encodeCreateJournalPayload(payload, round);
            try std.testing.expectEqualSlices(u8, bytes, round);
        } else |_| {}

        // The two fixed-shape payloads allocate nothing; their whole contract
        // is that only the exact length decodes.
        if (decodeStalePayload(bytes)) |_| {
            try std.testing.expectEqual(@as(usize, 24), len);
        } else |_| {}
        if (decodeCheckpointPayload(bytes)) |_| {
            try std.testing.expectEqual(@as(usize, 16), len);
        } else |_| {}
    }
};

test "the control payload decoders fuzz over untrusted bytes" {
    try std.testing.fuzz(PayloadFuzzCtx{}, PayloadFuzzCtx.fuzzOne, .{});
}

test "an apply-side allocation failure is fatal, never a settings refusal" {
    // Bug 2026-08-31-apply-side-oom-read-as-a-refusal: three apply-side call
    // sites flattened every failure into `InvalidSettings`, OutOfMemory
    // included. A refusal is a chain verdict every member reaches the same
    // way; OOM is one member's local condition, so reporting it as a refusal
    // makes that member reject an entry every other member accepted and
    // diverge silently. `mapSettingsApplyError` is this file's own rule for
    // the distinction and was not used at those sites.
    //
    // The failure index is swept rather than aimed at one allocation: what
    // has to hold is that *no* index anywhere in the fold yields a refusal,
    // and an aimed index pins the wrong thing as soon as the path allocates
    // once more or once less.
    const authorities = schema.keyIndex("leadership.authorities").?;
    const names = try test_alloc.alloc([]const u8, 2);
    defer {
        for (names) |n| test_alloc.free(n);
        test_alloc.free(names);
    }
    names[0] = try test_alloc.dupe(u8, "a1b2");
    names[1] = try test_alloc.dupe(u8, "node.example");
    const changes = [_]validate.Change{
        .{ .key = authorities, .value = .{ .string_list = names } },
    };

    var fix = Fix.init();
    // Genesis carrying a string_list, so `applyGenesis`'s clone-validate-
    // commit really allocates; then a create_journal, whose apply builds a
    // fresh journal-scoped state and applies its initial settings to it.
    const g = try fix.genesisPair(&changes);
    defer test_alloc.free(g.payload);
    const cj = try test_alloc.alloc(
        u8,
        createJournalPayloadLen(.{ .journal_id = fix.data_id, .name = "main", .changes = &.{} }),
    );
    defer test_alloc.free(cj);
    try encodeCreateJournalPayload(
        .{ .journal_id = fix.data_id, .name = "main", .changes = &.{} },
        cj,
    );
    const cj_en = try fix.entryFor(.create_journal, fix.control_id, 2, 0, cj);
    const cj_sl = try fix.slotFor(1, 2, entry.entryHash(&cj_en), slot.slotHash(&g.sl), 1001);

    for (0..120) |i| {
        var fa = std.testing.FailingAllocator.init(test_alloc, .{ .fail_index = i });
        var fold = FoldState.init(fa.allocator(), true, @as([16]u8, @splat(0))) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        var failure: ?ApplyError = null;
        fold.applyControl(&g.sl, &g.en) catch |err| {
            failure = err;
        };
        if (failure == null) {
            fold.applyControl(&cj_sl, &cj_en) catch |err| {
                failure = err;
            };
        }
        // Deinit before the assertions, so the accounting below sees
        // everything the fold gave back.
        fold.deinit();
        if (failure) |err| {
            try std.testing.expectEqual(ApplyError.OutOfMemory, err);
            // The other half of "a refused apply changes nothing": it owns
            // nothing either. `create_journal`'s duped journal name was
            // evaluated as an argument to `journals.put`, so an OOM in the
            // map's growth orphaned it (bug
            // 2026-08-31-create-journal-name-leaks-on-put-failure).
            try std.testing.expectEqual(fa.allocations, fa.deallocations);
        }
    }
}

test "data entries: valid appends, and each refusal names its reason" {
    var fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer {
        cluster.control.deinit();
        cluster.data.deinit();
    }

    // A valid append folds.
    try appendData(&fix, &cluster.control, &cluster.data, 0, "hello", 1002);
    try std.testing.expectEqual(@as(usize, 1), cluster.data.entries.count());
    const id = entry.Id{ .author = fix.founder_id, .author_seq = 1 };
    try std.testing.expect(cluster.data.entries.contains(id));

    // author_seq is monotone, gaps allowed (OQ 11): a hand-built seq 3
    // after seq 1 is accepted even though 2 was never written.
    const gap = try fix.entryFor(.data, fix.data_id, 3, 0, "gap");
    const gap_sl = try fix.slotFor(
        1,
        (cluster.data.head orelse slot.Position{ .epoch = 1, .seq = 0 }).seq + 1,
        entry.entryHash(&gap),
        cluster.data.head_slot_hash,
        1003,
    );
    try cluster.data.applyData(&cluster.control, &gap_sl, &gap);
    try std.testing.expect(cluster.data.entries.contains(.{
        .author = fix.founder_id,
        .author_seq = 3,
    }));

    // The same author_seq with a different payload is a conflict (dedup
    // is by recorded bytes, not by position).
    const conflict = try fix.entryFor(.data, fix.data_id, 3, 0, "different");
    const conflict_sl = try fix.slotFor(
        1,
        (cluster.data.head orelse slot.Position{ .epoch = 1, .seq = 0 }).seq + 1,
        entry.entryHash(&conflict),
        cluster.data.head_slot_hash,
        1004,
    );
    try std.testing.expectError(
        error.DuplicateConflict,
        cluster.data.applyData(&cluster.control, &conflict_sl, &conflict),
    );
    // A redelivery of an already-slotted entry (same id, same bytes) is an
    // idempotent accept — the unslotted-queue replay path after a crash.
    const redelivered = try fix.entryFor(.data, fix.data_id, 1, 0, "hello");
    const redelivered_sl = try fix.slotFor(
        1,
        cluster.data.head.?.seq + 1,
        entry.entryHash(&redelivered),
        cluster.data.head_slot_hash,
        1004,
    );
    try cluster.data.applyData(&cluster.control, &redelivered_sl, &redelivered);
}

test "data entries: a non-member cannot author, a tampered entry cannot pass" {
    var fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer {
        cluster.control.deinit();
        cluster.data.deinit();
    }

    // A stranger's key is not a member.
    var io_state = std.Io.Threaded.init(test_alloc, .{});
    const stranger = crypto.sign.Ed25519.KeyPair.generate(io_state.io());
    const payload = "by a stranger";
    var en = entry.Entry{
        .kind = .data,
        .journal = fix.data_id,
        .author = deriveMemberId(stranger.public_key.toBytes()),
        .author_seq = 1,
        .author_ts_ms = 0,
        .ttl_ms = 0,
        .payload_hash = entry.payloadHash(payload),
        .payload_len = @intCast(payload.len),
        .payload_omitted = false,
        .signature = undefined,
        .payload = payload,
    };
    en.signature = (try entry.sign(stranger, &en)).toBytes();
    const sl = try fix.slotFor(1, 1, entry.entryHash(&en), cluster.data.head_slot_hash, 1002);
    try std.testing.expectError(
        error.UnknownAuthor,
        cluster.data.applyData(&cluster.control, &sl, &en),
    );

    // A signed entry whose payload is swapped fails the payload hash.
    const original = try fix.entryFor(.data, fix.data_id, 1, 0, "original");
    const tampered = entry.Entry{
        .kind = original.kind,
        .journal = original.journal,
        .author = original.author,
        .author_seq = original.author_seq,
        .author_ts_ms = original.author_ts_ms,
        .ttl_ms = original.ttl_ms,
        .payload_hash = original.payload_hash,
        .payload_len = original.payload_len,
        .payload_omitted = false,
        .signature = original.signature,
        .payload = "TAMPERED",
    };
    const sl2 = try fix.slotFor(
        1,
        1,
        entry.entryHash(&tampered),
        cluster.data.head_slot_hash,
        1002,
    );
    try std.testing.expectError(
        error.BadPayloadHash,
        cluster.data.applyData(&cluster.control, &sl2, &tampered),
    );

    // An entry naming another journal is refused by chain.
    const other = try fix.entryFor(.data, "deadbeefdeadbeef".*, 1, 0, "other journal");
    const sl3 = try fix.slotFor(1, 1, entry.entryHash(&other), cluster.data.head_slot_hash, 1002);
    try std.testing.expectError(
        error.WrongJournal,
        cluster.data.applyData(&cluster.control, &sl3, &other),
    );
}

test "an oversized payload is refused with too_large before anything is folded" {
    var fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer {
        cluster.control.deinit();
        cluster.data.deinit();
    }
    const max_bytes = schema.keyIndex("journal.max_entry_bytes").?;
    try cluster.data.settings.set(max_bytes, .{ .u64 = 8 });
    const head_before = cluster.data.head;
    const head_hash_before = cluster.data.head_slot_hash;
    const entry_count_before = cluster.data.entries.count();
    try std.testing.expectError(
        error.TooLarge,
        appendData(&fix, &cluster.control, &cluster.data, 0, "0123456789", 1002),
    );
    try std.testing.expectEqual(head_before, cluster.data.head);
    try std.testing.expectEqualSlices(u8, &head_hash_before, &cluster.data.head_slot_hash);
    try std.testing.expectEqual(entry_count_before, cluster.data.entries.count());
}

test "chain continuity: bad prev, gapped seq, and backwards clocks are refused" {
    var fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer {
        cluster.control.deinit();
        cluster.data.deinit();
    }
    try appendData(&fix, &cluster.control, &cluster.data, 0, "a", 1002);

    const en = try fix.entryFor(.data, fix.data_id, 2, 0, "b");
    // Bad prev hash.
    var sl = try fix.slotFor(1, 2, entry.entryHash(&en), @as([32]u8, @splat(1)), 1003);
    try std.testing.expectError(
        error.BadPrevHash,
        cluster.data.applyData(&cluster.control, &sl, &en),
    );
    // A gapped slot seq.
    sl = try fix.slotFor(1, 3, entry.entryHash(&en), cluster.data.head_slot_hash, 1003);
    try std.testing.expectError(
        error.BadPosition,
        cluster.data.applyData(&cluster.control, &sl, &en),
    );
    // A backwards slot clock.
    sl = try fix.slotFor(1, 2, entry.entryHash(&en), cluster.data.head_slot_hash, 1001);
    try std.testing.expectError(
        error.BadTimestamp,
        cluster.data.applyData(&cluster.control, &sl, &en),
    );
}

test "a frozen journal refuses data and still folds settings, stale and checkpoints" {
    // RFC 0019 option A: a journal's end state is frozen, not dropped.
    // `journal.allow_append = false` stops new data; everything that lets
    // the journal wind down - a settings entry (including the one that
    // unfreezes it), an author's stale mark, and the checkpoints that
    // reclaim the bytes - must still fold, or the freeze would be a
    // one-way trip and the entries could never expire away.
    var fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer {
        cluster.control.deinit();
        cluster.data.deinit();
    }
    try appendData(&fix, &cluster.control, &cluster.data, 0, "before", 1002);

    const allow_append = schema.keyIndex("journal.allow_append").?;
    const freeze = [_]validate.Change{.{ .key = allow_append, .value = .{ .boolean = false } }};
    try applyJournalSetting(&fix, &cluster, &freeze, 1003);
    try std.testing.expect(!cluster.data.settings.getBool(allow_append));

    // A data entry is now refused, by name.
    {
        const seq = nextAuthorSeq(&cluster.data, fix.founder_id);
        const en = try fix.entryFor(.data, fix.data_id, seq, 0, "after");
        const next = cluster.data.head.?.seq + 1;
        const sl = try fix.slotFor(
            1,
            next,
            entry.entryHash(&en),
            cluster.data.head_slot_hash,
            1004,
        );
        try std.testing.expectError(
            error.JournalFrozen,
            cluster.data.applyData(&cluster.control, &sl, &en),
        );
    }
    try std.testing.expectEqualStrings(
        "journal_frozen",
        refusalName(error.JournalFrozen).?,
    );

    // The entry already in the journal is untouched, and the head did not
    // move: a refusal is not a slot.
    try std.testing.expectEqual(@as(?slot.Position, .{ .epoch = 1, .seq = 2 }), cluster.data.head);

    // An author's stale mark still folds on a frozen journal.
    const stale_enforce = schema.keyIndex("stale.enforce").?;
    const on = [_]validate.Change{.{ .key = stale_enforce, .value = .{
        .enum_value = schema.enumValue(stale_enforce, "author").?,
    } }};
    try applyJournalSetting(&fix, &cluster, &on, 1005);
    {
        var buf: [24]u8 = undefined;
        encodeStalePayload(
            .{ .target = .{ .author = fix.founder_id, .author_seq = 1 } },
            &buf,
        );
        const seq = nextAuthorSeq(&cluster.data, fix.founder_id);
        const en = try fix.entryFor(.stale, fix.data_id, seq, 0, &buf);
        const next = cluster.data.head.?.seq + 1;
        const sl = try fix.slotFor(
            1,
            next,
            entry.entryHash(&en),
            cluster.data.head_slot_hash,
            1006,
        );
        try cluster.data.applyData(&cluster.control, &sl, &en);
    }

    // Unfreezing is an ordinary settings change, and data folds again.
    const thaw = [_]validate.Change{.{ .key = allow_append, .value = .{ .boolean = true } }};
    try applyJournalSetting(&fix, &cluster, &thaw, 1007);
    try appendData(&fix, &cluster.control, &cluster.data, 0, "after thaw", 1008);
}

test "stale: gated by enforce, author-only, idempotent (PRD 0002 G3, G7)" {
    var fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer {
        cluster.control.deinit();
        cluster.data.deinit();
    }
    try appendData(&fix, &cluster.control, &cluster.data, 0, "target", 1002);

    const target_id = entry.Id{ .author = fix.founder_id, .author_seq = 1 };

    // While stale.enforce = off (the default), a stale entry is refused.
    {
        const payload: [24]u8 = undefined;
        var buf: [24]u8 = undefined;
        encodeStalePayload(.{ .target = target_id }, &buf);
        _ = payload;
        const en = try fix.entryFor(.stale, fix.data_id, 2, 0, &buf);
        const sl = try fix.slotFor(1, 2, entry.entryHash(&en), cluster.data.head_slot_hash, 1003);
        try std.testing.expectError(
            error.StalenessDisabled,
            cluster.data.applyData(&cluster.control, &sl, &en),
        );
    }

    // Enable author-marked staleness.
    const stale_enforce = schema.keyIndex("stale.enforce").?;
    const changes = [_]validate.Change{
        .{ .key = stale_enforce, .value = .{
            .enum_value = schema.enumValue(stale_enforce, "author").?,
        } },
    };
    const pl = SettingsPayload{ .scope = .journal, .journal_id = fix.data_id, .changes = &changes };
    const pl_buf = try test_alloc.alloc(u8, settings_fold.payloadLen(pl));
    defer test_alloc.free(pl_buf);
    try settings_fold.encodePayload(pl, pl_buf);
    const en_s = try fix.entryFor(.settings, fix.data_id, 2, 0, pl_buf);
    const sl_s = try fix.slotFor(1, 2, entry.entryHash(&en_s), cluster.data.head_slot_hash, 1003);
    try cluster.data.applyData(&cluster.control, &sl_s, &en_s);

    // A stale for the author's own entry is accepted and marks it.
    {
        var buf: [24]u8 = undefined;
        encodeStalePayload(.{ .target = target_id }, &buf);
        const en = try fix.entryFor(.stale, fix.data_id, 3, 0, &buf);
        const sl = try fix.slotFor(1, 3, entry.entryHash(&en), cluster.data.head_slot_hash, 1004);
        try cluster.data.applyData(&cluster.control, &sl, &en);
        try std.testing.expect(cluster.data.entries.get(target_id).?.stale_marked);
    }

    // A stale for someone else's entry is refused with not_author. The
    // target is authored by the founder; a stranger's stale for it fails
    // before the author check (unknown author), so forge the author instead:
    // an entry by the founder targeting a NON-member's entry id.
    {
        var buf: [24]u8 = undefined;
        encodeStalePayload(.{ .target = .{
            .author = @as([16]u8, @splat(0xBB)),
            .author_seq = 1,
        } }, &buf);
        const en = try fix.entryFor(.stale, fix.data_id, 4, 0, &buf);
        const sl = try fix.slotFor(1, 4, entry.entryHash(&en), cluster.data.head_slot_hash, 1005);
        try std.testing.expectError(
            error.NotAuthor,
            cluster.data.applyData(&cluster.control, &sl, &en),
        );
    }

    // A stale for an unknown entry is refused with unknown_target.
    {
        var buf: [24]u8 = undefined;
        encodeStalePayload(.{ .target = .{ .author = fix.founder_id, .author_seq = 99 } }, &buf);
        const en = try fix.entryFor(.stale, fix.data_id, 4, 0, &buf);
        const sl = try fix.slotFor(1, 4, entry.entryHash(&en), cluster.data.head_slot_hash, 1005);
        try std.testing.expectError(
            error.UnknownTarget,
            cluster.data.applyData(&cluster.control, &sl, &en),
        );
    }

    // Re-marking an already-stale entry is an accepted no-op.
    {
        var buf: [24]u8 = undefined;
        encodeStalePayload(.{ .target = target_id }, &buf);
        const en = try fix.entryFor(.stale, fix.data_id, 4, 0, &buf);
        const sl = try fix.slotFor(1, 4, entry.entryHash(&en), cluster.data.head_slot_hash, 1005);
        try cluster.data.applyData(&cluster.control, &sl, &en);
    }
}

test "checkpoint: removes expired entries deterministically, and validates its range" {
    var fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer {
        cluster.control.deinit();
        cluster.data.deinit();
    }

    // ttl.enforce=all, default 1000 ms, action=delete.
    const enforce = schema.keyIndex("ttl.enforce").?;
    const ttl_default = schema.keyIndex("ttl.default_ms").?;
    const ttl_action = schema.keyIndex("ttl.action").?;
    const changes = [_]validate.Change{
        .{ .key = enforce, .value = .{ .enum_value = schema.enumValue(enforce, "all").? } },
        .{ .key = ttl_default, .value = .{ .u64 = 1000 } },
        .{ .key = ttl_action, .value = .{
            .enum_value = schema.enumValue(ttl_action, "delete").?,
        } },
    };
    const pl = SettingsPayload{ .scope = .journal, .journal_id = fix.data_id, .changes = &changes };
    const pl_buf = try test_alloc.alloc(u8, settings_fold.payloadLen(pl));
    defer test_alloc.free(pl_buf);
    try settings_fold.encodePayload(pl, pl_buf);
    try appendControl(&fix, &cluster.control, &cluster.data, .settings, pl_buf, 1000);

    // Entry slotted at ts 2000, expires at 3000; checkpoint at ts 4000
    // removes it.
    try appendData(&fix, &cluster.control, &cluster.data, 0, "expiring", 2000);
    const expiring_id = entry.Id{ .author = fix.founder_id, .author_seq = 2 };
    try std.testing.expectEqual(
        @as(?u64, 3000),
        cluster.data.entries.get(expiring_id).?.expires_at_ms,
    );

    var cp_buf: [16]u8 = undefined;
    encodeCheckpointPayload(.{ .expire_through = .{ .epoch = 1, .seq = 2 } }, &cp_buf);
    try appendControl(&fix, &cluster.control, &cluster.data, .checkpoint, &cp_buf, 4000);
    try std.testing.expect(cluster.data.entries.get(expiring_id).?.removed);

    // A checkpoint past its own slot is refused.
    var bad_cp: [16]u8 = undefined;
    encodeCheckpointPayload(.{ .expire_through = .{ .epoch = 1, .seq = 99 } }, &bad_cp);
    try std.testing.expectError(
        error.BadCheckpoint,
        appendControl(&fix, &cluster.control, &cluster.data, .checkpoint, &bad_cp, 4001),
    );
}

test "a settings change applies only to slots after it (PRD 0004 G4)" {
    var fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer {
        cluster.control.deinit();
        cluster.data.deinit();
    }

    // Before the change (enforce=off): no expiry instant is computed.
    try appendData(&fix, &cluster.control, &cluster.data, 0, "before", 1000);
    const before_id = entry.Id{ .author = fix.founder_id, .author_seq = 1 };
    try std.testing.expectEqual(
        @as(?u64, null),
        cluster.data.entries.get(before_id).?.expires_at_ms,
    );

    // Turn enforcement on; only later slots get an expiry instant.
    const enforce = schema.keyIndex("ttl.enforce").?;
    const ttl_default = schema.keyIndex("ttl.default_ms").?;
    const changes = [_]validate.Change{
        .{ .key = enforce, .value = .{ .enum_value = schema.enumValue(enforce, "all").? } },
        .{ .key = ttl_default, .value = .{ .u64 = 5000 } },
    };
    const pl = SettingsPayload{ .scope = .journal, .journal_id = fix.data_id, .changes = &changes };
    const pl_buf = try test_alloc.alloc(u8, settings_fold.payloadLen(pl));
    defer test_alloc.free(pl_buf);
    try settings_fold.encodePayload(pl, pl_buf);
    try appendControl(&fix, &cluster.control, &cluster.data, .settings, pl_buf, 2000);

    try appendData(&fix, &cluster.control, &cluster.data, 0, "after", 2000);
    const after_id = entry.Id{ .author = fix.founder_id, .author_seq = 3 };
    try std.testing.expectEqual(
        @as(?u64, 7000),
        cluster.data.entries.get(after_id).?.expires_at_ms,
    );
    // The earlier entry keeps no expiry instant: nothing retroactive.
    try std.testing.expectEqual(
        @as(?u64, null),
        cluster.data.entries.get(before_id).?.expires_at_ms,
    );
}

test "membership kinds belong to the control chain, never a data journal" {
    var fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer {
        cluster.control.deinit();
        cluster.data.deinit();
    }
    for ([_]entry.Kind{ .join, .leave, .epoch, .merge }) |kind| {
        const en = try fix.entryFor(kind, fix.data_id, 2, 0, "payload");
        const sl = try fix.slotFor(
            1,
            1,
            entry.entryHash(&en),
            cluster.data.head_slot_hash,
            1002,
        );
        try std.testing.expectError(
            error.WrongJournalType,
            cluster.data.applyData(&cluster.control, &sl, &en),
        );
    }
}

test "a non-leader is refused when the fold names a different leader" {
    var fix = Fix.init();
    var fold = try controlWithGenesis(&fix);
    defer fold.deinit();

    // Fabricate a second member (as a join entry would, in PRD 0003) and
    // make it the leader; the founder's entries then fail the leader check.
    var io_state = std.Io.Threaded.init(test_alloc, .{});
    const second = crypto.sign.Ed25519.KeyPair.generate(io_state.io());
    const second_id = deriveMemberId(second.public_key.toBytes());
    try fold.members.append(test_alloc, .{
        .id = second_id,
        .public_key = second.public_key.toBytes(),
        .seniority = .{ .epoch = 1, .seq = 2 },
        .address = try test_alloc.dupe(u8, ""),
    });
    fold.epoch = .{ .number = 2, .leader = second_id, .reason = "test" };

    const payload = "not the leader's";
    const en = try fix.entryFor(.settings, fix.control_id, 2, 0, payload);
    const sl = try fix.slotFor(1, 2, entry.entryHash(&en), fold.head_slot_hash, 1002);
    try std.testing.expectError(error.NotLeader, fold.applyControl(&sl, &en));
}

test "a re-slotted data entry folds journal settings/checkpoint/stale as no-ops" {
    // Bug 2026-08-29-merge-data-reslot-refusals: doMergeData re-slotted
    // every record of the losing data branch through applyData, which had
    // no re-slotted variant — a journal-scoped settings or checkpoint
    // entry refused on checkAuthorIsLeader (the author is the losing
    // branch's leader) and a stale entry under a differing enforce refused
    // too, so the heal never converged. The re-slot rule mirrors
    // applyControlReslotted: `data` folds normally, the rest re-slot as
    // no-ops (the survivor's value wins; OQ 33).
    //
    // Since 2026-08-31 the live path infers the same re-slot for the two
    // leader-authored kinds, so a record written by the re-slot rule folds
    // identically when it is read back off disk.
    var fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer {
        cluster.control.deinit();
        cluster.data.deinit();
    }

    // Make the founder a non-leader (a losing branch's author is never the
    // survivor's leader), so the live rule refuses and only the re-slot
    // rule can fold the entry.
    var io_state = std.Io.Threaded.init(test_alloc, .{});
    const second = crypto.sign.Ed25519.KeyPair.generate(io_state.io());
    const second_id = deriveMemberId(second.public_key.toBytes());
    try cluster.control.members.append(test_alloc, .{
        .id = second_id,
        .public_key = second.public_key.toBytes(),
        .seniority = .{ .epoch = 1, .seq = 2 },
        .address = try test_alloc.dupe(u8, ""),
    });
    cluster.control.epoch = .{ .number = 2, .leader = second_id, .reason = "test" };
    // The term the failover opened, as `applyEpoch` would have recorded it:
    // the inference reads the leader of the term the *slot* names, so the
    // fixture has to carry the term too (bug
    // 2026-08-28-sweep3-pre-failover-settings-replay).
    try cluster.control.epoch_leaders.append(test_alloc, .{
        .number = 2,
        .leader = second_id,
    });

    // A slot chained from the data fold's current head (built at apply
    // time, like `appendControl`). Epoch 2, because `doMergeData` re-slots
    // into the survivor's *current* term - that is what makes the record a
    // re-slot rather than the losing branch's own history.
    const next_data_slot = struct {
        fn of(f: *const Fix, data: *const FoldState, en: *const entry.Entry, ts: u64) !slot.Slot {
            return f.slotFor(
                2,
                (data.head orelse slot.Position{ .epoch = 2, .seq = 0 }).seq + 1,
                entry.entryHash(en),
                data.head_slot_hash,
                ts,
            );
        }
    }.of;

    // Journal-scoped settings: the author is not the leader, so this can
    // only be a re-slot, and both the live path and the explicit re-slot
    // fold it as a no-op — the survivor's value stays. They have to agree:
    // the re-slot flag is not written to disk, so replaying this record
    // from a store or a sync page has only the live path to fold it with
    // (bug 2026-08-31-data-reslot-cannot-be-replayed).
    const ttl = schema.keyIndex("ttl.default_ms").?;
    const ttl_before = cluster.data.settings.getU64(ttl);
    const changes = [_]validate.Change{.{ .key = ttl, .value = .{ .u64 = 2000 } }};
    const pl = SettingsPayload{ .scope = .journal, .journal_id = fix.data_id, .changes = &changes };
    const pl_buf = try test_alloc.alloc(u8, settings_fold.payloadLen(pl));
    defer test_alloc.free(pl_buf);
    try settings_fold.encodePayload(pl, pl_buf);
    const settings_en = try fix.entryFor(.settings, fix.data_id, 2, 0, pl_buf);
    const settings_sl = try next_data_slot(&fix, &cluster.data, &settings_en, 1002);
    try cluster.data.applyData(&cluster.control, &settings_sl, &settings_en);
    try std.testing.expectEqual(ttl_before, cluster.data.settings.getU64(ttl));

    // A stale mark: the re-slot is a no-op (no target lookup at all).
    var stale_buf: [24]u8 = undefined;
    encodeStalePayload(.{ .target = .{
        .author = @as([16]u8, @splat(1)),
        .author_seq = 99,
    } }, &stale_buf);
    const stale_en = try fix.entryFor(.stale, fix.data_id, 3, 0, &stale_buf);
    const stale_sl = try next_data_slot(&fix, &cluster.data, &stale_en, 1003);
    try cluster.data.applyDataReslotted(&cluster.control, &stale_sl, &stale_en);

    // A checkpoint: the re-slot is a no-op (no range validation at all).
    var cp_buf: [16]u8 = undefined;
    encodeCheckpointPayload(.{ .expire_through = .{ .epoch = 1, .seq = 99 } }, &cp_buf);
    const cp_en = try fix.entryFor(.checkpoint, fix.data_id, 4, 0, &cp_buf);
    const cp_sl = try next_data_slot(&fix, &cluster.data, &cp_en, 1004);
    try cluster.data.applyDataReslotted(&cluster.control, &cp_sl, &cp_en);

    // A data entry re-slots normally.
    const data_en = try fix.entryFor(.data, fix.data_id, 5, 0, "payload");
    const data_sl = try next_data_slot(&fix, &cluster.data, &data_en, 1005);
    try cluster.data.applyDataReslotted(&cluster.control, &data_sl, &data_en);
    const data_id = entry.Id{ .author = fix.founder_id, .author_seq = 5 };
    // The four re-slots chained at seqs 1..4 (the data fold was empty, so
    // the first re-slot starts the chain, as in doMergeData).
    try std.testing.expectEqual(
        slot.Position{ .epoch = 2, .seq = 4 },
        cluster.data.entries.get(data_id).?.position,
    );
}

test "a pre-failover journal settings record still folds when it is replayed" {
    // Bug 2026-08-28-sweep3-pre-failover-settings-replay: a journal-scoped
    // `settings` record authored by the leader of a past term used to be
    // refused on reopen (`NotLeader`), because its author was checked
    // against the *current* epoch's leader. The live re-slot inference
    // added for 2026-08-31-data-reslot-cannot-be-replayed removed the
    // refusal but replaced it with silent loss: the record now looks like a
    // merge re-slot and folds as a no-op, so a member that restarts after a
    // failover loses the journal's settings while every member that did not
    // restart keeps them. The discriminator is the record's own slot: a
    // live record is authored by the leader that signed its slot, a merge
    // re-slot is not.
    var fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer {
        cluster.control.deinit();
        cluster.data.deinit();
    }

    // Live: the founder is the epoch-1 leader, so the journal-scoped
    // settings entry it authors applies.
    const ttl = schema.keyIndex("ttl.default_ms").?;
    const changes = [_]validate.Change{.{ .key = ttl, .value = .{ .u64 = 2000 } }};
    const pl = SettingsPayload{ .scope = .journal, .journal_id = fix.data_id, .changes = &changes };
    const pl_buf = try test_alloc.alloc(u8, settings_fold.payloadLen(pl));
    defer test_alloc.free(pl_buf);
    try settings_fold.encodePayload(pl, pl_buf);
    const en = try fix.entryFor(.settings, fix.data_id, 2, 0, pl_buf);
    const sl = try fix.slotFor(1, 1, entry.entryHash(&en), cluster.data.head_slot_hash, 1002);
    try cluster.data.applyData(&cluster.control, &sl, &en);
    try std.testing.expectEqual(@as(u64, 2000), cluster.data.settings.getU64(ttl));

    // A failover: a second member takes epoch 2. The record on disk does
    // not move, and nothing re-slots it — it is the survivor's own history.
    var io_state = std.Io.Threaded.init(test_alloc, .{});
    const second = crypto.sign.Ed25519.KeyPair.generate(io_state.io());
    const second_id = deriveMemberId(second.public_key.toBytes());
    try cluster.control.members.append(test_alloc, .{
        .id = second_id,
        .public_key = second.public_key.toBytes(),
        .seniority = .{ .epoch = 1, .seq = 2 },
        .address = try test_alloc.dupe(u8, ""),
    });
    cluster.control.epoch = .{ .number = 2, .leader = second_id, .reason = "test" };
    try cluster.control.epoch_leaders.append(test_alloc, .{
        .number = 2,
        .leader = second_id,
    });

    // Replay, as `foldJournal` does on reopen: a fresh data fold against
    // the *final* control fold, whose epoch has moved past the record's.
    var replay = try FoldState.init(test_alloc, false, fix.data_id);
    defer replay.deinit();
    try replay.applyData(&cluster.control, &sl, &en);
    try std.testing.expectEqual(@as(u64, 2000), replay.settings.getU64(ttl));
}

test "fold hash is deterministic over the same chain and changes with it" {
    var fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer {
        cluster.control.deinit();
        cluster.data.deinit();
    }
    try appendData(&fix, &cluster.control, &cluster.data, 0, "one", 1002);
    try appendData(&fix, &cluster.control, &cluster.data, 0, "two", 1003);

    const h1 = try cluster.control.hash(test_alloc);
    const h2 = try cluster.data.hash(test_alloc);

    // A second fold of the same chain (replay from genesis) matches: build
    // a fresh cluster and append the identical chain.
    var fresh = try clusterWithDataJournal(&fix);
    defer {
        fresh.control.deinit();
        fresh.data.deinit();
    }
    try appendData(&fix, &fresh.control, &fresh.data, 0, "one", 1002);
    try appendData(&fix, &fresh.control, &fresh.data, 0, "two", 1003);
    try std.testing.expectEqualSlices(u8, &h1, &(try fresh.control.hash(test_alloc)));
    try std.testing.expectEqualSlices(u8, &h2, &(try fresh.data.hash(test_alloc)));

    // A different payload changes the data fold's hash.
    try appendData(&fix, &cluster.control, &cluster.data, 0, "three", 1004);
    const h3 = try cluster.data.hash(test_alloc);
    try std.testing.expect(!std.mem.eql(u8, &h2, &h3));
}

test "control payload codecs round-trip" {
    const changes = [_]validate.Change{
        .{ .key = schema.keyIndex("cluster.max_journals").?, .value = .{ .u32 = 42 } },
    };
    const g = GenesisPayload{ .founder_key = @as([32]u8, @splat(7)), .changes = &changes };
    const g_buf = try test_alloc.alloc(u8, genesisPayloadLen(g));
    defer test_alloc.free(g_buf);
    try encodeGenesisPayload(g, g_buf);
    var g2 = try decodeGenesisPayload(test_alloc, g_buf);
    defer g2.deinit(test_alloc);
    try std.testing.expectEqualSlices(u8, &g.founder_key, &g2.founder_key);
    try std.testing.expectEqual(@as(usize, 1), g2.changes.len);

    const ttl_default = schema.keyIndex("ttl.default_ms").?;
    const j_changes = [_]validate.Change{
        .{ .key = ttl_default, .value = .{ .u64 = 1000 } },
    };
    const cj = CreateJournalPayload{
        .journal_id = @as([16]u8, @splat(9)),
        .name = "main",
        .changes = &j_changes,
    };
    const cj_buf = try test_alloc.alloc(u8, createJournalPayloadLen(cj));
    defer test_alloc.free(cj_buf);
    try encodeCreateJournalPayload(cj, cj_buf);
    var cj2 = try decodeCreateJournalPayload(test_alloc, cj_buf);
    defer cj2.deinit(test_alloc);
    try std.testing.expectEqualSlices(u8, &cj.journal_id, &cj2.journal_id);
    try std.testing.expectEqualStrings("main", cj2.name);

    var stale_buf: [24]u8 = undefined;
    encodeStalePayload(.{ .target = .{
        .author = @as([16]u8, @splat(1)),
        .author_seq = 5,
    } }, &stale_buf);
    const stale = try decodeStalePayload(&stale_buf);
    try std.testing.expectEqual(@as(u64, 5), stale.target.author_seq);

    var cp_buf: [16]u8 = undefined;
    encodeCheckpointPayload(.{ .expire_through = .{ .epoch = 2, .seq = 3 } }, &cp_buf);
    const cp = try decodeCheckpointPayload(&cp_buf);
    try std.testing.expectEqual(@as(u64, 2), cp.expire_through.epoch);
    try std.testing.expectEqual(@as(u64, 3), cp.expire_through.seq);
}

test "a create-journal name past the u16 codec cap is refused at encode" {
    // Bug 2026-08-29-create-journal-name-codec-overflow: the name-length
    // field is u16, so a name of 65,536 bytes used to panic in debug via
    // an unchecked @intCast (and wrap in release).
    const big = try test_alloc.alloc(u8, 65_536);
    defer test_alloc.free(big);
    @memset(big, 'a');
    const payload = CreateJournalPayload{
        .journal_id = @as([16]u8, @splat(9)),
        .name = big,
        .changes = &.{},
    };
    const buf = try test_alloc.alloc(u8, createJournalPayloadLen(payload));
    defer test_alloc.free(buf);
    try std.testing.expectError(
        error.SettingsTooLarge,
        encodeCreateJournalPayload(payload, buf),
    );
}

test "a re-slotted control entry is inferred from its author and epoch (OQ 33 replay)" {
    var fix = Fix.init();
    var fold = try controlWithGenesis(&fix);
    defer fold.deinit();

    var io_state = std.Io.Threaded.init(test_alloc, .{});
    const second = crypto.sign.Ed25519.KeyPair.generate(io_state.io());
    const second_id = deriveMemberId(second.public_key.toBytes());

    // The second member joins (admitted by the founder).
    const join_payload = try test_alloc.alloc(
        u8,
        membership.joinPayloadLen(.{
            .member_id = second_id,
            .public_key = second.public_key.toBytes(),
            .address = "node-2",
        }),
    );
    defer test_alloc.free(join_payload);
    membership.encodeJoinPayload(
        .{
            .member_id = second_id,
            .public_key = second.public_key.toBytes(),
            .address = "node-2",
        },
        join_payload,
    );
    const join_en = try fix.entryFor(.join, fix.control_id, 2, 0, join_payload);
    const join_sl = try fix.slotFor(1, 2, entry.entryHash(&join_en), fold.head_slot_hash, 1001);
    try fold.applyControl(&join_sl, &join_en);

    // The founder (leader) changes a setting live; the live rule applies it.
    // The key is cluster-scoped — a cluster settings entry cannot touch a
    // journal-scoped key (fold.zig's scope filter).
    const heartbeat = schema.keyIndex("cluster.heartbeat_ms").?;
    const settings_payload = try test_alloc.alloc(
        u8,
        settings_fold.payloadLen(.{
            .scope = .cluster,
            .journal_id = @as([16]u8, @splat(0)),
            .changes = &[_]validate.Change{.{ .key = heartbeat, .value = .{ .u64 = 5000 } }},
        }),
    );
    defer test_alloc.free(settings_payload);
    try settings_fold.encodePayload(
        .{
            .scope = .cluster,
            .journal_id = @as([16]u8, @splat(0)),
            .changes = &[_]validate.Change{.{ .key = heartbeat, .value = .{ .u64 = 5000 } }},
        },
        settings_payload,
    );
    const live_en = try fix.entryFor(.settings, fix.control_id, 3, 0, settings_payload);
    const live_sl = try fix.slotFor(1, 3, entry.entryHash(&live_en), fold.head_slot_hash, 1002);
    try fold.applyControl(&live_sl, &live_en);
    try std.testing.expectEqual(@as(u64, 5000), fold.settings.getU64(heartbeat));

    // A merge re-slot: the losing branch's settings entry, authored by the
    // second member and re-slotted by the founder at the current epoch. The
    // live rule would refuse it (not the leader); the re-slot inference
    // applies it as a no-op — the survivor's value wins (OQ 33).
    const other_payload = try test_alloc.alloc(
        u8,
        settings_fold.payloadLen(.{
            .scope = .cluster,
            .journal_id = @as([16]u8, @splat(0)),
            .changes = &[_]validate.Change{.{ .key = heartbeat, .value = .{ .u64 = 9000 } }},
        }),
    );
    defer test_alloc.free(other_payload);
    try settings_fold.encodePayload(
        .{
            .scope = .cluster,
            .journal_id = @as([16]u8, @splat(0)),
            .changes = &[_]validate.Change{.{ .key = heartbeat, .value = .{ .u64 = 9000 } }},
        },
        other_payload,
    );
    var re_en = entry.Entry{
        .kind = .settings,
        .journal = fix.control_id,
        .author = second_id,
        .author_seq = 1,
        .author_ts_ms = 0,
        .ttl_ms = 0,
        .payload_hash = entry.payloadHash(other_payload),
        .payload_len = @intCast(other_payload.len),
        .payload_omitted = false,
        .signature = undefined,
        .payload = other_payload,
    };
    re_en.signature = (try entry.sign(second, &re_en)).toBytes();
    const re_sl = try fix.slotFor(1, 4, entry.entryHash(&re_en), fold.head_slot_hash, 1003);
    try fold.applyControl(&re_sl, &re_en);
    try std.testing.expectEqual(@as(u64, 5000), fold.settings.getU64(heartbeat));
    try std.testing.expect(fold.entries.get(re_en.id()) != null);

    // A re-slotted epoch at the current number is a no-op too: the losing
    // branch's epoch entry names the second member, but the founder's term
    // survives.
    var epoch_buf: [epoch.epoch_payload_len]u8 = undefined;
    epoch.encodeEpochPayload(
        .{ .number = 1, .reason = .leader_lost, .leader = second_id },
        &epoch_buf,
    );
    var ep_en = entry.Entry{
        .kind = .epoch,
        .journal = fix.control_id,
        .author = second_id,
        .author_seq = 2,
        .author_ts_ms = 0,
        .ttl_ms = 0,
        .payload_hash = entry.payloadHash(&epoch_buf),
        .payload_len = epoch.epoch_payload_len,
        .payload_omitted = false,
        .signature = undefined,
        .payload = &epoch_buf,
    };
    ep_en.signature = (try entry.sign(second, &ep_en)).toBytes();
    const ep_sl = try fix.slotFor(1, 5, entry.entryHash(&ep_en), fold.head_slot_hash, 1004);
    try fold.applyControl(&ep_sl, &ep_en);
    try std.testing.expectEqual(@as(u64, 1), fold.epoch.?.number);
    try std.testing.expectEqualSlices(u8, &fix.founder_id, &fold.epoch.?.leader);
}

test "a re-slotted create_journal is accepted and registers the journal" {
    // Bug 2026-08-28-reslotted-create-journal-refused: the re-slot routing
    // sent every non-leader-authored create_journal to the live rule, whose
    // author check can never hold for a re-slot — the author is the losing
    // branch's leader, not the survivor's — so the merge stalled whenever
    // the losing branch had created a journal during the partition.
    var fix = Fix.init();
    var fold = try controlWithGenesis(&fix);
    defer fold.deinit();

    var io_state = std.Io.Threaded.init(test_alloc, .{});
    const second = crypto.sign.Ed25519.KeyPair.generate(io_state.io());
    const second_id = deriveMemberId(second.public_key.toBytes());

    // The second member joins (admitted by the founder).
    const join_payload = try test_alloc.alloc(
        u8,
        membership.joinPayloadLen(.{
            .member_id = second_id,
            .public_key = second.public_key.toBytes(),
            .address = "node-2",
        }),
    );
    defer test_alloc.free(join_payload);
    membership.encodeJoinPayload(
        .{
            .member_id = second_id,
            .public_key = second.public_key.toBytes(),
            .address = "node-2",
        },
        join_payload,
    );
    const join_en = try fix.entryFor(.join, fix.control_id, 2, 0, join_payload);
    const join_sl = try fix.slotFor(1, 2, entry.entryHash(&join_en), fold.head_slot_hash, 1001);
    try fold.applyControl(&join_sl, &join_en);

    // The losing branch's create_journal, re-slotted by the survivor. The
    // payload, name and max-journals rules still run; only the author check
    // is relaxed (the bytes are already signature-checked against the
    // member table).
    const new_journal_id = "fedcba9876543210".*;
    const cj_payload = try test_alloc.alloc(
        u8,
        createJournalPayloadLen(.{ .journal_id = new_journal_id, .name = "side", .changes = &.{} }),
    );
    defer test_alloc.free(cj_payload);
    try encodeCreateJournalPayload(
        .{ .journal_id = new_journal_id, .name = "side", .changes = &.{} },
        cj_payload,
    );
    var cj_en = entry.Entry{
        .kind = .create_journal,
        .journal = fix.control_id,
        .author = second_id,
        .author_seq = 1,
        .author_ts_ms = 0,
        .ttl_ms = 0,
        .payload_hash = entry.payloadHash(cj_payload),
        .payload_len = @intCast(cj_payload.len),
        .payload_omitted = false,
        .signature = undefined,
        .payload = cj_payload,
    };
    cj_en.signature = (try entry.sign(second, &cj_en)).toBytes();
    const cj_sl = try fix.slotFor(1, 3, entry.entryHash(&cj_en), fold.head_slot_hash, 1002);
    try fold.applyControl(&cj_sl, &cj_en);
    try std.testing.expect(fold.journals.contains(new_journal_id));
    try std.testing.expect(fold.entries.get(cj_en.id()) != null);
}

test "a checkpoint inside merge.settle_ms of a real merge entry is refused" {
    // Bug 2026-08-28-merge-settle-rule-dead: applyCheckpoint read the data
    // fold's last_merge, which no code ever sets — the merge fact lives on
    // the control fold. A real merge entry folds here, then a data
    // checkpoint within settle_ms must be refused.
    var fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer {
        cluster.control.deinit();
        cluster.data.deinit();
    }

    var merge_buf: [16]u8 = undefined;
    epoch.encodeMergePayload(.{ .branch_epoch = 1, .branch_seq = 2 }, &merge_buf);
    const merge_en = try fix.entryFor(.merge, fix.control_id, 3, 0, &merge_buf);
    const merge_sl = try fix.slotFor(
        1,
        3,
        entry.entryHash(&merge_en),
        cluster.control.head_slot_hash,
        2000,
    );
    try cluster.control.applyControl(&merge_sl, &merge_en);
    try std.testing.expect(cluster.control.last_merge != null);

    // A checkpoint whose slot predates the merge (ts 1500 < the merge's
    // 2000) must fold when it is in the chain: refusing it would brick the
    // survivor's reopen, which folds the control chain (with the merge) before
    // this journal (bug 2026-08-30-merge-settle-bricks-reopen). A leader whose
    // clock is behind the merge does not get to emit one, though.
    var pre_buf: [16]u8 = undefined;
    encodeCheckpointPayload(.{ .expire_through = .{ .epoch = 1, .seq = 1 } }, &pre_buf);
    const pre_en = try fix.entryFor(
        .checkpoint,
        fix.data_id,
        nextAuthorSeq(&cluster.data, fix.founder_id),
        0,
        &pre_buf,
    );
    const pre_sl = try fix.slotFor(1, 1, entry.entryHash(&pre_en), slot.genesis_prev, 1500);
    try std.testing.expectError(
        error.MergeSettling,
        cluster.data.applyData(&cluster.control, &pre_sl, &pre_en),
    );
    try cluster.data.applyAccepted(&cluster.control, &pre_sl, &pre_en);

    // A checkpoint 3000 ms after the merge's slot: inside settle_ms
    // (default 30000) — refused.
    var cp_buf: [16]u8 = undefined;
    encodeCheckpointPayload(.{ .expire_through = .{ .epoch = 1, .seq = 2 } }, &cp_buf);
    const cp_en = try fix.entryFor(
        .checkpoint,
        fix.data_id,
        nextAuthorSeq(&cluster.data, fix.founder_id),
        0,
        &cp_buf,
    );
    const cp_sl = try fix.slotFor(
        1,
        (cluster.data.head orelse slot.Position{ .epoch = 1, .seq = 0 }).seq + 1,
        entry.entryHash(&cp_en),
        cluster.data.head_slot_hash,
        5000,
    );
    try std.testing.expectError(
        error.MergeSettling,
        cluster.data.applyData(&cluster.control, &cp_sl, &cp_en),
    );

    // Once settle_ms has passed, a post-merge checkpoint is accepted.
    const late_sl = try fix.slotFor(
        1,
        (cluster.data.head orelse slot.Position{ .epoch = 1, .seq = 0 }).seq + 1,
        entry.entryHash(&cp_en),
        cluster.data.head_slot_hash,
        40_000,
    );
    try cluster.data.applyData(&cluster.control, &late_sl, &cp_en);
}

test "a redelivery below the author's last_seq does not lower it" {
    // Bug 2026-08-28-redelivery-lowers-author-seq: registerEntry wrote
    // last_seq unconditionally, so a redelivered old entry lowered the
    // high-water mark and a *conflicting* entry between the lowered mark
    // and the true last seq passed the seq check without any dedup
    // comparison.
    var fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer {
        cluster.control.deinit();
        cluster.data.deinit();
    }
    const j = fix.data_id;

    const e1 = try fix.entryFor(.data, j, 5, 0, "one");
    const e2 = try fix.entryFor(.data, j, 6, 0, "two");
    const sl1 = try fix.slotFor(1, 1, entry.entryHash(&e1), slot.genesis_prev, 1000);
    const sl2 = try fix.slotFor(1, 2, entry.entryHash(&e2), slot.slotHash(&sl1), 1001);
    try cluster.data.applyData(&cluster.control, &sl1, &e1);
    try cluster.data.applyData(&cluster.control, &sl2, &e2);

    // A re-slot redelivers E1 (byte-identical) at a new position.
    const sl1r = try fix.slotFor(1, 3, entry.entryHash(&e1), slot.slotHash(&sl2), 1002);
    try cluster.data.applyData(&cluster.control, &sl1r, &e1);

    // A conflicting entry with E2's id must still be refused: the
    // redelivery must not have lowered the high-water mark below 6.
    const e2_conflict = try fix.entryFor(.data, j, 6, 0, "conflict");
    const sl4 = try fix.slotFor(
        1,
        4,
        entry.entryHash(&e2_conflict),
        slot.slotHash(&sl1r),
        1003,
    );
    try std.testing.expectError(
        error.DuplicateConflict,
        cluster.data.applyData(&cluster.control, &sl4, &e2_conflict),
    );
}

test "a create_journal name_len near max u16 is refused, not an overflowing sum" {
    // Bug 2026-08-29-entry-decode-payload-len-overflow: the literal `18`
    // coerced down to the peer type, so `18 + name_len` computed in u16 and a
    // name_len near max u16 overflowed the sum — a panic in safe modes, on a
    // payload a peer chose. It must be refused like any other bad length.
    var bytes: [18 + 4]u8 = @as([22]u8, @splat(0));
    std.mem.writeInt(u16, bytes[16..18], std.math.maxInt(u16), .little);
    try std.testing.expectError(
        error.InvalidLength,
        decodeCreateJournalPayload(test_alloc, &bytes),
    );
}

test "a control record offered to a fold with no epoch is refused, not a null unwrap" {
    // Bug 2026-08-29-chainless-member-null-epoch-panic: a chainless member's
    // control fold has the zero journal id and no epoch, and the journal-id
    // check passes for a record whose journal id is also zeros - so the next
    // line unwrapped a null epoch on bytes a peer chose.
    var fix = Fix.init();
    const zero_id = @as([16]u8, @splat(0));
    var fold = try FoldState.init(test_alloc, true, zero_id);
    defer fold.deinit();

    var payload: [16]u8 = undefined;
    encodeCheckpointPayload(.{ .expire_through = .{ .epoch = 1, .seq = 1 } }, &payload);
    const en = try fix.entryFor(.settings, zero_id, 1, 0, &payload);
    const sl = try fix.slotFor(1, 1, entry.entryHash(&en), slot.genesis_prev, 1000);

    try std.testing.expectError(error.NoEpoch, fold.applyControl(&sl, &en));
    try std.testing.expectError(error.NoEpoch, fold.applyControlReslotted(&sl, &en));
    try std.testing.expectEqualStrings("no_epoch", refusalName(error.NoEpoch).?);
}

test "parallel verification folds the valid prefix and reports the first serial error" {
    const fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer cluster.control.deinit();
    defer cluster.data.deinit();
    var records: [80]segment.Record = undefined;
    var prev = cluster.data.head_slot_hash;
    for (&records, 1..) |*rec, i| {
        const en = try fix.entryFor(.data, fix.data_id, i, 0, "ok");
        const sl = try fix.slotFor(1, i, entry.entryHash(&en), prev, 1000 + i);
        rec.* = .{ .slot = sl, .entry = en, .next_offset = 0 };
        prev = slot.slotHash(&sl);
    }
    records[70].slot.signature[0] ^= 1;
    records[7].entry.?.signature[0] ^= 1;
    records[7].slot.prev_slot_hash[0] ^= 1;
    const data = &cluster.data;
    const control = &cluster.control;
    try std.testing.expectError(error.BadPrevHash, data.applyBatch(control, &records, .group));
    try std.testing.expectEqual(7, data.head.?.seq);
    records[7].slot.prev_slot_hash[0] ^= 1;
    try std.testing.expectError(error.BadSignature, data.applyBatch(control, records[7..], .group));
    records[7].entry.?.signature[0] ^= 1;
    records[7].entry.?.payload = "no";
    try std.testing.expectError(
        error.BadPayloadHash,
        data.applyBatch(control, records[7..], .group),
    );
    records[7].entry.?.payload = "ok";
    try std.testing.expectError(error.BadSignature, data.applyBatch(control, records[7..], .group));
    try std.testing.expectEqual(70, data.head.?.seq);
    records[70].slot.signature[0] ^= 1;
    records[70].slot.entry_hash[0] ^= 1;
    try std.testing.expectError(error.Corrupt, data.applyBatch(control, records[70..], .prefix));
    try std.testing.expectEqual(70, data.head.?.seq);
}

/// The rules of `replayData`, one record at a time: decode, then fold.
fn replaySerially(
    fold: *FoldState,
    control: *const FoldState,
    bytes: []const u8,
    mode: FoldState.Mode,
) !void {
    var rest = bytes;
    while (rest.len != 0) {
        const rec = try segment.decodeRecord(rest);
        rest = rest[rec.next_offset..];
        const en = if (rec.entry) |*e| e else {
            try fold.advanceHead(&rec.slot);
            continue;
        };
        if (mode == .prefix and !std.mem.eql(u8, &rec.slot.entry_hash, &entry.entryHash(en)))
            return error.Corrupt;
        if (rec.slot.epoch > control.epoch.?.number) {
            if (mode == .reopen) continue;
            return error.BadPosition;
        }
        try fold.applyData(control, &rec.slot, en);
    }
}

const Fault = enum {
    slot_signature,
    entry_signature,
    payload,
    prev_hash,
    entry_hash,
    leader,
    author,
    journal,
    magic,
    kind,
    later_epoch,
    timestamp,
    crc,
    length_past_end,
    length_too_short,

    /// Damages the record at the start of `bytes`. The CRC is made to match
    /// again where the fault has to get past the decoder.
    fn inflict(self: Fault, bytes: []u8) void {
        const end = std.mem.readInt(u32, bytes[0..4], .little) + segment.record_prefix_len;
        const body = bytes[segment.record_prefix_len..end];
        const en: usize = @min(body.len - 1, slot.encoded_len);
        switch (self) {
            .slot_signature => body[104] ^= 1,
            .entry_signature => body[@min(body.len - 1, en + 100)] ^= 1,
            .payload => body[body.len - 1] ^= 1,
            .prev_hash => body[56] ^= 1,
            .entry_hash => body[24] ^= 1,
            .leader => body[88] ^= 1,
            .author => body[@min(body.len - 1, en + 24)] ^= 1,
            .journal => body[@min(body.len - 1, en + 8)] ^= 1,
            .magic => body[en] ^= 1,
            .kind => body[@min(body.len - 1, en + 6)] = 99,
            .later_epoch => body[0] = 2,
            .timestamp => @memset(body[16..24], 0),
            .crc => bytes[4] ^= 1,
            .length_past_end => std.mem.writeInt(u32, bytes[0..4], 0xffff_fff0, .little),
            .length_too_short => std.mem.writeInt(u32, bytes[0..4], 9, .little),
        }
        if (self != .crc)
            std.mem.writeInt(u32, bytes[4..8], std.hash.Crc32.hash(body), .little);
    }
};

/// An encoded data journal: `count` records with a slot-only one and one
/// without its payload among them, as compaction leaves them behind.
const Encoded = struct {
    bytes: []u8,
    offsets: []usize,

    fn init(fix: *const Fix, count: usize) !Encoded {
        var bytes = std.ArrayListUnmanaged(u8).empty;
        errdefer bytes.deinit(test_alloc);
        const offsets = try test_alloc.alloc(usize, count);
        errdefer test_alloc.free(offsets);
        var prev = slot.genesis_prev;
        for (offsets, 1..) |*offset, i| {
            var en = try fix.entryFor(.data, fix.data_id, i, 0, "payload"[0 .. i % 8]);
            const sl = try fix.slotFor(1, i, entry.entryHash(&en), prev, 1000 + i);
            prev = slot.slotHash(&sl);
            offset.* = bytes.items.len;
            if (i == 20) {
                segment.encodeSlotOnlyRecord(
                    &sl,
                    try bytes.addManyAsSlice(test_alloc, segment.slotOnlyRecordSize()),
                );
                continue;
            }
            if (i == 23) en.payload = &.{};
            segment.encodeRecord(
                &sl,
                &en,
                try bytes.addManyAsSlice(test_alloc, segment.recordSize(&sl, &en)),
            );
        }
        return .{ .bytes = try bytes.toOwnedSlice(test_alloc), .offsets = offsets };
    }

    fn deinit(self: Encoded) void {
        test_alloc.free(self.bytes);
        test_alloc.free(self.offsets);
    }
};

test "a threaded replay stops at the record and with the refusal of a serial one" {
    const fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer cluster.control.deinit();
    defer cluster.data.deinit();
    const journal = try Encoded.init(&fix, 150);
    defer journal.deinit();
    const bytes = try test_alloc.alloc(u8, journal.bytes.len);
    defer test_alloc.free(bytes);

    // One set of threads for all rounds: a refusal must leave it usable.
    // The short ring makes the places in it come round several times.
    var workers = Workers{
        .allocator = test_alloc,
        .cpus = 4,
        .share = 64,
        .grain = 16,
        .depth = 4,
    };
    defer workers.deinit();
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    // Around the ends of grains and of the ring.
    const places = [_]usize{ 0, 1, 14, 15, 16, 17, 19, 22, 31, 32, 63, 64, 65, 100, 149 };
    var refusals = std.EnumSet(Fault).empty;
    for (0..31) |round| {
        @memcpy(bytes, journal.bytes);
        // Round 0 is the undamaged journal. Then every fault leads once in each mode,
        // with up to two more anywhere, also in the same record.
        for (0..@min(round, 1 + round % 3)) |i| {
            const tags = std.enums.values(Fault);
            const fault = if (i == 0) tags[round % tags.len] else random.enumValue(Fault);
            const place = journal.offsets[places[random.uintLessThan(usize, places.len)]];
            if (std.mem.readInt(u32, bytes[place..][0..4], .little) > bytes.len or
                std.mem.readInt(u32, bytes[place..][0..4], .little) < slot.encoded_len) continue;
            fault.inflict(bytes[place..]);
            if (i == 0) refusals.insert(fault);
        }
        const mode: FoldState.Mode = if (round % 2 == 0) .reopen else .prefix;
        var serial = try FoldState.init(test_alloc, false, fix.data_id);
        defer serial.deinit();
        var threaded = try FoldState.init(test_alloc, false, fix.data_id);
        defer threaded.deinit();
        threaded.workers = &workers;
        const want = replaySerially(&serial, &cluster.control, bytes, mode);
        try std.testing.expectEqual(want, threaded.replayData(&cluster.control, bytes, mode));
        try std.testing.expectEqual(serial.head, threaded.head);
        try std.testing.expectEqual(
            try serial.hash(test_alloc),
            try threaded.hash(test_alloc),
        );
        if (round == 0) try want;
    }
    try std.testing.expectEqual(3, workers.started);
    try std.testing.expect(refusals.eql(.full));
}

test "the batch entry points refuse with the errors they always had" {
    // A host can switch over these exhaustively, so none may be added.
    const errorsOf = struct {
        fn of(comptime F: type) type {
            const Return = @typeInfo(F).@"fn".return_type.?;
            return @typeInfo(Return).error_union.error_set;
        }
    }.of;
    const batch = ApplyError || error{Corrupt};
    try std.testing.expect(errorsOf(@TypeOf(FoldState.applyBatch)) == batch);
    try std.testing.expect(
        errorsOf(@TypeOf(FoldState.replayData)) == batch || segment.RecordError,
    );
}

test "threads are for long journals of a single member on several CPUs" {
    const fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer cluster.control.deinit();
    defer cluster.data.deinit();
    const member = cluster.control.members.items[0];
    // CPUs, members, signatures of work, threads besides the caller.
    for ([_][4]usize{
        .{ 4, 1, 2048, 3 },
        .{ 2, 1, 2048, 1 },
        .{ 1, 1, 2048, 0 },
        .{ 4, 1, 1023, 0 },
        .{ 32, 1, 1 << 20, 7 },
        .{ 4, 2, 2048, 0 },
    }) |case| {
        var workers = Workers{ .allocator = test_alloc, .cpus = case[0] };
        defer workers.deinit();
        if (case[1] == 2) try cluster.control.members.append(test_alloc, member);
        defer if (case[1] == 2) {
            _ = cluster.control.members.pop();
        };
        try workers.prepare(&cluster.control, case[2]);
        try std.testing.expectEqual(case[3], workers.wanted);
    }
}

test "a prefix batch refuses an entry that is not the one its slot names" {
    const fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer cluster.control.deinit();
    defer cluster.data.deinit();
    var records: [20]segment.Record = undefined;
    var prev = slot.genesis_prev;
    for (&records, 1..) |*rec, i| {
        const en = try fix.entryFor(.data, fix.data_id, i, 0, "signed");
        const sl = try fix.slotFor(1, i, entry.entryHash(&en), prev, 1000 + i);
        rec.* = .{ .slot = sl, .entry = en, .next_offset = 0 };
        prev = slot.slotHash(&sl);
    }
    var workers = Workers{ .allocator = test_alloc, .cpus = 4, .share = 8, .grain = 4 };
    defer workers.deinit();
    const Change = enum { signed_again, header, signature, payload_only };
    for ([_]usize{ 0, 10, records.len - 1 }) |at| for (std.enums.values(Change)) |change| {
        const intact = records[at];
        defer records[at] = intact;
        const en = &records[at].entry.?;
        switch (change) {
            // Valid in every other respect: only the slot's hash gives it away.
            .signed_again => en.* = try fix.entryFor(.data, fix.data_id, at + 1, 0, "forged"),
            .header => en.author_ts_ms += 1,
            .signature => en.signature[0] ^= 1,
            // The entry hash covers the payload's hash, not the payload.
            .payload_only => en.payload = "forged",
        }
        const want = if (change == .payload_only) error.BadPayloadHash else error.Corrupt;
        for ([_]?*Workers{ null, &workers }) |shared| {
            var fold = try FoldState.init(test_alloc, false, fix.data_id);
            defer fold.deinit();
            fold.workers = shared;
            const got = fold.applyBatch(&cluster.control, &records, .prefix);
            try std.testing.expectError(want, got);
            try std.testing.expectEqual(at, if (fold.head) |head| head.seq else 0);
        }
    };
    try std.testing.expect(workers.started > 0);
    try cluster.data.applyBatch(&cluster.control, &records, .prefix);
}

test "a threaded replay gives everything back when an allocation fails" {
    const fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer cluster.control.deinit();
    defer cluster.data.deinit();
    const journal = try Encoded.init(&fix, 130);
    defer journal.deinit();
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(test_alloc, .{ .fail_index = i });
        defer std.testing.expectEqual(fa.allocated_bytes, fa.freed_bytes) catch unreachable;
        var fold = FoldState.init(fa.allocator(), false, fix.data_id) catch continue;
        defer fold.deinit();
        var workers = Workers{ .allocator = fa.allocator(), .cpus = 4, .share = 64 };
        defer workers.deinit();
        fold.workers = &workers;
        fold.replayData(&cluster.control, journal.bytes, .reopen) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try std.testing.expectEqual(130, fold.head.?.seq);
        break;
    }
}

test "checkpoints remove what a pass over every entry would" {
    const fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer cluster.control.deinit();
    defer cluster.data.deinit();
    const fold = &cluster.data;
    const enforce = schema.keyIndex("ttl.enforce").?;
    const cleanup = schema.keyIndex("stale.cleanup").?;
    try fold.settings.set(enforce, .{ .enum_value = schema.enumValue(enforce, "per_entry").? });
    const stale_enforce = schema.keyIndex("stale.enforce").?;
    try fold.settings.set(
        stale_enforce,
        .{ .enum_value = schema.enumValue(stale_enforce, "author").? },
    );

    var prng = std.Random.DefaultPrng.init(0xc4ec);
    const random = prng.random();
    var en = try fix.entryFor(.data, fix.data_id, 1, 0, "");
    var sl = try fix.slotFor(1, 1, @splat(0), slot.genesis_prev, 1000);
    var payload: [24]u8 = undefined;
    var removed: usize = 0;
    // The rules below the signature checks, so that a long history is cheap.
    for (1..4000) |i| {
        sl.seq = i;
        sl.slot_ts_ms += random.uintLessThan(u64, 20);
        en.author_seq = i;
        en.ttl_ms = 0;
        const some_entry = 1 + random.uintLessThan(u64, i);
        switch (random.uintLessThan(u32, 40)) {
            0 => {
                const key = if (random.boolean()) cleanup else expiry.k_ttl_action;
                const values: [2][]const u8 = if (key == cleanup)
                    .{ "keep", "delete" }
                else
                    .{ "mark_stale", "delete" };
                const value = schema.enumValue(key, values[random.uintLessThan(usize, 2)]).?;
                try fold.settings.set(key, .{ .enum_value = value });
            },
            1, 2 => {
                en.kind = .checkpoint;
                const through = slot.Position{
                    .epoch = 1,
                    .seq = if (random.boolean()) i else some_entry,
                };
                encodeCheckpointPayload(.{ .expire_through = through }, payload[0..16]);
                en.payload = payload[0..16];
                const candidates = try fold.expiryCandidates(test_alloc);
                defer test_alloc.free(candidates);
                for ([_]bool{ true, false }) |skip| {
                    const want = try expiry.removalSet(
                        test_alloc,
                        candidates,
                        through,
                        sl.slot_ts_ms,
                        &fold.settings,
                        skip,
                    );
                    defer test_alloc.free(want);
                    const got = try fold.removalIds(test_alloc, through, sl.slot_ts_ms, skip);
                    defer test_alloc.free(got);
                    var set = std.AutoHashMap(entry.Id, void).init(test_alloc);
                    defer set.deinit();
                    for (got) |id| try set.put(id, {});
                    try std.testing.expectEqual(want.len, set.count());
                    for (want) |se| try std.testing.expect(set.contains(se.id));
                }
                try fold.applyCheckpoint(&sl, &en, &cluster.control, fix.founder_id, .live);
                // `candidates` still holds the facts from before.
                for (candidates) |*se| {
                    const gone = expiry.removes(
                        se.position,
                        se.expires_at,
                        se.ttl_action,
                        se.stale_marked,
                        se.stale_position,
                        through,
                        sl.slot_ts_ms,
                        expiry.cleansStale(&fold.settings),
                    );
                    if (gone and !se.removed) removed += 1;
                    try std.testing.expectEqual(
                        se.removed or gone,
                        fold.entries.get(se.id).?.removed,
                    );
                }
            },
            3...6 => {
                en.kind = .stale;
                const target = entry.Id{ .author = fix.founder_id, .author_seq = some_entry };
                if (!fold.entries.contains(target)) continue;
                encodeStalePayload(.{ .target = target }, &payload);
                en.payload = &payload;
                try fold.applyStale(&sl, &en, .live);
            },
            else => |kind| {
                en.kind = .data;
                en.payload = "";
                en.ttl_ms = random.uintLessThan(u64, 3000);
                // Now and then an entry comes again at a later slot.
                if (kind == 7) en.author_seq = some_entry;
                try fold.registerEntry(&sl, &en);
            },
        }
    }
    try std.testing.expect(removed > 1000);
}

test "a checkpoint that runs out of memory leaks nothing" {
    const fix = Fix.init();
    var cluster = try clusterWithDataJournal(&fix);
    defer cluster.control.deinit();
    defer cluster.data.deinit();
    const cleanup = schema.keyIndex("stale.cleanup").?;
    var payload: [16]u8 = undefined;
    encodeCheckpointPayload(.{ .expire_through = .{ .epoch = 1, .seq = 20 } }, &payload);
    const checkpoint = try fix.entryFor(.checkpoint, fix.data_id, 41, 0, &payload);
    var en = try fix.entryFor(.data, fix.data_id, 1, 1, "");
    var sl = try fix.slotFor(1, 1, @splat(0), slot.genesis_prev, 1000);
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(test_alloc, .{});
        var fold = try FoldState.init(fa.allocator(), false, fix.data_id);
        defer fold.deinit();
        try fold.settings.set(expiry.k_ttl_enforce, .{
            .enum_value = schema.enumValue(expiry.k_ttl_enforce, "all").?,
        });
        try fold.settings.set(cleanup, .{ .enum_value = schema.enumValue(cleanup, "delete").? });
        for (1..41) |seq| {
            en.author_seq = seq;
            sl.seq = seq;
            try fold.registerEntry(&sl, &en);
        }
        sl.seq = 41;
        sl.slot_ts_ms = 2000;
        defer sl.slot_ts_ms = 1000;
        fa.fail_index = fa.alloc_index + i;
        const leader = fix.founder_id;
        fold.applyCheckpoint(&sl, &checkpoint, &cluster.control, leader, .live) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        for (1..41) |seq| try std.testing.expectEqual(
            seq <= 20,
            fold.entries.get(.{ .author = leader, .author_seq = seq }).?.removed,
        );
        break;
    }
    try std.testing.expect(i > 1);
}

test "removableBytes sums what a pass over every entry would" {
    const fix = Fix.init();
    var from_sums: usize = 0;
    var from_table: usize = 0;
    var nonzero: usize = 0;
    // An entry slotted again with another stamp switches the fold to the
    // table for good, so half the journals never see one.
    for (0..24) |round| {
        var cluster = try clusterWithDataJournal(&fix);
        defer cluster.control.deinit();
        defer cluster.data.deinit();
        const fold = &cluster.data;
        const cleanup = schema.keyIndex("stale.cleanup").?;
        const stale_enforce = schema.keyIndex("stale.enforce").?;
        try fold.settings.set(expiry.k_ttl_enforce, .{
            .enum_value = schema.enumValue(expiry.k_ttl_enforce, "per_entry").?,
        });
        try fold.settings.set(stale_enforce, .{
            .enum_value = schema.enumValue(stale_enforce, "author").?,
        });
        var prng = std.Random.DefaultPrng.init(round);
        const random = prng.random();
        var en = try fix.entryFor(.data, fix.data_id, 1, 0, "");
        var sl = try fix.slotFor(1, 1, @splat(0), slot.genesis_prev, 1000);
        var payload: [24]u8 = undefined;
        for (1..500) |i| {
            sl.seq = i;
            sl.slot_ts_ms += random.uintLessThan(u64, 20);
            en.author_seq = i;
            en.ttl_ms = 0;
            const some_entry = 1 + random.uintLessThan(u64, i);
            switch (random.uintLessThan(u32, 30)) {
                0 => {
                    const key = if (random.boolean()) cleanup else expiry.k_ttl_action;
                    try fold.settings.set(key, .{ .enum_value = random.uintLessThan(u16, 2) });
                },
                1 => {
                    en.kind = .checkpoint;
                    en.payload_len = 16;
                    encodeCheckpointPayload(.{ .expire_through = .{
                        .epoch = 1,
                        .seq = if (random.boolean()) i else some_entry,
                    } }, payload[0..16]);
                    en.payload = payload[0..16];
                    try fold.applyCheckpoint(&sl, &en, &cluster.control, fix.founder_id, .live);
                },
                2, 3 => {
                    const target = entry.Id{ .author = fix.founder_id, .author_seq = some_entry };
                    if (!fold.entries.contains(target)) continue;
                    en.kind = .stale;
                    en.payload_len = 24;
                    encodeStalePayload(.{ .target = target }, &payload);
                    en.payload = &payload;
                    try fold.applyStale(&sl, &en, .live);
                },
                else => |kind| {
                    en.kind = .data;
                    en.payload = "";
                    en.ttl_ms = random.uintLessThan(u64, 2000);
                    en.payload_len = @intCast(1 + i * 7 % 300);
                    if (kind == 4) {
                        // The same bytes come again: at once, with the stamp
                        // they have, or later, with a new one.
                        const id = entry.Id{ .author = fix.founder_id, .author_seq = some_entry };
                        const old = fold.entries.get(id) orelse continue;
                        if (round % 2 == 0) {
                            const at = old.expires_at_ms orelse continue;
                            if (old.ttl_action != expiry.action(&fold.settings)) continue;
                            if (at <= sl.slot_ts_ms) continue;
                            en.ttl_ms = at - sl.slot_ts_ms;
                        }
                        en.author_seq = some_entry;
                        en.payload_len = old.payload_len;
                    }
                    try fold.registerEntry(&sl, &en);
                },
            }
            for ([_]u64{ 0, random.uintLessThan(u64, 3000), 1 << 40 }, 0..) |shift, n| {
                const now = if (n == 1) sl.slot_ts_ms -| shift else sl.slot_ts_ms + shift;
                const candidates = try fold.expiryCandidates(test_alloc);
                defer test_alloc.free(candidates);
                const set = try expiry.removalSet(
                    test_alloc,
                    candidates,
                    fold.head.?,
                    now,
                    &fold.settings,
                    false,
                );
                defer test_alloc.free(set);
                var want: u64 = 0;
                for (set) |se| want += fold.entries.get(se.id).?.payload_len;
                try std.testing.expectEqual(want, try fold.removableBytes(now));
                const facts = &fold.removable.?;
                if (facts.restamped or now < facts.removed_latest_ms)
                    from_table += 1
                else
                    from_sums += 1;
                nonzero += @intFromBool(want != 0);
            }
        }
        if (round % 2 == 0) try std.testing.expect(!fold.removable.?.restamped);
    }
    try std.testing.expect(from_sums > 5000 and from_table > 5000 and nonzero > 5000);
}

test "the due iterator returns every due item of a heap, once" {
    var prng = std.Random.DefaultPrng.init(0xd0e);
    const random = prng.random();
    for (0..2000) |round| {
        var queue = Removable.Queue.empty;
        defer queue.deinit(test_alloc);
        const n = if (round < 40) round else random.uintLessThan(usize, 200);
        for (0..n) |i| try queue.push(test_alloc, .{
            .at = random.uintLessThan(u64, 50),
            .id = .{ .author = @splat(0), .author_seq = i },
        });
        for (0..random.uintAtMost(usize, n)) |_| _ = queue.pop();
        const now = random.uintLessThan(u64, 60);
        var want: usize = 0;
        for (queue.items) |item| want += @intFromBool(item.at <= now);
        var seen = std.StaticBitSet(200).empty;
        var it = Removable.DueIterator{ .now_ms = now };
        // Twice over the same iterator: null leaves it ready to start again.
        for (0..2) |_| {
            seen = .empty;
            while (it.next(queue.items)) |item| {
                try std.testing.expect(item.at <= now and !seen.isSet(item.id.author_seq));
                seen.set(item.id.author_seq);
            }
            try std.testing.expectEqual(want, seen.count());
        }
    }
}
