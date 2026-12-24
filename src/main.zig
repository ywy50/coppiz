//! `coppiz` — the standalone node wrapping the coppiz library.
//!
//! The tier-0 CLI (PRD 0001 phase 4, PRD 0004 phase 4) plus the cluster
//! surface of PRD 0003 phase 5: `serve` runs a node's loop, and every
//! command falls back to the wire when the data directory is locked by a
//! serving node (OQ 47: short-lived processes talk to the long-lived one).
//!
//! Commands:
//!
//!   coppiz init --dir DIR [--journal NAME] [--config FILE]
//!   coppiz serve --dir DIR [--config FILE]
//!   coppiz append --dir DIR --journal NAME [--ttl MS]
//!                 (--payload TEXT | --payload-file PATH|-)
//!   coppiz append-batch --dir DIR --journal NAME --payload-file PATH|- [--group] [--prefix]
//!                 [--ready [--read-first]] [--checkpoint [--resume-file PATH]]
//!   coppiz verify-prefix --dir DIR --journal NAME --token-file PATH|-
//!   coppiz read --dir DIR --journal NAME [--from EPOCH:SEQ]
//!               [--include-stale] [--include-expired]
//!              [--length-prefixed] [--limit N]
//!   coppiz follow --dir DIR --journal NAME [same options as read]
//!   coppiz mark-stale --dir DIR --journal NAME --id AUTHOR:SEQ
//!   coppiz head --dir DIR --journal NAME
//!   coppiz status --dir DIR [--served]
//!   coppiz members --dir DIR
//!   coppiz doctor --dir DIR
//!   coppiz settings schema
//!   coppiz settings set --dir DIR --key KEY --value VALUE [--journal NAME]
//!   coppiz admit --dir DIR --member HEXID

const std = @import("std");
const builtin = @import("builtin");
const coppiz = @import("coppiz");
const journal = coppiz.journal;
const config = coppiz.config;
const net = coppiz.net;
const entry = journal.entry;
const slot = journal.slot;
const schema = coppiz.schema;
const settings_fold = coppiz.settings_fold;
const validate = coppiz.validate;

/// `main` attaches the crash handler itself once it knows a command will do
/// real work, so that a discovery probe (`--version`) skips the setup.
pub const std_options: std.Options = .{
    .enable_segfault_handler = false,
};

const debug_mode = builtin.mode == .debug;
var safe_allocator: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});

// Static, so an untouched buffer costs no page: a stack array would be filled
// with 0xaa in safe builds. Zeroed, because debug builds store an undefined
// global's fill in the executable.
var stdin_buf: [256 * 1024]u8 = @splat(0);
var stdout_buf: [64 * 1024]u8 = @splat(0);

fn attachCrashHandler() void {
    if (!std.debug.default_enable_segfault_handler) return;
    std.debug.attachSegfaultHandler();
}

/// Ends a command that succeeded and has flushed its output. The kernel
/// frees memory, closes files and drops locks faster than the deferred
/// cleanup does, so only debug builds run it, to keep detecting leaks.
fn finish() void {
    if (!debug_mode) std.process.exit(0);
}

// Takes the minimal form because `std.process.Init` copies the environment
// and queries the CPU set before `main` can see which command was asked for.
pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = safe_allocator.allocator();
    defer if (debug_mode) {
        _ = safe_allocator.deinit();
    };
    var args = try std.process.Args.Iterator.initAllocator(init.args, gpa);
    defer args.deinit();
    _ = args.next();
    const first = args.next();
    if (first) |cmd| if (try discover(cmd)) return finish();

    attachCrashHandler();
    var threaded: std.Io.Threaded = .init(gpa, .{
        .argv0 = .init(init.args),
        .environ = init.environ,
    });
    defer if (debug_mode) threaded.deinit();
    const io = threaded.io();

    const cmd = first orelse {
        var stderr_writer = std.Io.File.stderr().writerStreaming(io, &stderr_buf);
        try printUsage(&stderr_writer.interface);
        return error.MissingCommand;
    };
    var argv = std.ArrayListUnmanaged([]const u8).empty;
    defer argv.deinit(gpa);
    while (args.next()) |a| try argv.append(gpa, a);
    try dispatch(gpa, io, cmd, argv.items);
    finish();
}

/// Answers `--help`, `--version` and `--capabilities`; false for any other
/// command. Discovery must never acquire a journal lock or perform a trial
/// write.
fn discover(cmd: []const u8) !bool {
    const help = std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h") or
        std.mem.eql(u8, cmd, "help");
    const version = std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "version");
    if (help or version or std.mem.eql(u8, cmd, "--capabilities")) {
        // A closed pipe is a reported write error, not a silent death.
        if (std.posix.Sigaction != void) std.posix.sigaction(.PIPE, &.{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        }, null);
        const io = std.Io.Threaded.global_single_threaded.io();
        var buf: [2048]u8 = undefined;
        var out = std.Io.File.stdout().writerStreaming(io, &buf);
        if (help) {
            try printUsage(&out.interface);
        } else if (version) {
            try out.interface.print("{f}\n", .{coppiz.version});
        } else {
            try std.json.Stringify.value(.{
                .version = std.fmt.comptimePrint("{f}", .{coppiz.version}),
                .features = &[_][]const u8{
                    "append.stdin",
                    "append.batch",
                    "append.batch.ready",
                    "append.batch.checkpoint",
                    "append.batch.checkpoint.prefix",
                    "append.batch.group",
                    "append.batch.prefix",
                    "append.batch.read-first",
                    "read.length-prefixed",
                    "follow",
                    "follow.length-prefixed",
                    "mark-stale",
                    "settings.local-journal",
                    "status.local",
                },
            }, .{}, &out.interface);
            try out.interface.writeByte('\n');
        }
        try out.interface.flush();
        return true;
    }
    return false;
}

fn dispatch(
    gpa: std.mem.Allocator,
    io: std.Io,
    cmd: []const u8,
    args_tail: []const []const u8,
) !void {
    if (std.mem.eql(u8, cmd, "init")) return cmdInit(gpa, io, args_tail);
    if (std.mem.eql(u8, cmd, "serve")) return cmdServe(gpa, io, args_tail);
    if (std.mem.eql(u8, cmd, "follow")) return cmdRead(gpa, io, args_tail, true);
    if (std.mem.eql(u8, cmd, "read")) return cmdRead(gpa, io, args_tail, false);
    if (std.mem.eql(u8, cmd, "append-batch")) return cmdAppendBatch(gpa, io, args_tail);
    if (std.mem.eql(u8, cmd, "append")) return cmdAppend(gpa, io, args_tail);
    if (std.mem.eql(u8, cmd, "verify-prefix")) return cmdVerifyPrefix(gpa, io, args_tail);
    const guard = if (getArg(args_tail, "--dir")) |path| try cliLock(io, path) else null;
    defer if (guard) |file| file.close(io);
    if (std.mem.eql(u8, cmd, "mark-stale")) return cmdMarkStale(gpa, io, args_tail);
    if (std.mem.eql(u8, cmd, "head")) return cmdHead(gpa, io, args_tail);
    if (std.mem.eql(u8, cmd, "status")) return cmdStatus(gpa, io, args_tail);
    if (std.mem.eql(u8, cmd, "members")) return cmdMembers(gpa, io, args_tail);
    if (std.mem.eql(u8, cmd, "doctor")) return cmdDoctor(gpa, io, args_tail);
    if (std.mem.eql(u8, cmd, "settings")) return cmdSettings(gpa, io, args_tail);
    if (std.mem.eql(u8, cmd, "admit")) return cmdAdmit(gpa, io, args_tail);
    var stderr_writer = std.Io.File.stderr().writerStreaming(io, &stderr_buf);
    try printUsage(&stderr_writer.interface);
    return error.UnknownCommand;
}

// Serialize temporary CLI owners. A busy store lock then means a long-lived
// owner, not another read or append racing us to open the directory.
fn cliLock(io: std.Io, path: []const u8) !std.Io.File {
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    const file = try dir.createFile(io, "CLI.LOCK", .{ .truncate = false });
    errdefer file.close(io);
    try file.lock(io, .exclusive);
    return file;
}

var stderr_buf: [256]u8 = undefined;

fn printUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\coppiz — a replicated, append-only store.
        \\
        \\DISCOVERY
        \\  coppiz --help           Print usage (also -h or help)
        \\  coppiz --version        Print the release version (also version)
        \\  coppiz --capabilities   Print version and supported features as JSON
        \\
        \\USAGE
        \\  coppiz init --dir DIR [--journal NAME] [--config FILE]
        \\  coppiz serve --dir DIR [--config FILE]
        \\  coppiz append --dir DIR --journal NAME [--ttl MS] --payload TEXT
        \\  coppiz append --dir DIR --journal NAME [--ttl MS] --payload-file PATH|-
        \\  coppiz append-batch --dir DIR --journal NAME --payload-file PATH|-
        \\                       [--ready [--read-first]] [--prefix] [--group]
        \\                       [--checkpoint [--resume-file PATH]]
        \\  coppiz verify-prefix --dir DIR --journal NAME --token-file PATH|-
        \\  coppiz read --dir DIR --journal NAME [--from EPOCH:SEQ]
        \\               [--include-stale] [--include-expired]
        \\               [--length-prefixed] [--limit N]
        \\  coppiz follow --dir DIR --journal NAME [same options as read]
        \\  coppiz mark-stale --dir DIR --journal NAME --id AUTHOR:SEQ
        \\  coppiz head --dir DIR --journal NAME
        \\  coppiz status --dir DIR [--served]
        \\  coppiz members --dir DIR
        \\  coppiz doctor --dir DIR
        \\  coppiz settings schema
        \\  coppiz settings set --dir DIR --key KEY --value VALUE [--journal NAME]
        \\  coppiz admit --dir DIR --member HEXID
        \\
        \\EXAMPLES
        \\  coppiz init --dir ./data --journal main
        \\  coppiz serve --dir ./data
        \\  coppiz append --dir ./data --journal main --payload "hello"
        \\  coppiz read --dir ./data --journal main
        \\  coppiz head --dir ./data --journal main
        \\
    );
}

fn getArg(argv: []const []const u8, comptime name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + 1 < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], name)) return argv[i + 1];
    }
    return null;
}

fn hasFlag(argv: []const []const u8, comptime name: []const u8) bool {
    for (argv) |a| {
        if (std.mem.eql(u8, a, name)) return true;
    }
    return false;
}

