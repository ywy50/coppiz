//! The deterministic simulator (OQ 27, roadmap item 5): a seeded,
//! single-threaded harness that drives the pure fold/election/merge
//! functions over N in-memory nodes with injected partitions, crashes,
//! clock skew and message reorder.
//!
//! It exists to exercise the *functions*; `LoopWorld`, further down, drives the
//! real node loop over real stores in the same way. In a `World` nothing
//! touches a socket or a disk: it owns the nodes, the links between them, and the
//! messages; a node is a fold plus a liveness view; the scenario (the test)
//! tells the world when to partition, heal, crash and write.
//!
//! Scope: the control chain (membership, settings, epochs, merges). Data
//! journals share the same fold machinery (`applyControlReslotted`), and the
//! node-loop e2e exercises them; here the interesting entries are joins,
//! settings and epochs, which are exactly where merge semantics live.
//!
//! **The one non-obvious rule: on heal, every node re-folds from the last
//! common slot.** A member that folded the losing branch has branch entries
//! applied (a settings change, a join); the merged chain re-slots those
//! entries as no-ops (OQ 33), which converges the *survivor's* fold but
//! cannot undo what the loser already folded. Convergence therefore requires
//! the loser to discard its branch and fold the merged chain from the common
//! prefix — which is what `heal` does for every node. That is a fold
//! discipline, not a fold rule, and it is the part of PRD 0003 that the
//! simulator exists to pin down (see OQ 44).

const std = @import("std");
const crypto = std.crypto;
const entry = @import("../journal/entry.zig");
const slot = @import("../journal/slot.zig");
const chain = @import("../journal/chain.zig");
const schema = @import("../settings/schema.zig");
const validate = @import("../settings/validate.zig");
const settings_fold = @import("../settings/fold.zig");
const membership = @import("../cluster/membership.zig");
const election = @import("../cluster/election.zig");
const epoch = @import("../cluster/epoch.zig");
const cluster = @import("../cluster/node.zig");
const journal = @import("../journal/journal.zig");
const net = @import("../net/net.zig");

/// One message on the wire (and in a node's applied chain): a slot and its
/// entry. Owned by the world; nodes reference it. `reslotted` marks a
/// message produced by a merge (its slot is new, its entry is the losing
/// branch's unchanged bytes) so a fold replay knows which rule to apply.
pub const Message = struct {
    slot: slot.Slot,
    entry: entry.Entry,
    /// Owned by the world; `entry.payload` borrows it.
    payload: []u8,
    reslotted: bool,
};

pub const Node = struct {
    id: [16]u8,
    kp: crypto.sign.Ed25519.KeyPair,
    /// The advertised address (a borrowed literal in the scenarios).
    address: []const u8,
    alive: bool,
    /// This node's clock offset vs the world's: `now() = world.now + offset`.
    clock_offset_ms: i64,
    /// The control journal's fold.
    fold: chain.FoldState,
    /// The messages this node has folded, in chain order.
    chain: std.ArrayListUnmanaged(*const Message),
    /// Delivered but not yet chainable (reordered delivery, or a message
    /// whose predecessor has not arrived); processed on tick.
    inbox: std.ArrayListUnmanaged(*const Message),
};

