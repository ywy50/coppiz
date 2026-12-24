//! The cluster node loop (PRD 0003 phase 5): the failure detector, the
//! election -> epoch cycle, admission and the replication write path, all
//! as one event-processing task per member over the wire (src/net).
//!
//! The loop owns every mutation of the member's state and consumes only
//! events: frames from connection reader tasks, ticks from its own sleep,
//! accepted/dialed connections, and `stop`. Sockets never touch the fold —
//! the reader tasks post frames, the loop decides — which is the OQ 27
//! shape: the same loop is drivable by a deterministic transport.
//!
//! Message flow (PRD 0003):
//!
//!   client ─append─▶ local member ──forward──▶ leader ──(slot)──▶ every member
//!                       │ durable queue        │ slot + broadcast   │ validate,
//!                       ◀── ack after the slot folds back ───────────┘ fold, store
//!
//! Admission: a dial's `hello` is checked against `cluster.admission`
//! (allowlist / open; prompt is recorded and refused until `coppiz admit`
//! runs offline), the admitter appends the `join` entry, and the newcomer
//! backfills every journal from genesis before it becomes leader-eligible.
//! A partition heals by the simulator's discipline (OQ 44): the losing
//! branch truncates its store to the last common slot and re-folds the
//! survivor's chain, which carries the `merge` entry and the loser's entries
//! re-slotted (the fold infers re-slots from author and epoch — chain.zig).

const std = @import("std");
const crypto = std.crypto;
const journal = @import("../journal/journal.zig");
const chain = @import("../journal/chain.zig");
const entry = @import("../journal/entry.zig");
const slot = @import("../journal/slot.zig");
const segment = @import("../journal/segment.zig");
const queue = @import("../journal/queue.zig");
const store = @import("../journal/store.zig");
const expiry = @import("../journal/expiry.zig");
const schema = @import("../settings/schema.zig");
const settings_fold = @import("../settings/fold.zig");
const validate = @import("../settings/validate.zig");
const membership = @import("membership.zig");
const election = @import("election.zig");
const epoch = @import("epoch.zig");
const net = @import("../net/net.zig");
const message = net.message;
const transport = net.transport;

/// The sync/backfill page size: a provisional value standing in until OQ 56
/// resolves `sync.page_bytes` (which names no value and no layer). Kept
/// small enough that one page fits inside one wire frame; the request is
/// capped by `framing.max_body_bytes` either way.
pub const provisional_page_bytes: u32 = 64 * 1024;

/// The first redial delay after a connection to a member fails, and the
/// ceiling the delay doubles up to. The ceiling exceeds the default
/// `cluster.suspect_after_ms` (5 s), so a member left at the ceiling is
/// suspected before it can be redialled — which is why the delay is reset
/// the moment a connection to that member is established again.
pub const initial_redial_backoff_ms: u64 = 250;
pub const max_redial_backoff_ms: u64 = 8000;
/// How long an in-flight sync request may go without a response before the
/// flag is released and the request retried (bug
/// 2026-08-30-sync-in-flight-stuck). A page round trip within a cluster is
/// milliseconds; this is generous for a busy leader.
pub const sync_response_timeout_ms: u64 = 5000;

/// How many waiting writes are handled as one group, and up to how many bytes
/// of entries. A tick, or anything else that is not a write, ends a group too.
const max_group = 64;
const max_group_bytes = 256 * 1024;

// ---------------------------------------------------------------------------
// Mailbox
// ---------------------------------------------------------------------------

const Event = union(enum) {
    /// The timer fired: periodic work (heartbeats, suspects, election,
    /// backfill, redials).
    tick,
    /// An accepted or dialed connection, pre-hello. `outbound` is set for
    /// connections this member dialed (they expect `hello_ack`); inbound
    /// accepts expect `hello`.
    conn_ready: struct { conn: net.transport.Conn, outbound: bool },
    /// One frame from a connection's reader task; `body` is owned by the
    /// loop and freed after dispatch.
    frame: Frame,
    /// A connection's reader hit end-of-stream or an error.
    peer_gone: u64,
    /// A dial task could not connect; `address` is owned.
    dial_failed: []const u8,
    /// An embedded host's append, posted from the host's own thread (PRD
    /// 0005): the loop runs the same write path as a wire client's append,
    /// then completes the host's semaphore with the entry id.
    local_append: LocalAppend,
    /// An embedded host's read, posted from the host's own thread (PRD
    /// 0005): the loop runs the range over its own state and copies the
    /// records into the host's completion, then posts it.
    local_read: LocalRead,
    /// Shut the loop down.
    stop,
};

/// One embedded-host append in flight (PRD 0005). The host blocks on
/// `completion.sem` until the loop slots the entry (or refuses it); the
/// journal name and payload are the host's, alive for as long as the host
/// is blocked.
const LocalAppend = struct {
    journal: []const u8,
    payload: []const u8,
    ttl_ms: u64,
    completion: *LocalCompletion,
};

/// What an embedded host's `localAppend` waits on: the slot folded (or a
/// refusal), posted exactly once by the loop.
const LocalCompletion = struct {
    sem: std.Io.Semaphore = .{},
    id: entry.Id = undefined,
    refusal: []const u8 = "",
};

/// The refusal `releaseLocalWaiters` posts. It is not a refusal by the
/// cluster - the loop stopped before the entry's slot folded back - so
/// `localAppend` reports it as `error.Canceled`, not `error.Refused`. The
/// entry may still be in the durable queue and slot on a later start.
const shutdown_refusal = "shutdown";

fn completeLocal(completion: *LocalCompletion, io: std.Io, id: entry.Id, refusal: []const u8) void {
    completion.id = id;
    completion.refusal = refusal;
    completion.sem.post(io);
}

/// One embedded-host read in flight (PRD 0005). The host blocks on
/// `completion.sem` until the loop has copied the requested range; the
/// range bounds and flags are the host's, alive for as long as the host is
/// blocked.
const LocalRead = struct {
    journal_id: [16]u8,
    from: ?slot.Position,
    to: ?slot.Position,
    include_stale: bool,
    include_expired: bool,
    completion: *LocalReadCompletion,
};

/// What an embedded host's `localReadRange` waits on: the records the loop
/// copied (slots in chain order, entries when the store still has them),
/// or the error that aborted the read, posted exactly once. `records` is
/// owned by the completion and freed by whoever waits on it.
const LocalReadCompletion = struct {
    allocator: std.mem.Allocator,
    sem: std.Io.Semaphore = .{},
    records: std.ArrayListUnmanaged(LocalRecord) = .empty,
    err: ?anyerror = null,
};

/// A record as the loop hands it to a host: the slot, and the entry when
/// present. `entry.payload` is owned by the completion.
const LocalRecord = struct {
    slot: slot.Slot,
    entry: ?entry.Entry,
};

fn completeLocalRead(completion: *LocalReadCompletion, io: std.Io, err: ?anyerror) void {
    if (err) |e| completion.err = e;
    completion.sem.post(io);
}

/// Frees the records the loop copied (entry payloads included). Called by
/// whoever waits on the completion — the host's `localReadRange`.
fn deinitLocalRead(completion: *LocalReadCompletion, allocator: std.mem.Allocator) void {
    for (completion.records.items) |rec| {
        if (rec.entry) |en| allocator.free(en.payload);
    }
    completion.records.deinit(allocator);
}

const Frame = struct {
    conn_id: u64,
    body: []u8,
};

/// Many posters, one taker (the loop). The loop takes everything that is
/// waiting under one lock, and a poster makes a system call only when the
/// loop sleeps.
const Mailbox = struct {
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    /// Set after every post; the loop sleeps on it.
    posted: std.Io.Event = .unset,
    /// Posted, not yet taken. Guarded by `mutex`.
    events: std.ArrayListUnmanaged(Event) = .empty,
    /// Taken by the loop; `taken.items[next..]` is still to be handled. Only
    /// the loop touches these while it runs.
    taken: std.ArrayListUnmanaged(Event) = .empty,
    next: usize = 0,
    /// Counts the batches taken.
    batch: u64 = 0,
    /// When the next `.tick` is due on the monotonic clock, `never` while
    /// the loop is not running. Guarded by `mutex`. A tick takes the place
    /// in the queue that a timer thread posting at that instant would have
    /// given it: whoever posts first after that instant queues it before its
    /// own event, and the loop's own sleep ends then when nobody posts.
    tick_at: u64 = never,
    /// The first tick passed over since the last one; see `skipTicksUntil`.
    skipped_from: u64 = never,
    /// The distance between two ticks; the loop recomputes it from settings.
    tick_ms: *const std.atomic.Value(u32),

    const never = std.math.maxInt(u64);

    /// False when the event could not be queued (the caller still owns any
    /// memory or connection the event carried).
    fn post(self: *Mailbox, io: std.Io, ev: Event) bool {
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.tick_at != never) self.tickIfDue(monotonicMs(io));
            self.events.append(self.allocator, ev) catch return false;
        }
        self.posted.set(io);
        return true;
    }

    fn tickIfDue(self: *Mailbox, now: u64) void {
        while (now >= self.tick_at) {
            self.tick_at += self.tick_ms.load(.acquire);
            self.skipped_from = never;
            self.events.append(self.allocator, .tick) catch {};
        }
    }

    /// The next taken event, or null when the loop has to `take` again.
    fn pop(self: *Mailbox) ?Event {
        if (self.next == self.taken.items.len) return null;
        defer self.next += 1;
        return self.taken.items[self.next];
    }

    /// Whether something that came in on a connection is still to be handled.
    fn holdsFrameOf(self: *Mailbox, io: std.Io, conn_id: u64) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for ([_][]const Event{ self.taken.items[self.next..], self.events.items }) |waiting| {
            for (waiting) |ev| if (ev == .frame and ev.frame.conn_id == conn_id) return true;
        }
        return false;
    }

    /// Moves everything posted into `taken`; false when nothing was.
    fn take(self: *Mailbox, io: std.Io) bool {
        std.debug.assert(self.next == self.taken.items.len);
        self.taken.clearRetainingCapacity();
        self.next = 0;
        self.batch += 1;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.tick_at != never) self.tickIfDue(monotonicMs(io));
        std.mem.swap(std.ArrayListUnmanaged(Event), &self.events, &self.taken);
        return self.taken.items.len != 0;
    }

    fn setTick(self: *Mailbox, io: std.Io, at: u64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.tick_at = at;
    }

    /// Passes over the ticks before `due`, keeping the later ones where they
    /// were. The first one passed over is kept in `skipped_from`.
    fn skipTicksUntil(self: *Mailbox, io: std.Io, due: u64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (due <= self.tick_at) return;
        self.skipped_from = @min(self.skipped_from, self.tick_at);
        self.tick_at = if (due == never) never else self.gridAt(due);
    }

    /// Takes back what `skipTicksUntil` passed over and has not come yet.
    fn resumeTicks(self: *Mailbox, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.skipped_from == never) return;
        self.tick_at = @min(self.tick_at, self.gridAt(monotonicMs(io)));
        self.skipped_from = never;
    }

    /// The first tick at or after `at`, had none been passed over.
    fn gridAt(self: *Mailbox, at: u64) u64 {
        const tick = self.tick_ms.load(.acquire);
        const late = at -| self.skipped_from;
        return self.skipped_from +| (late / tick + @intFromBool(late % tick != 0)) *| tick;
    }

    /// Sleeps until something is posted or the next tick is due.
    fn wait(self: *Mailbox, io: std.Io) error{Canceled}!Event {
        while (true) {
            if (self.pop()) |ev| return ev;
            // Before the look, so a post after the look ends the sleep.
            self.posted.reset();
            if (self.take(io)) continue;
            // Only the loop moves `tick_at` while `events` is empty.
            const until: std.Io.Timeout = if (self.tick_at == never) .none else .{ .deadline = .{
                .raw = .fromNanoseconds(@as(i96, self.tick_at) * std.time.ns_per_ms),
                .clock = .awake,
            } };
            self.posted.waitTimeout(io, until) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => |e| return e,
            };
        }
    }
};

// ---------------------------------------------------------------------------
// Peer state
// ---------------------------------------------------------------------------

/// One member's runtime state in the loop: the fold knows identity and
/// seniority; this is liveness, connection and heads.
const MemberState = struct {
    /// The address to dial (owned).
    address: []const u8,
    /// The public key last bound to this id (zeros until hello or fold).
    public_key: [32]u8 = @as([32]u8, @splat(0)),
    /// The live connection's id, when connected.
    conn_id: ?u64 = null,
    /// Liveness as this member sees the peer (election.State).
    state: election.State = .lost,
    /// The peer's advertised control head (heartbeat).
    head: slot.Position = .{ .epoch = 0, .seq = 0 },
    last_heard_ms: u64 = 0,
    next_heartbeat_ms: u64 = 0,
    /// When to (re)dial; grows by `backoff_ms` on failures.
    dial_at_ms: u64 = 0,
    /// When it was last dialed.
    dialed_at_ms: u64 = 0,
    /// The current redial delay. Doubles on every failed dial or dropped
    /// connection up to `max_redial_backoff_ms`, and is reset to
    /// `initial_redial_backoff_ms` by `noteConnected` once a connection to
    /// this member is up again.
    backoff_ms: u64 = initial_redial_backoff_ms,
};

/// Upper bound on an advertised address. A real `host:port` needs at most
/// a 253-byte hostname plus ":65535"; the wire allows 65535 bytes, and the
/// surplus only ever reaches a chain entry or an operator's terminal.
const max_address_len = 300;

/// How a live connection was authenticated. Operator and replication
/// messages are refused until hello completes.
const ConnRole = enum { unknown, operator, member };

/// One live connection: a member peer, a CLI client, or a pre-hello
/// connection. `member_id` is set when the hello identifies the peer.
const ConnState = struct {
    conn: net.transport.Conn,
    member_id: ?[16]u8 = null,
    role: ConnRole = .unknown,
    /// True when this member dialed; only then is `hello_ack` accepted.
    outbound: bool = false,
    /// The reader has been shut down and its peer-gone notice will destroy
    /// the conn; no further sends.
    closing: bool = false,
    /// Pages asked for and not here yet. Every request is answered once and in
    /// order, so with none due the next page is the one asked for.
    pages_due: u32 = 0,
    /// Since when nothing has come of them.
    due_since_ms: u64 = 0,
    /// The next journal whose head is to be compared with theirs, null when
    /// all are: the control chain first, then each data journal. Heartbeats
    /// only tell the length of the control chain, and a broadcast missed
    /// around a reconnect shows in nothing until the next one.
    compare: ?usize = null,
    /// Where the entries that its peer forwarded here went: `own_chain`, the
    /// connection to the leader, or `nowhere` once one was dropped.
    forwards_to: ?u64 = null,
};

const nowhere = std.math.maxInt(u64);
const own_chain = nowhere - 1;

/// Looks for the last record of mine that the other chain has too. Up to there
/// the chains are the same and behind it nothing is, so this takes few
/// questions: back in growing strides, then halving what is left.
const Walk = struct {
    /// The number of my last record known to be theirs too, 0 for none.
    shared: usize = 0,
    /// The number of my first record known not to be.
    parted: usize,
    stride: usize = 1,

    fn over(records: usize) Walk {
        return .{ .parted = records + 1 };
    }

    /// The number of the record to ask about, null once `shared` is the last.
    fn at(self: *const Walk) ?usize {
        if (self.parted - self.shared == 1) return null;
        if (self.shared == 0 and self.parted > self.stride) return self.parted - self.stride;
        return self.shared + (self.parted - self.shared) / 2;
    }

    fn note(self: *Walk, same: bool) void {
        const n = self.at().?;
        if (same) self.shared = n else self.parted = n;
        self.stride *|= 2;
    }
};

test "Walk finds the last shared record in few questions" {
    for (0..70) |records| for (0..records + 1) |shared| {
        var walk = Walk.over(records);
        var asked: usize = 0;
        while (walk.at()) |n| : (asked += 1) walk.note(n <= shared);
        try std.testing.expectEqual(shared, walk.shared);
        try std.testing.expect(asked <= 2 * std.math.log2_int(usize, records - shared + 2) + 1);
    };
}

/// What the leader of the part that stays is doing about another chain.
const Talk = struct {
    conn_id: u64,
    /// `look`: do they hold all I hold? Then I only follow.
    /// `seek`: walk back to a record we share. `fetch`: take what I lack.
    step: enum { look, seek, fetch },
    journal_id: [16]u8,
    walk: Walk,
    from: slot.Position = first_position,
    /// The page asked for is on its way.
    asked: bool = false,
    /// Journals still to come.
    rest: std.ArrayListUnmanaged([16]u8) = .empty,
    /// Their control records that my chain lacks. Control chains are short.
    branch: std.ArrayListUnmanaged(u8) = .empty,
    /// The data journals they know.
    theirs: std.AutoArrayHashMapUnmanaged([16]u8, void) = .empty,
};

/// My chain gives way to that of `to`. Nothing here is dropped before that
/// member has said that it holds all of it.
const Yielding = struct {
    to: [16]u8,
    offered_on: ?u64 = null,
    offered_at_ms: u64 = 0,
    offers: u8 = 0,
    /// My chains when I offered them.
    stamp: u64 = 0,
    acked: bool = false,
    /// After the ack: finding the last record we share of each journal.
    journal_id: [16]u8 = undefined,
    walk: Walk = undefined,
    asked_on: ?u64 = null,
    rest: std.ArrayListUnmanaged([16]u8) = .empty,
    cuts: std.ArrayListUnmanaged(store.Store.Cut) = .empty,

    fn deinit(self: *Yielding, allocator: std.mem.Allocator) void {
        self.rest.deinit(allocator);
        self.cuts.deinit(allocator);
    }
};

const first_position: slot.Position = .{ .epoch = 1, .seq = 1 };

/// Who is told once an entry is durable, or that it is not.
const Origin = union(enum) {
    /// A wire client's append: the connection gets the ack.
    client: u64,
    /// An embedded host's append.
    local: *LocalCompletion,
    /// A follower's forward; the broadcast is its answer.
    forward: u64,
};

/// Signature checks done ahead of the fold, for data records that arrived
/// together: a batch of signatures costs far less than as many single ones.
/// A record the batch did not accept is checked again at its turn, which is
/// what names the refusal, and its precedence over the fold's other rules.
const Ahead = struct {
    const max = 64;

    ok: [max]bool = @splat(false),
    /// What `ok` speaks of: the events from `first` up to `end` of one batch
    /// taken from the mailbox.
    batch: u64 = 0,
    first: usize = 0,
    end: usize = 0,
    /// The control chain it was found under. Membership can change with the
    /// chain, and with it whose signatures count.
    control: [32]u8 = @splat(0),
};

/// A write that waits for the ones behind it. One of mine has its number but
/// no signature yet.
const Write = struct { en: entry.Entry, origin: Origin };

// ---------------------------------------------------------------------------
// ClusterNode
// ---------------------------------------------------------------------------

/// The elapsed-time source the cadences read: the failure-detection
/// windows, the heartbeat interval, the redial and seed retries, and the
/// sync-response watchdog. It is a seam for the same reason the transport
/// and the wall clock are: a deterministic harness cannot wait real
/// milliseconds, and a cadence measured against a clock it cannot move is a
/// cadence its scenarios never reach (investigation
/// 2026-08-31-no-writer-heal-window-proved-nothing).
///
/// It carries a context pointer rather than being a bare function, because
/// several nodes in one process each need their own reading - one simulated
/// world drives every member of its cluster off one counter.
pub const ElapsedClock = struct {
    ctx: *anyopaque,
    read_fn: *const fn (*anyopaque, std.Io) u64,

    fn read(self: ElapsedClock, io: std.Io) u64 {
        return self.read_fn(self.ctx, io);
    }
};

/// The default elapsed-time source: the real monotonic clock.
fn monotonicElapsedMs(_: *anyopaque, io: std.Io) u64 {
    return monotonicMs(io);
}

fn monotonicMs(io: std.Io) u64 {
    return @intCast(std.Io.Timestamp.now(io, .awake).toMilliseconds());
}

/// `ElapsedClock` needs a non-null `ctx` even when the reading ignores it.
var monotonic_clock_ctx: u8 = 0;

pub const monotonic_elapsed_clock = ElapsedClock{
    .ctx = &monotonic_clock_ctx,
    .read_fn = monotonicElapsedMs,
};

pub const Options = struct {
    /// The dial side of the transport.
    transport: net.transport.Transport,
    /// The accept side, or null when this member does not listen.
    listener: ?net.transport.Listener = null,
    /// The advertised address (recorded in this member's join).
    address: []const u8 = "",
    /// Allowlist public keys (cluster.admission = allowlist), raw 32 bytes.
    allowlist: []const [32]u8 = &.{},
    /// Additional addresses to dial (config `[[peers]]`), for the joiner
    /// that is not a member of anything yet.
    seed_peers: []const []const u8 = &.{},
    /// Where elapsed time comes from. The real monotonic clock unless a
    /// harness owns it.
    elapsed_clock: ElapsedClock = monotonic_elapsed_clock,
};

pub const ClusterNode = struct {
    /// What a leader-authored control entry returns: the id and the slot,
    /// shared by authorControl and authorControlFold so callers can branch
    /// on which chain the entry went to without two anonymous types.
    const Authored = struct {
        id: entry.Id,
        sl: slot.Slot,
    };

    allocator: std.mem.Allocator,
    io: std.Io,
    node: *journal.Node,
    options: Options,

    mailbox: Mailbox,
    group: std.Io.Group = .init,

    /// conn_id -> live connection.
    conns: std.AutoHashMapUnmanaged(u64, ConnState) = .empty,
    /// member_id -> runtime state.
    members: std.AutoHashMapUnmanaged([16]u8, MemberState) = .empty,
    /// CLI clients awaiting their entry's slot: entry id -> conn_id.
    pending_clients: std.AutoHashMapUnmanaged(entry.ScopedId, u64) = .empty,
    /// Embedded hosts awaiting their entry's slot (PRD 0005): entry id ->
    /// the completion the host's thread is blocked on.
    pending_locals: std.AutoHashMapUnmanaged(entry.ScopedId, *LocalCompletion) = .empty,
    /// The next position to request per journal during backfill.
    sync_cursors: std.AutoHashMapUnmanaged([16]u8, slot.Position) = .empty,
    /// Whether a sync request is in flight (one at a time).
    sync_in_flight: bool = false,
    /// When the in-flight sync was sent, for the response watchdog: a
    /// dropped response used to strand the member's catch-up forever, since
    /// requestSync is a silent no-op while the flag is set (bug
    /// 2026-08-30-sync-in-flight-stuck).
    sync_started_at_ms: u64 = 0,
    /// Where the last page came from and what it was of, when it was full and
    /// brought something: more lies behind it, and the loop asks for that at
    /// once. The first and the last request of a journal's backfill still wait
    /// for a tick.
    more_behind: ?struct { conn_id: u64, journal_id: [16]u8 } = null,
    /// Whether this member is backfilling (never leader-eligible). Atomic
    /// because the suite's waits observe it from the test thread while the
    /// node loop writes it, and a plain `bool` made that a data race - UB,
    /// however benign it looks on a given target (bug
    /// 2026-08-28-sweep3-test-waits-cross-thread-race). The loop is the only
    /// writer and nothing is ordered against it, so `monotonic` is enough;
    /// read and write it through `isSyncing`/`setSyncing`.
    syncing: std.atomic.Value(bool) = .init(false),

    next_conn_id: u64 = 1,
    /// The tick interval, recomputed from settings; read by whoever posts.
    tick_ms: std.atomic.Value(u32) = std.atomic.Value(u32).init(100),
    /// Set by `stop`; the loop exits on the next event once it is set.
    stopped: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// It was an error that stopped the loop, not a request.
    failed: std.atomic.Value(bool) = .init(false),
    /// Set by the loop task itself when it returns. `waitForStop` waits for
    /// this — not `stopped` — before cancelling the group: a cancel must
    /// never land while the loop is mid-event (it runs the store and the
    /// fold), or an in-flight compaction would abort with the journal's
    /// segments half-swapped. The loop drains the `.stop` event first, then
    /// the remaining tasks (accept, readers, dials) are cancelled.
    loop_exited: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Set right after `loop_exited`, for `waitForStop` to sleep on.
    exited: std.Io.Event = .unset,
    /// Set once every task has started.
    running: std.Io.Event = .unset,

    /// My own next author_seq per journal, counting entries I built but
    /// that have not slotted yet (the fold only advances when they do).
    my_seq: std.AutoHashMapUnmanaged([16]u8, u64) = .empty,

    /// Settling a split: see `onDivergence`.
    talk: ?Talk = null,
    /// Connections whose `merge_offer` waits until `talk` is over.
    offers: std.ArrayListUnmanaged(u64) = .empty,
    yielding: ?Yielding = null,
    /// Whom to backfill from, after giving way or falling in behind.
    follow: ?[16]u8 = null,
    /// My chain is cut back, and what was cut off set aside, until all of it
    /// has come back with the chain of `follow`.
    aside: bool = false,
    /// The leader's connection, and its term, that all my heads have been
    /// compared on. Only then do my writes go out there (`forwardConn`).
    settled: ?struct { conn_id: u64, epoch: u64 } = null,
    /// Whether the queue may hold writes of mine that are not slotted. As the
    /// leader this member slots them before any new one: the fold takes an
    /// author's entries in their order only.
    backlog: bool = true,
    /// Where everything in the queue has been forwarded to.
    forwarded_on: ?u64 = null,
    /// When heartbeats were last looked after.
    beaten_at_ms: u64 = 0,
    /// The page on its way was asked for from my own head on, to compare them.
    asked_head: bool = false,
    /// Where that page was asked to start.
    asked_from: slot.Position = .{ .epoch = 0, .seq = 0 },
    /// The journal of which whoever I backfill from has just shown the record
    /// at my head, so that the next page can start behind it.
    behind_head: ?[16]u8 = null,
    /// Control `leave` entries deferred by `slotBranch`: a re-slotted
    /// leave removes its target from the member table, and a data branch
    /// whose author it removes would then fail applyData's author lookup —
    /// so the leaves re-slot only after every data branch has folded (bug
    /// 2026-08-29-merge-data-reslot-refusals). The entries own their
    /// payloads.
    merge_pending_leaves: std.ArrayListUnmanaged(entry.Entry) = .empty,

    /// Seed addresses not yet connected to any member, with the next
    /// retry time (the admitter may not be listening when a joiner starts).
    seed_retry: std.StringHashMapUnmanaged(u64) = .empty,

    /// The checkpoint cadence (PRD 0002 phase 4): when the leader may next
    /// checkpoint each data journal, and the head it last scanned (the
    /// pending-bytes early trigger rescans only when data arrived).
    next_checkpoint_ms: std.AutoHashMapUnmanaged([16]u8, u64) = .empty,
    last_scan_head: std.AutoHashMapUnmanaged([16]u8, slot.Position) = .empty,

    /// What the chains looked like when the fold refused all that is left in
    /// the queue (`slotQueuedEntries`).
    refused_at: ?u64 = null,
    /// Whether anything has happened since the last tick that a tick could
    /// act on, other than time passing (`nextTick`).
    stirred: bool = true,
    /// Set by the running loop, which ends every group it opens. Whoever
    /// drives the handlers directly gets each write handled on its own.
    grouping: bool = false,
    /// Data entries that this leader has to slot, or this follower to queue
    /// and forward, in the order they arrived: all for one journal, and all
    /// mine or all forwarded to me. Nothing about them has left this member,
    /// and nothing that arrived after them has been handled (`commit`).
    writes: std.ArrayListUnmanaged(Write) = .empty,
    writes_bytes: u64 = 0,
    /// Entries of mine that are slotted here and answered, but that the queue
    /// file still holds.
    trims: std.ArrayListUnmanaged(entry.ScopedId) = .empty,
    /// Holds what `writes` points to. Emptied when that is, by the commit that
    /// no other commit is waiting on.
    staging: std.heap.ArenaAllocator,
    committing: bool = false,
    ahead: Ahead = .{},
    /// Whether `ahead` vouches for the broadcast being handled.
    slot_checked: bool = false,

    // -- lifecycle -----------------------------------------------------------

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        node: *journal.Node,
        options: Options,
    ) !*ClusterNode {
        const self = try allocator.create(ClusterNode);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .node = node,
            .options = options,
            .mailbox = .{ .allocator = allocator, .tick_ms = &self.tick_ms },
            .staging = .init(allocator),
        };
        // `deinit` is the only thing that frees the maps these two build
        // (the members table with its duped addresses, `my_seq`, and the
        // seed-retry keys `syncMembersFromFold` can schedule), so a failure
        // here has to run it rather than just destroying the struct.
        errdefer self.deinit();
        try self.syncMembersFromFold();
        try self.resetMySeq();
        // A member with no chain is a joiner: it syncs before it may lead.
        self.setSyncing(node.control.head == null);
        return self;
    }

    pub fn deinit(self: *ClusterNode) void {
        var it = self.conns.valueIterator();
        while (it.next()) |cs| cs.conn.close(self.io);
        self.conns.deinit(self.allocator);
        var mit = self.members.valueIterator();
        while (mit.next()) |ms| self.allocator.free(ms.address);
        self.members.deinit(self.allocator);
        self.pending_clients.deinit(self.allocator);
        // A host thread can post after the loop has exited; nothing else
        // will ever answer it.
        self.releaseLocalWaiters();
        self.pending_locals.deinit(self.allocator);
        self.sync_cursors.deinit(self.allocator);
        self.my_seq.deinit(self.allocator);
        self.endTalk();
        self.offers.deinit(self.allocator);
        if (self.yielding) |*y| y.deinit(self.allocator);
        for (self.merge_pending_leaves.items) |en| self.allocator.free(en.payload);
        self.merge_pending_leaves.deinit(self.allocator);
        var sit = self.seed_retry.keyIterator();
        while (sit.next()) |addr| self.allocator.free(addr.*);
        self.seed_retry.deinit(self.allocator);
        self.writes.deinit(self.allocator);
        self.trims.deinit(self.allocator);
        self.staging.deinit();
        self.next_checkpoint_ms.deinit(self.allocator);
        self.last_scan_head.deinit(self.allocator);
        // Events the loop never processed (it exited on stop while readers
        // and dials were still posting) own their payloads: frame bodies,
        // accepted connections, and dial-failure addresses.
        const mb = &self.mailbox;
        for ([_][]const Event{ mb.taken.items[mb.next..], mb.events.items }) |left| {
            for (left) |ev| switch (ev) {
                .frame => |f| self.allocator.free(f.body),
                .conn_ready => |ready| ready.conn.close(self.io),
                .dial_failed => |address| self.allocator.free(address),
                else => {},
            };
        }
        mb.taken.deinit(self.allocator);
        mb.events.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Starts the node. If workers cannot start, the node enters its stopped
    /// state. Use `startChecked` to receive the startup error directly.
    pub fn start(self: *ClusterNode) void {
        self.startChecked() catch return;
    }

    /// A long-lived task must never run inline on its caller. `Group.async`
    /// is allowed to do that whenever the default CPU-based budget runs out.
    /// Start the loop last so it never dials peers during partial startup.
    pub fn startChecked(self: *ClusterNode) std.Io.ConcurrentError!void {
        errdefer {
            self.stopped.store(true, .release);
            self.group.cancel(self.io);
            self.releaseLocalWaiters();
            self.noteExited();
        }
        // Starting has always taken a worker besides the loop and the accept
        // side, and has refused on an `Io` with none to spare. It still does,
        // but nothing keeps that worker: it goes back to the pool, where the
        // first connection's reader finds it.
        try self.group.concurrent(self.io, spareMain, .{self});
        if (self.options.listener) |*l| {
            try self.group.concurrent(self.io, acceptMain, .{ self, l });
        }
        try self.group.concurrent(self.io, loopMain, .{self});
        self.running.set(self.io);
    }

    fn spareMain(self: *ClusterNode) error{Canceled}!void {
        try self.running.wait(self.io);
    }

    // -- the simulator seam (OQ 27's second half) ----------------------------
    //
    // `sim.LoopWorld` drives this loop deterministically: no `start()`, so
    // no loop task, no reader task and no sockets. It owns
    // the wire, connectivity and liveness, and needs exactly these eight
    // entry points to do it. They are `pub` only because the simulator is
    // another module; each is a thin call onto the same handler the running
    // loop uses, so a scenario exercises the shipped state machine and not
    // a copy of it.
    //
    // Nothing outside `src/sim/` may call these: they assume the caller is
    // the only thread touching this node.

    /// Registers a connection the world made, in place of a dial or an
    /// accept, and returns its id. Unlike `onConnReady` it spawns no reader
    /// - the world delivers frames itself.
    pub fn simRegisterConn(self: *ClusterNode, conn: transport.Conn, outbound: bool) !u64 {
        const conn_id = self.next_conn_id;
        self.next_conn_id += 1;
        try self.conns.put(self.allocator, conn_id, .{ .conn = conn, .outbound = outbound });
        return conn_id;
    }

    /// Sends this member's `hello`, the first frame of a dial.
    pub fn simSendHello(self: *ClusterNode, conn_id: u64) !void {
        const hello = try self.buildHello();
        defer self.allocator.free(hello);
        const cs = self.conns.get(conn_id) orelse return error.NoConn;
        try cs.conn.send(self.io, hello);
    }

    /// Delivers one frame, exactly as the loop does for a `.frame` event.
    pub fn simDeliver(self: *ClusterNode, conn_id: u64, body: []const u8) void {
        self.takeFrame(conn_id, body);
    }

    /// One periodic pass: heartbeats, failure detection, election, the
    /// checkpoint cadence, backfill.
    pub fn simTick(self: *ClusterNode) !void {
        try self.onTick();
    }

    /// Clears every pending redial. The world owns connectivity, so
    /// `onTick` must never reach `spawnDial` - a dial would spawn a task
    /// and take the run off the driving thread.
    pub fn simClearRedials(self: *ClusterNode) void {
        var it = self.members.valueIterator();
        while (it.next()) |ms| ms.dial_at_ms = 0;
        var sit = self.seed_retry.valueIterator();
        while (sit.next()) |at| at.* = std.math.maxInt(u64);
    }

    /// The failure detector's verdict on `member_id`: whether this member
    /// currently regards it as lost. A harness that drives the suspect
    /// window off its own clock needs to read the answer, and a member the
    /// table does not hold is not reachable either.
    pub fn simPeerLost(self: *ClusterNode, member_id: [16]u8) bool {
        const ms = self.members.get(member_id) orelse return true;
        return ms.state == .lost;
    }

    /// Whether the loop has shut this connection down and is waiting for
    /// the reader's peer-gone notice to destroy it.
    pub fn simConnClosing(self: *ClusterNode, conn_id: u64) bool {
        const cs = self.conns.get(conn_id) orelse return false;
        return cs.closing;
    }

    /// The reader's peer-gone notice, which is what destroys a connection.
    pub fn simPeerGone(self: *ClusterNode, conn_id: u64) void {
        self.onPeerGone(conn_id);
    }

    /// A cluster-scoped settings change, the write `coppiz settings set`
    /// makes. The ack goes out on `conn_id` like any other.
    pub fn simSettings(self: *ClusterNode, conn_id: u64, changes: []const u8) !void {
        try self.onSettings(conn_id, .{ .journal = "__cluster__", .changes = changes });
    }

    /// Says on stderr what this member is waiting for.
    pub fn simExplain(self: *ClusterNode) void {
        std.debug.print("me {x} leader {x} syncing {} talk {any} offers {d} yielding {any}", .{
            self.node.member_id[0..2],
            self.node.control.epoch.?.leader[0..2],
            self.isSyncing(),
            if (self.talk) |*t| t.step else null,
            self.offers.items.len,
            if (self.yielding) |*y| y.acked else null,
        });
        var it = self.members.iterator();
        while (it.next()) |kv| std.debug.print(" | {x} {s} conn {any} head {any}", .{
            kv.key_ptr[0..2],
            @tagName(kv.value_ptr.state),
            kv.value_ptr.conn_id,
            kv.value_ptr.head,
        });
        std.debug.print("\n  queue {d} follow {any} aside {} asked {} settled {any}\n", .{
            self.node.queue.queued_bytes,
            self.follow,
            self.aside,
            self.sync_in_flight,
            self.settled,
        });
    }

    /// What the running loop does around a burst of events: handle writes in
    /// groups from here on, and end the open one. `on` is false for the end
    /// alone.
    pub fn simGroup(self: *ClusterNode, on: bool) void {
        if (on) self.grouping = true;
        self.commit();
        self.trim();
    }

    /// Backdates the last heartbeat heard from `member_id`, which is what a
    /// severed link does. It reaches the suspect branch on the next tick
    /// whatever the clock says, so a scenario that only needs a member gone
    /// does not have to advance `options.elapsed_clock` past
    /// `cluster.suspect_after_ms` first.
    pub fn simExpireHeartbeat(self: *ClusterNode, member_id: [16]u8) void {
        const ms = self.members.getPtr(member_id) orelse return;
        ms.last_heard_ms = 1;
    }

    /// Requests a clean shutdown: the loop exits on the next event.
    pub fn stop(self: *ClusterNode) void {
        self.stopped.store(true, .release);
        _ = self.mailbox.post(self.io, .stop);
    }

    /// Blocks until the loop has exited, then cancels the remaining tasks
    /// (accept, readers, dials). Must be called from a task that is
    /// not part of the node's group — the CLI's main, a test.
    pub fn waitForStop(self: *ClusterNode) void {
        self.exited.wait(self.io) catch return;
        self.group.cancel(self.io);
        self.group.await(self.io) catch {};
    }

    fn noteExited(self: *ClusterNode) void {
        self.loop_exited.store(true, .release);
        self.exited.set(self.io);
    }

    /// Cancels every task (the loop, readers, dials).
    pub fn cancel(self: *ClusterNode) void {
        self.group.cancel(self.io);
    }

    /// The embedded-host write path (PRD 0005): appends as this member from
    /// the host's own thread, and blocks until the entry's slot folds back
    /// — the same write path as a wire client's append (queue durably, then
    /// the leader slots, or the follower forwards), so the entry replicates
    /// like any other. The caller's thread never touches the folds or the
    /// store: the loop owns every mutation, and this posts an event for it.
    /// `journal` and `payload` must stay alive for the call (the caller is
    /// blocked, so its own slices do). Returns the entry id, or `Refused`
    /// when the loop rejected the append (unknown journal, too large, full
    /// queue); a `write.ack = local` variant that returns on the durable
    /// queue instead of the slot is open question 3.
    pub fn localAppend(
        self: *ClusterNode,
        io: std.Io,
        journal_name: []const u8,
        payload: []const u8,
        ttl_ms: u64,
    ) !entry.Id {
        if (self.stopped.load(.acquire)) return error.Canceled;
        var completion = LocalCompletion{};
        if (!self.mailbox.post(io, .{ .local_append = .{
            .journal = journal_name,
            .payload = payload,
            .ttl_ms = ttl_ms,
            .completion = &completion,
        } })) {
            completeLocal(&completion, io, undefined, "mailbox_full");
        }
        completion.sem.wait(io) catch return error.Canceled;
        if (std.mem.eql(u8, completion.refusal, shutdown_refusal)) return error.Canceled;
        if (completion.refusal.len > 0) return error.Refused;
        return completion.id;
    }

    /// The embedded-host read path (PRD 0005): reads `[from, to]` of a
    /// journal from the host's own thread, and blocks until the loop has
    /// copied the range — the same read path a wire client's `read` takes,
    /// so a host thread never touches the folds while the loop runs. The
    /// loop runs the range over its own state (atomic with respect to its
    /// own mutations), copies every visible record into the completion, and
    /// the caller's thread replays `on_entry` over the copies. The whole
    /// range is buffered in memory; a host that wants to stream a large
    /// journal page by page still reads through the wire client.
    pub fn localReadRange(
        self: *ClusterNode,
        io: std.Io,
        journal_id: [16]u8,
        from: ?slot.Position,
        to: ?slot.Position,
        include_stale: bool,
        include_expired: bool,
        ctx: anytype,
        comptime on_entry: fn (@TypeOf(ctx), *const slot.Slot, ?*const entry.Entry) anyerror!void,
    ) !void {
        if (self.stopped.load(.acquire)) return error.Canceled;
        var completion = LocalReadCompletion{ .allocator = self.allocator };
        // Armed before the wait, not after it: the wait's own cancellation
        // path returns, and by then the loop may already have copied the
        // whole range in (bug 2026-08-31-local-read-cancel-leak).
        defer deinitLocalRead(&completion, self.allocator);
        if (!self.mailbox.post(io, .{ .local_read = .{
            .journal_id = journal_id,
            .from = from,
            .to = to,
            .include_stale = include_stale,
            .include_expired = include_expired,
            .completion = &completion,
        } })) {
            completion.err = error.MailboxFull;
        } else {
            completion.sem.wait(io) catch return error.Canceled;
        }
        if (completion.err) |err| return err;
        for (completion.records.items) |*rec| {
            try on_entry(ctx, &rec.slot, if (rec.entry) |*en| en else null);
        }
    }

    // -- bootstrap helpers ---------------------------------------------------

    /// Reconciles the members map with the fold (new joins appear, addresses
    /// move); never removes — a left member's entry just goes stale.
    fn syncMembersFromFold(self: *ClusterNode) !void {
        for (self.node.control.members.items) |member| {
            if (std.mem.eql(u8, &member.id, &self.node.member_id)) continue;
            if (self.members.getPtr(member.id)) |ms| {
                ms.public_key = member.public_key;
                // The runtime address (learned from the peer's hello) wins;
                // the fold's address is authoritative only when it names
                // something — the founder's genesis records none.
                if (member.address.len > 0 and !std.mem.eql(u8, ms.address, member.address)) {
                    const updated = try self.allocator.dupe(u8, member.address);
                    self.allocator.free(ms.address);
                    ms.address = updated;
                }
            } else {
                var ms = MemberState{
                    .address = try self.allocator.dupe(u8, member.address),
                    .public_key = member.public_key,
                };
                // A member learned from the fold after startup must be
                // dialed too — the tick's dial branch requires a non-zero
                // dial_at_ms, so schedule the first dial now (bug
                // 2026-08-28-sweep3-fold-members-never-dialed).
                if (self.shouldDial(member.id)) {
                    ms.dial_at_ms = self.elapsedMs() + ms.backoff_ms;
                }
                try self.members.put(self.allocator, member.id, ms);
            }
        }
    }

    /// My next number is past every entry of mine in the queue. It never goes
    /// back: an entry that was cut from my chain keeps its number.
    fn resetMySeq(self: *ClusterNode) !void {
        const Ctx = struct { self: *ClusterNode };
        var ctx = Ctx{ .self = self };
        try self.node.queue.scan(&ctx, struct {
            fn cb(c: *Ctx, en: *const entry.Entry) anyerror!void {
                if (!std.mem.eql(u8, &en.author, &c.self.node.member_id)) return;
                const current = c.self.my_seq.get(en.journal) orelse 0;
                if (en.author_seq >= current) {
                    try c.self.my_seq.put(c.self.allocator, en.journal, en.author_seq + 1);
                }
            }
        }.cb);
        try self.reforwardQueue();
    }

    /// Re-sends the queued entries to the current leader, or slots them
    /// locally when this member is the leader (a crash or failover may
    /// have left them queued; already-slotted ids are trimmed).
    fn reforwardQueue(self: *ClusterNode) !void {
        if (self.aside) return; // nothing leaves the queue until that is settled
        if (self.isLeader()) self.backlog = false;
        // The common reconnect case is an empty queue; a scan reads the whole
        // file, so skip it entirely then.
        if (self.node.queue.queued_bytes == 0) return;
        const Ctx = struct {
            self: *ClusterNode,
            pending: *std.ArrayListUnmanaged(entry.Entry),
        };
        var pending = std.ArrayListUnmanaged(entry.Entry).empty;
        defer {
            for (pending.items) |en| self.allocator.free(en.payload);
            pending.deinit(self.allocator);
        }
        var ctx = Ctx{ .self = self, .pending = &pending };
        try self.node.queue.scan(&ctx, struct {
            fn cb(
                c: *Ctx,
                en: *const entry.Entry,
            ) anyerror!void {
                // The scan's buffer dies with the call; keep the payload.
                var copy = en.*;
                copy.payload = try c.self.allocator.dupe(u8, en.payload);
                try c.pending.append(c.self.allocator, copy);
            }
        }.cb);
        queue.sortBySeq(pending.items); // an open may have put back an earlier one
        var erased = try self.erasedAmong(pending.items);
        defer erased.deinit(self.allocator);
        // As the leader every entry is slotted here, so the queue is dropped
        // as a whole at the end instead of being rewritten for each. A crash
        // before that finds slotted entries in it, which are skipped.
        const leads = self.isLeader();
        const to = if (leads) null else self.forwardConn();
        var sent = to != null;
        self.node.keep_queued = leads;
        defer self.node.keep_queued = false;
        var refused = false;
        for (pending.items) |en| {
            if (self.entryKnown(en.journal, en.id()) or
                erased.get(entry.entryHash(&en)) == true or
                try self.passedOver(&en))
            {
                try self.keepErasedSeq(en.journal);
                // The slot landed while this member was backfilling or
                // merging, so `onSlot` never ran for it: whoever is waiting
                // on this entry is resolved here, before the queue drops it
                // (bug 2026-08-28-localappend-completion-lost).
                self.completePendingFor(&en);
                if (!leads) self.node.queue.remove(en.journal, en.id()) catch {};
                continue;
            }
            // Another member's, from a record this one could not fold. Its author
            // went on without it, and offering it for ever would only close the
            // connection each time.
            if (!std.mem.eql(u8, &en.author, &self.node.member_id)) {
                const fold = self.foldFor(en.journal) orelse continue;
                const last = if (fold.authors.get(en.author)) |a| a.last_seq else 0;
                if (last >= en.author_seq) {
                    refused = true;
                    continue;
                }
            }
            if (leads) {
                _ = self.slotAndBroadcast(&en, false) catch |err| {
                    refused = true;
                    // Not a verdict on this entry: it is tried again, and those
                    // behind it wait, or it would never be slotted.
                    if (mayPass(err)) {
                        self.backlog = true;
                        self.refused_at = null;
                    }
                    // The embedded host's completion and the wire client's
                    // ack are resolved on both outcomes, with the refusal on
                    // the error path — otherwise the host hangs (bug
                    // 2026-08-29-reforward-queue-loses-local-completion).
                    self.refusePending(en.scopedId(), clientRefusalName(err));
                    if (self.backlog) break;
                    continue;
                };
                self.completePendingFor(&en);
            } else if (sent) {
                // Not past one that could not be sent.
                self.sendForward(&en) catch {
                    sent = false;
                };
            }
        }
        if (sent) self.forwarded_on = to;
        if (!leads) return;
        if (!refused) return self.node.queue.clear();
        var slotted = std.ArrayListUnmanaged(entry.ScopedId).empty;
        defer slotted.deinit(self.allocator);
        for (pending.items) |en| {
            if (!self.entryKnown(en.journal, en.id())) continue;
            try slotted.append(self.allocator, en.scopedId());
        }
        self.node.queue.exchange(slotted.items, &.{}) catch {};
    }

    /// Before the last trace of an entry of mine goes: its number stays taken if
    /// my chain does not show it, because the entry was erased elsewhere.
    fn keepErasedSeq(self: *ClusterNode, journal_id: [16]u8) !void {
        const fold = self.foldFor(journal_id) orelse return;
        const last = self.nextAuthorSeq(journal_id) - 1;
        const shown = if (fold.authors.get(self.node.member_id)) |a| a.last_seq else 0;
        if (last > shown) try self.node.store.keepLastSeq(journal_id, last);
    }

    /// Whether a queued entry is one that was slotted on another branch, and
    /// expired and was erased there before the branch was merged: later ones of
    /// mine are in the chain, and nothing is left of this one.
    fn passedOver(self: *ClusterNode, en: *const entry.Entry) !bool {
        const fold = self.foldFor(en.journal) orelse return false;
        const mine = fold.authors.get(en.author) orelse return false;
        return en.author_seq < mine.last_seq and try self.mayBeErased(en.author_ts_ms, en);
    }

    /// Which of these entries were slotted, and erased by a checkpoint before
    /// this member got to see the slot. The slot is all that is left, and names
    /// the entry by its hash only.
    fn erasedAmong(
        self: *ClusterNode,
        entries: []const entry.Entry,
    ) !std.AutoHashMapUnmanaged([32]u8, bool) {
        const Found = std.AutoHashMapUnmanaged([32]u8, bool);
        var found: Found = .empty;
        errdefer found.deinit(self.allocator);
        var journals: std.AutoArrayHashMapUnmanaged([16]u8, void) = .empty;
        defer journals.deinit(self.allocator);
        for (entries) |*en| {
            const fold = self.foldFor(en.journal) orelse continue;
            if (!fold.erased or self.entryKnown(en.journal, en.id())) continue;
            try found.put(self.allocator, entry.entryHash(en), false);
            try journals.put(self.allocator, en.journal, {});
        }
        for (journals.keys()) |jid| {
            try self.node.store.streamFrom(jid, first_position, &found, struct {
                fn cb(
                    f: *Found,
                    sl: *const slot.Slot,
                    en: ?*const entry.Entry,
                ) anyerror!void {
                    if (en == null) if (f.getPtr(sl.entry_hash)) |there| {
                        there.* = true;
                    };
                }
            }.cb);
        }
        return found;
    }

    fn foldFor(self: *ClusterNode, journal_id: [16]u8) ?*chain.FoldState {
        if (std.mem.eql(u8, &journal_id, &self.node.control.journal_id)) {
            return &self.node.control;
        }
        const journal_state = self.node.journals.get(journal_id) orelse return null;
        return &journal_state.fold;
    }

    /// My next author_seq for a journal: the fold's floor, raised by any
    /// entries I have built that are not slotted yet.
    fn nextAuthorSeq(self: *ClusterNode, journal_id: [16]u8) u64 {
        const fold = self.foldFor(journal_id) orelse return 1;
        const floor = self.node.nextAuthorSeq(fold);
        const mine = self.my_seq.get(journal_id) orelse 1;
        return @max(floor, mine);
    }

    fn noteBuilt(self: *ClusterNode, journal_id: [16]u8, seq: u64) !void {
        try self.my_seq.put(self.allocator, journal_id, seq + 1);
    }

    // -- tasks ---------------------------------------------------------------

    fn loopMain(self: *ClusterNode) error{Canceled}!void {
        // Order matters: release the parked hosts *before* `waitForStop`
        // can return, so a caller that has been told the loop is down knows
        // no host thread is still waiting on it.
        defer self.noteExited();
        defer self.releaseLocalWaiters();
        // The others will be told that this member holds what it has.
        self.node.store.syncHeads() catch {
            self.node.store.broken = true;
        };
        self.mailbox.setTick(self.io, monotonicMs(self.io) + self.tick_ms.load(.acquire));
        self.bootstrapDial();
        self.grouping = true;
        var skipping = false;
        while (true) {
            // Not one event more: the next start finds out what the files hold.
            if (self.node.store.broken) {
                self.commit(); // which refuses whatever still waits
                return self.fatal();
            }
            if (skipping and self.stirred) {
                skipping = false;
                self.mailbox.resumeTicks(self.io);
            }
            const ev = self.mailbox.pop() orelse ev: {
                if (self.mailbox.take(self.io)) continue;
                // Nobody else is waiting to join the group.
                self.commit();
                self.trim();
                if (self.node.store.broken) continue;
                break :ev self.mailbox.wait(self.io) catch return;
            };
            if (!staysInGroup(ev)) {
                self.commit();
                self.trim();
            }
            switch (ev) {
                .stop => return,
                .tick => {
                    self.onTick() catch self.fatal();
                    // A harness's clock says nothing about when to wake up.
                    skipping = self.options.elapsed_clock.read_fn == monotonicElapsedMs;
                    if (skipping) if (self.nextTick()) |due| {
                        self.mailbox.skipTicksUntil(self.io, due);
                    };
                },
                .local_append => |a| self.onLocalAppend(a),
                .local_read => |r| self.onLocalRead(r),
                .conn_ready => |ready| self.onConnReady(
                    ready.conn,
                    ready.outbound,
                ) catch self.fatal(),
                .frame => |f| {
                    defer self.allocator.free(f.body);
                    self.slot_checked = self.checkedAhead(f);
                    defer self.slot_checked = false;
                    self.takeFrame(f.conn_id, f.body);
                },
                .peer_gone => |conn_id| self.onPeerGone(conn_id),
                .dial_failed => |address| {
                    self.onDialFailed(address);
                    self.allocator.free(address);
                },
            }
        }
    }

    /// Whether the signatures of a broadcast are known to hold. Checks those
    /// of the ones waiting behind it as well.
    fn checkedAhead(self: *ClusterNode, f: Frame) bool {
        if (f.body.len < 2 or f.body[1] != @backingInt(message.Kind.slot)) return false;
        const mb = &self.mailbox;
        const at = mb.next - 1; // `f` is what `pop` returned last
        const a = &self.ahead;
        const control = &self.node.control.head_slot_hash;
        if (a.batch != mb.batch or at >= a.end or !std.mem.eql(u8, &a.control, control)) {
            a.* = .{ .batch = mb.batch, .first = at, .control = control.* };
            a.end = @min(at + Ahead.max, mb.taken.items.len);
            if (a.end - at < 2) return false; // one alone is no batch
            var records: [Ahead.max]segment.Record = undefined;
            var index: [Ahead.max]usize = undefined;
            var n: usize = 0;
            for (mb.taken.items[at..a.end], 0..) |ev, i| {
                if (ev != .frame) continue;
                records[n] = self.aheadRecord(ev.frame) orelse continue;
                index[n] = i;
                n += 1;
            }
            if (n < 2) return false;
            var ok: [Ahead.max]bool = @splat(false);
            chain.FoldState.verifyAhead(&self.node.control, records[0..n], ok[0..n]);
            for (index[0..n], ok[0..n]) |i, good| a.ok[i] = good;
        }
        return a.ok[at - a.first];
    }

    /// The record in a member's broadcast that a data journal would fold.
    fn aheadRecord(self: *ClusterNode, f: Frame) ?segment.Record {
        if (f.body.len < slot_record_at) return null;
        if (f.body[1] != @backingInt(message.Kind.slot)) return null;
        if (f.body[2] != 0) return null; // re-slotted
        const cs = self.conns.getPtr(f.conn_id) orelse return null;
        if (cs.role != .member) return null;
        const bytes = f.body[slot_record_at..];
        const rec = segment.decodeRecord(bytes) catch return null;
        const en = if (rec.entry) |*e| e else return null;
        return if (rec.next_offset == bytes.len and en.kind == .data) rec else null;
    }

    /// Whether handling `ev` may leave a group open. Everything else reads or
    /// changes state that a group must not be pending under.
    fn staysInGroup(ev: Event) bool {
        return switch (ev) {
            .local_append => true,
            .frame => |f| f.body.len > 1 and switch (f.body[1]) {
                @backingInt(message.Kind.append),
                @backingInt(message.Kind.checked_append),
                @backingInt(message.Kind.forward),
                @backingInt(message.Kind.slot),
                => true,
                else => false,
            },
            else => false,
        };
    }

    /// Fatal errors stop the loop; `waitForStop` (the CLI's serve) only
    /// unblocks once `stopped` is set, so this must go through `stop`.
    fn fatal(self: *ClusterNode) void {
        self.failed.store(true, .release);
        self.stop();
    }

    /// Wakes every host thread parked on this loop.
    ///
    /// `localAppend` and `localReadRange` block on their completion's
    /// semaphore with no timeout and no deadline, so a completion the loop
    /// never posts is a host thread that never wakes and a process that
    /// cannot exit. Two places hold one:
    ///
    /// - `pending_locals`, for an append the loop accepted but whose slot
    ///   has not folded back - a follower with no reachable leader, a
    ///   member still backfilling, a member mid-merge. `deinit` freed the
    ///   map without posting anything.
    /// - the mailbox, for an event a host posted that the loop never
    ///   reached. `deinit`'s drain handles the three variants that own
    ///   memory or a connection and let `.local_append`/`.local_read` fall
    ///   through its `else` arm.
    ///
    /// (bug 2026-08-30-shutdown-strands-local-completions)
    ///
    /// Called once the loop has exited, from `loopMain`'s own defer and
    /// again from `deinit` - the second covers a host thread that posted
    /// while shutdown was already in progress. Removing mailbox events
    /// without touching the semaphore is safe only because nothing waits on
    /// it again after the loop returns.
    fn releaseLocalWaiters(self: *ClusterNode) void {
        var it = self.pending_locals.valueIterator();
        while (it.next()) |completion| {
            completeLocal(completion.*, self.io, undefined, shutdown_refusal);
        }
        self.pending_locals.clearRetainingCapacity();

        const mb = &self.mailbox;
        mb.mutex.lockUncancelable(self.io);
        defer mb.mutex.unlock(self.io);
        mb.tick_at = Mailbox.never;
        for ([_]*std.ArrayListUnmanaged(Event){ &mb.taken, &mb.events }) |list| {
            const from = if (list == &mb.taken) mb.next else 0;
            var kept = from;
            for (list.items[from..]) |ev| switch (ev) {
                .local_append => |a| {
                    completeLocal(a.completion, self.io, undefined, shutdown_refusal);
                },
                .local_read => |r| {
                    r.completion.err = error.Canceled;
                    r.completion.sem.post(self.io);
                },
                else => {
                    list.items[kept] = ev;
                    kept += 1;
                },
            };
            list.shrinkRetainingCapacity(kept);
        }
    }

    /// Tells the loop a dial died so it can back off and retry. `address`
    /// is borrowed; the event owns a copy.
    fn noteDialFailed(self: *ClusterNode, address: []const u8) void {
        const owned = self.allocator.dupe(u8, address) catch return;
        if (!self.mailbox.post(self.io, .{ .dial_failed = owned })) {
            self.allocator.free(owned);
        }
    }

    fn bootstrapDial(self: *ClusterNode) void {
        for (self.options.seed_peers) |address| {
            self.spawnDial(self.allocator.dupe(u8, address) catch return);
            // Retry until a peer at this address is connected; a fresh
            // joiner may start before the admitter is listening.
            //
            // `put` keeps the key the map already holds, so a config that
            // names the same seed twice handed the second dupe to nobody and
            // leaked it. Probe first, and only allocate a key the map will
            // actually take.
            if (self.seed_retry.contains(address)) continue;
            const owned = self.allocator.dupe(u8, address) catch return;
            self.seed_retry.put(self.allocator, owned, 0) catch {
                self.allocator.free(owned);
                return;
            };
        }
        var mit = self.members.keyIterator();
        while (mit.next()) |id| {
            if (!self.shouldDial(id.*)) continue;
            const ms = self.members.get(id.*).?;
            if (ms.state == .lost) self.spawnDial(self.allocator.dupe(u8, ms.address) catch return);
        }
    }

    /// One dialer per member pair, so the full mesh never double-dials: the
    /// member with the lower id dials the higher. Seed-peer dials (the
    /// joiner reaching the admitter) are unconditional.
    fn shouldDial(self: *ClusterNode, member_id: [16]u8) bool {
        return std.mem.order(u8, &self.node.member_id, &member_id) == .lt;
    }

    fn spawnDial(self: *ClusterNode, address: []const u8) void {
        self.group.concurrent(self.io, dialMain, .{ self, address }) catch {
            // No dial task owns the address. Reuse it for the normal retry path.
            if (!self.mailbox.post(self.io, .{ .dial_failed = address })) {
                self.allocator.free(address);
            }
        };
    }

    fn acceptMain(self: *ClusterNode, listener: *net.transport.Listener) error{Canceled}!void {
        while (true) {
            const conn = listener.accept(self.io) catch return;
            if (!self.mailbox.post(self.io, .{
                .conn_ready = .{ .conn = conn, .outbound = false },
            })) {
                conn.close(self.io);
            }
        }
    }

    /// Dials one address, sends the hello, and hands the connection to the
    /// loop (which assigns the conn id and spawns the reader).
    fn dialMain(self: *ClusterNode, address: []const u8) error{Canceled}!void {
        defer self.allocator.free(address);
        const conn = self.options.transport.connect(self.io, self.allocator, address) catch {
            self.noteDialFailed(address);
            return;
        };
        const hello = self.buildHello() catch {
            conn.close(self.io);
            self.noteDialFailed(address);
            return;
        };
        conn.send(self.io, hello) catch {
            self.allocator.free(hello);
            conn.close(self.io);
            self.noteDialFailed(address);
            return;
        };
        self.allocator.free(hello);
        if (!self.mailbox.post(self.io, .{
            .conn_ready = .{ .conn = conn, .outbound = true },
        })) {
            conn.close(self.io);
            self.noteDialFailed(address);
        }
    }

    /// Takes the `Conn` by value rather than looking it up: this runs as its
    /// own `std.Io.Group` task, on a pool thread, and every other access to
    /// `self.conns` is on the loop thread. The lookup was the one exception,
    /// unsynchronised against the `put` in `onConnReady` that can grow and
    /// reallocate the table (bug 2026-08-29-readermain-conns-map-race). The
    /// value is in hand at the spawn site and outlives the reader: every
    /// close path only shuts the conn down, and `onPeerGone` - which is what
    /// finally closes and removes it - runs from this task's own last act.
    fn readerMain(
        self: *ClusterNode,
        conn_id: u64,
        conn: net.transport.Conn,
    ) error{Canceled}!void {
        while (true) {
            const body = conn.recv(self.io, self.allocator) catch {
                break;
            };
            if (!self.mailbox.post(self.io, .{ .frame = .{ .conn_id = conn_id, .body = body } })) {
                self.allocator.free(body);
            }
        }
        _ = self.mailbox.post(self.io, .{ .peer_gone = conn_id });
    }

    // -- events --------------------------------------------------------------

    fn onConnReady(self: *ClusterNode, conn: net.transport.Conn, outbound: bool) !void {
        self.stirred = true;
        const conn_id = self.next_conn_id;
        self.next_conn_id += 1;
        errdefer conn.close(self.io);
        try self.conns.put(self.allocator, conn_id, .{ .conn = conn, .outbound = outbound });
        self.group.concurrent(self.io, readerMain, .{ self, conn_id, conn }) catch {
            // No reader can post peer_gone. Refuse only this connection.
            _ = self.conns.remove(conn_id);
            conn.close(self.io);
        };
    }

    fn onPeerGone(self: *ClusterNode, conn_id: u64) void {
        self.stirred = true;
        // A dead conn can strand an in-flight sync or a merge; release both.
        self.sync_in_flight = false;
        if (self.talk) |*t| if (t.conn_id == conn_id) self.endTalk();
        if (std.mem.indexOfScalar(u64, self.offers.items, conn_id)) |i|
            _ = self.offers.orderedRemove(i);
        if (self.yielding) |*y| {
            if (y.offered_on == conn_id) y.offered_on = null;
            if (y.asked_on == conn_id) y.asked_on = null;
        }
        const cs = self.conns.get(conn_id) orelse return;
        if (cs.member_id) |id| {
            if (self.members.getPtr(id)) |ms| {
                // A newer conn may have replaced this one already.
                if (ms.conn_id == conn_id) {
                    // The conn died but the member is not lost yet: only
                    // the suspect timer marks `.lost`, so a redial blip
                    // cannot eject a live member from the election.
                    ms.conn_id = null;
                    if (ms.dial_at_ms == 0) ms.dial_at_ms = self.elapsedMs() + ms.backoff_ms;
                }
            }
        }
        // The reader has exited: only now is the conn safe to destroy.
        cs.conn.close(self.io);
        _ = self.conns.remove(conn_id);
    }

    fn onDialFailed(self: *ClusterNode, address: []const u8) void {
        self.stirred = true;
        var mit = self.members.valueIterator();
        while (mit.next()) |ms| {
            if (std.mem.eql(u8, ms.address, address)) {
                // Not `.lost`: the suspect timer owns that transition.
                self.scheduleRedial(ms);
            }
        }
    }

    /// Schedules the next dial of a member and widens its backoff. The
    /// backoff is a recovery delay, not a permanent property: it is reset
    /// by `noteConnected` as soon as a connection to that member is up, so
    /// an unrelated blip months apart is retried at
    /// `initial_redial_backoff_ms`, not at the ceiling.
    fn scheduleRedial(self: *ClusterNode, ms: *MemberState) void {
        ms.dial_at_ms = self.elapsedMs() + ms.backoff_ms;
        ms.backoff_ms = @min(ms.backoff_ms * 2, max_redial_backoff_ms);
    }

    /// A connection to `ms` is established: the recovery delay has done its
    /// job, so it goes back to its floor and no redial is pending.
    ///
    /// Nothing used to clear it. `backoff_ms` only ever doubled, so a member
    /// that had lost its connection a few times stayed pinned at
    /// `max_redial_backoff_ms` for the life of the process — and that
    /// ceiling is above the default `cluster.suspect_after_ms`, so every
    /// later blip, however brief, expired the suspect timer before the
    /// redial was even attempted and dropped the member out of the election
    /// (bug 2026-08-30-redial-backoff-never-resets).
    fn noteConnected(ms: *MemberState) void {
        ms.backoff_ms = initial_redial_backoff_ms;
        ms.dial_at_ms = 0;
    }

    fn onFrame(self: *ClusterNode, conn_id: u64, body: []const u8) !void {
        if (!self.conns.contains(conn_id)) return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        // `body` outlives this call, so the message can point into it.
        const msg = message.decodeBorrowed(arena.allocator(), body) catch {
            // A malformed frame is a protocol violation: drop the connection.
            self.closeConn(conn_id);
            return;
        };
        const cs = self.conns.get(conn_id) orelse return;
        if (!frameAllowed(cs.role, cs.outbound, msg.kind())) {
            self.closeConn(conn_id);
            return;
        }
        switch (msg) {
            // `onHeartbeat` decides for itself.
            .heartbeat, .read_req, .members_req => {},
            else => self.stirred = true,
        }
        switch (msg) {
            .hello => |h| try self.onHello(conn_id, h),
            .hello_ack => |a| try self.onHelloAck(conn_id, a),
            .append => |a| try self.onAppend(conn_id, a),
            .checked_append => |a| try self.onCheckedAppend(conn_id, a),
            .mark_stale => |m| try self.onMarkStale(conn_id, m),
            .forward => |f| try self.onForward(conn_id, f),
            .slot => |m| try self.onSlot(conn_id, m),
            .sync_req => |r| try self.onSyncReq(conn_id, r),
            .sync_page => |p| try self.onSyncPage(conn_id, p),
            .heartbeat => |hb| try self.onHeartbeat(conn_id, hb),
            .read_req => |r| try self.onReadReq(conn_id, r),
            .read_page => {},
            .settings => |s| try self.onSettings(conn_id, s),
            .merge_offer => |o| try self.onMergeOffer(conn_id, o),
            .merge_ack => try self.onMergeAck(conn_id),
            .members_req => try self.onMembersReq(conn_id),
            .members_page => {},
            .ack => {},
        }
    }

    /// Operator messages need the node's own hello; replication messages
    /// need a member hello. `hello_ack` is only the reply to an outbound
    /// dial — an inbound one is how a stranger would steal a member id.
    fn frameAllowed(role: ConnRole, outbound: bool, kind: message.Kind) bool {
        return switch (kind) {
            .hello => true,
            .hello_ack => outbound,
            .checked_append, .mark_stale => role == .operator,
            .append, .read_req, .settings, .members_req => role == .operator,
            .forward, .slot, .sync_req, .sync_page, .heartbeat => role == .member,
            .merge_offer, .merge_ack => role == .member,
            .ack, .read_page, .members_page => true,
        };
    }

    /// When the next tick can do anything, given that nothing happens before
    /// it: a tick only compares the time with what the last one and the
    /// events since then left behind. Null when it has to be the next one,
    /// because work is under way that ticks drive or retry. `Mailbox.never`
    /// when only an event can give it something to do.
    ///
    /// Every reading of the clock in `onTick` has its line here.
    pub fn nextTick(self: *ClusterNode) ?u64 {
        if (self.stirred or self.isSyncing() or self.sync_in_flight) return null;
        if (self.talk != null or self.offers.items.len != 0) return null;
        var cit = self.conns.valueIterator();
        while (cit.next()) |cs| if (cs.pages_due != 0) return null;
        var due: u64 = Mailbox.never;
        const suspect_after = self.settingU64("cluster.suspect_after_ms", 5000);
        // The leader's tick reads its queue, and stops the node when the file
        // is damaged; and the checkpoint cadence is on the wall clock, which
        // can step.
        if (self.isLeader()) return null;
        var mit = self.members.iterator();
        while (mit.next()) |kv| {
            const ms = kv.value_ptr;
            if (ms.state != .lost and ms.last_heard_ms != 0) {
                due = @min(due, ms.last_heard_ms +| suspect_after);
            }
            if (ms.conn_id != null) {
                due = @min(due, ms.next_heartbeat_ms);
            } else if (ms.dial_at_ms != 0) {
                due = @min(due, ms.dial_at_ms);
            } else if (self.shouldDial(kv.key_ptr.*)) {
                due = @min(due, ms.dialed_at_ms +| sync_response_timeout_ms);
            }
        }
        var sit = self.seed_retry.iterator();
        while (sit.next()) |seed| {
            if (!self.connectedTo(seed.key_ptr.*)) due = @min(due, seed.value_ptr.*);
        }
        return due;
    }

    fn connectedTo(self: *ClusterNode, address: []const u8) bool {
        var it = self.members.valueIterator();
        while (it.next()) |ms| {
            if (ms.conn_id != null and std.mem.eql(u8, ms.address, address)) return true;
        }
        return false;
    }

    /// The heartbeats that are due while an event is still being handled: one
    /// page of records or one group of writes, each synced on its own, can take
    /// longer than the others wait. Called after each of them.
    fn beatMeanwhile(self: *ClusterNode) void {
        const now = self.elapsedMs();
        const heartbeat_ms = self.settingU64("cluster.heartbeat_ms", 1000);
        if (now -| self.beaten_at_ms < heartbeat_ms) return;
        self.beaten_at_ms = now;
        const beat = self.heartbeatFrame();
        var it = self.members.valueIterator();
        while (it.next()) |ms| {
            const cs = self.conns.getPtr(ms.conn_id orelse continue) orelse continue;
            if (now < ms.next_heartbeat_ms) continue;
            cs.conn.send(self.io, &beat) catch {};
            ms.next_heartbeat_ms = now + heartbeat_ms;
        }
    }

    fn onTick(self: *ClusterNode) !void {
        self.stirred = false;
        const now = self.elapsedMs();
        self.beaten_at_ms = now;
        self.updateTick();
        const heartbeat_ms = self.settingU64("cluster.heartbeat_ms", 1000);
        const suspect_after = self.settingU64("cluster.suspect_after_ms", 5000);
        const evict_after = self.settingU64("membership.evict_after_ms", 0);

        // Sync response watchdog: a sync page can be lost to a conn race,
        // and `sync_in_flight` gates every later request - a dropped
        // response used to strand the member's catch-up forever (bug
        // 2026-08-30-sync-in-flight-stuck). Release it after a generous
        // window; the next request (or the heartbeat gap catch-up) retries,
        // and overlapping pages are idempotent.
        if (self.sync_in_flight and now -| self.sync_started_at_ms > sync_response_timeout_ms) {
            self.sync_in_flight = false;
        }
        // On that connection no later page could be told from the lost one.
        var due_it = self.conns.iterator();
        while (due_it.next()) |kv| {
            const cs = kv.value_ptr;
            if (cs.pages_due == 0 or cs.closing) continue;
            if (now -| cs.due_since_ms > 2 * sync_response_timeout_ms) self.closeConn(kv.key_ptr.*);
        }

        // Reconcile membership (joins folded), heartbeats, failure detection.
        try self.syncMembersFromFold();
        var beat: ?[2 + message.heartbeat_len]u8 = null;
        var mit = self.members.keyIterator();
        while (mit.next()) |id| {
            const ms = self.members.getPtr(id.*) orelse continue;
            // The suspect timer is the failure detector: a member is only
            // `.lost` after `suspect_after` without a heartbeat. A conn
            // blip (the dup-close dance of a redial) must not drop it from
            // the election — that window is exactly when a spurious
            // self-election would happen. The check runs for conn-less
            // members too, so a member whose conn died still gets suspected.
            //
            // The transition fires once — on the member->lost change — so a
            // lost member's redial (the dial branch below) stays reachable.
            // Firing every tick re-stamped `dial_at_ms = now + backoff` and
            // shadowed the dial branch: a member partitioned longer than
            // `suspect_after` was never redialed, and the two halves of a
            // split cluster elected their own leaders with no way back (bug
            // 2026-08-30-lost-member-never-redialed).
            //
            // It is not silent either while something from it waits to be
            // handled. Storing one page can take this member longer than
            // `suspect_after`, and it would drop whoever it fetches from.
            if (ms.state != .lost and
                ms.last_heard_ms != 0 and
                now -| ms.last_heard_ms >= suspect_after and
                (ms.conn_id == null or !self.mailbox.holdsFrameOf(self.io, ms.conn_id.?)))
            {
                if (ms.conn_id) |cid| self.closeConn(cid);
                ms.conn_id = null;
                ms.state = .lost;
                if (ms.dial_at_ms == 0) ms.dial_at_ms = now + ms.backoff_ms;
            } else if (ms.conn_id != null) {
                // A schedule armed under a *longer* interval is re-armed
                // rather than waited out. The interval is read from the
                // fold, so a member with no chain yet reads the schema
                // default (1000 ms) and arms a second out before it has
                // ever seen the cluster's `cluster.heartbeat_ms`; folding
                // the chain a tick later lowered the setting and left the
                // schedule alone. In a cluster whose
                // `cluster.suspect_after_ms` is under that default, every
                // member it admits fell silent long enough to be suspected
                // and disconnected, so it could not finish its own backfill
                // (bug 2026-08-31-heartbeat-schedule-stale-interval). A
                // live lowering of the interval had the same lag.
                const waiting = ms.next_heartbeat_ms -| now;
                if (now >= ms.next_heartbeat_ms or waiting > heartbeat_ms) {
                    if (beat == null) beat = self.heartbeatFrame();
                    if (self.conns.getPtr(ms.conn_id.?)) |cs| {
                        cs.conn.send(self.io, &beat.?) catch {};
                    }
                    ms.next_heartbeat_ms = now + heartbeat_ms;
                }
            } else if (ms.dial_at_ms != 0 and now >= ms.dial_at_ms) {
                ms.dial_at_ms = 0;
                if (!self.shouldDial(id.*)) continue;
                self.spawnDial(self.allocator.dupe(u8, ms.address) catch continue);
                ms.dialed_at_ms = now;
            } else if (ms.dial_at_ms == 0 and self.shouldDial(id.*) and
                now -| ms.dialed_at_ms >= sync_response_timeout_ms)
            {
                // It took the connection, but not as a member: it may not have
                // folded my join yet. Nothing else would ever dial it again.
                self.scheduleRedial(ms);
            }
        }

        // Eviction: the leader converts a long-lost member to a leave.
        if (evict_after > 0 and self.isLeader()) {
            var targets = std.ArrayListUnmanaged([16]u8).empty;
            defer targets.deinit(self.allocator);
            var kit = self.members.keyIterator();
            while (kit.next()) |id| {
                const ms = self.members.getPtr(id.*) orelse continue;
                if (ms.state == .lost and ms.last_heard_ms != 0 and
                    now -| ms.last_heard_ms >= evict_after)
                {
                    try targets.append(self.allocator, id.*);
                }
            }
            for (targets.items) |target| {
                self.evictMember(target) catch {};
            }
        }

        try self.runElection();
        // A newly elected leader's own queue does not drain by itself: the
        // slots it awaits come from the leader, and the leader is now this
        // member (sendForward has no leader connection to send to). Slot
        // what is queued before the checkpoint cadence measures anything.
        //
        // Not while the mode elects nobody: the fold goes on naming this
        // member as leader through a stall - that is what keeps the view
        // stable - so `isLeader` alone would let it sequence the entries a
        // stall exists to hold back, including ones queued before the
        // authority went away (PRD 0003 *Failure modes*).
        if (self.isLeader() and !(self.electsNobody() catch false)) {
            try self.slotQueuedEntries();
        }
        try self.driveCheckpoints();
        try self.driveBackfill();
        self.compareHeads();
        self.nextTalk();
        // Seed dials retry until a peer at that address is connected.
        var sit = self.seed_retry.iterator();
        while (sit.next()) |seed_entry| {
            if (now < seed_entry.value_ptr.*) continue;
            if (self.connectedTo(seed_entry.key_ptr.*)) continue;
            self.spawnDial(self.allocator.dupe(u8, seed_entry.key_ptr.*) catch continue);
            seed_entry.value_ptr.* = now + 2000;
        }
    }

    /// A `leave` by the leader evicting a member (PRD 0003 *Leave and
    /// seniority*).
    fn evictMember(self: *ClusterNode, member_id: [16]u8) !void {
        // One that has left already is refused without looking at the
        // signatures. The refused entry still uses up its number.
        if (self.node.control.memberById(member_id) == null) {
            const jid = self.node.control.journal_id;
            return self.noteBuilt(jid, self.nextAuthorSeq(jid));
        }
        var buf: [16]u8 = undefined;
        membership.encodeLeavePayload(.{ .member_id = member_id }, &buf);
        _ = try self.authorControl(.leave, &buf);
    }

    fn runElection(self: *ClusterNode) !void {
        if (self.isSyncing()) {
            return; // never eligible, never elected
        }
        const fold = &self.node.control;
        if (fold.epoch == null) {
            return; // no chain yet
        }
        const inputs = self.electionInputs();
        const views = try self.viewsFor();
        defer self.allocator.free(views);
        const elected = election.leader(inputs, views) orelse return;
        const current = fold.epoch.?.leader;
        if (std.mem.eql(u8, &elected, &current)) return;
        if (std.mem.eql(u8, &elected, &self.node.member_id)) {
            // I am the new leader: open the term.
            try self.appendEpoch(.leader_lost);
        }
        // Otherwise the new leader's epoch will arrive; a member that does
        // not agree is partitioned and keeps its view.
    }

    /// Asks for a journal from my head on, not from behind it. Whoever I follow
    /// may have changed to another chain meanwhile, and "nothing behind your
    /// head" would hide that.
    fn askBackfill(self: *ClusterNode, journal_id: [16]u8) !void {
        const conn_id = self.syncPeerConn() orelse return;
        const head = self.headFor(journal_id);
        const from = if (head.epoch == 0)
            first_position
        else if (std.meta.eql(self.behind_head, @as(?[16]u8, journal_id)))
            head.next()
        else
            head;
        _ = try self.requestSync(conn_id, journal_id, from);
    }

    fn driveBackfill(self: *ClusterNode) !void {
        if (self.yielding != null) return self.driveYield();
        if (self.aside) {
            const followed = if (self.follow) |id| self.members.get(id) else null;
            if (followed == null or followed.?.state == .lost) return self.putBack();
        }
        if (!self.isSyncing() or self.sync_in_flight) return;
        // Pick the next journal to sync, control first, then each data
        // journal the fold knows.
        const control_id = self.node.control.journal_id;
        if (self.sync_cursors.contains(control_id)) return self.askBackfill(control_id);
        var it = self.node.control.journals.keyIterator();
        while (it.next()) |jid| {
            if (self.sync_cursors.contains(jid.*)) return self.askBackfill(jid.*);
        }
        // Nothing left to sync: at head. Broadcasts were dropped while
        // backfilling, so drain the queue now — entries the sync pages
        // already carried are trimmed and their waiters completed.
        // A chainless joiner has no cursor yet (the hello_ack seeds it), so
        // a tick that beats the handshake must not clear syncing and strand
        // it permanently (bug 2026-08-28-sweep3-joiner-syncing-race).
        if (self.node.control.head == null) return;
        // Broadcasts were dropped meanwhile, also some from after the last page.
        if (self.syncPeerConn()) |conn_id| if (self.conns.getPtr(conn_id)) |cs| {
            cs.compare = 0;
        };
        if (self.aside) {
            var ids = self.node.journals.keyIterator();
            while (ids.next()) |jid| try self.keepErasedSeq(jid.*);
            // It said it holds all of mine, but may have changed chains since.
            if (!try self.node.store.dropAside(self, struct {
                fn cb(s: *ClusterNode, sl: *const slot.Slot, en: *const entry.Entry) !bool {
                    return s.mayBeErased(sl.slot_ts_ms, en);
                }
            }.cb)) return self.putBack();
            self.aside = false;
            self.node.keep_queued = false;
        }
        self.follow = null;
        self.setSyncing(false);
        try self.reforwardQueue();
    }

    /// The leader slots its own queued entries. The queue drains when a
    /// slot folds back, and a follower's entries are forwarded to the
    /// leader — but an entry queued when the old leader died is never
    /// slotted by anyone once this member is elected (sendForward has no
    /// leader connection to send to), so it would sit in the durable queue
    /// until a later election elsewhere. Ids already in the fold are
    /// skipped: a redelivery after a restart, not a re-slot. A client that
    /// queued the entry through this member is acked exactly as onSlot
    /// would have.
    fn slotQueuedEntries(self: *ClusterNode) !void {
        const Ctx = struct {
            self: *ClusterNode,
            /// No chain has moved since the fold refused all that is left, so
            /// it would refuse it again, for the price of the signatures.
            refused: bool,
            /// Something other than a verdict of the fold stopped an entry.
            again: bool = false,
            /// It may work the next time, so those behind it have to wait.
            waits: bool = false,
        };
        const refused = if (self.refused_at) |at| at == self.chainStamp() else false;
        var ctx = Ctx{ .self = self, .refused = refused };
        try self.node.queue.scan(&ctx, struct {
            fn cb(c: *Ctx, en: *const entry.Entry) anyerror!void {
                if (!std.mem.eql(u8, &en.author, &c.self.node.member_id)) return;
                if (c.self.entryKnown(en.journal, en.id())) {
                    // Applied through another path (a sync page) that may
                    // not have posted the ack/completion (bug
                    // 2026-08-28-localappend-completion-lost).
                    c.self.completePendingFor(en);
                    return;
                }
                if (c.refused or c.waits) return;
                _ = c.self.slotAndBroadcast(en, false) catch |err| {
                    // A refusal is this entry's, not the node's: a bare
                    // `try` here left the queue scan and reached `onTick`'s
                    // `catch self.fatal()`, so one un-slotable queued entry
                    // (too large after `max_entry_bytes` was lowered, a seq
                    // consumed while it sat queued) stopped the whole loop.
                    // `reforwardQueue`'s branch acks the waiters and moves
                    // on; both queue-drain paths now do (bug
                    // 2026-08-28-sweep3-slotqueued-refusal-fatal).
                    if (chain.refusalName(err) == null) c.again = true;
                    c.waits = mayPass(err);
                    c.self.refusePending(en.scopedId(), clientRefusalName(err));
                    return;
                };
                if (c.self.pending_clients.fetchRemove(en.scopedId())) |kv| {
                    c.self.ackClient(kv.value, en.scopedId(), "") catch {};
                }
                if (c.self.pending_locals.fetchRemove(en.scopedId())) |kv| {
                    completeLocal(kv.value, c.self.io, en.id(), "");
                }
            }
        }.cb);
        if (!refused) self.refused_at = if (ctx.again) null else self.chainStamp();
    }

    /// Changes whenever any chain does: each only grows, except in a merge,
    /// which moves the control chain.
    fn chainStamp(self: *ClusterNode) u64 {
        var hash = std.hash.Wyhash.init(self.node.queue.queued_bytes);
        hash.update(&self.node.control.head_slot_hash);
        var it = self.node.journals.valueIterator();
        while (it.next()) |js| hash.update(&js.*.fold.head_slot_hash);
        return hash.final();
    }

    /// The leader's checkpoint cadence (PRD 0002 phase 4): emits a
    /// checkpoint for a journal when `checkpoint.every_ms` has passed since
    /// the last one, or when `checkpoint.pending_bytes` of removable payload
    /// has accumulated — the second is probed as data arrives (a head moved
    /// since the last scan), never by a full scan every tick. A checkpoint
    /// is never emitted with an empty removal set (G7). Journals with
    /// neither removal cause enabled (`ttl.enforce = off` and
    /// `stale.enforce = off` — the defaults) are skipped entirely.
    fn driveCheckpoints(self: *ClusterNode) !void {
        if (!self.isLeader()) return;
        const now = self.nowMs();
        var it = self.node.control.journals.iterator();
        while (it.next()) |entry_kv| {
            const jid = entry_kv.key_ptr.*;
            const js = self.node.journals.get(jid) orelse continue;
            const fold = &js.fold;
            const enforce = fold.settings.getEnum(schema.keyIndex("ttl.enforce").?);
            const stale_enforce = fold.settings.getEnum(schema.keyIndex("stale.enforce").?);
            const cleanup_enabled = !std.mem.eql(u8, enforce, "off") or
                !std.mem.eql(u8, stale_enforce, "off");
            if (!cleanup_enabled) continue;
            const head = fold.head orelse continue;

            const every = fold.settings.getU64(schema.keyIndex("checkpoint.every_ms").?);
            const pending_cap = fold.settings.getU64(schema.keyIndex("checkpoint.pending_bytes").?);
            const prev_due = self.next_checkpoint_ms.get(jid);

            // The first sight of a journal is due immediately (the cadence
            // bounds the rate, not the initial check); afterwards the due
            // time must live in the map, or every tick would recompute
            // `now + every` and the cadence would never elapse.
            var emit = prev_due == null or now >= prev_due.?;
            if (!emit) {
                // The pending-bytes early trigger: rescanned only when data
                // arrived since the last scan, never by a per-tick full scan.
                const prev_scan = self.last_scan_head.get(jid);
                const dirty = if (prev_scan) |p|
                    !(p.epoch == head.epoch and p.seq == head.seq)
                else
                    true;
                if (!dirty) continue;
                try self.last_scan_head.put(self.allocator, jid, head);
                const pending = self.node.removableBytes(jid, @intCast(now)) catch continue;
                emit = pending >= pending_cap;
            }
            if (!emit) continue;

            const ckpt = self.node.checkpointForBroadcast(jid) catch |err| {
                // Skip this journal this tick; keep it due so a pending-bytes
                // trigger still retries after settle_ms (bug
                // 2026-08-29-settle-rule-kills-checkpoint-cadence).
                if (err == error.MergeSettling) {
                    try self.next_checkpoint_ms.put(self.allocator, jid, now);
                    continue;
                }
                return err;
            };
            if (ckpt) |c| {
                defer self.allocator.free(c.en.payload);
                self.broadcastToMembers(.{ .slot = .{
                    .reslotted = false,
                    .record = &.{},
                    .sl = c.sl,
                    .en = c.en,
                } });
            }
            try self.next_checkpoint_ms.put(self.allocator, jid, now +| every);
            try self.last_scan_head.put(self.allocator, jid, head);
        }
    }

    /// The connection to backfill from. After a split the members' chains may
    /// still differ, so the one this member follows comes first, then its
    /// leader. Any member serves pages otherwise.
    fn syncPeerConn(self: *ClusterNode) ?u64 {
        if (self.follow) |id| {
            if (self.members.get(id)) |ms| {
                if (ms.state != .lost) return ms.conn_id;
            }
            self.follow = null;
        }
        if (self.leaderConnId()) |conn_id| return conn_id;
        var mit = self.members.valueIterator();
        while (mit.next()) |ms| {
            if (ms.conn_id != null) return ms.conn_id;
        }
        return null;
    }

    fn buildHello(self: *ClusterNode) ![]u8 {
        const h = message.Hello{
            .member_id = self.node.member_id,
            .public_key = self.node.keypair.public_key.toBytes(),
            .genesis_hash = self.node.group_hash,
            .address = self.options.address,
        };
        const body = try self.allocator.alloc(u8, 2 + message.helloLen(h));
        message.encode(.{ .hello = h }, body);
        return body;
    }

    fn sendMessage(self: *ClusterNode, conn_id: u64, m: message.Message) !void {
        self.commit();
        const cs = self.conns.get(conn_id) orelse return error.NoConn;
        const len = message.encodedLen(m);
        // Room for any ack, request or hello; only pages are larger.
        var small: [512]u8 = undefined;
        const body = if (len <= small.len) small[0..len] else try self.allocator.alloc(u8, len);
        defer if (len > small.len) self.allocator.free(body);
        message.encode(m, body);
        try cs.conn.send(self.io, body);
    }

    /// Encodes one record into a page. A record that does not fit is skipped
    /// only after the page already holds something; the first record is
    /// always encoded so an entry larger than `max_bytes` still moves.
    fn encodeRecordIntoPage(
        self: *ClusterNode,
        records: *std.ArrayListUnmanaged(u8),
        sl: *const slot.Slot,
        en: *const entry.Entry,
        bytes: *usize,
        max_bytes: u32,
    ) error{ StopServing, OutOfMemory }!void {
        const size = segment.recordSize(sl, en);
        if (bytes.* > 0 and bytes.* + size > @as(usize, max_bytes)) return error.StopServing;
        // A few steps to a full page rather than one per half again; never more
        // room than the page may use, unless this one record needs it.
        const need = records.items.len + size;
        if (need > records.capacity) try records.ensureTotalCapacityPrecise(
            self.allocator,
            @max(need, @min(records.capacity *| 16, max_bytes)),
        );
        segment.encodeRecord(sl, en, records.addManyAsSliceAssumeCapacity(size));
        bytes.* += size;
    }

    /// A page of records under construction, already the body of the frame
    /// that will carry it: `head_len` bytes for the caller to fill in, then
    /// the records.
    const Page = struct {
        self: *ClusterNode,
        body: std.ArrayListUnmanaged(u8) = .empty,
        /// Of records, in `body`.
        bytes: usize = 0,
        max_bytes: u32,
        /// Just past the last record on the page.
        next: slot.Position,

        fn init(self: *ClusterNode, head_len: usize, max_bytes: u32, next: slot.Position) !Page {
            const max = @min(max_bytes, net.framing.max_body_bytes);
            var page = Page{ .self = self, .max_bytes = max, .next = next };
            try page.body.ensureTotalCapacityPrecise(self.allocator, head_len + 2);
            page.body.items.len = head_len;
            return page;
        }

        /// A `retain = none` compacted record has no entry, but its slot is
        /// still a link in the chain: the next full record chains to this
        /// slot's hash. Dropping it from a sync page left the requester
        /// unable to chain that record to its own head, so `onSyncPage`
        /// treated it as a divergence and never advanced the cursor - the
        /// same window was re-requested on every tick and the backfill never
        /// terminated (bug 2026-08-28-sweep3-backfill-compacted-chain-loop).
        /// The wire read serves the same marker, so it matches the local
        /// read's (removed) row (bug 2026-08-29-wire-read-drops-compacted-slots).
        fn add(page: *Page, sl: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
            if (en) |e| {
                try page.self.encodeRecordIntoPage(
                    &page.body,
                    sl,
                    e,
                    &page.bytes,
                    page.max_bytes,
                );
            } else {
                const size = segment.slotOnlyRecordSize();
                if (page.bytes > 0 and page.bytes + size > @as(usize, page.max_bytes))
                    return error.StopServing;
                const out = try page.body.addManyAsSlice(page.self.allocator, size);
                segment.encodeSlotOnlyRecord(sl, out);
                page.bytes += size;
            }
            page.next = sl.position().next();
        }
    };

    /// Sends a page whose frame has been completed.
    fn sendPage(self: *ClusterNode, conn_id: u64, page: *const Page) !void {
        self.commit();
        const cs = self.conns.get(conn_id) orelse return error.NoConn;
        try cs.conn.send(self.io, page.body.items);
    }

    fn broadcastToMembers(self: *ClusterNode, m: message.Message) void {
        const body = self.allocator.alloc(u8, message.encodedLen(m)) catch return;
        defer self.allocator.free(body);
        message.encode(m, body);
        self.broadcast(&.{body});
    }

    /// Sends encoded frames, in order, to every connected member.
    fn broadcast(self: *ClusterNode, bodies: []const []const u8) void {
        var it = self.conns.valueIterator();
        while (it.next()) |cs| {
            if (cs.member_id == null) continue;
            cs.conn.sendAll(self.io, bodies) catch {};
        }
    }

    /// The heartbeat of one round, the same for every member. Its body is
    /// fixed-size; returning it by value avoids a heap allocation for the
    /// most frequent steady-state message in a cluster.
    fn heartbeatFrame(self: *ClusterNode) [2 + message.heartbeat_len]u8 {
        var body: [2 + message.heartbeat_len]u8 = undefined;
        message.encode(.{ .heartbeat = .{
            .member_id = self.node.member_id,
            .epoch = self.epochNumber(),
            .head = self.node.control.head orelse .{ .epoch = 0, .seq = 0 },
            .last_ack = self.node.control.head orelse .{ .epoch = 0, .seq = 0 },
        } }, &body);
        return body;
    }

    /// Closes a connection, marking its member lost and scheduling a redial.
    /// The teardown is deferred: the conn is shut down (its reader wakes
    /// with EOF), and the reader's peer-gone notice destroys it — the loop
    /// never frees a conn its reader may still be using.
    fn closeConn(self: *ClusterNode, conn_id: u64) void {
        self.commit();
        self.stirred = true;
        const cs = self.conns.getPtr(conn_id) orelse return;
        if (cs.closing) return;
        cs.closing = true;
        if (cs.member_id) |id| {
            if (self.members.getPtr(id)) |ms| {
                // Not `.lost` here: the suspect timer owns that transition,
                // so a quick redial cannot eject the member from elections.
                ms.conn_id = null;
                self.scheduleRedial(ms);
            }
        }
        cs.conn.shutdown(self.io);
    }

    /// An advertised address is dialed, folded into the chain by a `join`,
    /// written as one `pending.admit` line and printed by `coppiz members`.
    /// It arrives from an un-admitted dialer, so it is held to the shape a
    /// real `host:port` has: printable ASCII, bounded length. That rules
    /// out the NUL/CR/LF that would inject extra `pending.admit` records
    /// and the escape sequences that would drive an operator's terminal.
    /// The founder advertises the empty string, which stays valid.
    fn addressSafe(address: []const u8) bool {
        if (address.len > max_address_len) return false;
        for (address) |c| {
            if (c < 0x21 or c > 0x7e) return false;
        }
        return true;
    }

    /// Closes a duplicate connection without touching the member's state;
    /// the reader's peer-gone notice destroys it.
    fn closeDupConn(self: *ClusterNode, conn_id: u64) void {
        const cs = self.conns.getPtr(conn_id) orelse return;
        if (cs.closing) return;
        cs.closing = true;
        cs.conn.shutdown(self.io);
    }

    fn nowMs(self: *ClusterNode) u64 {
        return @intCast(@max(@as(i64, 0), self.node.now(self.io)));
    }

    /// Elapsed-time measurements (the failure-detection windows, the
    /// heartbeat/dial/seed cadence): monotonic, so an NTP step or a manual
    /// clock change cannot satisfy a suspect/evict window in one tick or
    /// suspend the cadence until the clock catches up. Every reading here
    /// compares against another local reading — no instant crosses members —
    /// so the stamps and instants that do (slot, author, checkpoint) stay on
    /// the real clock via `nowMs`.
    ///
    /// Which monotonic clock is `options.elapsed_clock`: the real one unless
    /// a harness owns it (`ElapsedClock`).
    fn elapsedMs(self: *ClusterNode) u64 {
        return self.options.elapsed_clock.read(self.io);
    }

    fn settingU64(self: *ClusterNode, comptime name: []const u8, default: u64) u64 {
        const key_index = schema.keyIndex(name) orelse return default;
        return self.node.control.settings.getU64(key_index);
    }

    fn settingU16(self: *ClusterNode, comptime name: []const u8, default: u16) u16 {
        const key_index = schema.keyIndex(name) orelse return default;
        return self.node.control.settings.getU16(key_index);
    }

    fn settingEnum(self: *ClusterNode, comptime name: []const u8, default: []const u8) []const u8 {
        const key_index = schema.keyIndex(name) orelse return default;
        return self.node.control.settings.getEnum(key_index);
    }

    fn updateTick(self: *ClusterNode) void {
        const heartbeat = self.settingU64("cluster.heartbeat_ms", 1000);
        const suspect = self.settingU64("cluster.suspect_after_ms", 5000);
        const min = @min(heartbeat, suspect);
        const tick: u32 = @intCast(@max(@min(@divFloor(min, 4), 1000), 10));
        self.tick_ms.store(tick, .release);
    }

    /// Whether this member slots entries. Not while it follows another chain
    /// than the one it last led.
    fn isLeader(self: *ClusterNode) bool {
        if (self.isSyncing()) return false;
        const epoch_state = self.node.control.epoch orelse return false;
        return std.mem.eql(u8, &epoch_state.leader, &self.node.member_id);
    }

    fn epochNumber(self: *ClusterNode) u64 {
        return if (self.node.control.epoch) |e| e.number else 0;
    }

    /// Whether the leadership mode currently elects nobody - PRD 0003's
    /// `fallback = stall`, the CP answer, which "refuses writes instead" of
    /// letting two leaders sequence two branches.
    ///
    /// `election.leader` returns null only there: `seniority` always elects
    /// among the live members (this member included), and
    /// `fallback = seniority` degrades to it rather than stalling, so a null
    /// answer means `configured` or `combined` with no live authority. It is
    /// deliberately *not* the same question as `isLeader`, which reads the
    /// fold's epoch: the fold keeps naming the last leader it was told
    /// about, which is what makes the view stable across a blip, and is why
    /// the stall has to be asked for separately on the write path.
    ///
    /// A member with no chain, or one still backfilling, is not stalled - it
    /// has no standing to judge liveness yet, and its writes are refused or
    /// queued on other grounds.
    fn electsNobody(self: *ClusterNode) !bool {
        if (self.node.control.epoch == null) return false;
        if (self.isSyncing()) return false;
        const inputs = self.electionInputs();
        // Asked once per write: most clusters fit on the stack.
        var buffer: [16 * @sizeOf(election.View)]u8 align(@alignOf(election.View)) = undefined;
        var first: std.heap.BufferFirstAllocator = .init(&buffer, self.allocator);
        const views = try self.viewsIn(first.allocator());
        defer first.allocator().free(views);
        return election.leader(inputs, views) == null;
    }

    /// The refusal name PRD 0003 *Failure modes* gives for a write while the
    /// mode elects nobody. Reads, follows and backfill are unaffected.
    const no_leader_refusal = "no_leader";

    fn leaderId(self: *ClusterNode) [16]u8 {
        return if (self.node.control.epoch) |e| e.leader else @as([16]u8, @splat(0));
    }

    // -- admission -----------------------------------------------------------

    /// Whether a hello is the node's own operator channel (the CLI client
    /// dials with this node's key): admitted, and never as a member peer.
    fn isSelfClient(self: *ClusterNode, h: message.Hello) bool {
        return std.mem.eql(u8, &h.member_id, &self.node.member_id) and
            std.mem.eql(u8, &h.public_key, &self.node.keypair.public_key.toBytes());
    }

    fn onHello(self: *ClusterNode, conn_id: u64, h: message.Hello) !void {
        const is_self_client = self.isSelfClient(h);
        // Admission first: until the hello is admitted it proves nothing
        // about who sent it, so it must not be able to touch another
        // member's state. A hello naming a member id the dialer does not
        // own would otherwise drop that member's live connection, and
        // `hello_ack` hands every dialer the leader's id to aim at.
        const ack = self.admission(h);
        if (!ack.admitted) {
            self.sendMessage(conn_id, .{ .hello_ack = ack }) catch {};
            self.closeConn(conn_id);
            return;
        }
        // A second connection for a member: replace the old one (a dead
        // conn whose peer_gone is still queued must not block the new dial).
        if (self.members.get(h.member_id)) |ms| {
            if (ms.conn_id != null and ms.conn_id.? != conn_id) {
                self.closeDupConn(ms.conn_id.?);
            }
        }

        try self.sendMessage(conn_id, .{ .hello_ack = ack });
        if (self.conns.getPtr(conn_id)) |cs| {
            // The node's own operator channel is not a member peer.
            if (is_self_client) {
                cs.role = .operator;
            } else {
                cs.member_id = h.member_id;
                cs.role = .member;
            }
        }
        if (is_self_client) return;
        if (self.conns.getPtr(conn_id)) |cs| cs.compare = 0;

        if (self.members.getPtr(h.member_id)) |ms| {
            ms.conn_id = conn_id;
            ms.public_key = h.public_key;
            const updated = try self.allocator.dupe(u8, h.address);
            self.allocator.free(ms.address);
            ms.address = updated;
            ms.last_heard_ms = self.elapsedMs();
            ms.state = .member;
            noteConnected(ms);
            // A live member entry the *fold* does not hold is an admission
            // that never completed - the join was refused, or its forward to
            // the leader was lost. `admission` admits such an id (the key
            // matches the entry), and this branch never re-authored the
            // join, so the newcomer could never be admitted again without
            // restarting this node (bug
            // 2026-08-28-sweep3-follower-admitter-join-fails, the phantom
            // member). Re-authoring is safe: the join is idempotent for a
            // member the fold already has.
            //
            // Guarded on this node being a settled member itself: a
            // chainless joiner holds a member entry for the peer that
            // admitted it long before that peer is in its own fold, and
            // "not in my fold" must not make it try to admit the founder.
            if (!self.isSyncing() and
                self.node.control.memberById(self.node.member_id) != null and
                self.node.control.memberById(h.member_id) == null)
            {
                try self.admitNewcomer(h);
            }
        } else {
            // A newcomer: the admitter appends its join, then it backfills.
            try self.members.put(self.allocator, h.member_id, .{
                .address = try self.allocator.dupe(u8, h.address),
                .public_key = h.public_key,
                .conn_id = conn_id,
                .last_heard_ms = self.elapsedMs(),
                .state = .member,
            });
            // A failed admit must not leave the entry behind: the branch
            // above would then take over and, before the re-authoring it now
            // does, nothing would ever write the join.
            errdefer if (self.members.fetchRemove(h.member_id)) |kv| {
                self.allocator.free(kv.value.address);
            };
            try self.admitNewcomer(h);
        }
    }

    /// The admission verdict for a hello: cluster match, then the mode.
    fn admission(self: *ClusterNode, h: message.Hello) message.HelloAck {
        // The id is derived from the key (PRD 0003 *Identity*); a hello that
        // names someone else's id with a different key is refused.
        const derived = chain.deriveMemberId(h.public_key);
        if (!std.mem.eql(u8, &h.member_id, &derived)) {
            return self.ackFor(false, .not_allowlisted);
        }
        // The address is refused here, before it can reach a `join` entry,
        // a dial or the operator's terminal.
        if (!addressSafe(h.address)) return self.ackFor(false, .not_allowlisted);
        // The node's own operator channel (the CLI client dials with this
        // node's key): admit without a join, and never as a member peer.
        if (self.isSelfClient(h)) return self.ackFor(true, .none);
        const my_genesis = self.node.group_hash;
        const have_chain = !std.mem.eql(u8, &my_genesis, &(@as([32]u8, @splat(0))));
        const cluster_mismatch = have_chain and
            !std.mem.eql(u8, &h.genesis_hash, &(@as([32]u8, @splat(0)))) and
            !std.mem.eql(u8, &h.genesis_hash, &my_genesis);
        if (cluster_mismatch) return self.ackFor(false, .wrong_genesis);
        // A member of the fold reconnecting is admitted by the chain itself,
        // but only with the key the chain already holds for that id.
        if (self.node.control.memberById(h.member_id)) |member| {
            if (!std.mem.eql(u8, &member.public_key, &h.public_key)) {
                return self.ackFor(false, .not_allowlisted);
            }
            return self.ackFor(true, .none);
        }
        if (self.members.get(h.member_id)) |ms| {
            const known = !std.mem.eql(u8, &ms.public_key, &(@as([32]u8, @splat(0))));
            if (known and std.mem.eql(u8, &ms.public_key, &h.public_key)) {
                return self.ackFor(true, .none);
            }
        }
        const max_members = self.settingU16("cluster.max_members", 32);
        if (self.node.control.memberCount() >= max_members) {
            return self.ackFor(false, .max_members);
        }
        const mode = self.settingEnum("cluster.admission", "allowlist");
        if (std.mem.eql(u8, mode, "open")) return self.ackFor(true, .none);
        if (std.mem.eql(u8, mode, "prompt")) {
            // Record for the offline `coppiz admit`; refused until then.
            // A write failure must not claim the request is queued.
            self.recordPendingAdmit(h) catch return self.ackFor(false, .not_allowlisted);
            return self.ackFor(false, .prompt_pending);
        }
        // allowlist: the dialer's public key must be listed.
        for (self.options.allowlist) |key| {
            if (std.mem.eql(u8, &key, &h.public_key)) return self.ackFor(true, .none);
        }
        return self.ackFor(false, .not_allowlisted);
    }

    fn ackFor(self: *ClusterNode, admitted: bool, refusal: message.Refusal) message.HelloAck {
        return .{
            .admitted = admitted,
            .refusal = refusal,
            .member_id = self.node.member_id,
            .address = self.options.address,
            .genesis_hash = self.node.group_hash,
            .epoch = self.epochNumber(),
            .leader = self.leaderId(),
        };
    }

    /// Writes the newcomer's `join` entry (the fold admits any member, so
    /// whoever received the hello admits — PRD 0003 *Admission*).
    ///
    /// Only the leader can produce a slot the fold accepts, so a follower
    /// admitter forwards the entry instead of slotting it locally: the
    /// leader's slot plus the fold's re-slot inference (the entry's author is
    /// not the leader) applies it through `applyJoinReslotted`, which is the
    /// live join's validation. Slotting it locally refused `NotLeader`, the
    /// error closed the connection, and the joiner - already acked
    /// `admitted` - redialed the same follower forever (bug
    /// 2026-08-28-sweep3-follower-admitter-join-fails).
    fn admitNewcomer(self: *ClusterNode, h: message.Hello) !void {
        const payload = try self.allocator.alloc(
            u8,
            membership.joinPayloadLen(.{
                .member_id = h.member_id,
                .public_key = h.public_key,
                .address = h.address,
            }),
        );
        defer self.allocator.free(payload);
        membership.encodeJoinPayload(
            .{ .member_id = h.member_id, .public_key = h.public_key, .address = h.address },
            payload,
        );
        if (self.isLeader()) {
            _ = try self.authorControl(.join, payload);
            return;
        }
        // No leader reachable: refuse the admission rather than acking a join
        // nobody will slot. The joiner's seed retry brings it back. Nor before the
        // leader has all I wrote earlier: it takes my entries in their order only.
        if (self.forwardConn() == null) return error.NoLeader;
        const en = try self.signedEntry(.join, self.node.control.journal_id, payload, 0);
        try self.noteBuilt(self.node.control.journal_id, en.author_seq);
        // It is in no queue. Started again before it sees the slot, this member
        // would give the same number to its next control entry.
        try self.node.store.keepLastSeq(en.journal, en.author_seq);
        try self.sendForward(&en);
    }

    fn recordPendingAdmit(self: *ClusterNode, h: message.Hello) !void {
        if (!addressSafe(h.address)) return;
        const line = try std.fmt.allocPrint(
            self.allocator,
            "{x} {x} {s}\n",
            .{ h.member_id, h.public_key, h.address },
        );
        defer self.allocator.free(line);
        const file = try self.node.store.data_dir.createFile(self.io, "pending.admit", .{
            .read = true,
            .truncate = false,
            .permissions = store.data_file_perm,
        });
        defer file.close(self.io);
        const len = try file.length(self.io);
        try file.writePositionalAll(self.io, line, len);
        try file.sync(self.io);
    }

    fn onHelloAck(self: *ClusterNode, conn_id: u64, a: message.HelloAck) !void {
        if (!a.admitted) {
            self.closeConn(conn_id);
            return;
        }
        if (self.conns.getPtr(conn_id)) |cs| {
            cs.member_id = a.member_id;
            cs.role = .member;
            cs.compare = 0;
        }
        if (self.members.get(a.member_id)) |ms| {
            if (ms.conn_id != null and ms.conn_id.? != conn_id) {
                self.closeDupConn(ms.conn_id.?);
            }
        }
        const known_key = if (self.node.control.memberById(a.member_id)) |m|
            m.public_key
        else
            @as([32]u8, @splat(0));
        if (self.members.getPtr(a.member_id)) |ms| {
            const updated = try self.allocator.dupe(u8, a.address);
            self.allocator.free(ms.address);
            ms.address = updated;
            if (!std.mem.eql(u8, &known_key, &(@as([32]u8, @splat(0))))) ms.public_key = known_key;
            ms.conn_id = conn_id;
            ms.last_heard_ms = self.elapsedMs();
            ms.state = .member;
            noteConnected(ms);
        } else {
            try self.members.put(self.allocator, a.member_id, .{
                .address = try self.allocator.dupe(u8, a.address),
                .public_key = known_key,
                .conn_id = conn_id,
                .last_heard_ms = self.elapsedMs(),
                .state = .member,
            });
        }
        // A chainless member was admitted: backfill from the responder.
        if (self.isSyncing()) {
            if (!self.sync_cursors.contains(self.node.control.journal_id)) {
                try self.sync_cursors.put(
                    self.allocator,
                    self.node.control.journal_id,
                    .{ .epoch = 1, .seq = 1 },
                );
            }
        }
        // A newly reachable peer may be the leader that queued forwards
        // were waiting for.
        try self.reforwardQueue();
    }

    // -- the write path ------------------------------------------------------

    /// An embedded host's append (PRD 0005), processed in the loop exactly
    /// like a wire client's: build the entry as this member, queue it
    /// durably, then slot as leader or forward. The completion is posted
    /// exactly once on every path — a refusal or the slotted entry id.
    fn onLocalAppend(self: *ClusterNode, a: LocalAppend) void {
        self.stirred = true;
        const refuse = struct {
            fn go(c: *ClusterNode, completion: *LocalCompletion, refusal: []const u8) void {
                completeLocal(completion, c.io, undefined, refusal);
            }
        }.go;
        const jid = self.node.journalIdByName(a.journal) orelse {
            refuse(self, a.completion, "unknown_journal");
            return;
        };
        // The bound is the target journal's own setting (PRD 0004), the same
        // fold the wire append path reads — not the control journal's.
        const fold = self.foldFor(jid) orelse {
            refuse(self, a.completion, "unknown_journal");
            return;
        };
        const max_bytes = fold.settings.getU64(schema.keyIndex("journal.max_entry_bytes").?);
        if (a.payload.len > max_bytes) {
            refuse(self, a.completion, "too_large");
            return;
        }
        // The host's write gets the same answer the wire's does: a stall is
        // a refusal, not a block (PRD 0003 *Failure modes*).
        if (self.electsNobody() catch |err| {
            refuse(self, a.completion, clientRefusalName(err));
            return;
        }) {
            refuse(self, a.completion, no_leader_refusal);
            return;
        }
        self.writeOwn(jid, a.payload, a.ttl_ms, .{ .local = a.completion }) catch |err|
            refuse(self, a.completion, clientRefusalName(err));
    }

    /// This member's own append, for a wire client and an embedded host
    /// alike: sign it, make it durable, then slot it or forward it. An error
    /// is the refusal its caller hands back; without one, `origin` hears of
    /// the entry once it is slotted and durable.
    fn writeOwn(
        self: *ClusterNode,
        jid: [16]u8,
        payload: []const u8,
        ttl_ms: u64,
        origin: Origin,
    ) !void {
        const q = self.node.queue;
        var en = self.unsignedEntry(jid, payload, ttl_ms);
        const size = queueSize(&en);
        try self.makeRoom(jid, size, true);
        // What a group before this one leaves in the queue is gone by now.
        if (q.queued_bytes + size > q.max_bytes) return error.QueueFull;
        errdefer self.emptyStaging();
        // A host's own bytes stay where they are until it is answered.
        if (origin != .local) en.payload = try self.staging.allocator().dupe(u8, payload);
        try self.noteBuilt(jid, en.author_seq);
        self.writes.appendAssumeCapacity(.{ .en = en, .origin = origin });
        self.writes_bytes += size;
        if (!self.grouping) self.commit();
    }

    /// Takes a follower's entry to be slotted in its turn.
    fn writeForwarded(self: *ClusterNode, en: *const entry.Entry, conn_id: u64) !void {
        const size = queueSize(en);
        try self.makeRoom(en.journal, size, false);
        var copy = en.*;
        copy.payload = try self.staging.allocator().dupe(u8, en.payload);
        self.writes.appendAssumeCapacity(.{ .en = copy, .origin = .{ .forward = conn_id } });
        self.writes_bytes += size;
        if (!self.grouping) self.commit();
    }

    fn unsignedEntry(
        self: *ClusterNode,
        journal_id: [16]u8,
        payload: []const u8,
        ttl_ms: u64,
    ) entry.Entry {
        return .{
            .kind = .data,
            .journal = journal_id,
            .author = self.node.member_id,
            .author_seq = self.nextAuthorSeq(journal_id),
            .author_ts_ms = self.nowMs(),
            .ttl_ms = ttl_ms,
            .payload_hash = undefined, // both by `entry.sealMany`
            .signature = undefined,
            .payload_len = @intCast(payload.len),
            .payload_omitted = false,
            .payload = payload,
        };
    }

    fn queueSize(en: *const entry.Entry) u64 {
        return queue.record_prefix_len + entry.header_len + en.payload.len;
    }

    /// Ends the group in `writes` unless another write can join it.
    fn makeRoom(self: *ClusterNode, journal_id: [16]u8, size: u64, mine: bool) !void {
        const q = self.node.queue;
        if (self.writes.items.len != 0) {
            const first = &self.writes.items[0];
            const joins = self.writes.items.len < max_group and
                self.writes_bytes + size <= max_group_bytes and
                mine == (first.origin != .forward) and
                std.mem.eql(u8, &journal_id, &first.en.journal);
            if (!joins) self.commit();
        }
        // Nothing is refused for the room that others only take for now.
        if (mine and q.queued_bytes + self.writes_bytes + size > q.max_bytes) {
            self.commit();
            self.trim();
        }
        try self.writes.ensureUnusedCapacity(self.allocator, 1);
    }

    // -- group commit --------------------------------------------------------

    /// Handles the writes that wait, and says so to whoever waits for them.
    /// Afterwards nothing is open: all that this member has said it holds is
    /// as durable as `storage.fsync` makes it.
    fn commit(self: *ClusterNode) void {
        if (self.writes.items.len == 0) return;
        const outermost = !self.committing;
        self.committing = true;
        const group = self.writes;
        self.writes = .empty;
        self.writes_bytes = 0;
        if (group.items[0].origin == .forward)
            _ = self.slotAll(group.items)
        else
            self.commitMine(group.items);
        // One written again on its own has started a list of its own.
        self.writes.deinit(self.allocator);
        self.writes = group;
        self.writes.clearRetainingCapacity();
        if (outermost) self.committing = false;
        self.emptyStaging();
    }

    /// Drops the entries in `trims` from the queue file, which is rewritten
    /// once for all of them. Until then a crash leaves entries there that are
    /// slotted, as one could before; they are recognised and skipped.
    fn trim(self: *ClusterNode) void {
        if (self.trims.items.len == 0) return;
        self.node.queue.exchange(self.trims.items, &.{}) catch {};
        self.trims.clearRetainingCapacity();
    }

    fn emptyStaging(self: *ClusterNode) void {
        if (self.committing or self.writes.items.len != 0) return;
        _ = self.staging.reset(.{ .retain_with_limit = 64 * 1024 });
    }

    /// My own writes: sign them, make them durable in the queue, then slot
    /// them as the leader, or forward them to it.
    fn commitMine(self: *ClusterNode, group: []Write) void {
        if (!self.isLeader()) {
            self.backlog = true;
        } else if (self.backlog) {
            self.reforwardQueue() catch {
                self.backlog = true;
            };
            // The disk failed an earlier one. Its number would be passed by.
            if (self.backlog and !self.aside) {
                for (group) |*w| self.refuseWrite(w.origin, "failed");
                return;
            }
        }
        const queued, const failure = self.queueAll(group);
        if (!self.isLeader()) self.forwardAll(group[0..queued]);
        const failing = if (self.isLeader()) self.slotAll(group[0..queued]) else null;
        if (failing) |i| {
            // The disk failed that one, and it is refused. Alone, the rest
            // would not even be in the queue yet.
            var bytes: u64 = 0;
            for (group[i..queued]) |*w| bytes += queueSize(&w.en);
            self.node.queue.cut(bytes) catch {
                self.node.store.broken = true;
            };
            return self.writeSingly(group[i + 1 ..]);
        }
        const err = failure orelse return;
        // The first one that is not in the queue is refused, and its number is
        // not used up.
        const failed = &group[queued];
        self.my_seq.putAssumeCapacity(failed.en.journal, failed.en.author_seq);
        self.refuseWrite(failed.origin, clientRefusalName(err));
        self.writeSingly(group[queued + 1 ..]);
    }

    /// Starts over with writes of mine after the disk has failed one of their
    /// group, as if they only arrived now and nothing waited behind them.
    fn writeSingly(self: *ClusterNode, group: []const Write) void {
        const grouping = self.grouping;
        self.grouping = false;
        defer self.grouping = grouping;
        for (group, 0..) |*w, i| {
            // Whoever comes next takes over the number of one that failed.
            if (i == 0) self.my_seq.putAssumeCapacity(
                w.en.journal,
                @min(w.en.author_seq, self.my_seq.get(w.en.journal).?),
            );
            self.writeOwn(w.en.journal, w.en.payload, w.en.ttl_ms, w.origin) catch |err|
                self.refuseWrite(w.origin, clientRefusalName(err));
        }
    }

    /// Signs a group and makes it durable in the queue. Returns how many are,
    /// and why the next one is not.
    fn queueAll(self: *ClusterNode, group: []Write) struct { usize, ?anyerror } {
        const q = self.node.queue;
        var entries: [max_group]entry.Entry = undefined;
        const all = entries[0..group.len];
        for (all, group) |*en, *w| en.* = w.en;
        const key = self.node.key() catch |err| return .{ 0, err };
        entry.sealMany(key, all) catch |err| return .{ 0, err };
        for (all, group) |*en, *w| w.en = en.*;
        // Several records written before one sync may survive a power loss
        // with a hole in front of them, and the queue then refuses to open. So
        // each has a sync of its own - or all go into a new file that takes
        // the old one's place whole, which costs two however many there are.
        if (q.fsync != .never and all.len > 2 and q.queued_bytes <= 64 * 1024) {
            if (q.exchange(self.trims.items, all)) {
                self.trims.clearRetainingCapacity();
                return .{ all.len, null };
            } else |err| if (err == error.NotDurable) return .{ 0, err };
            // Otherwise it was only this way of writing them that failed.
        }
        for (all, 0..) |*en, i| q.append(en) catch |err| return .{ i, err };
        return .{ all.len, null };
    }

    /// Forwards entries that are durable in the queue. With no leader
    /// reachable, or a send that fails, they stay there; `reforwardQueue`
    /// sends them once a leader exists.
    fn forwardAll(self: *ClusterNode, group: []const Write) void {
        const to = self.forwardConn();
        const again = to != null and self.forwarded_on != to;
        if (to) |lid| if (self.conns.get(lid)) |cs| if (!again) {
            var bodies: [max_group][]const u8 = undefined;
            const arena = self.staging.allocator();
            const n = for (group, 0..) |*w, i| {
                bodies[i] = forwardFrame(arena, &w.en) catch break i;
            } else group.len;
            if (n != 0) cs.conn.sendAll(self.io, bodies[0..n]) catch {};
        };
        for (group) |*w| {
            const id = w.en.scopedId();
            switch (w.origin) {
                .client => |conn_id| self.pending_clients.put(self.allocator, id, conn_id) catch
                    self.closeConn(conn_id),
                .local => |completion| self.pending_locals.put(
                    self.allocator,
                    id,
                    completion,
                ) catch completeLocal(completion, self.io, undefined, "internal"),
                .forward => unreachable, // `commit` slots those
            }
        }
        // An earlier one may still be there that this leader never got.
        if (again) self.reforwardQueue() catch {};
    }

    /// Slots entries as the leader, in the order they arrived. The slots are
    /// made and every signature is checked for all of them first, a batch
    /// costing far less than as many single checks. What a batch does not
    /// accept is checked again at its turn, and so is refused as it always
    /// was; after a refusal the rest get slots that chain on without it.
    ///
    /// Each has its slot synced before the next one is written. Several under
    /// one sync could survive a power loss with a hole in front of them, which
    /// the open refuses as damage. The queue would have the entries of this
    /// member, but not say whether anyone has been told of their slots.
    ///
    /// Returns which of mine the disk failed, if it did. It got no further.
    fn slotAll(self: *ClusterNode, group: []const Write) ?usize {
        if (group.len == 0) return null;
        var records: [max_group]segment.Record = undefined;
        var ok: [max_group]bool = @splat(false);
        const ready = group.len > 1 and self.slotAhead(group, records[0..group.len], &ok);
        for (group, 0..) |*w, i| {
            if (self.dropsForwards(w.origin)) continue;
            const made = if (ready) &records[i].slot else null;
            self.slotOne(&w.en, w.origin, made, ok[i], group.len > 1) catch |err| {
                // One of mine that is refused stays in the queue.
                self.refuseWrite(w.origin, clientRefusalName(err));
                const refused = chain.refusalName(err) != null;
                switch (w.origin) {
                    // Not for good: the disk, or the author's `join` is still on
                    // its way. The ones behind it have to wait.
                    .forward => |conn_id| if (!refused or err == error.UnknownAuthor) {
                        if (self.conns.getPtr(conn_id)) |cs| cs.forwards_to = nowhere;
                    },
                    else => if (!refused) return i,
                }
            };
        }
        return null;
    }

    /// Fills in the slots a group gets if none of it is refused, and checks
    /// them.
    fn slotAhead(
        self: *ClusterNode,
        group: []const Write,
        records: []segment.Record,
        ok: []bool,
    ) bool {
        const fold = self.foldFor(group[0].en.journal) orelse return false;
        const number = self.epochNumber();
        var last_ts = fold.last_slot_ts_ms;
        var prev_hash = fold.head_slot_hash;
        var seq: u64 = if (fold.head) |h| if (h.epoch == number) h.seq + 1 else 1 else 1;
        for (group, records) |*w, *rec| {
            const sl = self.reslot(&w.en, prev_hash, seq, last_ts) catch return false;
            rec.* = .{ .slot = sl, .entry = w.en, .next_offset = 0 };
            prev_hash = slot.slotHash(&sl);
            last_ts = sl.slot_ts_ms;
            seq += 1;
        }
        chain.FoldState.verifyAhead(&self.node.control, records, ok[0..records.len]);
        return true;
    }

    /// Slots one entry, broadcasts it and answers `origin`. An error means it
    /// was not slotted. With `more` to come from the queue, `commit` drops
    /// them from it together: each on its own would rewrite the file.
    fn slotOne(
        self: *ClusterNode,
        en: *const entry.Entry,
        origin: Origin,
        made: ?*const slot.Slot,
        checked: bool,
        more: bool,
    ) !void {
        const fold = self.foldFor(en.journal) orelse return error.UnknownJournal;
        try self.trims.ensureUnusedCapacity(self.allocator, 1);
        // A slot made ahead is this entry's as long as the one before it was
        // not refused.
        const ready = made != null and
            std.mem.eql(u8, &made.?.prev_slot_hash, &fold.head_slot_hash);
        const sl = if (ready) made.?.* else try self.node.slotFor(fold, en);
        const body = try slotFrame(self.staging.allocator(), &sl, en, false);
        const later = more and std.mem.eql(u8, &en.author, &self.node.member_id);
        {
            self.node.keep_queued = later;
            self.node.checked = ready and checked;
            self.node.slotting = true;
            defer {
                self.node.keep_queued = false;
                self.node.checked = false;
                self.node.slotting = false;
            }
            try self.node.applyReplicated(en.journal, &sl, en, false, body[slot_record_at..]);
        }
        if (later) self.trims.appendAssumeCapacity(en.scopedId());
        self.broadcast(&.{body});
        self.answer(origin, en.scopedId());
        self.beatMeanwhile();
    }

    /// Tells whoever wrote an entry why it was not slotted.
    fn refuseWrite(self: *ClusterNode, origin: Origin, refusal: []const u8) void {
        switch (origin) {
            .client => |conn_id| self.ackClient(conn_id, null, refusal) catch
                self.closeConn(conn_id),
            .local => |completion| completeLocal(completion, self.io, undefined, refusal),
            .forward => |conn_id| self.closeConn(conn_id),
        }
    }

    /// Tells whoever wrote an entry that it is slotted and durable. A
    /// follower's forward is answered by the broadcast.
    fn answer(self: *ClusterNode, origin: Origin, id: entry.ScopedId) void {
        switch (origin) {
            .client => |conn_id| self.ackClient(conn_id, id, "") catch self.closeConn(conn_id),
            .local => |completion| completeLocal(completion, self.io, id.id, ""),
            .forward => {},
        }
    }

    /// Runs an embedded host's read over the loop's own state (no mutation
    /// can interleave — the loop is one thread) and copies the visible
    /// records into the host's completion. The host's callback never runs
    /// on this thread; it replays the copies on its own.
    fn onLocalRead(self: *ClusterNode, r: LocalRead) void {
        const completion = r.completion;
        self.node.readRange(
            r.journal_id,
            r.from,
            r.to,
            r.include_stale,
            r.include_expired,
            completion,
            struct {
                fn on(
                    c: *LocalReadCompletion,
                    sl: *const slot.Slot,
                    en: ?*const entry.Entry,
                ) anyerror!void {
                    const rec = try c.records.addOne(c.allocator);
                    rec.slot = sl.*;
                    rec.entry = null;
                    if (en) |e| {
                        rec.entry = .{
                            .kind = e.kind,
                            .journal = e.journal,
                            .author = e.author,
                            .author_seq = e.author_seq,
                            .author_ts_ms = e.author_ts_ms,
                            .ttl_ms = e.ttl_ms,
                            .payload_hash = e.payload_hash,
                            .signature = e.signature,
                            .payload_len = e.payload_len,
                            .payload_omitted = e.payload_omitted,
                            .payload = try c.allocator.dupe(u8, e.payload),
                        };
                    }
                }
            }.on,
        ) catch |err| {
            completeLocalRead(completion, self.io, err);
            return;
        };
        completeLocalRead(completion, self.io, null);
    }

    fn onCheckedAppend(self: *ClusterNode, conn_id: u64, a: message.Append) !void {
        const jid = self.node.journalIdByName(a.journal) orelse
            return self.ackClient(conn_id, null, "unknown_journal");
        const settings = self.node.journalSettings(jid) orelse
            return self.ackClient(conn_id, null, "unknown_journal");
        const enforce = settings.getEnum(schema.keyIndex("ttl.enforce").?);
        if (a.ttl_ms != 0 and std.mem.eql(u8, enforce, "off"))
            return self.ackClient(conn_id, null, "ttl_disabled");
        return self.onAppend(conn_id, a);
    }

    fn onMarkStale(self: *ClusterNode, conn_id: u64, m: message.MarkStale) !void {
        const jid = self.node.journalIdByName(m.journal) orelse
            return self.ackClient(conn_id, null, "unknown_journal");
        const js = self.node.journals.get(jid) orelse
            return self.ackClient(conn_id, null, "unknown_journal");
        if (!self.isLeader()) return self.ackClient(conn_id, null, "not_leader");
        if (try self.electsNobody()) return self.ackClient(conn_id, null, no_leader_refusal);
        var buf: [24]u8 = undefined;
        chain.encodeStalePayload(.{ .target = m.target }, &buf);
        const authored = self.authorControlFold(&js.fold, .stale, &buf) catch |err|
            return self.ackClient(conn_id, null, clientRefusalName(err));
        try self.ackClient(conn_id, .{ .journal = jid, .id = authored.id }, "");
    }

    fn onAppend(self: *ClusterNode, conn_id: u64, a: message.Append) !void {
        const jid = self.node.journalIdByName(a.journal) orelse {
            try self.ackClient(conn_id, null, "unknown_journal");
            return;
        };
        const fold = self.foldFor(jid) orelse {
            try self.ackClient(conn_id, null, "unknown_journal");
            return;
        };
        const max_bytes = fold.settings.getU64(schema.keyIndex("journal.max_entry_bytes").?);
        if (a.payload.len > max_bytes) {
            try self.ackClient(conn_id, null, "too_large");
            return;
        }
        // Refused before anything is durable: the entry must not sit in the
        // queue waiting for a leader the mode has decided not to elect.
        if (self.electsNobody() catch |err| {
            try self.ackClient(conn_id, null, clientRefusalName(err));
            return;
        }) {
            try self.ackClient(conn_id, null, no_leader_refusal);
            return;
        }
        self.writeOwn(jid, a.payload, a.ttl_ms, .{ .client = conn_id }) catch |err|
            try self.ackClient(conn_id, null, clientRefusalName(err));
    }

    fn onForward(self: *ClusterNode, conn_id: u64, f: message.Forward) !void {
        const en = entry.decode(f.entry_bytes) catch {
            self.closeConn(conn_id);
            return;
        };
        // A forwarded entry is a live author's bytes: it must carry its
        // payload. The compacted shape (payload_omitted) is legitimate only
        // for stored records; accepting it here would let any member forge
        // entries with arbitrary payload_len/payload_hash that the fold
        // slots and every read allocates payload_len bytes for (bug
        // 2026-08-28-sweep3-header-only-entry-accepted).
        if (en.payload_omitted) {
            self.closeConn(conn_id);
            return;
        }
        // Data entries and one control kind are forwarded. Every other
        // control entry is leader-authored directly; accepting a member's
        // self-signed one here would route it through the fold's re-slot
        // inference (author != leader) and bypass the leader checks — a
        // member could create journals or no-op their way past settings
        // (bug 2026-08-29-live-create-journal-bypass).
        //
        // `join` is the exception because admission is explicitly not
        // leader-only (PRD 0003 *Admission*: whoever received the hello
        // admits) while only the leader can slot. The leader re-runs its own
        // admission policy over the payload rather than trusting the
        // admitter, so the exception does not hand any member a write to the
        // membership - see `joinAdmissible`.
        if (en.kind == .join) {
            if (!self.isLeader()) {
                if (self.leaderConnId()) |lid| try self.sendMessage(lid, .{ .forward = f });
                return;
            }
            const payload = membership.decodeJoinPayload(
                self.allocator,
                en.payload,
            ) catch |err| switch (err) {
                // An allocation failure is not a protocol error: refusing it
                // as one would drop a healthy peer's connection.
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidLength => {
                    self.closeConn(conn_id);
                    return;
                },
            };
            defer payload.deinit(self.allocator);
            // Already a member: the admitter retried, or two admitters
            // forwarded the same newcomer. Nothing to slot, and slotting it
            // would refuse `AlreadyMember` and drop this member's connection.
            if (self.node.control.memberById(payload.member_id) != null) return;
            // The fold knows the keys of members that have left, for what they
            // wrote before. Admitting somebody is for the present ones.
            if (self.node.control.memberById(en.author) == null) return error.UnknownAuthor;
            // Dropped, not closed: a refused admission is a policy verdict
            // about a third party, and tearing down a legitimate member's
            // replication connection over it would be the larger fault. The
            // newcomer's own seed retry is what re-asks.
            if (!self.joinAdmissible(payload)) return;
            if (self.entryKnown(en.journal, en.id())) return; // already slotted
            _ = try self.slotAndBroadcast(&en, false);
            return;
        }
        if (en.kind != .data) {
            self.closeConn(conn_id);
            return;
        }
        if (!self.goesSameWay(conn_id)) return;
        if (self.isLeader()) {
            if (self.foldFor(en.journal) == null) {
                self.closeConn(conn_id);
                return;
            }
            if (self.entryKnown(en.journal, en.id())) return; // already slotted
            // One that is still waiting for its turn may be this very entry,
            // and one of mine may take the number of one that is.
            const waits = for (self.writes.items) |*w| {
                if (std.meta.eql(w.en.scopedId(), en.scopedId())) break true;
            } else false;
            const mine = std.mem.eql(u8, &en.author, &self.node.member_id);
            if (waits or mine) {
                self.commit();
                if (self.entryKnown(en.journal, en.id())) return;
            }
            try self.writeForwarded(&en, conn_id);
            if (mine) self.commit();
        } else if (self.forwardConn()) |lid| {
            try self.sendMessage(lid, .{ .forward = f });
        }
    }

    /// Whether an entry forwarded to me goes where the ones before it on this
    /// connection went. The fold takes an author's entries in their order only.
    /// So once one was dropped, because nobody led just then, none after it may
    /// get through: the connection is closed, and the author sends all that is
    /// not slotted yet again on the next one.
    fn goesSameWay(self: *ClusterNode, conn_id: u64) bool {
        const cs = self.conns.getPtr(conn_id) orelse return false;
        const to = if (self.isLeader()) own_chain else self.forwardConn() orelse nowhere;
        const before = cs.forwards_to orelse to;
        cs.forwards_to = if (before == to) to else nowhere;
        if (before != to and to != nowhere) self.closeConn(conn_id);
        return before == to and to != nowhere;
    }

    fn dropsForwards(self: *ClusterNode, origin: Origin) bool {
        const cs = switch (origin) {
            .forward => |conn_id| self.conns.getPtr(conn_id) orelse return false,
            else => return false,
        };
        return cs.forwards_to == nowhere;
    }

    /// Whether this member would admit `payload` as a newcomer: the id
    /// derives from the key, the address is safe, the cluster has room, and
    /// the admission mode allows it. The leader applies this to a *forwarded*
    /// join, so a follower admitter cannot write a membership the leader's
    /// own policy refuses. It is deliberately the same set of checks
    /// `admission` runs on a hello, minus the two that need one (the genesis
    /// hash the dialer sent, and the self-client case), so a newcomer gets
    /// the same verdict whichever member it reaches. `prompt` refuses here:
    /// the admitter already refused the hello in that mode, so no join is
    /// authored, and a forwarded one did not come from a hello this cluster
    /// accepted.
    fn joinAdmissible(self: *ClusterNode, payload: membership.JoinPayload) bool {
        const derived = chain.deriveMemberId(payload.public_key);
        if (!std.mem.eql(u8, &payload.member_id, &derived)) return false;
        if (!addressSafe(payload.address)) return false;
        const max_members = self.settingU16("cluster.max_members", 32);
        if (self.node.control.memberCount() >= max_members) return false;
        const mode = self.settingEnum("cluster.admission", "allowlist");
        if (std.mem.eql(u8, mode, "open")) return true;
        if (std.mem.eql(u8, mode, "prompt")) return false;
        for (self.options.allowlist) |key| {
            if (std.mem.eql(u8, &key, &payload.public_key)) return true;
        }
        return false;
    }

    /// Builds a signed entry as this member (the member you talk to is
    /// the author — the library API's shape, PRD 0005).
    fn signedEntry(
        self: *ClusterNode,
        kind: entry.Kind,
        journal_id: [16]u8,
        payload: []const u8,
        ttl_ms: u64,
    ) !entry.Entry {
        var en = entry.Entry{
            .kind = kind,
            .journal = journal_id,
            .author = self.node.member_id,
            .author_seq = self.nextAuthorSeq(journal_id),
            .author_ts_ms = self.nowMs(),
            .ttl_ms = ttl_ms,
            .payload_hash = entry.payloadHash(payload),
            .payload_len = @intCast(payload.len),
            .payload_omitted = false,
            .signature = undefined,
            .payload = payload,
        };
        en.signature = (try entry.signWith(try self.node.key(), &en)).toBytes();
        return en;
    }

    /// The leader's slot step: position, store, fold, broadcast. Returns
    /// the slot (for acks). The record is encoded once and both the store
    /// write and the broadcast reuse the same bytes (the follower appends
    /// them verbatim), so a replicated slot costs one encode on the leader,
    /// not two.
    fn slotAndBroadcast(
        self: *ClusterNode,
        en: *const entry.Entry,
        reslotted: bool,
    ) !slot.Slot {
        self.commit();
        const fold = self.foldFor(en.journal) orelse return error.UnknownJournal;
        const sl = try self.node.slotFor(fold, en);
        const body = try slotFrame(self.allocator, &sl, en, reslotted);
        defer self.allocator.free(body);
        self.node.slotting = true;
        defer self.node.slotting = false;
        try self.node.applyReplicated(en.journal, &sl, en, reslotted, body[slot_record_at..]);
        self.stirred = true;
        self.broadcast(&.{body});
        self.beatMeanwhile();
        return sl;
    }

    /// Where the record starts in a `slot` frame's body: after the version,
    /// the kind, the re-slot flag and the record's length.
    const slot_record_at = 2 + 1 + 4;

    /// The broadcast of a slot, encoded once: the store writes the record out
    /// of the frame, and every member gets the same bytes.
    fn slotFrame(
        allocator: std.mem.Allocator,
        sl: *const slot.Slot,
        en: *const entry.Entry,
        reslotted: bool,
    ) ![]u8 {
        const body = try allocator.alloc(u8, slot_record_at + segment.recordSize(sl, en));
        body[0] = message.version;
        body[1] = @backingInt(message.Kind.slot);
        message.encodeSlot(reslotted, sl, en, body[2..]);
        return body;
    }

    /// The leader's control-entry step for the control journal (join, merge,
    /// settings, leave): build, fold, store, broadcast. Returns the entry id
    /// and the slot (the merge needs the slot's seq and hash to chain its
    /// re-slots).
    fn authorControl(self: *ClusterNode, kind: entry.Kind, payload: []const u8) !Authored {
        return self.authorControlFold(&self.node.control, kind, payload);
    }

    /// authorControl for any chain: the control journal's, or a data
    /// journal's — journal-scoped control entries (`settings`, `stale`,
    /// `checkpoint`) live in the journal's own chain (PRD 0004), not the
    /// control journal's, where every member would refuse the scope.
    fn authorControlFold(
        self: *ClusterNode,
        fold: *chain.FoldState,
        kind: entry.Kind,
        payload: []const u8,
    ) !Authored {
        const en = try self.signedEntry(kind, fold.journal_id, payload, 0);
        try self.noteBuilt(fold.journal_id, en.author_seq);
        const sl = try self.slotAndBroadcast(&en, false);
        return .{ .id = en.id(), .sl = sl };
    }

    /// A new leader's first act: the epoch entry at (epoch+1, 1), signed by
    /// the new leader itself.
    fn appendEpoch(self: *ClusterNode, reason: epoch.Reason) !void {
        return self.appendEpochFor(reason, self.node.member_id);
    }

    /// The epoch entry at (epoch+1, 1), naming `new_leader`. The slot is
    /// always signed by this member; the fold accepts that in two shapes
    /// (`epoch.applyEpoch`) - a post-failure election, where the author and
    /// the named leader are the same member announcing itself, and a
    /// *handover*, where the current leader signs an epoch naming someone
    /// else. `appendEpoch` is the first shape; a mode change is the second
    /// (PRD 0003 *Live reconfiguration*).
    fn appendEpochFor(self: *ClusterNode, reason: epoch.Reason, new_leader: [16]u8) !void {
        self.stirred = true;
        const fold = &self.node.control;
        const number = fold.epoch.?.number + 1;
        var payload: [epoch.epoch_payload_len]u8 = undefined;
        epoch.encodeEpochPayload(
            .{ .number = number, .reason = reason, .leader = new_leader },
            &payload,
        );
        const en = try self.signedEntry(.epoch, fold.journal_id, &payload, 0);
        try self.noteBuilt(fold.journal_id, en.author_seq);
        var sl = slot.Slot{
            .epoch = number,
            .seq = 1,
            .slot_ts_ms = @max(self.nowMs(), fold.last_slot_ts_ms),
            .entry_hash = entry.entryHash(&en),
            .prev_slot_hash = fold.head_slot_hash,
            .leader = self.node.member_id,
            .signature = undefined,
        };
        sl.signature = (try slot.signWith(try self.node.key(), &sl)).toBytes();
        // Encode once for the store write and the broadcast, as in
        // `slotAndBroadcast`.
        const body = try slotFrame(self.allocator, &sl, &en, false);
        defer self.allocator.free(body);
        const record = body[slot_record_at..];
        self.node.slotting = true;
        defer self.node.slotting = false;
        try self.node.applyReplicated(fold.journal_id, &sl, &en, false, record);
        self.broadcast(&.{body});
        // Queued writes from the previous term: this member is now the
        // leader, so slot them rather than waiting for a forward target.
        try self.reforwardQueue();
    }

    /// Sends a queued entry to the leader (the durable forward step).
    fn sendForward(self: *ClusterNode, en: *const entry.Entry) !void {
        const lid = self.leaderConnId() orelse {
            // No leader reachable: the entry stays queued; it is re-forwarded
            // once a leader exists.
            return;
        };
        const cs = self.conns.get(lid) orelse return error.NoConn;
        const body = try forwardFrame(self.allocator, en);
        defer self.allocator.free(body);
        try cs.conn.send(self.io, body);
    }

    /// One allocation for the whole frame body (version | kind | u32 len |
    /// entry) instead of an entry buffer copied into a second message buffer.
    fn forwardFrame(allocator: std.mem.Allocator, en: *const entry.Entry) ![]u8 {
        const entry_len = entry.header_len + en.payload.len;
        const body = try allocator.alloc(u8, 2 + 4 + entry_len);
        errdefer allocator.free(body);
        body[0] = message.version;
        body[1] = @backingInt(message.Kind.forward);
        std.mem.writeInt(u32, body[2..6], @intCast(entry_len), .little);
        try entry.encode(en, body[6..]);
        return body;
    }

    fn leaderConnId(self: *ClusterNode) ?u64 {
        // My leader's chain gives way together with mine, so what is queued
        // waits for the next leader.
        if (self.yielding != null) return null;
        // No epoch yet (a joiner before its first sync page): there is no
        // leader to forward to, which is a "not reachable" answer, not a
        // broken invariant — the caller keeps the entry queued.
        const epoch_state = self.node.control.epoch orelse return null;
        const ms = self.members.get(epoch_state.leader) orelse return null;
        return ms.conn_id;
    }

    /// Whether it was the disk or the memory that failed an entry, and not
    /// something about the entry itself.
    fn mayPass(err: anyerror) bool {
        return chain.refusalName(err) == null and err != error.UnknownJournal;
    }

    fn clientRefusalName(err: anyerror) []const u8 {
        if (chain.refusalName(err)) |name| return name;
        return switch (err) {
            error.QueueFull => "queue_full",
            error.UnknownJournal => "unknown_journal",
            else => "failed",
        };
    }

    /// Acks a client. `scoped` carries the journal because the position is
    /// looked up in that journal's fold: an entry id repeats across journals
    /// (bug 2026-08-31-entry-id-not-journal-scoped). The wire `ack` still
    /// carries the bare id, which is what it always carried - the request it
    /// answers named the journal.
    fn ackClient(
        self: *ClusterNode,
        conn_id: u64,
        scoped: ?entry.ScopedId,
        refusal: []const u8,
    ) !void {
        const zero_id = entry.Id{ .author = @as([16]u8, @splat(0)), .author_seq = 0 };
        const position = if (scoped) |sc|
            self.positionOf(sc)
        else
            slot.Position{ .epoch = 0, .seq = 0 };
        try self.sendMessage(conn_id, .{ .ack = .{
            .id = if (scoped) |sc| sc.id else zero_id,
            .position = position,
            .refusal = refusal,
        } });
    }

    /// Where an entry sits, in its own journal's fold. Walking every fold for
    /// a bare id answered from whichever chain happened to hold that
    /// `(author, author_seq)` first - the control journal's genesis, for the
    /// founder's first data write.
    fn positionOf(self: *ClusterNode, scoped: entry.ScopedId) slot.Position {
        const fold = self.foldFor(scoped.journal) orelse
            return .{ .epoch = 0, .seq = 0 };
        const info = fold.entries.get(scoped.id) orelse
            return .{ .epoch = 0, .seq = 0 };
        return info.position;
    }

    // -- replication in ------------------------------------------------------

    fn onSlot(self: *ClusterNode, conn_id: u64, m: message.SlotMsg) !void {
        const en = m.en orelse return;
        // A live broadcast carries the entry's bytes. The compacted shape
        // (payload_omitted) is legitimate only for stored records - a
        // replay, a sync page, or a merge re-slot (m.reslotted). Accepting
        // it live would let any member forge entries with arbitrary
        // payload_len and payload_hash, bypassing payload integrity and
        // max_entry_bytes, and drive payload_len-sized allocations on every
        // read (bug 2026-08-28-sweep3-header-only-entry-accepted).
        if (!m.reslotted and en.payload_omitted) {
            self.closeConn(conn_id);
            return;
        }
        const jid = en.journal;
        // Sync pages carry everything; broadcasts are dropped while
        // backfilling or merging (the loser is still slotting its branch).
        // A drop while backfilling is not free, though: the backfill can
        // already have passed this journal's end, and nothing re-requests a
        // record no later record chains onto. Leave a cursor behind so the
        // very next `driveBackfill` fetches it (bug
        // 2026-08-29-syncing-drops-the-newest-broadcast).
        if (self.yielding) |*y| {
            // Whoever leads the chain that stays may be another one by now, or
            // the one I offered to says that it does not lead it.
            const from = if (self.conns.get(conn_id)) |cs| cs.member_id else null;
            const told = std.meta.eql(from, @as(?[16]u8, y.to)) and
                !std.mem.eql(u8, &m.sl.leader, &y.to);
            const mine = std.mem.eql(u8, &m.sl.leader, &self.node.member_id);
            if (!y.acked and !mine and (told or self.outranks(m.sl.leader, y.to))) {
                y.to = m.sl.leader;
                y.offered_on = null;
                y.offers = 0;
            }
            return;
        }
        if (self.isSyncing()) {
            // The last record of another chain, sent to show who leads there,
            // is no gap. Taken for one at every tick, it kept me at the control
            // chain, and I never got to the data.
            if (slot.Position.order(m.sl.position(), self.headFor(jid)) == .gt)
                try self.noteBackfillGap(jid);
            return;
        }

        // The epoch's liveness half: a member that disagrees keeps its
        // previous view — a partition, resolved by the merge.
        // Its slot says who leads there: an epoch entry of a merged branch
        // still names the leader it once had.
        if (en.kind == .epoch and !try self.epochAccepted(&en, &m.sl)) {
            const goes_on = std.mem.eql(u8, &m.sl.prev_slot_hash, &self.headHashFor(jid));
            return self.onDivergence(conn_id, m.sl.leader, goes_on);
        }
        // What this member still has to slot arrived first.
        if (self.writes.items.len != 0 and self.isLeader()) self.commit();
        const applied = applied: {
            const live = en.kind == .data and !m.reslotted;
            self.node.checked = live and self.slot_checked;
            // Rewriting the queue for each entry of mine costs a sync of its
            // own; `commit` drops the ones of a burst together.
            self.node.keep_queued = live and self.grouping;
            defer {
                self.node.checked = false;
                self.node.keep_queued = false;
            }
            break :applied self.node.applyReplicated(jid, &m.sl, &en, m.reslotted, m.record);
        };
        applied catch |err| switch (err) {
            error.BadPrevHash => {
                // The peer's chain does not chain to mine: a healed
                // partition, or a missed broadcast. From my own current
                // leader it is a redelivery only when the fold already
                // knows it — an unknown record is a gap in that journal,
                // caught up by a sync, not a merge (bug
                // 2026-08-28-follower-data-gap-stale; a different leader
                // stays the partition-merge path below).
                const my_leader = if (self.node.control.epoch) |ep| ep.leader else null;
                if (my_leader != null and std.mem.eql(u8, &m.sl.leader, &my_leader.?)) {
                    if (self.entryKnown(jid, en.id())) return;
                    _ = try self.requestSync(conn_id, jid, self.headFor(jid).next());
                    return;
                }
                try self.onDivergence(conn_id, m.sl.leader, false);
            },
            // An OutOfMemory mid-fold leaves the fold partially advanced;
            // the apply-side convention treats it as fatal (registerEntry),
            // and the member must stop serving rather than keep a fold that
            // diverges from every member that did not OOM (bug
            // 2026-08-28-sweep3-decode-oom-mapped-to-refusal).
            error.OutOfMemory => return error.OutOfMemory,
            // A record for a journal this fold does not know yet: nothing
            // was folded (applyReplicated looks the journal up first), and
            // the `create_journal` that names it arrives on the control
            // chain.
            error.UnknownJournal => {},
            else => |e| {
                // NotLeader (a stale leader's broadcast), DuplicateConflict,
                // etc. — the chain's own rules decide; the fold refused the
                // entry and is untouched, so there is nothing to do.
                if (chain.refusalName(e) != null) return;
                // Anything else came from the store write. A member that
                // cannot store what the leader slotted stops (bug
                // 2026-08-29-onslot-swallows-store-write-failure). Nothing
                // is written behind a record the file lacks: the fold does
                // not have it either, or `Store.broken` says so.
                self.fatal();
                return e;
            },
        };
        if (self.grouping and en.kind == .data and !m.reslotted and
            std.mem.eql(u8, &en.author, &self.node.member_id))
        {
            self.trims.append(self.allocator, en.scopedId()) catch
                self.node.queue.remove(jid, en.id()) catch {};
        }
        // A client awaiting this entry's slot — the wire client or an
        // embedded host (PRD 0005).
        self.completePendingFor(&en);
    }

    /// Posts the ack/completion for an entry of mine that just folded — a
    /// wire client's ack and an embedded host's completion (PRD 0005).
    /// Called wherever the slot lands: a broadcast (onSlot), a sync page
    /// (onSyncPage), and the queue sweeps when the entry is already known
    /// (slotQueuedEntries / reforwardQueue). Without the sync-page and
    /// queue-sweep sites, a completion registered while backfilling is
    /// dropped by onSlot's sync guard and the host's write blocks forever
    /// (bug 2026-08-28-localappend-completion-lost).
    fn completePendingFor(self: *ClusterNode, en: *const entry.Entry) void {
        self.completePending(en.scopedId());
    }

    fn refusePending(self: *ClusterNode, id: entry.ScopedId, refusal: []const u8) void {
        if (self.pending_clients.fetchRemove(id)) |kv| {
            self.ackClient(kv.value, id, refusal) catch {};
        }
        if (self.pending_locals.fetchRemove(id)) |kv| {
            completeLocal(kv.value, self.io, undefined, refusal);
        }
    }

    fn completePending(self: *ClusterNode, id: entry.ScopedId) void {
        if (!std.mem.eql(u8, &id.id.author, &self.node.member_id)) return;
        if (self.pending_clients.fetchRemove(id)) |kv| {
            self.ackClient(kv.value, id, "") catch {};
        }
        if (self.pending_locals.fetchRemove(id)) |kv| {
            completeLocal(kv.value, self.io, id.id, "");
        }
    }

    fn isSyncing(self: *const ClusterNode) bool {
        return self.syncing.load(.monotonic);
    }

    fn setSyncing(self: *ClusterNode, value: bool) void {
        self.syncing.store(value, .monotonic);
    }

    fn nextHead(self: *ClusterNode) slot.Position {
        return (self.node.control.head orelse slot.Position{ .epoch = 0, .seq = 0 }).next();
    }

    fn onHeartbeat(self: *ClusterNode, conn_id: u64, hb: message.Heartbeat) !void {
        const cs = self.conns.get(conn_id) orelse return;
        const expected = cs.member_id orelse return;
        if (!std.mem.eql(u8, &hb.member_id, &expected)) return;
        const ms = self.members.getPtr(hb.member_id) orelse return;
        const before = ms.*;
        ms.last_heard_ms = self.elapsedMs();
        ms.head = hb.head;
        const my_head = self.node.control.head orelse slot.Position{ .epoch = 0, .seq = 0 };
        ms.state = if (slot.Position.order(hb.head, my_head) != .lt) .member else .syncing;
        // One that only says its sender is still there puts off the time by
        // which it must be heard from, and changes nothing else a tick reads.
        if (before.state != ms.state or before.last_heard_ms == 0 or
            slot.Position.order(before.head, hb.head) != .eq) self.stirred = true;
        // Gap catch-up: the peer is ahead of me.
        if (slot.Position.order(hb.head, my_head) == .gt) {
            const conn = ms.conn_id orelse return;
            _ = self.requestSync(conn, self.node.control.journal_id, my_head) catch false;
        }
    }

    // -- sync ----------------------------------------------------------------

    /// Records that a broadcast for `journal_id` was dropped while this
    /// member was backfilling, by making sure the journal has a sync cursor
    /// the backfill will drain.
    ///
    /// Without it a member can lose a record permanently. The backfill asks
    /// for a journal from its head, is served an empty page, and drops that
    /// journal's cursor; the leader then slots a new record and broadcasts
    /// it; `onSlot` drops the broadcast because `syncing` is still set (it
    /// is cleared by the next tick's `driveBackfill`, not by the empty
    /// page). No later record on that journal ever arrives, so the
    /// `BadPrevHash` re-sync in `onSlot` never fires and `onHeartbeat`'s gap
    /// catch-up only compares the control head. The member stays one record
    /// behind for good, serving silently stale reads (bug
    /// 2026-08-29-syncing-drops-the-newest-broadcast, and the same shape as
    /// bug 2026-08-28-follower-data-gap-stale).
    ///
    /// An existing cursor is never moved: it is at or behind this point
    /// already, and rewinding it would re-fetch what is folded. A journal
    /// the fold does not know is skipped - `driveBackfill` only walks the
    /// journals the fold lists, so a cursor for any other would never be
    /// drained, and the control chain's own completion seeds it anyway.
    fn noteBackfillGap(self: *ClusterNode, journal_id: [16]u8) !void {
        if (self.sync_cursors.contains(journal_id)) return;
        if (self.foldFor(journal_id) == null) return;
        try self.sync_cursors.put(
            self.allocator,
            journal_id,
            self.headFor(journal_id).next(),
        );
    }

    /// Whether I am changing over to the chain of another member than this one.
    /// Then a third one that is ahead of me, as its heartbeats say, may still be
    /// on a chain that gives way too. Its records do not fit what I follow, and
    /// that would look as if the member I follow had changed chains.
    fn followsAnother(self: *ClusterNode, conn_id: u64) bool {
        if (!self.isSyncing()) return false;
        const followed = self.follow orelse return false;
        const cs = self.conns.getPtr(conn_id) orelse return false;
        return !std.mem.eql(u8, &(cs.member_id orelse return false), &followed);
    }

    fn requestSync(
        self: *ClusterNode,
        conn_id: u64,
        journal_id: [16]u8,
        from: slot.Position,
    ) !bool {
        if (self.sync_in_flight or self.yielding != null) return false;
        if (self.followsAnother(conn_id)) return false;
        if (self.talk) |*t| if (t.conn_id == conn_id) return false;
        self.asked_head = false;
        self.asked_from = from;
        self.behind_head = null;
        self.sync_in_flight = true;
        self.sync_started_at_ms = self.elapsedMs();
        self.askPage(conn_id, journal_id, from, provisional_page_bytes) catch {
            // The conn died mid-request; the failure detector will redial.
            self.sync_in_flight = false;
            return false;
        };
        return true;
    }

    fn askPage(
        self: *ClusterNode,
        conn_id: u64,
        journal_id: [16]u8,
        from: slot.Position,
        max_bytes: u32,
    ) !void {
        try self.sendMessage(conn_id, .{ .sync_req = .{
            .journal_id = journal_id,
            .from = from,
            .max_bytes = @min(max_bytes, net.framing.max_body_bytes),
        } });
        const cs = self.conns.getPtr(conn_id) orelse return;
        if (cs.pages_due == 0) cs.due_since_ms = self.elapsedMs();
        cs.pages_due += 1;
    }

    fn onSyncReq(self: *ClusterNode, conn_id: u64, r: message.SyncReq) !void {
        // A chainless member asks for "the control journal" before it knows
        // the id; the zeros id means exactly that.
        const journal_id: [16]u8 = if (std.mem.eql(
            u8,
            &r.journal_id,
            &(@as([16]u8, @splat(0))),
        ))
            self.node.control.journal_id
        else
            r.journal_id;
        if (std.mem.eql(u8, &journal_id, &(@as([16]u8, @splat(0))))) {
            try self.sendMessage(conn_id, .{ .sync_page = .{
                .journal_id = r.journal_id,
                .next = r.from,
                .records = &.{},
            } });
            return;
        }
        const head_len = 2 + 16 + 16 + 4;
        var page = try Page.init(self, head_len, r.max_bytes, r.from);
        defer page.body.deinit(self.allocator);
        const Ctx = struct { page: *Page, from: slot.Position };
        var ctx = Ctx{ .page = &page, .from = r.from };
        // A member that has everything asks for what lies behind the end, and one
        // whose chain differs for records that are not there.
        if (self.node.store.firstFrom(journal_id, r.from)) |first|
            self.node.store.scanFrom(journal_id, first, &ctx, struct {
                fn cb(c: *Ctx, sl: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
                    if (slot.Position.order(sl.position(), c.from) == .lt) return;
                    try c.page.add(sl, en);
                }
            }.cb) catch |err| switch (err) {
                // A journal this member has yet to hear of holds nothing here.
                error.StopServing, error.UnknownJournal => {},
                else => return err,
            };
        const body = page.body.items;
        message.encode(.{
            .sync_page = .{
                .journal_id = journal_id,
                .next = page.next,
                .records = &.{}, // already in place; their length goes last
            },
        }, body[0..head_len]);
        std.mem.writeInt(u32, body[head_len - 4 ..][0..4], @intCast(page.bytes), .little);
        try self.sendPage(conn_id, &page);
    }

    fn takeFrame(self: *ClusterNode, conn_id: u64, body: []const u8) void {
        // Operator refusals are acked inside the handler. Anything that still
        // errors here isolates the peer, not the loop.
        self.onFrame(conn_id, body) catch self.closeConn(conn_id);
        const more = self.more_behind orelse return;
        self.more_behind = null;
        self.askForMore(more.conn_id, more.journal_id);
    }

    /// Fetches what lies behind a page. A member that is not backfilling used to
    /// get one page per later broadcast, so one that had missed more than a page
    /// stayed behind until enough had been written after it.
    fn askForMore(self: *ClusterNode, conn_id: u64, journal_id: [16]u8) void {
        if (self.isSyncing()) return self.driveBackfill() catch self.fatal();
        const from = self.headFor(journal_id).next();
        _ = self.requestSync(conn_id, journal_id, from) catch {};
    }

    fn onSyncPage(self: *ClusterNode, conn_id: u64, p: message.SyncPage) !void {
        const due = if (self.conns.getPtr(conn_id)) |cs| due: {
            cs.pages_due -|= 1;
            cs.due_since_ms = self.elapsedMs();
            break :due cs.pages_due;
        } else 0;
        if (self.followsAnother(conn_id)) return; // asked for before that
        self.sync_in_flight = false;
        const asked_head = self.asked_head;
        if (self.yielding) |*y| {
            if (y.asked_on == conn_id and due == 0) try self.alignPage(p);
            return;
        }
        if (self.talk) |*t| if (t.conn_id == conn_id) {
            if (t.asked and due == 0 and self.isLeader()) try self.talkPage(p);
            return self.nextTalk();
        };
        defer self.compareHeads();
        if (asked_head and p.records.len == 0 and !self.isSyncing()) {
            // My leader has nothing where my head is.
            const peer = if (self.conns.get(conn_id)) |cs| cs.member_id orelse return else return;
            const mine = self.node.control.epoch orelse return;
            if (std.mem.eql(u8, &peer, &mine.leader)) return self.yieldTo(peer);
        }
        const before = self.headFor(p.journal_id);
        var off: usize = 0;
        // The control chain is still while a data journal's page is folded.
        const is_data = !std.mem.eql(u8, &p.journal_id, &self.node.control.journal_id);
        var ok: [Ahead.max]bool = undefined;
        var ahead: usize = Ahead.max;
        var look_up = false;
        defer if (look_up and !self.isSyncing()) self.reforwardQueue() catch {};
        while (off < p.records.len) : (ahead += 1) {
            if (is_data and ahead == Ahead.max) {
                ahead = 0;
                ok = @splat(false);
                self.checkRecords(p.records[off..], &ok);
            }
            const checked = is_data and ok[ahead];
            const rec = segment.decodeRecord(p.records[off..]) catch {
                self.closeConn(conn_id);
                return;
            };
            const e = rec.entry orelse {
                // A `retain = none` compacted record: the entry is gone by
                // design and only the slot is left, so the head advances
                // over it rather than folding an entry. Refusing the shape
                // outright stranded every backfill across a compacted
                // record (bug
                // 2026-08-28-sweep3-backfill-compacted-chain-loop).
                const raw = p.records[off .. off + rec.next_offset];
                const chained = self.applySlotOnly(p.journal_id, &rec.slot, raw) catch {
                    self.closeConn(conn_id);
                    return;
                };
                if (!chained) {
                    try self.onDivergence(conn_id, rec.slot.leader, false);
                    return;
                }
                // It may be the slot of one that waits in my queue.
                if (self.node.queue.queued_bytes != 0) look_up = true;
                off += rec.next_offset;
                continue;
            };
            // A gap-sync response can race broadcasts: records already
            // applied are skipped, never re-checked (the fold's dedup
            // cannot help — chain continuity fails first). A record at or
            // behind my head that the fold does NOT know means my head
            // advanced past a chain I never had — a divergence, not a
            // redelivery.
            const my_head = self.headFor(p.journal_id);
            if (slot.Position.order(rec.slot.position(), my_head) != .gt) {
                if (!try self.slotKnown(p.journal_id, &rec.slot)) {
                    try self.onDivergence(conn_id, rec.slot.leader, false);
                    return;
                }
                off += rec.next_offset;
                continue;
            }
            if (!std.mem.eql(
                u8,
                &rec.slot.prev_slot_hash,
                &self.headHashFor(p.journal_id),
            )) {
                // The peer's chain does not chain to mine: a healed
                // partition. Compute the survivor and act.
                try self.onDivergence(conn_id, rec.slot.leader, false);
                return;
            }
            // A term began over there since I had their control chain. (The
            // first page of a joiner tells it which journal that is.)
            const control_id = self.node.control.journal_id;
            const mine = if (self.node.control.epoch) |ep| ep.number else rec.slot.epoch;
            if (rec.slot.epoch > mine and !std.mem.eql(u8, &p.journal_id, &control_id)) {
                if (!self.isSyncing()) {
                    if (self.conns.getPtr(conn_id)) |cs| cs.compare = 0;
                    return;
                }
                try self.sync_cursors.put(self.allocator, control_id, self.headFor(control_id));
                return self.sync_cursors.put(self.allocator, p.journal_id, my_head);
            }
            // The epoch's liveness half (PRD 0003 *Epochs*): the claimed
            // leader must be what `leader(...)` returns for my liveness
            // view. A member that disagrees keeps its previous view — that
            // is a partition, and the merge resolves it.
            if (e.kind == .epoch and !try self.epochAccepted(&e, &rec.slot)) {
                return self.onDivergence(conn_id, rec.slot.leader, true);
            }
            // The record bytes the page carried are the exact on-disk form,
            // so the store appends them verbatim (no re-encode).
            const raw = p.records[off .. off + rec.next_offset];
            self.node.checked = checked and e.kind == .data;
            defer self.node.checked = false;
            self.node.applyReplicated(p.journal_id, &rec.slot, &e, false, raw) catch {
                self.closeConn(conn_id);
                return;
            };
            // A client or host awaiting this entry's slot: the broadcast
            // was dropped by the sync guard, so this apply is what must
            // post the ack/completion (bug
            // 2026-08-28-localappend-completion-lost).
            self.completePendingFor(&e);
            off += rec.next_offset;
            self.beatMeanwhile();
        }
        const after = self.headFor(p.journal_id);
        const grew = slot.Position.order(after, before) == .gt;
        // Whoever sent a page that ends at my head is not behind me. Its last
        // heartbeat may say so, because it is older, or because it was compared
        // with a chain that I have cut back since. Until the next one I would
        // take over the lead from it, and neither compare nor forward.
        if (!is_data and p.records.len != 0 and std.meta.eql(p.next, after.next())) {
            if (self.conns.get(conn_id)) |cs| if (cs.member_id) |id| {
                if (self.members.getPtr(id)) |ms| {
                    if (slot.Position.order(after, ms.head) == .gt) ms.head = after;
                    if (ms.state == .syncing) ms.state = .member;
                }
            };
        }
        // A page ends in front of a record that does not fit, however little is
        // on it, and one that starts at my head may hold nothing but that. Only
        // an empty page from behind my head says that this was all.
        if (!self.isSyncing()) {
            if (grew or (p.records.len != 0 and asked_head)) self.more_behind = .{
                .conn_id = conn_id,
                .journal_id = p.journal_id,
            };
        } else {
            // It was asked from my head on, so what it sent ends behind that.
            if (p.records.len != 0 and slot.Position.order(p.next, before) != .gt)
                return self.closeConn(conn_id);
            const asked_behind = slot.Position.order(self.asked_from, before) == .gt;
            if (grew or (p.records.len != 0 and !asked_behind)) {
                // My own head says how far I am, not the peer's cursor, so a
                // page that brings nothing cannot be asked for for ever (bug
                // 2026-08-31-sync-page-cursor-unvalidated).
                try self.sync_cursors.put(self.allocator, p.journal_id, after);
                self.behind_head = p.journal_id;
                self.more_behind = .{
                    .conn_id = conn_id,
                    .journal_id = p.journal_id,
                };
            } else if (p.records.len == 0 and before.epoch != 0 and !asked_behind) {
                // It does not have the record at my head.
                const cs = self.conns.get(conn_id) orelse return;
                if (cs.member_id) |peer| return self.yieldTo(peer);
            } else {
                _ = self.sync_cursors.remove(p.journal_id);
                // The control chain is done: the fold now knows the data
                // journals, so start each one — a joiner's data cursors are
                // never seeded at admission (the fold is still empty then).
                if (std.mem.eql(u8, &p.journal_id, &self.node.control.journal_id)) {
                    var it = self.node.control.journals.iterator();
                    while (it.next()) |kv| {
                        if (!self.sync_cursors.contains(kv.key_ptr.*)) {
                            try self.sync_cursors.put(
                                self.allocator,
                                kv.key_ptr.*,
                                self.headFor(kv.key_ptr.*),
                            );
                        }
                    }
                }
            }
        }
    }

    /// `Ahead` for the next records of a page.
    fn checkRecords(self: *ClusterNode, bytes: []const u8, ok: *[Ahead.max]bool) void {
        var records: [Ahead.max]segment.Record = undefined;
        var n: usize = 0;
        var off: usize = 0;
        while (n < records.len and off < bytes.len) : (n += 1) {
            records[n] = segment.decodeRecord(bytes[off..]) catch break;
            off += records[n].next_offset;
        }
        if (n > 1) chain.FoldState.verifyAhead(&self.node.control, records[0..n], ok[0..n]);
    }

    /// Folds a slot-only (`retain = none` compacted) record from a sync
    /// page: the fold head moves over it (`chain.advanceHead`) and the bytes
    /// are stored verbatim, so the record that chains to this slot is
    /// accepted now and again on reopen (`foldJournal` advances the head the
    /// same way). Returns false when the record does not chain to my head -
    /// a divergence for the caller to resolve. A record at or behind my head
    /// is a redelivery and returns true; unlike a full record there is no
    /// entry id to tell a redelivery from a divergence, so the position is
    /// the whole test.
    fn applySlotOnly(
        self: *ClusterNode,
        journal_id: [16]u8,
        sl: *const slot.Slot,
        record: []const u8,
    ) !bool {
        self.commit();
        const fold = self.foldFor(journal_id) orelse return error.UnknownJournal;
        if (slot.Position.order(sl.position(), self.headFor(journal_id)) != .gt)
            return self.slotKnown(journal_id, sl);
        if (!std.mem.eql(u8, &sl.prev_slot_hash, &self.headHashFor(journal_id))) return false;
        // The leader's signature over the slot is the only thing that pins a
        // slot-only record; the membership lives in the control fold even
        // when the record is a data journal's (chain.applyDataChecked).
        const slot_leader = self.node.control.memberEver(sl.leader) orelse
            return error.NotLeader;
        try chain.FoldState.verifySlotSignature(slot_leader, sl);
        try fold.checkChainContinuity(sl);
        try self.node.store.appendRecord(journal_id, sl.position(), record);
        try fold.advanceHead(sl);
        return true;
    }

    /// Whether the fold already knows an entry id (the dedup test for
    /// redelivery versus divergence).
    fn entryKnown(self: *ClusterNode, journal_id: [16]u8, id: entry.Id) bool {
        const fold = self.foldFor(journal_id) orelse return false;
        return fold.entries.contains(id);
    }

    /// Whether my chain has this very slot. That it has the entry is not enough:
    /// after a merge, two chains can have the same entry in different places.
    fn slotKnown(self: *ClusterNode, journal_id: [16]u8, sl: *const slot.Slot) !bool {
        const hash = slot.slotHash(sl);
        if (std.meta.eql(sl.position(), self.headFor(journal_id)))
            return std.mem.eql(u8, &hash, &self.headHashFor(journal_id));
        const mine = try self.node.store.slotAt(journal_id, sl.position()) orelse return false;
        return std.mem.eql(u8, &hash, &slot.slotHash(&mine));
    }

    /// The current head of a journal's fold.
    fn headFor(self: *ClusterNode, journal_id: [16]u8) slot.Position {
        const fold = self.foldFor(journal_id) orelse return .{ .epoch = 0, .seq = 0 };
        return fold.head orelse .{ .epoch = 0, .seq = 0 };
    }

    /// The current head hash of a journal's fold (for the divergence check).
    fn headHashFor(self: *ClusterNode, journal_id: [16]u8) [32]u8 {
        const fold = self.foldFor(journal_id) orelse return @as([32]u8, @splat(0));
        return fold.head_slot_hash;
    }

    // -- partition and merge -------------------------------------------------

    // -- settling a split ----------------------------------------------------
    //
    // Parts of a cluster that were cut off from each other each go on writing,
    // so when they meet again their chains differ. One chain stays, that of the
    // leader the election ranks higher, and the members of the other part give
    // way. Two rules keep every acknowledged entry:
    //
    // - Nobody drops anything before the leader of the chain that stays has
    //   said that it holds all of it. `merge_ack` says that, and answers
    //   nothing but an offer.
    // - Whatever is asked for may be asked for again. An entry the leader has
    //   is passed over, so a repeated merge writes nothing.
    //
    // The member that gives way is frozen from its offer on (`Yielding`): it
    // slots nothing, answers nothing, and keeps its chains on disk, where a
    // restart finds them different again. The leader (`Talk`) reads its chains
    // from the last record they share, slots what it lacks, and acks. Then the
    // other cuts back to a shared record, data first and the control chain
    // last, and follows as any member that is behind.
    //
    // A leader that finds the others hold all it holds, and more, was only
    // away: it follows them first, and is elected on top of their chain.

    /// A peer's record does not fit my chain; `peer_leader` slotted it. Or it
    /// `goes_on` from my chain, but into a term this member does not accept.
    fn onDivergence(
        self: *ClusterNode,
        conn_id: u64,
        peer_leader: [16]u8,
        goes_on: bool,
    ) !void {
        const mine = self.node.control.epoch orelse return;
        if (self.yielding != null) return;
        if (std.mem.eql(u8, &peer_leader, &mine.leader)) {
            // My own leader's chain, and mine holds something it lacks: an
            // entry that only I got before its author's leader was gone.
            if (std.mem.eql(u8, &mine.leader, &self.node.member_id)) return;
            return self.yieldTo(peer_leader);
        }
        const winner = self.chainThatStays(peer_leader) orelse {
            // The peer's branch leader is not a member: a forged chain.
            self.closeConn(conn_id);
            return;
        };
        if (winner == .b) return self.yieldTo(peer_leader);
        if (!self.isLeader()) {
            const cs = self.conns.get(conn_id) orelse return;
            const peer = cs.member_id orelse return;
            // Following it already, and it holds something else than I do. If
            // it does not lead, it will say who does.
            if (self.isSyncing()) return self.yieldTo(peer);
            // What my leader holds is what I should. If that goes on from my
            // chain, I only missed more than one term.
            if (std.mem.eql(u8, &peer, &mine.leader))
                return if (goes_on) self.followFrom(peer) else self.yieldTo(peer);
            // My leader settles it with every member of the other part. But it
            // may have gone over to them, so ask it.
            if (self.leaderConnId()) |leader| if (self.conns.getPtr(leader)) |ls| {
                ls.compare = 0;
                return;
            };
            return self.yieldTo(peer);
        }
        if (self.talk != null) return;
        const control_id = self.node.control.journal_id;
        self.talk = .{
            .conn_id = conn_id,
            .step = .look,
            .journal_id = control_id,
            .walk = .over(self.node.store.recordCount(control_id)),
        };
        const t = &self.talk.?;
        var it = self.node.control.journals.keyIterator();
        while (it.next()) |jid| try t.rest.append(self.allocator, jid.*);
        self.askTalk();
    }

    /// Mine (`a`) or that of `peer_leader`. The rank decides, unless one of the
    /// two leaders is gone: nobody could settle anything with that one.
    fn chainThatStays(self: *ClusterNode, peer_leader: [16]u8) ?epoch.Winner {
        const winner = self.survivorVs(peer_leader) orelse return null;
        const mine = self.isThere(self.node.control.epoch.?.leader);
        const theirs = self.isThere(peer_leader);
        if (mine == theirs) return winner;
        return if (mine) .a else .b;
    }

    fn isThere(self: *ClusterNode, id: [16]u8) bool {
        if (std.mem.eql(u8, &id, &self.node.member_id)) return true;
        const ms = self.members.get(id) orelse return false;
        return ms.state != .lost;
    }

    /// Whether a chain led by `a` stays rather than one led by `b`.
    fn outranks(self: *ClusterNode, a: [16]u8, b: [16]u8) bool {
        const a_view = self.viewOf(a) orelse return false;
        const b_view = self.viewOf(b) orelse return false;
        return election.compareRank(self.electionInputs(), a_view, b_view) == .lt;
    }

    /// Asks a member that has just connected, or that this one has caught up
    /// from, for what it has at my heads and behind them: the control chain,
    /// and from my leader each data journal as well. One question at a time;
    /// the answers go the way of every other page.
    fn compareHeads(self: *ClusterNode) void {
        if (self.isSyncing() or self.sync_in_flight) return;
        // The rest of a full page comes first: with another question on its
        // way it is not asked for, and nothing else would say it is missing.
        if (self.more_behind != null) return;
        const head = self.node.control.head orelse return;
        const mine = self.node.control.epoch orelse return;
        _ = self.forwardConn(); // with a new leader, or on a new connection to it
        var it = self.conns.iterator();
        while (it.next()) |kv| {
            const cs = kv.value_ptr;
            const n = cs.compare orelse continue;
            const peer = cs.member_id orelse continue;
            if (cs.closing) continue;
            // One that is behind me asks by itself, and may not know the
            // journal yet.
            const ms = self.members.getPtr(peer) orelse continue;
            if (slot.Position.order(ms.head, head) == .lt) continue;
            self.stirred = true;
            var journal_id = self.node.control.journal_id;
            var from = head;
            if (n > 0) {
                const leads = std.mem.eql(u8, &mine.leader, &peer);
                var ids = self.node.control.journals.keyIterator();
                for (1..n) |_| _ = ids.next();
                const next_id = if (leads) ids.next() else null;
                journal_id = if (next_id) |id| id.* else {
                    cs.compare = null;
                    if (!leads) continue;
                    self.settled = .{ .conn_id = kv.key_ptr.*, .epoch = mine.number };
                    self.reforwardQueue() catch {};
                    return;
                };
                from = self.headFor(journal_id);
            }
            const empty = from.epoch == 0;
            if (empty) from = first_position;
            if (self.requestSync(kv.key_ptr.*, journal_id, from) catch false) {
                cs.compare = n + 1;
                self.asked_head = !empty;
            }
            return;
        }
    }

    /// Where a write of mine may go now. A leader takes an author's entries in
    /// their order only, so before the next one it has to have the earlier
    /// ones: those that my chain has and its chain lacks, which comparing the
    /// heads brings out, and those that are still queued.
    fn forwardConn(self: *ClusterNode) ?u64 {
        if (self.isSyncing()) return null;
        const conn_id = self.leaderConnId() orelse return null;
        const cs = self.conns.getPtr(conn_id) orelse return null;
        const number = self.epochNumber();
        if (self.settled) |at| if (at.conn_id == conn_id and at.epoch == number) return conn_id;
        if (cs.compare == null) cs.compare = 0;
        self.stirred = true;
        return null;
    }

    // -- the leader of the chain that stays --

    fn onMergeOffer(self: *ClusterNode, conn_id: u64, offer: message.MergeOffer) !void {
        const mine = self.node.control.epoch orelse {
            self.closeConn(conn_id);
            return;
        };
        if (self.yielding != null) return;
        if (!std.mem.eql(u8, &offer.branch_leader, &mine.leader)) {
            const winner = self.chainThatStays(offer.branch_leader) orelse {
                self.closeConn(conn_id);
                return;
            };
            if (winner == .b) return self.yieldTo(offer.branch_leader);
        }
        if (!self.isLeader()) {
            // The record that made it offer may be from an earlier term. This
            // says who leads now. Behind myself, I would not know: it offers
            // again, and nothing is lost by waiting.
            if (!self.isSyncing()) try self.showHead(conn_id);
            return;
        }
        if (self.talk) |*t| if (t.conn_id == conn_id) {
            if (t.step != .look) return; // reading it already
            self.endTalk();
        };
        if (std.mem.indexOfScalar(u64, self.offers.items, conn_id) != null) return;
        try self.offers.append(self.allocator, conn_id);
        self.nextTalk();
    }

    /// Takes up the next offer, or asks again for what could not be asked for.
    fn nextTalk(self: *ClusterNode) void {
        if (!self.isLeader()) return self.dropTalks();
        const control_id = self.node.control.journal_id;
        while (self.talk == null and self.offers.items.len != 0) {
            const conn_id = self.offers.orderedRemove(0);
            if (!self.conns.contains(conn_id)) continue;
            self.talk = .{
                .conn_id = conn_id,
                .step = .seek,
                .journal_id = control_id,
                .walk = .over(self.node.store.recordCount(control_id)),
            };
        }
        self.askTalk();
    }

    fn endTalk(self: *ClusterNode) void {
        const t = if (self.talk) |*t| t else return;
        t.rest.deinit(self.allocator);
        t.branch.deinit(self.allocator);
        t.theirs.deinit(self.allocator);
        self.talk = null;
        for (self.merge_pending_leaves.items) |en| self.allocator.free(en.payload);
        self.merge_pending_leaves.clearRetainingCapacity();
    }

    /// Only the leader slots. Those that offered do so again, to who leads.
    fn dropTalks(self: *ClusterNode) void {
        self.endTalk();
        self.offers.clearRetainingCapacity();
    }

    fn askTalk(self: *ClusterNode) void {
        const t = if (self.talk) |*t| t else return;
        if (t.asked) return;
        const cs = self.conns.getPtr(t.conn_id) orelse return self.endTalk();
        if (cs.closing) return self.endTalk();
        if (cs.pages_due != 0) return; // an older answer comes first
        const from = if (t.step == .fetch)
            t.from
        else
            self.node.store.nthPosition(t.journal_id, t.walk.at().?).?;
        const max_bytes: u32 = if (t.step == .fetch) provisional_page_bytes else 1;
        self.askPage(t.conn_id, t.journal_id, from, max_bytes) catch return self.endTalk();
        t.asked = true;
    }

    /// Whether a page starts with my own record number `at`.
    fn sameRecord(self: *ClusterNode, p: *const message.SyncPage, at: usize) !bool {
        const position = self.node.store.nthPosition(p.journal_id, at) orelse return false;
        if (p.records.len == 0) return false;
        const theirs = segment.decodeRecord(p.records) catch return error.CorruptMergeBranch;
        if (slot.Position.order(theirs.slot.position(), position) != .eq) return false;
        const mine = try self.node.store.slotAt(p.journal_id, position) orelse return false;
        return std.mem.eql(u8, &slot.slotHash(&mine), &slot.slotHash(&theirs.slot));
    }

    fn talkPage(self: *ClusterNode, p: message.SyncPage) !void {
        const t = &self.talk.?;
        t.asked = false;
        self.stirred = true;
        if (!std.mem.eql(u8, &p.journal_id, &t.journal_id)) return error.CorruptMergeBranch;
        switch (t.step) {
            .look => {
                // They lack something of mine, so my chain stays, and they have
                // to notice: any record of mine that is not theirs says so.
                if (!try self.sameRecord(&p, t.walk.at().?)) {
                    const conn_id = t.conn_id;
                    self.endTalk();
                    return self.showHead(conn_id);
                }
                while (t.rest.pop()) |jid| {
                    t.walk = .over(self.node.store.recordCount(jid));
                    if (t.walk.at() == null) continue;
                    t.journal_id = jid;
                    return;
                }
                return self.fallIn(t.conn_id);
            },
            .seek => {
                t.walk.note(try self.sameRecord(&p, t.walk.at().?));
                if (t.walk.at() != null) return;
                t.step = .fetch;
                t.from = first_position;
                const shared = self.node.store.nthPosition(t.journal_id, t.walk.shared) orelse
                    return;
                t.from = shared.next();
                if (std.mem.eql(u8, &t.journal_id, &self.node.control.journal_id))
                    try self.noteTheirs(shared);
            },
            .fetch => {
                if (p.records.len == 0) return self.talkNext();
                if (slot.Position.order(p.next, t.from) != .gt) return error.CorruptMergeBranch;
                t.from = p.next;
                try self.takeRecords(p.records);
            },
        }
    }

    /// The data journals that were there before the chains parted.
    fn noteTheirs(self: *ClusterNode, shared: slot.Position) !void {
        var it = self.node.control.journals.iterator();
        while (it.next()) |kv| {
            if (slot.Position.order(kv.value_ptr.created_at, shared) == .gt) continue;
            try self.talk.?.theirs.put(self.allocator, kv.key_ptr.*, {});
        }
    }

    /// Slots what my chain lacks, in their order. Control entries wait until
    /// all of them are here, because the `merge` entry comes before them.
    fn takeRecords(self: *ClusterNode, records: []const u8) !void {
        const t = &self.talk.?;
        const is_control = std.mem.eql(u8, &t.journal_id, &self.node.control.journal_id);
        var off: usize = 0;
        while (off < records.len) {
            const rec = segment.decodeRecord(records[off..]) catch
                return error.CorruptMergeBranch;
            const raw = records[off..][0..rec.next_offset];
            off += rec.next_offset;
            // A checkpoint of theirs erased the entry, so there is none to keep.
            const en = rec.entry orelse continue;
            if (is_control and en.kind == .create_journal) {
                const made = try chain.decodeCreateJournalPayload(self.allocator, en.payload);
                defer made.deinit(self.allocator);
                try t.theirs.put(self.allocator, made.journal_id, {});
            }
            if (self.entryKnown(t.journal_id, en.id())) continue;
            if (is_control) {
                try t.branch.appendSlice(self.allocator, raw);
            } else {
                _ = self.slotAndBroadcast(&en, true) catch |err| {
                    // Another member of that branch came first, with a chain
                    // in which this one was erased and later ones were not.
                    if (err != error.DuplicateConflict) return err;
                    if (!try self.mayBeErased(rec.slot.slot_ts_ms, &en)) return err;
                    continue;
                };
                self.completePendingFor(&en);
            }
        }
    }

    /// Whether a checkpoint on another branch can have erased this entry, which
    /// was slotted there at `slot_ts_ms`: it has expired, or its author marked
    /// it stale, and the journal's settings let go of such entries.
    fn mayBeErased(self: *ClusterNode, slot_ts_ms: u64, en: *const entry.Entry) !bool {
        const fold = self.foldFor(en.journal) orelse return false;
        if (en.kind != .data) {
            // v0.12.0 members gave numbers out twice when they started again. What
            // the later entry did to its branch is over, and for these kinds that
            // is nothing the merged chain would miss.
            const last = if (fold.authors.get(en.author)) |a| a.last_seq else 0;
            return switch (en.kind) {
                .epoch, .merge, .join, .settings, .checkpoint, .stale => last >= en.author_seq,
                .data, .genesis, .create_journal, .leave => false,
            };
        }
        const cleanup = expiry.cleansStale(&fold.settings);
        if (expiry.expiresAt(slot_ts_ms, en.ttl_ms, &fold.settings)) |at| {
            const goes = cleanup or expiry.action(&fold.settings) == .delete;
            if (goes and at <= self.nowMs()) return true;
        }
        if (!cleanup) return false;
        const Ctx = struct { target: entry.Id, marked: bool = false };
        var ctx = Ctx{ .target = en.id() };
        try self.node.store.streamFrom(en.journal, first_position, &ctx, struct {
            fn cb(c: *Ctx, _: *const slot.Slot, found: ?*const entry.Entry) anyerror!void {
                const mark = found orelse return;
                if (mark.kind != .stale or mark.payload_omitted) return;
                if (!std.mem.eql(u8, &mark.author, &c.target.author)) return;
                const payload = chain.decodeStalePayload(mark.payload) catch return;
                if (std.meta.eql(payload.target, c.target)) c.marked = true;
            }
        }.cb);
        return ctx.marked;
    }

    /// One journal is read. The next one, or the ack.
    fn talkNext(self: *ClusterNode) !void {
        const t = &self.talk.?;
        if (std.mem.eql(u8, &t.journal_id, &self.node.control.journal_id)) {
            try self.slotBranch();
            for (t.theirs.keys()) |jid| {
                if (self.node.journals.contains(jid)) try t.rest.append(self.allocator, jid);
            }
        }
        if (t.rest.pop()) |jid| {
            t.journal_id = jid;
            t.walk = .over(self.node.store.recordCount(jid));
            t.from = first_position;
            t.step = if (t.walk.at() == null) .fetch else .seek;
            return;
        }
        // Last, so that no leave removes the author of an entry above (bug
        // 2026-08-29-merge-data-reslot-refusals).
        try self.reSlotDeferredLeaves();
        // Each of them has been synced here, so the other may let go.
        self.sendMessage(t.conn_id, .merge_ack) catch {};
        self.endTalk();
    }

    /// Slots their control entries behind a `merge` entry, except the leaves,
    /// which come after the data.
    fn slotBranch(self: *ClusterNode) !void {
        const records = self.talk.?.branch.items;
        if (records.len == 0) return;
        var head: slot.Position = undefined;
        var off: usize = 0;
        while (off < records.len) {
            const rec = segment.decodeRecord(records[off..]) catch unreachable;
            head = rec.slot.position();
            off += rec.next_offset;
        }
        var buf: [16]u8 = undefined;
        epoch.encodeMergePayload(.{ .branch_epoch = head.epoch, .branch_seq = head.seq }, &buf);
        _ = try self.authorControl(.merge, &buf);
        off = 0;
        while (off < records.len) {
            const rec = segment.decodeRecord(records[off..]) catch unreachable;
            off += rec.next_offset;
            const en = rec.entry.?;
            if (en.kind != .leave) {
                _ = self.slotAndBroadcast(&en, true) catch |err| {
                    // Its author never heard that this join was slotted, and
                    // wrote on. The newcomer asks to be admitted again.
                    if (en.kind == .join and err == error.DuplicateConflict) continue;
                    return err;
                };
                continue;
            }
            var copy = en;
            copy.payload = try self.allocator.dupe(u8, en.payload);
            errdefer self.allocator.free(copy.payload);
            try self.merge_pending_leaves.append(self.allocator, copy);
        }
    }

    /// They hold all I hold: follow them, then lead again from there.
    fn fallIn(self: *ClusterNode, conn_id: u64) !void {
        const cs = self.conns.get(conn_id) orelse return self.endTalk();
        self.commit();
        self.endTalk();
        try self.followFrom(cs.member_id);
    }

    fn followFrom(self: *ClusterNode, member_id: ?[16]u8) !void {
        self.dropTalks();
        self.follow = member_id;
        self.setSyncing(true);
        self.sync_in_flight = false;
        self.sync_cursors.clearRetainingCapacity();
        const control_id = self.node.control.journal_id;
        try self.sync_cursors.put(self.allocator, control_id, self.headFor(control_id));
        try self.driveBackfill();
    }

    /// Sends the last record of my control chain. To a member of the other
    /// part it is a record that does not fit, and says who leads here. Not an
    /// epoch entry of a branch I merged: v0.12.0 takes its author for the
    /// leader.
    fn showHead(self: *ClusterNode, conn_id: u64) !void {
        const cs = self.conns.get(conn_id) orelse return;
        const Ctx = struct { self: *ClusterNode, body: ?[]u8 = null };
        var ctx = Ctx{ .self = self };
        defer if (ctx.body) |body| self.allocator.free(body);
        try self.node.store.scan(self.node.control.journal_id, &ctx, struct {
            fn cb(c: *Ctx, sl: *const slot.Slot, found: ?*const entry.Entry) anyerror!void {
                const en = found orelse return;
                if (en.kind == .epoch and !std.mem.eql(u8, &en.author, &sl.leader)) return;
                const body = try slotFrame(c.self.allocator, sl, en, false);
                if (c.body) |old| c.self.allocator.free(old);
                c.body = body;
            }
        }.cb);
        if (ctx.body) |body| cs.conn.send(self.io, body) catch {};
    }

    // -- a member whose chain gives way --

    fn yieldTo(self: *ClusterNode, leader: [16]u8) !void {
        if (self.yielding != null or std.mem.eql(u8, &leader, &self.node.member_id)) return;
        // The chain I was changing over to has changed. What I offer is mine.
        if (self.aside) try self.putBack();
        self.commit();
        self.dropTalks();
        self.sync_cursors.clearRetainingCapacity();
        self.follow = null;
        self.yielding = .{ .to = leader };
        self.settled = null; // what is broadcast meanwhile is dropped
        self.setSyncing(true);
        self.stirred = true;
        try self.driveYield();
    }

    /// Offers my chains until they are taken, then cuts them back.
    fn driveYield(self: *ClusterNode) !void {
        const y = &self.yielding.?;
        const ms = self.members.getPtr(y.to) orelse return self.takeBack();
        if (ms.state == .lost) return self.takeBack();
        const conn_id = ms.conn_id orelse return;
        if (y.acked) return self.askAlign(conn_id);
        const now = self.elapsedMs();
        if (y.offered_on == conn_id and now -| y.offered_at_ms < sync_response_timeout_ms) return;
        // No answer to several: it may not lead any more. Start over with what
        // the others send now.
        if (y.offers == 3) return self.takeBack();
        const mine = self.node.control.epoch orelse return self.takeBack();
        y.offers += 1;
        y.offered_at_ms = now;
        y.stamp = self.headsStamp();
        try self.sendMessage(conn_id, .{ .merge_offer = .{
            .branch_leader = mine.leader,
            .branch_head = self.node.control.head orelse return self.takeBack(),
        } });
        y.offered_on = conn_id;
    }

    fn headsStamp(self: *ClusterNode) u64 {
        var hash = std.hash.Wyhash.init(0);
        hash.update(&self.node.control.head_slot_hash);
        var it = self.node.journals.valueIterator();
        while (it.next()) |js| hash.update(&js.*.fold.head_slot_hash);
        return hash.final();
    }

    /// Goes on with my own chain: the member it gave way to is gone, or does
    /// not answer. Nothing has been cut yet.
    fn takeBack(self: *ClusterNode) !void {
        self.yielding.?.deinit(self.allocator);
        self.yielding = null;
        self.setSyncing(false);
        self.stirred = true;
        try self.reforwardQueue();
    }

    fn onMergeAck(self: *ClusterNode, conn_id: u64) !void {
        // It answers an offer, on the connection the offer went out on, once.
        // The frame has no body to authenticate, so that is the whole check
        // (bug 2026-08-29-merge-ack-unauthenticated).
        const y = if (self.yielding) |*y| y else return;
        if (y.acked or y.offered_on != conn_id) return;
        if (y.stamp != self.headsStamp()) {
            y.offered_on = null; // more than was offered: offer again
            return self.driveYield();
        }
        const count = 1 + self.node.control.journals.count();
        try y.rest.ensureUnusedCapacity(self.allocator, count);
        try y.cuts.ensureUnusedCapacity(self.allocator, count);
        y.rest.appendAssumeCapacity(self.node.control.journal_id);
        var it = self.node.control.journals.keyIterator();
        while (it.next()) |jid| y.rest.appendAssumeCapacity(jid.*);
        y.acked = true;
        try self.alignNext();
    }

    /// The next journal to compare, or all of them have been.
    fn alignNext(self: *ClusterNode) !void {
        const y = &self.yielding.?;
        while (y.rest.pop()) |jid| {
            y.walk = .over(self.node.store.recordCount(jid));
            if (y.walk.at() == null) continue;
            y.journal_id = jid;
            y.asked_on = null;
            return self.driveYield();
        }
        const to = y.to;
        const cuts = y.cuts;
        y.cuts = .empty;
        y.deinit(self.allocator);
        self.yielding = null;
        defer {
            var list = cuts;
            list.deinit(self.allocator);
        }
        if (cuts.items.len != 0 and !try self.cutBack(cuts.items)) return;
        try self.followFrom(to);
    }

    fn askAlign(self: *ClusterNode, conn_id: u64) !void {
        const y = &self.yielding.?;
        if (y.asked_on == conn_id) return;
        const cs = self.conns.getPtr(conn_id) orelse return;
        if (cs.closing or cs.pages_due != 0) return;
        const from = self.node.store.nthPosition(y.journal_id, y.walk.at().?).?;
        try self.askPage(conn_id, y.journal_id, from, 1);
        y.asked_on = conn_id;
    }

    fn alignPage(self: *ClusterNode, p: message.SyncPage) !void {
        const y = &self.yielding.?;
        y.asked_on = null;
        if (!std.mem.eql(u8, &p.journal_id, &y.journal_id)) return error.CorruptMergeBranch;
        y.walk.note(try self.sameRecord(&p, y.walk.at().?));
        if (y.walk.at() != null) return self.driveYield();
        const keep = y.walk.shared;
        // Every member's control chain starts with the same genesis.
        if (keep == 0 and std.mem.eql(u8, &y.journal_id, &self.node.control.journal_id))
            return error.CorruptMergeBranch;
        if (keep != self.node.store.recordCount(y.journal_id))
            y.cuts.appendAssumeCapacity(.{ .journal_id = y.journal_id, .keep = keep });
        return self.alignNext();
    }

    /// Cuts my chains back to what both share. Until all of what is cut off has
    /// come back with the other chain it is set aside, and so are the entries
    /// that wait in my queue. False if that did not work out.
    fn cutBack(self: *ClusterNode, cuts: []const store.Store.Cut) !bool {
        try self.keepMySeq();
        self.aside = true;
        self.node.keep_queued = true;
        self.settled = null;
        self.changeStore(cuts) catch {
            // The disk, or the other side went back behind a record I compared
            // earlier, and what is left does not fit together.
            try self.putBack();
            return false;
        };
        return true;
    }

    fn changeStore(self: *ClusterNode, shared: []const store.Store.Cut) !void {
        var cuts: std.ArrayListUnmanaged(store.Store.Cut) = .empty;
        defer cuts.deinit(self.allocator);
        try cuts.appendSlice(self.allocator, shared);
        const control_id = self.node.control.journal_id;
        for (shared) |cut| if (std.mem.eql(u8, &cut.journal_id, &control_id)) {
            // The other side may have data records of a term that it does not
            // have, word for word. They can not stay without that term.
            const last = self.node.store.nthPosition(control_id, cut.keep).?;
            var control = try self.node.controlUntil(last);
            defer control.deinit();
            var it = self.node.journals.keyIterator();
            while (it.next()) |jid| {
                const fits = try self.node.fitting(jid.*, &control);
                const known = for (cuts.items) |*c| {
                    if (std.mem.eql(u8, &c.journal_id, jid)) break c;
                } else null;
                if (known) |c| {
                    c.keep = @min(c.keep, fits);
                } else if (fits != self.node.store.recordCount(jid.*)) {
                    try cuts.append(self.allocator, .{ .journal_id = jid.*, .keep = fits });
                }
            }
        };
        try self.node.store.setAside(cuts.items);
        try self.node.refold();
        if (!self.node.foldsAll()) return error.BadPosition;
    }

    /// Undoes `cutBack`: my chains and my queue are what they were then.
    fn putBack(self: *ClusterNode) !void {
        // Not on with half a chain. The next start puts it back.
        errdefer self.fatal();
        try self.node.store.takeAsideBack();
        try self.node.refold();
        self.aside = false;
        self.node.keep_queued = false;
        self.settled = null;
        self.forwarded_on = null;
        self.follow = null;
        self.sync_cursors.clearRetainingCapacity();
        self.setSyncing(false);
        self.stirred = true;
        try self.resetMySeq();
    }

    /// Numbers only ever go up while this member runs.
    fn keepMySeq(self: *ClusterNode) !void {
        const control_id = self.node.control.journal_id;
        try self.my_seq.put(self.allocator, control_id, self.nextAuthorSeq(control_id));
        var it = self.node.journals.keyIterator();
        while (it.next()) |jid| {
            try self.my_seq.put(self.allocator, jid.*, self.nextAuthorSeq(jid.*));
        }
    }

    /// Which branch survives, mine (`.a`) or the peer's (`.b`); null when
    /// this member has no chain of its own to compare, or when the peer's
    /// branch leader is not a member (forged). Both answers make the caller
    /// drop the connection, which is the right response to a `merge_offer`
    /// aimed at a member that has nothing to merge.
    ///
    /// The chain check is here rather than at each caller because
    /// `onDivergence` guarded it and `onMergeOffer` did not, and the unwrap
    /// below turned one `merge_offer` frame from any admitted peer into an
    /// abort of a still-backfilling member (bug
    /// 2026-08-30-chainless-merge-offer-panic).
    fn survivorVs(self: *ClusterNode, peer_leader: [16]u8) ?epoch.Winner {
        const inputs = self.electionInputs();
        const my_epoch = self.node.control.epoch orelse return null;
        const my_leader = my_epoch.leader;
        const my_view = self.viewOf(my_leader) orelse return null;
        const peer_view = self.viewOf(peer_leader) orelse return null;
        return epoch.survivor(
            inputs,
            .{ .leader = my_leader, .leader_view = my_view },
            .{ .leader = peer_leader, .leader_view = peer_view },
        );
    }

    /// One member's election view from the fold's member table.
    fn viewOf(self: *ClusterNode, id: [16]u8) ?election.View {
        for (self.node.control.members.items) |m| {
            if (std.mem.eql(u8, &m.id, &id)) {
                // The target's own advertised head, like viewsFor (bug
                // 2026-08-28-sweep3-freshest-tiebreak-dead).
                const last_ack = if (std.mem.eql(u8, &id, &self.node.member_id))
                    self.node.control.head orelse slot.Position{ .epoch = 0, .seq = 0 }
                else if (self.members.get(id)) |ms|
                    ms.head
                else
                    slot.Position{ .epoch = 0, .seq = 0 };
                return .{
                    .id = m.id,
                    .seniority = m.seniority,
                    .address = m.address,
                    .state = .member,
                    .last_ack = last_ack,
                };
            }
        }
        return null;
    }

    /// Re-slots the control `leave` entries deferred by doMergeControl,
    /// chained after the data branches — the merge's last act, so a leave
    /// never removes a member whose losing-branch data is still ahead of it
    /// (bug 2026-08-29-merge-data-reslot-refusals).
    fn reSlotDeferredLeaves(self: *ClusterNode) !void {
        if (self.merge_pending_leaves.items.len == 0) return;
        const control_id = self.node.control.journal_id;
        const fold = &self.node.control;
        var prev_hash = fold.head_slot_hash;
        var seq: u64 = if (fold.head) |h|
            if (h.epoch == self.node.control.epoch.?.number) h.seq + 1 else 1
        else
            1;
        // Drain from the front: an entry is in the list exactly while its
        // payload is still owned, so an error part-way through leaves the
        // rest of the list intact and no freed payload behind it. Freeing
        // in the loop while clearing only at the end left every already
        // freed entry in the list, and the next free of it - `deinit`,
        // `onPeerGone`, or the next `doMergeControl` - was a double free
        // (bug 2026-08-29-merge-deferred-leaves-double-free).
        while (self.merge_pending_leaves.items.len > 0) {
            const en = self.merge_pending_leaves.items[0];
            const sl = try self.reslot(&en, prev_hash, seq, self.node.control.last_slot_ts_ms);
            try self.node.applyReplicated(control_id, &sl, &en, true, null);
            self.broadcastToMembers(.{ .slot = .{
                .reslotted = true,
                .record = &.{},
                .sl = sl,
                .en = en,
            } });
            prev_hash = slot.slotHash(&sl);
            seq += 1;
            _ = self.merge_pending_leaves.orderedRemove(0);
            self.allocator.free(en.payload);
        }
    }

    /// A merge re-slot: the losing entry's unchanged bytes in a new slot
    /// signed by me, chained to `prev_hash` at `seq` (the simulator's
    /// reslot, PRD 0003 *Partition and merge*).
    fn reslot(
        self: *ClusterNode,
        en: *const entry.Entry,
        prev_hash: [32]u8,
        seq: u64,
        last_ts: u64,
    ) !slot.Slot {
        var sl = slot.Slot{
            .epoch = self.node.control.epoch.?.number,
            .seq = seq,
            // The live slot path clamps to the fold's last timestamp; a
            // regressed clock must not produce a re-slotted record older
            // than the fold's head (bug
            // 2026-08-29-merge-reslot-timestamp-unclamped).
            .slot_ts_ms = @max(self.nowMs(), last_ts),
            .entry_hash = entry.entryHash(en),
            .prev_slot_hash = prev_hash,
            .leader = self.node.member_id,
            .signature = undefined,
        };
        sl.signature = (try slot.signWith(try self.node.key(), &sl)).toBytes();
        return sl;
    }

    // -- reads ---------------------------------------------------------------

    fn onReadReq(self: *ClusterNode, conn_id: u64, r: message.ReadReq) !void {
        const jid = self.node.journalIdByName(r.journal) orelse {
            // Refuse with a named refusal, matching the local read's
            // UnknownJournal, instead of answering with silent empty output
            // (bug 2026-08-28-sweep3-wire-read-unknown-journal).
            try self.sendMessage(conn_id, .{ .read_page = .{
                .next = .{ .epoch = 0, .seq = 0 },
                .records = &.{},
                .refusal = "unknown_journal",
            } });
            return;
        };
        const head_len = 2 + 16 + 4;
        const tail_len = 2; // an empty refusal
        const end: slot.Position = .{ .epoch = 0, .seq = 0 };
        var page = try Page.init(self, head_len, r.max_bytes, end);
        defer page.body.deinit(self.allocator);
        const from: ?slot.Position = if (r.from.epoch == 0 and r.from.seq == 0) null else r.from;
        var stopped = false;
        self.node.readRange(
            jid,
            from,
            null,
            r.include_stale,
            r.include_expired,
            &page,
            Page.add,
        ) catch |err| switch (err) {
            error.StopServing => stopped = true,
            else => return err,
        };
        var empty: [head_len + tail_len]u8 = undefined;
        const next = if (stopped) page.next else end;
        message.encode(.{ .read_page = .{ .next = next, .records = &.{} } }, &empty);
        std.mem.writeInt(u32, empty[head_len - 4 ..][0..4], @intCast(page.bytes), .little);
        page.body.items[0..head_len].* = empty[0..head_len].*;
        try page.body.appendSlice(self.allocator, empty[head_len..]);
        try self.sendPage(conn_id, &page);
    }

    /// The member listing (`coppiz members` over the wire): the control
    /// fold's members, in fold order (seniority), plus this node's epoch
    /// and leader view.
    fn onMembersReq(self: *ClusterNode, conn_id: u64) !void {
        const fold = &self.node.control;
        const infos = try self.allocator.alloc(message.MemberInfo, fold.members.items.len);
        defer self.allocator.free(infos);
        for (fold.members.items, infos) |m, *info| {
            info.* = .{ .id = m.id, .seniority = m.seniority, .address = m.address };
        }
        try self.sendMessage(conn_id, .{ .members_page = .{
            .epoch = if (fold.epoch) |e| e.number else 0,
            .leader = if (fold.epoch) |e| e.leader else @as([16]u8, @splat(0)),
            .members = infos,
        } });
    }

    // -- settings ------------------------------------------------------------

    fn onSettings(self: *ClusterNode, conn_id: u64, s: message.Settings) !void {
        const jid = self.node.journalIdByName(s.journal) orelse {
            try self.ackClient(conn_id, null, "unknown_journal");
            return;
        };
        if (!self.isLeader()) {
            try self.ackClient(conn_id, null, "not_leader");
            return;
        }
        // A settings change is a write, so the stall covers it too -
        // including the one an operator would reach for to end the stall.
        // That is the recorded cost of `reconfigurable` living in the chain:
        // only a leader can author it, and the offline procedure exists for
        // exactly this ([RFC 0014](../../docs/rfcs/0014-offline-reconfigure.md)).
        if (self.electsNobody() catch |err| {
            try self.ackClient(conn_id, null, clientRefusalName(err));
            return;
        }) {
            try self.ackClient(conn_id, null, no_leader_refusal);
            return;
        }
        const changes = settings_fold.decodeChanges(self.allocator, s.changes, null) catch {
            try self.ackClient(conn_id, null, "invalid_settings");
            return;
        };
        defer {
            for (changes) |c| c.deinit(self.allocator);
            self.allocator.free(changes);
        }
        const is_control = std.mem.eql(u8, &jid, &self.node.control.journal_id);
        const payload = settings_fold.SettingsPayload{
            .scope = if (is_control) .cluster else .journal,
            .journal_id = if (is_control) @as([16]u8, @splat(0)) else jid,
            .changes = changes,
        };
        const buf = try self.allocator.alloc(u8, settings_fold.payloadLen(payload));
        defer self.allocator.free(buf);
        try settings_fold.encodePayload(payload, buf);
        // Journal-scoped changes are entries in the journal's own chain
        // (PRD 0004); cluster-scoped ones live in the control journal's.
        const authored =
            (if (is_control)
                self.authorControl(.settings, buf)
            else
                self.authorControlFold(
                    &self.node.journals.get(jid).?.fold,
                    .settings,
                    buf,
                )) catch |err| switch (err) {
                // A refused change must reach the caller as an ack, not leave
                // it waiting for a slot that never comes (a frozen leadership
                // key, an invalid value, a scope mismatch).
                error.NotLiveChangeable => {
                    try self.ackClient(conn_id, null, "not_live_changeable");
                    return;
                },
                error.InvalidSettings, error.ScopeMismatch => {
                    try self.ackClient(conn_id, null, "invalid_settings");
                    return;
                },
                else => {
                    try self.ackClient(conn_id, null, clientRefusalName(err));
                    return;
                },
            };
        try self.ackClient(conn_id, .{
            .journal = if (is_control) self.node.control.journal_id else jid,
            .id = authored.id,
        }, "");
        if (is_control) try self.handOverAfterSettings(changes);
    }

    /// The `leadership.*` half of PRD 0003 *Live reconfiguration*.
    ///
    /// > the `settings` entry is accepted; the current leader appends it,
    /// > then appends an `epoch` with `reason = mode_change` and the leader
    /// > the new mode selects (which may be itself). The handover is one
    /// > slot wide: the old leader stops slotting after the `epoch` entry
    /// > and forwards to the new one.
    ///
    /// Without it the term never changed hands on the record: the member
    /// the new mode elects noticed on its own next tick and opened a term
    /// with `reason = leader_lost`, which is a false statement about what
    /// happened - nothing was lost - and left the old leader slotting under
    /// the new mode until that tick landed. The epoch is one slot wide
    /// because folding it is what makes `isLeader` false here.
    ///
    /// Nothing is appended when the mode elects the same member, when the
    /// change touches no `leadership.*` key, or when the new settings elect
    /// nobody (`fallback = stall` with no live authority) - in the last
    /// case the cluster is meant to stall, and an epoch naming a leader
    /// would be the one thing that stops it stalling.
    fn handOverAfterSettings(self: *ClusterNode, changes: []const validate.Change) !void {
        if (!self.isLeader()) return;
        if (!touchesLeadership(changes)) return;
        const inputs = self.electionInputs();
        const views = try self.viewsFor();
        defer self.allocator.free(views);
        const elected = election.leader(inputs, views) orelse return;
        const current = self.node.control.epoch.?.leader;
        if (std.mem.eql(u8, &elected, &current)) return;
        try self.appendEpochFor(.mode_change, elected);
    }

    /// Whether a cluster-scoped settings change touches a key the election
    /// reads. `leadership.reconfigurable` is deliberately included: flipping
    /// it changes nothing the election reads today, but it is a
    /// `leadership.*` key and the check is over the prefix, not over a list
    /// that would drift from the schema.
    fn touchesLeadership(changes: []const validate.Change) bool {
        for (changes) |c| {
            if (std.mem.startsWith(u8, schema.keys[c.key].name, "leadership.")) return true;
        }
        return false;
    }

    // -- election inputs -----------------------------------------------------

    /// Whether an epoch claiming `en`'s leader is what my liveness view
    /// elects; a syncing member accepts whatever chains (it has no view).
    /// Only a *live* epoch — one that opens a new term — is checked; a
    /// merge re-slot at the current epoch number is a no-op the inference
    /// applies regardless of who it claims.
    fn epochAccepted(
        self: *ClusterNode,
        en: *const entry.Entry,
        sl: *const slot.Slot,
    ) error{OutOfMemory}!bool {
        if (self.isSyncing()) return true;
        if (sl.epoch == self.node.control.epoch.?.number) return true;
        const payload = epoch.decodeEpochPayload(en.payload) catch return false;
        const inputs = self.electionInputs();
        // Running out of memory is not a disagreement. `false` here means
        // "my liveness view elects someone else", which both callers answer
        // with `onDivergence` — and a divergence can truncate a committed
        // suffix (`becomeLoser`). A transient allocation failure must not
        // fabricate a partition, so it propagates instead of being folded
        // into the verdict.
        const views = try self.viewsFor();
        defer self.allocator.free(views);
        const elected = election.leader(inputs, views) orelse return false;
        return std.mem.eql(u8, &elected, &payload.leader);
    }

    fn electionInputs(self: *ClusterNode) election.Inputs {
        const mode = self.settingEnum("leadership.mode", "seniority");
        const tiebreak = self.settingEnum("leadership.tiebreak", "seniority");
        const fallback = self.settingEnum("leadership.fallback", "stall");
        const authorities = self.node.control.settings.getList(
            schema.keyIndex("leadership.authorities").?,
        );
        return .{
            .mode = mode,
            .authorities = authorities,
            .tiebreak = tiebreak,
            .fallback = fallback,
        };
    }

    fn viewsFor(self: *ClusterNode) ![]election.View {
        return self.viewsIn(self.allocator);
    }

    fn viewsIn(self: *ClusterNode, allocator: std.mem.Allocator) ![]election.View {
        const fold = &self.node.control;
        const views = try allocator.alloc(election.View, fold.members.items.len);
        for (fold.members.items, 0..) |member, i| {
            const is_me = std.mem.eql(u8, &member.id, &self.node.member_id);
            const state: election.State = if (is_me)
                if (self.isSyncing()) .syncing else .member
            else if (self.members.get(member.id)) |ms|
                ms.state
            else
                .lost;
            // The freshness input: the peer's own advertised head, not
            // mine — a uniform last_ack made the freshest tiebreak dead
            // (bug 2026-08-28-sweep3-freshest-tiebreak-dead).
            const last_ack = if (is_me)
                self.node.control.head orelse slot.Position{ .epoch = 0, .seq = 0 }
            else if (self.members.get(member.id)) |ms|
                ms.head
            else
                slot.Position{ .epoch = 0, .seq = 0 };
            views[i] = .{
                .id = member.id,
                .seniority = member.seniority,
                .address = member.address,
                .state = state,
                .last_ack = last_ack,
            };
        }
        return views;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const test_alloc = std.testing.allocator;
const tio = std.testing.io;
const TestIo = store.TestIo;

test "unavailable network workers drop the connection and schedule a dial retry" {
    var owned = std.Io.Threaded.init(test_alloc, .{ .concurrent_limit = .nothing });
    defer owned.deinit();
    const io = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "data", .default_dir);
    const first = try tmp.dir.openDir(io, "data", .{ .iterate = true });
    try journal.init(test_alloc, io, first, &.{}, "main", &journal.wallClock);
    const dir = try tmp.dir.openDir(io, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, io, dir, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(io);
    const listener = try hub.listen(io, test_alloc, "local");
    defer listener.close(io);
    const dialer = try hub.dialer(test_alloc, "remote");
    defer dialer.deinit();
    var cn = try ClusterNode.init(test_alloc, io, node, .{ .transport = dialer });
    defer cn.deinit();

    const client = try dialer.connect(io, test_alloc, "local");
    defer client.close(io);
    try cn.onConnReady(try listener.accept(io), false);
    try std.testing.expectEqual(0, cn.conns.count());
    try std.testing.expect(!cn.stopped.load(.acquire));

    cn.spawnDial(try test_alloc.dupe(u8, "other"));
    try std.testing.expectEqual(1, cn.mailbox.events.items.len);
    try std.testing.expectEqualStrings("other", cn.mailbox.events.items[0].dial_failed);

    cn.start();
    cn.waitForStop();
    try std.testing.expect(cn.stopped.load(.acquire));
}

test "a failed concurrent start releases partial workers and refuses local work" {
    var owned = std.Io.Threaded.init(test_alloc, .{ .concurrent_limit = .limited(1) });
    defer owned.deinit();
    const io = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "data", .default_dir);
    const first = try tmp.dir.openDir(io, "data", .{ .iterate = true });
    try journal.init(test_alloc, io, first, &.{}, "main", &journal.wallClock);
    const dir = try tmp.dir.openDir(io, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, io, dir, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(io);
    const dialer = try hub.dialer(test_alloc, "solo");
    defer dialer.deinit();
    var cn = try ClusterNode.init(test_alloc, io, node, .{ .transport = dialer });
    defer cn.deinit();

    try std.testing.expectError(error.ConcurrencyUnavailable, cn.startChecked());
    try std.testing.expect(cn.group.token.load(.acquire) == null);
    cn.waitForStop();
    try std.testing.expectError(error.Canceled, cn.localAppend(io, "main", "no worker", 0));
    const jid = node.journalIdByName("main").?;
    const Handler = struct {
        fn visit(_: void, _: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {}
    };
    try std.testing.expectError(error.Canceled, cn.localReadRange(
        io,
        jid,
        null,
        null,
        false,
        false,
        {},
        Handler.visit,
    ));
}

test "the loop serves a wire client over the hub without async slots" {
    // Threaded has no async slots by default on a single logical CPU.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .nothing });
    defer owned.deinit();
    const oio = owned.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        // init's store takes ownership of the dir it opens and closes it.
        const data_dir = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, data_dir, &.{}, "main", &journal.wallClock);
    }
    const data_dir = try tmp.dir.openDir(oio, "data", .{ .iterate = true });

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const listener = try hub.listen(oio, test_alloc, "node-a");
    const dialer = try hub.dialer(test_alloc, "node-a");

    var node = try journal.Node.open(test_alloc, oio, data_dir, .{ .replay_forward = true });
    defer node.deinit();
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .listener = listener,
        .address = "node-a",
        .allowlist = &.{},
    });
    defer {
        cn.stop();
        cn.waitForStop();
        cn.deinit();
        listener.close(oio);
        dialer.deinit();
    }
    cn.start();

    // The node's own operator channel: same key, zero genesis.
    var client = try net.client.Client.connectTransport(
        test_alloc,
        oio,
        dialer,
        "node-a",
        node.member_id,
        node.keypair.public_key.toBytes(),
        @as([32]u8, @splat(0)),
        "",
    );
    defer client.deinit();
    const ack = try client.helloAck();
    try std.testing.expect(ack.admitted);

    const reply = try client.append("main", "hello", 0);
    try std.testing.expectEqual(@as(usize, 0), reply.refusal.len);
    try std.testing.expectEqual(@as(u64, 1), reply.id.author_seq);

    // The entry is in the node's chain, and a read over the wire sees it.
    const info = node.journals.get(node.journalIdByName("main").?).?.fold.entries.get(.{
        .author = node.member_id,
        .author_seq = 1,
    }).?;
    try std.testing.expectEqual(@as(u64, 1), info.position.seq);
    var seen = std.ArrayListUnmanaged([]const u8).empty;
    defer {
        for (seen.items) |p| test_alloc.free(p);
        seen.deinit(test_alloc);
    }
    try client.read("main", null, false, false, &seen, struct {
        fn cb(
            list: *std.ArrayListUnmanaged([]const u8),
            _: *const slot.Slot,
            en: ?*const entry.Entry,
        ) anyerror!void {
            if (en) |e| try list.append(test_alloc, try test_alloc.dupe(u8, e.payload));
        }
    }.cb);
    try std.testing.expectEqual(@as(usize, 1), seen.items.len);
    try std.testing.expectEqualStrings("hello", seen.items[0]);
}

test "append without hello is dropped and does not write" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(tio, "data", .default_dir) catch {};
    {
        const data_dir = try tmp.dir.openDir(tio, "data", .{ .iterate = true });
        try journal.init(test_alloc, tio, data_dir, &.{}, "main", &journal.wallClock);
    }
    const data_dir = try tmp.dir.openDir(tio, "data", .{ .iterate = true });

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(tio);
    const listener = try hub.listen(tio, test_alloc, "node-a");
    const dialer = try hub.dialer(test_alloc, "node-a");

    var node = try journal.Node.open(test_alloc, tio, data_dir, .{ .replay_forward = true });
    defer node.deinit();
    var cn = try ClusterNode.init(test_alloc, tio, node, .{
        .transport = dialer,
        .listener = listener,
        .address = "node-a",
        .allowlist = &.{},
    });
    defer {
        cn.stop();
        cn.waitForStop();
        cn.deinit();
        listener.close(tio);
        dialer.deinit();
    }
    cn.start();

    var conn = try dialer.connect(tio, test_alloc, "node-a");
    defer conn.close(tio);
    const m = message.Message{ .append = .{
        .journal = "main",
        .payload = "unauthenticated",
        .ttl_ms = 0,
    } };
    const buf = try test_alloc.alloc(u8, message.encodedLen(m));
    defer test_alloc.free(buf);
    message.encode(m, buf);
    try conn.send(tio, buf);
    try std.testing.expectError(error.EndOfStream, conn.recv(tio, test_alloc));

    const jid = node.journalIdByName("main").?;
    try std.testing.expectEqual(@as(usize, 0), node.journals.get(jid).?.fold.entries.count());
}

test "a compacted-shaped forward is refused: payload_omitted is never live" {
    // Bug 2026-08-28-sweep3-header-only-entry-accepted: entry.decode accepts
    // the compacted shape (header only, payload_len > 0) with no evidence a
    // checkpoint dropped the payload, and the fold skips the payload-hash
    // check for it — so a member could forward a forged header with an
    // arbitrary payload_len/payload_hash, the leader would slot it, and
    // every read would allocate payload_len bytes. A forwarded entry is a
    // live author's bytes and must carry its payload.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(tio, "data", .default_dir) catch {};
    {
        const data_dir = try tmp.dir.openDir(tio, "data", .{ .iterate = true });
        try journal.init(test_alloc, tio, data_dir, &.{}, "main", &journal.wallClock);
    }
    const data_dir = try tmp.dir.openDir(tio, "data", .{ .iterate = true });

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(tio);
    const listener = try hub.listen(tio, test_alloc, "node-a");
    const dialer = try hub.dialer(test_alloc, "node-a");

    var node = try journal.Node.open(test_alloc, tio, data_dir, .{ .replay_forward = true });
    defer node.deinit();
    var cn = try ClusterNode.init(test_alloc, tio, node, .{
        .transport = dialer,
        .listener = listener,
        .address = "node-a",
        .allowlist = &.{},
    });
    defer {
        cn.stop();
        cn.waitForStop();
        cn.deinit();
        listener.close(tio);
        dialer.deinit();
    }
    cn.start();

    var conn = try dialer.connect(tio, test_alloc, "node-a");
    defer conn.close(tio);
    // A helloed conn (the node's own id and key: admitted) so the message
    // is processed at all.
    const hello = message.Message{ .hello = .{
        .member_id = node.member_id,
        .public_key = node.keypair.public_key.toBytes(),
        .genesis_hash = @as([32]u8, @splat(0)),
        .address = "node-a",
    } };
    const hbuf = try test_alloc.alloc(u8, message.encodedLen(hello));
    defer test_alloc.free(hbuf);
    message.encode(hello, hbuf);
    try conn.send(tio, hbuf);
    const ack_bytes = try conn.recv(tio, test_alloc); // the hello_ack
    test_alloc.free(ack_bytes);

    // A forged compacted-shaped header: payload_len beyond the frame cap,
    // arbitrary payload_hash, self-signed.
    var forged = entry.Entry{
        .kind = .data,
        .journal = node.journalIdByName("main").?,
        .author = node.member_id,
        .author_seq = 1,
        .author_ts_ms = 0,
        .ttl_ms = 0,
        .payload_hash = @as([32]u8, @splat(0xAB)),
        .signature = undefined,
        .payload_len = 0xffff_ffff,
        .payload_omitted = true,
        .payload = &.{},
    };
    forged.signature = (try entry.sign(node.keypair, &forged)).toBytes();
    var header: [entry.header_len]u8 = undefined;
    entry.encodeHeader(&forged, &header);
    const m = message.Message{ .forward = .{ .entry_bytes = &header } };
    const buf = try test_alloc.alloc(u8, message.encodedLen(m));
    defer test_alloc.free(buf);
    message.encode(m, buf);
    try conn.send(tio, buf);

    // The leader closes the conn and slots nothing.
    try std.testing.expectError(error.EndOfStream, conn.recv(tio, test_alloc));
    const jid = node.journalIdByName("main").?;
    try std.testing.expectEqual(@as(usize, 0), node.journals.get(jid).?.fold.entries.count());
}

test "the forward path's join exception admits nothing the leader's policy refuses" {
    // The `.join` exception to `onForward`'s data-only rule exists for the
    // follower admitter (bug 2026-08-28-sweep3-follower-admitter-join-fails).
    // It must not reopen the hole the rule was added to close: the fold's
    // re-slot inference is author-based, so a control entry reaching the
    // leader through a forward bypasses the leader checks (bug
    // 2026-08-29-live-create-journal-bypass). Every other kind still closes
    // the connection, and a join is slotted only when the *leader's* own
    // admission policy would admit it.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    const newcomer = crypto.sign.Ed25519.KeyPair.generate(oio);
    const newcomer_key = newcomer.public_key.toBytes();
    const allowed = [_][32]u8{newcomer_key};

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "solo");
    // Default admission mode is `allowlist`, so the allowlist is the policy
    // under test: the same forward is refused without it and slotted with it.
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "solo",
        .allowlist = &.{},
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }

    const control_id = node.control.journal_id;

    // A helper that authors an entry as this member (the only member, so the
    // only author the fold accepts) and forwards it over a fresh conn.
    const Forwarder = struct {
        fn run(c: *ClusterNode, conn_id: u64, en: *const entry.Entry) !void {
            const bytes = try test_alloc.alloc(u8, entry.header_len + en.payload.len);
            defer test_alloc.free(bytes);
            try entry.encode(en, bytes);
            try c.onForward(conn_id, .{ .entry_bytes = bytes });
        }
    };

    var capture = FrameCapture{};
    defer capture.deinit();

    // 1. A forwarded `create_journal` still closes the connection.
    {
        try cn.conns.put(test_alloc, 1, .{ .conn = capture.conn() });
        const jid = @as([16]u8, @splat(0x77));
        const payload = try test_alloc.alloc(u8, chain.createJournalPayloadLen(.{
            .journal_id = jid,
            .name = "sneaky",
            .changes = &.{},
        }));
        defer test_alloc.free(payload);
        try chain.encodeCreateJournalPayload(
            .{ .journal_id = jid, .name = "sneaky", .changes = &.{} },
            payload,
        );
        const en = try cn.signedEntry(.create_journal, control_id, payload, 0);
        try Forwarder.run(cn, 1, &en);
        try std.testing.expect(cn.conns.getPtr(1).?.closing);
        try std.testing.expect(node.control.journals.get(jid) == null);
    }

    // 2. A join for a member id that does not derive from its key is
    //    dropped, whatever the admitter claimed.
    {
        try cn.conns.put(test_alloc, 2, .{ .conn = capture.conn() });
        const p = membership.JoinPayload{
            .member_id = @as([16]u8, @splat(0xEE)),
            .public_key = newcomer_key,
            .address = "newcomer",
        };
        const payload = try test_alloc.alloc(u8, membership.joinPayloadLen(p));
        defer test_alloc.free(payload);
        membership.encodeJoinPayload(p, payload);
        const en = try cn.signedEntry(.join, control_id, payload, 0);
        try Forwarder.run(cn, 2, &en);
        try std.testing.expectEqual(@as(usize, 1), node.control.memberCount());
    }

    // 3. A well-formed join whose key is not allowlisted is dropped - and
    //    the member connection is left alone, because a refused admission is
    //    a verdict about a third party.
    const good = membership.JoinPayload{
        .member_id = chain.deriveMemberId(newcomer_key),
        .public_key = newcomer_key,
        .address = "newcomer",
    };
    const good_payload = try test_alloc.alloc(u8, membership.joinPayloadLen(good));
    defer test_alloc.free(good_payload);
    membership.encodeJoinPayload(good, good_payload);
    {
        try cn.conns.put(test_alloc, 3, .{ .conn = capture.conn() });
        const en = try cn.signedEntry(.join, control_id, good_payload, 0);
        try Forwarder.run(cn, 3, &en);
        try std.testing.expectEqual(@as(usize, 1), node.control.memberCount());
        try std.testing.expect(!cn.conns.getPtr(3).?.closing);
    }

    // 4. The same join, with the key allowlisted: slotted, so the exception
    //    is a real path and not a dead branch.
    {
        cn.options.allowlist = &allowed;
        try cn.conns.put(test_alloc, 4, .{ .conn = capture.conn() });
        const en = try cn.signedEntry(.join, control_id, good_payload, 0);
        try Forwarder.run(cn, 4, &en);
        try std.testing.expectEqual(@as(usize, 2), node.control.memberCount());
        try std.testing.expect(node.control.memberById(good.member_id) != null);
    }
}

test "hello whose member id does not derive from the key is refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(tio, "data", .default_dir) catch {};
    {
        const data_dir = try tmp.dir.openDir(tio, "data", .{ .iterate = true });
        try journal.init(test_alloc, tio, data_dir, &.{}, "main", &journal.wallClock);
    }
    const data_dir = try tmp.dir.openDir(tio, "data", .{ .iterate = true });

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(tio);
    const listener = try hub.listen(tio, test_alloc, "node-a");
    const dialer = try hub.dialer(test_alloc, "node-a");

    var node = try journal.Node.open(test_alloc, tio, data_dir, .{ .replay_forward = true });
    defer node.deinit();
    var cn = try ClusterNode.init(test_alloc, tio, node, .{
        .transport = dialer,
        .listener = listener,
        .address = "node-a",
        .allowlist = &.{},
    });
    defer {
        cn.stop();
        cn.waitForStop();
        cn.deinit();
        listener.close(tio);
        dialer.deinit();
    }
    cn.start();

    var spoofed_id = node.member_id;
    spoofed_id[0] ^= 0xff;
    var client = try net.client.Client.connectTransport(
        test_alloc,
        tio,
        dialer,
        "node-a",
        spoofed_id,
        node.keypair.public_key.toBytes(),
        @as([32]u8, @splat(0)),
        "",
    );
    defer client.deinit();
    const ack = try client.helloAck();
    try std.testing.expect(!ack.admitted);
}

test "e2e (b): partition a 2-member seniority cluster, write on both sides, heal, merge" {
    // A founder and a joiner over the hub, with tiny failure-detector
    // timings from genesis. Join, partition, write on both sides, heal, and
    // assert one chain with every entry and identical folds (PRD 0003 G7).
    var tmp_a = std.testing.tmpDir(.{});
    defer tmp_a.cleanup();
    var tmp_b = std.testing.tmpDir(.{});
    defer tmp_b.cleanup();
    tmp_a.dir.createDir(tio, "data", .default_dir) catch {};
    tmp_b.dir.createDir(tio, "data", .default_dir) catch {};

    const heartbeat = schema.keyIndex("cluster.heartbeat_ms").?;
    const suspect = schema.keyIndex("cluster.suspect_after_ms").?;
    const genesis_changes = [_]validate.Change{
        .{ .key = heartbeat, .value = .{ .u64 = 50 } },
        // Suspect must outlast the loser's truncate+refold disk work.
        .{ .key = suspect, .value = .{ .u64 = 2000 } },
    };

    // A: founder with "main".
    {
        const data_dir = try tmp_a.dir.openDir(tio, "data", .{ .iterate = true });
        try journal.init(test_alloc, tio, data_dir, &genesis_changes, "main", &journal.wallClock);
    }
    const a_data_dir = try tmp_a.dir.openDir(tio, "data", .{ .iterate = true });
    // Test nodes run fsync = never: their dirs are throwaway tmpdirs, and
    // a per-record fsync on the host filesystem both slows the suite and
    // can stall it (bug 2026-08-29-e2e-fsync-stall-hang).
    var node_a = try journal.Node.open(test_alloc, tio, a_data_dir, .{
        .replay_forward = true,
        .fsync = .never,
    });
    var node_a_open = true;
    defer {
        if (node_a_open) node_a.deinit();
    }

    // B: a key-only joiner whose key A's allowlist admits.
    const b_kp = crypto.sign.Ed25519.KeyPair.generate(tio);
    {
        const data_dir = try tmp_b.dir.openDir(tio, "data", .{ .iterate = true });
        try journal.writeMemberKey(test_alloc, tio, data_dir, b_kp);
    }
    const b_data_dir = try tmp_b.dir.openDir(tio, "data", .{ .iterate = true });
    var node_b = try journal.Node.open(test_alloc, tio, b_data_dir, .{
        .replay_forward = true,
        .fsync = .never,
    });
    var node_b_open = true;
    defer {
        if (node_b_open) node_b.deinit();
    }

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(tio);
    const listener_a = try hub.listen(tio, test_alloc, "a");
    const dialer_a = try hub.dialer(test_alloc, "a");
    const listener_b = try hub.listen(tio, test_alloc, "b");
    const dialer_b = try hub.dialer(test_alloc, "b");

    const b_key = b_kp.public_key.toBytes();
    var cn_a = try ClusterNode.init(test_alloc, tio, node_a, .{
        .transport = dialer_a,
        .listener = listener_a,
        .address = "a",
        .allowlist = &.{b_key},
    });
    var cn_a_stopped = false;
    defer {
        if (!cn_a_stopped) {
            cn_a.stop();
            cn_a.waitForStop();
        }
    }
    var cn_b = try ClusterNode.init(test_alloc, tio, node_b, .{
        .transport = dialer_b,
        .listener = listener_b,
        .address = "b",
        .seed_peers = &.{"a"},
    });
    var cn_b_stopped = false;
    defer {
        if (!cn_b_stopped) {
            cn_b.stop();
            cn_b.waitForStop();
        }
    }
    cn_a.start();
    cn_b.start();

    // Clients: each node's own operator channel.
    var client_a = try net.client.Client.connectTransport(
        test_alloc,
        tio,
        dialer_a,
        "a",
        node_a.member_id,
        node_a.keypair.public_key.toBytes(),
        @as([32]u8, @splat(0)),
        "",
    );
    defer client_a.deinit();
    var client_b = try net.client.Client.connectTransport(
        test_alloc,
        tio,
        dialer_b,
        "b",
        node_b.member_id,
        node_b.keypair.public_key.toBytes(),
        @as([32]u8, @splat(0)),
        "",
    );
    defer client_b.deinit();
    _ = try client_a.helloAck();
    _ = try client_b.helloAck();

    // Wait for B to be a member (its hello_ack epoch becomes 1).
    {
        const deadline = wallMs(tio) + 15_000;
        var joined = false;
        while (wallMs(tio) < deadline) {
            const ack = client_b.hello() catch {
                std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
                continue;
            };
            if (ack.epoch >= 1) {
                joined = true;
                break;
            }
            std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        try std.testing.expect(joined);
    }
    // Let B's backfill finish before the partition severs them: wait for
    // the node to stop syncing (control + data journals at the head)
    // instead of a fixed guess at the backfill time.
    {
        const deadline = wallMs(tio) + 10_000;
        var synced = false;
        while (wallMs(tio) < deadline) {
            if (!cn_b.isSyncing()) {
                synced = true;
                break;
            }
            std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        try std.testing.expect(synced);
    }
    // Partition both ways.
    try hub.drop(test_alloc, tio, "a", "b");
    try hub.drop(test_alloc, tio, "b", "a");

    // Both sides elect: B (the follower) opens epoch 2.
    {
        const deadline = wallMs(tio) + 10_000;
        var elected = false;
        while (wallMs(tio) < deadline) {
            const ack = client_b.hello() catch {
                std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
                continue;
            };
            if (ack.epoch >= 2) {
                elected = true;
                break;
            }
            std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        try std.testing.expect(elected);
    }

    // Write on both sides during the partition.
    const reply_a = try client_a.append("main", "a1", 0);
    try std.testing.expectEqual(@as(usize, 0), reply_a.refusal.len);
    const reply_b = try client_b.append("main", "b1", 0);
    try std.testing.expectEqual(@as(usize, 0), reply_b.refusal.len);

    // Heal; the loops redial and the merge converges.
    try hub.heal(tio, test_alloc, "a", "b");
    try hub.heal(tio, test_alloc, "b", "a");

    // Poll: both nodes read both entries from "main".
    {
        const deadline = wallMs(tio) + 20_000;
        var converged = false;
        while (wallMs(tio) < deadline) {
            const have_a = try bothPayloads(&client_a, "main", "a1", "b1");
            const have_b = try bothPayloads(&client_b, "main", "a1", "b1");
            if (have_a and have_b) {
                converged = true;
                break;
            }
            std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(100), .awake) catch {};
        }
        try std.testing.expect(converged);
    }

    // Stop both nodes and release their stores, then reopen and assert
    // identical folds (G7).
    cn_a.stop();
    cn_a.waitForStop();
    cn_b.stop();
    cn_b.waitForStop();
    cn_a_stopped = true;
    cn_b_stopped = true;
    cn_a.deinit();
    cn_b.deinit();
    listener_a.close(tio);
    listener_b.close(tio);
    dialer_a.deinit();
    dialer_b.deinit();
    node_a.deinit();
    node_b.deinit();
    node_a_open = false;
    node_b_open = false;
    {
        const dir_a = try tmp_a.dir.openDir(tio, "data", .{ .iterate = true });
        var na = try journal.Node.open(test_alloc, tio, dir_a, .{});
        defer na.deinit();
        const dir_b = try tmp_b.dir.openDir(tio, "data", .{ .iterate = true });
        var nb = try journal.Node.open(test_alloc, tio, dir_b, .{});
        defer nb.deinit();
        const hash_a = try na.control.hash(test_alloc);
        const hash_b = try nb.control.hash(test_alloc);
        try std.testing.expectEqualSlices(u8, &hash_a, &hash_b);
        // Every entry written on either side resolves on both.
        const main_a = na.journalIdByName("main").?;
        const main_b = nb.journalIdByName("main").?;
        var found_a: usize = 0;
        try na.readRange(main_a, null, null, true, true, &found_a, struct {
            fn cb(c: *usize, _: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {
                c.* += 1;
            }
        }.cb);
        try std.testing.expectEqual(@as(usize, 2), found_a); // a1 + b1
        var found_b: usize = 0;
        try nb.readRange(main_b, null, null, true, true, &found_b, struct {
            fn cb(c: *usize, _: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {
                c.* += 1;
            }
        }.cb);
        try std.testing.expectEqual(@as(usize, 2), found_b);
    }
}

fn bothPayloads(client: *net.client.Client, name: []const u8, a: []const u8, b: []const u8) !bool {
    const Ctx = struct {
        a: []const u8,
        b: []const u8,
        found_a: bool = false,
        found_b: bool = false,
    };
    var ctx = Ctx{ .a = a, .b = b };
    client.read(name, null, false, false, &ctx, struct {
        fn cb(c: *Ctx, _: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
            const e = en orelse return;
            if (std.mem.eql(u8, e.payload, c.a)) c.found_a = true;
            if (std.mem.eql(u8, e.payload, c.b)) c.found_b = true;
        }
    }.cb) catch return false;
    return ctx.found_a and ctx.found_b;
}

/// A connection that keeps every frame the node sends it, for tests that
/// assert on the wire rather than on internal state.
const FrameCapture = struct {
    frames: std.ArrayListUnmanaged([]u8) = .empty,

    fn conn(self: *FrameCapture) net.transport.Conn {
        return .{
            .ctx = self,
            .recv_frame = recv,
            .send_frame = send,
            .shutdown_fn = nop,
            .close_fn = nop,
        };
    }

    fn deinit(self: *FrameCapture) void {
        for (self.frames.items) |f| test_alloc.free(f);
        self.frames.deinit(test_alloc);
    }

    fn send(ctx: *anyopaque, _: std.Io, body: []const u8) net.transport.SendError!void {
        const self: *FrameCapture = @ptrCast(@alignCast(ctx));
        const copy = test_alloc.dupe(u8, body) catch return error.SendFailed;
        self.frames.append(test_alloc, copy) catch {
            test_alloc.free(copy);
            return error.SendFailed;
        };
    }

    fn recv(_: *anyopaque, _: std.Io, _: std.mem.Allocator) net.transport.RecvError![]u8 {
        return error.EndOfStream;
    }

    fn nop(_: *anyopaque, _: std.Io) void {}
};

fn wallMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toMilliseconds();
}

/// A helper for the three-member tests: a node's harness (dir, node,
/// cluster, client). The caller owns everything and deinits in the given
/// order.
const TriNode = struct {
    tmp: std.testing.TmpDir,
    node: *journal.Node,
    cn: *ClusterNode,
    client: *net.client.Client,
};

fn triNodeInit(
    listen_addr: []const u8,
    seed: ?[]const u8,
    hub: *net.transport.Hub,
    keypair: ?crypto.sign.Ed25519.KeyPair,
    founded: ?std.testing.TmpDir,
    now: ?*const fn (std.Io) i64,
) !TriNode {
    var tmp = if (founded) |ft| ft else std.testing.tmpDir(.{});
    tmp.dir.createDir(tio, "data", .default_dir) catch {};
    const data_dir = try tmp.dir.openDir(tio, "data", .{ .iterate = true });
    if (keypair) |kp| try journal.writeMemberKey(test_alloc, tio, data_dir, kp);
    var node = try journal.Node.open(test_alloc, tio, data_dir, .{
        .replay_forward = true,
        .now = now orelse &journal.wallClock,
        // The test dirs live in `.zig-cache/tmp` on the host filesystem
        // (btrfs here): a per-record fsync on every node serialized the
        // suite on the disk and, when an fsync stalls, hung the whole run —
        // the client's blocking recv has no deadline, so a delayed settings
        // ack blocked forever (bug 2026-08-29-e2e-fsync-stall-hang). Test
        // data is throwaway; the tested logic does not depend on durability.
        .fsync = .never,
    });
    const listener = try hub.listen(tio, test_alloc, listen_addr);
    const dialer = try hub.dialer(test_alloc, listen_addr);
    var cn = try ClusterNode.init(test_alloc, tio, node, .{
        .transport = dialer,
        .listener = listener,
        .address = listen_addr,
        .seed_peers = if (seed) |s| &.{s} else &.{},
    });
    cn.start();
    const client_ptr = try test_alloc.create(net.client.Client);
    client_ptr.* = try net.client.Client.connectTransport(
        test_alloc,
        tio,
        dialer,
        listen_addr,
        node.member_id,
        node.keypair.public_key.toBytes(),
        @as([32]u8, @splat(0)),
        "",
    );
    // Consume the connect-time hello reply; the first request must see its
    // own response.
    _ = try client_ptr.helloAck();
    return .{ .tmp = tmp, .node = node, .cn = cn, .client = client_ptr };
}

fn triNodeStop(t: *const TriNode) void {
    t.cn.stop();
    t.cn.waitForStop();
    if (t.cn.options.listener) |*l| l.close(t.cn.io);
    t.cn.options.transport.deinit_fn(t.cn.options.transport.ctx);
    t.cn.deinit();
    t.client.deinit();
    test_alloc.destroy(t.client);
    t.node.deinit();
    var tmp = t.tmp;
    tmp.cleanup();
}

test "e2e (c): configured leadership with a stall fallback never elects without its authority" {
    // A founds with open admission and fast failure detection; B and C join.
    const admission_key = schema.keyIndex("cluster.admission").?;
    const heartbeat = schema.keyIndex("cluster.heartbeat_ms").?;
    const suspect = schema.keyIndex("cluster.suspect_after_ms").?;
    const genesis_changes = [_]validate.Change{
        .{ .key = admission_key, .value = .{
            .enum_value = schema.enumValue(admission_key, "open").?,
        } },
        .{ .key = heartbeat, .value = .{ .u64 = 50 } },
        .{ .key = suspect, .value = .{ .u64 = 800 } },
    };
    var tmp_a = std.testing.tmpDir(.{});
    tmp_a.dir.createDir(tio, "data", .default_dir) catch {};
    {
        const data_dir = try tmp_a.dir.openDir(tio, "data", .{ .iterate = true });
        try journal.init(test_alloc, tio, data_dir, &genesis_changes, "main", &journal.wallClock);
    }
    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(tio);
    const dialer_a = try hub.dialer(test_alloc, "a");
    defer dialer_a.deinit();
    const a = try triNodeInit("a", null, &hub, null, tmp_a, null);
    defer triNodeStop(&a);
    const b_kp = crypto.sign.Ed25519.KeyPair.generate(tio);
    const b = try triNodeInit("b", "a", &hub, b_kp, null, null);
    defer triNodeStop(&b);
    const c_kp = crypto.sign.Ed25519.KeyPair.generate(tio);
    const c = try triNodeInit("c", "a", &hub, c_kp, null, null);
    defer triNodeStop(&c);

    // Both joiners reach the founder's view.
    const a_hex = try std.fmt.allocPrint(test_alloc, "{x}", .{a.node.member_id});
    defer test_alloc.free(a_hex);
    {
        const deadline = wallMs(tio) + 20_000;
        while (wallMs(tio) < deadline) {
            const hb = b.client.hello() catch continue;
            const hc = c.client.hello() catch continue;
            if (hb.epoch >= 1 and hc.epoch >= 1) break;
        }
        const hb = b.client.hello() catch return error.NotJoined;
        const hc = c.client.hello() catch return error.NotJoined;
        try std.testing.expect(hb.epoch >= 1);
        try std.testing.expect(hc.epoch >= 1);
    }

    // Reconfigure live: configured mode with A as the only authority.
    {
        const mode_key = schema.keyIndex("leadership.mode").?;
        const auth_key = schema.keyIndex("leadership.authorities").?;
        const mode_value = schema.enumValue(mode_key, "configured").?;
        const changes = [_]validate.Change{
            .{ .key = mode_key, .value = .{ .enum_value = mode_value } },
            .{ .key = auth_key, .value = .{ .string_list = &.{a_hex} } },
        };
        const len = settings_fold.changesLen(&changes);
        const buf = try test_alloc.alloc(u8, len);
        defer test_alloc.free(buf);
        try settings_fold.encodeChanges(&changes, buf);
        const reply = try a.client.settings("__cluster__", buf);
        try std.testing.expectEqual(@as(usize, 0), reply.refusal.len);
        // The settings must land on B and C before the partition severs
        // them; wait for the actual value on both control folds instead of
        // a fixed guess at the broadcast time (a poll is also robust on
        // slow machines — it waits until the broadcast has really landed).
        {
            const deadline = wallMs(tio) + 10_000;
            var landed = false;
            while (wallMs(tio) < deadline) {
                const b_mode = b.node.control.settings.getEnum(mode_key);
                const c_mode = c.node.control.settings.getEnum(mode_key);
                if (std.mem.eql(u8, b_mode, "configured") and
                    std.mem.eql(u8, c_mode, "configured"))
                {
                    landed = true;
                    break;
                }
                std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
            }
            try std.testing.expect(landed);
        }
    }

    // A still leads (the only authority).
    {
        const ack = try a.client.hello();
        try std.testing.expectEqual(@as(u64, 1), ack.epoch);
        try std.testing.expect(std.mem.eql(u8, &ack.leader, &a.node.member_id));
    }

    // Partition A from B and C.
    try hub.drop(test_alloc, tio, "a", "b");
    try hub.drop(test_alloc, tio, "b", "a");
    try hub.drop(test_alloc, tio, "a", "c");
    try hub.drop(test_alloc, tio, "c", "a");

    // Past the suspect timeout, neither B nor C elects: with no live
    // authority the stall fallback leaves the fold's leader unchanged.
    {
        std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(2500), .awake) catch {};
        const hb = b.client.hello() catch return error.NoView;
        const hc = c.client.hello() catch return error.NoView;
        try std.testing.expectEqual(@as(u64, 1), hb.epoch);
        try std.testing.expect(std.mem.eql(u8, &hb.leader, &a.node.member_id));
        try std.testing.expectEqual(@as(u64, 1), hc.epoch);
        try std.testing.expect(std.mem.eql(u8, &hc.leader, &a.node.member_id));
    }

    // The other half of G4: the non-authority side *refuses writes*. Both
    // B and C still name A as leader - the fold does, which is what keeps
    // the view stable - but neither may sequence anything, and neither may
    // queue a write against a leader the mode has decided not to elect. PRD
    // 0003 *Failure modes* names the refusal: `no_leader`.
    {
        const rb = try b.client.append("main", "stalled", 0);
        try std.testing.expectEqualStrings("no_leader", rb.refusal);
        const rc = try c.client.append("main", "stalled", 0);
        try std.testing.expectEqualStrings("no_leader", rc.refusal);
        // A settings change is a write too, including the one that would
        // end the stall: the offline procedure (OQ 5) exists for that.
        const mode_key = schema.keyIndex("leadership.mode").?;
        const changes = [_]validate.Change{.{
            .key = mode_key,
            .value = .{ .enum_value = schema.enumValue(mode_key, "seniority").? },
        }};
        const len = settings_fold.changesLen(&changes);
        const buf = try test_alloc.alloc(u8, len);
        defer test_alloc.free(buf);
        try settings_fold.encodeChanges(&changes, buf);
        const rs = try b.client.settings("__cluster__", buf);
        try std.testing.expect(rs.refusal.len > 0);
    }

    // The authority's own side is not stalled: A elects itself and its
    // writes are slotted, so the refusal is the mode's answer about
    // liveness and not a blanket stop.
    {
        const ra = try a.client.append("main", "authority side", 0);
        try std.testing.expectEqualStrings("", ra.refusal);
    }

    // Heal: the same leader holds and everyone converges on it.
    try hub.heal(tio, test_alloc, "a", "b");
    try hub.heal(tio, test_alloc, "b", "a");
    try hub.heal(tio, test_alloc, "a", "c");
    try hub.heal(tio, test_alloc, "c", "a");
    {
        const deadline = wallMs(tio) + 20_000;
        var converged = false;
        while (wallMs(tio) < deadline) {
            const hb = b.client.hello() catch {
                std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(100), .awake) catch {};
                continue;
            };
            if (hb.epoch == 1 and std.mem.eql(u8, &hb.leader, &a.node.member_id)) {
                converged = true;
                break;
            }
            std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(100), .awake) catch {};
        }
        try std.testing.expect(converged);
    }
}

/// A wall-clock offset for the skew e2e (G6): the `now` the node's clock
/// function reports is shifted by a fixed offset, so the follower reads
/// through a different clock while its rate is unchanged.
fn skewedNow(comptime offset_ms: i64) *const fn (std.Io) i64 {
    return struct {
        fn now(io: std.Io) i64 {
            return journal.wallClock(io) + offset_ms;
        }
    }.now;
}

var test_ckpt_now: i64 = 1_000;

fn ckptFakeClock(_: std.Io) i64 {
    return test_ckpt_now;
}

test "driveCheckpoints skips MergeSettling instead of stopping the loop" {
    // Bug 2026-08-29-settle-rule-kills-checkpoint-cadence: the settle rule
    // is correct, but its only automatic caller treated the refusal as
    // fatal. A leader whose checkpoint is due inside merge.settle_ms of a
    // real merge must keep serving, then emit once the window has passed.
    test_ckpt_now = 1_000;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(tio, "data", .default_dir) catch {};
    {
        const data_dir = try tmp.dir.openDir(tio, "data", .{ .iterate = true });
        try journal.init(test_alloc, tio, data_dir, &.{}, "main", &ckptFakeClock);
    }
    const data_dir = try tmp.dir.openDir(tio, "data", .{ .iterate = true });

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(tio);
    const listener = try hub.listen(tio, test_alloc, "node-a");
    const dialer = try hub.dialer(test_alloc, "node-a");

    var node = try journal.Node.open(test_alloc, tio, data_dir, .{
        .now = &ckptFakeClock,
        .replay_forward = true,
    });
    defer node.deinit();
    var cn = try ClusterNode.init(test_alloc, tio, node, .{
        .transport = dialer,
        .listener = listener,
        .address = "node-a",
        .allowlist = &.{},
    });
    defer {
        cn.deinit();
        listener.close(tio);
        dialer.deinit();
    }
    try std.testing.expect(cn.isLeader());

    const jid = node.journalIdByName("main").?;
    const enforce = schema.keyIndex("ttl.enforce").?;
    const ttl_default = schema.keyIndex("ttl.default_ms").?;
    const ttl_action = schema.keyIndex("ttl.action").?;
    const pending = schema.keyIndex("checkpoint.pending_bytes").?;
    test_ckpt_now = 2_000;
    const changes = [_]validate.Change{
        .{ .key = enforce, .value = .{
            .enum_value = schema.enumValue(enforce, "all").?,
        } },
        .{ .key = ttl_default, .value = .{ .u64 = 1000 } },
        .{ .key = ttl_action, .value = .{
            .enum_value = schema.enumValue(ttl_action, "delete").?,
        } },
        .{ .key = pending, .value = .{ .u64 = 1 } },
    };
    try node.changeSettings(jid, &changes);
    const expiring = try node.append(jid, "expiring", 0);

    test_ckpt_now = 4_000;
    var merge_buf: [16]u8 = undefined;
    epoch.encodeMergePayload(.{ .branch_epoch = 1, .branch_seq = 1 }, &merge_buf);
    try node.appendControl(.merge, &merge_buf, &node.control);
    try std.testing.expect(node.control.last_merge != null);

    const fold = &node.journals.get(jid).?.fold;
    try cn.driveCheckpoints();
    try std.testing.expectEqual(@as(usize, 0), fold.checkpoints.items.len);
    try std.testing.expect(cn.isLeader());
    try std.testing.expectEqual(@as(?u64, 4_000), cn.next_checkpoint_ms.get(jid));

    // Pending-bytes path: due time is still in the future, but the head
    // moved and pending >= cap. Must stay due after the skip.
    try cn.next_checkpoint_ms.put(cn.allocator, jid, 4_000 + 60_000);
    _ = cn.last_scan_head.remove(jid);
    try cn.driveCheckpoints();
    try std.testing.expectEqual(@as(usize, 0), fold.checkpoints.items.len);
    try std.testing.expectEqual(@as(?u64, 4_000), cn.next_checkpoint_ms.get(jid));

    test_ckpt_now = 4_000 + 30_000 + 1;
    try cn.driveCheckpoints();
    try std.testing.expect(fold.checkpoints.items.len >= 1);
    try std.testing.expect(fold.entries.get(expiring).?.removed);
}

// ---------------------------------------------------------------------------
// PRD 0002 phases 4-5 e2e: the leader's checkpoint cadence
// ---------------------------------------------------------------------------

const TtlTrio = struct {
    a: TriNode,
    b: TriNode,
    c: TriNode,
};

/// A three-member TTL cluster for the checkpoint e2e: A founds with open
/// admission and fast failure detection, "main" gets journal-scoped TTL
/// settings (per_entry expiry, delete action, a 150 ms cadence, the retain
/// value under test), and B and C join and settle. B's and C's clocks may be
/// skewed for the G6 case.
fn ttlTrioInit(
    hub: *net.transport.Hub,
    comptime retain: []const u8,
    b_now: ?*const fn (std.Io) i64,
    c_now: ?*const fn (std.Io) i64,
) !TtlTrio {
    const admission_key = schema.keyIndex("cluster.admission").?;
    const heartbeat = schema.keyIndex("cluster.heartbeat_ms").?;
    const suspect = schema.keyIndex("cluster.suspect_after_ms").?;
    const genesis_changes = [_]validate.Change{
        .{ .key = admission_key, .value = .{
            .enum_value = schema.enumValue(admission_key, "open").?,
        } },
        .{ .key = heartbeat, .value = .{ .u64 = 50 } },
        .{ .key = suspect, .value = .{ .u64 = 800 } },
    };
    var tmp_a = std.testing.tmpDir(.{});
    tmp_a.dir.createDir(tio, "data", .default_dir) catch {};
    {
        const data_dir = try tmp_a.dir.openDir(tio, "data", .{ .iterate = true });
        try journal.init(test_alloc, tio, data_dir, &genesis_changes, "main", &journal.wallClock);
    }
    var trio = TtlTrio{
        .a = try triNodeInit("a", null, hub, null, tmp_a, null),
        .b = undefined,
        .c = undefined,
    };
    errdefer triNodeStop(&trio.a);
    const b_kp = crypto.sign.Ed25519.KeyPair.generate(tio);
    trio.b = try triNodeInit("b", "a", hub, b_kp, null, b_now);
    errdefer triNodeStop(&trio.b);
    const c_kp = crypto.sign.Ed25519.KeyPair.generate(tio);
    trio.c = try triNodeInit("c", "a", hub, c_kp, null, c_now);
    errdefer triNodeStop(&trio.c);

    // Journal-scoped TTL settings on "main": per_entry expiry, delete
    // action, a fast cadence, and the retain value under test. (This is the
    // wire path for journal-scoped settings — the authoring side of the
    // fix that puts them in the journal's own chain.)
    const enforce = schema.keyIndex("ttl.enforce").?;
    const action = schema.keyIndex("ttl.action").?;
    const every = schema.keyIndex("checkpoint.every_ms").?;
    const retain_idx = schema.keyIndex("ttl.retain").?;
    const changes = [_]validate.Change{
        .{ .key = enforce, .value = .{
            .enum_value = schema.enumValue(enforce, "per_entry").?,
        } },
        .{ .key = action, .value = .{
            .enum_value = schema.enumValue(action, "delete").?,
        } },
        .{ .key = every, .value = .{ .u64 = 150 } },
        .{ .key = retain_idx, .value = .{
            .enum_value = schema.enumValue(retain_idx, retain).?,
        } },
    };
    const len = settings_fold.changesLen(&changes);
    const buf = try test_alloc.alloc(u8, len);
    defer test_alloc.free(buf);
    try settings_fold.encodeChanges(&changes, buf);
    const reply = try trio.a.client.settings("main", buf);
    if (reply.refusal.len != 0) return error.SettingsRefused;

    // Both joiners reach the founder's view.
    {
        const deadline = wallMs(tio) + 20_000;
        while (wallMs(tio) < deadline) {
            const hb = trio.b.client.hello() catch continue;
            const hc = trio.c.client.hello() catch continue;
            if (hb.epoch >= 1 and hc.epoch >= 1) break;
        }
        const hb = trio.b.client.hello() catch return error.NotJoined;
        const hc = trio.c.client.hello() catch return error.NotJoined;
        if (hb.epoch < 1 or hc.epoch < 1) return error.NotJoined;
    }
    // Let the joins and backfills settle before appends race them: wait for
    // every node to stop syncing instead of a fixed guess at the backfill
    // time.
    {
        const deadline = wallMs(tio) + 10_000;
        var settled = false;
        while (wallMs(tio) < deadline) {
            if (!trio.a.cn.isSyncing() and
                !trio.b.cn.isSyncing() and
                !trio.c.cn.isSyncing())
            {
                settled = true;
                break;
            }
            std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        try std.testing.expect(settled);
    }
    return trio;
}

fn ttlTrioStop(t: *const TtlTrio) void {
    triNodeStop(&t.a);
    triNodeStop(&t.b);
    triNodeStop(&t.c);
}

test "e2e (G4): three members remove the same set at the same checkpoint slot, both retain values" {
    const retains = [_][]const u8{ "header", "none" };
    inline for (retains) |retain| {
        var hub = net.transport.Hub.init(test_alloc);
        defer hub.deinit(tio);
        var trio = try ttlTrioInit(&hub, retain, null, null);
        defer ttlTrioStop(&trio);

        const main_id = trio.a.node.journalIdByName("main").?;
        // Three entries with 500 ms TTLs, appended through the leader and a
        // follower (forward + broadcast), so both write paths are covered.
        const payloads = [_][]const u8{ "t1", "t2", "t3" };
        var ids: [3]entry.Id = undefined;
        for (payloads, 0..) |p, i| {
            const client = if (i % 2 == 0) trio.a.client else trio.b.client;
            const reply = try client.append("main", p, 500);
            try std.testing.expectEqual(@as(usize, 0), reply.refusal.len);
            ids[i] = reply.id;
        }

        // Wait until every member's fold has removed all three entries.
        const deadline = wallMs(tio) + 20_000;
        var converged = false;
        while (wallMs(tio) < deadline) {
            const folds = [_]*chain.FoldState{
                &trio.a.node.journals.get(main_id).?.fold,
                &trio.b.node.journals.get(main_id).?.fold,
                &trio.c.node.journals.get(main_id).?.fold,
            };
            var all_removed = true;
            for (ids) |id| {
                for (folds) |f| {
                    const info = f.entries.get(id) orelse {
                        all_removed = false;
                        break;
                    };
                    if (!info.removed) all_removed = false;
                }
            }
            if (all_removed) {
                converged = true;
                break;
            }
            std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(100), .awake) catch {};
        }
        try std.testing.expect(converged);

        const folds = [_]*chain.FoldState{
            &trio.a.node.journals.get(main_id).?.fold,
            &trio.b.node.journals.get(main_id).?.fold,
            &trio.c.node.journals.get(main_id).?.fold,
        };
        // The checkpoint that removed them is the same position on all
        // three — removal happened at the same chain position, not on each
        // member's clock.
        for (folds) |f| {
            try std.testing.expect(f.checkpoints.items.len >= 1);
        }
        const last_ckpt = folds[0].checkpoints.items[folds[0].checkpoints.items.len - 1];
        for (folds) |f| {
            try std.testing.expectEqual(
                last_ckpt,
                f.checkpoints.items[f.checkpoints.items.len - 1],
            );
        }

        // The payloads are gone from every member's store, per the retain
        // value: header-only (decodes with the payload omitted) or
        // slot-only (decodes with no entry at all). The fold marks removals
        // an instant before the member's own compaction runs, so this is a
        // poll, not a single read.
        const nodes = [_]*journal.Node{ trio.a.node, trio.b.node, trio.c.node };
        const compacted = struct {
            fn all(
                nodes_list: []const *journal.Node,
                jid: [16]u8,
                ids_list: []const entry.Id,
                comptime retain_val: []const u8,
            ) bool {
                for (nodes_list) |node| {
                    for (ids_list) |id| {
                        const info = node.journals.get(jid).?.fold.entries.get(id).?;
                        const size = 8 + slot.encoded_len + entry.header_len + info.payload_len;
                        const buf = node.allocator.alloc(u8, size) catch return false;
                        defer node.allocator.free(buf);
                        const rec =
                            (node.store.read(jid, info.position, buf) catch return false) orelse
                            return false;
                        if (std.mem.eql(u8, retain_val, "header")) {
                            const en = rec.entry orelse return false;
                            if (!en.payload_omitted or en.payload.len != 0) return false;
                        } else {
                            if (rec.entry != null) return false;
                        }
                    }
                }
                return true;
            }
        }.all;
        {
            const dl = wallMs(tio) + 10_000;
            var done = false;
            while (wallMs(tio) < dl) {
                if (compacted(&nodes, main_id, &ids, retain)) {
                    done = true;
                    break;
                }
                std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
            }
            try std.testing.expect(done);
        }

        // Identical folded state on all three (the same removal decisions).
        const hash_a = try folds[0].hash(test_alloc);
        const hash_b = try folds[1].hash(test_alloc);
        const hash_c = try folds[2].hash(test_alloc);
        try std.testing.expectEqualSlices(u8, &hash_a, &hash_b);
        try std.testing.expectEqualSlices(u8, &hash_a, &hash_c);

        // The pending-bytes early trigger: lengthen the cadence well past
        // the burst window and lower the threshold to 1 byte. A fresh burst
        // of TTL entries must still produce a checkpoint well before the
        // cadence could — the trigger fires on the data it saw arrive. The
        // cadence is not set to "essentially never": entries that expire
        // *after* the last append are the cadence's job (the trigger only
        // rescans when data arrives — bug
        // 2026-08-30-removed-entries-re-enter-the-removal-set), so a 2 s
        // cadence lets them fall and still proves the trigger fired first.
        {
            const every_idx = schema.keyIndex("checkpoint.every_ms").?;
            const pending_idx = schema.keyIndex("checkpoint.pending_bytes").?;
            const changes = [_]validate.Change{
                .{ .key = every_idx, .value = .{ .u64 = 2_000 } },
                .{ .key = pending_idx, .value = .{ .u64 = 1 } },
            };
            const len = settings_fold.changesLen(&changes);
            const buf = try test_alloc.alloc(u8, len);
            defer test_alloc.free(buf);
            try settings_fold.encodeChanges(&changes, buf);
            const reply = try trio.a.client.settings("main", buf);
            try std.testing.expectEqual(@as(usize, 0), reply.refusal.len);
            // The leftover fast cadence fires once more with an empty set
            // (everything is already removed) and re-arms the next due to
            // the new cadence; wait it out so the burst below cannot
            // ride an old due time.
            {
                std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(800), .awake) catch {};
            }
            // A streaming burst: each append moves the head, which is what
            // the pending-bytes probe rescans on.
            const burst_payloads = [_][]const u8{ "p1", "p2", "p3", "p4" };
            var burst: [4]entry.Id = undefined;
            for (burst_payloads, 0..) |p, i| {
                const reply2 = try trio.b.client.append("main", p, 300);
                try std.testing.expectEqual(@as(usize, 0), reply2.refusal.len);
                burst[i] = reply2.id;
                std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(150), .awake) catch {};
            }
            // The pending trigger removes the burst — the first entries by
            // the trigger, the stragglers by the 2 s cadence — well inside
            // the 10 s window.
            const dl2 = wallMs(tio) + 10_000;
            var pending_removed = false;
            while (wallMs(tio) < dl2) {
                const f = &trio.a.node.journals.get(main_id).?.fold;
                var ok = true;
                for (burst) |id| {
                    const info = f.entries.get(id) orelse {
                        ok = false;
                        break;
                    };
                    if (!info.removed) ok = false;
                }
                if (ok) {
                    pending_removed = true;
                    break;
                }
                std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(100), .awake) catch {};
            }
            try std.testing.expect(pending_removed);
        }
    }
}

test "e2e (G6): a skewed follower's clock changes what it shows, not what it stores" {
    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(tio);
    var trio = try ttlTrioInit(&hub, "header", skewedNow(3_600_000), skewedNow(-3_600_000));
    defer ttlTrioStop(&trio);

    // No cadence removal during the observation window: the checkpoint
    // cadence is raised to "essentially never", so the entries expire on the
    // reader's clock but are not yet removed — the soft-visibility window a
    // checkpoint would close on every member alike (PRD 0002 failure modes).
    {
        const every_idx = schema.keyIndex("checkpoint.every_ms").?;
        const changes = [_]validate.Change{
            .{ .key = every_idx, .value = .{ .u64 = 600_000 } },
        };
        const len = settings_fold.changesLen(&changes);
        const buf = try test_alloc.alloc(u8, len);
        defer test_alloc.free(buf);
        try settings_fold.encodeChanges(&changes, buf);
        const reply = try trio.a.client.settings("main", buf);
        try std.testing.expectEqual(@as(usize, 0), reply.refusal.len);
    }

    const main_id = trio.a.node.journalIdByName("main").?;
    const payloads = [_][]const u8{ "s1", "s2", "s3" };
    for (payloads, 0..) |p, i| {
        const client = if (i % 2 == 0) trio.a.client else trio.b.client;
        const reply = try client.append("main", p, 1000);
        try std.testing.expectEqual(@as(usize, 0), reply.refusal.len);
    }

    // Past the expiry instant on the leader's clock (slot_ts + 1000 ms):
    // every member's fold has the same bytes, and no checkpoint has fired.
    {
        std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(2500), .awake) catch {};
    }

    // The stored state is identical: all three folds hash the same.
    const folds = [_]*chain.FoldState{
        &trio.a.node.journals.get(main_id).?.fold,
        &trio.b.node.journals.get(main_id).?.fold,
        &trio.c.node.journals.get(main_id).?.fold,
    };
    const hash_a = try folds[0].hash(test_alloc);
    const hash_b = try folds[1].hash(test_alloc);
    const hash_c = try folds[2].hash(test_alloc);
    try std.testing.expectEqualSlices(u8, &hash_a, &hash_b);
    try std.testing.expectEqualSlices(u8, &hash_a, &hash_c);

    // What a default read shows differs with the reader's clock: A (real
    // time) and B (one hour ahead) hide the expired entries; C (one hour
    // behind) still shows them as live.
    const seen_a = try countMatchingPayloads(trio.a.client, "main", &payloads);
    const seen_b = try countMatchingPayloads(trio.b.client, "main", &payloads);
    const seen_c = try countMatchingPayloads(trio.c.client, "main", &payloads);
    try std.testing.expectEqual(@as(usize, 0), seen_a);
    try std.testing.expectEqual(@as(usize, 0), seen_b);
    try std.testing.expectEqual(@as(usize, 3), seen_c);
}

fn countMatchingPayloads(
    client: *net.client.Client,
    name: []const u8,
    wanted: []const []const u8,
) !usize {
    const Ctx = struct {
        wanted: []const []const u8,
        count: usize = 0,
    };
    var ctx = Ctx{ .wanted = wanted };
    try client.read(name, null, false, false, &ctx, struct {
        fn cb(c: *Ctx, _: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
            const e = en orelse return;
            for (c.wanted) |w| {
                if (std.mem.eql(u8, e.payload, w)) {
                    c.count += 1;
                    return;
                }
            }
        }
    }.cb);
    return ctx.count;
}

test "e2e: a newly elected leader slots its own queued entries" {
    // A founds with open admission and fast failure detection; B joins. The
    // partition is left unhealed on purpose: the merge path re-forwards the
    // loser's queue (becomeLoser -> resetMySeq), so only the leader path is
    // being asserted here.
    const admission_key = schema.keyIndex("cluster.admission").?;
    const heartbeat = schema.keyIndex("cluster.heartbeat_ms").?;
    const suspect = schema.keyIndex("cluster.suspect_after_ms").?;
    const genesis_changes = [_]validate.Change{
        .{ .key = admission_key, .value = .{
            .enum_value = schema.enumValue(admission_key, "open").?,
        } },
        .{ .key = heartbeat, .value = .{ .u64 = 50 } },
        .{ .key = suspect, .value = .{ .u64 = 800 } },
    };
    var tmp_a = std.testing.tmpDir(.{});
    tmp_a.dir.createDir(tio, "data", .default_dir) catch {};
    {
        const data_dir = try tmp_a.dir.openDir(tio, "data", .{ .iterate = true });
        try journal.init(test_alloc, tio, data_dir, &genesis_changes, "main", &journal.wallClock);
    }
    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(tio);
    const a = try triNodeInit("a", null, &hub, null, tmp_a, null);
    defer triNodeStop(&a);
    const b_kp = crypto.sign.Ed25519.KeyPair.generate(tio);
    const b = try triNodeInit("b", "a", &hub, b_kp, null, null);
    defer triNodeStop(&b);

    // B reaches the founder's view.
    {
        const deadline = wallMs(tio) + 20_000;
        var joined = false;
        while (wallMs(tio) < deadline) {
            const hb = b.client.hello() catch {
                std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
                continue;
            };
            if (hb.epoch >= 1) {
                joined = true;
                break;
            }
        }
        try std.testing.expect(joined);
    }
    // Let B's backfill settle before the partition: wait for the node to
    // stop syncing instead of a fixed guess at the backfill time.
    {
        const deadline = wallMs(tio) + 10_000;
        var synced = false;
        while (wallMs(tio) < deadline) {
            if (!b.cn.isSyncing()) {
                synced = true;
                break;
            }
            std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        try std.testing.expect(synced);
    }

    try hub.drop(test_alloc, tio, "a", "b");
    try hub.drop(test_alloc, tio, "b", "a");

    // B is still a follower with A as the fold leader: the append is queued
    // durably and the forward cannot reach A. The ack only arrives once the
    // entry slots — which, on B's own election, is the leader's queue slot.
    const reply = try b.client.append("main", "b1", 0);
    try std.testing.expectEqual(@as(usize, 0), reply.refusal.len);

    // B elects itself (the failure detector passes the suspect timeout).
    {
        const deadline = wallMs(tio) + 15_000;
        var elected = false;
        while (wallMs(tio) < deadline) {
            const hb = b.client.hello() catch {
                std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
                continue;
            };
            if (hb.epoch >= 2) {
                elected = true;
                break;
            }
        }
        try std.testing.expect(elected);
    }

    // The queued entry is on B's own branch, slotted by the leader path.
    // "main" had no records before the partition, so its first slot in B's
    // branch is seq 1 — the branch itself (epoch 2) is the proof that B
    // slotted it as the elected leader.
    const main_id = b.node.journalIdByName("main").?;
    const fold = &b.node.journals.get(main_id).?.fold;
    const info = fold.entries.get(reply.id) orelse return error.QueueNeverSlotted;
    try std.testing.expectEqual(@as(u64, 2), info.position.epoch);
    try std.testing.expectEqual(@as(u64, 1), info.position.seq);
}

test "e2e: a newcomer whose only reachable peer is a follower is still admitted" {
    // Bug 2026-08-28-sweep3-follower-admitter-join-fails. `onHello` acks
    // `admitted = true`, then `admitNewcomer` authored the join *locally*, as
    // the admitter. A follower's slot names itself as leader, which the fold
    // refuses (`NotLeader`), the error closes the connection, and the joiner -
    // already told it was admitted - redials the same follower forever.
    const admission_key = schema.keyIndex("cluster.admission").?;
    const heartbeat = schema.keyIndex("cluster.heartbeat_ms").?;
    const genesis_changes = [_]validate.Change{
        .{ .key = admission_key, .value = .{
            .enum_value = schema.enumValue(admission_key, "open").?,
        } },
        .{ .key = heartbeat, .value = .{ .u64 = 50 } },
    };
    var tmp_a = std.testing.tmpDir(.{});
    tmp_a.dir.createDir(tio, "data", .default_dir) catch {};
    {
        const data_dir = try tmp_a.dir.openDir(tio, "data", .{ .iterate = true });
        try journal.init(test_alloc, tio, data_dir, &genesis_changes, "main", &journal.wallClock);
    }
    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(tio);
    const a = try triNodeInit("a", null, &hub, null, tmp_a, null);
    defer triNodeStop(&a);
    const b = try triNodeInit(
        "b",
        "a",
        &hub,
        crypto.sign.Ed25519.KeyPair.generate(tio),
        null,
        null,
    );
    defer triNodeStop(&b);

    // B is a member and at head before C arrives, so C's admitter is a
    // settled follower rather than a still-backfilling one.
    {
        const deadline = wallMs(tio) + 20_000;
        var ready = false;
        while (wallMs(tio) < deadline) {
            if (a.node.control.memberCount() == 2 and !b.cn.isSyncing()) {
                ready = true;
                break;
            }
            std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        try std.testing.expect(ready);
    }

    // C is seeded only at B. Nothing tells C the leader's address, and A
    // cannot dial a member it has never folded, so B is the only route in.
    const c = try triNodeInit(
        "c",
        "b",
        &hub,
        crypto.sign.Ed25519.KeyPair.generate(tio),
        null,
        null,
    );
    defer triNodeStop(&c);

    {
        const deadline = wallMs(tio) + 20_000;
        var admitted = false;
        while (wallMs(tio) < deadline) {
            if (a.node.control.memberCount() == 3) {
                admitted = true;
                break;
            }
            std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        try std.testing.expect(admitted);
    }

    // The member the leader folded is C, by id, read back over the wire.
    // The page is arena-backed by the client and freed on its next call.
    const page = try a.client.members();
    var found = false;
    for (page.members) |m| {
        if (std.mem.eql(u8, &m.id, &c.node.member_id)) found = true;
    }
    try std.testing.expect(found);
}

test "embedded host appends through the loop from its own thread (PRD 0005)" {
    // A founds with open admission and fast failure detection; B and C join.
    // The host — the test thread — appends through the loop of a follower
    // (B: queued, forwarded, slotted by A) and of the leader (A: slotted
    // directly), then both entries must be in every member's fold and read
    // back over the wire.
    const admission_key = schema.keyIndex("cluster.admission").?;
    const heartbeat = schema.keyIndex("cluster.heartbeat_ms").?;
    const suspect = schema.keyIndex("cluster.suspect_after_ms").?;
    const genesis_changes = [_]validate.Change{
        .{ .key = admission_key, .value = .{
            .enum_value = schema.enumValue(admission_key, "open").?,
        } },
        .{ .key = heartbeat, .value = .{ .u64 = 50 } },
        .{ .key = suspect, .value = .{ .u64 = 800 } },
    };
    var tmp_a = std.testing.tmpDir(.{});
    tmp_a.dir.createDir(tio, "data", .default_dir) catch {};
    {
        const data_dir = try tmp_a.dir.openDir(tio, "data", .{ .iterate = true });
        try journal.init(test_alloc, tio, data_dir, &genesis_changes, "main", &journal.wallClock);
    }
    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(tio);
    const a = try triNodeInit("a", null, &hub, null, tmp_a, null);
    defer triNodeStop(&a);
    const b_kp = crypto.sign.Ed25519.KeyPair.generate(tio);
    const b = try triNodeInit("b", "a", &hub, b_kp, null, null);
    defer triNodeStop(&b);
    const c_kp = crypto.sign.Ed25519.KeyPair.generate(tio);
    const c = try triNodeInit("c", "a", &hub, c_kp, null, null);
    defer triNodeStop(&c);

    // Both joiners reach the founder's view, then settle.
    {
        const deadline = wallMs(tio) + 20_000;
        while (wallMs(tio) < deadline) {
            const hb = b.client.hello() catch continue;
            const hc = c.client.hello() catch continue;
            if (hb.epoch >= 1 and hc.epoch >= 1) break;
        }
        const hb = b.client.hello() catch return error.NotJoined;
        const hc = c.client.hello() catch return error.NotJoined;
        if (hb.epoch < 1 or hc.epoch < 1) return error.NotJoined;
        // Settle = the joiners' backfills reached the head; wait for that
        // state instead of a fixed guess at the backfill time.
        const settle_deadline = wallMs(tio) + 10_000;
        var settled = false;
        while (wallMs(tio) < settle_deadline) {
            if (!b.cn.isSyncing() and !c.cn.isSyncing()) {
                settled = true;
                break;
            }
            std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        try std.testing.expect(settled);
    }

    // The host's own writes: through the follower (forwarded) and the
    // leader (slotted directly). Both block until the slot folds back.
    const id_follower = try b.cn.localAppend(tio, "main", "via-follower", 0);
    const id_leader = try a.cn.localAppend(tio, "main", "via-leader", 0);
    try std.testing.expect(std.mem.eql(u8, &id_follower.author, &b.node.member_id));
    try std.testing.expect(std.mem.eql(u8, &id_leader.author, &a.node.member_id));

    // Every member's fold has both entries.
    const main_id = a.node.journalIdByName("main").?;
    const deadline = wallMs(tio) + 15_000;
    var converged = false;
    while (wallMs(tio) < deadline) {
        const folds = [_]*chain.FoldState{
            &a.node.journals.get(main_id).?.fold,
            &b.node.journals.get(main_id).?.fold,
            &c.node.journals.get(main_id).?.fold,
        };
        var ok = true;
        for (folds) |f| {
            if (f.entries.get(id_follower) == null or f.entries.get(id_leader) == null) {
                ok = false;
            }
        }
        if (ok) {
            converged = true;
            break;
        }
        std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(100), .awake) catch {};
    }
    try std.testing.expect(converged);

    // And they read back over the wire from a follower.
    const have = try bothPayloads(c.client, "main", "via-follower", "via-leader");
    try std.testing.expect(have);
}

test "embedded host reads through the loop from its own thread (PRD 0005)" {
    // A founds with open admission and fast failure detection; B joins. The
    // host — the test thread — appends through the loop (leader and
    // follower) exactly as the write-path test above, then reads the journal
    // back through its own member's loop: `localReadRange` posts the read to
    // the loop, which runs it over its own state and hands the host the
    // copied records — the host thread never touches the folds while the
    // loop runs.
    const admission_key = schema.keyIndex("cluster.admission").?;
    const heartbeat = schema.keyIndex("cluster.heartbeat_ms").?;
    const suspect = schema.keyIndex("cluster.suspect_after_ms").?;
    const genesis_changes = [_]validate.Change{
        .{ .key = admission_key, .value = .{
            .enum_value = schema.enumValue(admission_key, "open").?,
        } },
        .{ .key = heartbeat, .value = .{ .u64 = 50 } },
        .{ .key = suspect, .value = .{ .u64 = 800 } },
    };
    var tmp_a = std.testing.tmpDir(.{});
    tmp_a.dir.createDir(tio, "data", .default_dir) catch {};
    {
        const data_dir = try tmp_a.dir.openDir(tio, "data", .{ .iterate = true });
        try journal.init(test_alloc, tio, data_dir, &genesis_changes, "main", &journal.wallClock);
    }
    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(tio);
    const a = try triNodeInit("a", null, &hub, null, tmp_a, null);
    defer triNodeStop(&a);
    const b_kp = crypto.sign.Ed25519.KeyPair.generate(tio);
    const b = try triNodeInit("b", "a", &hub, b_kp, null, null);
    defer triNodeStop(&b);

    // The joiner reaches the founder's view, then settles.
    {
        const deadline = wallMs(tio) + 20_000;
        while (wallMs(tio) < deadline) {
            const hb = b.client.hello() catch continue;
            if (hb.epoch >= 1) break;
        }
        const hb = b.client.hello() catch return error.NotJoined;
        if (hb.epoch < 1) return error.NotJoined;
        // Settle = B's backfill reached the head; wait for that state
        // instead of a fixed guess at the backfill time.
        const settle_deadline = wallMs(tio) + 10_000;
        var settled = false;
        while (wallMs(tio) < settle_deadline) {
            if (!b.cn.isSyncing()) {
                settled = true;
                break;
            }
            std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        try std.testing.expect(settled);
    }

    // The host's own writes: on the follower (forwarded) and on the leader
    // (slotted directly). Both block until the slot folds back.
    _ = try b.cn.localAppend(tio, "main", "via-follower", 0);
    _ = try a.cn.localAppend(tio, "main", "via-leader", 0);

    // Read back through the loop, polling until the follower's forwarded
    // entry replicates: the loop-routed read is the safe way to wait.
    const main_id = b.node.journalIdByName("main").?;
    const Seen = struct {
        payloads: [2][]const u8 = .{ "via-follower", "via-leader" },
        found: [2]bool = @as([2]bool, @splat(false)),
        ids: [2]entry.Id = undefined,
        count: usize = 0,
    };
    var seen = Seen{};
    const deadline = wallMs(tio) + 15_000;
    while (wallMs(tio) < deadline) {
        seen = .{};
        try b.cn.localReadRange(tio, main_id, null, null, false, false, &seen, struct {
            fn on(s: *Seen, _: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
                const e = en orelse return error.PayloadDropped;
                for (s.payloads, 0..) |p, i| {
                    if (std.mem.eql(u8, e.payload, p)) {
                        s.found[i] = true;
                        s.ids[i] = e.id();
                    }
                }
                s.count += 1;
            }
        }.on);
        if (seen.count == 2) break;
        std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(100), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 2), seen.count);
    try std.testing.expect(seen.found[0] and seen.found[1]);
    // Each write is authored by the member that appended it.
    var saw_b = false;
    var saw_a = false;
    for (seen.ids[0..2]) |id| {
        if (std.mem.eql(u8, &id.author, &b.node.member_id)) saw_b = true;
        if (std.mem.eql(u8, &id.author, &a.node.member_id)) saw_a = true;
    }
    try std.testing.expect(saw_b and saw_a);

    // An empty window reads nothing.
    var empty: usize = 0;
    try b.cn.localReadRange(
        tio,
        main_id,
        .{ .epoch = 1, .seq = 1 },
        .{ .epoch = 1, .seq = 0 },
        false,
        false,
        &empty,
        struct {
            fn on(c: *usize, _: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {
                c.* += 1;
            }
        }.on,
    );
    try std.testing.expectEqual(@as(usize, 0), empty);
}

/// The number of worker threads an `Io.Threaded` currently owns, walked off
/// its intrusive `worker_threads` list. `Threaded` spawns a worker only from
/// its `async`/`concurrent` paths; ordinary file I/O runs on the calling
/// thread. So on an `Io` nothing else shares, this count is exactly the
/// threads the library caused to exist.
///
/// It reads a field of `std.Io.Threaded` that is not part of its documented
/// API, which is the price of counting threads without libc: `std.Thread`
/// exposes no enumeration, and neither macOS nor Linux offers one portably.
/// A Zig upgrade that renames the field breaks this test loudly, which is
/// the failure mode to prefer over a test that cannot check the claim.
fn workerThreadCount(t: *std.Io.Threaded) usize {
    var n: usize = 0;
    var it = t.worker_threads.load(.acquire);
    while (it) |thread| : (it = thread.next) n += 1;
    return n;
}

test "(PRD 0005 G5) no thread exists before start(), and the size-1 path needs none" {
    // G5 has two halves. The first is that the size-1 path creates no
    // threads at all. Both worker limits are zero, so `Threaded` cannot
    // hand work to a worker. Opening the store,
    // appending and reading all complete there, and the worker count stays
    // zero.
    {
        var solo = std.Io.Threaded.init(test_alloc, .{
            .async_limit = .nothing,
            .concurrent_limit = .nothing,
        });
        defer solo.deinit();
        const sio = solo.io();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        tmp.dir.createDir(sio, "data", .default_dir) catch {};
        {
            const dd = try tmp.dir.openDir(sio, "data", .{ .iterate = true });
            try journal.init(test_alloc, sio, dd, &.{}, "main", &journal.wallClock);
        }
        const dd = try tmp.dir.openDir(sio, "data", .{ .iterate = true });
        var node = try journal.Node.open(test_alloc, sio, dd, .{ .fsync = .never });
        defer node.deinit();
        const main_id = node.journalIdByName("main").?;
        _ = try node.append(main_id, "size-1", 0);
        var seen: usize = 0;
        try node.readRange(main_id, null, null, false, false, &seen, struct {
            fn on(c: *usize, _: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
                if (en != null) c.* += 1;
            }
        }.on);
        try std.testing.expectEqual(@as(usize, 1), seen);
        try std.testing.expectEqual(@as(usize, 0), workerThreadCount(&solo));
    }

    // The second half is that nothing runs before the host asks for it:
    // `ClusterNode.init` folds the chain and builds the loop's state, and
    // `start()` is the only call that puts a task on the io. On an `Io` this
    // test owns exclusively, the worker count is zero right up to `start()`.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(64) });
    defer owned.deinit();
    const oio = owned.io();
    try std.testing.expectEqual(@as(usize, 0), workerThreadCount(&owned));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    var listener = try hub.listen(tio, test_alloc, "solo");
    const dialer = try hub.dialer(test_alloc, "solo");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .listener = listener,
        .address = "solo",
    });

    // Opening the store, folding the chain and building the member table
    // spawned nothing.
    try std.testing.expectEqual(@as(usize, 0), workerThreadCount(&owned));

    cn.start();
    defer {
        cn.stop();
        cn.waitForStop();
        listener.close(oio);
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }

    // `start()` is what spawns: the loop, the timer and the accept task each
    // take a worker. Poll rather than assume the spawns have landed.
    var threads: usize = 0;
    var tries: u32 = 0;
    while (tries < 500) : (tries += 1) {
        threads = workerThreadCount(&owned);
        if (threads > 0) break;
        std.Io.sleep(oio, std.Io.Duration.fromMilliseconds(10), .awake) catch break;
    }
    try std.testing.expect(threads > 0);
}

test "a deferred leave that refuses leaves no freed payload in the list" {
    // `reSlotDeferredLeaves` used to free each entry's payload inside the
    // loop and clear the list only after the loop finished. An error part
    // way through therefore returned with the already-freed entries still
    // in `merge_pending_leaves`, and the next free of that list - `deinit`,
    // `onPeerGone`, or the next `doMergeControl` - was a double free.
    //
    // The trigger here is the shape the merge itself produces: two leaves
    // from the losing branch, the first of which removes their author. The
    // second then fails `checkEntrySignature` with `UnknownAuthor`, because
    // the fold no longer knows the member that signed it.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "solo");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "solo",
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }

    // Two self-leaves by the founder. The list owns each payload, exactly
    // as `doMergeControl` hands them over.
    var leave_buf: [16]u8 = undefined;
    membership.encodeLeavePayload(.{ .member_id = node.member_id }, &leave_buf);
    var i: usize = 0;
    while (i < 2) : (i += 1) {
        var en = try cn.signedEntry(.leave, node.control.journal_id, &leave_buf, 0);
        en.payload = try test_alloc.dupe(u8, &leave_buf);
        errdefer test_alloc.free(en.payload);
        try cn.merge_pending_leaves.append(test_alloc, en);
    }

    // The first re-slot removes the founder - who is also the fold's leader
    // - so the second has no leader to validate its slot signature against
    // and is refused with `NotLeader`.
    try std.testing.expectError(error.NotLeader, cn.reSlotDeferredLeaves());

    // The refused entry is still in the list and still owns its payload;
    // the applied one is gone from it. Before the fix both were in the list
    // and the first one's payload was already freed, so the `deinit` in this
    // test's teardown double-freed it and the testing allocator aborted.
    try std.testing.expectEqual(@as(usize, 1), cn.merge_pending_leaves.items.len);
}

test "a seed peer named twice does not leak the second retry key" {
    // `seed_retry.put` keeps the key the map already holds, so the second
    // dupe of a repeated address was handed to nobody and never freed. The
    // testing allocator fails this test on that leak.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "solo");
    const seeds = [_][]const u8{ "peer-a", "peer-a", "peer-b" };
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "solo",
        .seed_peers = &seeds,
    });
    defer {
        cn.cancel();
        cn.group.await(oio) catch {};
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }

    cn.bootstrapDial();
    // Two distinct addresses, one entry each.
    try std.testing.expectEqual(@as(u32, 2), cn.seed_retry.count());
}

/// One member with a chain of its own, and connections that keep what is sent
/// on them. The clock is the test's.
const Lone = struct {
    owned: std.Io.Threaded,
    tmp: std.testing.TmpDir,
    node: *journal.Node,
    hub: net.transport.Hub,
    dialer: net.transport.Transport,
    cn: *ClusterNode,
    data_id: [16]u8,

    var sent: std.ArrayListUnmanaged([]u8) = .empty;
    var now_ms: u64 = 0;
    var ctx: u8 = 0;

    fn init(self: *Lone) !void {
        sent = .empty;
        now_ms = 1000;
        self.owned = .init(test_alloc, .{ .async_limit = .limited(16) });
        errdefer self.owned.deinit();
        const io = self.owned.io();
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDir(io, "data", .default_dir);
        const made = try self.tmp.dir.openDir(io, "data", .{ .iterate = true });
        try journal.init(test_alloc, io, made, &.{}, "main", &journal.wallClock);
        self.hub = .init(test_alloc);
        errdefer self.hub.deinit(io);
        self.dialer = try self.hub.dialer(test_alloc, "solo");
        try self.open();
    }

    fn open(self: *Lone) !void {
        const io = self.owned.io();
        const dir = try self.tmp.dir.openDir(io, "data", .{ .iterate = true });
        self.node = try journal.Node.open(test_alloc, io, dir, .{
            .fsync = .never,
            .replay_forward = true,
        });
        errdefer self.node.deinit();
        self.cn = try ClusterNode.init(test_alloc, io, self.node, .{
            .transport = self.dialer,
            .address = "solo",
            .elapsed_clock = .{ .ctx = &ctx, .read_fn = &struct {
                fn read(_: *anyopaque, _: std.Io) u64 {
                    return now_ms;
                }
            }.read },
        });
        var it = self.node.control.journals.keyIterator();
        self.data_id = it.next().?.*;
    }

    fn deinit(self: *Lone) void {
        self.dialer.deinit_fn(self.dialer.ctx);
        self.cn.deinit();
        self.hub.deinit(self.owned.io());
        self.node.deinit();
        self.tmp.cleanup();
        self.owned.deinit();
        for (sent.items) |body| test_alloc.free(body);
        sent.deinit(test_alloc);
    }

    /// A connection, to a member with this id if there is one.
    fn connect(self: *Lone, conn_id: u64, member: ?u8) !void {
        const Wire = struct {
            fn send(_: *anyopaque, _: std.Io, body: []const u8) net.transport.SendError!void {
                const copy = test_alloc.dupe(u8, body) catch return error.SendFailed;
                sent.append(test_alloc, copy) catch return error.SendFailed;
            }
            fn recv(
                _: *anyopaque,
                _: std.Io,
                _: std.mem.Allocator,
            ) net.transport.RecvError![]u8 {
                return error.EndOfStream;
            }
            fn nop(_: *anyopaque, _: std.Io) void {}
        };
        const id: ?[16]u8 = if (member) |m| @splat(m) else null;
        try self.cn.conns.put(test_alloc, conn_id, .{
            .conn = .{
                .ctx = &ctx,
                .recv_frame = Wire.recv,
                .send_frame = Wire.send,
                .shutdown_fn = Wire.nop,
                .close_fn = Wire.nop,
            },
            .member_id = id,
        });
        if (id) |known| try self.cn.members.put(test_alloc, known, .{
            .address = try test_alloc.dupe(u8, "there"),
            .public_key = @splat(0),
            .conn_id = conn_id,
            .last_heard_ms = now_ms,
            .state = .member,
        });
    }

    fn write(self: *Lone, payload: []const u8) !entry.Entry {
        const en = try self.cn.signedEntry(.data, self.data_id, payload, 0);
        try self.cn.noteBuilt(self.data_id, en.author_seq);
        _ = try self.cn.slotAndBroadcast(&en, false);
        return en;
    }

    /// How many messages of a kind went out.
    fn count(kind: message.Kind) usize {
        var n: usize = 0;
        for (sent.items) |body| n += @intFromBool(body[1] == @backingInt(kind));
        return n;
    }
};

test "a merge_ack counts only as the answer to an offer, and cuts nothing by itself" {
    // The frame has no body. It was once taken from any member and at any
    // time, and truncated every data journal (bug
    // 2026-08-29-merge-ack-unauthenticated).
    var lone: Lone = undefined;
    try lone.init();
    defer lone.deinit();
    const cn = lone.cn;
    _ = try lone.write("one");
    try cn.appendEpoch(.leader_lost);
    _ = try lone.write("two");
    const head = cn.headFor(lone.data_id);
    try lone.connect(7, 7);
    try lone.connect(8, 8);

    try cn.onMergeAck(7);
    try std.testing.expect(cn.yielding == null and !cn.isSyncing());

    try cn.yieldTo(@splat(7));
    try std.testing.expectEqual(@as(usize, 1), Lone.count(.merge_offer));
    try cn.onMergeAck(8);
    try std.testing.expect(!cn.yielding.?.acked);
    // More than was offered: the offer has to be made again.
    cn.yielding.?.stamp +%= 1;
    try cn.onMergeAck(7);
    try std.testing.expect(!cn.yielding.?.acked);
    try std.testing.expectEqual(@as(usize, 2), Lone.count(.merge_offer));

    try cn.onMergeAck(7);
    try std.testing.expect(cn.yielding.?.acked);
    // It looks for a record both have before it lets go of anything.
    try std.testing.expectEqual(@as(usize, 1), Lone.count(.sync_req));
    try std.testing.expectEqual(head, cn.headFor(lone.data_id));
    try std.testing.expectEqual(@as(usize, 2), cn.node.store.recordCount(lone.data_id));
}

test "a member that gives way keeps everything, slots nothing, and goes on when nobody answers" {
    var lone: Lone = undefined;
    try lone.init();
    defer lone.deinit();
    const cn = lone.cn;
    _ = try lone.write("one");
    try cn.appendEpoch(.leader_lost);
    _ = try lone.write("two");
    const control = cn.node.control.head.?;
    const data = cn.headFor(lone.data_id);
    try lone.connect(9, 9);

    try cn.yieldTo(@splat(9));
    try std.testing.expect(cn.isSyncing() and !cn.isLeader());
    for (0..8) |_| {
        Lone.now_ms += sync_response_timeout_ms;
        cn.members.getPtr(@splat(9)).?.last_heard_ms = Lone.now_ms;
        if (cn.yielding != null) try cn.driveBackfill();
        try std.testing.expectEqual(control, cn.node.control.head.?);
        try std.testing.expectEqual(data, cn.headFor(lone.data_id));
    }
    try std.testing.expectEqual(@as(usize, 3), Lone.count(.merge_offer));
    try std.testing.expect(cn.yielding == null and !cn.isSyncing() and cn.isLeader());

    // Gone altogether: the same at once.
    try cn.yieldTo(@splat(9));
    cn.members.getPtr(@splat(9)).?.state = .lost;
    try cn.driveBackfill();
    try std.testing.expect(cn.yielding == null and cn.isLeader());
}

test "an offer waits for older answers and for the one before it, and freezes nothing" {
    // Of two members that offered at once the second was forgotten, and one
    // offer naming the receiver's own leader stopped its replication for good
    // (bug 2026-08-31-merge-offer-names-my-own-leader).
    var lone: Lone = undefined;
    try lone.init();
    defer lone.deinit();
    const cn = lone.cn;
    const offer = message.MergeOffer{
        .branch_leader = cn.node.member_id,
        .branch_head = .{ .epoch = 1, .seq = 1 },
    };
    try lone.connect(7, 7);
    try lone.connect(8, 8);
    try lone.connect(11, null);
    cn.conns.getPtr(7).?.pages_due = 1;
    try cn.onMergeOffer(7, offer);
    try cn.onMergeOffer(8, offer);
    try cn.onMergeOffer(8, offer);
    try std.testing.expectEqual(@as(usize, 0), Lone.count(.sync_req));
    try std.testing.expectEqual(@as(usize, 1), cn.offers.items.len);

    const nothing = message.SyncPage{
        .journal_id = lone.data_id,
        .next = first_position,
        .records = &.{},
    };
    try cn.onSyncPage(7, nothing);
    try std.testing.expectEqual(@as(usize, 1), Lone.count(.sync_req));

    // It still leads and slots, and the members hear of it.
    const before = Lone.count(.slot);
    _ = try lone.write("meanwhile");
    try std.testing.expectEqual(before + 2, Lone.count(.slot));
    try std.testing.expect(cn.isLeader());

    // The first one is gone: the second has its turn.
    cn.onPeerGone(7);
    cn.nextTalk();
    try std.testing.expectEqual(@as(u64, 8), cn.talk.?.conn_id);
    try std.testing.expectEqual(@as(usize, 2), Lone.count(.sync_req));

    // A leader nobody knows is no leader.
    try cn.onMergeOffer(11, .{ .branch_leader = @splat(99), .branch_head = offer.branch_head });
    try std.testing.expect(cn.conns.getPtr(11).?.closing);
}

test "an entry of another branch is slotted once, and broadcast as re-slotted" {
    // Both members of a branch bring the same entries. And unless the flag is
    // set, others refuse what the branch's own leader wrote (bug
    // 2026-08-30-merge-data-broadcast-reslotted-false).
    var lone: Lone = undefined;
    try lone.init();
    defer lone.deinit();
    const cn = lone.cn;
    try lone.connect(9, 9);
    const en = try cn.signedEntry(.data, lone.data_id, "from the other branch", 0);
    try cn.noteBuilt(lone.data_id, en.author_seq);
    const sl = try cn.reslot(&en, @splat(0), 1, 0);
    const records = try test_alloc.alloc(u8, segment.recordSize(&sl, &en));
    defer test_alloc.free(records);
    segment.encodeRecord(&sl, &en, records);

    cn.talk = .{ .conn_id = 9, .step = .fetch, .journal_id = lone.data_id, .walk = .over(0) };
    for (0..2) |_| try cn.takeRecords(records);
    try std.testing.expectEqual(@as(usize, 1), Lone.count(.slot));
    var msg = try message.decode(test_alloc, Lone.sent.items[0]);
    defer msg.deinit(test_alloc);
    try std.testing.expect(msg.slot.reslotted);
}

test "a merge_ack that fails part-way leaves the offer outstanding" {
    var lone: Lone = undefined;
    try lone.init();
    defer lone.deinit();
    const cn = lone.cn;
    _ = try lone.write("one");
    try lone.connect(7, 7);
    try cn.yieldTo(@splat(7));
    var failing = std.testing.FailingAllocator.init(test_alloc, .{ .fail_index = 0 });
    const real = cn.allocator;
    cn.allocator = failing.allocator();
    const result = cn.onMergeAck(7);
    cn.allocator = real;
    try std.testing.expectError(error.OutOfMemory, result);
    try std.testing.expect(!cn.yielding.?.acked);
    try cn.onMergeAck(7);
    try std.testing.expect(cn.yielding.?.acked);
}

test "a branch that was cut comes back unless the other chain brought all of it" {
    // A member dropped its branch when the other leader had taken it, and lost
    // that leader before it had fetched it again. Without its own entries it
    // wrote on with a third member, which then had to refuse the earlier ones:
    // an author's entries are taken in their order only.
    var lone: Lone = undefined;
    try lone.init();
    defer lone.deinit();
    const cn = lone.cn;
    _ = try lone.write("one");
    _ = try lone.write("two");
    const last = try lone.write("three");
    const head = cn.headFor(lone.data_id);
    const waiting = try cn.signedEntry(.data, lone.data_id, "waits", 0);
    try cn.noteBuilt(lone.data_id, waiting.author_seq);
    try lone.connect(7, 7);

    for (0..2) |round| {
        cn.setSyncing(true);
        cn.follow = @splat(7);
        try cn.node.queue.append(&waiting);
        try std.testing.expect(try cn.cutBack(&.{.{ .journal_id = lone.data_id, .keep = 1 }}));
        try std.testing.expectEqual(1, cn.node.store.recordCount(lone.data_id));
        try std.testing.expect(!cn.entryKnown(lone.data_id, last.id()));
        try std.testing.expectEqual(waiting.author_seq + 1, cn.nextAuthorSeq(lone.data_id));
        if (round == 0) {
            // Nothing left to ask it for, and it did not bring them.
            try cn.driveBackfill();
        } else {
            cn.members.getPtr(@splat(7)).?.state = .lost;
            try cn.driveBackfill();
        }
        try std.testing.expect(!cn.aside and !cn.isSyncing());
        try std.testing.expect(cn.entryKnown(lone.data_id, last.id()));
        // It leads, so what waited is slotted behind them.
        try std.testing.expect(cn.entryKnown(lone.data_id, waiting.id()));
        try std.testing.expectEqual(head.next(), cn.headFor(lone.data_id));
    }
}

test "after a dropped forward nothing is taken from that connection" {
    // Between two leaders, or while it changed chains, a member dropped what
    // was forwarded to it and later took the next one. The dropped one could
    // not be slotted behind that: a write that was never acknowledged, and
    // blocked its author's queue.
    var lone: Lone = undefined;
    try lone.init();
    defer lone.deinit();
    const cn = lone.cn;
    try lone.connect(7, 7);
    try lone.connect(8, 8);
    var frames: [2][entry.header_len + 3]u8 = undefined;
    for (&frames, [_][]const u8{ "one", "two" }) |*frame, payload| {
        const en = try cn.signedEntry(.data, lone.data_id, payload, 0);
        try cn.noteBuilt(lone.data_id, en.author_seq);
        entry.encodeHeader(&en, frame[0..entry.header_len]);
        @memcpy(frame[entry.header_len..], payload);
    }
    const before = cn.headFor(lone.data_id);
    cn.setSyncing(true);
    try cn.onForward(7, .{ .entry_bytes = &frames[0] });
    try std.testing.expect(!cn.conns.getPtr(7).?.closing);
    cn.setSyncing(false);
    try cn.onForward(7, .{ .entry_bytes = &frames[1] });
    cn.commit();
    try std.testing.expectEqual(before, cn.headFor(lone.data_id));
    try std.testing.expect(cn.conns.getPtr(7).?.closing);
    // On the next connection its author sends both.
    for (&frames) |*frame| try cn.onForward(8, .{ .entry_bytes = frame });
    cn.commit();
    try std.testing.expectEqual(2, cn.node.store.recordCount(lone.data_id));
}

test "writes wait behind one whose author is not known yet" {
    // Its join was slotted between its first and its second write, so the
    // second one was taken and the first one never could be.
    var lone: Lone = undefined;
    try lone.init();
    defer lone.deinit();
    const cn = lone.cn;
    for ([_]u8{ 7, 8 }) |m| try lone.connect(m, m);
    const pair = std.crypto.sign.Ed25519.KeyPair.generate(lone.owned.io());
    const newcomer = membership.JoinPayload{
        .member_id = chain.deriveMemberId(pair.public_key.toBytes()),
        .public_key = pair.public_key.toBytes(),
        .address = "newcomer",
    };
    var frames: [2][entry.header_len + 3]u8 = undefined;
    for (&frames, [_][]const u8{ "one", "two" }, 1..) |*frame, payload, seq| {
        var en = cn.unsignedEntry(lone.data_id, payload, 0);
        en.author = newcomer.member_id;
        en.author_seq = seq;
        en.payload_hash = entry.payloadHash(payload);
        en.signature = (try entry.sign(pair, &en)).toBytes();
        entry.encodeHeader(&en, frame[0..entry.header_len]);
        @memcpy(frame[entry.header_len..], payload);
    }
    try cn.onForward(7, .{ .entry_bytes = &frames[0] });
    cn.commit();
    var join: [200]u8 = undefined;
    const payload = join[0..membership.joinPayloadLen(newcomer)];
    membership.encodeJoinPayload(newcomer, payload);
    try lone.node.appendControl(.join, payload, &lone.node.control);
    try cn.onForward(7, .{ .entry_bytes = &frames[1] });
    cn.commit();
    try std.testing.expectEqual(0, lone.node.store.recordCount(lone.data_id));
    try std.testing.expect(cn.conns.getPtr(7).?.closing);
    for (&frames) |*frame| try cn.onForward(8, .{ .entry_bytes = frame });
    cn.commit();
    try std.testing.expectEqual(2, lone.node.store.recordCount(lone.data_id));
}

test "a queued entry whose slot was erased meanwhile is done" {
    var lone: Lone = undefined;
    try lone.init();
    defer lone.deinit();
    const cn = lone.cn;
    const key = struct {
        fn choice(comptime name: []const u8, value: []const u8) validate.Change {
            const k = comptime schema.keyIndex(name).?;
            return .{ .key = k, .value = .{ .enum_value = schema.enumValue(k, value).? } };
        }
    };
    try lone.node.changeSettings(lone.data_id, &.{
        key.choice("ttl.enforce", "per_entry"),
        key.choice("ttl.action", "delete"),
        key.choice("ttl.retain", "none"),
    });
    const en = try cn.signedEntry(.data, lone.data_id, "short-lived", 1);
    try cn.noteBuilt(lone.data_id, en.author_seq);
    _ = try cn.slotAndBroadcast(&en, false);
    lone.node.now = &struct {
        fn later(io: std.Io) i64 {
            return journal.wallClock(io) + 1000;
        }
    }.later;
    try lone.node.checkpoint(lone.data_id);
    // As after a restart, or on a member that backfilled only then.
    try lone.node.refold();
    try std.testing.expect(!cn.entryKnown(lone.data_id, en.id()));
    try cn.node.queue.append(&en);
    const before = cn.headFor(lone.data_id);
    try cn.reforwardQueue();
    try std.testing.expectEqual(0, cn.node.queue.queued_bytes);
    try std.testing.expectEqual(before, cn.headFor(lone.data_id));
}

test "data of a term that the control chain lacks is queued again by the open" {
    // An open skipped such records and left them in the file, and the next one
    // was written behind them: the journal did not open any more.
    var lone: Lone = undefined;
    try lone.init();
    defer lone.deinit();
    _ = try lone.write("one");
    const head = lone.node.control.head.?;
    try lone.cn.appendEpoch(.leader_lost);
    const later = try lone.write("two");
    try lone.node.store.truncate(lone.node.control.journal_id, head);
    for (0..2) |round| {
        lone.cn.deinit();
        lone.node.deinit();
        try lone.open();
        // It leads, so it has slotted what is queued.
        try std.testing.expect(lone.cn.entryKnown(lone.data_id, later.id()));
        if (round == 0) _ = try lone.write("three");
        try std.testing.expectEqual(3, lone.node.store.recordCount(lone.data_id));
    }
    // Nor does a member take such a record from a peer.
    const early = try lone.cn.signedEntry(.data, lone.data_id, "early", 0);
    var sl = slot.Slot{
        .epoch = 2,
        .seq = 1,
        .slot_ts_ms = lone.cn.nowMs(),
        .entry_hash = entry.entryHash(&early),
        .prev_slot_hash = lone.cn.headHashFor(lone.data_id),
        .leader = lone.node.member_id,
        .signature = undefined,
    };
    sl.signature = (try slot.signWith(try lone.node.key(), &sl)).toBytes();
    try std.testing.expectError(
        error.BadPosition,
        lone.node.applyReplicated(lone.data_id, &sl, &early, false, null),
    );
}

test "a cut leaves no data that the control chain does not cover" {
    // Both sides had the second record word for word, but not its term. It was
    // kept, the refold refused it, and the cut was undone and tried for ever.
    var lone: Lone = undefined;
    try lone.init();
    defer lone.deinit();
    const cn = lone.cn;
    _ = try lone.write("one");
    const control_id = lone.node.control.journal_id;
    const keep = lone.node.store.recordCount(control_id);
    try cn.appendEpoch(.leader_lost);
    const later = try lone.write("two");
    try lone.connect(7, 7);
    cn.setSyncing(true);
    try std.testing.expect(try cn.cutBack(&.{.{ .journal_id = control_id, .keep = keep }}));
    try std.testing.expectEqual(1, lone.node.store.recordCount(lone.data_id));
    try std.testing.expect(lone.node.foldsAll());
    try cn.putBack();
    try std.testing.expect(cn.entryKnown(lone.data_id, later.id()));
    try std.testing.expectEqual(@as(u64, 2), cn.epochNumber());
}

test "a member that follows one asks and hears no other" {
    // A third member on a chain that gives way too said by its heartbeat that it
    // is ahead. Asked, it sent a record that did not fit, and the change of
    // chains was undone and begun again with every heartbeat, for ever.
    var lone: Lone = undefined;
    try lone.init();
    defer lone.deinit();
    const cn = lone.cn;
    for ([_]u8{ 7, 8 }) |m| try lone.connect(m, m);
    try cn.followFrom(@splat(7));
    cn.sync_in_flight = false;
    const asked = Lone.count(.sync_req);
    const ahead = slot.Position{ .epoch = 9, .seq = 9 };
    try cn.onHeartbeat(8, .{
        .member_id = @splat(8),
        .epoch = ahead.epoch,
        .head = ahead,
        .last_ack = ahead,
    });
    try std.testing.expectEqual(asked, Lone.count(.sync_req));
    // An answer to a question from before that: a chain with nothing at my head.
    try cn.onSyncPage(8, .{
        .journal_id = cn.node.control.journal_id,
        .next = first_position,
        .records = &.{},
    });
    try std.testing.expect(cn.yielding == null and cn.isSyncing());
    try std.testing.expectEqual(@as(?[16]u8, @splat(7)), cn.follow);
}

test "the same entry in another slot is not the same record" {
    // Two merged chains passed for one, because each knew the entry that the
    // other had at its head. So a member wrote on before the leader had what it
    // had written earlier.
    var lone: Lone = undefined;
    try lone.init();
    defer lone.deinit();
    const cn = lone.cn;
    for ([_][]const u8{ "one", "two" }) |payload| _ = try lone.write(payload);
    for ([_]u64{ 1, 2 }) |seq| {
        var sl = (try lone.node.store.slotAt(lone.data_id, .{ .epoch = 1, .seq = seq })).?;
        try std.testing.expect(try cn.slotKnown(lone.data_id, &sl));
        sl.prev_slot_hash = @splat(7);
        try std.testing.expect(!try cn.slotKnown(lone.data_id, &sl));
        sl.seq = 9;
        try std.testing.expect(!try cn.slotKnown(lone.data_id, &sl));
    }
}

test "offers end with the leadership" {
    // It fell in behind another leader, and still slotted a third one's branch.
    var lone: Lone = undefined;
    try lone.init();
    defer lone.deinit();
    const cn = lone.cn;
    for ([_]u8{ 7, 8 }) |m| try lone.connect(m, m);
    const offer = message.MergeOffer{
        .branch_leader = cn.node.member_id,
        .branch_head = .{ .epoch = 1, .seq = 1 },
    };
    for ([_]u8{ 7, 8 }) |m| try cn.onMergeOffer(m, offer);
    try std.testing.expect(cn.talk != null and cn.offers.items.len == 1);
    try cn.followFrom(@splat(7));
    cn.nextTalk();
    try std.testing.expect(cn.talk == null and cn.offers.items.len == 0);
}

test "a member whose clock is behind the chain can take over" {
    // The epoch entry had the bare time of day, which the fold refuses when it
    // is before the last slot: the election failed, and the loop stopped.
    var lone: Lone = undefined;
    try lone.init();
    defer lone.deinit();
    lone.node.now = &struct {
        fn early(io: std.Io) i64 {
            return journal.wallClock(io) - 60_000;
        }
    }.early;
    try lone.cn.appendEpoch(.leader_lost);
    try std.testing.expectEqual(@as(u64, 2), lone.cn.epochNumber());
}

test "a timed-out sync response releases the in-flight flag" {
    // Bug 2026-08-30-sync-in-flight-stuck: a sync page lost to a conn race
    // left `sync_in_flight` set forever, silently blocking every later sync
    // request (requestSync is a no-op while it is set) and the heartbeat
    // gap catch-up - the member's catch-up was stranded. The tick's
    // watchdog releases it after `sync_response_timeout_ms`, so the next
    // request retries.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "solo");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "solo",
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }

    // A sync sent long ago whose response never came.
    cn.sync_in_flight = true;
    cn.sync_started_at_ms = cn.elapsedMs() -| (sync_response_timeout_ms + 1000);
    try cn.onTick();
    try std.testing.expect(!cn.sync_in_flight);

    // A recent sync stays in flight.
    cn.sync_in_flight = true;
    cn.sync_started_at_ms = cn.elapsedMs();
    try cn.onTick();
    try std.testing.expect(cn.sync_in_flight);
}

test "a broadcast dropped while backfilling leaves a cursor behind" {
    // `onSlot` drops every broadcast while `syncing` is set. Nothing used
    // to be recorded, so a record the backfill had already passed was lost
    // for good: no later record on that journal ever arrives to trip the
    // `BadPrevHash` re-sync, and `onHeartbeat`'s gap catch-up only compares
    // the control head.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "solo");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "solo",
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }

    var jit = node.control.journals.keyIterator();
    const data_id = (jit.next() orelse return error.NoDataJournal).*;

    // One record on the data journal, so the head is real.
    {
        const en = try cn.signedEntry(.data, data_id, "one", 0);
        try cn.noteBuilt(data_id, en.author_seq);
        _ = try cn.slotAndBroadcast(&en, false);
    }
    const head = cn.headFor(data_id);

    // The backfill has already drained every cursor but `syncing` is still
    // set - the window between the empty sync page and the next tick's
    // `driveBackfill`. A broadcast landing here is dropped.
    cn.setSyncing(true);
    cn.sync_cursors.clearRetainingCapacity();
    const en2 = try cn.signedEntry(.data, data_id, "two", 0);
    const sl2 = slot.Slot{
        .epoch = head.epoch,
        .seq = head.seq + 1,
        .slot_ts_ms = cn.nowMs(),
        .entry_hash = entry.entryHash(&en2),
        .prev_slot_hash = cn.headHashFor(data_id),
        .leader = node.member_id,
        .signature = undefined,
    };
    try cn.onSlot(3, .{ .reslotted = false, .record = &.{}, .sl = sl2, .en = en2 });

    // The record was not folded - that part is unchanged - but the journal
    // now has a cursor at the missing position, so the next `driveBackfill`
    // fetches it instead of leaving the member silently one record behind.
    try std.testing.expectEqual(head, cn.headFor(data_id));
    const cursor = cn.sync_cursors.get(data_id) orelse return error.NoCursor;
    try std.testing.expectEqual(head.next(), cursor);
}

test "a sync page whose cursor does not advance is refused, not looped on" {
    // Bug 2026-08-31-sync-page-cursor-unvalidated. `onSyncPage` stored the
    // peer's `next` verbatim. A page whose cursor is at or behind the
    // position it answers makes `driveBackfill` re-issue exactly the same
    // `sync_req` on every tick, and `syncing` is cleared only once every
    // cursor has drained - so the member stays ineligible for leadership,
    // never drains its durable queue, and pays a page round trip per tick
    // for good. The wire client's own copy of this cursor was checked (bug
    // 2026-08-29-client-read-cursor-assert); the node's was not.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "solo");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "solo",
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }

    const Sink = struct {
        fn send(_: *anyopaque, _: std.Io, _: []const u8) net.transport.SendError!void {}
        fn recv(
            _: *anyopaque,
            _: std.Io,
            _: std.mem.Allocator,
        ) net.transport.RecvError![]u8 {
            return error.EndOfStream;
        }
        fn nop(_: *anyopaque, _: std.Io) void {}
    };
    var sink_ctx: u8 = 0;
    try cn.conns.put(test_alloc, 9, .{ .conn = .{
        .ctx = &sink_ctx,
        .recv_frame = Sink.recv,
        .send_frame = Sink.send,
        .shutdown_fn = Sink.nop,
        .close_fn = Sink.nop,
    } });

    // The page carries a record this member has already folded - the
    // genesis slot - so the record loop skips it as a redelivery and
    // reaches the cursor bookkeeping, which is what is under test.
    const control_id = cn.node.control.journal_id;
    var records = std.ArrayListUnmanaged(u8).empty;
    defer records.deinit(test_alloc);
    {
        const Ctx = struct {
            cn: *ClusterNode,
            records: *std.ArrayListUnmanaged(u8),
            bytes: usize,
        };
        var ctx = Ctx{ .cn = cn, .records = &records, .bytes = 0 };
        try cn.node.store.scanFrom(control_id, .{ .epoch = 1, .seq = 1 }, &ctx, struct {
            fn cb(c: *Ctx, sl: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
                if (c.bytes > 0) return; // one record is enough
                const e = en orelse return;
                try c.cn.encodeRecordIntoPage(c.records, sl, e, &c.bytes, 64 * 1024);
            }
        }.cb);
        try std.testing.expect(records.items.len > 0);
    }

    // Backfilling, with the cursor a page would answer.
    cn.setSyncing(true);
    const cursor = cn.headFor(control_id);
    try cn.sync_cursors.put(test_alloc, control_id, cursor);

    // The peer answers with records and a cursor that moved backwards.
    try cn.onSyncPage(9, .{
        .journal_id = control_id,
        .next = .{ .epoch = 1, .seq = 1 },
        .records = records.items,
    });

    // Refused: the cursor keeps the value it had rather than the one that
    // cannot make progress, and the connection is dropped - the peer is not
    // following the protocol.
    try std.testing.expectEqual(cursor, cn.sync_cursors.get(control_id).?);
    try std.testing.expect(cn.conns.getPtr(9).?.closing);

    // The same for a cursor that merely stands still.
    cn.conns.getPtr(9).?.closing = false;
    try cn.onSyncPage(9, .{
        .journal_id = control_id,
        .next = cursor,
        .records = records.items,
    });
    try std.testing.expectEqual(cursor, cn.sync_cursors.get(control_id).?);
    try std.testing.expect(cn.conns.getPtr(9).?.closing);

    // Not a blanket refusal: one that does advance is taken. The page brought
    // nothing new, but what follows may only not have fitted on it.
    cn.conns.getPtr(9).?.closing = false;
    const ahead = slot.Position{ .epoch = 1, .seq = 5 };
    try cn.onSyncPage(9, .{
        .journal_id = control_id,
        .next = ahead,
        .records = records.items,
    });
    try std.testing.expectEqual(cursor, cn.sync_cursors.get(control_id).?);
    try std.testing.expect(!cn.conns.getPtr(9).?.closing);
    // Nothing behind it either: this journal is not asked for again.
    cn.asked_from = cursor.next();
    try cn.onSyncPage(9, .{ .journal_id = control_id, .next = cursor.next(), .records = &.{} });
    try std.testing.expectEqual(null, cn.sync_cursors.get(control_id));
    try std.testing.expect(!cn.conns.getPtr(9).?.closing);
}

test "a sync page carries a compacted slot instead of skipping the gap" {
    // Bug 2026-08-28-sweep3-backfill-compacted-chain-loop. `onSyncReq`
    // dropped a compacted (slot-only) record from the page entirely, so the
    // requester never saw the position and the record that follows it could
    // not chain to the requester's head: the same window was re-requested on
    // every tick and the backfill never finished.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "solo");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "solo",
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }

    var jit = node.control.journals.keyIterator();
    const data_id = (jit.next() orelse return error.NoDataJournal).*;

    // Three records; the middle one is then compacted away under
    // `retain = none`, which keeps its slot and drops its entry.
    var middle: entry.Id = undefined;
    for ([_][]const u8{ "one", "two", "three" }, 0..) |payload, i| {
        const en = try cn.signedEntry(.data, data_id, payload, 0);
        try cn.noteBuilt(data_id, en.author_seq);
        _ = try cn.slotAndBroadcast(&en, false);
        if (i == 1) middle = en.id();
    }
    try node.store.compact(data_id, &.{middle}, .none);

    var capture = FrameCapture{};
    defer capture.deinit();
    try cn.conns.put(test_alloc, 9, .{ .conn = capture.conn() });

    try cn.onSyncReq(9, .{
        .journal_id = data_id,
        .from = .{ .epoch = 1, .seq = 1 },
        .max_bytes = 64 * 1024,
    });

    try std.testing.expectEqual(@as(usize, 1), capture.frames.items.len);
    var msg = try message.decode(test_alloc, capture.frames.items[0]);
    defer msg.deinit(test_alloc);
    const page = msg.sync_page;

    // Every position in the window is on the page, the compacted one as a
    // slot-only record: a page that silently omits it leaves the requester
    // unable to chain the record that follows.
    var kinds = std.ArrayListUnmanaged(bool).empty;
    defer kinds.deinit(test_alloc);
    var off: usize = 0;
    while (off < page.records.len) {
        const rec = try segment.decodeRecord(page.records[off..]);
        try kinds.append(test_alloc, rec.entry != null);
        off += rec.next_offset;
    }
    try std.testing.expectEqualSlices(bool, &.{ true, false, true }, kinds.items);
    try std.testing.expectEqual(slot.Position{ .epoch = 1, .seq = 4 }, page.next);
}

test "a compacted slot on a sync page advances the fold head, not the connection" {
    // Bug 2026-08-28-sweep3-backfill-compacted-chain-loop, client half.
    // `onSyncPage`
    // refused any slot-only record outright, so even a correctly served page
    // could not carry the gap across.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "solo");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "solo",
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }

    var capture = FrameCapture{};
    defer capture.deinit();
    try cn.conns.put(test_alloc, 9, .{ .conn = capture.conn() });

    const control_id = node.control.journal_id;
    const head = cn.headFor(control_id);

    // The next control slot, signed by this member (the only member, and
    // the fold's leader), with no entry: the `retain = none` shape.
    var sl = slot.Slot{
        .epoch = head.epoch,
        .seq = head.seq + 1,
        .slot_ts_ms = cn.nowMs(),
        .entry_hash = @as([32]u8, @splat(0xAB)),
        .prev_slot_hash = cn.headHashFor(control_id),
        .leader = node.member_id,
        .signature = undefined,
    };
    sl.signature = (try slot.sign(node.keypair, &sl)).toBytes();
    const record = try test_alloc.alloc(u8, segment.slotOnlyRecordSize());
    defer test_alloc.free(record);
    segment.encodeSlotOnlyRecord(&sl, record);

    cn.setSyncing(true);
    try cn.sync_cursors.put(test_alloc, control_id, sl.position());
    try cn.onSyncPage(9, .{
        .journal_id = control_id,
        .next = sl.position().next(),
        .records = record,
    });

    // The head moved over the gap and the connection survived, so the
    // backfill can go on; the bytes are in the store too, or a reopen would
    // refuse the record that chains to this slot.
    try std.testing.expect(!cn.conns.getPtr(9).?.closing);
    try std.testing.expectEqual(sl.position(), cn.headFor(control_id));
    try std.testing.expectEqual(sl.position(), cn.sync_cursors.get(control_id).?);

    var counted: usize = 0;
    try node.store.scanFrom(control_id, sl.position(), &counted, struct {
        fn cb(c: *usize, s: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
            _ = s;
            if (en == null) c.* += 1;
        }
    }.cb);
    try std.testing.expectEqual(@as(usize, 1), counted);
}

test "a replicated slot whose store write is refused stops the member" {
    // `onSlot`'s `else` branch swallowed every non-`BadPrevHash`,
    // non-`OutOfMemory` error from `applyReplicated`. That set includes the
    // store's own failures, and `Node.applyReplicated` folds *before* it
    // writes - so a refused write left the fold one record ahead of the
    // segment file and the member carried on serving from it.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "solo");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "solo",
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }

    var jit = node.control.journals.keyIterator();
    const data_id = (jit.next() orelse return error.NoDataJournal).*;
    {
        const en = try cn.signedEntry(.data, data_id, "one", 0);
        try cn.noteBuilt(data_id, en.author_seq);
        _ = try cn.slotAndBroadcast(&en, false);
    }
    const head = cn.headFor(data_id);

    // A well-formed slot whose record bytes carry three bytes too many. The
    // fold accepts the slot; `Store.appendRecord` refuses the length
    // mismatch with `error.BadRecord`.
    const en2 = try cn.signedEntry(.data, data_id, "two", 0);
    var sl2 = slot.Slot{
        .epoch = head.epoch,
        .seq = head.seq + 1,
        .slot_ts_ms = cn.nowMs(),
        .entry_hash = entry.entryHash(&en2),
        .prev_slot_hash = cn.headHashFor(data_id),
        .leader = node.member_id,
        .signature = undefined,
    };
    sl2.signature = (try slot.sign(node.keypair, &sl2)).toBytes();
    const size = segment.recordSize(&sl2, &en2);
    const raw = try test_alloc.alloc(u8, size + 3);
    defer test_alloc.free(raw);
    segment.encodeRecord(&sl2, &en2, raw[0..size]);
    @memset(raw[size..], 0);

    // The failure surfaces instead of being swallowed, and the member stops:
    // a fold ahead of its segment file can neither be served nor reopened.
    try std.testing.expectError(error.BadRecord, cn.onSlot(3, .{
        .reslotted = false,
        .record = raw,
        .sl = sl2,
        .en = en2,
    }));
    try std.testing.expect(cn.stopped.load(.acquire));

    // A plain chain refusal is still the fold's own decision and is still
    // ignored: the same entry replayed is a duplicate, not a store failure.
    cn.stopped.store(false, .release);
    const dup = try cn.signedEntry(.data, data_id, "one-again", 0);
    var dup_sl = sl2;
    dup_sl.leader = @as([16]u8, @splat(0)); // not the leader: `NotLeader`
    dup_sl.entry_hash = entry.entryHash(&dup);
    try cn.onSlot(3, .{ .reslotted = false, .record = &.{}, .sl = dup_sl, .en = dup });
    try std.testing.expect(!cn.stopped.load(.acquire));
}

test "a member's redial backoff resets when its connection comes back" {
    // `backoff_ms` only ever doubled. A member whose connection had dropped
    // a few times was pinned at `max_redial_backoff_ms` (8 s) for the life
    // of the process, and that ceiling is above the default
    // `cluster.suspect_after_ms` (5 s): every later blip, however brief,
    // expired the suspect timer before the redial was attempted, so the
    // member fell out of the election each time (bug
    // 2026-08-30-redial-backoff-never-resets).
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "solo");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "solo",
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }

    const peer_id = @as([16]u8, @splat(7));
    try cn.members.put(test_alloc, peer_id, .{
        .address = try test_alloc.dupe(u8, "peer"),
        .public_key = @as([32]u8, @splat(0)),
    });

    // Three failed dials widen the delay: 250 -> 500 -> 1000 -> 2000.
    cn.onDialFailed("peer");
    cn.onDialFailed("peer");
    cn.onDialFailed("peer");
    try std.testing.expectEqual(
        @as(u64, initial_redial_backoff_ms * 8),
        cn.members.get(peer_id).?.backoff_ms,
    );
    try std.testing.expect(cn.members.get(peer_id).?.dial_at_ms != 0);

    // The dial finally lands and the peer answers the hello.
    const Sink = struct {
        fn send(_: *anyopaque, _: std.Io, _: []const u8) net.transport.SendError!void {}
        fn recv(
            _: *anyopaque,
            _: std.Io,
            _: std.mem.Allocator,
        ) net.transport.RecvError![]u8 {
            return error.EndOfStream;
        }
        fn nop(_: *anyopaque, _: std.Io) void {}
    };
    var sink_ctx: u8 = 0;
    try cn.conns.put(test_alloc, 9, .{ .conn = .{
        .ctx = &sink_ctx,
        .recv_frame = Sink.recv,
        .send_frame = Sink.send,
        .shutdown_fn = Sink.nop,
        .close_fn = Sink.nop,
    } });
    try cn.onHelloAck(9, .{
        .admitted = true,
        .refusal = .none,
        .member_id = peer_id,
        .address = "peer",
        .genesis_hash = cn.node.group_hash,
        .epoch = 1,
        .leader = cn.node.member_id,
    });

    // The recovery delay has done its job: back to the floor, nothing
    // pending. Left at the ceiling, the next blip would suspect the member
    // before the redial (8000 > the 5000 ms default suspect timer).
    const after = cn.members.get(peer_id).?;
    try std.testing.expectEqual(@as(?u64, 9), after.conn_id);
    try std.testing.expectEqual(initial_redial_backoff_ms, after.backoff_ms);
    try std.testing.expectEqual(@as(u64, 0), after.dial_at_ms);
    try std.testing.expect(after.backoff_ms < 5000);
}

test "a suspected member's scheduled redial is not pushed out by the suspect branch" {
    // Bug 2026-08-30-lost-member-never-redialed: the suspect branch fired
    // every tick for a lost member (its `last_heard_ms` is frozen), and each
    // fire re-stamped `dial_at_ms = now + backoff` — shadowing the dial
    // branch below it, so a member partitioned longer than `suspect_after`
    // was never redialed and the cluster stayed split. The transition now
    // fires once and leaves a scheduled dial alone.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "solo");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "solo",
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }
    // Suspect after 1 ms without a heartbeat.
    try cn.node.control.settings.set(
        schema.keyIndex("cluster.suspect_after_ms").?,
        .{ .u64 = 1 },
    );

    const peer_id = @as([16]u8, @splat(7));
    try cn.members.put(test_alloc, peer_id, .{
        .address = try test_alloc.dupe(u8, "peer"),
        .public_key = @as([32]u8, @splat(0)),
    });
    const now = cn.elapsedMs();
    const ms = cn.members.getPtr(peer_id).?;
    ms.last_heard_ms = now -| 100; // stale: the suspect condition holds
    ms.dial_at_ms = now + 1000; // a redial scheduled 1 s out
    ms.state = .member;

    // First tick: the member->lost transition; second: the dial branch is
    // reachable again. The scheduled redial must survive both untouched —
    // before the fix the suspect branch re-stamped it to `now + backoff`
    // on every tick, so it never fired.
    try cn.onTick();
    try cn.onTick();
    try std.testing.expectEqual(
        now + 1000,
        cn.members.get(peer_id).?.dial_at_ms,
    );
    try std.testing.expectEqual(election.State.lost, cn.members.get(peer_id).?.state);
}

test "a chainless member drops a peer's merge_offer instead of aborting" {
    // `survivorVs` unwrapped `control.epoch.?`. `onDivergence` guards that
    // unwrap; `onMergeOffer` did not, and `frameAllowed` admits
    // `.merge_offer` from any connection whose hello completed. So one
    // 32-byte frame from any admitted peer aborted a member that had not
    // finished backfilling its first chain - the state every joiner is in
    // between admission and its first sync page (bug
    // 2026-08-30-chainless-merge-offer-panic).
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    // A joiner's directory: a member key and no chain at all. `journal.init`
    // is deliberately not called.
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        defer dd.close(oio);
        const kp = crypto.sign.Ed25519.KeyPair.generate(oio);
        try journal.writeMemberKey(test_alloc, oio, dd, kp);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();
    try std.testing.expectEqual(@as(?u64, null), node.epoch());

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "joiner");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "joiner",
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }
    try std.testing.expect(cn.node.control.epoch == null);

    const Sink = struct {
        fn send(_: *anyopaque, _: std.Io, _: []const u8) net.transport.SendError!void {}
        fn recv(
            _: *anyopaque,
            _: std.Io,
            _: std.mem.Allocator,
        ) net.transport.RecvError![]u8 {
            return error.EndOfStream;
        }
        fn nop(_: *anyopaque, _: std.Io) void {}
    };
    var sink_ctx: u8 = 0;
    try cn.conns.put(test_alloc, 9, .{ .conn = .{
        .ctx = &sink_ctx,
        .recv_frame = Sink.recv,
        .send_frame = Sink.send,
        .shutdown_fn = Sink.nop,
        .close_fn = Sink.nop,
    } });

    // The offer names a branch leader this member has never heard of, which
    // is all a chainless member can ever see.
    try cn.onMergeOffer(9, .{
        .branch_leader = @as([16]u8, @splat(9)),
        .branch_head = .{ .epoch = 2, .seq = 7 },
    });

    // Dropped, not acted on: no merge state, still no chain, loop alive.
    try std.testing.expect(cn.survivorVs(@as([16]u8, @splat(9))) == null);
    try std.testing.expect(cn.talk == null and cn.yielding == null);
    try std.testing.expect(cn.node.control.epoch == null);
    try std.testing.expect(cn.conns.getPtr(9).?.closing);
}

test "shutdown wakes every host thread parked on the loop" {
    // `localAppend` and `localReadRange` block on a semaphore with no
    // timeout. `deinit` freed `pending_locals` without posting anything and
    // dropped queued `.local_append`/`.local_read` events on its `else`
    // arm, so a host that appended on a follower with no reachable leader
    // and then shut down blocked for the life of the process - which is to
    // say the process could not exit (bug
    // 2026-08-30-shutdown-strands-local-completions).
    //
    // `permits` is read directly rather than waited on: a red run must fail
    // an assertion, not hang the suite.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "solo");
    defer dialer.deinit_fn(dialer.ctx);
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "solo",
    });

    // An append the loop accepted and parked: forwarded to a leader that
    // never answered.
    var parked = LocalCompletion{};
    try cn.pending_locals.put(
        test_alloc,
        .{
            .journal = node.control.journal_id,
            .id = .{ .author = node.member_id, .author_seq = 1 },
        },
        &parked,
    );

    // An append and a read the host posted that the loop never reached.
    var queued_append = LocalCompletion{};
    try std.testing.expect(cn.mailbox.post(oio, .{ .local_append = .{
        .journal = "main",
        .payload = "x",
        .ttl_ms = 0,
        .completion = &queued_append,
    } }));
    var queued_read = LocalReadCompletion{ .allocator = test_alloc };
    try std.testing.expect(cn.mailbox.post(oio, .{ .local_read = .{
        .journal_id = node.control.journal_id,
        .from = null,
        .to = null,
        .include_stale = false,
        .include_expired = false,
        .completion = &queued_read,
    } }));

    cn.deinit();

    // Every waiter got exactly one post, so every host thread wakes.
    try std.testing.expectEqual(@as(usize, 1), parked.sem.permits);
    try std.testing.expectEqualStrings(shutdown_refusal, parked.refusal);
    try std.testing.expectEqual(@as(usize, 1), queued_append.sem.permits);
    try std.testing.expectEqualStrings(shutdown_refusal, queued_append.refusal);
    try std.testing.expectEqual(@as(usize, 1), queued_read.sem.permits);
    try std.testing.expectEqual(@as(?anyerror, error.Canceled), queued_read.err);

    // A shutdown is not a refusal by the cluster: the entry may still be in
    // the durable queue, so the host is told the call was cancelled.
    deinitLocalRead(&queued_read, test_alloc);
}

test "(PRD 0003) a live leadership change hands the term over in one slot" {
    // PRD 0003 *Live reconfiguration*: with `reconfigurable = true` the
    // current leader appends the `settings` entry, "then appends an `epoch`
    // with `reason = mode_change` and the leader the new mode selects
    // (which may be itself). The handover is one slot wide: the old leader
    // stops slotting after the `epoch` entry and forwards to the new one."
    //
    // Nothing appended a `mode_change` epoch. The term changed hands only
    // when the newly-elected member's own next tick noticed and opened a
    // term with `reason = leader_lost` - a false statement about what
    // happened - and until that tick the old leader went on slotting under
    // the new mode.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "a");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "a",
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }
    try std.testing.expect(cn.isLeader());

    // A second member, admitted and live, so the new mode has someone else
    // to elect. The loop is not running: admission and liveness are set
    // here directly, which is what a completed handshake would have done.
    const b_kp = crypto.sign.Ed25519.KeyPair.generate(oio);
    const b_key = b_kp.public_key.toBytes();
    const b_id = chain.deriveMemberId(b_key);
    try cn.admitNewcomer(.{
        .member_id = b_id,
        .public_key = b_key,
        .genesis_hash = cn.node.group_hash,
        .address = "b",
    });
    try cn.members.put(test_alloc, b_id, .{
        .address = try test_alloc.dupe(u8, "b"),
        .public_key = b_key,
        .state = .member,
        .last_heard_ms = 1,
    });
    try std.testing.expect(cn.node.control.memberById(b_id) != null);

    const Sink = struct {
        fn send(_: *anyopaque, _: std.Io, _: []const u8) net.transport.SendError!void {}
        fn recv(
            _: *anyopaque,
            _: std.Io,
            _: std.mem.Allocator,
        ) net.transport.RecvError![]u8 {
            return error.EndOfStream;
        }
        fn nop(_: *anyopaque, _: std.Io) void {}
    };
    var sink_ctx: u8 = 0;
    try cn.conns.put(test_alloc, 9, .{ .conn = .{
        .ctx = &sink_ctx,
        .recv_frame = Sink.recv,
        .send_frame = Sink.send,
        .shutdown_fn = Sink.nop,
        .close_fn = Sink.nop,
    } });

    // The operator moves the cluster to `configured` with B as the only
    // authority - a mode under which this member is no longer the leader.
    const b_hex = try std.fmt.allocPrint(test_alloc, "{x}", .{b_id});
    defer test_alloc.free(b_hex);
    const mode_key = schema.keyIndex("leadership.mode").?;
    const auth_key = schema.keyIndex("leadership.authorities").?;
    const changes = [_]validate.Change{
        .{ .key = mode_key, .value = .{
            .enum_value = schema.enumValue(mode_key, "configured").?,
        } },
        .{ .key = auth_key, .value = .{ .string_list = &.{b_hex} } },
    };
    const encoded = try test_alloc.alloc(u8, settings_fold.changesLen(&changes));
    defer test_alloc.free(encoded);
    try settings_fold.encodeChanges(&changes, encoded);

    const epoch_before = cn.node.control.epoch.?.number;
    try cn.onSettings(9, .{ .journal = "__cluster__", .changes = encoded });

    // One epoch, named for what it is, naming the member the new mode
    // elects - and this member is no longer the leader, so it stops
    // slotting and forwards from here.
    const now = cn.node.control.epoch.?;
    try std.testing.expectEqual(epoch_before + 1, now.number);
    try std.testing.expectEqualSlices(u8, &b_id, &now.leader);
    try std.testing.expectEqualStrings("mode_change", now.reason);
    try std.testing.expect(!cn.isLeader());
}

test "(PRD 0003) a leadership change that elects the same member appends no epoch" {
    // The handover is only for a change of leader. A `leadership.*` change
    // that leaves this member elected must not churn the epoch, or every
    // authority-list edit would cost a term.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "a");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "a",
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }

    const b_kp = crypto.sign.Ed25519.KeyPair.generate(oio);
    const b_key = b_kp.public_key.toBytes();
    const b_id = chain.deriveMemberId(b_key);
    try cn.admitNewcomer(.{
        .member_id = b_id,
        .public_key = b_key,
        .genesis_hash = cn.node.group_hash,
        .address = "b",
    });
    try cn.members.put(test_alloc, b_id, .{
        .address = try test_alloc.dupe(u8, "b"),
        .public_key = b_key,
        .state = .member,
        .last_heard_ms = 1,
    });

    const Sink = struct {
        fn send(_: *anyopaque, _: std.Io, _: []const u8) net.transport.SendError!void {}
        fn recv(
            _: *anyopaque,
            _: std.Io,
            _: std.mem.Allocator,
        ) net.transport.RecvError![]u8 {
            return error.EndOfStream;
        }
        fn nop(_: *anyopaque, _: std.Io) void {}
    };
    var sink_ctx: u8 = 0;
    try cn.conns.put(test_alloc, 9, .{ .conn = .{
        .ctx = &sink_ctx,
        .recv_frame = Sink.recv,
        .send_frame = Sink.send,
        .shutdown_fn = Sink.nop,
        .close_fn = Sink.nop,
    } });

    // `configured` naming *this* member: the mode changes, the leader does
    // not.
    const a_hex = try std.fmt.allocPrint(test_alloc, "{x}", .{cn.node.member_id});
    defer test_alloc.free(a_hex);
    const mode_key = schema.keyIndex("leadership.mode").?;
    const auth_key = schema.keyIndex("leadership.authorities").?;
    const changes = [_]validate.Change{
        .{ .key = mode_key, .value = .{
            .enum_value = schema.enumValue(mode_key, "configured").?,
        } },
        .{ .key = auth_key, .value = .{ .string_list = &.{a_hex} } },
    };
    const encoded = try test_alloc.alloc(u8, settings_fold.changesLen(&changes));
    defer test_alloc.free(encoded);
    try settings_fold.encodeChanges(&changes, encoded);

    const epoch_before = cn.node.control.epoch.?.number;
    try cn.onSettings(9, .{ .journal = "__cluster__", .changes = encoded });
    try std.testing.expectEqual(epoch_before, cn.node.control.epoch.?.number);
    try std.testing.expect(cn.isLeader());

    // And a change that touches no `leadership.*` key never looks at the
    // election at all.
    const journals_key = schema.keyIndex("cluster.max_journals").?;
    const other = [_]validate.Change{.{ .key = journals_key, .value = .{ .u32 = 7 } }};
    const other_encoded = try test_alloc.alloc(u8, settings_fold.changesLen(&other));
    defer test_alloc.free(other_encoded);
    try settings_fold.encodeChanges(&other, other_encoded);
    try cn.onSettings(9, .{ .journal = "__cluster__", .changes = other_encoded });
    try std.testing.expectEqual(epoch_before, cn.node.control.epoch.?.number);
    try std.testing.expect(cn.isLeader());
}

test "an allocation failure while judging an epoch is not a partition" {
    // `epochAccepted` folded `viewsFor`'s `OutOfMemory` into `false`, and
    // both callers read `false` as "my liveness view elects someone else",
    // which they answer with `onDivergence` — the path `becomeLoser`
    // truncates a committed suffix from. A transient allocation failure
    // must not fabricate a branch, so the error propagates instead.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "solo");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "solo",
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }

    // A *live* epoch — one past the fold's current number, so neither early
    // return answers it — claiming this member, which is what a one-member
    // view elects.
    const next_number = cn.node.control.epoch.?.number + 1;
    var payload: [epoch.epoch_payload_len]u8 = undefined;
    epoch.encodeEpochPayload(.{
        .number = next_number,
        .reason = .leader_lost,
        .leader = cn.node.member_id,
    }, &payload);
    const en = try cn.signedEntry(.epoch, cn.node.control.journal_id, &payload, 0);
    const sl = slot.Slot{
        .epoch = next_number,
        .seq = 1,
        .slot_ts_ms = 0,
        .entry_hash = entry.entryHash(&en),
        .prev_slot_hash = cn.node.control.head_slot_hash,
        .leader = cn.node.member_id,
        .signature = undefined,
    };

    // With memory the epoch is judged, and judged accepted.
    try std.testing.expect(try cn.epochAccepted(&en, &sl));

    // Without memory the verdict is unavailable — which is not "rejected".
    const saved = cn.allocator;
    cn.allocator = std.testing.failing_allocator;
    defer cn.allocator = saved;
    try std.testing.expectError(error.OutOfMemory, cn.epochAccepted(&en, &sl));
}

test "a re-slotted journal-scoped entry replays from the store it was written to" {
    // `doMergeData` re-slots the losing branch's data records into the
    // survivor's chain and folds them with `reslotted = true`, under which
    // journal-scoped `settings`/`checkpoint`/`stale` are no-ops (OQ 33) —
    // their author is the *losing* branch's leader, which the live rule
    // refuses. `applyReplicated` then writes them to the store like any
    // other record.
    //
    // Nothing marks them on disk. Every path that replays a record from a
    // store folds it with `reslotted = false`: `Node.foldJournal` on open
    // and refold, and `onSyncPage` on backfill. So the record the survivor
    // just accepted is refused the moment it is read back — the survivor
    // cannot reopen its own directory, and no peer can backfill the journal.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "solo");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "solo",
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }

    // A second member, admitted by this one, so its signature verifies.
    const other = std.crypto.sign.Ed25519.KeyPair.generate(oio);
    const other_id = chain.deriveMemberId(other.public_key.toBytes());
    {
        const info = membership.JoinPayload{
            .member_id = other_id,
            .public_key = other.public_key.toBytes(),
            .address = "other",
        };
        const payload = try test_alloc.alloc(u8, membership.joinPayloadLen(info));
        defer test_alloc.free(payload);
        membership.encodeJoinPayload(info, payload);
        try node.appendControl(.join, payload, &node.control);
    }

    const main_id = node.journalIdByName("main").?;
    const fold = &node.journals.get(main_id).?.fold;

    // One ordinary entry, so the checkpoint below has a position to name.
    _ = try node.append(main_id, "one", 0);

    // The shape a merge re-slot has: the entry is the *other* member's, the
    // slot is signed by this member, the current leader.
    var payload: [16]u8 = undefined;
    chain.encodeCheckpointPayload(.{ .expire_through = fold.head.? }, &payload);
    var ck = entry.Entry{
        .kind = .checkpoint,
        .journal = main_id,
        .author = other_id,
        .author_seq = 1,
        .author_ts_ms = cn.nowMs(),
        .ttl_ms = 0,
        .payload_hash = entry.payloadHash(&payload),
        .payload_len = payload.len,
        .payload_omitted = false,
        .signature = undefined,
        .payload = &payload,
    };
    ck.signature = (try entry.sign(other, &ck)).toBytes();
    const sl = try node.slotFor(fold, &ck);

    // The survivor's own step: accepted as a re-slot, and written to disk.
    try node.applyReplicated(main_id, &sl, &ck, true, null);
    try std.testing.expectEqual(sl.position(), node.head(main_id).?);

    // Reading the very same record back must reach the very same fold.
    try node.refold();
    try std.testing.expectEqual(sl.position(), node.head(main_id).?);
}

test "one un-slotable queued entry refuses that entry, not the whole node" {
    // Bug 2026-08-28-sweep3-slotqueued-refusal-fatal: `slotQueuedEntries`
    // wrapped `slotAndBroadcast` in a bare `try`, so a refusal on one
    // queued entry propagated out of the queue scan to `onTick` and into
    // `fatal()` - a single un-slotable entry stopped the whole loop.
    // `reforwardQueue`'s equivalent branch acks the waiters and continues;
    // the two queue-drain paths have to agree.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "solo");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "solo",
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }
    // The founder is the epoch-1 leader straight out of genesis, so the
    // leader-side sweep is the one under test.
    try std.testing.expect(cn.isLeader());

    const main_id = node.journalIdByName("main").?;
    // One slotted entry so the good queued entry below gets author_seq 2 and
    // cannot share an id with the bad one (whose unknown journal has no
    // fold to raise the floor from).
    _ = try node.append(main_id, "seed", 0);

    // A queued entry naming a journal this member does not have: the slot
    // step refuses it with `UnknownJournal` every time it is swept.
    const unknown_jid = @as([16]u8, @splat(0xAB));
    const bad = try cn.signedEntry(.data, unknown_jid, "bad", 0);
    try cn.node.queue.append(&bad);
    var bad_waiter = LocalCompletion{};
    try cn.pending_locals.put(test_alloc, bad.scopedId(), &bad_waiter);

    // A slotable entry queued behind it, so the sweep has to continue
    // rather than merely swallow the refusal.
    const good = try cn.signedEntry(.data, main_id, "good", 0);
    try cn.noteBuilt(main_id, good.author_seq);
    try cn.node.queue.append(&good);
    try std.testing.expect(bad.author_seq != good.author_seq);

    // On the parent this returns `error.UnknownJournal`, which is exactly
    // what `onTick` hands to `fatal()`.
    try cn.slotQueuedEntries();

    // The refused entry's waiter was answered, not stranded ...
    try std.testing.expectEqual(@as(usize, 1), bad_waiter.sem.permits);
    try std.testing.expectEqualStrings("unknown_journal", bad_waiter.refusal);
    // ... and the entry behind it still reached its slot.
    try std.testing.expect(
        cn.node.journals.get(main_id).?.fold.entries.contains(good.id()),
    );
}

test "a cancelled localReadRange frees the records the loop already copied" {
    // Bug 2026-08-31-local-read-cancel-leak: the
    // `defer deinitLocalRead(&completion, ...)` sat *after*
    // `completion.sem.wait(io) catch return error.Canceled`, so the one exit
    // that does not run it is the one where the loop may already have filled
    // the completion. `records` (and every entry payload in it) is the
    // waiter's to free - nobody else has the pointer once the host returns.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "solo");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "solo",
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }
    const main_id = node.journalIdByName("main").?;

    // The host's read runs on its own task so it can be cancelled while it
    // is parked on the completion, which is the only way out of that wait.
    const Host = struct {
        err: ?anyerror = null,
        fn run(h: *@This(), c: *ClusterNode, io: std.Io, jid: [16]u8) void {
            c.localReadRange(io, jid, null, null, false, false, {}, onEntry) catch |e| {
                h.err = e;
            };
        }
        fn onEntry(_: void, _: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {}
    };
    var host = Host{};
    var group: std.Io.Group = .init;
    try group.concurrent(oio, Host.run, .{ &host, cn, oio, main_id });

    // Take the event off the mailbox the way the loop does, so nothing
    // reaches the host's frame after it has returned.
    var event: ?LocalRead = null;
    {
        const deadline = wallMs(oio) + 10_000;
        while (wallMs(oio) < deadline) {
            cn.mailbox.mutex.lockUncancelable(oio);
            if (cn.mailbox.events.items.len > 0) {
                event = cn.mailbox.events.orderedRemove(0).local_read;
                cn.mailbox.mutex.unlock(oio);
                break;
            }
            cn.mailbox.mutex.unlock(oio);
            std.Io.sleep(oio, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
        }
    }
    const read = event orelse {
        group.cancel(oio);
        group.await(oio) catch {};
        return error.ReadNeverPosted;
    };

    // `onLocalRead`'s copy step, without its post: one record with a payload
    // the completion owns. This is the state the loop leaves behind when the
    // host's wait loses the race to a cancellation.
    {
        const rec = try read.completion.records.addOne(read.completion.allocator);
        rec.slot = std.mem.zeroes(slot.Slot);
        rec.entry = .{
            .kind = .data,
            .journal = main_id,
            .author = node.member_id,
            .author_seq = 1,
            .author_ts_ms = 0,
            .ttl_ms = 0,
            .payload_hash = @as([32]u8, @splat(0)),
            .signature = @as([64]u8, @splat(0)),
            .payload_len = 1,
            .payload_omitted = false,
            .payload = try read.completion.allocator.dupe(u8, "x"),
        };
    }

    group.cancel(oio);
    group.await(oio) catch {};

    // The host reports the cancellation, and the testing allocator's leak
    // check is the assertion that it freed on the way out: on the parent the
    // record list and its payload are both still allocated here.
    try std.testing.expectEqual(@as(?anyerror, error.Canceled), host.err);
}

test "two journals' appends by one author do not share a pending-completion key" {
    // Bug 2026-08-31-entry-id-not-journal-scoped: `author_seq` is a
    // per-(author, journal) counter (PRD 0001, glossary), so an entry id
    // `(author, author_seq)` repeats across journals. `pending_locals` and
    // `pending_clients` were keyed on it alone, so a member's first append to
    // a second journal overwrote the first journal's waiter: one host thread
    // parked forever and the other woke with the wrong entry's id.
    var owned = std.Io.Threaded.init(test_alloc, .{ .async_limit = .limited(16) });
    defer owned.deinit();
    const oio = owned.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.createDir(oio, "data", .default_dir) catch {};
    {
        const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
        try journal.init(test_alloc, oio, dd, &.{}, "main", &journal.wallClock);
    }
    const dd = try tmp.dir.openDir(oio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, oio, dd, .{ .fsync = .never });
    defer node.deinit();

    var hub = net.transport.Hub.init(test_alloc);
    defer hub.deinit(oio);
    const dialer = try hub.dialer(test_alloc, "solo");
    var cn = try ClusterNode.init(test_alloc, oio, node, .{
        .transport = dialer,
        .address = "solo",
    });
    defer {
        dialer.deinit_fn(dialer.ctx);
        cn.deinit();
    }

    const main_id = node.journalIdByName("main").?;
    _ = try node.createJournal("other", &.{});

    // A follower with a leader it cannot reach: both appends are queued
    // durably and parked, which is the state that holds two waiters at once.
    cn.node.control.epoch.?.leader = @as([16]u8, @splat(0x5A));
    try std.testing.expect(!cn.isLeader());
    try std.testing.expect(!try cn.electsNobody());

    var main_waiter = LocalCompletion{};
    cn.onLocalAppend(.{
        .journal = "main",
        .payload = "m",
        .ttl_ms = 0,
        .completion = &main_waiter,
    });
    var other_waiter = LocalCompletion{};
    cn.onLocalAppend(.{
        .journal = "other",
        .payload = "o",
        .ttl_ms = 0,
        .completion = &other_waiter,
    });

    // Both are the author's author_seq 1 - in different journals - so on the
    // parent the second `put` replaced the first and the count is 1.
    try std.testing.expectEqual(@as(usize, 2), cn.pending_locals.count());
    try std.testing.expectEqual(@as(usize, 0), main_waiter.sem.permits);
    try std.testing.expectEqual(@as(usize, 0), other_waiter.sem.permits);

    // And the slot that folds back resolves its own journal's waiter only.
    const folded = entry.Entry{
        .kind = .data,
        .journal = main_id,
        .author = node.member_id,
        .author_seq = 1,
        .author_ts_ms = 0,
        .ttl_ms = 0,
        .payload_hash = @as([32]u8, @splat(0)),
        .signature = @as([64]u8, @splat(0)),
        .payload_len = 0,
        .payload_omitted = false,
        .payload = "",
    };
    cn.completePendingFor(&folded);
    try std.testing.expectEqual(@as(usize, 1), main_waiter.sem.permits);
    try std.testing.expectEqual(@as(usize, 0), other_waiter.sem.permits);
    try std.testing.expectEqual(@as(usize, 1), cn.pending_locals.count());

    // The same scoping in the ack's position lookup: nothing is slotted in
    // "main" yet, so the answer is "nowhere". The bare-id walk this replaced
    // checked the control fold first and would have answered with the
    // position of `genesis`, which is the founder's own author_seq 1.
    try std.testing.expectEqual(
        slot.Position{ .epoch = 0, .seq = 0 },
        cn.positionOf(.{
            .journal = main_id,
            .id = .{ .author = node.member_id, .author_seq = 1 },
        }),
    );
    try std.testing.expect(cn.node.control.entries.contains(
        .{ .author = node.member_id, .author_seq = 1 },
    ));
}

// -- group commit, pages and ticks ------------------------------------------

/// `tio`, watching what the segment and queue files hold that is not synced.
const SyncIo = struct {
    var vtable: std.Io.VTable = undefined;
    /// The bytes of each file written since its last sync.
    var unsynced: std.AutoArrayHashMapUnmanaged(std.Io.File.Handle, [2]u64) = .empty;
    var syncs: usize = 0;
    /// Called before each sync of a file that has unsynced bytes.
    var before_sync: ?*const fn (std.Io.File, [2]u64) anyerror!void = null;
    /// How many more syncs succeed, and how many fail after them.
    var passing: usize = std.math.maxInt(usize);
    var failing: usize = std.math.maxInt(usize);
    /// Something was written behind bytes that no sync covers yet. A power
    /// loss could then keep the later one and lose the earlier.
    var stacked = false;
    /// A frame left while something it may speak of was not synced.
    var early = false;

    fn init() std.Io {
        vtable = tio.vtable.*;
        vtable.fileWritePositional = write;
        vtable.fileSync = sync;
        vtable.fileSetLength = setLength;
        unsynced = .empty;
        syncs = 0;
        passing = std.math.maxInt(usize);
        failing = std.math.maxInt(usize);
        early = false;
        stacked = false;
        return .{ .userdata = tio.userdata, .vtable = &vtable };
    }

    fn deinit() void {
        unsynced.deinit(test_alloc);
        unsynced = .empty;
        before_sync = null;
    }

    fn send(ctx: *anyopaque, io: std.Io, body: []const u8) net.transport.SendError!void {
        if (unsynced.count() != 0) early = true;
        return FrameCapture.send(ctx, io, body);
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
        const at = unsynced.getOrPut(test_alloc, file.handle) catch @panic("OOM");
        if (at.found_existing) stacked = true else at.value_ptr.* = .{ offset, offset };
        at.value_ptr.*[0] = @min(at.value_ptr.*[0], offset);
        at.value_ptr.*[1] = @max(at.value_ptr.*[1], offset + n);
        return n;
    }

    fn sync(_: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
        if (passing == 0 and failing != 0) {
            failing -= 1;
            return error.InputOutput;
        }
        passing -|= 1;
        if (before_sync) |f| if (unsynced.get(file.handle)) |range|
            f(file, range) catch @panic("cannot take the state before a sync");
        syncs += 1;
        // Not passed on: no test here takes the power away for real.
        _ = unsynced.swapRemove(file.handle);
    }

    fn setLength(
        ctx: ?*anyopaque,
        file: std.Io.File,
        len: u64,
    ) std.Io.File.SetLengthError!void {
        return tio.vtable.fileSetLength(ctx, file, len);
    }
};

/// One member that leads itself, on a copy of a given data directory, with
/// two clients and a member connected.
const Leader = struct {
    tmp: std.testing.TmpDir,
    node: *journal.Node,
    cn: *ClusterNode,
    jid: [16]u8,
    wires: [3]FrameCapture = @splat(.{}),

    const member = 0;

    fn init(self: *Leader, from: std.Io.Dir, io: std.Io) !void {
        self.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .node = undefined,
            .cn = undefined,
            .jid = undefined,
        };
        try self.tmp.dir.createDir(tio, "data", .default_dir);
        var walk = try from.walk(test_alloc);
        defer walk.deinit();
        const data = try self.tmp.dir.openDir(tio, "data", .{ .iterate = true });
        while (try walk.next(tio)) |item| switch (item.kind) {
            .directory => try data.createDir(tio, item.path, .default_dir),
            .file => {
                const bytes = try from.readFileAlloc(tio, item.path, test_alloc, .unlimited);
                defer test_alloc.free(bytes);
                try data.writeFile(tio, .{ .sub_path = item.path, .data = bytes });
            },
            else => {},
        };
        self.node = try journal.Node.open(test_alloc, io, data, .{ .now = &ckptFakeClock });
        self.jid = self.node.journalIdByName("main").?;
        self.cn = try ClusterNode.init(test_alloc, io, self.node, .{
            .transport = undefined,
            .address = "leader",
        });
        for (&self.wires, 0..) |*wire, i| {
            var conn = wire.conn();
            conn.send_frame = SyncIo.send;
            try self.cn.conns.put(test_alloc, i, .{
                .conn = conn,
                .role = if (i == member) .member else .operator,
                .member_id = if (i == member) @as([16]u8, @splat(7)) else null,
            });
        }
        // Opening leaves a fresh queue's header to the next sync.
        SyncIo.unsynced.clearRetainingCapacity();
    }

    fn deinit(self: *Leader) void {
        self.cn.deinit();
        self.node.deinit();
        for (&self.wires) |*wire| wire.deinit();
        self.tmp.cleanup();
    }

    fn template() !std.testing.TmpDir {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        test_ckpt_now = 1_700_000_000_000;
        const data = try tmp.dir.openDir(tio, ".", .{ .iterate = true });
        try journal.init(test_alloc, tio, data, &.{}, "main", &ckptFakeClock);
        return tmp;
    }

    fn append(self: *Leader, payload: []const u8) !void {
        try self.cn.onAppend(1, .{ .journal = "main", .payload = payload, .ttl_ms = 0 });
    }

    /// That another open of the files as they are finds these in the journal.
    fn expectReopened(self: *Leader, payloads: []const []const u8) !void {
        const lock = self.node.store.lock_file;
        lock.unlock(tio);
        defer _ = lock.tryLock(tio, .exclusive) catch {};
        const data = try self.tmp.dir.openDir(tio, "data", .{ .iterate = true });
        const node = try journal.Node.open(test_alloc, tio, data, .{ .now = &ckptFakeClock });
        defer node.deinit();
        const Ctx = struct { want: []const []const u8, at: usize = 0 };
        var ctx = Ctx{ .want = payloads };
        const first = slot.Position{ .epoch = 1, .seq = 1 };
        try node.store.streamFrom(self.jid, first, &ctx, struct {
            fn cb(c: *Ctx, _: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
                try std.testing.expect(c.at < c.want.len);
                try std.testing.expectEqualStrings(c.want[c.at], en.?.payload);
                c.at += 1;
            }
        }.cb);
        try std.testing.expectEqual(payloads.len, ctx.at);
    }

    fn segment1(self: *Leader) ![]u8 {
        var buf: [80]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "data/{x}/seg-00000001", .{self.jid});
        return self.tmp.dir.readFileAlloc(tio, path, test_alloc, .unlimited);
    }
};

test "a group of writes leaves what the same writes leave one at a time" {
    // The same writes, through a node that groups and one that does not: the
    // segment and every connection must get the same bytes in the same order,
    // and nothing may leave while a write it could speak of is not synced.
    var template = try Leader.template();
    defer template.cleanup();
    const io = SyncIo.init();
    defer SyncIo.deinit();

    var nodes: [2]Leader = undefined;
    var live: usize = 0;
    defer for (nodes[0..live]) |*n| n.deinit();
    var syncs: [2]usize = undefined;
    for (&nodes, &syncs, 0..) |*n, *count, grouped| {
        try n.init(template.dir, io);
        live += 1;
        n.cn.grouping = grouped == 1;
        SyncIo.syncs = 0;
        var prng = std.Random.DefaultPrng.init(42);
        const random = prng.random();
        var payload: [9000]u8 = undefined;
        for (0..200) |i| {
            const client = 1 + i % 2;
            const len = if (i % 17 == 0) random.uintLessThan(usize, 9000) else i % 90;
            random.bytes(payload[0..len]);
            var sent: usize = 0;
            for (&n.wires) |*wire| sent += wire.frames.items.len;
            // A refusal in between must not overtake the acks before it.
            const name = if (i % 23 == 5) "nowhere" else "main";
            try n.cn.onAppend(client, .{
                .journal = name,
                .payload = payload[0..len],
                .ttl_ms = 0,
            });
            for (&n.wires) |*wire| sent -%= wire.frames.items.len;
            // Whatever left just now left after a sync of what came before.
            if (sent != 0) try std.testing.expect(n.cn.writes.items.len <= 1);
            if (n.cn.writes.items.len == 0) try std.testing.expectEqual(0, SyncIo.unsynced.count());
            // The loop ends a group whenever nobody else is waiting.
            if (random.uintLessThan(u8, 12) == 0) {
                n.cn.commit();
                n.cn.trim();
            }
        }
        n.cn.commit();
        n.cn.trim();
        try std.testing.expect(!SyncIo.early and !SyncIo.stacked);
        try std.testing.expectEqual(0, SyncIo.unsynced.count());
        try std.testing.expectEqual(0, n.node.queue.queued_bytes);
        count.* = SyncIo.syncs;
    }

    const alone = try nodes[0].segment1();
    defer test_alloc.free(alone);
    const grouped = try nodes[1].segment1();
    defer test_alloc.free(grouped);
    try std.testing.expectEqualSlices(u8, alone, grouped);
    for (&nodes[0].wires, &nodes[1].wires) |*a, *b| {
        try std.testing.expectEqual(a.frames.items.len, b.frames.items.len);
        for (a.frames.items, b.frames.items) |x, y| try std.testing.expectEqualSlices(u8, x, y);
    }
    try std.testing.expect(syncs[1] < syncs[0]);
}

test "a group whose sync fails acks nothing and broadcasts nothing" {
    var template = try Leader.template();
    defer template.cleanup();
    const io = SyncIo.init();
    defer SyncIo.deinit();
    var n: Leader = undefined;
    try n.init(template.dir, io);
    defer n.deinit();
    n.cn.grouping = true;
    // The queue's sync, then with that one passing the segment's.
    for ([_]usize{ 0, 1 }) |passing| {
        for (0..3) |_| {
            try n.cn.onAppend(1, .{ .journal = "main", .payload = "x", .ttl_ms = 0 });
        }
        try std.testing.expectEqual(3, n.cn.writes.items.len);
        SyncIo.passing = passing;
        n.cn.commit();
        SyncIo.passing = std.math.maxInt(usize);
        // Refused is refused: none of them comes back later.
        try std.testing.expectEqual(0, n.node.queue.queued_bytes);
    }
    try std.testing.expectEqual(0, n.wires[Leader.member].frames.items.len);
    try std.testing.expectEqual(6, n.wires[1].frames.items.len);
    for (n.wires[1].frames.items) |frame| {
        var msg = try message.decode(test_alloc, frame);
        defer msg.deinit(test_alloc);
        try std.testing.expectEqualStrings("failed", msg.ack.refusal);
    }
}

/// Flips a bit of the slot's or the entry's signature in an encoded record,
/// under a CRC that is right again. The entry's is part of the hash that the
/// slot holds; for the slot's, only its check stands between it and the fold.
fn forgeRecord(record: []u8, in_slot: bool) void {
    const rec = segment.decodeRecord(record) catch unreachable;
    const signature = if (in_slot) &rec.slot.signature else &rec.entry.?.signature;
    record[std.mem.find(u8, record, signature).? + 40] ^= 1;
    const crc = std.hash.Crc32.hash(record[segment.record_prefix_len..]);
    std.mem.writeInt(u32, record[4..8], crc, .little);
}

/// Puts the entry of `other` under the slot of `record`: both signatures hold,
/// and only the hash in the slot says that the two do not belong together.
fn swapEntry(record: []const u8, other: []const u8) ![]u8 {
    const sl = (try segment.decodeRecord(record)).slot;
    const en = (try segment.decodeRecord(other)).entry.?;
    const body = try test_alloc.alloc(u8, segment.recordSize(&sl, &en));
    segment.encodeRecord(&sl, &en, body);
    return body;
}

test "an entry under another one's slot is refused though both signatures hold" {
    var template = try Leader.template();
    defer template.cleanup();
    var a: Leader = undefined;
    try a.init(template.dir, tio);
    defer a.deinit();
    for (0..6) |i| {
        const payload: [40]u8 = @splat(@intCast(i));
        try a.cn.onAppend(1, .{ .journal = "main", .payload = &payload, .ttl_ms = 0 });
    }
    const broadcasts = a.wires[Leader.member].frames.items;
    const at = ClusterNode.slot_record_at;
    for ([_]bool{ true, false }) |live| {
        var b: Leader = undefined;
        try b.init(template.dir, tio);
        defer b.deinit();
        var page = std.ArrayListUnmanaged(u8).empty;
        defer page.deinit(test_alloc);
        for (broadcasts, 0..) |frame, i| {
            const record = if (i == 3)
                try swapEntry(frame[at..], broadcasts[4][at..])
            else
                try test_alloc.dupe(u8, frame[at..]);
            defer test_alloc.free(record);
            try page.appendSlice(test_alloc, record);
            const body = try test_alloc.alloc(u8, at + record.len);
            @memcpy(body[0..at], frame[0..at]);
            std.mem.writeInt(u32, body[at - 4 ..][0..4], @intCast(record.len), .little);
            @memcpy(body[at..], record);
            if (!live) test_alloc.free(body) else try std.testing.expect(
                b.cn.mailbox.post(tio, .{ .frame = .{
                    .conn_id = Leader.member,
                    .body = body,
                } }),
            );
        }
        if (live) {
            try std.testing.expect(b.cn.mailbox.post(tio, .stop));
            try b.cn.loopMain();
        } else try b.cn.onSyncPage(Leader.member, .{
            .journal_id = a.jid,
            .next = .{ .epoch = 1, .seq = 7 },
            .records = page.items,
        });
        try std.testing.expectEqual(3, b.node.head(b.jid).?.seq);
    }
}

test "records checked in a batch fold like records checked alone, and a forged one does not" {
    var template = try Leader.template();
    defer template.cleanup();
    const io = SyncIo.init();
    defer SyncIo.deinit();
    var a: Leader = undefined;
    try a.init(template.dir, io);
    defer a.deinit();
    const count = 150;
    for (0..count) |i| {
        const payload: [300]u8 = @splat(@truncate(i));
        try a.cn.onAppend(1, .{ .journal = "main", .payload = payload[i..], .ttl_ms = 0 });
    }
    const broadcasts = a.wires[Leader.member].frames.items;
    try std.testing.expectEqual(count, broadcasts.len);
    try a.cn.onSyncReq(1, .{
        .journal_id = a.jid,
        .from = .{ .epoch = 1, .seq = 1 },
        .max_bytes = 1 << 20,
    });
    const frames = a.wires[1].frames.items;
    var sync = try message.decode(test_alloc, frames[frames.len - 1]);
    defer sync.deinit(test_alloc);

    // As a burst of broadcasts through the loop, and as a backfill page;
    // whole, and with one forged record at each kind of place in a batch.
    for ([_]bool{ true, false }) |live| {
        for ([_]?usize{ null, 0, 1, 63, 64, 100, count - 1 }) |forged| {
            var b: Leader = undefined;
            try b.init(template.dir, io);
            defer b.deinit();
            SyncIo.syncs = 0;
            if (live) {
                for (broadcasts, 0..) |frame, i| {
                    const body = try test_alloc.dupe(u8, frame);
                    if (i == forged) forgeRecord(body[ClusterNode.slot_record_at..], i % 2 == 0);
                    const f = Frame{ .conn_id = Leader.member, .body = body };
                    try std.testing.expect(b.cn.mailbox.post(io, .{ .frame = f }));
                }
                try std.testing.expect(b.cn.mailbox.post(io, .stop));
                try b.cn.loopMain();
            } else {
                b.cn.grouping = true;
                const records = try test_alloc.dupe(u8, sync.sync_page.records);
                defer test_alloc.free(records);
                var off: usize = 0;
                for (0..count) |i| {
                    const len = (try segment.decodeRecord(records[off..])).next_offset;
                    if (i == forged) forgeRecord(records[off..][0..len], i % 2 == 0);
                    off += len;
                }
                try b.cn.onSyncPage(Leader.member, .{
                    .journal_id = a.jid,
                    .next = sync.sync_page.next,
                    .records = records,
                });
                try std.testing.expectEqual(forged != null, b.cn.simConnClosing(Leader.member));
            }
            const kept = forged orelse count;
            const head: slot.Position = .{ .epoch = 1, .seq = kept };
            try std.testing.expectEqual(if (kept == 0) null else head, b.node.head(b.jid));
            const want = try a.segment1();
            defer test_alloc.free(want);
            const got = try b.segment1();
            defer test_alloc.free(got);
            try std.testing.expect(std.mem.startsWith(u8, want, got));
            if (forged == null) try std.testing.expectEqual(want.len, got.len);
            // Nothing but this member's own queue could fill a hole. The loop
            // starts with a sync of each journal.
            try std.testing.expectEqual(kept + if (live) @as(usize, 2) else 0, SyncIo.syncs);
            try std.testing.expect(!SyncIo.early and !SyncIo.stacked);
        }
    }
}

test "a leader's burst through the loop leaves what its events leave one at a time" {
    var template = try Leader.template();
    defer template.cleanup();
    const io = SyncIo.init();
    defer SyncIo.deinit();

    var nodes: [2]Leader = undefined;
    var live: usize = 0;
    defer for (nodes[0..live]) |*n| n.deinit();
    var syncs: [2]usize = undefined;
    var completions: [2][20]LocalCompletion = @splat(@splat(.{}));
    for (&nodes, &completions, &syncs, 0..) |*n, *locals, *count, burst| {
        try n.init(template.dir, io);
        live += 1;
        SyncIo.syncs = 0;
        var frames = std.ArrayListUnmanaged(Event).empty;
        defer frames.deinit(test_alloc);
        var prng = std.Random.DefaultPrng.init(11);
        const random = prng.random();
        const bytes: [5000]u8 = @splat(0x33);
        for (0..200) |i| {
            const len = if (i % 19 == 0) random.uintLessThan(usize, 5000) else i % 70;
            if (i % 10 == 7) {
                try frames.append(test_alloc, .{ .local_append = .{
                    .journal = "main",
                    .payload = bytes[0..len],
                    .ttl_ms = 0,
                    .completion = &locals[i / 10],
                } });
                continue;
            }
            // Now and then a forward: a good one that uses up numbers this
            // member was about to give its own entries, the same one again, or
            // one whose signature is wrong.
            const forward = i % 13 == 4;
            var en = try n.cn.signedEntry(.data, n.jid, bytes[0..len], 0);
            en.author_seq = i * 3;
            en.signature = (try entry.sign(n.node.keypair, &en)).toBytes();
            if (i % 5 == 3) en.signature[3] ^= 4;
            const body = if (forward) try ClusterNode.forwardFrame(test_alloc, &en) else body: {
                const m = message.Message{ .append = .{
                    .journal = if (i % 23 == 5) "nowhere" else "main",
                    .payload = bytes[0..len],
                    .ttl_ms = i % 3,
                } };
                const body = try test_alloc.alloc(u8, message.encodedLen(m));
                message.encode(m, body);
                break :body body;
            };
            const conn_id = if (forward) Leader.member else 1 + i % 2;
            for (0..if (i % 26 == 4) 2 else 1) |k| try frames.append(test_alloc, .{ .frame = .{
                .conn_id = conn_id,
                .body = if (k == 0) body else try test_alloc.dupe(u8, body),
            } });
        }
        if (burst == 1) {
            for (frames.items) |ev| try std.testing.expect(n.cn.mailbox.post(io, ev));
            try std.testing.expect(n.cn.mailbox.post(io, .stop));
            try n.cn.loopMain();
        } else for (frames.items) |ev| switch (ev) {
            .local_append => |a| n.cn.onLocalAppend(a),
            .frame => |f| {
                defer test_alloc.free(f.body);
                n.cn.onFrame(f.conn_id, f.body) catch n.cn.closeConn(f.conn_id);
            },
            else => unreachable,
        };
        count.* = SyncIo.syncs;
    }
    try std.testing.expect(syncs[1] < syncs[0]);
    try std.testing.expect(!SyncIo.early and !SyncIo.stacked);
    const alone = try nodes[0].segment1();
    defer test_alloc.free(alone);
    const together = try nodes[1].segment1();
    defer test_alloc.free(together);
    try std.testing.expectEqualSlices(u8, alone, together);
    for (&nodes[0].wires, &nodes[1].wires) |*a, *b| {
        try std.testing.expectEqual(a.frames.items.len, b.frames.items.len);
        for (a.frames.items, b.frames.items) |x, y| try std.testing.expectEqualSlices(u8, x, y);
    }
    for (completions[0], completions[1]) |a, b| {
        try std.testing.expectEqualStrings(a.refusal, b.refusal);
        try std.testing.expectEqual(a.sem.permits, b.sem.permits);
        if (a.sem.permits == 1 and a.refusal.len == 0) try std.testing.expectEqual(a.id, b.id);
    }
    try std.testing.expectEqual(1, completions[0][0].sem.permits);
}

test "a refused write of the leader stays queued, as it did when all of them were queued" {
    var template = try Leader.template();
    defer template.cleanup();
    var n: Leader = undefined;
    try n.init(template.dir, tio);
    defer n.deinit();
    const frozen = schema.keyIndex("journal.allow_append").?;
    try n.node.changeSettings(n.jid, &.{.{ .key = frozen, .value = .{ .boolean = false } }});
    try n.cn.onAppend(1, .{ .journal = "main", .payload = "later", .ttl_ms = 0 });
    var msg = try message.decode(test_alloc, n.wires[1].frames.items[0]);
    defer msg.deinit(test_alloc);
    try std.testing.expectEqualStrings("journal_frozen", msg.ack.refusal);
    try std.testing.expect(n.node.queue.queued_bytes != 0);
    // Every tick reads it again, but it is not signed for again until a chain
    // has moved.
    try n.cn.onTick();
    try std.testing.expect(n.node.queue.queued_bytes != 0);
    try std.testing.expectEqual(n.cn.chainStamp(), n.cn.refused_at.?);
    try n.node.changeSettings(n.jid, &.{.{ .key = frozen, .value = .{ .boolean = true } }});
    try std.testing.expect(n.cn.chainStamp() != n.cn.refused_at.?);
    try n.cn.onTick();
    try std.testing.expectEqual(n.cn.chainStamp(), n.cn.refused_at.?);
    // The bound still refuses, though    try std.testing.expectEqual(0, n.cn.writes.items.len);
    // The bound counts it.
    n.node.queue.max_bytes = n.node.queue.queued_bytes + 100;
    try n.cn.onAppend(1, .{ .journal = "main", .payload = "full", .ttl_ms = 0 });
    var full = try message.decode(test_alloc, n.wires[1].frames.items[1]);
    defer full.deinit(test_alloc);
    try std.testing.expectEqualStrings("queue_full", full.ack.refusal);
    const held = n.cn.staging.queryCapacity();
    for (0..50) |_| {
        const large: [3000]u8 = @splat(1);
        try n.cn.onAppend(1, .{ .journal = "main", .payload = &large, .ttl_ms = 0 });
    }
    try std.testing.expect(n.cn.staging.queryCapacity() <= held + 64 * 1024);
    // And damage to the file stops the node on the next tick.
    try n.node.queue.file.writePositionalAll(tio, "?", queue.header_len + 60);
    try std.testing.expectError(error.BadCrc, n.cn.onTick());
}

test "a leader's tick notices a queue file that grew behind its back" {
    var template = try Leader.template();
    defer template.cleanup();
    var n: Leader = undefined;
    try n.init(template.dir, tio);
    defer n.deinit();
    try n.cn.onTick();
    try std.testing.expectEqual(null, n.cn.nextTick()); // so none is skipped
    try n.node.queue.file.writePositionalAll(tio, "garbage", queue.header_len);
    try std.testing.expectError(error.Truncated, n.cn.onTick());
}

test "a served page holds what a scan of the journal finds from its cursor" {
    var template = try Leader.template();
    defer template.cleanup();
    var n: Leader = undefined;
    try n.init(template.dir, tio);
    defer n.deinit();
    // Epochs 1, 2 and 4 hold 3, 2 and 1 entries; epoch 3 holds none.
    for ([_]usize{ 3, 2, 0, 1 }) |entries| {
        for (0..entries) |_| {
            try n.cn.onAppend(1, .{ .journal = "main", .payload = "some payload", .ttl_ms = 0 });
        }
        try n.cn.appendEpoch(.leader_lost);
    }
    for (0..7) |e| for (0..6) |seq| for ([_]u32{ 1, 700, 1 << 20 }) |max| {
        const from: slot.Position = .{ .epoch = e, .seq = seq };
        const Ctx = struct {
            from: slot.Position,
            max: u32,
            page: *std.ArrayListUnmanaged(u8),
            next: slot.Position,
        };
        var want = std.ArrayListUnmanaged(u8).empty;
        defer want.deinit(test_alloc);
        var ctx = Ctx{ .from = from, .max = max, .page = &want, .next = from };
        n.node.store.scan(n.jid, &ctx, struct {
            fn cb(c: *Ctx, sl: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
                if (slot.Position.order(sl.position(), c.from) == .lt) return;
                const size = segment.recordSize(sl, en.?);
                if (c.page.items.len > 0 and c.page.items.len + size > c.max) return error.Full;
                segment.encodeRecord(sl, en.?, try c.page.addManyAsSlice(test_alloc, size));
                c.next = sl.position().next();
            }
        }.cb) catch |err| try std.testing.expectEqual(error.Full, err);
        const more = ctx.next;

        const wire = &n.wires[1];
        const seen = wire.frames.items.len;
        try n.cn.onSyncReq(1, .{ .journal_id = n.jid, .from = from, .max_bytes = max });
        var sync = try message.decode(test_alloc, wire.frames.items[seen]);
        defer sync.deinit(test_alloc);
        try std.testing.expectEqualSlices(u8, want.items, sync.sync_page.records);
        try std.testing.expectEqual(more, sync.sync_page.next);

        if (e == 0 and seq == 0) continue; // the wire read's "from the start"
        try n.cn.onReadReq(1, .{
            .journal = "main",
            .from = from,
            .include_stale = false,
            .include_expired = false,
            .max_bytes = max,
        });
        var read = try message.decode(test_alloc, wire.frames.items[seen + 1]);
        defer read.deinit(test_alloc);
        try std.testing.expectEqualSlices(u8, want.items, read.read_page.records);
        const last = slot.Position.order(more, .{ .epoch = 4, .seq = 1 }) == .gt;
        const end: slot.Position = .{ .epoch = 0, .seq = 0 };
        try std.testing.expectEqual(if (last) end else more, read.read_page.next);
    };
}

test "the mailbox keeps every poster's order and puts a tick where it fell due" {
    var tick_ms = std.atomic.Value(u32).init(1);
    var mb = Mailbox{ .allocator = test_alloc, .tick_ms = &tick_ms };
    defer mb.events.deinit(test_alloc);
    defer mb.taken.deinit(test_alloc);

    // Due before the post: the tick goes first. Not due: there is none.
    tick_ms.store(60_000, .release);
    mb.tick_at = monotonicMs(tio);
    try std.testing.expect(mb.post(tio, .{ .peer_gone = 1 }));
    tick_ms.store(1, .release);
    try std.testing.expect(mb.post(tio, .{ .peer_gone = 2 }));
    try std.testing.expect(try mb.wait(tio) == .tick);
    try std.testing.expectEqual(1, (try mb.wait(tio)).peer_gone);
    try std.testing.expectEqual(2, (try mb.wait(tio)).peer_gone);

    // Several posters against a reader that sleeps in between, ticks and all.
    mb.setTick(tio, monotonicMs(tio));
    const Poster = struct {
        fn run(box: *Mailbox, who: u64) error{Canceled}!void {
            for (0..2000) |i| {
                while (!box.post(tio, .{ .peer_gone = who * 10_000 + i })) {}
                if (i % 256 == 0) try std.Io.sleep(tio, .fromMilliseconds(1), .awake);
            }
        }
    };
    var group: std.Io.Group = .init;
    defer group.cancel(tio);
    for (0..4) |who| try group.concurrent(tio, Poster.run, .{ &mb, who });
    var next: [4]u64 = @splat(0);
    var left: usize = 4 * 2000;
    var ticks: usize = 0;
    while (left != 0) switch (try mb.wait(tio)) {
        .tick => ticks += 1,
        .peer_gone => |id| {
            try std.testing.expectEqual(next[id / 10_000], id % 10_000);
            next[id / 10_000] += 1;
            left -= 1;
        },
        else => unreachable,
    };
    try std.testing.expect(ticks > 0);
}

test "skipped ticks come back at the times they would have had" {
    var tick_ms = std.atomic.Value(u32).init(250);
    var mb = Mailbox{ .allocator = test_alloc, .tick_ms = &tick_ms };
    const base = monotonicMs(tio) + 100_000;
    mb.tick_at = base;
    mb.skipTicksUntil(tio, base - 1); // the next one is needed
    try std.testing.expectEqual(base, mb.tick_at);
    mb.skipTicksUntil(tio, base + 1);
    try std.testing.expectEqual(base + 250, mb.tick_at);
    mb.skipTicksUntil(tio, base + 1000);
    try std.testing.expectEqual(base + 1000, mb.tick_at);
    mb.skipTicksUntil(tio, Mailbox.never - 1);
    mb.skipTicksUntil(tio, Mailbox.never);
    try std.testing.expectEqual(Mailbox.never, mb.tick_at);
    // Nothing has come due yet, so the very first one is still ahead.
    mb.resumeTicks(tio);
    try std.testing.expectEqual(base, mb.tick_at);
    // Some would have passed: the next one of the same series.
    mb.tick_at = Mailbox.never;
    mb.skipped_from = base - 100_600;
    mb.resumeTicks(tio);
    try std.testing.expectEqual(0, (mb.tick_at - (base - 100_600)) % 250);
    try std.testing.expect(mb.tick_at + 250 > monotonicMs(tio));
    try std.testing.expect(mb.tick_at <= monotonicMs(tio) + 250);
}

test "the next tick is due when the first thing that waits for one is" {
    var template = try Leader.template();
    defer template.cleanup();
    var n: Leader = undefined;
    try n.init(template.dir, tio);
    defer n.deinit();
    // Only a member that does not lead skips any.
    n.cn.stirred = false;
    try std.testing.expectEqual(null, n.cn.nextTick());
    n.cn.node.control.epoch.?.leader = @splat(3);
    n.cn.stirred = true;
    try std.testing.expectEqual(null, n.cn.nextTick()); // none has seen this
    n.cn.stirred = false;
    try std.testing.expectEqual(Mailbox.never, n.cn.nextTick().?);

    const id: [16]u8 = @splat(9);
    try n.cn.members.put(test_alloc, id, .{
        .address = try test_alloc.dupe(u8, "peer"),
        .state = .member,
        .last_heard_ms = 1_000,
        .dial_at_ms = 90_000,
    });
    const ms = n.cn.members.getPtr(id).?;
    // Without a connection: suspected after 5 s, unless dialed before.
    try std.testing.expectEqual(6_000, n.cn.nextTick().?);
    ms.dial_at_ms = 2_000;
    try std.testing.expectEqual(2_000, n.cn.nextTick().?);
    // With one: the next heartbeat, or the suspicion.
    ms.conn_id = Leader.member;
    ms.next_heartbeat_ms = 3_000;
    try std.testing.expectEqual(3_000, n.cn.nextTick().?);
    ms.next_heartbeat_ms = 7_000;
    try std.testing.expectEqual(6_000, n.cn.nextTick().?);
    // A seed is retried for as long as nobody at its address is connected.
    try n.cn.seed_retry.put(test_alloc, try test_alloc.dupe(u8, "peer"), 10);
    try std.testing.expectEqual(6_000, n.cn.nextTick().?);
    try n.cn.seed_retry.put(test_alloc, try test_alloc.dupe(u8, "elsewhere"), 4_000);
    try std.testing.expectEqual(4_000, n.cn.nextTick().?);
    // Work that ticks drive takes the very next one.
    n.cn.sync_in_flight = true;
    try std.testing.expectEqual(null, n.cn.nextTick());
    n.cn.sync_in_flight = false;
    n.cn.setSyncing(true);
    try std.testing.expectEqual(null, n.cn.nextTick());
}

test "a follower's group reaches the queue whole, and in order" {
    var template = try Leader.template();
    defer template.cleanup();
    const io = SyncIo.init();
    defer SyncIo.deinit();
    var n: Leader = undefined;
    try n.init(template.dir, io);
    defer n.deinit();
    // Some other member leads and cannot be reached, so the queue only grows.
    n.cn.node.control.epoch.?.leader = @splat(0x5A);
    n.cn.grouping = true;
    SyncIo.syncs = 0;
    for (0..100) |i| {
        const payload: [100]u8 = @splat(0x44);
        const len = if (i % 7 == 0) i else i % 9;
        try n.cn.onAppend(1, .{ .journal = "main", .payload = payload[0..len], .ttl_ms = 0 });
        if (i % 40 == 39) n.cn.commit();
    }
    n.cn.commit();
    try std.testing.expect(!SyncIo.early and !SyncIo.stacked);
    try std.testing.expectEqual(6, SyncIo.syncs); // the file and its name, three times
    try std.testing.expectEqual(100, n.cn.pending_clients.count());
    // Every one of them is in the file, in order.
    var next: u64 = 1;
    try n.node.queue.scan(&next, struct {
        fn cb(seq: *u64, en: *const entry.Entry) anyerror!void {
            try std.testing.expectEqual(seq.*, en.author_seq);
            seq.* += 1;
        }
    }.cb);
    try std.testing.expectEqual(101, next);
}

test "a disk that fails some syncs refuses the same writes whether or not they share one" {
    // From one sync on the disk fails, for good or for the first write that
    // meets it: the same acks, numbers and files must come of it.
    var template = try Leader.template();
    defer template.cleanup();
    const io = SyncIo.init();
    defer SyncIo.deinit();
    //
    // Alone, a write syncs the queue and then the segment. A group syncs the
    // new queue file and its name, and then the segment for each write.
    const Point = struct { leads: bool, alone: usize, group: usize };
    for ([_]Point{
        .{ .leads = true, .alone = 0, .group = 0 },
        .{ .leads = true, .alone = 0, .group = 1 },
        .{ .leads = true, .alone = 1, .group = 2 },
        .{ .leads = false, .alone = 0, .group = 0 },
        .{ .leads = false, .alone = 0, .group = 1 },
    }) |point| for ([_]usize{ 1, 1000 }) |failing| {
        const leads = point.leads;
        var nodes: [2]Leader = undefined;
        var live: usize = 0;
        defer for (nodes[0..live]) |*n| n.deinit();
        for (&nodes, 0..) |*n, grouped| {
            try n.init(template.dir, io);
            live += 1;
            if (!leads) n.cn.node.control.epoch.?.leader = @splat(0x5A);
            n.cn.grouping = grouped == 1;
            // Some writes that work, each with syncs of its own.
            for (0..2) |_| {
                try n.cn.onAppend(1, .{ .journal = "main", .payload = "before", .ttl_ms = 0 });
                n.cn.commit();
            }
            SyncIo.passing = if (grouped == 1) point.group else point.alone;
            SyncIo.failing = failing;
            for (0..5) |i| {
                const payload: [5]u8 = @splat(@intCast(i));
                const client = 1 + i % 2;
                try n.cn.onAppend(client, .{ .journal = "main", .payload = &payload, .ttl_ms = 7 });
            }
            n.cn.commit();
            n.cn.trim();
            SyncIo.passing = std.math.maxInt(usize);
            SyncIo.failing = std.math.maxInt(usize);
            try n.cn.onAppend(1, .{ .journal = "main", .payload = "after", .ttl_ms = 0 });
            n.cn.commit();
        }
        for (&nodes[0].wires, &nodes[1].wires) |*a, *b| {
            try std.testing.expectEqual(a.frames.items.len, b.frames.items.len);
            for (a.frames.items, b.frames.items) |x, y|
                try std.testing.expectEqualSlices(u8, x, y);
        }
        var files: [2][]u8 = undefined;
        var segments: [2][]u8 = undefined;
        for (&nodes, &files, &segments) |*n, *file, *seg| {
            const path = "data/unslotted.queue";
            file.* = try n.tmp.dir.readFileAlloc(tio, path, test_alloc, .unlimited);
            seg.* = try n.segment1();
        }
        defer for (files ++ segments) |bytes| test_alloc.free(bytes);
        try std.testing.expectEqualSlices(u8, files[0], files[1]);
        try std.testing.expectEqualSlices(u8, segments[0], segments[1]);
        try std.testing.expectEqual(
            nodes[0].cn.pending_clients.count(),
            nodes[1].cn.pending_clients.count(),
        );
    };
}

test "a write whose sync fails is in neither file, and the ones behind it are done" {
    var template = try Leader.template();
    defer template.cleanup();
    const io = SyncIo.init();
    defer SyncIo.deinit();
    var n: Leader = undefined;
    try n.init(template.dir, io);
    defer n.deinit();
    n.cn.grouping = true;
    for ([_][]const u8{ "first", "second", "third" }, 0..) |payload, i| {
        try n.cn.onAppend(1 + i % 2, .{ .journal = "main", .payload = payload, .ttl_ms = 0 });
    }
    SyncIo.passing = 2; // the new queue file and its name
    SyncIo.failing = 1; // the segment, for the first
    n.cn.commit();
    n.cn.trim();
    for ([_]usize{ 1, 1, 2 }, [_]usize{ 0, 1, 0 }, [_][]const u8{ "failed", "", "" }) |
        client,
        at,
        refusal,
    | {
        var msg = try message.decode(test_alloc, n.wires[client].frames.items[at]);
        defer msg.deinit(test_alloc);
        try std.testing.expectEqualStrings(refusal, msg.ack.refusal);
    }
    try std.testing.expectEqual(2, n.wires[Leader.member].frames.items.len);
    try std.testing.expectEqual(0, n.node.queue.queued_bytes);
    try n.expectReopened(&.{ "second", "third" });
}

test "what a leader acknowledges behind a write the disk refused is in the journal" {
    // The fold had the refused record and the file had not. The next ones fit,
    // chained to it, were acknowledged - and no open took the journal again.
    var template = try Leader.template();
    defer template.cleanup();
    const big: [30_000]u8 = @splat('x');
    for ([_]bool{ false, true }) |grouping| for ([_]bool{ false, true }) |forwarded| {
        var n: Leader = undefined;
        try n.init(template.dir, TestIo.init(1 << 20));
        defer n.deinit();
        n.cn.grouping = grouping;
        try n.append("before");
        n.cn.commit();
        // The queue has room for the big one, the segment has not.
        const en = try n.cn.signedEntry(.data, n.jid, &big, 0);
        if (forwarded) {
            TestIo.room = big.len / 2;
            try std.testing.expectError(error.NoSpaceLeft, n.cn.slotAndBroadcast(&en, false));
        } else {
            TestIo.room = big.len * 3 / 2;
            try n.append(&big);
            try n.append("next");
            n.cn.commit();
        }
        TestIo.room = 1 << 20;
        try n.append("after");
        n.cn.commit();
        n.cn.trim();
        try std.testing.expect(!n.node.store.broken);
        try std.testing.expectEqual(0, n.node.queue.queued_bytes);
        // "next" did not fit either: the big one had filled the disk.
        try n.expectReopened(&.{ "before", "after" });
    };
}

test "a control record the disk refuses ends the member, and the journal opens again" {
    var template = try Leader.template();
    defer template.cleanup();
    var n: Leader = undefined;
    try n.init(template.dir, TestIo.init(1 << 20));
    defer n.deinit();
    n.cn.grouping = true;
    try n.append("before");
    n.cn.commit();
    TestIo.room = 100;
    try std.testing.expectError(
        error.NoSpaceLeft,
        n.cn.appendEpoch(.leader_lost),
    );
    TestIo.room = 1 << 20;
    // Room again, but nothing may be written behind the missing record.
    try n.append("after");
    try std.testing.expect(n.cn.mailbox.post(tio, .tick));
    try n.cn.loopMain();
    try std.testing.expect(n.cn.stopped.load(.acquire));
    var msg = try message.decode(test_alloc, n.wires[1].frames.items[1]);
    defer msg.deinit(test_alloc);
    try std.testing.expectEqualStrings("failed", msg.ack.refusal);
    try n.expectReopened(&.{"before"});
}

test "a queued entry the disk refuses is not passed by the ones behind it" {
    var template = try Leader.template();
    defer template.cleanup();
    var n: Leader = undefined;
    try n.init(template.dir, TestIo.init(1 << 20));
    defer n.deinit();
    const big: [3000]u8 = @splat('q');
    for ([_][]const u8{ &big, "small" }) |payload| {
        const en = try n.cn.signedEntry(.data, n.jid, payload, 0);
        try n.cn.noteBuilt(n.jid, en.author_seq);
        try n.node.queue.append(&en);
    }
    TestIo.room = 1000;
    try n.cn.slotQueuedEntries();
    TestIo.room = 1000;
    try n.cn.reforwardQueue();
    // Nor by a new one, while it still does not fit.
    TestIo.room = 1000;
    try n.append("new");
    n.cn.commit();
    try std.testing.expectEqual(0, n.wires[Leader.member].frames.items.len);
    TestIo.room = 1 << 20;
    try n.append("newer");
    n.cn.commit();
    n.cn.trim();
    try std.testing.expectEqual(0, n.node.queue.queued_bytes);
    try n.expectReopened(&.{ &big, "small", "newer" });
}

test "a member that missed more than a page asks on until it has caught up" {
    var template = try Leader.template();
    defer template.cleanup();
    var a: Leader = undefined;
    try a.init(template.dir, tio);
    defer a.deinit();
    const payload: [900]u8 = @splat(0x61);
    for (0..100) |_| {
        try a.cn.onAppend(1, .{ .journal = "main", .payload = &payload, .ttl_ms = 0 });
    }
    var b: Leader = undefined;
    try b.init(template.dir, tio);
    defer b.deinit();
    // One request, as a gap makes it; `a` answers whatever `b` asks.
    try std.testing.expect(try b.cn.requestSync(Leader.member, b.jid, .{ .epoch = 1, .seq = 1 }));
    const asked = &b.wires[Leader.member].frames;
    const answered = &a.wires[1].frames;
    var rounds: usize = 0;
    while (rounds < asked.items.len) : (rounds += 1) {
        var req = try message.decode(test_alloc, asked.items[rounds]);
        defer req.deinit(test_alloc);
        const n = answered.items.len;
        try a.cn.onSyncReq(1, req.sync_req);
        const f = Frame{
            .conn_id = Leader.member,
            .body = try test_alloc.dupe(u8, answered.items[n]),
        };
        try std.testing.expect(b.cn.mailbox.post(tio, .{ .frame = f }));
        try std.testing.expect(b.cn.mailbox.post(tio, .stop));
        try b.cn.loopMain();
        try std.testing.expect(rounds < 10);
    }
    // 100 KB in pages of 64: the second is more than half full, so a third
    // is asked for, and brings nothing.
    try std.testing.expectEqual(a.node.head(a.jid), b.node.head(b.jid));
    try std.testing.expect(rounds == 2 or rounds == 3);
}

/// A clock that moves on by 400 ms each time it is read.
const SlowClock = struct {
    var ms: u64 = 0;

    fn read(_: *anyopaque, _: std.Io) u64 {
        ms += 400;
        return ms;
    }
};

test "a member that stores for long neither falls silent nor takes others for silent" {
    var template = try Leader.template();
    defer template.cleanup();
    var n: Leader = undefined;
    try n.init(template.dir, tio);
    defer n.deinit();
    const peer: [16]u8 = @splat(7);
    try n.cn.members.put(test_alloc, peer, .{
        .address = try test_alloc.dupe(u8, "peer"),
        .public_key = @splat(0),
        .conn_id = Leader.member,
        .state = .member,
    });
    var nothing: u8 = 0;
    n.cn.options.elapsed_clock = .{ .ctx = &nothing, .read_fn = SlowClock.read };
    n.cn.grouping = true;
    for (0..20) |_| try n.append("x");
    n.cn.commit();
    var beats: usize = 0;
    for (n.wires[Leader.member].frames.items) |frame|
        beats += @intFromBool(frame[1] == @backingInt(message.Kind.heartbeat));
    // Twenty writes took eight seconds, at one heartbeat a second.
    try std.testing.expect(beats >= 5 and beats <= 9);

    // Its own heartbeats have come in meanwhile, but not been looked at.
    const ms = n.cn.members.getPtr(peer).?;
    ms.last_heard_ms = SlowClock.ms;
    SlowClock.ms += 60_000;
    const beat = n.cn.heartbeatFrame();
    const waiting = Frame{
        .conn_id = Leader.member,
        .body = try test_alloc.dupe(u8, &beat),
    };
    try std.testing.expect(n.cn.mailbox.post(tio, .{ .frame = waiting }));
    try n.cn.onTick();
    try std.testing.expect(ms.state == .member and ms.conn_id != null);
    try std.testing.expect(n.cn.mailbox.take(tio));
    try n.cn.onTick();
    try std.testing.expect(ms.state == .member and ms.conn_id != null);
    const handled = n.cn.mailbox.pop().?;
    test_alloc.free(handled.frame.body);
    // Now there is really nothing from it.
    try n.cn.onTick();
    try std.testing.expect(ms.state == .lost and ms.conn_id == null);
}

test "a member that has left admits nobody" {
    var template = try Leader.template();
    defer template.cleanup();
    for ([_]bool{ false, true }) |left| {
        var n: Leader = undefined;
        try n.init(template.dir, tio);
        defer n.deinit();
        const Pair = crypto.sign.Ed25519.KeyPair;
        const admitter = try Pair.generateDeterministic(@splat(8));
        const newcomer = try Pair.generateDeterministic(@splat(9));
        var bufs: [2][80]u8 = undefined;
        var joins: [2][]const u8 = undefined;
        for ([_]Pair{ admitter, newcomer }, &bufs, &joins) |pair, *buf, *join| {
            const payload = membership.JoinPayload{
                .member_id = chain.deriveMemberId(pair.public_key.toBytes()),
                .public_key = pair.public_key.toBytes(),
                .address = "",
            };
            membership.encodeJoinPayload(payload, buf[0..membership.joinPayloadLen(payload)]);
            join.* = buf[0..membership.joinPayloadLen(payload)];
        }
        const control = &n.node.control;
        try n.node.appendControl(.join, joins[0], control);
        const id = chain.deriveMemberId(admitter.public_key.toBytes());
        if (left) {
            var leave: [16]u8 = undefined;
            membership.encodeLeavePayload(.{ .member_id = id }, &leave);
            try n.node.appendControl(.leave, &leave, control);
        }
        n.cn.options.allowlist = &.{newcomer.public_key.toBytes()};
        var en = try n.cn.signedEntry(.join, control.journal_id, joins[1], 0);
        en.author = id;
        en.author_seq = 1;
        en.signature = (try entry.sign(admitter, &en)).toBytes();
        const frame = try ClusterNode.forwardFrame(test_alloc, &en);
        defer test_alloc.free(frame);
        n.cn.takeFrame(Leader.member, frame);
        const there = control.memberById(chain.deriveMemberId(newcomer.public_key.toBytes()));
        try std.testing.expectEqual(!left, there != null);
        try std.testing.expectEqual(left, n.cn.simConnClosing(Leader.member));
    }
}

test "whoever sent all I have is not behind me, whatever its last heartbeat said" {
    var template = try Leader.template();
    defer template.cleanup();
    var a: Leader = undefined;
    try a.init(template.dir, tio);
    defer a.deinit();
    const peer: [16]u8 = @splat(7);
    const control_id = a.node.control.journal_id;
    // From an earlier point on, and from the head on, which brings nothing new.
    for ([_]bool{ true, false }) |grows| {
        var b: Leader = undefined;
        try b.init(template.dir, tio);
        defer b.deinit();
        const early = b.cn.headFor(control_id);
        try b.cn.members.put(test_alloc, peer, .{
            .address = try test_alloc.dupe(u8, "peer"),
            .public_key = @splat(0),
            .conn_id = Leader.member,
        });
        // It was compared with a longer chain than `b` has now.
        const ms = b.cn.members.getPtr(peer).?;
        ms.state = .syncing;
        ms.head = .{ .epoch = 1, .seq = 1 };
        if (grows) {
            const max = schema.keyIndex("cluster.max_journals").?;
            try a.node.changeSettings(control_id, &.{.{ .key = max, .value = .{ .u32 = 9 } }});
        }
        try std.testing.expect(try b.cn.requestSync(Leader.member, control_id, early));
        b.cn.asked_head = true;
        const n = a.wires[1].frames.items.len;
        try a.cn.onSyncReq(1, .{ .journal_id = control_id, .from = early, .max_bytes = 1 << 16 });
        b.cn.takeFrame(Leader.member, a.wires[1].frames.items[n]);
        const head = b.cn.headFor(control_id);
        try std.testing.expectEqual(grows, slot.Position.order(head, early) == .gt);
        try std.testing.expectEqual(a.cn.headFor(control_id), head);
        try std.testing.expectEqual(head, ms.head);
        try std.testing.expectEqual(.member, ms.state);
        // As it was, for the next round.
        a.deinit();
        try a.init(template.dir, tio);
    }
}

test "a member catches up past records that do not fit on a page together" {
    // Asked for from the head on, a page held that record and nothing else if
    // the next one was too large to join it, and was taken for the end.
    var template = try Leader.template();
    defer template.cleanup();
    var a: Leader = undefined;
    try a.init(template.dir, tio);
    defer a.deinit();
    const payload: [200_000]u8 = @splat('p');
    const sizes = [_]usize{ 10, 70_000, 40_000, 40_000, 10, 20_000, 60_000, 200_000, 10 };
    for (sizes) |size| try a.append(payload[0..size]);
    const peer: [16]u8 = @splat(7);
    for ([_]enum { gap, compared, backfilled }{ .gap, .compared, .backfilled }) |how| {
        // From an empty journal, from a small record, and from a large one.
        for ([_]usize{ 0, 1, 2 }) |has| {
            var b: Leader = undefined;
            try b.init(template.dir, tio);
            defer b.deinit();
            const first = slot.Position{ .epoch = 1, .seq = 1 };
            var records: std.ArrayListUnmanaged(u8) = .empty;
            defer records.deinit(test_alloc);
            for (0..has) |i| {
                const position = slot.Position{ .epoch = 1, .seq = 1 + i };
                const buf = try test_alloc.alloc(u8, 210_000);
                defer test_alloc.free(buf);
                const rec = (try a.node.store.read(a.jid, position, buf)).?;
                const raw = buf[0..rec.next_offset];
                try b.node.applyReplicated(b.jid, &rec.slot, &rec.entry.?, false, raw);
            }
            const head = b.cn.headFor(b.jid);
            switch (how) {
                .gap, .compared => {
                    const from = if (has == 0) first else if (how == .gap) head.next() else head;
                    try std.testing.expect(try b.cn.requestSync(Leader.member, b.jid, from));
                    b.cn.asked_head = how == .compared and has != 0;
                },
                .backfilled => {
                    try b.cn.members.put(test_alloc, peer, .{
                        .address = try test_alloc.dupe(u8, "peer"),
                        .public_key = @splat(0),
                        .conn_id = Leader.member,
                    });
                    b.cn.follow = peer;
                    b.cn.setSyncing(true);
                    try b.cn.sync_cursors.put(test_alloc, b.jid, head);
                    try b.cn.askBackfill(b.jid);
                },
            }
            const asked = &b.wires[Leader.member].frames;
            const answered = &a.wires[1].frames;
            var rounds: usize = 0;
            while (rounds < asked.items.len) : (rounds += 1) {
                try std.testing.expect(rounds < 40);
                var req = try message.decode(test_alloc, asked.items[rounds]);
                defer req.deinit(test_alloc);
                if (req != .sync_req) continue; // a heartbeat
                const n = answered.items.len;
                try a.cn.onSyncReq(1, req.sync_req);
                b.cn.takeFrame(Leader.member, answered.items[n]);
                if (how == .backfilled and !b.cn.sync_cursors.contains(b.jid)) break;
            }
            try std.testing.expectEqual(a.node.head(a.jid), b.node.head(b.jid));
        }
    }
}

/// What a member's directory holds when the power fails, for every sync it
/// was about to make: all files as written, and which bytes of which file the
/// disk may or may not have.
const Outages = struct {
    const State = struct {
        names: [8][80]u8 = undefined,
        lens: [8]usize = undefined,
        files: [8][]u8 = undefined,
        count: usize = 0,
        unsynced: usize = 0,
        range: [2]u64,
        acks: [3]usize,
    };
    var states: std.ArrayListUnmanaged(State) = .empty;
    var member: *Leader = undefined;

    fn take(file: std.Io.File, range: [2]u64) anyerror!void {
        var state = State{ .range = range, .acks = undefined };
        for (&member.wires, &state.acks) |*wire, *n| n.* = wire.frames.items.len;
        const inode = (try file.stat(tio)).inode;
        var data = try member.tmp.dir.openDir(tio, "data", .{ .iterate = true });
        defer data.close(tio);
        var walk = try data.walk(test_alloc);
        defer walk.deinit();
        while (try walk.next(tio)) |item| {
            if (item.kind != .file) continue;
            const i = state.count;
            state.lens[i] = item.path.len;
            @memcpy(state.names[i][0..item.path.len], item.path);
            state.files[i] = try data.readFileAlloc(tio, item.path, test_alloc, .unlimited);
            const stat = try data.statFile(tio, item.path, .{});
            if (stat.inode == inode) state.unsynced = i;
            state.count += 1;
        }
        try states.append(test_alloc, state);
    }

    fn deinit() void {
        for (states.items) |*state| for (state.files[0..state.count]) |f| test_alloc.free(f);
        states.deinit(test_alloc);
        states = .empty;
    }

    /// Opens the directory with `holes` in the unsynced bytes, as `serve`
    /// does, and returns how many entries of the journal are there.
    fn open(state: *const State, holes: []const [2]usize, jid: [16]u8) !usize {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        for (state.files[0..state.count], 0..) |bytes, i| {
            const name = state.names[i][0..state.lens[i]];
            if (std.fs.path.dirname(name)) |dir| tmp.dir.createDir(tio, dir, .default_dir) catch {};
            const copy = try test_alloc.dupe(u8, bytes);
            defer test_alloc.free(copy);
            if (i == state.unsynced) for (holes) |hole| @memset(copy[hole[0]..hole[1]], 0);
            try tmp.dir.writeFile(tio, .{ .sub_path = name, .data = copy });
        }
        const dir = try tmp.dir.openDir(tio, ".", .{ .iterate = true });
        const node = try journal.Node.open(test_alloc, tio, dir, .{
            .now = &ckptFakeClock,
            .fsync = .never,
            .replay_forward = true,
        });
        defer node.deinit();
        var cn = try ClusterNode.init(test_alloc, tio, node, .{ .transport = undefined });
        defer cn.deinit();
        try std.testing.expectEqual(0, node.queue.queued_bytes);
        return node.journals.get(jid).?.fold.entries.count();
    }

    /// Every hole of a sector, and every pair of them.
    fn expectNoLoss(jid: [16]u8, floor: *const fn (*const State) anyerror!usize) !void {
        for (states.items) |*state| {
            const least = try floor(state);
            const from: usize = @intCast(state.range[0]);
            const to: usize = @intCast(state.range[1]);
            const first = from / 512;
            const last = (to + 511) / 512;
            for (first..last) |a| for (a..last) |b| {
                var holes: [2][2]usize = undefined;
                for (&holes, [_]usize{ a, b }) |*hole, i|
                    hole.* = .{ @max(from, i * 512), @min(to, (i + 1) * 512) };
                try std.testing.expect(try open(state, &holes, jid) >= least);
            };
            // And nothing missing at all.
            try std.testing.expect(try open(state, &.{}, jid) >= least);
        }
    }
};

test "a power loss before any sync loses nothing acknowledged and leaves a journal that opens" {
    // Whatever part of the unsynced bytes the disk has, down to a sector: a
    // record that landed behind a hole would make the open refuse the file.
    var template = try Leader.template();
    defer template.cleanup();
    const io = SyncIo.init();
    defer SyncIo.deinit();
    var a: Leader = undefined;
    try a.init(template.dir, io);
    defer a.deinit();
    a.cn.grouping = true;
    Outages.member = &a;
    defer Outages.deinit();
    const text: [1500]u8 = @splat(0x6f);
    // A leader's group, of small and larger writes.
    SyncIo.before_sync = &Outages.take;
    for ([_]usize{ 10, 1200, 0, 300 }, 0..) |len, i| {
        const client = 1 + i % 2;
        try a.cn.onAppend(client, .{ .journal = "main", .payload = text[0..len], .ttl_ms = 0 });
    }
    a.cn.commit();
    a.cn.trim();
    try std.testing.expect(Outages.states.items.len >= 5);
    try Outages.expectNoLoss(a.jid, &struct {
        fn acked(state: *const Outages.State) anyerror!usize {
            return state.acks[1] + state.acks[2];
        }
    }.acked);
    SyncIo.before_sync = null;
    Outages.deinit();

    // The same entries as another member receives them: broadcast in a burst,
    // and on a page. Here each is there once its sync has returned.
    const broadcasts = a.wires[Leader.member].frames.items;
    try a.cn.onSyncReq(1, .{
        .journal_id = a.jid,
        .from = .{ .epoch = 1, .seq = 1 },
        .max_bytes = 1 << 20,
    });
    const frames = a.wires[1].frames.items;
    for ([_][]const []const u8{ broadcasts, frames[frames.len - 1 ..] }) |burst| {
        var b: Leader = undefined;
        try b.init(template.dir, io);
        defer b.deinit();
        Outages.member = &b;
        defer Outages.deinit();
        SyncIo.before_sync = &Outages.take;
        for (burst) |frame| try std.testing.expect(b.cn.mailbox.post(io, .{ .frame = .{
            .conn_id = Leader.member,
            .body = try test_alloc.dupe(u8, frame),
        } }));
        try std.testing.expect(b.cn.mailbox.post(io, .stop));
        try b.cn.loopMain();
        SyncIo.before_sync = null;
        try std.testing.expectEqual(4, Outages.states.items.len);
        try Outages.expectNoLoss(b.jid, &struct {
            fn synced(state: *const Outages.State) anyerror!usize {
                return (@intFromPtr(state) - @intFromPtr(Outages.states.items.ptr)) /
                    @sizeOf(Outages.State);
            }
        }.synced);
    }
}