/// Loads `coppiz.toml` from the data dir (or the named file), tolerating
/// its absence.
fn loadConfig(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    file: ?[]const u8,
) !config.Config {
    var cfg = config.Config{ .allocator = gpa };
    errdefer cfg.deinit();
    if (file) |f| {
        try config.loadFile(gpa, io, f, &cfg);
    } else {
        const toml_path = try std.fmt.allocPrint(gpa, "{s}/coppiz.toml", .{dir_path});
        defer gpa.free(toml_path);
        config.loadFile(gpa, io, toml_path, &cfg) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
    return cfg;
}

/// Opens the data directory and the node, loading `coppiz.toml` when it
/// exists (fsync policy and the queue bound).
fn openNode(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8) !*journal.Node {
    return openBatchNode(gpa, io, dir_path, false, false);
}

fn openBatchNode(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    streaming: bool,
    keep_entries: bool,
) !*journal.Node {
    var cfg = try loadConfig(gpa, io, dir_path, null);
    defer cfg.deinit();
    const data_dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    return journal.Node.open(gpa, io, data_dir, .{
        .streaming = streaming,
        .keep_entries = keep_entries,
        .fsync = cfg.fsync,
        .unslotted_max_bytes = cfg.unslotted_max_bytes,
    });
}

fn journalId(node: *journal.Node, argv: []const []const u8) ![16]u8 {
    const name = getArg(argv, "--journal") orelse return error.MissingJournal;
    return node.journalIdByName(name) orelse error.UnknownJournal;
}

// -- wire client -----------------------------------------------------------

/// A wire client against the serving node of `dir_path`: dials `listen`
/// from the local config, hello with this member's own key (the node
/// recognizes itself and admits the operator channel).
fn wireClient(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8) !net.client.Client {
    var cfg = try loadConfig(gpa, io, dir_path, null);
    defer cfg.deinit();
    const listen = cfg.listen orelse return error.NoListenAddress;
    const data_dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer data_dir.close(io);
    const identity = try net.client.memberIdentity(gpa, io, data_dir);
    return net.client.Client.connect(
        gpa,
        io,
        listen,
        identity.member_id,
        identity.public_key,
        @as([32]u8, @splat(0)),
        "",
    );
}

fn wireHello(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8) !struct {
    client: net.client.Client,
    ack: net.message.HelloAck,
} {
    var client = try wireClient(gpa, io, dir_path);
    errdefer client.deinit();
    const ack = try client.helloAck();
    if (!ack.admitted) return error.NotAdmitted;
    return .{ .client = client, .ack = ack };
}

// -- init ------------------------------------------------------------------

fn cmdInit(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const dir = getArg(argv, "--dir") orelse return error.MissingDir;
    const first_journal = getArg(argv, "--journal");

    var cfg = try loadConfig(gpa, io, dir, getArg(argv, "--config"));
    defer cfg.deinit();

    // Create the data directory if needed; the genesis validation happens
    // inside journal.init before anything is written (G6).
    std.Io.Dir.cwd().createDir(io, dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    // `journal.init` owns the handle from here (it closes it on every
    // path); closing it here too would close a descriptor the allocator's own
    // file operations may already have recycled (bug
    // 2026-08-29-init-data-dir-double-close).
    const data_dir = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    try journal.init(gpa, io, data_dir, cfg.genesis.items, first_journal, &journal.wallClock);
}

// -- serve -----------------------------------------------------------------

fn cmdServe(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const dir = getArg(argv, "--dir") orelse return error.MissingDir;
    var cfg = try loadConfig(gpa, io, dir, getArg(argv, "--config"));
    defer cfg.deinit();
    const listen = cfg.listen orelse return error.NoListenAddress;

    // A serve-able directory needs a member key; a joiner's dir has one and
    // no chain. `init` is for founders; serve writes the key on its own.
    std.Io.Dir.cwd().createDir(io, dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var data_dir = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    const key_missing = blk: {
        const file = data_dir.openFile(io, "member.key", .{}) catch |err| switch (err) {
            error.FileNotFound => break :blk true,
            else => return err,
        };
        file.close(io);
        break :blk false;
    };
    if (key_missing) {
        const keypair = journal.signing.generatePair(io);
        try journal.writeMemberKey(gpa, io, data_dir, keypair);
    }

    const node = try journal.Node.open(gpa, io, data_dir, .{
        .fsync = cfg.fsync,
        .unslotted_max_bytes = cfg.unslotted_max_bytes,
        .replay_forward = true,
    });
    defer node.deinit();

    // The allowlist: [[peers]] public keys, hex -> bytes.
    var allowlist = std.ArrayListUnmanaged([32]u8).empty;
    defer allowlist.deinit(gpa);
    var seed_peers = std.ArrayListUnmanaged([]const u8).empty;
    defer seed_peers.deinit(gpa);
    var bad_peer: usize = 0;
    splitPeers(gpa, cfg.peers.items, &allowlist, &seed_peers, &bad_peer) catch |err| {
        const reason = switch (err) {
            error.InvalidPeerPublicKey => "public_key must be 64 hex characters",
            error.PeerEntryEmpty => "needs an address, a public_key, or both",
            else => return err,
        };
        var stderr_writer = std.Io.File.stderr().writerStreaming(io, &stderr_buf);
        try stderr_writer.interface.print(
            "coppiz: [[peers]] entry {d}: {s}\n",
            .{ bad_peer + 1, reason },
        );
        try stderr_writer.interface.flush();
        return err;
    };

    const tcp = net.transport.TcpTransport{ .allocator = gpa };
    const listener = try net.transport.tcpListen(gpa, io, listen);
    defer listener.close(io);
    const cluster_node = try coppiz.cluster.ClusterNode.init(gpa, io, node, .{
        .transport = tcp.transport(),
        .listener = listener,
        .address = listen,
        .allowlist = allowlist.items,
        .seed_peers = seed_peers.items,
    });
    defer cluster_node.deinit();

    try cluster_node.startChecked();
    // Blocks until the loop stops (a fatal error or `stop`), then cancels
    // the remaining tasks and returns.
    cluster_node.waitForStop();
    // So that whoever supervises the process starts it again.
    if (cluster_node.failed.load(.acquire)) return error.MemberFailed;
}

/// Splits the `[[peers]]` entries into the admission allowlist and the
/// addresses to dial at startup.
///
/// The two are not the same list. An entry may carry only a `public_key`:
/// that is how an admitter authorizes a newcomer it has no address for -
/// the newcomer dials in, and the admitter matches the key
/// ([RFC 0016](../../docs/rfcs/0016-allowlist-key-learning.md), PRD 0003
/// *Admission*). Seeding such an entry's empty address makes the loop dial
/// `""` forever (bug 2026-08-30-allowlist-only-peer-dialed-forever), so
/// only an entry that names an address becomes a seed.
///
/// An entry with neither is a `[[peers]]` header the operator left empty;
/// it authorizes nobody and dials nothing, so it is refused rather than
/// ignored. On any refusal `bad` names the offending entry's index.
fn splitPeers(
    gpa: std.mem.Allocator,
    peers: []const config.Peer,
    allowlist: *std.ArrayListUnmanaged([32]u8),
    seeds: *std.ArrayListUnmanaged([]const u8),
    bad: *usize,
) error{ OutOfMemory, InvalidPeerPublicKey, PeerEntryEmpty }!void {
    for (peers, 0..) |peer, i| {
        bad.* = i;
        if (peer.address.len == 0 and peer.public_key == null) return error.PeerEntryEmpty;
        if (peer.public_key) |hex| {
            // A key that does not parse must not be dropped: the peer would
            // still be dialed as a seed and then refused at hello, with the
            // allowlist silently one entry short and nothing said about it
            // (bug 2026-08-28-cmdserve-silent-allowlist-drop).
            const key = hexKeyToBytes(hex) orelse return error.InvalidPeerPublicKey;
            try allowlist.append(gpa, key);
        }
        if (peer.address.len > 0) try seeds.append(gpa, peer.address);
    }
}

fn hexKeyToBytes(text: []const u8) ?[32]u8 {
    if (text.len != 64) return null;
    var out: [32]u8 = undefined;
    for (0..32) |i| {
        const hi = hexNibble(text[i * 2]) orelse return null;
        const lo = hexNibble(text[i * 2 + 1]) orelse return null;
        out[i] = (hi << 4) | lo;
    }
    return out;
}

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

const crypto = std.crypto;

// -- append ----------------------------------------------------------------

fn cmdAppend(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const dir = getArg(argv, "--dir") orelse return error.MissingDir;
    const payload = if (getArg(argv, "--payload")) |p|
        p
    else if (getArg(argv, "--payload-file")) |path|
        try readFile(gpa, io, path)
    else
        return error.MissingPayload;
    defer if (getArg(argv, "--payload") == null) gpa.free(payload);
    const ttl: u64 = if (getArg(argv, "--ttl")) |t|
        std.fmt.parseInt(u64, t, 10) catch return error.BadTtl
    else
        0;
    const name = getArg(argv, "--journal") orelse return error.MissingJournal;

    // Drain the input before taking the CLI lock. The producer may itself
    // need to read this directory before it can finish writing to the pipe.
    const guard = try cliLock(io, dir);
    defer guard.close(io);

    // Local when the node is not serving; over the wire otherwise.
    const node = openNode(gpa, io, dir) catch |err| switch (err) {
        error.AlreadyOpen => {
            try appendViaWire(gpa, io, dir, name, payload, ttl);
            return;
        },
        else => return err,
    };
    defer node.deinit();
    const jid = node.journalIdByName(name) orelse return error.UnknownJournal;
    const settings = node.journalSettings(jid) orelse return error.UnknownJournal;
    const enforce = settings.getEnum(schema.keyIndex("ttl.enforce").?);
    if (ttl != 0 and std.mem.eql(u8, enforce, "off")) return error.TtlDisabled;
    const id = try node.append(jid, payload, ttl);
    try writeAck(io, id);
    finish();
}

fn writeAck(io: std.Io, id: entry.Id) !void {
    var buf: [128]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &buf);
    try out.interface.print("{x}:{d}\n", .{ id.author, id.author_seq });
    try out.interface.flush();
}

// One local owner for the lifetime of the stream. Each ordinary frame is a
// normal append with its own durability barrier and immediately flushed ID.
// Never buffer an incomplete payload into the journal or retry a failed write.
fn cmdAppendBatch(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    // Only options, never their values, may change the stdout protocol.
    var dir_arg: ?[]const u8 = null;
    var journal_arg: ?[]const u8 = null;
    var file_arg: ?[]const u8 = null;
    var ready = false;
    var read_first = false;
    var prefix_mode = false;
    var checkpoint = false;
    var resume_file: ?[]const u8 = null;
    var last: [32]u8 = @splat(0);
    var group = false;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--ready") and !ready) {
            ready = true;
        } else if (std.mem.eql(u8, arg, "--read-first") and !read_first) {
            read_first = true;
        } else if (std.mem.eql(u8, arg, "--prefix") and !prefix_mode) {
            prefix_mode = true;
        } else if (std.mem.eql(u8, arg, "--checkpoint") and !checkpoint) {
            checkpoint = true;
        } else if (std.mem.eql(u8, arg, "--group") and !group) {
            group = true;
        } else {
            const dest = if (std.mem.eql(u8, arg, "--dir"))
                &dir_arg
            else if (std.mem.eql(u8, arg, "--journal"))
                &journal_arg
            else if (std.mem.eql(u8, arg, "--payload-file"))
                &file_arg
            else if (std.mem.eql(u8, arg, "--resume-file"))
                &resume_file
            else
                return error.BadBatchArguments;
            i += 1;
            if (i == argv.len or dest.* != null) return error.BadBatchArguments;
            dest.* = argv[i];
        }
    }
    if (read_first and !ready) return error.BadBatchArguments;
    if (checkpoint and !read_first) return error.BadBatchArguments;
    if (!checkpoint and resume_file != null) return error.BadBatchArguments;
    const dir = dir_arg orelse return error.MissingDir;
    const name = journal_arg orelse return error.MissingJournal;
    const path = file_arg orelse return error.MissingPayload;
    const stdin = std.mem.eql(u8, path, "-");
    const file = if (stdin) std.Io.File.stdin() else try std.Io.Dir.cwd().openFile(io, path, .{});
    defer if (!stdin) file.close(io);
    var input = file.readerStreaming(io, &stdin_buf);

    const guard = try cliLock(io, dir);
    defer guard.close(io);
    const node = try openBatchNode(gpa, io, dir, checkpoint, false);
    defer node.deinit();
    if (node.control.members.items.len != 1) return error.RequiresSingleMember;
    const leader = node.leader() orelse return error.NoLeader;
    if (!std.mem.eql(u8, &leader, &node.member_id)) return error.NotLeader;
    const jid = node.journalIdByName(name) orelse return error.UnknownJournal;
    const settings = node.journalSettings(jid) orelse return error.UnknownJournal;
    const max_bytes = settings.getU64(schema.keyIndex("journal.max_entry_bytes").?);
    if ((group or checkpoint) and node.store.fsync != .every) return error.RequiresEvery;
    if (prefix_mode) {
        try node.store.trackPrefix(node.control.journal_id);
        if (!checkpoint) try node.store.trackPrefix(jid);
    }
    if (ready) {
        if (!settings.getBool(schema.keyIndex("journal.allow_append").?))
            return error.JournalFrozen;
        // A checkpoint stream is verified while it is written, so the buffer
        // decides how much history precedes a refusal: that size is kept.
        const out_buf = if (checkpoint) stdout_buf[0..4096] else &stdout_buf;
        var out = std.Io.File.stdout().writerStreaming(io, out_buf);
        if (read_first) {
            var records = Records{
                .writer = &out.interface,
                .framed = true,
                .next = null,
                .remaining = std.math.maxInt(u64),
            };
            if (checkpoint) {
                if (node.epoch() != 1) return error.UnsupportedHistory;
                const js = node.journals.get(jid) orelse return error.UnknownJournal;
                // One set of threads for the suffix, gone before READY.
                var workers = coppiz.chain.Workers{ .allocator = gpa };
                defer workers.deinit();
                js.fold.workers = &workers;
                defer js.fold.workers = null;
                var tail = Tail{
                    .control = &node.control,
                    .fold = &js.fold,
                    .frames = &records,
                };
                try tail.start(node, resume_file);
                last = tail.last;
            } else {
                try node.streamRange(jid, null, true, true, &records, Records.emit);
            }
            // Every read frame contains at least a position, even for an
            // empty payload. Zero unambiguously ends the history.
            try out.interface.writeInt(u32, 0, .big);
        }
        try out.interface.writeAll("READY\n");
        try out.interface.flush();
    }
    var group_bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer group_bytes.deinit(gpa);
    while (true) {
        var prefix: [4]u8 = undefined;
        const n = try input.interface.readSliceShort(&prefix);
        if (n == 0) return finish();
        if (n != prefix.len) return error.TruncatedBatchHeader;
        const len = std.mem.readInt(u32, &prefix, .big);
        if (checkpoint and len == 0xfffffffd) {
            try Checkpoint.write(node, jid, last);
            continue;
        }
        if (group and len == 0xfffffffe) {
            try readGroup(gpa, io, &input.interface, &group_bytes, node, jid, max_bytes);
            if (checkpoint) last = forgetStreamEntries(node, jid);
            continue;
        }
        if (prefix_mode and len == std.math.maxInt(u32)) {
            try writePrefix(gpa, io, node, jid);
            continue;
        }
        if (len > max_bytes) return error.TooLarge;
        // Usually borrowed from the input buffer: nothing reads the stream
        // again before this append is done with it.
        const borrowed = len <= stdin_buf.len;
        const payload = (if (borrowed)
            input.interface.take(len)
        else
            input.interface.readAllocAll(gpa, len)) catch |err| switch (err) {
            error.EndOfStream => return error.TruncatedBatchPayload,
            else => return err,
        };
        defer if (!borrowed) gpa.free(payload);
        const id = try node.append(jid, payload, 0);
        if (checkpoint) last = forgetStreamEntries(node, jid);
        try writeAck(io, id);
    }
}

/// The group being committed. The payload bytes grow to the largest group so
/// far instead of being static too: a static area of the full 16 MiB would be
/// backed by a 2 MiB huge page that every command has to zero.
const Group = struct {
    const max_bytes = 16 * 1024 * 1024;
    var lens: [1024]u32 = undefined;
    var payloads: [1024][]const u8 = undefined;
    var ids: [1024]entry.Id = undefined;
};

fn readGroup(
    gpa: std.mem.Allocator,
    io: std.Io,
    input: *std.Io.Reader,
    bytes: *std.ArrayListUnmanaged(u8),
    node: *journal.Node,
    jid: [16]u8,
    max_bytes: u64,
) !void {
    const count = try input.takeInt(u32, .big);
    if (count == 0 or count > Group.payloads.len) return error.BadGroup;
    // Reuse the last group's memory, but do not sit on an unusually big one.
    if (bytes.capacity > 1024 * 1024) bytes.clearAndFree(gpa) else bytes.clearRetainingCapacity();
    for (Group.lens[0..count]) |*len| {
        len.* = try input.takeInt(u32, .big);
        if (len.* > max_bytes or len.* > Group.max_bytes - bytes.items.len) return error.TooLarge;
        try input.readSliceAll(try bytes.addManyAsSlice(gpa, len.*));
    }
    var rest: []const u8 = bytes.items;
    for (Group.payloads[0..count], Group.lens[0..count]) |*payload, len| {
        payload.* = rest[0..len];
        rest = rest[len..];
    }
    const ids = Group.ids[0..count];
    try node.appendGroup(jid, Group.payloads[0..count], ids);
    // The whole group became durable at once, so its IDs leave in one write.
    // Every ID names this member, so its hex is formatted once.
    var author: [33]u8 = undefined;
    _ = try std.fmt.bufPrint(&author, "{x}:", .{node.member_id});
    const longest = author.len + "18446744073709551615\n".len;
    comptime std.debug.assert(stdout_buf.len >= Group.ids.len * longest);
    var out = std.Io.File.stdout().writerStreaming(io, &stdout_buf);
    for (ids) |id| {
        try out.interface.writeAll(&author);
        try out.interface.printInt(id.author_seq, 10, .lower, .{});
        try out.interface.writeByte('\n');
    }
    try out.interface.flush();
}

const Part = journal.store.PrefixSegment;
const Checkpoint = struct {
    version: u8 = 1,
    journal_id: [16]u8,
    control: [32]u8,
    archive: [32]u8,
    part: Part,
    through: slot.Position,
    timestamp: u64,
    slot_hash: [32]u8,
    entry_hash: [32]u8,

    fn write(node: *journal.Node, jid: [16]u8, last: [32]u8) !void {
        const data = &node.journals.get(jid).?.fold;
        const parts = try node.store.capturePrefix(jid);
        defer node.allocator.free(parts);
        if (parts.len != 1) return error.BadCheckpoint;
        const saved = Checkpoint{
            .journal_id = jid,
            .control = node.store.control_digest,
            .archive = node.store.archive,
            .part = parts[0],
            .through = data.head orelse .{ .epoch = 0, .seq = 0 },
            .timestamp = data.last_slot_ts_ms,
            .slot_hash = data.head_slot_hash,
            .entry_hash = last,
        };
        var message: [3960]u8 = undefined;
        var writer = std.Io.Writer.fixed(&message);
        try writer.print("CHECKPOINT {f} ", .{saved.through});
        try std.json.Stringify.value(saved, .{}, &writer);
        const sig = try (try node.key()).sign(writer.buffered());
        var buf: [4096]u8 = undefined;
        var out = std.Io.File.stdout().writerStreaming(node.io, &buf);
        try out.interface.print("{s} {x}\n", .{ writer.buffered(), sig.toBytes() });
        try out.interface.flush();
    }

    fn read(node: *journal.Node, jid: [16]u8, path: []const u8) !Checkpoint {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(
            node.io,
            path,
            node.allocator,
            .limited(4096),
        );
        defer node.allocator.free(bytes);
        const line = std.mem.trimEnd(u8, bytes, "\r\n");
        const split = std.mem.lastIndexOfScalar(u8, line, ' ') orelse return error.BadCheckpoint;
        const msg = line[0..split];
        if (line.len - split != 129) return error.BadCheckpoint;
        var sig: [64]u8 = undefined;
        _ = try std.fmt.hexToBytes(&sig, line[split + 1 ..]);
        const signature = std.crypto.sign.Ed25519.Signature.fromBytes(sig);
        try signature.verify(msg, node.keypair.public_key);
        var fields = std.mem.splitScalar(u8, msg, ' ');
        if (!std.mem.eql(u8, fields.next().?, "CHECKPOINT")) return error.BadCheckpoint;
        const pos = fields.next() orelse return error.BadCheckpoint;
        const parsed = try std.json.parseFromSlice(Checkpoint, node.allocator, fields.rest(), .{});
        defer parsed.deinit();
        const saved = parsed.value;
        var buf: [64]u8 = undefined;
        const expected = try std.fmt.bufPrint(&buf, "{f}", .{saved.through});
        if (saved.version != 1 or !std.mem.eql(u8, pos, expected) or
            !std.mem.eql(u8, &saved.journal_id, &jid) or
            !std.mem.eql(u8, &saved.control, &node.store.control_digest))
            return error.BadCheckpoint;
        return saved;
    }
};

const Tail = struct {
    control: *const coppiz.chain.FoldState,
    fold: *coppiz.chain.FoldState,
    frames: *Records,
    last: [32]u8 = @splat(0),

    fn start(self: *Tail, node: *journal.Node, path: ?[]const u8) !void {
        const jid = self.fold.journal_id;
        var part: ?Part = null;
        var archive: [32]u8 = @splat(0);
        if (path) |file| {
            const saved = try Checkpoint.read(node, jid, file);
            part = saved.part;
            archive = saved.archive;
            self.last = saved.entry_hash;
            if (saved.through.seq != 0) {
                self.fold.head = saved.through;
                self.fold.head_slot_hash = saved.slot_hash;
                self.fold.last_slot_ts_ms = saved.timestamp;
                try self.fold.authors.put(node.member_id, .{ .last_seq = saved.through.seq });
            }
        }
        try node.store.streamTail(jid, node.group_hash, part, archive, self);
    }

    pub fn consume(self: *Tail, bytes: []const u8) !void {
        var rest = bytes;
        if (rest.len == 0) return;
        // Slot-only records are shorter, but the first one ends the stream.
        const shortest = 8 + slot.encoded_len + entry.header_len;
        const window = @min(1024, 1 + bytes.len / shortest);
        const records = try self.fold.allocator.alloc(journal.store.StreamRecord, window);
        defer self.fold.allocator.free(records);
        while (rest.len != 0) {
            var n: usize = 0;
            while (n < records.len and rest.len != 0) : (n += 1) {
                const r = Part.decode(rest) catch |err| return refusal(records[0..n], err);
                const en = r.entry orelse
                    return refusal(records[0..n], error.UnsupportedHistory);
                if (en.kind != .data or en.ttl_ms != 0 or en.payload_omitted or
                    r.slot.epoch != 1 or en.author_seq != r.slot.seq or
                    !std.mem.eql(u8, &en.author, &self.control.members.items[0].id))
                    return refusal(records[0..n], error.UnsupportedHistory);
                records[n] = r;
                rest = rest[r.next_offset..];
            }
            // Checks every entry's hash, along with everything else.
            self.fold.applyBatch(self.control, records[0..n], .prefix) catch |err|
                return refusal(records[0..n], err);
            for (records[0..n]) |*r| try self.frames.emit(&r.slot, &r.entry.?);
            self.last = records[n - 1].slot.entry_hash;
            self.fold.entries.clearRetainingCapacity();
        }
    }
};

/// A changed entry anywhere in the window outranks any other refusal in it.
fn refusal(records: []const journal.store.StreamRecord, err: anyerror) anyerror {
    for (records) |*r| {
        if (!std.mem.eql(u8, &r.slot.entry_hash, &entry.entryHash(&r.entry.?)))
            return error.Corrupt;
    }
    return err;
}