pub const World = struct {
    allocator: std.mem.Allocator,
    prng: std.Random.DefaultPrng,
    now_ms: u64,
    control_id: [16]u8,
    nodes: std.ArrayListUnmanaged(Node),
    /// id -> index into `nodes`. Nodes are appended (init, addMember) and
    /// never removed — `crash` only marks them dead — so the map stays
    /// current for the world's lifetime. `nodeIndex` was a linear scan per
    /// lookup, and each `viewsFor` does one lookup per fold member per call.
    node_by_id: std.AutoHashMap([16]u8, usize),
    /// link[i * n + j]: whether node i may send to node j. A partition
    /// closes the links across its sets; self links are always open.
    links: std.ArrayListUnmanaged(bool),
    /// Deliver each broadcast in a shuffled order (only the receiving
    /// node's inbox order is shuffled; the fold is order-independent by
    /// design and holds non-chainable messages until their predecessor
    /// arrives).
    reorder: bool,
    /// The common head when the last partition started; `heal` re-folds
    /// every node from here.
    partition_head: ?slot.Position,
    /// The node indices per side of the last partition (exactly two sets);
    /// `heal` groups nodes by side, `reopenLinks` clears it.
    partition_sides: [2]std.ArrayListUnmanaged(usize),
    /// Every message ever built, owned here and freed at deinit.
    messages: std.ArrayListUnmanaged(*Message),

    pub fn init(
        allocator: std.mem.Allocator,
        seed: u64,
        control_id: [16]u8,
        genesis_changes: []const validate.Change,
    ) !World {
        var self = World{
            .allocator = allocator,
            .prng = std.Random.DefaultPrng.init(seed),
            .now_ms = 1000,
            .control_id = control_id,
            .nodes = .empty,
            .node_by_id = std.AutoHashMap([16]u8, usize).init(allocator),
            .links = .empty,
            .reorder = false,
            .partition_head = null,
            .partition_sides = .{ .empty, .empty },
            .messages = .empty,
        };
        errdefer self.deinit();

        // The founder: node 0, key derived from the seed so a scenario is
        // fully deterministic.
        const founder_kp = try self.derivedKey(0);
        const founder_id = chain.deriveMemberId(founder_kp.public_key.toBytes());
        try self.nodes.append(allocator, .{
            .id = founder_id,
            .kp = founder_kp,
            .address = "node-0",
            .alive = true,
            .clock_offset_ms = 0,
            .fold = try chain.FoldState.init(allocator, true, control_id),
            .chain = .empty,
            .inbox = .empty,
        });
        try self.node_by_id.put(founder_id, 0);
        try self.growLinks(1);

        // Genesis: the founder creates the cluster and folds its initial
        // settings. The payload is handed to makeMessage, which owns it.
        const genesis_changes_ref = genesis_changes;
        const g_len = chain.genesisPayloadLen(.{
            .founder_key = founder_kp.public_key.toBytes(),
            .changes = genesis_changes_ref,
        });
        const g_buf = try allocator.alloc(u8, g_len);
        try chain.encodeGenesisPayload(
            .{ .founder_key = founder_kp.public_key.toBytes(), .changes = genesis_changes_ref },
            g_buf,
        );
        const genesis = try self.makeMessage(0, .genesis, g_buf);
        try self.applyToNode(0, genesis);
        return self;
    }

    pub fn deinit(self: *World) void {
        for (self.messages.items) |msg| {
            self.allocator.free(msg.payload);
            self.allocator.destroy(msg);
        }
        self.messages.deinit(self.allocator);
        for (self.nodes.items) |*node| {
            node.fold.deinit();
            node.chain.deinit(self.allocator);
            node.inbox.deinit(self.allocator);
        }
        for (0..2) |i| self.partition_sides[i].deinit(self.allocator);
        self.node_by_id.deinit();
        self.nodes.deinit(self.allocator);
        self.links.deinit(self.allocator);
        self.* = undefined;
    }

    fn derivedKey(_: *World, index: usize) !crypto.sign.Ed25519.KeyPair {
        var seed: [32]u8 = undefined;
        crypto.hash.sha2.Sha256.hash(&std.mem.toBytes(index), &seed, .{});
        return crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    }

    /// Extends the link matrix to n×n (n = the new member count). The
    /// matrix width changes with the count, so a flat extension would shift
    /// every existing cell's (row, column) meaning; the old values are
    /// rewritten at the new stride instead. New links start open; links a
    /// partition closed stay closed (bug
    /// 2026-08-28-sim-growlinks-reopens-partition).
    fn growLinks(self: *World, n: usize) !void {
        const old_n = n - 1;
        if (old_n > 0) {
            const old = try self.allocator.dupe(bool, self.links.items);
            defer self.allocator.free(old);
            try self.links.resize(self.allocator, n * n);
            var i: usize = 0;
            while (i < old_n) : (i += 1) {
                var j: usize = 0;
                while (j < old_n) : (j += 1) {
                    self.links.items[i * n + j] = old[i * old_n + j];
                }
            }
        } else {
            try self.links.resize(self.allocator, 1);
        }
        // The newcomer's row and column start open. Some of those cells sit
        // in the old matrix's range (a closed link's flat slot now means a
        // link to the newcomer), so they are set explicitly, not left to
        // the resize.
        var k: usize = 0;
        while (k <= old_n) : (k += 1) {
            self.links.items[k * n + old_n] = true;
            self.links.items[old_n * n + k] = true;
        }
    }

    /// Whether node `from` may send to node `to` right now.
    fn linkOpen(self: *World, from: usize, to: usize) bool {
        return self.links.items[from * self.nodes.items.len + to];
    }

    fn nodeIndex(self: *World, id: [16]u8) ?usize {
        return self.node_by_id.get(id);
    }

    pub fn nodeId(self: *World, index: usize) [16]u8 {
        return self.nodes.items[index].id;
    }

    pub fn setSkew(self: *World, index: usize, offset_ms: i64) void {
        self.nodes.items[index].clock_offset_ms = offset_ms;
    }

    pub fn crash(self: *World, index: usize) void {
        self.nodes.items[index].alive = false;
    }

    pub fn setReorder(self: *World, on: bool) void {
        self.reorder = on;
    }

    fn nodeNow(self: *World, index: usize) u64 {
        const offset: i64 = self.nodes.items[index].clock_offset_ms;
        const now: i64 = @intCast(self.now_ms);
        return @intCast(@max(now + offset, 0));
    }

    /// Builds a message: a signed entry and its slot, stamped by the node's
    /// clock, not yet folded or sent. The caller keeps ownership of the
    /// payload by handing it over here. A re-slot is built by `reslot`,
    /// which preserves the entry's bytes.
    fn makeMessage(self: *World, index: usize, kind: entry.Kind, payload: []u8) !*const Message {
        const node = &self.nodes.items[index];
        const seq: u64 = if (kind == .epoch)
            1
        else
            (node.fold.head orelse slot.Position{ .epoch = 0, .seq = 0 }).seq + 1;
        const ep: u64 = if (kind == .genesis)
            1
        else if (kind == .epoch)
            node.fold.epoch.?.number + 1
        else
            node.fold.epoch.?.number;

        var en = entry.Entry{
            .kind = kind,
            .journal = self.control_id,
            .author = node.id,
            .author_seq = nextAuthorSeq(&node.fold, node.id),
            .author_ts_ms = 0,
            .ttl_ms = 0,
            .payload_hash = entry.payloadHash(payload),
            .payload_len = @intCast(payload.len),
            .payload_omitted = false,
            .signature = undefined,
            .payload = payload,
        };
        en.signature = (try entry.sign(node.kp, &en)).toBytes();

        var sl = slot.Slot{
            .epoch = ep,
            .seq = seq,
            .slot_ts_ms = self.nodeNow(index),
            .entry_hash = entry.entryHash(&en),
            .prev_slot_hash = node.fold.head_slot_hash,
            .leader = node.id,
            .signature = undefined,
        };
        sl.signature = (try slot.sign(node.kp, &sl)).toBytes();

        const msg = try self.allocator.create(Message);
        msg.* = .{ .slot = sl, .entry = en, .payload = payload, .reslotted = false };
        try self.messages.append(self.allocator, msg);
        return msg;
    }

    /// Folds a message into a node and records it in the node's chain.
    fn applyToNode(self: *World, index: usize, msg: *const Message) !void {
        const node = &self.nodes.items[index];
        if (msg.reslotted) {
            try node.fold.applyControlReslotted(&msg.slot, &msg.entry);
        } else {
            try node.fold.applyControl(&msg.slot, &msg.entry);
        }
        try node.chain.append(self.allocator, msg);
    }

    /// Folds a fresh message locally (the node is its author and leader) and
    /// enqueues it to every reachable peer, shuffled when reorder is on.
    /// No leadership check — callers that require one check first. Takes
    /// ownership of `payload`.
    fn slotAndBroadcast(self: *World, index: usize, kind: entry.Kind, payload: []u8) !void {
        const msg = try self.makeMessage(index, kind, payload);
        try self.applyToNode(index, msg);
        var sent: [64]usize = undefined;
        var sent_count: usize = 0;
        for (self.nodes.items, 0..) |_, j| {
            if (j == index) continue;
            if (!self.nodes.items[j].alive) continue;
            if (!self.linkOpen(index, j)) continue;
            std.debug.assert(sent_count < sent.len);
            sent[sent_count] = j;
            sent_count += 1;
        }
        if (self.reorder) {
            self.prng.random().shuffle(usize, sent[0..sent_count]);
        }
        for (sent[0..sent_count]) |j| {
            try self.nodes.items[j].inbox.append(self.allocator, msg);
            if (self.reorder) {
                self.prng.random().shuffle(
                    *const Message,
                    self.nodes.items[j].inbox.items,
                );
            }
        }
    }

    /// The leader of a node's own liveness view: what `leader(...)` returns
    /// for that node. `null` under configured/combined with stall when no
    /// authority is live.
    pub fn leaderOf(self: *World, index: usize) !?[16]u8 {
        const node = &self.nodes.items[index];
        const views = try self.viewsFor(index);
        defer self.allocator.free(views);
        return election.leader(electionInputs(node), views);
    }

    /// This node's view of member `target_id`: lost when the link is closed
    /// or the node crashed; syncing when it has less than the observer;
    /// member otherwise.
    fn stateOf(self: *World, observer: usize, target_id: [16]u8) election.State {
        if (std.mem.eql(u8, &target_id, &self.nodes.items[observer].id)) return .member;
        const target = self.nodeIndex(target_id) orelse return .lost;
        if (!self.nodes.items[target].alive) return .lost;
        if (!self.linkOpen(observer, target)) return .lost;
        const target_head = self.nodes.items[target].fold.head orelse slot.Position{
            .epoch = 0,
            .seq = 0,
        };
        const observer_head = self.nodes.items[observer].fold.head orelse slot.Position{
            .epoch = 0,
            .seq = 0,
        };
        return if (slot.Position.order(target_head, observer_head) != .lt) .member else .syncing;
    }

    /// One election.View per fold member, from the observer's liveness
    /// view; `last_ack` is each member's own folded head (for freshest).
    fn viewsFor(self: *World, observer: usize) ![]election.View {
        const node = &self.nodes.items[observer];
        const views = try self.allocator.alloc(election.View, node.fold.members.items.len);
        errdefer self.allocator.free(views);
        for (node.fold.members.items, 0..) |member, i| {
            const head = if (std.mem.eql(u8, &member.id, &node.id))
                node.fold.head orelse slot.Position{ .epoch = 0, .seq = 0 }
            else blk: {
                const idx = self.nodeIndex(member.id) orelse break :blk slot.Position{
                    .epoch = 0,
                    .seq = 0,
                };
                break :blk self.nodes.items[idx].fold.head orelse slot.Position{
                    .epoch = 0,
                    .seq = 0,
                };
            };
            views[i] = .{
                .id = member.id,
                .seniority = member.seniority,
                .address = member.address,
                .state = self.stateOf(observer, member.id),
                .last_ack = head,
            };
        }
        return views;
    }

    /// A public append: only the leader of the caller's liveness view may
    /// write. Returns `not_leader` otherwise (the stall case — no leader at
    /// all — also lands here).
    pub fn append(self: *World, index: usize, kind: entry.Kind, payload: []const u8) !void {
        const leader = try self.leaderOf(index);
        const id = self.nodes.items[index].id;
        if (leader == null or !std.mem.eql(u8, &leader.?, &id)) return error.NotLeader;
        try self.slotAndBroadcast(index, kind, try self.allocator.dupe(u8, payload));
    }

    /// Adds a member: `admitter` — which must be the leader of its own
    /// liveness view — writes the newcomer's `join` entry, and the newcomer
    /// backfills the admitter's chain. Returns the newcomer's index. Works
    /// during a partition: the leader of a side admits, so the newcomer
    /// joins that side.
    pub fn addMember(
        self: *World,
        kp: crypto.sign.Ed25519.KeyPair,
        address: []const u8,
        admitter: usize,
    ) !usize {
        const leader = (try self.leaderOf(admitter)) orelse return error.NoLeader;
        if (!std.mem.eql(u8, &leader, &self.nodes.items[admitter].id)) {
            return error.NotLeader;
        }

        const id = chain.deriveMemberId(kp.public_key.toBytes());
        try self.nodes.append(self.allocator, .{
            .id = id,
            .kp = kp,
            .address = address,
            .alive = true,
            .clock_offset_ms = 0,
            .fold = try chain.FoldState.init(self.allocator, true, self.control_id),
            .chain = .empty,
            .inbox = .empty,
        });
        const newcomer = self.nodes.items.len - 1;
        try self.node_by_id.put(id, newcomer);
        try self.growLinks(self.nodes.items.len);

        const payload = try self.allocator.alloc(
            u8,
            membership.joinPayloadLen(.{
                .member_id = id,
                .public_key = kp.public_key.toBytes(),
                .address = address,
            }),
        );
        membership.encodeJoinPayload(
            .{ .member_id = id, .public_key = kp.public_key.toBytes(), .address = address },
            payload,
        );
        try self.slotAndBroadcast(admitter, .join, payload);

        // The newcomer folds the admitter's whole chain (backfill) and
        // drops whatever the broadcast queued for it — the join is already
        // in it.
        try self.syncNodeFrom(newcomer, admitter);
        return newcomer;
    }

    /// Rebuilds `target`'s fold from `source`'s chain (backfill / re-fold).
    fn syncNodeFrom(self: *World, target: usize, source: usize) !void {
        const src_chain = self.nodes.items[source].chain;
        const dst = &self.nodes.items[target];
        dst.fold.deinit();
        dst.fold = try chain.FoldState.init(self.allocator, true, self.control_id);
        for (src_chain.items) |msg| try self.applyToNode(target, msg);
        dst.inbox.clearRetainingCapacity();
    }

    /// Partitions the world into the given sets: links across sets close,
    /// so each side can only hear itself. Records the common head — every
    /// live node must be synced (same fold head) for a merge to be defined.
    pub fn partition(self: *World, sets: []const []const usize) !void {
        if (self.partition_head != null) return error.AlreadyPartitioned;
        const n = self.nodes.items.len;
        var common: ?slot.Position = null;
        for (self.nodes.items) |*node| {
            if (!node.alive) continue;
            const head = node.fold.head orelse slot.Position{ .epoch = 0, .seq = 0 };
            if (common) |c| {
                if (slot.Position.order(c, head) != .eq) return error.NotSynced;
            } else {
                common = head;
            }
        }
        if (sets.len > 2) return error.TooManySides;
        self.partition_head = common;
        for (sets, 0..) |set, i| {
            for (set) |node_idx| try self.partition_sides[i].append(self.allocator, node_idx);
        }
        for (sets, 0..) |set_a, i| {
            for (sets[i + 1 ..]) |set_b| {
                for (set_a) |a| {
                    for (set_b) |b| {
                        self.links.items[a * n + b] = false;
                        self.links.items[b * n + a] = false;
                    }
                }
            }
        }
    }

    /// The side's leader: the member its live nodes' fold names, provided
    /// that member's own node is in the same side. A side whose fold still
    /// names a leader from the other side (the stall case — it never
    /// elected anyone) is leaderless and therefore wrote nothing, and so is
    /// a side with no live node left.
    fn sideLeader(self: *World, side: usize) ?usize {
        const nodes = self.partition_sides[side].items;
        const observer = self.firstLiveOn(side) orelse return null;
        const leader_id = self.nodes.items[observer].fold.epoch.?.leader;
        const leader_idx = self.nodeIndex(leader_id) orelse return null;
        for (nodes) |i| {
            if (i == leader_idx) return leader_idx;
        }
        return null;
    }

    /// The first live node listed on a side: the side's fold and chain are
    /// read through it. A crashed node's fold and chain are frozen at its
    /// crash point, so it can neither name the side's leader nor supply the
    /// side's branch, whatever position it holds in the partition set
    /// (bug 2026-08-28-sweep3-sim-heal-crashed-leader).
    fn firstLiveOn(self: *World, side: usize) ?usize {
        for (self.partition_sides[side].items) |i| {
            if (self.nodes.items[i].alive) return i;
        }
        return null;
    }

    /// Heals the last partition: reopens the links and, if the two sides
    /// diverged, merges per the pure rule — every node re-folds the merged
    /// chain from the last common slot.
    pub fn heal(self: *World) !void {
        const head = self.partition_head orelse return error.NotPartitioned;
        const n = self.nodes.items.len;

        // A broadcast the side's leader sent but no tick has delivered yet
        // sits in a member's inbox, unfolded. It is part of that side's
        // branch, and the re-fold below clears every inbox - so folding
        // what is chainable first is what keeps it: otherwise the branch is
        // read off a chain that does not have it and the message is
        // treated as if it had never been broadcast (bug
        // 2026-08-29-sim-heal-drops-inbox). This is exactly what a `tick`
        // would do, on the still-partitioned links: no cross-side message
        // can be queued, because the links closed before any of these were
        // sent. It is also what makes `tailOf`'s "any live node on the side
        // shares the same chain" true at the moment the branches are read.
        for (0..self.nodes.items.len) |i| {
            if (!self.nodes.items[i].alive) continue;
            try self.processInbox(i);
        }

        const common_len = blk: {
            var count: usize = 0;
            for (self.nodes.items[0].chain.items) |msg| {
                if (slot.Position.order(msg.slot.position(), head) == .gt) break;
                count += 1;
            }
            break :blk count;
        };

        // The sides come from the partition sets. A side whose fold names a
        // leader from the other side (the stall case) never elected anyone
        // and wrote nothing.
        const a_leader = self.sideLeader(0);
        const b_leader = self.sideLeader(1);
        if (a_leader == null and b_leader == null) {
            try self.reopenLinks();
            return;
        }

        var survivor_side: usize = 0;
        var loser_side: ?usize = null;
        if (a_leader == null) {
            survivor_side = 1;
        } else if (b_leader == null) {
            survivor_side = 0;
        } else {
            // Both sides elected: the side whose leader ranks higher under
            // the mode survives (epoch.survivor).
            const inputs = electionInputs(&self.nodes.items[0]);
            const winner = epoch.survivor(
                inputs,
                try self.branchOf(a_leader.?, head, self.tailOf(0)),
                try self.branchOf(b_leader.?, head, self.tailOf(1)),
            );
            if (winner == .a) {
                survivor_side = 0;
                loser_side = 1;
            } else {
                survivor_side = 1;
                loser_side = 0;
            }
        }
        const survivor_idx = self.sideLeader(survivor_side).?;

        var merged = std.ArrayListUnmanaged(*const Message).empty;
        defer merged.deinit(self.allocator);
        try merged.appendSlice(self.allocator, self.nodes.items[0].chain.items[0..common_len]);
        try merged.appendSlice(self.allocator, self.tailOf(survivor_side));

        if (loser_side) |ls| {
            const loser_tail = self.tailOf(ls);
            if (loser_tail.len > 0) {
                // The losing branch: a merge entry naming its head, then its
                // entries re-slotted in order. An empty losing branch heals
                // without a merge (G4: the stalled side rejoins without one).
                const loser_head = loser_tail[loser_tail.len - 1].slot.position();
                const merge_payload = try self.allocator.create([16]u8);
                epoch.encodeMergePayload(
                    .{ .branch_epoch = loser_head.epoch, .branch_seq = loser_head.seq },
                    merge_payload,
                );
                const merge_msg = try self.makeMessage(survivor_idx, .merge, merge_payload);
                try merged.append(self.allocator, merge_msg);

                // Re-slot the losing branch's entries, in that branch's
                // order, after the merge. The entry bytes are unchanged;
                // only the slot is new (the survivor's current epoch, seq
                // continuing, chained to the merge entry).
                var prev_hash = slot.slotHash(&merge_msg.slot);
                var seq = merge_msg.slot.seq + 1;
                for (loser_tail) |msg| {
                    const reslot_msg = try self.reslot(survivor_idx, msg, prev_hash, seq);
                    prev_hash = slot.slotHash(&reslot_msg.slot);
                    seq += 1;
                    try merged.append(self.allocator, reslot_msg);
                }
            }
        }

        // Every node re-folds the merged chain from the common prefix.
        for (0..n) |i| {
            if (!self.nodes.items[i].alive) continue;
            const dst = &self.nodes.items[i];
            dst.fold.deinit();
            dst.fold = try chain.FoldState.init(self.allocator, true, self.control_id);
            dst.chain.clearRetainingCapacity();
            dst.inbox.clearRetainingCapacity();
            for (merged.items) |msg| try self.applyToNode(i, msg);
        }
        try self.reopenLinks();
    }

    /// A side's chain tail after the common prefix, read from the first live
    /// node on the side (any live node on the side shares the same chain).
    /// A side with no live node contributes no branch.
    fn tailOf(self: *World, side: usize) []const *const Message {
        const node_idx = self.firstLiveOn(side) orelse return &.{};
        return self.nodes.items[node_idx].chain.items[self.commonPrefixLen()..];
    }

    fn commonPrefixLen(self: *World) usize {
        const head = self.partition_head.?;
        var count: usize = 0;
        for (self.nodes.items[0].chain.items) |msg| {
            if (slot.Position.order(msg.slot.position(), head) == .gt) break;
            count += 1;
        }
        return count;
    }

    /// A merge's re-slot: the losing entry's unchanged bytes in a new slot
    /// signed by the surviving leader, chained to `prev_hash` at `seq`.
    fn reslot(
        self: *World,
        survivor_idx: usize,
        msg: *const Message,
        prev_hash: [32]u8,
        seq: u64,
    ) !*const Message {
        const node = &self.nodes.items[survivor_idx];
        const payload = try self.allocator.dupe(u8, msg.payload);
        var en = msg.entry; // unchanged bytes, same entry id
        en.payload = payload;
        var sl = slot.Slot{
            .epoch = node.fold.epoch.?.number,
            .seq = seq,
            .slot_ts_ms = self.nodeNow(survivor_idx),
            .entry_hash = entry.entryHash(&en),
            .prev_slot_hash = prev_hash,
            .leader = node.id,
            .signature = undefined,
        };
        sl.signature = (try slot.sign(node.kp, &sl)).toBytes();
        const out = try self.allocator.create(Message);
        out.* = .{ .slot = sl, .entry = en, .payload = payload, .reslotted = true };
        try self.messages.append(self.allocator, out);
        return out;
    }

    fn branchOf(
        self: *World,
        leader_idx: usize,
        common_head: slot.Position,
        tail: []const *const Message,
    ) !epoch.Branch {
        const node = &self.nodes.items[leader_idx];
        const head = if (tail.len > 0)
            tail[tail.len - 1].slot.position()
        else
            node.fold.head orelse common_head;
        const member = node.fold.memberById(node.id) orelse return error.NotMember;
        return .{
            .leader = node.id,
            .leader_view = .{
                .id = node.id,
                .seniority = member.seniority,
                .address = member.address,
                .state = .member,
                .last_ack = head,
            },
        };
    }

    fn reopenLinks(self: *World) !void {
        self.partition_head = null;
        for (0..2) |i| self.partition_sides[i].clearRetainingCapacity();
        const n = self.nodes.items.len;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            var j: usize = 0;
            while (j < n) : (j += 1) self.links.items[i * n + j] = true;
        }
    }

    /// Advances the world clock and processes every alive node: apply what
    /// is chainable from the inbox, then run the loop's election half — a
    /// node that has become the leader (per its own liveness view) and is
    /// not already the current leader opens an epoch.
    pub fn tick(self: *World) !void {
        self.now_ms += 100;
        for (0..self.nodes.items.len) |i| {
            if (!self.nodes.items[i].alive) continue;
            try self.processInbox(i);
        }
        for (0..self.nodes.items.len) |i| {
            if (!self.nodes.items[i].alive) continue;
            try self.maybeOpenEpoch(i);
        }
    }

    fn processInbox(self: *World, index: usize) !void {
        const node = &self.nodes.items[index];
        var applied = true;
        while (applied) {
            applied = false;
            for (node.inbox.items, 0..) |msg, idx| {
                if (!std.mem.eql(u8, &msg.slot.prev_slot_hash, &node.fold.head_slot_hash)) {
                    continue; // not chainable yet: hold
                }
                if (msg.entry.kind == .epoch) {
                    // The liveness half of epoch validation: the claimed
                    // leader must be what *this* member's election returns.
                    // A member that disagrees drops the entry and keeps its
                    // previous view — that is a partition (PRD 0003).
                    const claimed = epoch.decodeEpochPayload(msg.entry.payload) catch
                        return error.BadEpoch;
                    const winner = try self.leaderOf(index);
                    if (winner == null or !std.mem.eql(u8, &winner.?, &claimed.leader)) {
                        _ = node.inbox.orderedRemove(idx);
                        applied = true;
                        break;
                    }
                }
                try self.applyToNode(index, msg);
                _ = node.inbox.orderedRemove(idx);
                applied = true;
                break;
            }
        }
    }

    /// The node loop's election half: a member that has become the leader
    /// per its own view and is not the folded leader opens an epoch.
    fn maybeOpenEpoch(self: *World, index: usize) !void {
        const node = &self.nodes.items[index];
        const winner = try self.leaderOf(index) orelse return;
        if (!std.mem.eql(u8, &winner, &node.id)) return;
        if (std.mem.eql(u8, &node.fold.epoch.?.leader, &node.id)) return;
        const payload = try self.allocator.create([epoch.epoch_payload_len]u8);
        epoch.encodeEpochPayload(
            .{ .number = node.fold.epoch.?.number + 1, .reason = .leader_lost, .leader = node.id },
            payload,
        );
        try self.slotAndBroadcast(index, .epoch, payload[0..]);
    }

    /// Every live node's fold hashes equal and heads agree.
    pub fn assertConverged(self: *World) !void {
        var reference: ?[32]u8 = null;
        var reference_head: ?slot.Position = null;
        for (self.nodes.items) |*node| {
            if (!node.alive) continue;
            const h = try node.fold.hash(self.allocator);
            if (reference) |r| {
                try std.testing.expectEqualSlices(u8, &r, &h);
            } else {
                reference = h;
            }
            if (reference_head) |rh| {
                try std.testing.expectEqual(rh, node.fold.head);
            } else {
                reference_head = node.fold.head;
            }
        }
    }

    /// Whether an entry id resolves in a node's fold.
    pub fn entryResolves(self: *World, index: usize, id: entry.Id) bool {
        return self.nodes.items[index].fold.entries.contains(id);
    }
};