fn forgetStreamEntries(node: *journal.Node, jid: [16]u8) [32]u8 {
    const fold = &node.journals.get(jid).?.fold;
    const last = fold.entries.get(.{
        .author = node.member_id,
        .author_seq = fold.head.?.seq,
    }).?.entry_hash;
    fold.entries.clearRetainingCapacity();
    return last;
}

const Boundary = struct {
    id: [16]u8,
    hash: [32]u8,
    parts: []const Part,

    fn capture(node: *journal.Node, fold: *const coppiz.chain.FoldState) !Boundary {
        return .{
            .id = fold.journal_id,
            .hash = fold.head_slot_hash,
            .parts = try node.store.capturePrefix(fold.journal_id),
        };
    }
};

const Prefix = struct {
    control: Boundary,
    data: Boundary,
    through: slot.Position,
    archive: ?journal.store.Archive = null,
};

fn writePrefix(gpa: std.mem.Allocator, io: std.Io, node: *journal.Node, jid: [16]u8) !void {
    const data = try Boundary.capture(node, &node.journals.get(jid).?.fold);
    defer gpa.free(data.parts);
    const control = try Boundary.capture(node, &node.control);
    defer gpa.free(control.parts);
    const token = Prefix{
        .control = control,
        .data = data,
        .archive = if (node.store.streaming) .{
            .group = node.group_hash,
            .digest = node.store.archive,
        } else null,
        .through = node.head(jid) orelse .{ .epoch = 0, .seq = 0 },
    };
    var buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &buf);
    try out.interface.print("PREFIX {f} ", .{token.through});
    try std.json.Stringify.value(token, .{ .emit_null_optional_fields = false }, &out.interface);
    try out.interface.writeByte('\n');
    try out.interface.flush();
}

const PrefixReader = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,

    // Replay from read-only files. Store.open would contend for LOCK and
    // its torn-tail recovery must never run against a live writer.
    // A prefix of one segment stays in `kept`, so that printing it needs no
    // second read. More than one would be more than one segment of memory.
    fn replay(
        self: PrefixReader,
        boundary: Boundary,
        control: ?*const coppiz.chain.FoldState,
        kept: *?[]u8,
    ) !coppiz.chain.FoldState {
        var fold = try coppiz.chain.FoldState.init(self.allocator, control == null, boundary.id);
        errdefer fold.deinit();
        if (boundary.parts.len == 0) return error.BadPrefix;
        var previous: u64 = 0;
        for (boundary.parts) |part| {
            if (part.ordinal <= previous) return error.BadPrefix;
            previous = part.ordinal;
            const bytes = try part.read(self.allocator, self.io, self.dir, boundary.id);
            defer if (kept.* == null) self.allocator.free(bytes);
            if (control) |cluster| {
                try fold.replayData(cluster, Part.records(bytes), .prefix);
                if (boundary.parts.len == 1) kept.* = bytes;
                continue;
            }
            var records = Part.records(bytes);
            while (records.len != 0) {
                const rec = try Part.decode(records);
                records = records[rec.next_offset..];
                const e = rec.entry orelse return error.Corrupt;
                if (!std.mem.eql(u8, &rec.slot.entry_hash, &entry.entryHash(&e)))
                    return error.Corrupt;
                try fold.applyControl(&rec.slot, &e);
            }
        }
        if (!std.mem.eql(u8, &fold.head_slot_hash, &boundary.hash)) return error.BadPrefix;
        return fold;
    }

    // The final fold determines which entries have been removed. Check
    // each byte range read again before emitting its framed history.
    fn emit(
        self: PrefixReader,
        boundary: Boundary,
        fold: *const coppiz.chain.FoldState,
        out: *std.Io.Writer,
        kept: ?[]const u8,
    ) !void {
        var frames = Records{
            .writer = out,
            .framed = true,
            .next = null,
            .remaining = std.math.maxInt(u64),
        };
        for (boundary.parts) |part| {
            const bytes = kept orelse
                try part.read(self.allocator, self.io, self.dir, boundary.id);
            defer if (kept == null) self.allocator.free(bytes);
            var records = Part.records(bytes);
            while (records.len != 0) {
                const rec = try Part.decode(records);
                records = records[rec.next_offset..];
                const e = rec.entry orelse continue;
                const info = fold.entries.get(e.id()) orelse return error.BadPrefix;
                if (!info.removed) try frames.emit(&rec.slot, &e);
            }
        }
    }
};

fn cmdVerifyPrefix(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const dir = getArg(argv, "--dir") orelse return error.MissingDir;
    const name = getArg(argv, "--journal") orelse return error.MissingJournal;
    const path = getArg(argv, "--token-file") orelse return error.MissingToken;
    const line = try readFile(gpa, io, path);
    defer gpa.free(line);
    var fields = std.mem.splitScalar(u8, line, ' ');
    if (!std.mem.eql(u8, fields.next().?, "PREFIX")) return error.BadPrefix;
    const pos = fields.next() orelse return error.BadPrefix;
    const parsed = try std.json.parseFromSlice(Prefix, gpa, fields.rest(), .{});
    defer parsed.deinit();
    const token = parsed.value;
    var buf: [64]u8 = undefined;
    const expected = try std.fmt.bufPrint(&buf, "{f}", .{token.through});
    if (!std.mem.eql(u8, pos, expected)) return error.BadPrefix;
    const reader = PrefixReader{
        .allocator = gpa,
        .io = io,
        .dir = try std.Io.Dir.cwd().openDir(io, dir, .{}),
    };
    defer reader.dir.close(io);
    var kept: ?[]u8 = null;
    defer if (kept) |bytes| gpa.free(bytes);
    var control = try reader.replay(token.control, null, &kept);
    defer control.deinit();
    if (control.members.items.len != 1 or control.epoch == null) return error.BadPrefix;
    const meta = control.journals.get(token.data.id) orelse return error.UnknownJournal;
    if (!std.mem.eql(u8, meta.name, name)) return error.UnknownJournal;
    // An archive is printed while it is verified, a plain prefix afterwards.
    const buffer = if (token.archive != null) stdout_buf[0..unsettled_buf_len] else &stdout_buf;
    var out = std.Io.File.stdout().writerStreaming(io, buffer);
    if (token.archive) |archive| {
        if (token.data.parts.len != 1 or control.epoch.?.number != 1) return error.BadPrefix;
        var fold = try coppiz.chain.FoldState.init(gpa, false, token.data.id);
        defer fold.deinit();
        var workers = coppiz.chain.Workers{ .allocator = gpa };
        defer workers.deinit();
        fold.workers = &workers;
        var frames = Records{
            .writer = &out.interface,
            .framed = true,
            .next = null,
            .remaining = std.math.maxInt(u64),
        };
        var tail = Tail{ .control = &control, .fold = &fold, .frames = &frames };
        try archive.audit(gpa, io, reader.dir, token.data.id, token.data.parts[0], &tail);
        if (!std.mem.eql(u8, &fold.head_slot_hash, &token.data.hash)) return error.BadPrefix;
        const end = fold.head orelse slot.Position{ .epoch = 0, .seq = 0 };
        if (end.order(token.through) != .eq) return error.BadPrefix;
    } else {
        var data = try reader.replay(token.data, &control, &kept);
        defer data.deinit();
        const end = data.head orelse slot.Position{ .epoch = 0, .seq = 0 };
        if (end.order(token.through) != .eq) return error.BadPrefix;
        try reader.emit(token.data, &data, &out.interface, kept);
    }
    try out.interface.writeInt(u32, 0, .big);
    try out.interface.print("VERIFIED {f}\n", .{token.through});
    try out.interface.flush();
}

fn appendViaWire(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    name: []const u8,
    payload: []const u8,
    ttl: u64,
) !void {
    var session = try wireHello(gpa, io, dir);
    defer session.client.deinit();
    const reply = try session.client.appendChecked(name, payload, ttl);
    if (reply.refusal.len > 0) {
        var stderr_writer = std.Io.File.stderr().writerStreaming(io, &stderr_buf);
        try stderr_writer.interface.print("coppiz: {s}\n", .{reply.refusal});
        try stderr_writer.interface.flush();
        return error.Refused;
    }
    try writeAck(io, reply.id);
}

// -- read / head -----------------------------------------------------------

fn cmdRead(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8, follow: bool) !void {
    const dir = getArg(argv, "--dir") orelse return error.MissingDir;
    const from: ?slot.Position = if (getArg(argv, "--from")) |pos| blk: {
        var parts = std.mem.splitScalar(u8, pos, ':');
        const epoch_text = parts.next() orelse return error.BadPosition;
        const seq_text = parts.next() orelse return error.BadPosition;
        break :blk slot.Position{
            .epoch = std.fmt.parseInt(u64, epoch_text, 10) catch return error.BadPosition,
            .seq = std.fmt.parseInt(u64, seq_text, 10) catch return error.BadPosition,
        };
    } else null;
    const include_stale = hasFlag(argv, "--include-stale");
    const include_expired = hasFlag(argv, "--include-expired");
    const name = getArg(argv, "--journal") orelse return error.MissingJournal;

    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buf);
    var records = Records{
        .writer = &stdout_writer.interface,
        .framed = hasFlag(argv, "--length-prefixed"),
        .next = from,
        .remaining = if (getArg(argv, "--limit")) |n|
            try std.fmt.parseInt(u64, n, 10)
        else
            std.math.maxInt(u64),
    };
    var kept: ?journal.Parked = if (follow) try .init(gpa, io, dir) else null;
    defer if (kept) |*parked| parked.deinit();
    const keep = if (kept) |*parked| parked else null;
    while (records.remaining != 0) {
        records.scan(gpa, io, dir, name, include_stale, include_expired, keep) catch |err| {
            if (err != error.LimitReached) return err;
        };
        try records.writer.flush();
        if (!follow or records.remaining == 0) return;
        try std.Io.sleep(io, .fromMilliseconds(100), .awake);
    }
}

/// How much of it to use while records are printed before all of them are
/// verified or received. A refusal drops what is still buffered, so this size
/// is part of what such a command prints.
const unsettled_buf_len = 4096;

const Records = struct {
    writer: *std.Io.Writer,
    framed: bool,
    next: ?slot.Position,
    remaining: u64,

    fn scan(
        self: *Records,
        gpa: std.mem.Allocator,
        io: std.Io,
        dir: []const u8,
        name: []const u8,
        stale: bool,
        expired: bool,
        keep: ?*journal.Parked,
    ) !void {
        const guard = try cliLock(io, dir);
        defer guard.close(io);
        // Started without a stdout, the lock file has its descriptor and gets
        // what a small buffer pushes out. Leave that as it always was.
        const no_stdout = guard.handle == std.Io.File.stdout().handle;
        if (keep) |parked| switch (parked.wake()) {
            .idle => return,
            .ready => {
                const node = parked.node.?;
                try node.streamRange(parked.journal_id, self.next, stale, expired, self, emit);
                return parked.release();
            },
            .gone => if (!no_stdout) parked.note(),
        };
        // `follow` keeps the node, and entries that expire may still arrive.
        const node = openBatchNode(gpa, io, dir, false, keep != null) catch |err| switch (err) {
            error.AlreadyOpen => {
                if (keep) |parked| parked.taken = true;
                self.writer.buffer = stdout_buf[0..unsettled_buf_len];
                var session = try wireHello(gpa, io, dir);
                defer session.client.deinit();
                return session.client.read(name, self.next, stale, expired, self, emit);
            },
            else => return err,
        };
        var kept = false;
        defer if (!kept) node.deinit();
        self.writer.buffer = stdout_buf[0..if (no_stdout) unsettled_buf_len else stdout_buf.len];
        const jid = node.journalIdByName(name) orelse return error.UnknownJournal;
        try node.streamRange(jid, self.next, stale, expired, self, emit);
        if (keep) |parked| kept = parked.keep(node, jid);
    }

    /// The longest head of a record: position, id and kind.
    const max_head = (20 + 1 + 20 + 1) + (32 + 1 + 20 + 1) + (14 + 1);

    fn emit(self: *Records, sl: *const slot.Slot, en: ?*const entry.Entry) anyerror!void {
        var head: [max_head]u8 = undefined;
        var n = std.fmt.printInt(&head, sl.epoch, 10, .lower, .{});
        head[n] = ':';
        n += 1;
        n += std.fmt.printInt(head[n..], sl.seq, 10, .lower, .{});
        head[n] = ' ';
        n += 1;
        const payload = if (en) |e| blk: {
            head[n..][0..32].* = std.fmt.bytesToHex(e.author, .lower);
            n += 32;
            head[n] = ':';
            n += 1;
            n += std.fmt.printInt(head[n..], e.author_seq, 10, .lower, .{});
            head[n] = ' ';
            n += 1;
            const kind = e.kind.name();
            @memcpy(head[n..][0..kind.len], kind);
            n += kind.len;
            head[n] = ' ';
            n += 1;
            break :blk e.payload;
        } else "(removed)";
        // How the output is split into calls decides how much of it is
        // already out when a later record is refused. Keep these four.
        if (self.framed) {
            const len = std.math.cast(u32, n + payload.len) orelse
                return error.RecordTooLarge;
            try self.writer.writeInt(u32, len, .big);
        }
        try self.writer.writeAll(head[0..n]);
        try self.writer.writeAll(payload);
        if (!self.framed) try self.writer.writeByte('\n');
        self.next = .{ .epoch = sl.epoch, .seq = sl.seq +| 1 };
        self.remaining -= 1;
        if (self.remaining == 0) return error.LimitReached;
    }
};

fn cmdMarkStale(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const dir = getArg(argv, "--dir") orelse return error.MissingDir;
    const name = getArg(argv, "--journal") orelse return error.MissingJournal;
    const id = getArg(argv, "--id") orelse return error.MissingId;
    if (id.len < 34 or id[32] != ':') return error.BadId;
    const target = entry.Id{
        .author = parseHexId(id[0..32]) orelse return error.BadId,
        .author_seq = std.fmt.parseInt(u64, id[33..], 10) catch return error.BadId,
    };
    const node = openBatchNode(gpa, io, dir, false, true) catch |err| switch (err) {
        error.AlreadyOpen => {
            var session = try wireHello(gpa, io, dir);
            defer session.client.deinit();
            const ack = try session.client.markStale(name, target);
            if (ack.refusal.len != 0) {
                std.debug.print("coppiz: {s}\n", .{ack.refusal});
                return error.Refused;
            }
            return;
        },
        else => return err,
    };
    defer node.deinit();
    const jid = node.journalIdByName(name) orelse return error.UnknownJournal;
    try node.markStale(jid, target);
    finish();
}

fn cmdHead(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const dir = getArg(argv, "--dir") orelse return error.MissingDir;
    const name = getArg(argv, "--journal") orelse return error.MissingJournal;

    const node = openNode(gpa, io, dir) catch |err| switch (err) {
        error.AlreadyOpen => {
            try headViaWire(gpa, io, dir, name);
            return;
        },
        else => return err,
    };
    defer node.deinit();
    const jid = node.journalIdByName(name) orelse return error.UnknownJournal;
    const head = node.head(jid) orelse return error.EmptyJournal;
    var buf: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{f}\n", .{head});
    var out_writer = std.Io.File.stdout().writerStreaming(io, &stderr_buf);
    try out_writer.interface.writeAll(text);
    try out_writer.interface.flush();
    finish();
}

fn headViaWire(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) !void {
    var session = try wireHello(gpa, io, dir);
    defer session.client.deinit();
    const Head = struct { pos: ?slot.Position = null };
    var head = Head{};
    try session.client.read(name, null, false, false, &head, struct {
        fn cb(h: *Head, sl: *const slot.Slot, _: ?*const entry.Entry) anyerror!void {
            h.pos = sl.position();
        }
    }.cb);
    const pos = head.pos orelse return error.EmptyJournal;
    var buf: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{f}\n", .{pos});
    var out_writer = std.Io.File.stdout().writerStreaming(io, &stderr_buf);
    try out_writer.interface.writeAll(text);
    try out_writer.interface.flush();
}

// -- status ----------------------------------------------------------------

fn cmdStatus(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const dir = getArg(argv, "--dir") orelse return error.MissingDir;
    if (!hasFlag(argv, "--served")) {
        const local = openNode(gpa, io, dir) catch |err| switch (err) {
            error.AlreadyOpen => null,
            else => return err,
        };
        if (local) |node| {
            defer node.deinit();
            const epoch = node.control.epoch orelse return error.NoEpoch;
            var out = std.Io.File.stdout().writerStreaming(io, &stderr_buf);
            try out.interface.print("epoch {d}\nleader {x}\n", .{ epoch.number, epoch.leader });
            try out.interface.flush();
            return finish();
        }
    }
    var session = try wireHello(gpa, io, dir);
    defer session.client.deinit();
    const ack = session.ack;
    var buf: [256]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "epoch {d}\nleader {x}\n", .{ ack.epoch, ack.leader });
    var out_writer = std.Io.File.stdout().writerStreaming(io, &stderr_buf);
    try out_writer.interface.writeAll(text);
    try out_writer.interface.flush();
}

// -- members ---------------------------------------------------------------

/// `members` — one line per member of the control fold, in fold order
/// (seniority): id, join slot, advertised address, and a `leader` marker.
/// Local when the node is not serving; over the wire otherwise (OQ 47).
fn cmdMembers(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const dir = getArg(argv, "--dir") orelse return error.MissingDir;
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buf);
    const writer = &stdout_writer.interface;

    const node = openNode(gpa, io, dir) catch |err| switch (err) {
        error.AlreadyOpen => {
            try membersViaWire(gpa, io, dir, writer);
            try writer.flush();
            return;
        },
        else => return err,
    };
    defer node.deinit();
    const leader_id: [16]u8 = if (node.control.epoch) |e| e.leader else @as([16]u8, @splat(0));
    for (node.control.members.items) |m| {
        try printMember(writer, m.id, m.seniority, m.address, leader_id);
    }
    try writer.flush();
    finish();
}

fn membersViaWire(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    writer: *std.Io.Writer,
) !void {
    var session = try wireHello(gpa, io, dir);
    defer session.client.deinit();
    const page = try session.client.members();
    for (page.members) |m| {
        try printMember(writer, m.id, m.seniority, m.address, page.leader);
    }
}

fn printMember(
    w: *std.Io.Writer,
    id: [16]u8,
    seniority: slot.Position,
    address: []const u8,
    leader_id: [16]u8,
) !void {
    const shown: []const u8 = if (address.len > 0) address else "-";
    try w.print("{x} {f} {s}", .{ id, seniority, shown });
    if (std.mem.eql(u8, &id, &leader_id)) try w.writeAll(" leader");
    try w.writeByte('\n');
}

// -- doctor ------------------------------------------------------------------

const Doctor = struct {
    writer: *std.Io.Writer,
    failed: bool = false,

    fn ok(self: *Doctor, comptime fmt: []const u8, args: anytype) !void {
        try self.writer.print("ok   " ++ fmt ++ "\n", args);
    }

    fn warn(self: *Doctor, comptime fmt: []const u8, args: anytype) !void {
        try self.writer.print("warn " ++ fmt ++ "\n", args);
    }

    fn fail(self: *Doctor, comptime fmt: []const u8, args: anytype) !void {
        self.failed = true;
        try self.writer.print("FAIL " ++ fmt ++ "\n", args);
    }
};

/// `doctor` — diagnoses a data directory (PRD 0005 *Failure modes*): the
/// config, the member key, the lock, and the chain. A locked directory is
/// a finding, not an error: the serving node is probed over the wire
/// instead. Opening the chain replays the unslotted queue, exactly as
/// `read` does. Exits nonzero when any check fails; warnings do not.
fn cmdDoctor(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const dir = getArg(argv, "--dir") orelse return error.MissingDir;
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buf);
    var doc = Doctor{ .writer = &stdout_writer.interface };
    defer stdout_writer.interface.flush() catch {};

    // Node.open takes ownership of the handle (the store closes it), so no
    // defer close here — a doctor process exits right after anyway.
    const data_dir = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch |err| {
        try doc.fail("data dir {s}: {s}", .{ dir, @errorName(err) });
        return error.DoctorFailed;
    };
    try doc.ok("data dir {s}", .{dir});

    var cfg = config.Config{ .allocator = gpa };
    defer cfg.deinit();
    const toml: ?std.Io.File = data_dir.openFile(io, "coppiz.toml", .{}) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (toml) |file| {
        defer file.close(io);
        config.loadOpened(gpa, io, file, &cfg) catch |err| {
            try doc.fail("config: coppiz.toml does not parse ({s})", .{@errorName(err)});
            cfg.deinit();
            cfg = .{ .allocator = gpa };
        };
    }
    if (!doc.failed) {
        if (toml != null) {
            try doc.ok("config: coppiz.toml parses", .{});
        } else {
            try doc.ok("config: no coppiz.toml, defaults in force", .{});
        }
    }

    if (!try fileExists(io, data_dir, "member.key")) {
        try doc.fail("member key: missing (run `coppiz init` or `coppiz serve`)", .{});
        return error.DoctorFailed;
    }
    try doc.ok("member key: present", .{});

    const node = journal.Node.open(gpa, io, data_dir, .{
        .keep_entries = false,
    }) catch |err| switch (err) {
        error.AlreadyOpen => {
            try doc.ok("lock: held by a serving node", .{});
            if (cfg.listen) |l| {
                if (wireHello(gpa, io, dir)) |s| {
                    var session = s;
                    defer session.client.deinit();
                    try doc.ok(
                        "wire: hello answered on {s}, epoch {d}",
                        .{ l, session.ack.epoch },
                    );
                } else |werr| {
                    try doc.fail("wire: {s} dialing {s}", .{ @errorName(werr), l });
                }
            } else {
                try doc.fail("listen: unset, so the serving node cannot be reached", .{});
            }
            if (doc.failed) return error.DoctorFailed;
            return;
        },
        else => {
            try doc.fail("chain: {s}", .{@errorName(err)});
            return error.DoctorFailed;
        },
    };
    defer node.deinit();

    const epoch_num: u64 = if (node.control.epoch) |e| e.number else 0;
    try doc.ok("chain: epoch {d}, {d} member(s), {d} journal(s)", .{
        epoch_num,
        node.control.memberCount(),
        node.control.journals.count(),
    });
    var it = node.control.journals.iterator();
    while (it.next()) |kv| {
        if (node.head(kv.key_ptr.*)) |h| {
            try doc.ok("journal {s}: head {f}", .{ kv.value_ptr.name, h });
        } else {
            try doc.warn("journal {s}: empty", .{kv.value_ptr.name});
        }
    }
    try checkGenesisDrift(&doc, &cfg, node);
    // Reaching here means `Node.open` took the lock, so nothing is serving
    // this directory. At size 1 that is ordinary - local appends work and
    // there is nobody to replicate to. With peers in the chain it is the
    // PRD 0005 failure mode "host never calls run()/tick()": nothing
    // replicates, the failure detector never runs, and no error says so
    // anywhere. Naming it is this command's job.
    if (node.control.memberCount() > 1) {
        try doc.warn(
            "cluster: {d} members and no node serving this directory - " ++
                "nothing replicates and no member is being watched",
            .{node.control.memberCount()},
        );
        if (cfg.listen == null) {
            try doc.warn(
                "listen: unset, so peers cannot reach this member even once it serves",
                .{},
            );
        }
    }
    if (cfg.listen) |l| {
        try doc.warn("listen {s} configured but no node is serving", .{l});
    }
    if (doc.failed) return error.DoctorFailed;
    stdout_writer.interface.flush() catch {};
    finish();
}

/// The `[genesis]` half of `doctor` (PRD 0004 *Bootstrap*): the founder's
/// local `[genesis]` table is read once, by `coppiz init`, and ignored from
/// then on. An operator who edits it afterwards gets no error and no effect,
/// so this compares each key it names against the folded chain and warns per
/// drifted key. It is a warning, not a failure: the chain is authoritative
/// and correct: the local file is merely stale.
fn checkGenesisDrift(doc: *Doctor, cfg: *const config.Config, node: *const journal.Node) !void {
    if (cfg.genesis.items.len == 0) return;
    // A directory with a key but no chain has not been through `init`, so
    // the table is still pending rather than stale.
    if (std.mem.eql(u8, &node.control.journal_id, &(@as([16]u8, @splat(0))))) {
        try doc.warn(
            "genesis: [genesis] names {d} key(s) but no chain exists yet",
            .{cfg.genesis.items.len},
        );
        return;
    }
    const folded = node.settings();
    var drifted: usize = 0;
    for (cfg.genesis.items) |change| {
        const in_chain = folded.get(change.key);
        if (change.value.eql(in_chain)) continue;
        drifted += 1;
        var local_buf: [512]u8 = undefined;
        var chain_buf: [512]u8 = undefined;
        var local_w = std.Io.Writer.fixed(&local_buf);
        var chain_w = std.Io.Writer.fixed(&chain_buf);
        // A value too long for the buffer is still worth naming, so the key
        // and the drift are reported either way.
        const local_text = if (coppiz.render.writeValue(&local_w, change.key, change.value))
            local_w.buffered()
        else |_|
            "(too long to show)";
        const chain_text = if (coppiz.render.writeValue(&chain_w, change.key, in_chain))
            chain_w.buffered()
        else |_|
            "(too long to show)";
        try doc.warn(
            "genesis: coppiz.toml says {s} = {s}, the chain has {s} (the chain wins)",
            .{ schema.keys[change.key].name, local_text, chain_text },
        );
    }
    if (drifted == 0) {
        try doc.ok(
            "genesis: [genesis] matches the chain on all {d} key(s)",
            .{cfg.genesis.items.len},
        );
    }
}

fn fileExists(io: std.Io, dir: std.Io.Dir, name: []const u8) !bool {
    const file = dir.openFile(io, name, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    file.close(io);
    return true;
}

// -- settings --------------------------------------------------------------

fn cmdSettings(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    if (argv.len < 1) return error.UnknownCommand;
    if (std.mem.eql(u8, argv[0], "schema")) {
        var out_buf: [4096]u8 = undefined;
        var stdout_writer = std.Io.File.stdout().writerStreaming(io, &out_buf);
        const writer = &stdout_writer.interface;
        try coppiz.render.render(writer);
        try stdout_writer.interface.flush();
        return;
    }
    if (std.mem.eql(u8, argv[0], "set")) return cmdSettingsSet(gpa, io, argv[1..]);
    return error.UnknownCommand;
}

/// `settings set` — a live settings change; the leader appends it (the
/// fold refuses what the mode freezes, PRD 0003 *Live reconfiguration*).
fn cmdSettingsSet(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const dir = getArg(argv, "--dir") orelse return error.MissingDir;
    const key_text = getArg(argv, "--key") orelse return error.MissingKey;
    const value_text = getArg(argv, "--value") orelse return error.MissingValue;
    const name = getArg(argv, "--journal") orelse "__cluster__";

    const key = schema.keyIndexRuntime(key_text) orelse return error.UnknownKey;
    const parsed = try config.parseValue(gpa, key, value_text);
    defer parsed.deinit(gpa);
    const change = [_]validate.Change{.{ .key = key, .value = parsed }};
    // Journal settings use the same scope and fold as the embedded API.
    // Cluster changes still require the live leader's handover logic.
    if (!std.mem.eql(u8, name, "__cluster__")) {
        const local = openNode(gpa, io, dir) catch |err| switch (err) {
            error.AlreadyOpen => null,
            else => return err,
        };
        if (local) |node| {
            defer node.deinit();
            const jid = node.journalIdByName(name) orelse return error.UnknownJournal;
            try node.changeSettings(jid, &change);
            return finish();
        }
    }
    const changes_len = settings_fold.changesLen(&change);
    const changes_buf = try gpa.alloc(u8, changes_len);
    defer gpa.free(changes_buf);
    try settings_fold.encodeChanges(&change, changes_buf);

    var session = try wireHello(gpa, io, dir);
    defer session.client.deinit();
    const reply = try session.client.settings(name, changes_buf);
    if (reply.refusal.len > 0) {
        var stderr_writer = std.Io.File.stderr().writerStreaming(io, &stderr_buf);
        try stderr_writer.interface.print("coppiz: {s}\n", .{reply.refusal});
        try stderr_writer.interface.flush();
        return error.Refused;
    }
}

// -- admit -----------------------------------------------------------------

/// `admit` — the offline half of `cluster.admission = prompt`: append the
/// `join` entry for a dial that was recorded in `pending.admit`. The node
/// must be stopped and this member must be the leader (the fold's join rule
/// admits any member, but slotting requires the leader).
fn cmdAdmit(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const dir = getArg(argv, "--dir") orelse return error.MissingDir;
    const target_hex = getArg(argv, "--member") orelse return error.MissingMember;
    const target = parseHexId(target_hex) orelse return error.BadMemberId;

    const data_dir = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    var node = try journal.Node.open(gpa, io, data_dir, .{ .keep_entries = false });
    defer node.deinit();
    if (!std.mem.eql(u8, &(node.leader() orelse return error.NotLeader), &node.member_id)) {
        return error.NotLeader;
    }

    const file = data_dir.openFile(io, "pending.admit", .{}) catch |err| switch (err) {
        error.FileNotFound => return error.NoPendingAdmissions,
        else => return err,
    };
    defer file.close(io);
    const len = try file.length(io);
    const text = try gpa.alloc(u8, @intCast(len));
    defer gpa.free(text);
    const n = try file.readPositionalAll(io, text, 0);
    if (n != text.len) return error.Truncated;

    // Lines: hex member id, hex public key, address.
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        // id (32) + space + key (64) + space; address may be empty.
        if (line.len < 98) continue;
        const id = parseHexId(line[0..32]) orelse continue;
        if (!std.mem.eql(u8, &id, &target)) continue;
        const key = hexKeyToBytes(line[33..97]) orelse continue;
        const address = std.mem.trim(u8, line[98..], " \t\r");
        const payload = try gpa.alloc(
            u8,
            coppiz.membership.joinPayloadLen(.{
                .member_id = target,
                .public_key = key,
                .address = address,
            }),
        );
        defer gpa.free(payload);
        coppiz.membership.encodeJoinPayload(
            .{ .member_id = target, .public_key = key, .address = address },
            payload,
        );
        // A join authored by any member folds; slotting requires the leader.
        try node.appendControl(.join, payload, &node.control);
        return finish();
    }
    return error.NoPendingAdmissions;
}

fn parseHexId(text: []const u8) ?[16]u8 {
    if (text.len != 32) return null;
    var out: [16]u8 = undefined;
    for (0..16) |i| {
        const hi = hexNibble(text[i * 2]) orelse return null;
        const lo = hexNibble(text[i * 2 + 1]) orelse return null;
        out[i] = (hi << 4) | lo;
    }
    return out;
}