fn nextAuthorSeq(fold: *const chain.FoldState, author: [16]u8) u64 {
    const current = fold.authors.get(author) orelse return 1;
    return current.last_seq + 1;
}

fn electionInputs(node: *const Node) election.Inputs {
    const settings = &node.fold.settings;
    return .{
        .mode = settings.getEnum(schema.keyIndex("leadership.mode").?),
        .authorities = settings.getList(schema.keyIndex("leadership.authorities").?),
        .tiebreak = settings.getEnum(schema.keyIndex("leadership.tiebreak").?),
        .fallback = settings.getEnum(schema.keyIndex("leadership.fallback").?),
    };
}

/// Encodes a one-change cluster settings payload into `buf` and returns the
/// used slice (borrowed by the caller).
fn settingsEntryPayload(buf: []u8, key: u16, value: schema.Value) []const u8 {
    const pl = settings_fold.SettingsPayload{
        .scope = .cluster,
        .journal_id = @as([16]u8, @splat(0)),
        .changes = &.{.{ .key = key, .value = value }},
    };
    const len = settings_fold.payloadLen(pl);
    std.debug.assert(buf.len >= len);
    settings_fold.encodePayload(pl, buf) catch unreachable;
    return buf[0..len];
}

// ---------------------------------------------------------------------------
// Scenarios
// ---------------------------------------------------------------------------

const test_alloc = std.testing.allocator;

const test_control_id = "0123456789abcdef".*;
const max_journals = schema.keyIndex("cluster.max_journals").?;

fn memberKey(seed: u64) crypto.sign.Ed25519.KeyPair {
    var key_seed: [32]u8 = undefined;
    crypto.hash.sha2.Sha256.hash(&std.mem.toBytes(seed), &key_seed, .{});
    return crypto.sign.Ed25519.KeyPair.generateDeterministic(key_seed) catch unreachable;
}

/// The `changes` blob a `settings` wire message carries: one cluster-scoped
/// key set to `value`. `settingsEntryPayload` above wraps the same changes
/// in a chain payload; the wire message carries the changes alone.
fn settingsEntryChanges(buf: []u8, key: u16, value: schema.Value) []const u8 {
    const changes = [_]validate.Change{.{ .key = key, .value = value }};
    const len = settings_fold.changesLen(&changes);
    settings_fold.encodeChanges(&changes, buf[0..len]) catch unreachable;
    return buf[0..len];
}

/// The node key the world derives for a node index (member ids must be
/// predictable in the tests, so the derivation is exposed).
pub fn nodeKey(index: usize) crypto.sign.Ed25519.KeyPair {
    return memberKey(index);
}

/// Lowercase hex of a member id, for `authorities` entries.
fn idHex(id: [16]u8) [32]u8 {
    var buf: [32]u8 = undefined;
    const hex = "0123456789abcdef";
    for (id, 0..) |byte, i| {
        buf[i * 2] = hex[byte >> 4];
        buf[i * 2 + 1] = hex[byte & 0xf];
    }
    return buf;
}

test "partition under seniority heals into one chain with every entry (G7 core)" {
    var world = try World.init(test_alloc, 0x5EED, test_control_id, &.{});
    defer world.deinit();
    const a: usize = 0;
    const b = try world.addMember(memberKey(1), "node-b", a);

    // A writes before the partition; B writes during it. The survivor is A
    // (senior), so after the merge A's value wins and B's settings entry
    // re-slots as a no-op (OQ 33) — on both folds.
    var buf: [128]u8 = undefined;
    try world.append(a, .settings, settingsEntryPayload(&buf, max_journals, .{ .u32 = 21 }));
    try world.tick(); // B receives the broadcast
    try world.assertConverged();

    try world.partition(&.{ &[_]usize{a}, &[_]usize{b} });
    try world.tick(); // B notices A is gone, opens epoch 2
    try world.tick();
    try std.testing.expectEqualSlices(u8, &world.nodeId(b), &(try world.leaderOf(b)).?);
    try std.testing.expectEqualSlices(u8, &world.nodeId(a), &(try world.leaderOf(a)).?);

    try world.append(b, .settings, settingsEntryPayload(&buf, max_journals, .{ .u32 = 42 }));
    try world.heal();
    for (0..4) |_| try world.tick();

    try world.assertConverged();
    const b_id = world.nodeId(b);
    try std.testing.expect(world.entryResolves(a, .{ .author = b_id, .author_seq = 2 }));
    try std.testing.expect(world.entryResolves(b, .{ .author = b_id, .author_seq = 2 }));
    // The survivor's value wins everywhere; the loser's settings re-slotted
    // as a no-op.
    for (world.nodes.items) |*node| {
        try std.testing.expectEqual(
            @as(u32, 21),
            node.fold.settings.getU32(max_journals),
        );
    }
    // A merge happened and was folded identically on both sides.
    try std.testing.expect(world.nodes.items[a].fold.last_merge != null);
}

test "partitioned joins merge with deterministic seniority (RFC 0002)" {
    var world = try World.init(test_alloc, 0xBEEF, test_control_id, &.{});
    defer world.deinit();
    const a: usize = 0;
    const b = try world.addMember(memberKey(1), "node-b", a);
    try world.assertConverged();

    try world.partition(&.{ &[_]usize{a}, &[_]usize{b} });
    try world.tick();
    try world.tick();

    // Both sides admit during the partition: A admits D, B admits C.
    const c = try world.addMember(memberKey(2), "node-c", b);
    const d = try world.addMember(memberKey(3), "node-d", a);
    const c_id = world.nodeId(c);
    const d_id = world.nodeId(d);

    try world.heal();
    for (0..4) |_| try world.tick();
    try world.assertConverged();

    // Both members are present on both folds; the survivor-side admission
    // (D, via A) is senior to the losing-side one (C, via B), because the
    // merge re-slots the losing branch's joins after the survivor's.
    for (world.nodes.items) |*node| {
        const c_member = node.fold.memberById(c_id).?;
        const d_member = node.fold.memberById(d_id).?;
        try std.testing.expect(
            slot.Position.order(d_member.seniority, c_member.seniority) == .lt,
        );
    }
}

test "growLinks keeps a partition's closed links closed when a member joins" {
    // Bug 2026-08-28-sim-growlinks-reopens-partition: growLinks filled the
    // whole matrix with `true`, silently healing every link `partition`
    // closed — the sides could hear each other again mid-partition.
    var world = try World.init(test_alloc, 0xABCD, test_control_id, &.{});
    defer world.deinit();
    const a: usize = 0;
    const b = try world.addMember(memberKey(1), "node-b", a);
    try world.assertConverged();
    try world.partition(&.{ &[_]usize{a}, &[_]usize{b} });
    try world.tick();
    try world.tick();

    const c = try world.addMember(memberKey(2), "node-c", b);

    // The partition's cross links survive the join.
    try std.testing.expect(!world.linkOpen(a, b));
    try std.testing.expect(!world.linkOpen(b, a));
    // The newcomer can reach its admitting side, and it was admitted.
    try std.testing.expect(world.linkOpen(b, c));
    try std.testing.expect(world.linkOpen(c, b));
}

test "leader crash: the survivors elect and continue without a merge" {
    var world = try World.init(test_alloc, 0x0BAD, test_control_id, &.{});
    defer world.deinit();
    const a: usize = 0;
    const b = try world.addMember(memberKey(1), "node-b", a);

    var buf: [128]u8 = undefined;
    try world.append(a, .settings, settingsEntryPayload(&buf, max_journals, .{ .u32 = 5 }));
    try world.tick(); // B receives the broadcast
    try world.assertConverged();

    world.crash(a);
    try world.tick(); // B notices, opens epoch 2
    try world.tick();
    try std.testing.expectEqualSlices(u8, &world.nodeId(b), &(try world.leaderOf(b)).?);
    try world.append(b, .settings, settingsEntryPayload(&buf, max_journals, .{ .u32 = 6 }));

    // B's fold holds A's pre-crash entry and its own; no merge ever
    // happened (nothing healed).
    try std.testing.expect(world.entryResolves(b, .{ .author = world.nodeId(a), .author_seq = 2 }));
    try std.testing.expectEqual(@as(u64, 2), world.nodes.items[b].fold.epoch.?.number);
    try std.testing.expect(world.nodes.items[b].fold.last_merge == null);
}

test "reordered delivery still converges" {
    var world = try World.init(test_alloc, 0x5EED, test_control_id, &.{});
    defer world.deinit();
    const a: usize = 0;
    _ = try world.addMember(memberKey(1), "node-b", a);
    const c = try world.addMember(memberKey(2), "node-c", a);
    world.setReorder(true);

    var buf: [128]u8 = undefined;
    var i: u32 = 1;
    while (i <= 5) : (i += 1) {
        try world.append(a, .settings, settingsEntryPayload(&buf, max_journals, .{ .u32 = i }));
    }
    for (0..10) |_| try world.tick();
    try world.assertConverged();
    try std.testing.expectEqual(
        @as(u32, 5),
        world.nodes.items[c].fold.settings.getU32(max_journals),
    );
}