fn readFile(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    const stdin = std.mem.eql(u8, path, "-");
    const file = if (stdin) std.Io.File.stdin() else try std.Io.Dir.cwd().openFile(io, path, .{});
    defer if (!stdin) file.close(io);

    // A pipe reports length zero regardless of its contents. Read to EOF
    // with a hard ceiling even before we know the journal's tighter limit.
    var reader = file.readerStreaming(io, &stdin_buf);
    const limit: std.Io.Limit = .limited(net.framing.max_body_bytes);
    return reader.interface.allocRemaining(gpa, limit) catch |err| switch (err) {
        error.StreamTooLong => error.TooLarge,
        error.ReadFailed => reader.err orelse error.ReadFailed,
        else => err,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "usage prints every command" {
    var buf: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try printUsage(&writer);
    const text = writer.buffered();
    try std.testing.expect(std.mem.find(u8, text, "coppiz init") != null);
    try std.testing.expect(std.mem.find(u8, text, "coppiz serve") != null);
    try std.testing.expect(std.mem.find(u8, text, "coppiz append") != null);
    try std.testing.expect(std.mem.find(u8, text, "coppiz read") != null);
    try std.testing.expect(std.mem.find(u8, text, "coppiz head") != null);
    try std.testing.expect(std.mem.find(u8, text, "coppiz status") != null);
    try std.testing.expect(std.mem.find(u8, text, "coppiz members") != null);
    try std.testing.expect(std.mem.find(u8, text, "coppiz doctor") != null);
    try std.testing.expect(std.mem.find(u8, text, "settings schema") != null);
    try std.testing.expect(std.mem.find(u8, text, "settings set") != null);
    try std.testing.expect(std.mem.find(u8, text, "coppiz admit") != null);
}

test "all public declarations analyze" {
    // main.zig is a test root; it imports only the `coppiz` library module
    // (whose own root owes its modules the refAllDecls pairing), so this
    // root's own declarations are all that is left to force through the
    // analyzer.
    std.testing.refAllDecls(@This());
}

test "flag helpers pick values and presence" {
    const argv = [_][]const u8{ "--dir", "/tmp/x", "--include-stale", "--ttl", "5" };
    try std.testing.expectEqualStrings("/tmp/x", getArg(&argv, "--dir").?);
    try std.testing.expectEqualStrings("5", getArg(&argv, "--ttl").?);
    try std.testing.expect(getArg(&argv, "--journal") == null);
    try std.testing.expect(hasFlag(&argv, "--include-stale"));
    try std.testing.expect(!hasFlag(&argv, "--include-expired"));
}

test "records print the bytes the generic formatter would" {
    const Check = struct {
        fn one(framed: bool, epoch: u64, seq: u64, kind: ?entry.Kind, payload: []const u8) !void {
            const sl = slot.Slot{
                .epoch = epoch,
                .seq = seq,
                .slot_ts_ms = 0,
                .entry_hash = @splat(0),
                .prev_slot_hash = @splat(0),
                .leader = @splat(0),
                .signature = @splat(0),
            };
            const en = entry.Entry{
                .kind = kind orelse .data,
                .journal = @splat(0),
                .author = "\x00\x01\x0f\x10\x7f\x80\x9a\xa9\xab\xcd\xef\xf0\xfe\xff 0".*,
                .author_seq = seq ^ epoch,
                .author_ts_ms = 0,
                .ttl_ms = 0,
                .payload_hash = @splat(0),
                .payload_len = @intCast(payload.len),
                .payload_omitted = false,
                .signature = @splat(0),
                .payload = payload,
            };
            var want: std.Io.Writer.Allocating = .init(test_alloc);
            defer want.deinit();
            const w = &want.writer;
            if (framed) try w.writeInt(u32, 0, .big);
            try w.print("{d}:{d} ", .{ epoch, seq });
            if (kind) |k| {
                try w.print("{x}:{d} {s} ", .{ en.author, en.author_seq, k.name() });
                try w.writeAll(payload);
            } else try w.writeAll("(removed)");
            if (framed) {
                const len: u32 = @intCast(w.buffered().len - 4);
                std.mem.writeInt(u32, w.buffered()[0..4], len, .big);
            } else try w.writeByte('\n');

            var got: std.Io.Writer.Allocating = .init(test_alloc);
            defer got.deinit();
            var records = Records{
                .writer = &got.writer,
                .framed = framed,
                .next = null,
                .remaining = 2,
            };
            try records.emit(&sl, if (kind != null) &en else null);
            try std.testing.expectEqualSlices(u8, want.written(), got.written());
            const next = slot.Position{ .epoch = epoch, .seq = seq +| 1 };
            try std.testing.expectEqual(next, records.next.?);
            try std.testing.expectError(error.LimitReached, records.emit(&sl, null));
        }
    };
    const max = std.math.maxInt(u64);
    for ([_]bool{ false, true }) |framed| {
        for ([_]u64{ 0, 1, 9, 10, 99, 100, 12_345, max }) |a| {
            for ([_]u64{ 0, 7, 1_000_000, max }) |b| {
                for (std.enums.values(entry.Kind)) |kind| try Check.one(framed, a, b, kind, "p\n");
                try Check.one(framed, a, b, null, "");
                try Check.one(framed, a, b, .data, "");
            }
        }
    }
}

test "a refusal part-way leaves the same bytes printed as plain writer calls" {
    // What a full buffer pushes out depends on where each call ends. The
    // reference is the sequence every release has made.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const payload: [9000]u8 = @splat('p');
    for ([_]bool{ false, true }) |framed| {
        for ([_]usize{ 0, 64, 255, 1000, 4096, 8192 }) |size| {
            const want = try tmp.dir.createFile(tio, "want", .{ .read = true });
            defer want.close(tio);
            const got = try tmp.dir.createFile(tio, "got", .{ .read = true });
            defer got.close(tio);
            var want_buf: [unsettled_buf_len]u8 = undefined;
            var got_buf: [unsettled_buf_len]u8 = undefined;
            var reference = want.writerStreaming(tio, &want_buf);
            var writer = got.writerStreaming(tio, &got_buf);
            var records = Records{
                .writer = &writer.interface,
                .framed = framed,
                .next = null,
                .remaining = std.math.maxInt(u64),
            };
            for (1..200) |seq| {
                const bytes = payload[0 .. size + seq % 7];
                var en = std.mem.zeroInit(entry.Entry, .{ .kind = .data, .payload = bytes });
                en.author_seq = seq;
                var sl = std.mem.zeroes(slot.Slot);
                sl.epoch = 1;
                sl.seq = seq;
                try records.emit(&sl, &en);

                var buf: [256]u8 = undefined;
                const head = try std.fmt.bufPrint(&buf, "1:{d} {x}:{d} data ", .{
                    seq, en.author, seq,
                });
                const w = &reference.interface;
                if (framed) try w.writeInt(u32, @intCast(head.len + bytes.len), .big);
                try w.writeAll(head);
                try w.writeAll(bytes);
                if (!framed) try w.writeByte('\n');
                try std.testing.expectEqual(try want.length(tio), try got.length(tio));
            }
        }
    }
}

test "hex key parsing round-trips" {
    const pattern = [_]u8{ 0xab, 0xcd, 0xef, 0x01, 0x23, 0x45, 0x67, 0x89 };
    const key = pattern ++ pattern ++ pattern ++ pattern;
    var hex: [64]u8 = undefined;
    const digits = "0123456789abcdef";
    for (key, 0..) |byte, i| {
        hex[i * 2] = digits[byte >> 4];
        hex[i * 2 + 1] = digits[byte & 0xf];
    }
    const parsed = hexKeyToBytes(&hex).?;
    try std.testing.expectEqualSlices(u8, &key, &parsed);
    try std.testing.expect(hexKeyToBytes("not-hex") == null);
}

// ---------------------------------------------------------------------------
// Process-level e2e tests (spawn the real binary)
// ---------------------------------------------------------------------------

const test_alloc = std.testing.allocator;
const tio = std.testing.io;

const BinTest = struct {
    tmp: std.testing.TmpDir,
    dir: []const u8,
    /// Paths (relative to the build root) of the spawned serves' stderr
    /// logs, one per spawn; dumped when a wait times out so a serve crash
    /// is visible instead of silently swallowed (the sweep 2026-08-29
    /// flagged the status-test flake as invisible for exactly this reason).
    serve_logs: std.ArrayListUnmanaged([]const u8) = .empty,

    fn init() !BinTest {
        var tmp = std.testing.tmpDir(.{});
        const base = try std.fmt.allocPrint(test_alloc, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
        defer test_alloc.free(base);
        const dir = try std.fmt.allocPrint(test_alloc, "{s}/data", .{base});
        try tmp.dir.createDir(tio, "data", .default_dir);
        return .{ .tmp = tmp, .dir = dir };
    }

    fn deinit(self: *BinTest) void {
        for (self.serve_logs.items) |path| test_alloc.free(path);
        self.serve_logs.deinit(test_alloc);
        test_alloc.free(self.dir);
        self.tmp.cleanup();
    }

    /// Runs the installed binary with `args`, capturing stdout.
    fn run(self: *BinTest, args: []const []const u8) ![]u8 {
        const res = try self.runRaw(args);
        if (res.code != 0) return error.ChildFailed;
        return res.out;
    }

    /// Like `run`, but returns the exit code instead of asserting success.
    fn runRaw(self: *BinTest, args: []const []const u8) !struct {
        out: []u8,
        code: u8,
    } {
        _ = self;
        var argv = std.ArrayListUnmanaged([]const u8).empty;
        defer argv.deinit(test_alloc);
        try argv.append(test_alloc, "zig-out/bin/coppiz");
        try argv.appendSlice(test_alloc, args);
        var child = try std.process.spawn(tio, .{
            .argv = argv.items,
            .stdout = .pipe,
            .stderr = .pipe,
            .stdin = .ignore,
        });
        var out = std.ArrayListUnmanaged(u8).empty;
        defer out.deinit(test_alloc);
        var err_buf = std.ArrayListUnmanaged(u8).empty;
        defer err_buf.deinit(test_alloc);
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = child.stdout.?.readStreaming(tio, &.{&chunk}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (n == 0) break;
            try out.appendSlice(test_alloc, chunk[0..n]);
        }
        while (true) {
            const n = child.stderr.?.readStreaming(tio, &.{&chunk}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (n == 0) break;
            try err_buf.appendSlice(test_alloc, chunk[0..n]);
        }
        const term = try child.wait(tio);
        const code: u8 = switch (term) {
            .exited => |c| c,
            else => 1,
        };
        if (code != 0) {
            if (err_buf.items.len > 0) {
                std.debug.print("child stderr: {s}\n", .{err_buf.items});
            }
            return .{ .out = try out.toOwnedSlice(test_alloc), .code = code };
        }
        return .{ .out = try out.toOwnedSlice(test_alloc), .code = code };
    }

    /// Runs the installed binary as a long-lived process (serve), returning
    /// the child for later killing.
    fn spawn(self: *BinTest, args: []const []const u8) !std.process.Child {
        var argv = std.ArrayListUnmanaged([]const u8).empty;
        defer argv.deinit(test_alloc);
        try argv.append(test_alloc, "zig-out/bin/coppiz");
        try argv.appendSlice(test_alloc, args);
        // The children's output must not touch the test runner's own
        // stdout/stderr: under `zig build test` those carry the runner's
        // protocol pipe, and a child writing to it corrupts the stream.
        // The serve's stderr goes to a per-spawn log file instead of
        // /dev/null, so a crash (the leading suspect for the status-test
        // flake the 2026-08-29 sweep recorded) is diagnosable.
        const log_name = try std.fmt.allocPrint(
            test_alloc,
            "serve-{d}.log",
            .{self.serve_logs.items.len},
        );
        defer test_alloc.free(log_name);
        const log_file = try self.tmp.dir.createFile(tio, log_name, .{ .read = false });
        errdefer log_file.close(tio);
        const log_path = try std.fmt.allocPrint(
            test_alloc,
            ".zig-cache/tmp/{s}/{s}",
            .{ &self.tmp.sub_path, log_name },
        );
        errdefer test_alloc.free(log_path);
        const child = try std.process.spawn(tio, .{
            .argv = argv.items,
            .stdout = .ignore,
            .stderr = .{ .file = log_file },
            .stdin = .ignore,
        });
        // The child holds its own copy of the fd; the parent's handle is
        // only needed until the spawn returns.
        log_file.close(tio);
        try self.serve_logs.append(test_alloc, log_path);
        return child;
    }
};

test "the coppiz binary runs the single-member journal end to end" {
    var bt = try BinTest.init();
    defer bt.deinit();
    const init_out = try bt.run(&.{ "init", "--dir", bt.dir, "--journal", "main" });
    defer test_alloc.free(init_out);
    const append1 = try bt.run(&.{
        "append", "--dir", bt.dir, "--journal", "main", "--payload", "hello",
    });
    defer test_alloc.free(append1);
    const append2 = try bt.run(&.{
        "append", "--dir", bt.dir, "--journal", "main", "--payload", "world",
    });
    defer test_alloc.free(append2);

    const read = try bt.run(&.{ "read", "--dir", bt.dir, "--journal", "main" });
    defer test_alloc.free(read);
    try std.testing.expect(std.mem.find(u8, read, "hello") != null);
    try std.testing.expect(std.mem.find(u8, read, "world") != null);
    try std.testing.expect(std.mem.find(u8, read, "1:1 ") != null);
    try std.testing.expect(std.mem.find(u8, read, "1:2 ") != null);

    const head = try bt.run(&.{ "head", "--dir", bt.dir, "--journal", "main" });
    defer test_alloc.free(head);
    try std.testing.expectEqualStrings("1:2\n", head);
}

test "acknowledged appends survive a crash-like truncation (G4, process level)" {
    var bt = try BinTest.init();
    defer bt.deinit();
    const init_out = try bt.run(&.{ "init", "--dir", bt.dir, "--journal", "main" });
    defer test_alloc.free(init_out);
    const append1 = try bt.run(&.{
        "append", "--dir", bt.dir, "--journal", "main", "--payload", "one",
    });
    defer test_alloc.free(append1);
    const append2 = try bt.run(&.{
        "append", "--dir", bt.dir, "--journal", "main", "--payload", "two",
    });
    defer test_alloc.free(append2);
    const append3 = try bt.run(&.{
        "append", "--dir", bt.dir, "--journal", "main", "--payload", "three",
    });
    defer test_alloc.free(append3);

    // Simulate a kill -9 mid-append of the third record: the head segment's
    // tail is a partial write. Locate the data journal's segment through
    // the library, then truncate it.
    {
        const data_dir = try bt.tmp.dir.openDir(tio, "data", .{ .iterate = true });
        var node = try journal.Node.open(test_alloc, tio, data_dir, .{});
        defer node.deinit();
        const jid = node.journalIdByName("main").?;
        const dir_name = try journal.store.journalDirName(test_alloc, jid);
        defer test_alloc.free(dir_name);
        const seg_rel = try std.fmt.allocPrint(test_alloc, "data/{s}/seg-00000001", .{dir_name});
        defer test_alloc.free(seg_rel);
        const file = try bt.tmp.dir.openFile(tio, seg_rel, .{ .mode = .read_write });
        defer file.close(tio);
        const len = try file.length(tio);
        try file.setLength(tio, len - 10);
    }

    // Reopen: the acknowledged appends "one" and "two" survive; the torn
    // third record is truncated away and the head reflects exactly that.
    const read = try bt.run(&.{ "read", "--dir", bt.dir, "--journal", "main" });
    defer test_alloc.free(read);
    try std.testing.expect(std.mem.find(u8, read, "one") != null);
    try std.testing.expect(std.mem.find(u8, read, "two") != null);
    try std.testing.expect(std.mem.find(u8, read, "three") == null);

    const head = try bt.run(&.{ "head", "--dir", bt.dir, "--journal", "main" });
    defer test_alloc.free(head);
    try std.testing.expectEqualStrings("1:2\n", head);
}

test "members and doctor work locally on a single-member directory" {
    var bt = try BinTest.init();
    defer bt.deinit();
    const init_out = try bt.run(&.{ "init", "--dir", bt.dir, "--journal", "main" });
    defer test_alloc.free(init_out);

    // One member, the founder: one line, marked leader, seniority = genesis.
    const members_out = try bt.run(&.{ "members", "--dir", bt.dir });
    defer test_alloc.free(members_out);
    try std.testing.expect(std.mem.endsWith(u8, members_out, " leader\n"));
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, members_out, "\n"),
    );

    // Doctor: every check passes; the chain and journal lines are present.
    // Append first so the data journal has a head (a bare init leaves it
    // empty, which doctor reports as a warning, not a head line).
    const append_out = try bt.run(&.{
        "append", "--dir", bt.dir, "--journal", "main", "--payload", "x",
    });
    defer test_alloc.free(append_out);
    const doctor_out = try bt.run(&.{ "doctor", "--dir", bt.dir });
    defer test_alloc.free(doctor_out);
    try std.testing.expect(std.mem.find(
        u8,
        doctor_out,
        "chain: epoch 1, 1 member(s), 1 journal(s)",
    ) != null);
    try std.testing.expect(std.mem.find(u8, doctor_out, "journal main: head") != null);
    // A directory nobody is serving is only worth naming when the chain has
    // peers to replicate to. At size 1 a stopped node is the ordinary
    // resting state, so the cluster warning must stay quiet here.
    try std.testing.expect(std.mem.find(u8, doctor_out, "nothing replicates") == null);
    try std.testing.expect(std.mem.find(u8, doctor_out, "FAIL") == null);
}

test "doctor warns when the local [genesis] table drifts from the chain" {
    // PRD 0004 *Bootstrap*: `init` reads `[genesis]` once and the chain is
    // authoritative from then on, so an operator editing the file afterwards
    // gets no error and no effect. Doctor is where that becomes visible.
    var bt = try BinTest.init();
    defer bt.deinit();

    try writeGenesisToml(&bt, "prompt");
    const init_out = try bt.run(&.{ "init", "--dir", bt.dir, "--journal", "main" });
    defer test_alloc.free(init_out);

    // In agreement: one ok line, no genesis warning.
    const agreed = try bt.run(&.{ "doctor", "--dir", bt.dir });
    defer test_alloc.free(agreed);
    try std.testing.expect(std.mem.find(
        u8,
        agreed,
        "ok   genesis: [genesis] matches the chain on all 1 key(s)",
    ) != null);
    try std.testing.expect(std.mem.find(u8, agreed, "warn genesis:") == null);

    // Edited after init: the chain still says `prompt`, and doctor names
    // both sides rather than letting the edit look effective.
    try writeGenesisToml(&bt, "open");
    const drifted = try bt.run(&.{ "doctor", "--dir", bt.dir });
    defer test_alloc.free(drifted);
    try std.testing.expect(std.mem.find(
        u8,
        drifted,
        "warn genesis: coppiz.toml says cluster.admission = open, " ++
            "the chain has prompt (the chain wins)",
    ) != null);
    // A drift is a warning, not a failure: the node is healthy.
    try std.testing.expect(std.mem.find(u8, drifted, "FAIL") == null);
}

/// A `coppiz.toml` carrying only `[genesis] cluster.admission`, for the
/// drift test: no `listen`, so doctor's wire checks stay out of the way.
fn writeGenesisToml(bt: *BinTest, admission: []const u8) !void {
    var buf: [128]u8 = undefined;
    const text = try std.fmt.bufPrint(
        &buf,
        "[genesis]\ncluster.admission = \"{s}\"\n",
        .{admission},
    );
    const file = try bt.tmp.dir.createFile(tio, "data/coppiz.toml", .{
        .read = true,
        .truncate = true,
    });
    defer file.close(tio);
    try file.writePositionalAll(tio, text, 0);
}

test "doctor fails, naming the missing member key, on an empty directory" {
    var bt = try BinTest.init();
    defer bt.deinit();
    const res = try bt.runRaw(&.{ "doctor", "--dir", bt.dir });
    defer test_alloc.free(res.out);
    try std.testing.expect(res.code != 0);
    try std.testing.expect(std.mem.find(u8, res.out, "FAIL member key: missing") != null);
}

// -- process-level cluster tests -------------------------------------------
//
// These spawn the real binary as long-lived `serve` processes on loopback
// TCP and drive them through the CLI (which falls back to the wire when the
// data dir is locked). Ask the OS for an available loopback port. The spawned
// server must bind it itself, so release the probe before launching it.

fn testAddr() ![]u8 {
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var probe = try addr.listen(tio, .{ .mode = .stream });
    defer probe.deinit(tio);
    return std.fmt.allocPrint(test_alloc, "127.0.0.1:{d}", .{probe.socket.address.getPort()});
}

const ServingProc = struct {
    child: std.process.Child,

    fn stop(self: ServingProc) void {
        var child = self.child;
        // A raw kill that tolerates the child having already exited (the
        // io's child.kill treats ESRCH as a programmer bug and panics);
        // then poll with signal 0 until it is gone, so the directory lock
        // is released before the next step opens the dir.
        if (child.id) |pid| {
            std.posix.kill(pid, std.posix.SIG.KILL) catch {};
            // Reap when the child still exists (alive, or a zombie from a
            // crash): a second stop (each test stops its serves explicitly
            // and via defer) finds the child already reaped (ESRCH) and
            // skips the wait — a second wait would make the io panic (wait4
            // → ECHILD, "double-free"). Without the reap, the SIGKILL'd
            // child stays a zombie and the kill(0) poll below burns its full
            // 5 s (measured 2026-08-28).
            if (std.posix.kill(pid, @fromBackingInt(@intCast(0)))) |_| {
                _ = child.wait(tio) catch {};
            } else |_| {}
            var tries: u32 = 0;
            while (tries < 500) : (tries += 1) {
                std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch break;
                std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(10), .awake) catch break;
            }
        }
    }
};

/// Writes `<data>/coppiz.toml` with a listen address, seed peers and (for a
/// founder) fast failure detection.
fn writeToml(
    bt: *BinTest,
    listen: []const u8,
    seeds: []const []const u8,
    admission: ?[]const u8,
) !void {
    var buf = std.ArrayListUnmanaged(u8).empty;
    defer buf.deinit(test_alloc);
    try buf.appendSlice(test_alloc, "listen = \"");
    try buf.appendSlice(test_alloc, listen);
    try buf.appendSlice(test_alloc, "\"\n");
    for (seeds) |seed| {
        try buf.appendSlice(test_alloc, "[[peers]]\naddress = \"");
        try buf.appendSlice(test_alloc, seed);
        try buf.appendSlice(test_alloc, "\"\n");
    }
    if (admission) |mode| {
        try buf.appendSlice(test_alloc, "[genesis]\ncluster.admission = \"");
        try buf.appendSlice(test_alloc, mode);
        try buf.appendSlice(test_alloc, "\"\n");
        // Fast failure detection so joins resolve quickly.
        try buf.appendSlice(test_alloc, "cluster.heartbeat_ms = 100\n");
        try buf.appendSlice(test_alloc, "cluster.suspect_after_ms = 800\n");
    }
    const file = try bt.tmp.dir.createFile(tio, "data/coppiz.toml", .{
        .read = true,
        .truncate = true,
    });
    defer file.close(tio);
    try file.writePositionalAll(tio, buf.items, 0);
}

/// Polls `status --dir` until the output contains `needle` (or the timeout).
fn waitStatus(bt: *BinTest, needle: []const u8) !void {
    const deadline = std.Io.Timestamp.now(tio, .real).toMilliseconds() + 30_000;
    while (std.Io.Timestamp.now(tio, .real).toMilliseconds() < deadline) {
        const res = bt.runRaw(&.{ "status", "--dir", bt.dir, "--served" }) catch {
            std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(150), .awake) catch {};
            continue;
        };
        if (res.code == 0 and std.mem.find(u8, res.out, needle) != null) {
            test_alloc.free(res.out);
            return;
        }
        test_alloc.free(res.out);
        std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(150), .awake) catch {};
    }
    // A serve crash would have been invisible (its stderr went to /dev/null
    // before the sweep 2026-08-29 flagged the flake); dump the serve logs so
    // the timeout is diagnosable.
    dumpServeLogs(bt);
    return error.Timeout;
}