test "configured + stall: the non-authority side refuses writes (G4 core)" {
    const mode = schema.keyIndex("leadership.mode").?;
    const authorities = schema.keyIndex("leadership.authorities").?;
    const fallback = schema.keyIndex("leadership.fallback").?;
    const genesis = [_]validate.Change{
        .{ .key = mode, .value = .{ .enum_value = schema.enumValue(mode, "configured").? } },
        .{ .key = authorities, .value = .{
            .string_list = &[_][]const u8{
                &idHex(chain.deriveMemberId(nodeKey(0).public_key.toBytes())),
            },
        } },
        .{ .key = fallback, .value = .{ .enum_value = schema.enumValue(fallback, "stall").? } },
    };
    var world = try World.init(test_alloc, 0xF00D, test_control_id, &genesis);
    defer world.deinit();
    const a: usize = 0;
    const b = try world.addMember(memberKey(1), "node-b", a);

    try world.partition(&.{ &[_]usize{a}, &[_]usize{b} });
    try world.tick();
    try world.tick();

    // B is not an authority; with stall it has no leader and refuses writes.
    try std.testing.expect((try world.leaderOf(b)) == null);
    var buf: [128]u8 = undefined;
    try std.testing.expectError(
        error.NotLeader,
        world.append(b, .settings, settingsEntryPayload(&buf, max_journals, .{ .u32 = 42 })),
    );

    // A (the authority) still writes.
    try world.append(a, .settings, settingsEntryPayload(&buf, max_journals, .{ .u32 = 21 }));

    // Healing needs no merge — B never wrote — and everyone converges on
    // A's value.
    try world.heal();
    for (0..4) |_| try world.tick();
    try world.assertConverged();
    for (world.nodes.items) |*node| {
        try std.testing.expectEqual(@as(u32, 21), node.fold.settings.getU32(max_journals));
        try std.testing.expect(node.fold.last_merge == null);
    }
}

test "clock skew does not disturb the merge (re-fold discipline)" {
    var world = try World.init(test_alloc, 0x5EED, test_control_id, &.{});
    defer world.deinit();
    const a: usize = 0;
    const b = try world.addMember(memberKey(1), "node-b", a);
    // B's clock runs 5 seconds ahead of the world's.
    world.setSkew(b, 5000);

    try world.partition(&.{ &[_]usize{a}, &[_]usize{b} });
    try world.tick();
    try world.tick();
    var buf: [128]u8 = undefined;
    try world.append(b, .settings, settingsEntryPayload(&buf, max_journals, .{ .u32 = 42 }));
    try world.heal();
    for (0..4) |_| try world.tick();

    // The loser's branch is discarded and re-folded from the merged chain,
    // whose stamps are the survivor's clock — the skew never meets a
    // cross-clock comparison (that is why merge.settle_ms exists only at the
    // checkpoint level).
    try world.assertConverged();
}

test "three-member partition: the losing side's follower converges too (PRD 0003)" {
    // PRD 0003's *Status* carries this as a known issue, found 2026-08-27
    // while exercising the loop from `examples/embed-cluster`:
    //
    // > a **three-member partition that elects a second leader does not
    // > reliably converge on heal** - the survivor's branch fetch or the
    // > losers' re-sync can stall without retry (the two-member merge, e2e
    // > (b), converges; three members - two losers - surfaced a stall). The
    // > e2e matrix's (b) is two-member; the three-member merge needs the
    // > simulator over the loop (OQ 27's second half) and a deterministic
    // > scenario before it can be pinned.
    //
    // This is that deterministic scenario, over the pure rules. Every
    // existing partition scenario splits one node against one node, so the
    // shape the issue is about - a losing *side* with a follower on it,
    // which must end up holding the survivor's chain without ever having
    // spoken to the survivor's leader - had no coverage at all.
    var world = try World.init(test_alloc, 0x3EED, test_control_id, &.{});
    defer world.deinit();
    const a: usize = 0;
    const b = try world.addMember(memberKey(1), "node-b", a);
    const c = try world.addMember(memberKey(2), "node-c", a);

    // A leads under seniority and everyone is at the same head.
    var buf: [128]u8 = undefined;
    try world.append(a, .settings, settingsEntryPayload(&buf, max_journals, .{ .u32 = 11 }));
    for (0..3) |_| try world.tick();
    try world.assertConverged();
    try std.testing.expectEqualSlices(u8, &world.nodeId(a), &(try world.leaderOf(a)).?);

    // The senior member is cut off from the other two. B and C keep each
    // other, so their side elects: B is the senior of the pair.
    try world.partition(&.{ &[_]usize{a}, &[_]usize{ b, c } });
    for (0..3) |_| try world.tick();
    try std.testing.expectEqualSlices(u8, &world.nodeId(a), &(try world.leaderOf(a)).?);
    try std.testing.expectEqualSlices(u8, &world.nodeId(b), &(try world.leaderOf(b)).?);
    // C follows B, not A: the losing side has a real follower on it.
    try std.testing.expectEqualSlices(u8, &world.nodeId(b), &(try world.leaderOf(c)).?);

    // Both sides write. C's copy of B's branch is what the heal has to
    // undo and re-fold.
    try world.append(a, .settings, settingsEntryPayload(&buf, max_journals, .{ .u32 = 22 }));
    try world.append(b, .settings, settingsEntryPayload(&buf, max_journals, .{ .u32 = 33 }));
    for (0..3) |_| try world.tick();
    try std.testing.expectEqual(
        @as(u32, 33),
        world.nodes.items[c].fold.settings.getU32(max_journals),
    );

    try world.heal();
    for (0..6) |_| try world.tick();

    // One chain on all three, folds hash-equal (assertConverged), and the
    // survivor A's value wins: B's settings entry re-slotted as a no-op on
    // every node, including the follower that had already folded it live.
    try world.assertConverged();
    for (world.nodes.items) |*node| {
        try std.testing.expectEqual(@as(u32, 22), node.fold.settings.getU32(max_journals));
    }

    // Every entry written on either side resolves everywhere - the losing
    // side's entries kept their ids and only moved slot (PRD 0003 G7).
    const a_second = entry.Id{ .author = world.nodeId(a), .author_seq = 3 };
    const b_branch = entry.Id{ .author = world.nodeId(b), .author_seq = 2 };
    for (0..3) |i| {
        try std.testing.expect(world.entryResolves(i, a_second));
        try std.testing.expect(world.entryResolves(i, b_branch));
    }
    // A merge really happened, and C - which never spoke to A during the
    // partition - folded it.
    try std.testing.expect(world.nodes.items[c].fold.last_merge != null);
}

test "heal reads a side's branch from a live node, not a crashed leader" {
    // Bug 2026-08-28-sweep3-sim-heal-crashed-leader: `sideLeader` and
    // `tailOf` read `partition_sides[side].items[0]` with no `alive` check.
    // When that node is a leader that crashed mid-partition, its frozen
    // chain both named the side's survivor and built the merged branch, so
    // the side's post-crash epoch and writes were dropped from the merged
    // chain while the heal still succeeded and `assertConverged` still held.
    var world = try World.init(test_alloc, 0x7EED, test_control_id, &.{});
    defer world.deinit();
    const a: usize = 0;
    const b = try world.addMember(memberKey(1), "node-b", a);
    const c = try world.addMember(memberKey(2), "node-c", a);

    var buf: [128]u8 = undefined;
    try world.append(a, .settings, settingsEntryPayload(&buf, max_journals, .{ .u32 = 11 }));
    for (0..3) |_| try world.tick();
    try world.assertConverged();

    // A is listed first on its side, and leads it.
    try world.partition(&.{ &[_]usize{ a, b }, &[_]usize{c} });
    for (0..3) |_| try world.tick();
    try std.testing.expectEqualSlices(u8, &world.nodeId(a), &(try world.leaderOf(a)).?);
    try std.testing.expectEqualSlices(u8, &world.nodeId(c), &(try world.leaderOf(c)).?);

    // The side's leader crashes mid-partition; B re-elects itself and
    // writes, so the side's live chain is strictly longer than A's frozen
    // one.
    world.crash(a);
    for (0..3) |_| try world.tick();
    try std.testing.expectEqualSlices(u8, &world.nodeId(b), &(try world.leaderOf(b)).?);
    try world.append(b, .settings, settingsEntryPayload(&buf, max_journals, .{ .u32 = 22 }));
    for (0..3) |_| try world.tick();

    const b_chain = world.nodes.items[b].chain.items;
    const b_write = b_chain[b_chain.len - 1];
    const b_write_id = entry.Id{
        .author = b_write.entry.author,
        .author_seq = b_write.entry.author_seq,
    };
    try std.testing.expect(world.entryResolves(b, b_write_id));

    try world.heal();
    for (0..8) |_| try world.tick();
    try world.assertConverged();

    // The surviving side's post-crash write is in the merged chain, on both
    // live nodes. Under the bug the merged chain was built from A's frozen
    // chain and this entry existed nowhere.
    try std.testing.expect(world.entryResolves(b, b_write_id));
    try std.testing.expect(world.entryResolves(c, b_write_id));
}

test "heal folds pending inbox broadcasts into the branch it merges" {
    // Bug 2026-08-29-sim-heal-drops-inbox: `heal` built each side's branch
    // from a side node's *folded* chain and then cleared every node's inbox.
    // A broadcast the side's leader had sent but no tick had delivered sat
    // in a member's inbox at heal time, so it never entered the merged
    // chain - and `assertConverged` could not see it, because every node
    // re-folds that same merged chain.
    var world = try World.init(test_alloc, 0x1EED, test_control_id, &.{});
    defer world.deinit();
    const a: usize = 0;
    const b = try world.addMember(memberKey(1), "node-b", a);
    const c = try world.addMember(memberKey(2), "node-c", a);

    var buf: [128]u8 = undefined;
    try world.append(a, .settings, settingsEntryPayload(&buf, max_journals, .{ .u32 = 11 }));
    for (0..3) |_| try world.tick();
    try world.assertConverged();

    // The side is listed follower-first, so the node `heal` reads it
    // through is not the node that authors its writes.
    try world.partition(&.{ &[_]usize{a}, &[_]usize{ c, b } });
    for (0..3) |_| try world.tick();
    try std.testing.expectEqualSlices(u8, &world.nodeId(b), &(try world.leaderOf(b)).?);
    try std.testing.expectEqualSlices(u8, &world.nodeId(b), &(try world.leaderOf(c)).?);

    // Both sides write, and the losing side's write is healed with no
    // intervening tick: it is still in C's inbox, unfolded.
    try world.append(a, .settings, settingsEntryPayload(&buf, max_journals, .{ .u32 = 22 }));
    try world.append(b, .settings, settingsEntryPayload(&buf, max_journals, .{ .u32 = 33 }));

    const b_chain = world.nodes.items[b].chain.items;
    const b_write = b_chain[b_chain.len - 1];
    const b_write_id = entry.Id{
        .author = b_write.entry.author,
        .author_seq = b_write.entry.author_seq,
    };
    try std.testing.expect(world.nodes.items[c].inbox.items.len > 0);
    try std.testing.expect(!world.entryResolves(c, b_write_id));

    try world.heal();
    for (0..8) |_| try world.tick();
    try world.assertConverged();

    // The in-flight write is in the merged chain on every node. Under the
    // bug it was dropped: the branch came from C's folded chain, which did
    // not have it, and the inbox that did was cleared.
    for (0..3) |i| try std.testing.expect(world.entryResolves(i, b_write_id));
}

// ---------------------------------------------------------------------------
// The loop world (OQ 27's second half)
// ---------------------------------------------------------------------------

/// A deterministic driver for the **node loop**, not just the pure rules.
///
/// `World` above drives `membership`/`election`/`epoch` directly: it is the
/// reference implementation of the merge discipline, and it converges a
/// three-member partition without complaint. PRD 0003's *Status* records a
/// known issue that it therefore cannot see:
///
/// > a **three-member partition that elects a second leader does not
/// > reliably converge on heal** ... The e2e matrix's (b) is two-member; the
/// > three-member merge needs the simulator over the loop (OQ 27's second
/// > half) and a deterministic scenario before it can be pinned.
///
/// `LoopWorld` is that second half. It runs real `cluster.ClusterNode`s over
/// real stores, and drives them *without* `start()`: no loop task, no timer
/// task, no reader task, no sockets. The world owns three things the node
/// would otherwise get from the outside, and owns them synchronously:
///
/// - **the wire.** Each ordered pair of nodes has a queue. A node's
///   connection appends the frames it sends; `pump` hands each queued frame
///   to the peer's `onFrame` and repeats until the queues are empty, so a
///   request and its reply resolve inside one call in a fixed order.
/// - **connectivity.** `cut` and `restore` decide which queues deliver.
///   Because the world owns this, the node's own redial is suppressed:
///   `dial_at_ms` is cleared before each tick, so `onTick` never reaches
///   `spawnDial` and no task is ever spawned.
/// - **liveness.** The world owns elapsed time too: every node reads its
///   cadences (heartbeat interval, suspect and evict windows, redial and
///   seed backoff, the sync watchdog) off one counter the world advances,
///   through `cluster.ElapsedClock`. `tick_advance_ms` says how far a tick
///   moves it; the default 0 freezes it, so a scenario that means to
///   exercise a cadence has to say so. That is the trap the 2026-08-31
///   investigation found: ticks span microseconds of real time, so a
///   default 1 s heartbeat was never once due and a window meaning to
///   measure the heartbeat path measured nothing. `cut` also backdates the
///   peer's `last_heard_ms`, which is what a missed heartbeat does, so a
///   scenario that only needs a member gone reaches the suspect branch on
///   the next tick without advancing anything.
///
/// What it does *not* model: the reader task's concurrency (frames are
/// delivered on the driving thread, in order), real timing, and the dial
/// path. Those are the e2e matrix's job. What it does model is the loop's
/// own state machine, which is where the known issue lives.
pub const LoopWorld = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    nodes: std.ArrayListUnmanaged(LoopNode) = .empty,
    /// `links[i * n + j]`: whether frames queued from i to j are delivered.
    links: std.ArrayListUnmanaged(bool) = .empty,
    /// One outbound queue per ordered pair, indexed like `links`.
    wires: std.ArrayListUnmanaged(Wire) = .empty,
    /// Connections, indexed like `links`: the id node i uses for its link
    /// to node j, or null when the pair is not connected.
    conn_ids: std.ArrayListUnmanaged(?u64) = .empty,
    size: usize,
    /// The world's monotonic reading, in milliseconds, that every node's
    /// `ElapsedClock` returns. It starts well past any default window so
    /// `cut`'s backdating still saturates the way it does on a real clock
    /// that has been up for a while.
    elapsed_ms: u64 = elapsed_base_ms,
    /// How far one `tick` moves `elapsed_ms`. 0 - the default - freezes it,
    /// which is every pre-existing scenario's behaviour: no cadence comes
    /// due on its own.
    tick_advance_ms: u64 = 0,
    /// How many ticks a running loop would have slept through.
    skipped_ticks: usize = 0,

    /// A real node has been up for a while by the time anything cuts a
    /// link, and the loop's windows are subtractions against `now`. Starting
    /// at zero would make every `now -| window` saturate to zero and no
    /// window would ever be judged elapsed.
    const elapsed_base_ms: u64 = 1_000_000;

    fn readElapsed(ctx: *anyopaque, _: std.Io) u64 {
        const self: *LoopWorld = @ptrCast(@alignCast(ctx));
        return self.elapsed_ms;
    }

    /// Moves the world's clock forward. Cadences come due on the next
    /// `tick`, which is what reads them.
    pub fn advance(self: *LoopWorld, ms: u64) void {
        self.elapsed_ms += ms;
        if (wall_ms) |*now| now.* += @intCast(ms);
    }

    /// What the nodes take for the time of day once a scenario sets it. It
    /// moves with the world's clock then.
    threadlocal var wall_ms: ?i64 = null;

    fn wallClock(io: std.Io) i64 {
        return wall_ms orelse journal.wallClock(io);
    }

    /// How far each node's time of day is off.
    threadlocal var skew_ms: [5]i64 = @splat(0);

    fn clockOf(i: usize) *const fn (std.Io) i64 {
        const Skewed = struct {
            fn clock(comptime n: usize) *const fn (std.Io) i64 {
                return &struct {
                    fn now(io: std.Io) i64 {
                        return wallClock(io) + skew_ms[n];
                    }
                }.now;
            }
        };
        return switch (i) {
            inline 0...4 => |n| Skewed.clock(n),
            else => &wallClock,
        };
    }

    const Wire = struct {
        frames: std.ArrayListUnmanaged([]u8) = .empty,
    };

    /// One node: its data directory, store and loop, plus the per-peer
    /// connection contexts (stable addresses, so `Conn.ctx` stays valid).
    const LoopNode = struct {
        tmp: std.testing.TmpDir,
        node: *journal.Node,
        cn: *cluster.ClusterNode,
        ctxs: []LinkCtx,
        /// Borrowed by `cn.options.address`, so the world owns it.
        address: []u8,
    };

    const LinkCtx = struct {
        world: *LoopWorld,
        from: usize,
        to: usize,
    };

    fn wireIndex(self: *LoopWorld, from: usize, to: usize) usize {
        return from * self.size + to;
    }

    fn sendFrame(ctx: *anyopaque, _: std.Io, body: []const u8) net.transport.SendError!void {
        const link: *LinkCtx = @ptrCast(@alignCast(ctx));
        const self = link.world;
        const idx = self.wireIndex(link.from, link.to);
        if (!self.links.items[idx]) return; // partitioned: the frame is lost
        const copy = self.allocator.dupe(u8, body) catch return error.SendFailed;
        self.wires.items[idx].frames.append(self.allocator, copy) catch {
            self.allocator.free(copy);
            return error.SendFailed;
        };
    }

    fn recvFrame(
        _: *anyopaque,
        _: std.Io,
        _: std.mem.Allocator,
    ) net.transport.RecvError![]u8 {
        // Nothing reads: the world delivers into `onFrame` directly.
        return error.EndOfStream;
    }

    fn nopConn(_: *anyopaque, _: std.Io) void {}

    fn nullConnect(
        _: *anyopaque,
        _: std.Io,
        _: std.mem.Allocator,
        _: []const u8,
    ) anyerror!net.transport.Conn {
        // The world makes every connection; a node never dials.
        return error.ConnectionRefused;
    }

    fn nopTransport(_: *anyopaque) void {}

    /// `size` nodes: node 0 founds the cluster with `genesis_changes`, the
    /// rest hold only a member key and join by handshake, exactly as a real
    /// joiner does.
    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        size: usize,
        genesis_changes: []const validate.Change,
    ) !*LoopWorld {
        const self = try allocator.create(LoopWorld);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .size = size };

        try self.links.appendNTimes(allocator, true, size * size);
        try self.wires.appendNTimes(allocator, .{}, size * size);
        try self.conn_ids.appendNTimes(allocator, null, size * size);

        for (0..size) |i| {
            var tmp = std.testing.tmpDir(.{});
            tmp.dir.createDir(io, "data", .default_dir) catch {};
            {
                // `journal.init` takes the directory handle; `writeMemberKey`
                // borrows it, so only the joiner's copy is closed here.
                const dd = try tmp.dir.openDir(io, "data", .{ .iterate = true });
                if (i == 0) {
                    try journal.init(
                        allocator,
                        io,
                        dd,
                        genesis_changes,
                        "main",
                        &wallClock,
                    );
                } else {
                    defer dd.close(io);
                    const kp = crypto.sign.Ed25519.KeyPair.generateDeterministic(
                        deterministicSeed(i),
                    ) catch unreachable;
                    try journal.writeMemberKey(allocator, io, dd, kp);
                }
            }
            const dd = try tmp.dir.openDir(io, "data", .{ .iterate = true });
            const node = try journal.Node.open(allocator, io, dd, .{
                .fsync = .never,
                .now = clockOf(i),
            });
            // `ClusterNode` borrows the address; it has to outlive the node.
            const address = try std.fmt.allocPrint(allocator, "sim-{d}", .{i});
            const cn = try self.startLoop(node, address);
            const ctxs = try allocator.alloc(LinkCtx, size);
            for (ctxs, 0..) |*c, j| c.* = .{ .world = self, .from = i, .to = j };
            try self.nodes.append(allocator, .{
                .tmp = tmp,
                .node = node,
                .cn = cn,
                .ctxs = ctxs,
                .address = address,
            });
        }
        // Each node keeps one operator connection - the channel a CLI or a
        // wire client would hold. It is the self-link, whose `links` entry
        // is false, so everything written to it is discarded: a scenario
        // needs somewhere for an ack to go, not the ack itself.
        for (0..size) |i| {
            self.links.items[self.wireIndex(i, i)] = false;
            const id = try self.nodes.items[i].cn.simRegisterConn(self.connFor(i, i), false);
            self.conn_ids.items[self.wireIndex(i, i)] = id;
        }
        return self;
    }

    fn startLoop(self: *LoopWorld, node: *journal.Node, address: []u8) !*cluster.ClusterNode {
        return cluster.ClusterNode.init(self.allocator, self.io, node, .{
            .transport = .{
                .ctx = self,
                .connect_fn = nullConnect,
                .deinit_fn = nopTransport,
            },
            .address = address,
            .elapsed_clock = .{ .ctx = self, .read_fn = readElapsed },
        });
    }

    /// Node `i` dies, and starts again with what is in its data directory. It
    /// is connected to nobody then.
    fn restart(self: *LoopWorld, i: usize) !void {
        for (0..self.size) |j| if (j != i) self.lose(i, j);
        const n = &self.nodes.items[i];
        n.cn.deinit();
        n.node.deinit();
        const dd = try n.tmp.dir.openDir(self.io, "data", .{ .iterate = true });
        n.node = journal.Node.open(self.allocator, self.io, dd, .{
            .fsync = .never,
            .replay_forward = true,
            .now = clockOf(i),
        }) catch |err| std.debug.panic("node {d} does not open: {s}", .{ i, @errorName(err) });
        n.cn = try self.startLoop(n.node, n.address);
        const id = try n.cn.simRegisterConn(self.connFor(i, i), false);
        self.conn_ids.items[self.wireIndex(i, i)] = id;
        try self.sayHello(i);
    }

    /// Node `i`'s client says who it is, or it gets no answers.
    fn sayHello(self: *LoopWorld, i: usize) !void {
        const n = &self.nodes.items[i];
        try self.deliverOwn(i, .{ .hello = .{
            .member_id = n.node.member_id,
            .public_key = n.node.keypair.public_key.toBytes(),
            .genesis_hash = @splat(0),
            .address = "",
        } });
    }

    fn deterministicSeed(i: usize) [32]u8 {
        var seed: [32]u8 = undefined;
        crypto.hash.sha2.Sha256.hash(&std.mem.toBytes(@as(u64, i)), &seed, .{});
        return seed;
    }

    pub fn deinit(self: *LoopWorld) void {
        for (self.nodes.items) |*n| {
            n.cn.deinit();
            n.node.deinit();
            self.allocator.free(n.ctxs);
            self.allocator.free(n.address);
            var tmp = n.tmp;
            tmp.cleanup();
        }
        self.nodes.deinit(self.allocator);
        for (self.wires.items) |*w| {
            for (w.frames.items) |f| self.allocator.free(f);
            w.frames.deinit(self.allocator);
        }
        self.wires.deinit(self.allocator);
        self.links.deinit(self.allocator);
        self.conn_ids.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn connFor(self: *LoopWorld, from: usize, to: usize) net.transport.Conn {
        return .{
            .ctx = &self.nodes.items[from].ctxs[to],
            .recv_frame = recvFrame,
            .send_frame = sendFrame,
            .shutdown_fn = nopConn,
            .close_fn = nopConn,
        };
    }

    /// Opens the connection `dialer` -> `admitter` and runs the handshake to
    /// completion: the dialer's `hello` reaches the admitter, whose
    /// `hello_ack` comes back, and (for a newcomer) the admitter's `join`
    /// goes onto the chain.
    pub fn connect(self: *LoopWorld, dialer: usize, admitter: usize) !void {
        const d = self.nodes.items[dialer].cn;
        const a = self.nodes.items[admitter].cn;
        const d_conn = try d.simRegisterConn(self.connFor(dialer, admitter), true);
        const a_conn = try a.simRegisterConn(self.connFor(admitter, dialer), false);
        self.conn_ids.items[self.wireIndex(dialer, admitter)] = d_conn;
        self.conn_ids.items[self.wireIndex(admitter, dialer)] = a_conn;
        try d.simSendHello(d_conn);
        try self.pump();
    }

    /// Delivers every queued frame, in node order, until the queues are
    /// empty. A frame that a partition has cut was never queued.
    pub fn pump(self: *LoopWorld) !void {
        var rounds: usize = 0;
        while (rounds < 4096) : (rounds += 1) {
            var moved = false;
            for (0..self.size) |from| {
                for (0..self.size) |to| {
                    if (from == to) continue;
                    const idx = self.wireIndex(from, to);
                    const wire = &self.wires.items[idx];
                    if (wire.frames.items.len == 0) continue;
                    const body = wire.frames.orderedRemove(0);
                    defer self.allocator.free(body);
                    moved = true;
                    const conn_id = self.conn_ids.items[self.wireIndex(to, from)] orelse continue;
                    self.nodes.items[to].cn.simDeliver(conn_id, body);
                }
            }
            if (!moved) return;
        }
        return error.WireDidNotSettle;
    }

    /// One round: every node runs its periodic work, then the wire settles.
    /// Redials are suppressed first - the world owns connectivity.
    pub fn tick(self: *LoopWorld) !void {
        self.advance(self.tick_advance_ms);
        for (self.nodes.items) |*n| n.cn.simClearRedials();
        for (self.nodes.items, 0..) |*n, i| {
            // The running loop sleeps through a tick that `nextTick` says has
            // nothing to do. Here every tick runs, so that is checked: such a
            // tick must send nothing and leave the state alone.
            const due = n.cn.nextTick();
            const skipped = due != null and due.? > self.elapsed_ms;
            const sent = self.framesFrom(i);
            const before = if (skipped) try n.cn.node.control.hash(self.allocator) else undefined;
            try n.cn.simTick();
            if (!skipped) continue;
            const after = try n.cn.node.control.hash(self.allocator);
            try std.testing.expectEqualSlices(u8, &before, &after);
            try std.testing.expectEqual(sent, self.framesFrom(i));
            try std.testing.expectEqual(due, n.cn.nextTick());
            self.skipped_ticks += 1;
        }
        try self.pump();
        self.reapClosedConns();
    }

    fn framesFrom(self: *LoopWorld, from: usize) usize {
        var n: usize = 0;
        for (0..self.size) |to| n += self.wires.items[self.wireIndex(from, to)].frames.items.len;
        return n;
    }

    /// A connection the loop shut down is destroyed by its reader's
    /// peer-gone notice; with no reader, the world plays that part.
    fn reapClosedConns(self: *LoopWorld) void {
        for (0..self.size) |i| {
            for (0..self.size) |j| {
                if (i == j) continue; // the operator connection is not a peer
                const idx = self.wireIndex(i, j);
                const conn_id = self.conn_ids.items[idx] orelse continue;
                if (!self.nodes.items[i].cn.simConnClosing(conn_id)) continue;
                self.nodes.items[i].cn.simPeerGone(conn_id);
                self.conn_ids.items[idx] = null;
            }
        }
    }

    /// Severs both directions between `i` and `j` and backdates the
    /// heartbeat each holds for the other, so the suspect branch fires on
    /// the next tick rather than after a real 5 s.
    pub fn cut(self: *LoopWorld, i: usize, j: usize) void {
        self.sever(i, j);
        self.nodes.items[i].cn.simExpireHeartbeat(self.nodes.items[j].node.member_id);
        self.nodes.items[j].cn.simExpireHeartbeat(self.nodes.items[i].node.member_id);
    }

    /// `cut`, and what was on its way is gone with the connection.
    fn lose(self: *LoopWorld, i: usize, j: usize) void {
        self.cut(i, j);
        self.hangUp(i, j);
    }

    /// The connection ends for both, with what was on its way.
    fn hangUp(self: *LoopWorld, i: usize, j: usize) void {
        for ([_]usize{ self.wireIndex(i, j), self.wireIndex(j, i) }) |idx| {
            for (self.wires.items[idx].frames.items) |body| self.allocator.free(body);
            self.wires.items[idx].frames.clearRetainingCapacity();
        }
        for ([_][2]usize{ .{ i, j }, .{ j, i } }) |pair| {
            const idx = self.wireIndex(pair[0], pair[1]);
            const conn_id = self.conn_ids.items[idx] orelse continue;
            self.nodes.items[pair[0]].cn.simPeerGone(conn_id);
            self.conn_ids.items[idx] = null;
        }
    }

    /// Severs both directions and nothing else: no heartbeat is backdated,
    /// so each side notices the other only once `cluster.suspect_after_ms`
    /// of the world's clock has passed with nothing arriving. That is what a
    /// scenario about the failure detector itself needs - `cut` would have
    /// pre-decided its answer.
    pub fn sever(self: *LoopWorld, i: usize, j: usize) void {
        self.links.items[self.wireIndex(i, j)] = false;
        self.links.items[self.wireIndex(j, i)] = false;
    }

    /// Reopens both directions and re-runs the handshake, which is what a
    /// successful redial would have done.
    pub fn restore(self: *LoopWorld, i: usize, j: usize) !void {
        self.links.items[self.wireIndex(i, j)] = true;
        self.links.items[self.wireIndex(j, i)] = true;
        try self.connect(i, j);
    }

    /// The fold digest of every node, which is what "converged" means (PRD
    /// 0003 G7: one chain, hash-equal folds).
    pub fn assertConverged(self: *LoopWorld) !void {
        var all: [16]usize = undefined;
        for (0..self.size) |i| all[i] = i;
        try self.assertConvergedAmong(all[0..self.size]);
    }

    /// The same, over a subset - for a scenario in which part of the
    /// cluster is known not to have converged yet.
    pub fn assertConvergedAmong(self: *LoopWorld, indices: []const usize) !void {
        try std.testing.expect(try self.convergedAmong(indices));
    }

    /// Whether every listed node's control fold hashes identically. The
    /// loop sim drives the nodes through a threaded io, so the completion
    /// ordering - and therefore the tick at which a merge finishes - is not
    /// fixed; scenarios that assert convergence poll this with a bound
    /// instead of assuming a tick count (the fixed-count version flaked,
    /// bug 2026-08-30-loopworld-convergence-window).
    pub fn convergedAmong(self: *LoopWorld, indices: []const usize) !bool {
        var reference: ?[32]u8 = null;
        for (indices) |i| {
            const h = try self.nodes.items[i].cn.node.control.hash(self.allocator);
            if (reference) |r| {
                if (!std.mem.eql(u8, &r, &h)) return false;
            } else {
                reference = h;
            }
        }
        return true;
    }

    pub fn leaderOf(self: *LoopWorld, i: usize) ?[16]u8 {
        const e = self.nodes.items[i].cn.node.control.epoch orelse return null;
        return e.leader;
    }

    /// A cluster-scoped settings write on node `i`, over its operator
    /// connection - the write a CLI or a wire client makes. A partitioned
    /// node can still be written to, which is the point: both sides of a
    /// partition take writes.
    pub fn settingsWrite(self: *LoopWorld, i: usize, changes: []const u8) !void {
        const conn_id = self.conn_ids.items[self.wireIndex(i, i)] orelse return error.NoConn;
        try self.nodes.items[i].cn.simSettings(conn_id, changes);
        try self.pump();
    }

    /// Hands node `to` the oldest frame waiting on the link from `from`.
    fn deliverNext(self: *LoopWorld, from: usize, to: usize) !bool {
        const wire = &self.wires.items[self.wireIndex(from, to)];
        if (wire.frames.items.len == 0) return false;
        const conn_id = self.conn_ids.items[self.wireIndex(to, from)] orelse return error.NoConn;
        const body = wire.frames.orderedRemove(0);
        defer self.allocator.free(body);
        self.nodes.items[to].cn.simDeliver(conn_id, body);
        return true;
    }

    /// Hands over the oldest frame of a random link, `times` times.
    fn deliverSome(self: *LoopWorld, random: std.Random, times: usize) !void {
        for (0..times) |_| {
            const from = random.uintLessThan(usize, self.size);
            const to = random.uintLessThan(usize, self.size);
            if (from == to) continue;
            if (self.conn_ids.items[self.wireIndex(to, from)] == null) continue;
            _ = try self.deliverNext(from, to);
        }
    }

    /// A client of node `i` writes, now and then to a journal nobody has.
    fn deliverAppend(self: *LoopWorld, i: usize, round: usize, k: usize, text: []const u8) !void {
        try self.deliverOwn(i, .{ .append = .{
            .journal = if (k == 4) "nowhere" else "main",
            .payload = text[0 .. (round * 37 + k * 101) % text.len],
            .ttl_ms = 0,
        } });
    }

    /// Hands node `i` a frame from its operator connection.
    pub fn deliverOwn(self: *LoopWorld, i: usize, m: net.message.Message) !void {
        const body = try self.allocator.alloc(u8, net.message.encodedLen(m));
        defer self.allocator.free(body);
        net.message.encode(m, body);
        const conn_id = self.conn_ids.items[self.wireIndex(i, i)] orelse return error.NoConn;
        self.nodes.items[i].cn.simDeliver(conn_id, body);
    }

    pub fn memberId(self: *LoopWorld, i: usize) [16]u8 {
        return self.nodes.items[i].node.member_id;
    }

    /// Whether node `i`'s failure detector currently regards node `j` as
    /// lost.
    pub fn regardsLost(self: *LoopWorld, i: usize, j: usize) bool {
        return self.nodes.items[i].cn.simPeerLost(self.memberId(j));
    }

    /// How many members node `i`'s fold holds.
    pub fn memberCount(self: *LoopWorld, i: usize) usize {
        return self.nodes.items[i].cn.node.control.members.items.len;
    }
};