/// Prints every spawned serve's stderr log (empty logs print nothing).
fn dumpServeLogs(bt: *BinTest) void {
    for (bt.serve_logs.items) |path| {
        const f = std.Io.Dir.cwd().openFile(tio, path, .{}) catch continue;
        defer f.close(tio);
        const len = f.length(tio) catch continue;
        if (len == 0 or len > 4096) continue;
        var buf: [4096]u8 = undefined;
        const n = f.readPositionalAll(tio, buf[0..@intCast(len)], 0) catch continue;
        if (n > 0) {
            std.debug.print("serve log {s}:\n{s}\n", .{ path, buf[0..n] });
        }
    }
}

/// The founder's member id, from its own status line before anyone joins.
fn leaderHex(bt: *BinTest) ![]u8 {
    try waitStatus(bt, "epoch 1");
    // The follow-up status call used to run exactly once; a transient
    // failure (ConnectionRefused while serve boots, FileNotFound before the
    // key file exists) flaked the suite (bug
    // 2026-08-28-sweep3-leaderhex-flaky-status). Poll it like waitStatus.
    const deadline = std.Io.Timestamp.now(tio, .real).toMilliseconds() + 10_000;
    while (std.Io.Timestamp.now(tio, .real).toMilliseconds() < deadline) {
        const res = bt.runRaw(&.{ "status", "--dir", bt.dir, "--served" }) catch {
            std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(150), .awake) catch {};
            continue;
        };
        if (res.code == 0) {
            const prefix = "leader ";
            if (std.mem.find(u8, res.out, prefix)) |start| {
                const hex = std.mem.trim(u8, res.out[start + prefix.len ..], " \n\r");
                if (hex.len > 0) {
                    const out = try test_alloc.dupe(u8, hex);
                    test_alloc.free(res.out);
                    return out;
                }
            }
        }
        test_alloc.free(res.out);
        std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(150), .awake) catch {};
    }
    dumpServeLogs(bt);
    return error.NoLeader;
}

/// The number of members in the fold of `name`'s data dir (nodes stopped).
fn memberCountOf(bt: *BinTest) !usize {
    const data_dir = try bt.tmp.dir.openDir(tio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, tio, data_dir, .{});
    defer node.deinit();
    return node.control.memberCount();
}

test "process-level: a live cluster grows 1 → 2 → 3 members over TCP, founder stays leader" {
    // A founds the cluster with open admission.
    var a = try BinTest.init();
    defer a.deinit();
    const addr_a = try testAddr();
    defer test_alloc.free(addr_a);
    try writeToml(&a, addr_a, &.{}, "open");
    _ = try a.run(&.{ "init", "--dir", a.dir, "--journal", "main" });
    const pa = try a.spawn(&.{ "serve", "--dir", a.dir });
    const pa_proc = ServingProc{ .child = pa };
    defer pa_proc.stop();
    const a_id = try leaderHex(&a);
    defer test_alloc.free(a_id);
    // A alone is the leader of its own cluster.
    try waitStatus(&a, a_id);

    // B joins, backfills, and reads what A wrote.
    var b = try BinTest.init();
    defer b.deinit();
    const addr_b = try testAddr();
    defer test_alloc.free(addr_b);
    try writeToml(&b, addr_b, &.{addr_a}, null);
    const pb = try b.spawn(&.{ "serve", "--dir", b.dir });
    const pb_proc = ServingProc{ .child = pb };
    defer pb_proc.stop();
    const needle_b = try std.fmt.allocPrint(test_alloc, "leader {s}", .{a_id});
    defer test_alloc.free(needle_b);
    try waitStatus(&b, needle_b); // B's view elects A
    const m1 = try a.run(&.{
        "append", "--dir", a.dir, "--journal", "main", "--payload", "m1",
    });
    defer test_alloc.free(m1);
    const read_b = try pollRead(&b, "m1");
    defer test_alloc.free(read_b);

    // C joins; wait for its backfill to reach the pre-existing entry, then
    // B (a follower) appends and C reads the replicated entry.
    var c = try BinTest.init();
    defer c.deinit();
    const addr_c = try testAddr();
    defer test_alloc.free(addr_c);
    try writeToml(&c, addr_c, &.{addr_a}, null);
    const pc = try c.spawn(&.{ "serve", "--dir", c.dir });
    const pc_proc = ServingProc{ .child = pc };
    defer pc_proc.stop();
    const needle_c = try std.fmt.allocPrint(test_alloc, "leader {s}", .{a_id});
    defer test_alloc.free(needle_c);
    try waitStatus(&c, needle_c);
    // C's leader view updates once its control chain folds; its data
    // backfill may still be running, and a broadcast during it is dropped.
    // Reading the pre-existing entry means the backfill is done.
    const read_c_m1 = try pollRead(&c, "m1");
    defer test_alloc.free(read_c_m1);
    const m2 = try b.run(&.{
        "append", "--dir", b.dir, "--journal", "main", "--payload", "m2",
    });
    defer test_alloc.free(m2);
    const read_c = try pollRead(&c, "m2");
    defer test_alloc.free(read_c);

    // The founder leads at every step.
    try waitStatus(&a, a_id);
    try waitStatus(&c, a_id);

    // Stop everything and confirm the fold grew to three members.
    pa_proc.stop();
    pb_proc.stop();
    pc_proc.stop();
    try std.testing.expectEqual(@as(usize, 3), try memberCountOf(&a));
    try std.testing.expectEqual(@as(usize, 3), try memberCountOf(&b));

    // Nothing is serving any of the three directories now, and each chain
    // says it has peers: the PRD 0005 failure mode where the host never
    // runs the loop, in which nothing replicates and no member is watched.
    // `doctor` names it rather than reporting a healthy three-member chain
    // (warnings do not fail the command).
    const doc_b = try b.runRaw(&.{ "doctor", "--dir", b.dir });
    defer test_alloc.free(doc_b.out);
    if (std.mem.find(u8, doc_b.out, "nothing replicates") == null) {
        std.debug.print("doctor said (code {d}):\n{s}\n", .{ doc_b.code, doc_b.out });
        return error.DoctorDidNotNameTheSilentCluster;
    }
    try std.testing.expect(std.mem.find(u8, doc_b.out, "no node serving") != null);
    try std.testing.expectEqual(@as(u8, 0), doc_b.code);
}

/// Polls `read --dir` until the output contains `needle`.
fn pollRead(bt: *BinTest, needle: []const u8) ![]u8 {
    const deadline = std.Io.Timestamp.now(tio, .real).toMilliseconds() + 20_000;
    while (std.Io.Timestamp.now(tio, .real).toMilliseconds() < deadline) {
        const res = bt.runRaw(&.{ "read", "--dir", bt.dir, "--journal", "main" }) catch {
            std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(150), .awake) catch {};
            continue;
        };
        if (res.code == 0 and std.mem.find(u8, res.out, needle) != null) {
            return res.out;
        }
        test_alloc.free(res.out);
        std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(150), .awake) catch {};
    }
    return error.Timeout;
}

test "process-level: live reconfiguration freezes leadership.* and refuses to unfreeze live" {
    var a = try BinTest.init();
    defer a.deinit();
    const addr_a = try testAddr();
    defer test_alloc.free(addr_a);
    try writeToml(&a, addr_a, &.{}, null);
    _ = try a.run(&.{ "init", "--dir", a.dir, "--journal", "main" });
    const pa = try a.spawn(&.{ "serve", "--dir", a.dir });
    const pa_proc = ServingProc{ .child = pa };
    defer pa_proc.stop();
    try waitStatus(&a, "epoch 1");

    // Leadership is live while reconfigurable (the default).
    const set_mode = try a.run(&.{
        "settings", "set",             "--dir",   a.dir,
        "--key",    "leadership.mode", "--value", "configured",
    });
    defer test_alloc.free(set_mode);
    // Freeze leadership.
    const freeze = try a.run(&.{
        "settings", "set",                       "--dir",   a.dir,
        "--key",    "leadership.reconfigurable", "--value", "false",
    });
    defer test_alloc.free(freeze);
    // A leadership change is now refused by the fold...
    const refused_mode = try a.runRaw(&.{
        "settings", "set",             "--dir",   a.dir,
        "--key",    "leadership.mode", "--value", "seniority",
    });
    defer test_alloc.free(refused_mode.out);
    try std.testing.expect(refused_mode.code != 0);
    // ...and so is flipping reconfigurable back live (offline only).
    const refused_unfreeze = try a.runRaw(&.{
        "settings", "set",                       "--dir",   a.dir,
        "--key",    "leadership.reconfigurable", "--value", "true",
    });
    defer test_alloc.free(refused_unfreeze.out);
    try std.testing.expect(refused_unfreeze.code != 0);

    // The refused changes did not land: stop and inspect the fold.
    pa_proc.stop();
    const data_dir = try a.tmp.dir.openDir(tio, "data", .{ .iterate = true });
    var node = try journal.Node.open(test_alloc, tio, data_dir, .{});
    defer node.deinit();
    const mode = node.control.settings.getEnum(schema.keyIndex("leadership.mode").?);
    try std.testing.expectEqualStrings("configured", mode);
    const recfg = node.control.settings.getBool(schema.keyIndex("leadership.reconfigurable").?);
    try std.testing.expect(!recfg);
}

test "process-level: a chain from a different genesis is refused admission" {
    var a = try BinTest.init();
    defer a.deinit();
    const addr_a = try testAddr();
    defer test_alloc.free(addr_a);
    try writeToml(&a, addr_a, &.{}, "open");
    _ = try a.run(&.{ "init", "--dir", a.dir, "--journal", "main" });
    const pa = try a.spawn(&.{ "serve", "--dir", a.dir });
    const pa_proc = ServingProc{ .child = pa };
    defer pa_proc.stop();
    try waitStatus(&a, "epoch 1");

    // D founds its OWN chain, then dials A's cluster as a seed peer.
    var d = try BinTest.init();
    defer d.deinit();
    const addr_d = try testAddr();
    defer test_alloc.free(addr_d);
    try writeToml(&d, addr_d, &.{addr_a}, "open");
    _ = try d.run(&.{ "init", "--dir", d.dir, "--journal", "main" });
    const pd = try d.spawn(&.{ "serve", "--dir", d.dir });
    const pd_proc = ServingProc{ .child = pd };
    defer pd_proc.stop();

    // Give the refused dials time to retry a few times.
    const deadline = std.Io.Timestamp.now(tio, .real).toMilliseconds() + 2000;
    while (std.Io.Timestamp.now(tio, .real).toMilliseconds() < deadline) {
        std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(200), .awake) catch {};
    }

    // A's fold never admitted D; D remains its own single-member chain.
    pa_proc.stop();
    pd_proc.stop();
    try std.testing.expectEqual(@as(usize, 1), try memberCountOf(&a));
    try std.testing.expectEqual(@as(usize, 1), try memberCountOf(&d));
}

test "process-level: members and doctor reach a serving node over the wire" {
    var a = try BinTest.init();
    defer a.deinit();
    const addr_a = try testAddr();
    defer test_alloc.free(addr_a);
    try writeToml(&a, addr_a, &.{}, "open");
    const init_out = try a.run(&.{ "init", "--dir", a.dir, "--journal", "main" });
    test_alloc.free(init_out);
    const pa = try a.spawn(&.{ "serve", "--dir", a.dir });
    const pa_proc = ServingProc{ .child = pa };
    defer pa_proc.stop();
    const a_id = try leaderHex(&a);
    defer test_alloc.free(a_id);

    // The data dir is locked by serve, so both commands go over the wire.
    const members_out = try a.run(&.{ "members", "--dir", a.dir });
    defer test_alloc.free(members_out);
    try std.testing.expect(std.mem.find(u8, members_out, a_id) != null);
    try std.testing.expect(std.mem.endsWith(u8, members_out, " leader\n"));

    const doctor_out = try a.run(&.{ "doctor", "--dir", a.dir });
    defer test_alloc.free(doctor_out);
    try std.testing.expect(std.mem.find(u8, doctor_out, "held by a serving node") != null);
    try std.testing.expect(std.mem.find(u8, doctor_out, "wire: hello answered") != null);
    try std.testing.expect(std.mem.find(u8, doctor_out, "FAIL") == null);
}