test "LoopWorld: three members join and replicate over the real loop" {
    // The first scenario over the node loop itself (OQ 27's second half):
    // real stores, the real state machine, no threads and no sockets.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(8) });
    defer owned.deinit();
    const oio = owned.io();

    const admission = schema.keyIndex("cluster.admission").?;
    const genesis = [_]validate.Change{.{
        .key = admission,
        .value = .{ .enum_value = schema.enumValue(admission, "open").? },
    }};
    var world = try LoopWorld.init(test_alloc, oio, 3, &genesis);
    defer world.deinit();

    try world.connect(1, 0);
    try world.connect(2, 0);
    try world.connect(2, 1);
    for (0..8) |_| try world.tick();

    // The founder leads under seniority and every member folded both joins.
    try std.testing.expectEqualSlices(u8, &world.memberId(0), &world.leaderOf(0).?);
    for (0..3) |i| {
        try std.testing.expectEqualSlices(u8, &world.memberId(0), &world.leaderOf(i).?);
        try std.testing.expectEqual(
            @as(usize, 3),
            world.nodes.items[i].cn.node.control.members.items.len,
        );
    }
    try world.assertConverged();
    // A running loop would have slept through part of this (`tick`).
    try std.testing.expect(world.skipped_ticks > 0);
}

test "LoopWorld: a three-member partition elects a second leader and heals" {
    // PRD 0003 *Status* records this as a known issue found 2026-08-27 from
    // `examples/embed-cluster`: "a three-member partition that elects a
    // second leader does not reliably converge on heal ... the three-member
    // merge needs the simulator over the loop (OQ 27's second half) and a
    // deterministic scenario before it can be pinned." This is that
    // scenario, over the loop rather than over the pure rules.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(8) });
    defer owned.deinit();
    const oio = owned.io();

    const admission = schema.keyIndex("cluster.admission").?;
    const genesis = [_]validate.Change{
        .{
            .key = admission,
            .value = .{ .enum_value = schema.enumValue(admission, "open").? },
        },
        // A heartbeat is due every tick. `onTick` gates sending on
        // `cluster.heartbeat_ms` of elapsed time, and at the 1000 ms
        // default a scenario can run its whole length without one member
        // ever heartbeating another - which is what the post-heal window
        // below used to do.
        .{ .key = schema.keyIndex("cluster.heartbeat_ms").?, .value = .{ .u64 = 0 } },
    };
    var world = try LoopWorld.init(test_alloc, oio, 3, &genesis);
    defer world.deinit();

    // The sync watchdog is the one cadence this scenario depends on, so the
    // world's clock has to move: a stalled sync (a response lost to a conn
    // race) releases only after `sync_response_timeout_ms`. 25 ms a tick
    // puts that 200 ticks out, well inside the poll below, and keeps every
    // other window (suspect at 5 s, with a heartbeat every tick) clear.
    world.tick_advance_ms = 25;

    // Join through the founder first: a hello landing on a member that has
    // not yet folded the newcomer's join is not an admission (bug
    // 2026-08-28-sweep3-follower-admitter-join-fails), so the mesh link
    // between the two joiners is opened once both are members.
    try world.connect(1, 0);
    try world.connect(2, 0);
    for (0..8) |_| try world.tick();
    try world.connect(2, 1);
    for (0..4) |_| try world.tick();
    try world.assertConverged();
    try std.testing.expectEqualSlices(u8, &world.memberId(0), &world.leaderOf(0).?);

    // Cut the senior member off; 1 and 2 keep each other, so their side can
    // elect. 1 is the senior of the pair.
    world.cut(0, 1);
    world.cut(0, 2);
    for (0..6) |_| try world.tick();
    try std.testing.expectEqualSlices(u8, &world.memberId(0), &world.leaderOf(0).?);
    try std.testing.expectEqualSlices(u8, &world.memberId(1), &world.leaderOf(1).?);
    try std.testing.expectEqualSlices(u8, &world.memberId(1), &world.leaderOf(2).?);
    // Node 2 is a follower on the losing side: it folded 1's epoch without
    // ever hearing from 0. That is the shape the known issue is about, and
    // no scenario had it before.
    try std.testing.expect(world.nodes.items[2].cn.node.control.epoch.?.number > 1);

    // Both sides write. `max_journals` is a cluster-scoped setting, so the
    // two values are directly comparable after the heal.
    var buf: [128]u8 = undefined;
    try world.settingsWrite(0, settingsEntryChanges(&buf, max_journals, .{ .u32 = 21 }));
    try world.settingsWrite(1, settingsEntryChanges(&buf, max_journals, .{ .u32 = 42 }));
    for (0..4) |_| try world.tick();
    try std.testing.expectEqual(
        @as(u32, 21),
        world.nodes.items[0].cn.node.control.settings.getU32(max_journals),
    );
    for (1..3) |i| {
        try std.testing.expectEqual(
            @as(u32, 42),
            world.nodes.items[i].cn.node.control.settings.getU32(max_journals),
        );
    }

    try world.restore(0, 1);
    try world.restore(0, 2);

    // Reconnecting *is* enough on its own, and this window is what says
    // so. `onHeartbeat` compares the peer's head against its own and asks
    // for a sync when the peer is ahead; that sync carries the divergence
    // through to a merge with nobody writing anything.
    //
    // The window used to assert the opposite, on two successive cadence
    // artefacts. At the 1000 ms default no heartbeat was ever due inside it
    // (investigation 2026-08-31-no-writer-heal-window-proved-nothing). With
    // a heartbeat due every tick but elapsed time still supplied by the
    // real monotonic clock, the two joiners had armed their schedule for
    // this peer from the *schema default* before folding the chain, and 200
    // sub-millisecond ticks never reached it - so they never heartbeated
    // node 0 at all (investigation
    // 2026-08-31-writer-less-heal-was-a-stale-heartbeat-schedule). Only the
    // world owning elapsed time makes the window run the path it names.
    var converged_without_a_write = false;
    for (0..200) |_| {
        try world.tick();
        if (try world.convergedAmong(&.{ 0, 1, 2 })) {
            converged_without_a_write = true;
            break;
        }
    }
    try std.testing.expect(converged_without_a_write);
    // One chain, and it is the survivor's: node 0 kept epoch 1 and its own
    // value, and the losing branch's members hold both.
    try std.testing.expectEqual(
        @as(u64, 1),
        world.nodes.items[1].cn.node.control.epoch.?.number,
    );
    for (0..3) |i| {
        try std.testing.expectEqual(
            @as(u32, 21),
            world.nodes.items[i].cn.node.control.settings.getU32(max_journals),
        );
    }

    // The losing branch's *follower* converged too: node 2 folded node 1's
    // epoch only from backfill, so it used to carry no branch facts and
    // becomeLoser refused to act - the strand this scenario pinned (PRD
    // 0003's known issue, reported at
    // docs/reports/bugs/2026-08-30-three-member-merge-strands-the-losing-follower.md).
    // The sync path records the branch facts an epoch fold implies, so all
    // three members discard their branches, re-fold node 0's chain and hold
    // node 0 as leader.
    for (0..3) |i| {
        try std.testing.expectEqualSlices(u8, &world.memberId(0), &world.leaderOf(i).?);
    }

    // A write after the heal reaches every member, which is what says the
    // merged chain is live rather than merely identical. It goes through the
    // survivor, the leader all three now name. Convergence takes a variable
    // number of ticks - the threaded io's completion ordering is not fixed,
    // so a fixed 30-tick window flaked (bug
    // 2026-08-30-loopworld-convergence-window) - poll with a bound.
    try world.settingsWrite(0, settingsEntryChanges(&buf, max_journals, .{ .u32 = 99 }));
    var replicated = false;
    for (0..200) |_| {
        try world.tick();
        replicated = for (0..3) |i| {
            const v = world.nodes.items[i].cn.node.control.settings.getU32(max_journals);
            if (v != 99) break false;
        } else true;
        if (replicated) break;
    }
    try std.testing.expect(replicated);
    try world.assertConvergedAmong(&.{ 0, 1, 2 });
}