test "process-level: the sidecar binary pairs with a serving coppiz over TCP (G2)" {
    // PRD 0005 acceptance criterion G2: the embedded library surface and
    // the standalone binary surface are one protocol. The embedded half is
    // the sidecar's own hub test; this is the binary half — a real
    // `coppiz serve` process and the sidecar executable speaking to it
    // over loopback TCP, like any host that links the library would.
    var a = try BinTest.init();
    defer a.deinit();
    const addr_a = try testAddr();
    defer test_alloc.free(addr_a);
    try writeToml(&a, addr_a, &.{}, null);
    _ = try a.run(&.{ "init", "--dir", a.dir, "--journal", "main" });
    const pa = try a.spawn(&.{ "serve", "--dir", a.dir });
    const pa_proc = ServingProc{ .child = pa };
    defer pa_proc.stop();
    try waitStatus(&a, "epoch 1");

    // The sidecar binary (installed beside the coppiz binary) dials the
    // serving node as a wire host, identified by the member key its data
    // directory holds.
    var argv = std.ArrayListUnmanaged([]const u8).empty;
    defer argv.deinit(test_alloc);
    try argv.append(test_alloc, "zig-out/bin/sidecar");
    try argv.appendSlice(test_alloc, &.{ "--address", addr_a, "--key-dir", a.dir });
    var child = try std.process.spawn(tio, .{
        .argv = argv.items,
        .stdout = .pipe,
        .stderr = .pipe,
        .stdin = .ignore,
    });
    // The sidecar reports through `std.debug.print`, which writes to
    // stderr; both pipes are drained so a talkative child cannot stall.
    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(test_alloc);
    var err_out = std.ArrayListUnmanaged(u8).empty;
    defer err_out.deinit(test_alloc);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = child.stdout.?.readStreaming(tio, &.{&chunk}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        try out.appendSlice(test_alloc, chunk[0..n]);
    }
    while (true) {
        const n = child.stderr.?.readStreaming(tio, &.{&chunk}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        try err_out.appendSlice(test_alloc, chunk[0..n]);
    }
    const term = try child.wait(tio);
    const code: u8 = switch (term) {
        .exited => |c| c,
        else => 1,
    };
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expect(std.mem.find(u8, err_out.items, "sidecar:") != null);
    try std.testing.expect(
        std.mem.find(u8, err_out.items, "coppiz serve over TCP") != null,
    );

    // The sidecar's append landed in the serving node and reads back.
    const read_out = try a.run(&.{ "read", "--dir", a.dir, "--journal", "main" });
    defer test_alloc.free(read_out);
    try std.testing.expect(std.mem.find(u8, read_out, "via-wire") != null);
}

test "an allowlist-only [[peers]] entry authorizes without becoming a dial target" {
    // Bug 2026-08-30-allowlist-only-peer-dialed-forever: every [[peers]]
    // entry became a seed, and an entry that carries only a public_key has
    // no address - the documented way an admitter authorizes a newcomer it
    // cannot dial (RFC 0016). The loop then re-dialed the empty address for
    // the life of the process.
    const key_hex = &@as([64]u8, @splat('a'));
    const peers = [_]config.Peer{
        .{ .address = "127.0.0.1:6401", .public_key = null },
        .{ .address = "", .public_key = key_hex },
        .{ .address = "127.0.0.1:6402", .public_key = key_hex },
    };
    var allowlist = std.ArrayListUnmanaged([32]u8).empty;
    defer allowlist.deinit(test_alloc);
    var seeds = std.ArrayListUnmanaged([]const u8).empty;
    defer seeds.deinit(test_alloc);
    var bad: usize = 0;
    try splitPeers(test_alloc, &peers, &allowlist, &seeds, &bad);

    // Two keys authorized, two addresses to dial, and no empty one.
    try std.testing.expectEqual(@as(usize, 2), allowlist.items.len);
    try std.testing.expectEqual(@as(usize, 2), seeds.items.len);
    for (seeds.items) |addr| try std.testing.expect(addr.len > 0);
    try std.testing.expectEqualStrings("127.0.0.1:6401", seeds.items[0]);
    try std.testing.expectEqualStrings("127.0.0.1:6402", seeds.items[1]);
}

test "a [[peers]] entry with neither address nor key is refused, and a bad key names its entry" {
    var allowlist = std.ArrayListUnmanaged([32]u8).empty;
    defer allowlist.deinit(test_alloc);
    var seeds = std.ArrayListUnmanaged([]const u8).empty;
    defer seeds.deinit(test_alloc);

    const empty = [_]config.Peer{
        .{ .address = "127.0.0.1:6401", .public_key = null },
        .{ .address = "", .public_key = null },
    };
    var bad: usize = 0;
    try std.testing.expectError(
        error.PeerEntryEmpty,
        splitPeers(test_alloc, &empty, &allowlist, &seeds, &bad),
    );
    try std.testing.expectEqual(@as(usize, 1), bad);

    allowlist.clearRetainingCapacity();
    seeds.clearRetainingCapacity();
    const short_key = [_]config.Peer{
        .{ .address = "127.0.0.1:6401", .public_key = null },
        .{ .address = "127.0.0.1:6402", .public_key = "abcd" },
    };
    try std.testing.expectError(
        error.InvalidPeerPublicKey,
        splitPeers(test_alloc, &short_key, &allowlist, &seeds, &bad),
    );
    try std.testing.expectEqual(@as(usize, 1), bad);
}

test "offline status, framed records and bounded follow" {
    var bt = try BinTest.init();
    defer bt.deinit();
    test_alloc.free(try bt.run(&.{ "init", "--dir", bt.dir, "--journal", "main" }));
    const status = try bt.run(&.{ "status", "--dir", bt.dir });
    defer test_alloc.free(status);
    try std.testing.expect(std.mem.startsWith(u8, status, "epoch 1\nleader "));
    for ([_][]const u8{ "before", "a\nb" }) |payload| {
        test_alloc.free(try bt.run(&.{
            "append", "--dir", bt.dir, "--journal", "main", "--payload", payload,
        }));
    }
    for ([_][]const u8{ "read", "follow" }) |cmd| {
        const out = try bt.run(&.{
            cmd,                 "--dir",   bt.dir, "--journal", "main", "--from", "1:2",
            "--length-prefixed", "--limit", "1",
        });
        defer test_alloc.free(out);
        try std.testing.expect(out.len > 4);
        try std.testing.expectEqual(out.len - 4, std.mem.readInt(u32, out[0..4], .big));
        try std.testing.expect(std.mem.startsWith(u8, out[4..], "1:2 "));
        try std.testing.expect(std.mem.endsWith(u8, out, " a\nb"));
    }
}

/// Ends a child that never closes its output, so that waiting for it fails.
fn killAfter(io: std.Io, id: std.process.Child.Id, milliseconds: i64) void {
    std.Io.sleep(io, .fromMilliseconds(milliseconds), .awake) catch return;
    std.posix.kill(id, .KILL) catch {};
}

test "follow delivers what other processes append and then reports damage" {
    var bt = try BinTest.init();
    defer bt.deinit();
    test_alloc.free(try bt.run(&.{ "init", "--dir", bt.dir, "--journal", "main" }));
    const Append = struct {
        fn one(b: *BinTest, payload: []const u8) !void {
            test_alloc.free(try b.run(&.{
                "append", "--dir", b.dir, "--journal", "main", "--payload", payload,
            }));
        }
    };
    try Append.one(&bt, "zero");
    var child = try std.process.spawn(tio, .{
        .argv = &.{ "zig-out/bin/coppiz", "follow", "--dir", bt.dir, "--journal", "main" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(tio);
    var deadline = try tio.concurrent(killAfter, .{ tio, child.id.?, 60_000 });
    defer deadline.cancel(tio);
    var buf: [512]u8 = undefined;
    var n: usize = 0;
    for ([_][]const u8{ "zero", "one", "two", "three" }, 0..) |payload, i| {
        if (i != 0) try Append.one(&bt, payload);
        while (std.mem.count(u8, buf[0..n], "\n") <= i)
            n += try child.stdout.?.readStreaming(tio, &.{buf[n..]});
        try std.testing.expect(std.mem.endsWith(u8, buf[0 .. n - 1], payload));
    }
    // The first record, long since printed, no longer matches its CRC.
    const jid = blk: {
        const guard = try cliLock(tio, bt.dir);
        defer guard.close(tio);
        const node = try openNode(test_alloc, tio, bt.dir);
        defer node.deinit();
        break :blk node.journalIdByName("main").?;
    };
    const name = try std.fmt.allocPrint(test_alloc, "{s}/{x}/seg-00000001", .{ bt.dir, jid });
    defer test_alloc.free(name);
    const file = try std.Io.Dir.cwd().openFile(tio, name, .{ .mode = .read_write });
    defer file.close(tio);
    try file.writePositionalAll(tio, "Z", 54 + 8 + 168 + 164);
    try std.testing.expectError(
        error.EndOfStream,
        child.stdout.?.readStreaming(tio, &.{buf[n..]}),
    );
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, try child.wait(tio));
}

fn checkRetention(bt: *BinTest) !void {
    const rejected = try bt.runRaw(&.{
        "append", "--dir", bt.dir, "--journal", "main", "--ttl", "5", "--payload", "ignored",
    });
    defer test_alloc.free(rejected.out);
    try std.testing.expect(rejected.code != 0);
    const id = try bt.run(&.{
        "append", "--dir", bt.dir, "--journal", "main", "--ttl", "0", "--payload", "retire",
    });
    defer test_alloc.free(id);
    const mark = [_][]const u8{
        "mark-stale", "--dir", bt.dir, "--journal", "main", "--id", std.mem.trimEnd(u8, id, "\n"),
    };
    const disabled = try bt.runRaw(&mark);
    defer test_alloc.free(disabled.out);
    try std.testing.expect(disabled.code != 0);
    test_alloc.free(try bt.run(&.{
        "settings", "set",           "--dir",   bt.dir,   "--journal", "main",
        "--key",    "stale.enforce", "--value", "author",
    }));
    test_alloc.free(try bt.run(&mark));
    const read = try bt.run(&.{ "read", "--dir", bt.dir, "--journal", "main" });
    defer test_alloc.free(read);
    try std.testing.expect(std.mem.find(u8, read, "retire") == null);
    try std.testing.expect(std.mem.find(u8, read, "ignored") == null);
    const history = try bt.run(&.{
        "read", "--dir", bt.dir, "--journal", "main", "--include-stale", "--length-prefixed",
    });
    defer test_alloc.free(history);
    try std.testing.expect(std.mem.find(u8, history, "retire") != null);
    test_alloc.free(try bt.run(&.{
        "settings", "set",         "--dir",   bt.dir,      "--journal", "main",
        "--key",    "ttl.enforce", "--value", "per_entry",
    }));
    test_alloc.free(try bt.run(&.{
        "append", "--dir", bt.dir, "--journal", "main", "--ttl", "5", "--payload", "expires",
    }));
    try std.Io.sleep(tio, .fromMilliseconds(30), .awake);
    const visible = try bt.run(&.{ "read", "--dir", bt.dir, "--journal", "main" });
    defer test_alloc.free(visible);
    try std.testing.expect(std.mem.find(u8, visible, "expires") == null);
    const framed = try bt.run(&.{
        "follow",            "--dir",   bt.dir, "--journal", "main", "--include-stale",
        "--length-prefixed", "--limit", "5",
    });
    defer test_alloc.free(framed);
    var rest: []const u8 = framed;
    for (1..6) |seq| {
        try std.testing.expect(rest.len >= 4);
        const len = std.mem.readInt(u32, rest[0..4], .big);
        rest = rest[4..];
        try std.testing.expect(len <= rest.len);
        try std.testing.expectEqual(@as(u8, @intCast(seq + 48)), rest[2]);
        rest = rest[len..];
    }
    try std.testing.expectEqual(@as(usize, 0), rest.len);
    try std.testing.expect(std.mem.endsWith(u8, framed, " expires"));
}

test "retention controls work offline and while serving" {
    for ([_]bool{ false, true }) |serve| {
        var bt = try BinTest.init();
        defer bt.deinit();
        test_alloc.free(try bt.run(&.{ "init", "--dir", bt.dir, "--journal", "main" }));
        if (serve) {
            const addr = try testAddr();
            defer test_alloc.free(addr);
            try writeToml(&bt, addr, &.{}, "open");
            const proc = ServingProc{ .child = try bt.spawn(&.{ "serve", "--dir", bt.dir }) };
            defer proc.stop();
            try waitStatus(&bt, "epoch 1");
            try checkRetention(&bt);
        } else try checkRetention(&bt);
    }
}

test "payload-file reads a binary pipe to EOF and preserves empty regular files" {
    var bt = try BinTest.init();
    defer bt.deinit();
    test_alloc.free(try bt.run(&.{ "init", "--dir", bt.dir, "--journal", "main" }));
    const payload = "stdin test\x00\nend";
    for ([_][]const u8{ "/dev/stdin", "-" }) |path| {
        if (@import("builtin").os.tag == .windows and path[0] == '/') continue;
        var child = try std.process.spawn(tio, .{
            .argv = &.{
                "zig-out/bin/coppiz", "append", "--dir",          bt.dir,
                "--journal",          "main",   "--payload-file", path,
            },
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer child.kill(tio);
        try child.stdin.?.writeStreamingAll(tio, payload);
        child.stdin.?.close(tio);
        child.stdin = null;
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(tio));
        const read = try bt.run(&.{ "read", "--dir", bt.dir, "--journal", "main" });
        defer test_alloc.free(read);
        try std.testing.expect(std.mem.endsWith(u8, read, payload ++ "\n"));
    }
    const empty = try std.fs.path.join(test_alloc, &.{ bt.dir, "empty" });
    defer test_alloc.free(empty);
    try std.Io.Dir.cwd().writeFile(tio, .{ .sub_path = empty, .data = "" });
    test_alloc.free(try bt.run(&.{
        "append", "--dir", bt.dir, "--journal", "main", "--payload-file", empty,
    }));
    const read = try bt.run(&.{ "read", "--dir", bt.dir, "--journal", "main" });
    defer test_alloc.free(read);
    try std.testing.expect(std.mem.endsWith(u8, read, " data \n"));
}

test "redirected CLI output preserves and advances inherited file offsets" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(tio, "out", .{ .read = true });
    defer file.close(tio);
    try file.writeStreamingAll(tio, "earlier line\n");
    var child = try std.process.spawn(tio, .{
        .argv = &.{ "zig-out/bin/coppiz", "--version" },
        .stdout = .{ .file = file },
        .stderr = .ignore,
        .stdin = .ignore,
    });
    const term = try child.wait(tio);
    try std.testing.expect(term == .exited and term.exited == 0);
    try file.writeStreamingAll(tio, "after version\n");
    const expected = std.fmt.comptimePrint(
        "earlier line\n{f}\nafter version\n",
        .{coppiz.version},
    );
    var buf: [128]u8 = undefined;
    const n = try file.readPositionalAll(tio, &buf, 0);
    try std.testing.expectEqualStrings(expected, buf[0..n]);
}

test "redirected CLI output leaves earlier diagnostics intact" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(tio, "errors", .{ .read = true });
    defer file.close(tio);
    try file.writeStreamingAll(tio, "earlier error\n");
    var child = try std.process.spawn(tio, .{
        .argv = &.{ "zig-out/bin/coppiz", "invalid-command" },
        .stdout = .ignore,
        .stderr = .{ .file = file },
        .stdin = .ignore,
    });
    const term = try child.wait(tio);
    try std.testing.expect(term == .exited and term.exited != 0);
    var buf: [32]u8 = undefined;
    const n = try file.readPositionalAll(tio, &buf, 0);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..n], "earlier error\ncoppiz "));
}

test "hosts can probe version, usage and capabilities without a journal" {
    var bt = try BinTest.init();
    defer bt.deinit();
    const version = try std.fmt.allocPrint(test_alloc, "{f}", .{coppiz.version});
    defer test_alloc.free(version);
    for ([_][]const u8{ "--version", "version" }) |arg| {
        const out = try bt.run(&.{arg});
        defer test_alloc.free(out);
        try std.testing.expectEqual(version.len + 1, out.len);
        try std.testing.expectEqualStrings(version, out[0..version.len]);
        try std.testing.expectEqual(@as(u8, '\n'), out[version.len]);
    }
    for ([_][]const u8{ "--help", "-h", "help" }) |arg| {
        const out = try bt.run(&.{arg});
        defer test_alloc.free(out);
        try std.testing.expect(std.mem.find(u8, out, "coppiz --capabilities") != null);
        try std.testing.expect(std.mem.find(u8, out, " --payload-file PATH|-\n") != null);
    }
    const out = try bt.run(&.{"--capabilities"});
    defer test_alloc.free(out);
    const parsed = try std.json.parseFromSlice(struct {
        version: []const u8,
        features: []const []const u8,
    }, test_alloc, out, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings(version, parsed.value.version);
    for ([_][]const u8{
        "append.stdin",
        "append.batch",
        "append.batch.ready",
        "append.batch.prefix",
        "append.batch.read-first",
        "read.length-prefixed",
    }) |required| {
        for (parsed.value.features) |feature| {
            if (std.mem.eql(u8, required, feature)) break;
        } else return error.MissingCapability;
    }
}

test "append-batch acknowledges only complete frames and stops on the first bad frame" {
    var bt = try BinTest.init();
    defer bt.deinit();
    test_alloc.free(try bt.run(&.{ "init", "--dir", bt.dir, "--journal", "main" }));
    const path = try std.fs.path.join(test_alloc, &.{ bt.dir, "batch" });
    defer test_alloc.free(path);
    const args = [_][]const u8{
        "append-batch", "--dir", bt.dir, "--journal", "main", "--payload-file", path,
    };
    const binary = "\x00\x00\x00\x04a\x00b\n";
    const empty = "\x00\x00\x00\x00";
    try std.Io.Dir.cwd().writeFile(tio, .{ .sub_path = path, .data = binary ++ empty });
    const acks = try bt.run(&args);
    defer test_alloc.free(acks);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, acks, "\n"));
    try std.testing.expect(std.mem.endsWith(u8, acks, ":2\n"));
    const read = try bt.run(&.{ "read", "--dir", bt.dir, "--journal", "main" });
    defer test_alloc.free(read);
    try std.testing.expect(std.mem.find(u8, read, " data a\x00b\n\n1:2 ") != null);
    try std.testing.expect(std.mem.endsWith(u8, read, " data \n"));

    for ([_][]const u8{
        binary ++ "\x00\x00",
        binary ++ "\x00\x00\x00\x03ab",
        binary ++ "\xff\xff\xff\xff" ++ empty,
    }) |input| {
        try std.Io.Dir.cwd().writeFile(tio, .{ .sub_path = path, .data = input });
        const result = try bt.runRaw(&args);
        defer test_alloc.free(result.out);
        try std.testing.expect(result.code != 0);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.out, "\n"));
    }
    const head = try bt.run(&.{ "head", "--dir", bt.dir, "--journal", "main" });
    defer test_alloc.free(head);
    try std.testing.expectEqualStrings("1:5\n", head);
}

test "batch readiness follows journal validation and optional framed history" {
    var bt = try BinTest.init();
    defer bt.deinit();
    test_alloc.free(try bt.run(&.{ "init", "--dir", bt.dir, "--journal", "main" }));
    const path = try std.fs.path.join(test_alloc, &.{ bt.dir, "empty-batch" });
    defer test_alloc.free(path);
    try std.Io.Dir.cwd().writeFile(tio, .{ .sub_path = path, .data = "" });
    const args = [_][]const u8{
        "append-batch", "--dir", bt.dir, "--journal", "main", "--payload-file", path,
    };
    const ready = try bt.run(&(args ++ .{"--ready"}));
    defer test_alloc.free(ready);
    try std.testing.expectEqualStrings("READY\n", ready);
    const empty = try bt.run(&args);
    defer test_alloc.free(empty);
    try std.testing.expectEqualStrings("", empty);
    const missing = try bt.runRaw(&.{
        "append-batch", "--ready", "--dir", bt.dir, "--journal", "no", "--payload-file", path,
    });
    defer test_alloc.free(missing.out);
    try std.testing.expect(missing.code != 0);
    try std.testing.expectEqualStrings("", missing.out);
    const id = try bt.run(&.{
        "append", "--dir", bt.dir, "--journal", "main", "--payload", "READY\n",
    });
    defer test_alloc.free(id);
    try std.testing.expect(std.mem.endsWith(u8, id, ":1\n"));
    const history = try bt.run(&.{
        "read",            "--dir",             bt.dir, "--journal", "main", "--length-prefixed",
        "--include-stale", "--include-expired",
    });
    defer test_alloc.free(history);
    const combined = try bt.run(&(args ++ .{ "--ready", "--read-first" }));
    defer test_alloc.free(combined);
    try std.testing.expect(std.mem.startsWith(u8, combined, history));
    try std.testing.expectEqualStrings("\x00\x00\x00\x00READY\n", combined[history.len..]);
}

test "a captured prefix verifies after another append and refuses truncation" {
    var bt = try BinTest.init();
    defer bt.deinit();
    test_alloc.free(try bt.run(&.{ "init", "--dir", bt.dir, "--journal", "main" }));
    const path = try std.fs.path.join(test_alloc, &.{ bt.dir, "input" });
    defer test_alloc.free(path);
    try std.Io.Dir.cwd().writeFile(tio, .{
        .sub_path = path,
        .data = "\x00\x00\x00\x01a\xff\xff\xff\xff\x00\x00\x00\x01b",
    });
    const replies = try bt.run(&.{
        "append-batch", "--prefix", "--dir", bt.dir, "--journal", "main", "--payload-file", path,
    });
    defer test_alloc.free(replies);
    var lines = std.mem.splitScalar(u8, replies, '\n');
    try std.testing.expect(std.mem.endsWith(u8, lines.next().?, ":1"));
    const token = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, token, "PREFIX 1:1 "));
    try std.testing.expect(std.mem.endsWith(u8, lines.next().?, ":2"));
    try std.Io.Dir.cwd().writeFile(tio, .{ .sub_path = path, .data = token });
    const args = [_][]const u8{
        "verify-prefix", "--dir", bt.dir, "--journal", "main", "--token-file", path,
    };
    const result = try bt.run(&args);
    defer test_alloc.free(result);
    const size = std.mem.readInt(u32, result[0..4], .big);
    try std.testing.expect(std.mem.endsWith(u8, result[4..][0..size], " data a"));
    try std.testing.expectEqualStrings("\x00\x00\x00\x00VERIFIED 1:1\n", result[4 + size ..]);
    const id = blk: {
        const node = try openNode(test_alloc, tio, bt.dir);
        defer node.deinit();
        break :blk node.journalIdByName("main").?;
    };
    const file_name = try std.fmt.allocPrint(test_alloc, "{s}/{x}/seg-00000001", .{ bt.dir, id });
    defer test_alloc.free(file_name);
    const file = try std.Io.Dir.cwd().openFile(tio, file_name, .{ .mode = .read_write });
    defer file.close(tio);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(1, try file.readPositionalAll(tio, &byte, 59));
    byte[0] ^= 1;
    try file.writePositionalAll(tio, &byte, 59);
    const corrupt = try bt.runRaw(&args);
    defer test_alloc.free(corrupt.out);
    try std.testing.expect(corrupt.code != 0);
    try std.testing.expect(std.mem.find(u8, corrupt.out, "VERIFIED") == null);
    byte[0] ^= 1;
    try file.writePositionalAll(tio, &byte, 59);
    try file.setLength(tio, 60);
    const failed = try bt.runRaw(&args);
    defer test_alloc.free(failed.out);
    try std.testing.expect(failed.code != 0);
    try std.testing.expectEqual(@as(u64, 60), try file.length(tio));
    try std.testing.expect(std.mem.find(u8, failed.out, "VERIFIED") == null);
}

test "group commit orders replies, permits singles and rejects short groups before writing" {
    var bt = try BinTest.init();
    defer bt.deinit();
    test_alloc.free(try bt.run(&.{ "init", "--dir", bt.dir, "--journal", "main" }));
    const path = try std.fs.path.join(test_alloc, &.{ bt.dir, "input" });
    defer test_alloc.free(path);
    const args = [_][]const u8{
        "append-batch", "--group", "--dir", bt.dir, "--journal", "main", "--payload-file", path,
    };
    const pair = "\xff\xff\xff\xfe\x00\x00\x00\x02";
    const frame = "\x00\x00\x00\x01x";
    try std.Io.Dir.cwd().writeFile(tio, .{ .sub_path = path, .data = pair ++ frame ++ "\x00" });
    const bad = try bt.runRaw(&args);
    defer test_alloc.free(bad.out);
    try std.testing.expect(bad.code != 0);
    try std.testing.expectEqualStrings("", bad.out);
    try std.Io.Dir.cwd().writeFile(tio, .{
        .sub_path = path,
        .data = pair ++ frame ++ "\x00\x00\x00\x00" ++ frame,
    });
    const result = try bt.run(&args);
    defer test_alloc.free(result);
    var lines = std.mem.splitScalar(u8, result, '\n');
    for ([_][]const u8{ ":1", ":2", ":3" }) |suffix| {
        try std.testing.expect(std.mem.endsWith(u8, lines.next().?, suffix));
    }
    try std.testing.expectEqualStrings("", lines.rest());
    const history = try bt.run(&.{ "read", "--dir", bt.dir, "--journal", "main" });
    defer test_alloc.free(history);
    try std.testing.expectEqual(3, std.mem.count(u8, history, " data "));
}

test "restart streams only the verified suffix and refuses a changed checkpoint" {
    var bt = try BinTest.init();
    defer bt.deinit();
    test_alloc.free(try bt.run(&.{ "init", "--dir", bt.dir, "--journal", "main" }));
    const path = try std.fs.path.join(test_alloc, &.{ bt.dir, "input" });
    defer test_alloc.free(path);
    const saved = try std.fs.path.join(test_alloc, &.{ bt.dir, "trusted" });
    defer test_alloc.free(saved);
    const args = [_][]const u8{
        "append-batch",   "--ready", "--read-first", "--checkpoint",
        "--dir",          bt.dir,    "--journal",    "main",
        "--payload-file", path,
    };
    try std.Io.Dir.cwd().writeFile(tio, .{
        .sub_path = path,
        .data = "\x00\x00\x00\x01a\xff\xff\xff\xfd\x00\x00\x00\x01b",
    });
    const replies = try bt.run(&args);
    defer test_alloc.free(replies);
    var lines = std.mem.splitScalar(u8, replies, '\n');
    try std.testing.expectEqualStrings("\x00\x00\x00\x00READY", lines.next().?);
    try std.testing.expect(std.mem.endsWith(u8, lines.next().?, ":1"));
    const token = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, token, "CHECKPOINT 1:1 "));
    try std.Io.Dir.cwd().writeFile(tio, .{ .sub_path = saved, .data = token });
    try std.Io.Dir.cwd().writeFile(tio, .{ .sub_path = path, .data = "\x00\x00\x00\x01c" });
    const restart = args ++ .{ "--resume-file", saved };
    const out = try bt.run(&restart);
    defer test_alloc.free(out);
    const size = std.mem.readInt(u32, out[0..4], .big);
    try std.testing.expect(std.mem.endsWith(u8, out[4..][0..size], " data b"));
    try std.testing.expect(std.mem.startsWith(u8, out[4 + size ..], "\x00\x00\x00\x00READY\n"));
    try std.testing.expect(std.mem.endsWith(u8, out, ":3\n"));
    const bad = try test_alloc.dupe(u8, token);
    defer test_alloc.free(bad);
    bad[16] ^= 1;
    try std.Io.Dir.cwd().writeFile(tio, .{ .sub_path = saved, .data = bad });
    const failed = try bt.runRaw(&restart);
    defer test_alloc.free(failed.out);
    try std.testing.expect(failed.code != 0);
    try std.testing.expectEqualStrings("", failed.out);
    const all = try bt.run(&.{ "read", "--dir", bt.dir, "--journal", "main" });
    defer test_alloc.free(all);
    try std.testing.expectEqual(3, std.mem.count(u8, all, " data "));

    try std.Io.Dir.cwd().writeFile(tio, .{ .sub_path = saved, .data = token });
    const jid = blk: {
        const node = try openNode(test_alloc, tio, bt.dir);
        defer node.deinit();
        break :blk node.journalIdByName("main").?;
    };
    const name = try std.fmt.allocPrint(test_alloc, "{s}/{x}/seg-00000001", .{ bt.dir, jid });
    defer test_alloc.free(name);
    const file = try std.Io.Dir.cwd().openFile(tio, name, .{ .mode = .read_write });
    defer file.close(tio);
    const end = try file.length(tio);
    for ([_]u64{ end - 1, 60 }) |offset| {
        var byte: [1]u8 = undefined;
        try std.testing.expectEqual(1, try file.readPositionalAll(tio, &byte, offset));
        byte[0] ^= 1;
        try file.writePositionalAll(tio, &byte, offset);
        const corrupt = try bt.runRaw(&restart);
        defer test_alloc.free(corrupt.out);
        try std.testing.expect(corrupt.code != 0);
        try std.testing.expectEqualStrings("", corrupt.out);
        try std.testing.expectEqual(end, try file.length(tio));
        byte[0] ^= 1;
        try file.writePositionalAll(tio, &byte, offset);
    }
}

test "resumed writer captures full audit through a position before later writes" {
    var bt = try BinTest.init();
    defer bt.deinit();
    test_alloc.free(try bt.run(&.{ "init", "--dir", bt.dir, "--journal", "main" }));
    const path = try std.fs.path.join(test_alloc, &.{ bt.dir, "input" });
    defer test_alloc.free(path);
    const saved = try std.fs.path.join(test_alloc, &.{ bt.dir, "saved" });
    defer test_alloc.free(saved);
    const args = [_][]const u8{
        "append-batch", "--ready", "--read-first", "--checkpoint", "--group",
        "--dir",        bt.dir,    "--journal",    "main",         "--payload-file",
        path,
    };
    const frame = "\x00\x00\x00\x01";
    try std.Io.Dir.cwd().writeFile(tio, .{
        .sub_path = path,
        .data = frame ++ "a\xff\xff\xff\xfd" ++ frame ++ "b",
    });
    const first = try bt.run(&args);
    defer test_alloc.free(first);
    var lines = std.mem.splitScalar(u8, first, '\n');
    _ = lines.next();
    _ = lines.next();
    try std.Io.Dir.cwd().writeFile(tio, .{ .sub_path = saved, .data = lines.next().? });
    try std.Io.Dir.cwd().writeFile(tio, .{
        .sub_path = path,
        .data = "\xff\xff\xff\xff" ++ frame ++ "c",
    });
    const replies = try bt.run(&(args ++ .{ "--resume-file", saved, "--prefix" }));
    defer test_alloc.free(replies);
    const n = std.mem.readInt(u32, replies[0..4], .big);
    try std.testing.expect(std.mem.endsWith(u8, replies[4..][0..n], " data b"));
    const start = replies[4 + n ..];
    try std.testing.expect(std.mem.startsWith(u8, start, "\x00\x00\x00\x00READY\nPREFIX 1:2 "));
    const token = std.mem.sliceTo(start[10..], '\n');
    try std.testing.expect(token.len < 4096);
    try std.testing.expect(std.mem.endsWith(u8, replies, ":3\n"));
    try std.Io.Dir.cwd().writeFile(tio, .{ .sub_path = saved, .data = token });
    const audit = try bt.run(&.{
        "verify-prefix", "--dir", bt.dir, "--journal", "main", "--token-file", saved,
    });
    defer test_alloc.free(audit);
    var rest = audit;
    for ([_][]const u8{ " data a", " data b" }) |suffix| {
        const size = std.mem.readInt(u32, rest[0..4], .big);
        try std.testing.expect(std.mem.endsWith(u8, rest[4..][0..size], suffix));
        rest = rest[4 + size ..];
    }
    try std.testing.expectEqualStrings("\x00\x00\x00\x00VERIFIED 1:2\n", rest);
}

test "an acknowledgement never waits for the next frame, and a group's leave together" {
    var bt = try BinTest.init();
    defer bt.deinit();
    test_alloc.free(try bt.run(&.{ "init", "--dir", bt.dir, "--journal", "main" }));
    var child = try std.process.spawn(tio, .{
        .argv = &.{
            "zig-out/bin/coppiz", "append-batch", "--dir",          bt.dir, "--group",
            "--journal",          "main",         "--payload-file", "-",
        },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(tio);
    const in = child.stdin.?;
    var buf: [16384]u8 = undefined;
    // Two whole frames and half of a third: both IDs arrive regardless.
    try in.writeStreamingAll(tio, "\x00\x00\x00\x01a\x00\x00\x00\x01b\x00\x00\x00\x02c");
    var n: usize = 0;
    while (std.mem.count(u8, buf[0..n], "\n") < 2)
        n += try child.stdout.?.readStreaming(tio, &.{buf[n..]});
    try std.testing.expect(std.mem.endsWith(u8, buf[0..n], ":2\n"));
    try in.writeStreamingAll(tio, "d");
    n = try child.stdout.?.readStreaming(tio, &.{&buf});
    try std.testing.expect(std.mem.endsWith(u8, buf[0..n], ":3\n"));
    const empty: [4 * 256]u8 = @splat(0);
    try in.writeStreamingAll(tio, "\xff\xff\xff\xfe\x00\x00\x01\x00" ++ empty);
    n = try child.stdout.?.readStreaming(tio, &.{&buf});
    try std.testing.expectEqual(256, std.mem.count(u8, buf[0..n], "\n"));
    try std.testing.expect(std.mem.endsWith(u8, buf[0..n], ":259\n"));
    in.close(tio);
    child.stdin = null;
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(tio));
}

test "batch payloads straddle and exceed the input buffer intact" {
    var bt = try BinTest.init();
    defer bt.deinit();
    test_alloc.free(try bt.run(&.{ "init", "--dir", bt.dir, "--journal", "main" }));
    const path = try std.fs.path.join(test_alloc, &.{ bt.dir, "input" });
    defer test_alloc.free(path);
    const sizes = [_]u32{ 100_000, 100_001, stdin_buf.len, 7, stdin_buf.len + 1, 99_999, 0 };
    var input = std.ArrayListUnmanaged(u8).empty;
    defer input.deinit(test_alloc);
    var random = std.Random.DefaultPrng.init(1);
    for ([_]bool{ false, true }) |group| {
        if (group) try input.appendSlice(test_alloc, "\xff\xff\xff\xfe\x00\x00\x00\x07");
        for (sizes) |size| {
            var len: [4]u8 = undefined;
            std.mem.writeInt(u32, &len, size, .big);
            try input.appendSlice(test_alloc, &len);
            random.random().bytes(try input.addManyAsSlice(test_alloc, size));
        }
    }
    try std.Io.Dir.cwd().writeFile(tio, .{ .sub_path = path, .data = input.items });
    const acks = try bt.run(&.{
        "append-batch", "--group", "--dir", bt.dir, "--journal", "main", "--payload-file", path,
    });
    defer test_alloc.free(acks);
    try std.testing.expectEqual(2 * sizes.len, std.mem.count(u8, acks, "\n"));
    const history = try bt.run(&.{
        "read", "--dir", bt.dir, "--journal", "main", "--length-prefixed",
    });
    defer test_alloc.free(history);
    var rest: []const u8 = history;
    var sent: []const u8 = input.items;
    for (0..2 * sizes.len) |i| {
        if (i == sizes.len) sent = sent[8..];
        const size = sizes[i % sizes.len];
        const len = std.mem.readInt(u32, rest[0..4], .big);
        try std.testing.expect(std.mem.endsWith(u8, rest[4..][0..len], sent[4..][0..size]));
        rest = rest[4 + len ..];
        sent = sent[4 + size ..];
    }
    try std.testing.expectEqual(0, rest.len);
}