test "LoopWorld: the failure detector and eviction run on the world's clock" {
    // The cadence trap, closed. `onTick` measures the heartbeat interval,
    // the suspect window and the evict window against elapsed milliseconds,
    // and before the world owned that reading no scenario could reach any
    // of them: ticks span microseconds of real time, so a 1 s heartbeat was
    // never due and a 5 s suspect window never elapsed (investigation
    // 2026-08-31-no-writer-heal-window-proved-nothing). `cut` backdated
    // `last_heard_ms` instead, which reaches the suspect branch by
    // pre-deciding its answer - it proves nothing about the window.
    //
    // Here nothing is backdated. The links are severed with `sever` and the
    // world's clock does the rest, so both halves are real: heartbeats keep
    // a live peer out of the suspect branch, and silence walks it through
    // `suspect_after_ms` to `lost` and then through `evict_after_ms` to a
    // `leave` on the leader's chain (PRD 0003 *Leave and seniority*).
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(8) });
    defer owned.deinit();
    const oio = owned.io();

    const admission = schema.keyIndex("cluster.admission").?;
    const genesis = [_]validate.Change{
        .{
            .key = admission,
            .value = .{ .enum_value = schema.enumValue(admission, "open").? },
        },
        .{ .key = schema.keyIndex("cluster.heartbeat_ms").?, .value = .{ .u64 = 100 } },
        .{ .key = schema.keyIndex("cluster.suspect_after_ms").?, .value = .{ .u64 = 2000 } },
        .{ .key = schema.keyIndex("membership.evict_after_ms").?, .value = .{ .u64 = 5000 } },
    };
    var world = try LoopWorld.init(test_alloc, oio, 2, &genesis);
    defer world.deinit();

    // 100 ms a tick: a heartbeat every tick, suspicion 20 ticks after the
    // last one heard, eviction 50.
    world.tick_advance_ms = 100;
    try world.connect(1, 0);
    for (0..4) |_| try world.tick();
    try std.testing.expectEqual(@as(usize, 2), world.memberCount(0));

    // Live half: 60 ticks is 6 s of the world's clock, three suspect
    // windows and more than one evict window. Neither side suspects the
    // other, because the heartbeats are flowing on the same clock the
    // window is measured against. With the clock frozen this would have
    // passed whatever the heartbeat path did.
    for (0..60) |_| try world.tick();
    try std.testing.expect(!world.regardsLost(0, 1));
    try std.testing.expect(!world.regardsLost(1, 0));
    try std.testing.expectEqual(@as(usize, 2), world.memberCount(0));

    // Silent half: sever both directions and backdate nothing.
    world.sever(0, 1);

    // Still inside the suspect window after 15 ticks (1.5 s).
    for (0..15) |_| try world.tick();
    try std.testing.expect(!world.regardsLost(0, 1));

    // Past it after ten more.
    for (0..10) |_| try world.tick();
    try std.testing.expect(world.regardsLost(0, 1));
    // Suspicion is not eviction: the member is still on the chain.
    try std.testing.expectEqual(@as(usize, 2), world.memberCount(0));

    // Past `evict_after_ms`, the leader converts the loss to a `leave`.
    for (0..30) |_| try world.tick();
    try std.testing.expectEqual(@as(usize, 1), world.memberCount(0));
    // The founder still leads, now of a one-member cluster.
    try std.testing.expectEqualSlices(u8, &world.memberId(0), &world.leaderOf(0).?);
}

test "LoopWorld: a joiner adopts the cluster's heartbeat cadence before it is suspected" {
    // Bug 2026-08-31-heartbeat-schedule-stale-interval. `onTick` reads
    // `cluster.heartbeat_ms` from the fold, and a joiner has no chain on
    // its first tick, so it read the schema default of 1000 ms and armed
    // its next heartbeat a second out. It folds the chain on the next tick
    // and the setting drops to 100 ms - but the armed instant did not move,
    // so the joiner stayed silent towards its admitter for the rest of the
    // old interval. This cluster's suspect window is 500 ms, so the
    // admitter suspected the member it had just admitted, closed the
    // connection, and the joiner lost the peer it was backfilling from.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(8) });
    defer owned.deinit();
    const oio = owned.io();

    const admission = schema.keyIndex("cluster.admission").?;
    const genesis = [_]validate.Change{
        .{
            .key = admission,
            .value = .{ .enum_value = schema.enumValue(admission, "open").? },
        },
        .{ .key = schema.keyIndex("cluster.heartbeat_ms").?, .value = .{ .u64 = 100 } },
        .{ .key = schema.keyIndex("cluster.suspect_after_ms").?, .value = .{ .u64 = 500 } },
    };
    var world = try LoopWorld.init(test_alloc, oio, 2, &genesis);
    defer world.deinit();

    // One tick is one heartbeat interval, and five are one suspect window.
    world.tick_advance_ms = 100;
    try world.connect(1, 0);

    // Forty ticks is eight suspect windows. Neither side ever goes quiet
    // for one, so neither is suspected and the member table is untouched.
    for (0..40) |_| {
        try world.tick();
        try std.testing.expect(!world.regardsLost(0, 1));
        try std.testing.expect(!world.regardsLost(1, 0));
    }
    try std.testing.expectEqual(@as(usize, 2), world.memberCount(0));
    try std.testing.expectEqual(@as(usize, 2), world.memberCount(1));
    try world.assertConverged();
}

test "LoopWorld: bursts handled in groups replicate and ack as single writes do" {
    const text: [500]u8 = @splat(0x70);
    // Clients of the leader and of both followers write in bursts. One world
    // handles every write alone, the other the way the running loop does. The
    // entries, their positions and every client's acks must be the same.
    const Outcome = struct {
        acks: [3]std.ArrayListUnmanaged(net.message.Ack) = @splat(.empty),
        chain: std.ArrayListUnmanaged(entry.Id) = .empty,
        closed: [12]bool = @splat(false),
        queued: [3]u64 = @splat(0),
    };
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(8) });
    defer owned.deinit();
    const oio = owned.io();
    const admission = schema.keyIndex("cluster.admission").?;
    const genesis = [_]validate.Change{.{
        .key = admission,
        .value = .{ .enum_value = schema.enumValue(admission, "open").? },
    }};
    var outcomes: [2]Outcome = @splat(.{});
    defer for (&outcomes) |*o| {
        for (&o.acks) |*list| list.deinit(test_alloc);
        o.chain.deinit(test_alloc);
    };
    for (&outcomes, 0..) |*outcome, grouped| {
        var world = try LoopWorld.init(test_alloc, oio, 3, &genesis);
        defer world.deinit();
        try world.connect(1, 0);
        try world.connect(2, 0);
        for (0..8) |_| try world.tick();
        try world.assertConverged();

        for (world.nodes.items, 0..) |*n, i| {
            n.node.store.fsync = .every;
            n.node.queue.fsync = .every;
            if (grouped == 1) n.cn.simGroup(true);
            // The operator connection's frames stay on its wire, to be read.
            world.links.items[world.wireIndex(i, i)] = true;
            try world.deliverOwn(i, .{ .hello = .{
                .member_id = n.node.member_id,
                .public_key = n.node.keypair.public_key.toBytes(),
                .genesis_hash = @splat(0),
                .address = "",
            } });
        }
        for (0..12) |round| {
            const count = round % 5 + 3;
            for ([_]usize{ 1, 2 }) |i| {
                for (0..count) |k| try world.deliverAppend(i, round, k, &text);
                world.nodes.items[i].cn.simGroup(false);
            }
            // One forward in the middle of a burst does not verify: it is
            // refused and closes its connection, what came before it stands,
            // and what comes after it is slotted without it.
            const forwards = world.wires.items[world.wireIndex(1, 0)].frames.items;
            if (round % 4 == 1) {
                const en = try entry.decode(forwards[1][6..]);
                forwards[1][6 + std.mem.find(u8, forwards[1][6..], &en.signature).? + 40] ^= 1;
            }
            // Another arrives twice, and is slotted once.
            if (round % 4 == 2) {
                const wire = &world.wires.items[world.wireIndex(2, 0)].frames;
                try wire.insert(test_alloc, 1, try test_alloc.dupe(u8, wire.items[0]));
            }
            // The leader's own clients write in between the forwards.
            for (0..count) |k| {
                try world.deliverAppend(0, round, k, &text);
                for ([_]usize{ 1, 2 }) |from| _ = try world.deliverNext(from, 0);
                if (round % 4 == 2 and k == 0) _ = try world.deliverNext(2, 0);
            }
            world.nodes.items[0].cn.simGroup(false);
            outcome.closed[round] = world.nodes.items[0].cn.simConnClosing(
                world.conn_ids.items[world.wireIndex(0, 1)].?,
            );
            var moved = true;
            while (moved) {
                moved = false;
                // Every frame a member has waiting is one burst.
                for (0..3) |to| for (0..3) |from| {
                    if (from == to) continue;
                    while (try world.deliverNext(from, to)) moved = true;
                    world.nodes.items[to].cn.simGroup(false);
                };
            }
        }
        const jid = world.nodes.items[0].node.journalIdByName("main").?;
        for (world.nodes.items, &outcome.acks, 0..) |*n, *acks, i| {
            // A refused forward stays in its writer's queue.
            outcome.queued[i] = n.node.queue.queued_bytes;
            try std.testing.expectEqual(i == 1, n.node.queue.queued_bytes != 0);
            const wire = &world.wires.items[world.wireIndex(i, i)];
            for (wire.frames.items[1..]) |body| {
                var msg = try net.message.decode(test_alloc, body);
                defer msg.deinit(test_alloc);
                var ack = msg.ack;
                // Ids start with a member's random key; its number will do.
                ack.id.author = @splat(0);
                ack.refusal = if (ack.refusal.len == 0) "" else "refused";
                try acks.append(test_alloc, ack);
            }
            var chain_ids = std.ArrayListUnmanaged(entry.Id).empty;
            defer chain_ids.deinit(test_alloc);
            const Ctx = struct { ids: *std.ArrayListUnmanaged(entry.Id), world: *LoopWorld };
            try n.node.readRange(jid, null, null, true, true, Ctx{
                .ids = &chain_ids,
                .world = world,
            }, struct {
                fn on(c: Ctx, _: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
                    var id = en.?.id();
                    for (0..3) |m| {
                        if (!std.mem.eql(u8, &id.author, &c.world.memberId(m))) continue;
                        id.author = @splat(@intCast(m));
                        break;
                    }
                    try c.ids.append(test_alloc, id);
                }
            }.on);
            if (i == 0) try outcome.chain.appendSlice(test_alloc, chain_ids.items);
            try std.testing.expectEqualDeep(outcome.chain.items, chain_ids.items);
        }
    }
    try std.testing.expect(outcomes[0].chain.items.len > 100);
    try std.testing.expectEqualDeep(outcomes[0].chain.items, outcomes[1].chain.items);
    try std.testing.expectEqual(outcomes[0].queued, outcomes[1].queued);
    try std.testing.expectEqual(outcomes[0].closed, outcomes[1].closed);
    try std.testing.expect(!outcomes[0].closed[0] and outcomes[0].closed[1]);
    for (&outcomes[0].acks, &outcomes[1].acks) |*a, *b| {
        try std.testing.expect(a.items.len > 50);
        try std.testing.expectEqualDeep(a.items, b.items);
    }
}

/// Random splits over the real loop: groups form and dissolve, everybody is
/// written to, frames are lost with the links that carry them, and a merge is
/// cut off wherever it happens to be. Then all links come back.
fn splitWorld(seed: u64) !usize {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(8) });
    defer owned.deinit();
    const admission = schema.keyIndex("cluster.admission").?;
    const genesis = [_]validate.Change{
        .{
            .key = admission,
            .value = .{ .enum_value = schema.enumValue(admission, "open").? },
        },
        .{ .key = schema.keyIndex("cluster.heartbeat_ms").?, .value = .{ .u64 = 100 } },
        .{ .key = schema.keyIndex("cluster.suspect_after_ms").?, .value = .{ .u64 = 1000 } },
        .{ .key = schema.keyIndex("merge.settle_ms").?, .value = .{ .u64 = 500 } },
    };
    const count: usize = if (seed % 4 == 3) 5 else 3;
    // In some worlds members die and start again, and in some entries expire
    // and checkpoints erase them.
    const dies = seed % 2 == 1;
    const erases = seed % 3 == 2;
    LoopWorld.wall_ms = 1_700_000_000_000;
    defer LoopWorld.wall_ms = null;
    // In some the clocks do not agree, and in some the last member joins late.
    if (seed % 5 == 4) for (&LoopWorld.skew_ms) |*ms| {
        ms.* = random.intRangeAtMost(i64, -8000, 8000);
    };
    defer LoopWorld.skew_ms = @splat(0);
    const early = if (seed % 7 == 6) count - 1 else count;
    var world = try LoopWorld.init(test_alloc, owned.io(), count, &genesis);
    defer world.deinit();
    world.tick_advance_ms = 100;
    // What the nodes answer their clients stays on that wire, to be read.
    for (0..count) |i| world.links.items[world.wireIndex(i, i)] = true;
    for (early..count) |i| for (0..early) |j| world.sever(i, j);
    for (1..early) |i| {
        try world.connect(i, 0);
        for (0..12) |_| try world.tick();
        for (1..i) |j| try world.connect(i, j);
        for (0..4) |_| try world.tick();
    }
    try world.assertConvergedAmong(([_]usize{ 0, 1, 2, 3, 4 })[0..early]);
    for (0..count) |i| try world.sayHello(i);
    const jid = world.nodes.items[0].node.journalIdByName("main").?;
    const kept = if (erases and random.boolean()) "none" else "header";
    if (erases) {
        const retain = schema.keyIndex("ttl.retain").?;
        const cleanup = schema.keyIndex("stale.cleanup").?;
        for ([_]validate.Change{
            .{ .key = schema.keyIndex("ttl.enforce").?, .value = .{ .enum_value = 1 } },
            .{ .key = schema.keyIndex("ttl.action").?, .value = .{ .enum_value = 1 } },
            .{ .key = retain, .value = .{ .enum_value = schema.enumValue(retain, kept).? } },
            .{ .key = schema.keyIndex("stale.enforce").?, .value = .{ .enum_value = 1 } },
            .{ .key = cleanup, .value = .{
                .enum_value = schema.enumValue(cleanup, "delete").?,
            } },
            .{ .key = schema.keyIndex("checkpoint.every_ms").?, .value = .{ .u64 = 700 } },
        }) |change| {
            var buf: [64]u8 = undefined;
            const changes = settingsEntryChanges(&buf, change.key, change.value);
            try world.deliverOwn(0, .{ .settings = .{ .journal = "main", .changes = changes } });
            try world.tick();
        }
        const settings = &world.nodes.items[early - 1].node.journals.get(jid).?.fold.settings;
        const every = settings.getU64(schema.keyIndex("checkpoint.every_ms").?);
        try std.testing.expectEqual(700, every);
    }
    const Written = struct { payload_hash: [32]u8, expires: bool };
    var written = std.AutoHashMap(entry.Id, Written).init(test_alloc);
    defer written.deinit();

    var text: [90_000]u8 = undefined;
    @memset(&text, 's');
    var group: [5]u8 = @splat(0);
    for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
        for (group[0..count]) |*g| g.* = random.uintLessThan(u8, 3);
        for (0..count) |i| for (0..i) |j| {
            const linked = world.links.items[world.wireIndex(i, j)];
            const together = group[i] == group[j];
            if (linked and !together) world.lose(i, j);
            if (!linked and together) try world.restore(i, j);
        };
        for (0..random.intRangeAtMost(usize, 5, 60)) |_| {
            world.advance(world.tick_advance_ms);
            for (world.nodes.items) |*n| {
                n.cn.simClearRedials();
                try n.cn.simTick();
            }
            for (0..random.uintLessThan(usize, 4)) |_| {
                const i = random.uintLessThan(usize, count);
                const ttl_ms: u64 = if (erases and random.boolean())
                    random.intRangeAtMost(u64, 100, 5000)
                else
                    0;
                // No two writes are the same.
                // One in twenty fits on a page with few others, or with none.
                const large = random.uintLessThan(u8, 20) == 0;
                const len = random.intRangeAtMost(usize, 8, if (large) text.len else 600);
                std.mem.writeInt(u64, text[0..8], written.count(), .little);
                const seqs = &world.nodes.items[i].cn.my_seq;
                const before = seqs.get(jid);
                try world.deliverOwn(i, .{ .append = .{
                    .journal = "main",
                    .payload = text[0..len],
                    .ttl_ms = ttl_ms,
                } });
                const next = seqs.get(jid) orelse continue;
                if (next == before) continue; // refused
                const known = try written.getOrPut(.{
                    .author = world.memberId(i),
                    .author_seq = next - 1,
                });
                if (known.found_existing) return error.NumberGivenOutTwice;
                known.value_ptr.* = .{
                    .payload_hash = entry.payloadHash(text[0..len]),
                    .expires = ttl_ms != 0,
                };
            }
            if (random.uintLessThan(usize, 20) == 0) {
                var buf: [64]u8 = undefined;
                const changes = settingsEntryChanges(
                    &buf,
                    schema.keyIndex("cluster.max_journals").?,
                    .{ .u32 = random.intRangeAtMost(u32, 10, 99) },
                );
                // Not from the client whose answers are read below: they do not
                // name the journal, and this is another one.
                const to = &world.nodes.items[random.uintLessThan(usize, count)];
                to.cn.simSettings(0, changes) catch {};
            }
            // Only the leader marks, and only what it wrote.
            if (erases and random.uintLessThan(usize, 8) == 0) {
                const i = random.uintLessThan(usize, count);
                const next = world.nodes.items[i].cn.my_seq.get(jid) orelse 1;
                const target = entry.Id{
                    .author = world.memberId(i),
                    .author_seq = random.uintLessThan(u64, next) + 1,
                };
                if (written.getPtr(target)) |wrote| {
                    wrote.expires = true;
                    const mark = net.message.MarkStale{ .journal = "main", .target = target };
                    try world.deliverOwn(i, .{ .mark_stale = mark });
                }
            }
            if (dies and random.uintLessThan(usize, 25) == 0) {
                const i = random.uintLessThan(usize, count);
                try world.restart(i);
                for (0..count) |j| {
                    if (j != i and group[i] == group[j]) try world.restore(i, j);
                }
            }
            // Only some of what is on its way arrives before the next step.
            try world.deliverSome(random, random.uintLessThan(usize, 60));
            world.reapClosedConns();
        }
    }
    for (0..count) |i| for (0..i) |j| {
        world.lose(i, j);
        try world.restore(i, j);
    };
    var quiet: usize = 0;
    // Over a slow line, heartbeats come while a member still changes over.
    const slow = random.uintLessThan(u8, 3) == 0;
    for (0..1500) |round| {
        if (slow) {
            world.advance(world.tick_advance_ms);
            for (world.nodes.items) |*n| {
                n.cn.simClearRedials();
                try n.cn.simTick();
            }
            try world.deliverSome(random, 20 * count);
            world.reapClosedConns();
            for (0..count) |i| for (0..i) |j| {
                const here = world.conn_ids.items[world.wireIndex(i, j)] != null;
                const there = world.conn_ids.items[world.wireIndex(j, i)] != null;
                if (here != there) world.hangUp(i, j);
            };
        } else try world.tick();
        // The world owns the links, so it also dials what the nodes hung up.
        for (0..count) |i| for (0..i) |j| {
            const here = world.conn_ids.items[world.wireIndex(i, j)] != null;
            const there = world.conn_ids.items[world.wireIndex(j, i)] != null;
            if (round % 10 == 9 and !(here and there)) try world.restore(i, j);
        };
        var same = try world.convergedAmong(([_]usize{ 0, 1, 2, 3, 4 })[0..count]);
        const first = world.nodes.items[0].node;
        for (world.nodes.items) |*n| {
            same = same and n.node.queue.queued_bytes == 0;
            // One that joins late may not have the journal yet.
            const js = n.node.journals.get(jid) orelse {
                same = false;
                break;
            };
            const leading = (first.journals.get(jid) orelse break).fold.head_slot_hash;
            same = same and std.mem.eql(u8, &js.fold.head_slot_hash, &leading);
        }
        quiet = if (same) quiet + 1 else 0;
        if (quiet == 30) break;
    } else {
        for (world.nodes.items, 0..) |*n, i| {
            std.debug.print("node {d}: control {any} data {any} ", .{
                i, n.node.control.head, n.node.head(jid),
            });
            n.cn.simExplain();
        }
        return error.NeverConverged;
    }

    // Nothing in the folds says which member has started again meanwhile, but
    // that an entry without a header is unknown to it.
    const reference = try world.nodes.items[0].node.journals.get(jid).?.fold.hash(test_alloc);
    if (std.mem.eql(u8, kept, "header")) for (world.nodes.items) |*n| {
        const there = try n.node.journals.get(jid).?.fold.hash(test_alloc);
        if (!std.mem.eql(u8, &reference, &there)) return error.FoldsDiffer;
    };

    var acked = std.AutoHashMap(entry.Id, void).init(test_alloc);
    defer acked.deinit();
    for (0..count) |i| for (world.wires.items[world.wireIndex(i, i)].frames.items) |body| {
        var msg = try net.message.decode(test_alloc, body);
        defer msg.deinit(test_alloc);
        if (msg == .ack and msg.ack.refusal.len == 0) try acked.put(msg.ack.id, {});
    };
    for (world.nodes.items) |*n| {
        var seen = std.AutoHashMap(entry.Id, [32]u8).init(test_alloc);
        defer seen.deinit();
        try n.node.readRange(jid, null, null, true, true, &seen, struct {
            fn on(c: *@TypeOf(seen), _: *const slot.Slot, en: ?*const entry.Entry) !void {
                const e = en orelse return; // null once it is erased
                const known = try c.getOrPut(e.id());
                if (known.found_existing) return error.SlottedTwice;
                known.value_ptr.* = e.payload_hash;
            }
        }.on);
        var it = acked.keyIterator();
        while (it.next()) |id| {
            const wrote = written.get(id.*); // null for the settings
            const there = seen.get(id.*) orelse {
                if (wrote == null or !wrote.?.expires) return error.AcknowledgedAndGone;
                continue;
            };
            if (wrote != null and !std.mem.eql(u8, &there, &wrote.?.payload_hash))
                return error.AnotherEntry;
        }
    }
    return acked.count();
}

test "LoopWorld: random splits heal into one chain with every acknowledged entry once" {
    // These have every kind of world at least once. After a change to how a split
    // is settled, run some ten thousand more in an optimised build.
    var acked: usize = 0;
    for (0..9) |seed| acked += splitWorld(seed) catch |err| {
        std.debug.print("seed {d}\n", .{seed});
        return err;
    };
    try std.testing.expect(acked > 200);
}
