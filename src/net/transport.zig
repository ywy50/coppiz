//! The transport seam (PRD 0003 phase 4): where a frame goes over a socket.
//! The node loop is written against `Conn`, `Listener` and `Transport` — a
//! frame-level byte stream, an accept side, and a dial side — so a test can
//! swap the TCP sockets for the in-memory `Hub` fabric. That is the OQ 27
//! shape: the same loop code runs under the simulator's transport, and a
//! partition in a test is just a closed hub edge.
//!
//! `Conn` is frame-level: `recv` returns one whole frame body (the framing
//! lives inside each implementation, over its byte source) and `send` writes
//! one whole frame. `error.EndOfStream` from `recv` means the peer closed.

const std = @import("std");
const net = std.Io.net;
const framing = @import("framing.zig");

/// A connected byte-stream pair with framing: one frame per recv/send.
/// `close` is the sole destructor — every implementation frees itself.
pub const Conn = struct {
    ctx: *anyopaque,
    recv_frame: *const fn (
        ctx: *anyopaque,
        io: std.Io,
        allocator: std.mem.Allocator,
    ) RecvError![]u8,
    /// See `recvUntil`; an implementation that cannot bound a read leaves it out.
    recv_until_fn: ?*const fn (
        ctx: *anyopaque,
        io: std.Io,
        allocator: std.mem.Allocator,
        deadline: std.Io.Timeout,
    ) RecvUntilError!?[]u8 = null,
    send_frame: *const fn (ctx: *anyopaque, io: std.Io, body: []const u8) SendError!void,
    shutdown_fn: *const fn (ctx: *anyopaque, io: std.Io) void,
    close_fn: *const fn (ctx: *anyopaque, io: std.Io) void,
    /// See `sendAll`.
    send_frames: ?*const fn (
        ctx: *anyopaque,
        io: std.Io,
        bodies: []const []const u8,
    ) SendError!void = null,

    pub fn recv(self: *const Conn, io: std.Io, allocator: std.mem.Allocator) RecvError![]u8 {
        return self.recv_frame(self.ctx, io, allocator);
    }

    /// `recv` that gives up with `error.Timeout` when the whole frame has not
    /// arrived by `deadline`, however steadily its bytes trickle in. The
    /// stream is shut down at that moment and what had arrived by then is
    /// still used, so a frame landing in the same instant is delivered - on a
    /// connection of no further use. Null, with nothing read, when this
    /// connection or this `Io` cannot bound a read; the caller then needs a
    /// second task.
    pub fn recvUntil(
        self: *const Conn,
        io: std.Io,
        allocator: std.mem.Allocator,
        deadline: std.Io.Timeout,
    ) RecvUntilError!?[]u8 {
        const recv_until = self.recv_until_fn orelse return null;
        return recv_until(self.ctx, io, allocator, deadline);
    }

    pub fn send(self: *const Conn, io: std.Io, body: []const u8) SendError!void {
        return self.send_frame(self.ctx, io, body);
    }

    /// Sends several frames, in order, in one write where the implementation
    /// has a way to.
    pub fn sendAll(self: *const Conn, io: std.Io, bodies: []const []const u8) SendError!void {
        if (bodies.len != 1) if (self.send_frames) |f| return f(self.ctx, io, bodies);
        for (bodies) |body| try self.send(io, body);
    }

    /// Tears the byte stream down (waking a blocked reader) without freeing
    /// the connection; the reader's peer-gone notice is what destroys it.
    /// The loop uses this so it never frees a conn its reader is using.
    pub fn shutdown(self: *const Conn, io: std.Io) void {
        self.shutdown_fn(self.ctx, io);
    }

    /// The sole destructor; only safe once the reader task has exited, and
    /// safe exactly once. It frees the connection, so a second call is a
    /// use-after-free rather than a no-op - a `closed` flag on the
    /// connection cannot say otherwise, because the flag is inside what the
    /// first call freed (bug 2026-08-29-close-guard-in-freed-allocation).
    pub fn close(self: *const Conn, io: std.Io) void {
        self.close_fn(self.ctx, io);
    }
};

/// What a frame send may fail with (the superset of every implementation's
/// errors; a pipe send, which never fails, coerces up).
pub const SendError = error{ SendFailed, OversizedFrame } || std.Io.Writer.Error;

/// What a frame recv may fail with.
pub const RecvError = framing.ReadError;

/// What a frame recv with a deadline may fail with.
pub const RecvUntilError = RecvError || error{ Timeout, Canceled };

/// The accept side of a transport. `accept` blocks until a dialer connects.
pub const Listener = struct {
    ctx: *anyopaque,
    accept_fn: *const fn (ctx: *anyopaque, io: std.Io) anyerror!Conn,
    close_fn: *const fn (ctx: *anyopaque, io: std.Io) void,

    pub fn accept(self: *const Listener, io: std.Io) anyerror!Conn {
        return self.accept_fn(self.ctx, io);
    }

    /// The sole destructor, and safe exactly once. An implementation may
    /// not free the listener out from under an `accept` that is already in
    /// flight: `accept_fn` dereferences `ctx` before it reaches anything
    /// else, so a close racing a blocked accept would hand that read freed
    /// memory. The accept must instead observe the close and refuse
    /// (bug 2026-08-31-hub-listener-freed-under-accept).
    pub fn close(self: *const Listener, io: std.Io) void {
        self.close_fn(self.ctx, io);
    }
};

/// The dial side of a transport: `connect(address)` returns a connected
/// `Conn` (or a refusal). TCP parses `address` as host:port; the hub routes
/// by the same string.
pub const Transport = struct {
    ctx: *anyopaque,
    connect_fn: *const fn (
        ctx: *anyopaque,
        io: std.Io,
        allocator: std.mem.Allocator,
        address: []const u8,
    ) anyerror!Conn,
    deinit_fn: *const fn (ctx: *anyopaque) void,

    pub fn connect(
        self: *const Transport,
        io: std.Io,
        allocator: std.mem.Allocator,
        address: []const u8,
    ) anyerror!Conn {
        return self.connect_fn(self.ctx, io, allocator, address);
    }

    pub fn deinit(self: *const Transport) void {
        self.deinit_fn(self.ctx);
    }
};

// ---------------------------------------------------------------------------
// TCP
// ---------------------------------------------------------------------------

/// Turns Nagle's algorithm off. Every frame leaves in one write, so there is
/// nothing for it to merge; all it does is hold a small frame back until the
/// previous one is acknowledged, which a peer with nothing to say puts off for
/// 40 ms. A socket that refuses the option still works, so the answer is
/// ignored - and not taken through `std.posix.setsockopt`, which calls the
/// EINVAL macOS gives for an already disconnected socket unreachable.
fn sendAtOnce(socket: net.Socket) void {
    if (@import("builtin").os.tag == .windows) return;
    const on: c_int = 1;
    _ = std.posix.system.setsockopt(
        socket.handle,
        std.posix.IPPROTO.TCP,
        std.posix.TCP.NODELAY,
        std.mem.asBytes(&on),
        @sizeOf(c_int),
    );
}

/// Reads what a connection's own reader would, over the same buffer, until a
/// deadline. The deadline is met the way the client met it with a second task:
/// the stream is shut down at that moment, what had arrived by then is still
/// used, and a frame that is not whole after that is the timeout.
const TimedReader = struct {
    io: std.Io,
    stream: net.Stream,
    interface: std.Io.Reader,
    /// `.none` once the stream has been shut down.
    deadline: std.Io.Timeout,
    /// Why it was, if it was.
    stopped: ?error{ Timeout, Canceled } = null,

    /// `std.Io.Uring` and `std.Io.Dispatch` panic on a socket read with a
    /// timeout ("TODO implement batched net_read"), so only the threaded `Io`
    /// is asked for one. A host that limits its tasks keeps the read that
    /// asks for a task, with what that does when it cannot have one.
    fn canTime(io: std.Io) bool {
        const threaded = std.Io.Threaded.global_single_threaded.io();
        if (@import("builtin").single_threaded or io.vtable != threaded.vtable) return false;
        const pool: *const std.Io.Threaded = @ptrCast(@alignCast(io.userdata));
        return pool.concurrent_limit == .unlimited;
    }

    fn stop(self: *TimedReader, why: error{ Timeout, Canceled }) void {
        self.stopped = why;
        self.deadline = .none;
        self.stream.shutdown(self.io, .both) catch {};
    }

    fn streamImpl(
        io_r: *std.Io.Reader,
        io_w: *std.Io.Writer,
        limit: std.Io.Limit,
    ) std.Io.Reader.StreamError!usize {
        var data: [1][]u8 = .{limit.slice(try io_w.writableSliceGreedy(1))};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const self: *TimedReader = @alignCast(@fieldParentPtr("interface", io_r));
        var buffers: [8][]u8 = undefined;
        const count, const asked = try io_r.writableVector(&buffers, data);
        const read: std.Io.Operation = .{ .net_read = .{
            .socket_handle = self.stream.socket.handle,
            .data = buffers[0..count],
        } };
        const result = while (true) {
            // The clock decides, not `poll`, which rounds its wait down to a
            // millisecond and reports data that is there however late it is.
            if (self.deadline.toDurationFromNow(self.io)) |left| {
                if (left.raw.nanoseconds <= 0) self.stop(error.Timeout);
            }
            break self.io.operateTimeout(read, self.deadline) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => {
                    self.stop(error.Canceled);
                    continue;
                },
                error.ConcurrencyUnavailable => self.io.operate(read) catch
                    return error.ReadFailed,
            };
        };
        const n = (result.net_read catch return error.ReadFailed).data_len;
        if (n == 0) return error.EndOfStream;
        // Bytes past the caller's slices landed in the reader's own buffer.
        io_r.end += n -| asked;
        return @min(n, asked);
    }
};

/// A connected TCP stream. Owned by whoever accepted or dialed it; `close`
/// frees it.
pub const TcpConn = struct {
    allocator: std.mem.Allocator,
    stream: net.Stream,
    /// The read buffer and the reader over it belong to the connection, not
    /// to one `recvFrame` call. A socket read is greedy: `Stream.Reader`
    /// hands the kernel both the caller's slice and its own buffer, and
    /// keeps whatever came back beyond what was asked for
    /// (`std.Io.net`'s `readVec`: `if (n > data_size) r.interface.end +=
    /// n - data_size`). TCP coalesces frames freely - the leader's tick
    /// sends a heartbeat and a slot broadcast back to back - so those extra
    /// bytes are routinely the start of the next frame. A per-call stack
    /// buffer threw them away *after* they had already been consumed from
    /// the socket: a whole frame lost is silent replication loss, and half a
    /// frame lost desynchronizes the stream, because the next read takes
    /// four arbitrary body bytes for a length prefix (bug
    /// 2026-08-29-tcp-recvframe-drops-buffered-bytes).
    ///
    /// `TcpConn` is always heap-allocated, so `read_buf`'s address is
    /// stable for the reader that points into it. The reader is built on
    /// first use because that is the first call that has an `Io`.
    read_buf: [4096]u8 = undefined,
    reader: ?net.Stream.Reader = null,

    fn recvFrame(ctx: *anyopaque, io: std.Io, allocator: std.mem.Allocator) framing.ReadError![]u8 {
        const self: *TcpConn = @ptrCast(@alignCast(ctx));
        if (self.reader == null) self.reader = self.stream.reader(io, &self.read_buf);
        return framing.readFrame(allocator, &self.reader.?.interface);
    }

    fn recvFrameUntil(
        ctx: *anyopaque,
        io: std.Io,
        allocator: std.mem.Allocator,
        deadline: std.Io.Timeout,
    ) RecvUntilError!?[]u8 {
        if (!TimedReader.canTime(io)) return null;
        const self: *TcpConn = @ptrCast(@alignCast(ctx));
        if (self.reader == null) self.reader = self.stream.reader(io, &self.read_buf);
        const in = &self.reader.?.interface;
        // Borrows the connection's buffer and gives it back as it leaves it,
        // so timed and untimed reads can follow each other.
        var timed = TimedReader{
            .io = io,
            .stream = self.stream,
            .interface = in.*,
            .deadline = deadline,
        };
        timed.interface.vtable = &.{
            .stream = TimedReader.streamImpl,
            .readVec = TimedReader.readVec,
        };
        defer {
            in.seek = timed.interface.seek;
            in.end = timed.interface.end;
        }
        return framing.readFrame(allocator, &timed.interface) catch |err|
            (timed.stopped orelse err);
    }

    fn sendFrame(ctx: *anyopaque, io: std.Io, body: []const u8) !void {
        const self: *TcpConn = @ptrCast(@alignCast(ctx));
        // Room for the length prefix alone: the body then does not fit, so
        // the writer hands the kernel both in one vectored write and the
        // body is never copied.
        var prefix: [framing.len_bytes]u8 = undefined;
        var writer = self.stream.writer(io, &prefix);
        try framing.writeFrame(&writer.interface, body);
        // An empty body leaves the prefix in the buffer.
        try writer.interface.flush();
    }

    fn sendFrames(ctx: *anyopaque, io: std.Io, bodies: []const []const u8) !void {
        const self: *TcpConn = @ptrCast(@alignCast(ctx));
        var buf: [16 * 1024]u8 = undefined;
        var writer = self.stream.writer(io, &buf);
        for (bodies) |body| try framing.writeFrame(&writer.interface, body);
        try writer.interface.flush();
    }

    /// Called exactly once; see `Conn.close`. The `closed` flag that used
    /// to guard this lived in the allocation the next line frees, so a
    /// second call read it back out of freed memory (bug
    /// 2026-08-29-close-guard-in-freed-allocation).
    fn closeFn(ctx: *anyopaque, io: std.Io) void {
        const self: *TcpConn = @ptrCast(@alignCast(ctx));
        self.stream.close(io);
        self.allocator.destroy(self);
    }

    fn shutdownFn(ctx: *anyopaque, io: std.Io) void {
        const self: *TcpConn = @ptrCast(@alignCast(ctx));
        self.stream.shutdown(io, .both) catch {};
    }

    pub fn conn(self: *TcpConn) Conn {
        return .{
            .ctx = self,
            .recv_frame = recvFrame,
            .recv_until_fn = recvFrameUntil,
            .send_frame = sendFrame,
            .shutdown_fn = shutdownFn,
            .close_fn = closeFn,
            .send_frames = sendFrames,
        };
    }
};

/// A listening TCP socket. Owned by the loop; `close` frees it.
pub const TcpListener = struct {
    allocator: std.mem.Allocator,
    server: net.Server,

    fn acceptFn(ctx: *anyopaque, io: std.Io) !Conn {
        const self: *TcpListener = @ptrCast(@alignCast(ctx));
        const stream = try self.server.accept(io);
        // A failed TcpConn allocation must not leak the OS socket (bug
        // 2026-08-29-tcp-conn-fd-leak-on-oom).
        errdefer stream.close(io);
        const conn = try self.allocator.create(TcpConn);
        errdefer self.allocator.destroy(conn);
        conn.* = .{ .allocator = self.allocator, .stream = stream };
        return conn.conn();
    }

    /// Called exactly once; see `Listener.close`.
    fn closeFn(ctx: *anyopaque, io: std.Io) void {
        const self: *TcpListener = @ptrCast(@alignCast(ctx));
        self.server.deinit(io);
        self.allocator.destroy(self);
    }

    pub fn listener(self: *TcpListener) Listener {
        return .{ .ctx = self, .accept_fn = acceptFn, .close_fn = closeFn };
    }
};

/// Dial-side TCP: `connect` parses host:port and dials.
pub const TcpTransport = struct {
    allocator: std.mem.Allocator,
    /// Off for a caller that always waits for the answer before it sends
    /// again: no frame of its is ever held back, so the option is a system
    /// call for nothing. See `sendAtOnce`.
    send_at_once: bool = true,

    fn connectFn(
        ctx: *anyopaque,
        io: std.Io,
        allocator: std.mem.Allocator,
        address: []const u8,
    ) !Conn {
        const self: *const TcpTransport = @ptrCast(@alignCast(ctx));
        const addr = try net.IpAddress.parseLiteral(address);
        const stream = try addr.connect(io, .{ .mode = .stream });
        // A failed TcpConn allocation must not leak the OS socket (bug
        // 2026-08-29-tcp-conn-fd-leak-on-oom).
        errdefer stream.close(io);
        if (self.send_at_once) sendAtOnce(stream.socket);
        const conn = try allocator.create(TcpConn);
        errdefer allocator.destroy(conn);
        conn.* = .{ .allocator = allocator, .stream = stream };
        return conn.conn();
    }

    fn deinitFn(_: *anyopaque) void {}

    pub fn transport(self: *const TcpTransport) Transport {
        return .{
            .ctx = @constCast(self),
            .connect_fn = connectFn,
            .deinit_fn = deinitFn,
        };
    }
};

/// Listens on `listen` (host:port), returning the accept side.
pub fn tcpListen(
    allocator: std.mem.Allocator,
    io: std.Io,
    listen: []const u8,
) !Listener {
    const addr = try net.IpAddress.parseLiteral(listen);
    // SO_REUSEADDR: a crashed serve's TIME_WAIT socket must not block the
    // restart (process-level tests restart servers on the same port).
    var server = try addr.listen(io, .{ .mode = .stream, .reuse_address = true });
    // A create failure must not leak the listening socket (the same class
    // as bug 2026-08-29-tcp-conn-fd-leak-on-oom, which fixed the dial and
    // accept sides but missed listen).
    errdefer server.deinit(io);
    // Accepted sockets inherit it, so this is once per listener.
    sendAtOnce(server.socket);
    const l = try allocator.create(TcpListener);
    errdefer allocator.destroy(l);
    l.* = .{ .allocator = allocator, .server = server };
    return l.listener();
}

// ---------------------------------------------------------------------------
// In-memory hub (tests and the simulator's transport)
// ---------------------------------------------------------------------------

/// How long `Direction.readInto` waits for a frame before it gives up.
///
/// The hub is the fabric the tests and the simulator run on, so an
/// unbounded wait here does not fail a test - it hangs the whole test
/// binary at 0% CPU, with nothing in the log naming the culprit (bug
/// 2026-08-31-hub-read-has-no-deadline). The `cluster.node` e2e tests are
/// already written to survive a failed read: they poll for convergence
/// against their own wall-clock deadline and read a read error as "not
/// converged yet". An untimed read defeats that, because the poll deadline
/// is checked only between reads, never during one.
///
/// The number is a backstop, not an SLA: far above every legitimate
/// in-suite wait (those convergence polls allow 20 s, and two e2e tests
/// sleep 2.5 s at a stretch), far below "forever". A `Direction` a test
/// builds itself may lower it.
pub const default_read_timeout_ms: i64 = 120_000;

/// One direction of a hub pipe: an ordered queue of frame bodies. `recv`
/// pops them; `send` (from the peer) appends. A `close` wakes the reader
/// with EndOfStream and later sends are discarded; a reader that waits
/// `read_timeout_ms` for a frame that never comes gets `error.Timeout`.
pub const Direction = struct {
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    /// Bumped under `mutex` by `push`, `pushFramed` and `close`, then
    /// published with `futexWake`. `readInto` snapshots it while it still
    /// holds the mutex and waits for that value to change, which is what
    /// makes the wait lost-wakeup-free: a writer that bumps between the
    /// unlock and the wait has already changed the value the wait compares
    /// against, so the wait returns at once.
    ///
    /// A counter rather than the `Io.Semaphore` this used to be, because a
    /// semaphore cannot carry a deadline - it has only `wait`,
    /// `waitUncancelable` and `post`, and `Io.Condition` has no timed wait
    /// either. `futexWaitTimeout` is the primitive that composes with one.
    /// Accessed atomically even under the mutex, because the waiter
    /// compares it without holding the lock.
    seq: u32 = 0,
    chunks: std.ArrayListUnmanaged([]u8) = .empty,
    closed: bool = false,
    /// Overridable so a test can pin the timeout in milliseconds rather
    /// than minutes.
    read_timeout_ms: i64 = default_read_timeout_ms,

    pub fn deinit(self: *Direction) void {
        for (self.chunks.items) |chunk| self.allocator.free(chunk);
        self.chunks.deinit(self.allocator);
    }

    /// Pushes a body, copying it into the hub's memory. No-op once closed -
    /// a closed direction is a closed connection, and the peer learns that
    /// from its own read, not from here.
    ///
    /// Reports `OutOfMemory` rather than dropping the frame. Both failure
    /// points used to `catch return`, so a frame the sender was told had
    /// been sent was never queued: no retry ran, and the receiver simply
    /// never saw it (bug 2026-08-31-hub-push-drops-frame-on-oom).
    pub fn push(self: *Direction, io: std.Io, body: []const u8) error{OutOfMemory}!void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed) return;
        const copy = try self.allocator.dupe(u8, body);
        errdefer self.allocator.free(copy);
        try self.chunks.append(self.allocator, copy);
        self.wake(io);
    }

    /// Pushes a header immediately followed by a body as one chunk: one
    /// lock, one copy, one wake, where two `push` calls would each pay
    /// all three. The reader already handles a combined chunk (a partial
    /// `readInto` re-bases the remainder). Reports `OutOfMemory` for the
    /// same reason `push` does.
    pub fn pushFramed(
        self: *Direction,
        io: std.Io,
        header: []const u8,
        body: []const u8,
    ) error{OutOfMemory}!void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed) return;
        const copy = try framing.allocUnfilled(self.allocator, header.len + body.len);
        errdefer self.allocator.free(copy);
        @memcpy(copy[0..header.len], header);
        @memcpy(copy[header.len..], body);
        try self.chunks.append(self.allocator, copy);
        self.wake(io);
    }

    pub fn close(self: *Direction, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed) return;
        self.closed = true;
        self.wake(io);
    }

    /// Wakes a reader waiting for data or a close. Called with `mutex`
    /// held: the waiter blocks on `seq`, never on the mutex, so waking it
    /// from inside the critical section costs it nothing.
    fn wake(self: *Direction, io: std.Io) void {
        _ = @atomicRmw(u32, &self.seq, .Add, 1, .release);
        io.futexWake(u32, &self.seq, std.math.maxInt(u32));
    }

    /// Reads up to `dest.len` bytes, blocking until data or a close.
    /// Returns 0 on a clean close with nothing left, and `error.Timeout`
    /// once `read_timeout_ms` has passed with neither.
    pub fn readInto(self: *Direction, io: std.Io, dest: []u8) !usize {
        // Converted to an absolute deadline once, on entry: the budget is
        // the total wait, not a fresh allowance handed out per wakeup.
        const budget: std.Io.Timeout = .{ .duration = .{
            .raw = std.Io.Duration.fromMilliseconds(self.read_timeout_ms),
            .clock = .awake,
        } };
        const deadline = budget.toDeadline(io);
        while (true) {
            self.mutex.lockUncancelable(io);
            if (self.chunks.items.len > 0) {
                const chunk = self.chunks.items[0];
                const n = @min(chunk.len, dest.len);
                @memcpy(dest[0..n], chunk[0..n]);
                if (n == chunk.len) {
                    const taken = self.chunks.orderedRemove(0);
                    self.mutex.unlock(io);
                    self.allocator.free(taken);
                    // An empty frame body (a legal zero-length frame) is
                    // data, not a close: keep reading instead of returning 0.
                    if (n == 0) continue;
                } else {
                    // A partial read must not store an interior slice of the
                    // allocation: a later full read would free it. Re-base
                    // the remainder into its own allocation first.
                    const remainder = self.allocator.dupe(u8, chunk[n..]) catch {
                        self.mutex.unlock(io);
                        return error.OutOfMemory;
                    };
                    self.allocator.free(chunk);
                    self.chunks.items[0] = remainder;
                    self.mutex.unlock(io);
                }
                return n;
            }
            const closed = self.closed;
            const expected = @atomicLoad(u32, &self.seq, .acquire);
            self.mutex.unlock(io);
            if (closed) return 0;
            try io.futexWaitTimeout(u32, &self.seq, expected, deadline);
            // `futexWaitTimeout` returns `Cancelable!void`, so an expiry is
            // indistinguishable from a spurious wakeup: the deadline is
            // checked here, the way `Io.Event.waitTimeout` checks its own.
            if (self.expired(io, deadline)) return error.Timeout;
        }
    }

    /// True once `deadline` has passed with nothing readable and no close.
    /// The last look happens under the lock, so data or a close landing in
    /// the same instant as the expiry is delivered rather than reported as
    /// a timeout.
    fn expired(self: *Direction, io: std.Io, deadline: std.Io.Timeout) bool {
        const left = deadline.toDurationFromNow(io) orelse return false;
        if (left.raw.nanoseconds > 0) return false;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.chunks.items.len == 0 and !self.closed;
    }
};

/// A hub pipe between a dialer and an endpoint. `out` carries dialer ->
/// endpoint data, `in` the reverse; both are owned by the hub and freed at
/// its deinit.
pub const Pipe = struct {
    out: Direction,
    in: Direction,
    /// The edge this pipe serves (owned by the hub), for `drop` to find it.
    from: []const u8,
    to: []const u8,
};

/// A `Conn` whose bytes travel through hub-owned directions.
pub const PipeConn = struct {
    allocator: std.mem.Allocator,
    in: *Direction,
    out: *Direction,

    fn recvFrame(ctx: *anyopaque, io: std.Io, allocator: std.mem.Allocator) framing.ReadError![]u8 {
        const self: *PipeConn = @ptrCast(@alignCast(ctx));
        var header: [framing.len_bytes]u8 = undefined;
        // A `Direction` read is bounded (`default_read_timeout_ms`), so a
        // frame that never arrives surfaces here as `error.ReadFailed`
        // rather than parking this task forever.
        var n = self.in.readInto(io, &header) catch return error.ReadFailed;
        if (n == 0) return error.EndOfStream;
        while (n < framing.len_bytes) {
            const more = self.in.readInto(io, header[n..]) catch return error.ReadFailed;
            if (more == 0) return error.EndOfStream;
            n += more;
        }
        const len = std.mem.readInt(u32, &header, .little);
        if (len > framing.max_body_bytes) return error.OversizedFrame;
        const body = try framing.allocUnfilled(allocator, len);
        var got: usize = 0;
        while (got < len) {
            const more = self.in.readInto(io, body[got..]) catch {
                allocator.free(body);
                return error.ReadFailed;
            };
            if (more == 0) {
                allocator.free(body);
                return error.EndOfStream;
            }
            got += more;
        }
        return body;
    }

    fn sendFrame(ctx: *anyopaque, io: std.Io, body: []const u8) !void {
        const self: *PipeConn = @ptrCast(@alignCast(ctx));
        if (body.len > framing.max_body_bytes) return error.OversizedFrame;
        var header: [framing.len_bytes]u8 = undefined;
        std.mem.writeInt(u32, &header, @intCast(body.len), .little);
        // A frame the hub cannot hold is a failed send, not a sent frame:
        // `SendError` has no OutOfMemory, and a real socket write would
        // surface the same class of failure as `SendFailed`.
        self.out.pushFramed(io, &header, body) catch return error.SendFailed;
    }

    fn shutdownFn(ctx: *anyopaque, io: std.Io) void {
        const self: *PipeConn = @ptrCast(@alignCast(ctx));
        // Close the directions (the reader wakes with EOF) without freeing.
        self.in.close(io);
        self.out.close(io);
    }

    /// Called exactly once; see `Conn.close`. The directions themselves
    /// are hub-owned and their own `closed` flags do survive, so closing
    /// them twice (via `shutdown` then `close`) stays a no-op.
    fn closeFn(ctx: *anyopaque, io: std.Io) void {
        const self: *PipeConn = @ptrCast(@alignCast(ctx));
        self.in.close(io);
        self.out.close(io);
        self.allocator.destroy(self);
    }

    pub fn conn(self: *PipeConn) Conn {
        return .{
            .ctx = self,
            .recv_frame = recvFrame,
            .send_frame = sendFrame,
            .shutdown_fn = shutdownFn,
            .close_fn = closeFn,
        };
    }
};

/// The in-memory fabric: nodes listen by name, dial each other by name, and
/// `drop` closes one directed edge (a partition) until `heal` reopens it.
/// Owns every pipe it creates; `deinit` frees them. Connection objects are
/// freed by their own `Conn.close`.
pub const Hub = struct {
    allocator: std.mem.Allocator,
    /// Guards `endpoints`, `dropped` and `pipes`. Every node dials from its
    /// own `dialMain` task, so `HubDialer.connectFn` runs concurrently with
    /// itself and with `listen`, `drop` and `heal` from the test thread.
    /// Two unsynchronised `pipes.append` calls that both grow each allocate
    /// a backing buffer and then write `items.ptr`; the second write wins
    /// and the first buffer has no owner left, which is the one leaked
    /// allocation of bug 2026-08-29-hub-pipes-append-unsynchronised. The
    /// two hash maps are the same class of race and are covered by the same
    /// lock. `Endpoint` keeps its own mutex for `pending`; this one is
    /// never held across an `Endpoint` call.
    mutex: std.Io.Mutex = .init,
    /// address -> pending-connection queue of an endpoint.
    endpoints: std.StringHashMapUnmanaged(*Endpoint) = .empty,
    /// Directed edges currently partitioned, keyed "from\x00to".
    dropped: std.StringHashMapUnmanaged(void) = .empty,
    pipes: std.ArrayListUnmanaged(*Pipe) = .empty,
    /// Endpoints whose listener has closed. They leave `endpoints` so the
    /// address can be listened on again, but they are not destroyed there:
    /// `connectFn` releases the hub lock before calling `pushConn`, so a
    /// dial that looked one up a moment earlier may still be inside it.
    /// The hub outlives every dial, so it frees them at `deinit`.
    retired: std.ArrayListUnmanaged(*Endpoint) = .empty,
    /// Listeners that have closed, for the same reason as `retired`, one
    /// hop earlier: `HubListener.acceptFn` dereferences the listener before
    /// it reaches the endpoint, so destroying it in `closeFn` freed the
    /// object an in-flight accept was about to read. `listen` reserves the
    /// slot, so retiring one at close cannot fail.
    retired_listeners: std.ArrayListUnmanaged(*HubListener) = .empty,

    pub const Endpoint = struct {
        allocator: std.mem.Allocator,
        mutex: std.Io.Mutex = .init,
        sem: std.Io.Semaphore = .{},
        pending: std.ArrayListUnmanaged(Conn) = .empty,
        closed: bool = false,

        pub fn deinit(self: *Endpoint, io: std.Io) void {
            // Unaccepted connections are closed, never leaked: a dial that
            // landed while the listener was closing has nobody to accept it.
            for (self.pending.items) |conn| conn.close(io);
            self.pending.deinit(self.allocator);
        }

        fn pushConn(self: *Endpoint, io: std.Io, conn: Conn) void {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.closed) {
                // Nobody will ever accept this dial; closing frees the
                // connection (and wakes the dialer's reader with EOF).
                conn.close(io);
                return;
            }
            self.pending.append(self.allocator, conn) catch {
                conn.close(io);
                return;
            };
            self.sem.post(io);
        }

        fn acceptConn(self: *Endpoint, io: std.Io) !Conn {
            while (true) {
                self.mutex.lockUncancelable(io);
                if (self.pending.items.len > 0) {
                    const conn = self.pending.orderedRemove(0);
                    self.mutex.unlock(io);
                    return conn;
                }
                const closed = self.closed;
                self.mutex.unlock(io);
                if (closed) return error.ConnectionRefused;
                try self.sem.wait(io);
            }
        }
    };

    pub fn init(allocator: std.mem.Allocator) Hub {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Hub, io: std.Io) void {
        var it = self.endpoints.iterator();
        while (it.next()) |kv| {
            kv.value_ptr.*.deinit(io);
            self.allocator.destroy(kv.value_ptr.*);
            self.allocator.free(kv.key_ptr.*);
        }
        self.endpoints.deinit(self.allocator);
        for (self.retired.items) |ep| {
            ep.deinit(io);
            self.allocator.destroy(ep);
        }
        self.retired.deinit(self.allocator);
        for (self.retired_listeners.items) |l| {
            self.allocator.free(l.address);
            self.allocator.destroy(l);
        }
        self.retired_listeners.deinit(self.allocator);
        var dit = self.dropped.keyIterator();
        while (dit.next()) |key| self.allocator.free(key.*);
        self.dropped.deinit(self.allocator);
        for (self.pipes.items) |pipe| {
            pipe.out.deinit();
            pipe.in.deinit();
            self.allocator.free(pipe.from);
            self.allocator.free(pipe.to);
            self.allocator.destroy(pipe);
        }
        self.pipes.deinit(self.allocator);
        self.* = undefined;
    }

    /// Registers `address` as a listenable endpoint. One listener per
    /// address; a second registration is refused with `AddressInUse` (a
    /// `put` overwrite would leak the first endpoint and orphan its
    /// listener).
    ///
    /// The allocator parameter is ignored, the way `HubDialer.connectFn`
    /// ignores its own: everything allocated here is the hub's, and
    /// `Hub.deinit` and `HubListener.closeFn` free all of it through
    /// `self.allocator`. Taking it from the caller instead handed a
    /// scratch allocator's memory to the wrong free (bug
    /// 2026-08-31-hub-listen-dialer-allocator-mismatch). It stays in the
    /// signature so no call site has to change, and because the shape - a
    /// hub owning what it hands out - is not something a caller can opt
    /// out of.
    pub fn listen(
        self: *Hub,
        io: std.Io,
        _: std.mem.Allocator,
        address: []const u8,
    ) !Listener {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.endpoints.contains(address)) return error.AddressInUse;
        const ep = try self.allocator.create(Endpoint);
        errdefer self.allocator.destroy(ep);
        ep.* = .{ .allocator = self.allocator };
        const l = try self.allocator.create(HubListener);
        errdefer self.allocator.destroy(l);
        const l_address = try self.allocator.dupe(u8, address);
        errdefer self.allocator.free(l_address);
        l.* = .{
            .hub = self,
            .address = l_address,
            .endpoint = ep,
        };
        const key = try self.allocator.dupe(u8, address);
        errdefer self.allocator.free(key);
        // Reserve the retirement slot now: `closeFn` returns void and has
        // no way to report a failed append, and falling back to destroying
        // the listener there is the use-after-free this list exists to
        // prevent.
        try self.retired_listeners.ensureUnusedCapacity(self.allocator, 1);
        // Last fallible step: once the map owns `ep` no errdefer above may
        // fire, or `Hub.deinit` would destroy an endpoint already freed.
        try self.endpoints.put(self.allocator, key, ep);
        return .{
            .ctx = l,
            .accept_fn = HubListener.acceptFn,
            .close_fn = HubListener.closeFn,
        };
    }

    fn edgeKey(allocator: std.mem.Allocator, from: []const u8, to: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}\x00{s}", .{ from, to });
    }

    /// The dial side bound to `from`: connects to any endpoint by name.
    /// The allocator parameter is ignored for the same reason `listen`
    /// ignores its own - `HubDialer.deinitFn` frees through
    /// `hub.allocator`.
    pub fn dialer(self: *Hub, _: std.mem.Allocator, from: []const u8) !Transport {
        const d = try self.allocator.create(HubDialer);
        errdefer self.allocator.destroy(d);
        const from_dup = try self.allocator.dupe(u8, from);
        d.* = .{ .hub = self, .from = from_dup };
        return .{
            .ctx = d,
            .connect_fn = HubDialer.connectFn,
            .deinit_fn = HubDialer.deinitFn,
        };
    }

    /// Partitions the directed edge `from -> to`: live connections on it get
    /// their `from -> to` direction closed (the reader wakes with
    /// EndOfStream) and new dials are refused until `heal`. Only the named
    /// direction is affected; a symmetric partition drops both ways.
    pub fn drop(
        self: *Hub,
        allocator: std.mem.Allocator,
        io: std.Io,
        from: []const u8,
        to: []const u8,
    ) !void {
        // `put` keeps the key the map already holds, so a second drop of the
        // same edge would hand its fresh key to nobody and leak it. Probe
        // first with a borrowed key, and only allocate an owned one when the
        // edge is not already dropped. The owned key is the hub's, since
        // `heal` and `deinit` are what free it.
        const probe = try edgeKey(allocator, from, to);
        defer allocator.free(probe);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.dropped.contains(probe)) {
            const key = try self.allocator.dupe(u8, probe);
            errdefer self.allocator.free(key);
            try self.dropped.put(self.allocator, key, {});
        }
        for (self.pipes.items) |pipe| {
            // A pipe's `out` carries dialer -> endpoint; `in` the reverse.
            // The named sender decides which direction closes.
            if (std.mem.eql(u8, pipe.from, from) and std.mem.eql(u8, pipe.to, to)) {
                pipe.out.close(io);
            } else if (std.mem.eql(u8, pipe.to, from) and std.mem.eql(u8, pipe.from, to)) {
                pipe.in.close(io);
            }
        }
    }

    pub fn heal(
        self: *Hub,
        io: std.Io,
        allocator: std.mem.Allocator,
        from: []const u8,
        to: []const u8,
    ) !void {
        const key = try edgeKey(allocator, from, to);
        defer allocator.free(key);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // remove() hands the stored key back; the map no longer owns it.
        if (self.dropped.fetchRemove(key)) |removed| self.allocator.free(removed.key);
    }

    pub fn isDropped(self: *Hub, io: std.Io, from: []const u8, to: []const u8) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.isDroppedLocked(from, to);
    }

    /// `isDropped` for a caller that already holds the hub lock; the mutex
    /// is not recursive, so `connectFn` cannot go through the public one.
    /// The key must match `edgeKey` (the drop side) byte for byte: a fixed
    /// stack buffer would overflow to "not dropped" for long address pairs,
    /// silently letting dials through a partitioned edge (bug
    /// 2026-08-30-hub-dropped-edge-long-address).
    fn isDroppedLocked(self: *Hub, from: []const u8, to: []const u8) bool {
        const key = std.fmt.allocPrint(self.allocator, "{s}\x00{s}", .{ from, to }) catch
            return false;
        defer self.allocator.free(key);
        return self.dropped.contains(key);
    }
};

const HubListener = struct {
    hub: *Hub,
    address: []const u8,
    endpoint: *Hub.Endpoint,

    fn acceptFn(ctx: *anyopaque, io: std.Io) !Conn {
        const self: *HubListener = @ptrCast(@alignCast(ctx));
        return self.endpoint.acceptConn(io);
    }

    /// Called exactly once; see `Listener.close`.
    fn closeFn(ctx: *anyopaque, io: std.Io) void {
        const self: *HubListener = @ptrCast(@alignCast(ctx));
        // Unregister first, so the address can be listened on again — a
        // node restarting in the fabric re-listens on the address it had,
        // and leaving the entry behind answered that with `AddressInUse`
        // for the life of the hub. The endpoint is retired rather than
        // destroyed: a dial that looked it up before the removal may still
        // be inside `pushConn`, which runs without the hub lock.
        retire: {
            self.hub.mutex.lockUncancelable(io);
            defer self.hub.mutex.unlock(io);
            const e = self.hub.endpoints.getEntry(self.address) orelse break :retire;
            const key = e.key_ptr.*;
            // Take the retirement slot before unregistering. If it cannot
            // be taken the endpoint stays in the map, owned by it, and the
            // address stays taken — the behaviour before this change, and
            // better than an endpoint owned by nothing.
            self.hub.retired.append(self.hub.allocator, e.value_ptr.*) catch break :retire;
            _ = self.hub.endpoints.remove(self.address);
            self.hub.allocator.free(key);
        }
        // Retire the listener rather than destroy it. `acceptFn` reads
        // `self.endpoint` off this object, so a concurrent accept that has
        // been scheduled but has not yet taken that field would read freed
        // memory - the endpoint retirement above protects the second hop of
        // the accept path and this protects the first. The slot was reserved
        // in `listen`, so the append cannot fail.
        {
            self.hub.mutex.lockUncancelable(io);
            defer self.hub.mutex.unlock(io);
            self.hub.retired_listeners.appendAssumeCapacity(self);
        }
        // The endpoint's `closed` is read under the endpoint mutex by pushConn and
        // acceptConn; a close racing an accept/dial must not be a data race.
        // The hub lock is released above: it is never held across an
        // `Endpoint` call.
        const ep_mutex = &self.endpoint.mutex;
        ep_mutex.lockUncancelable(io);
        defer ep_mutex.unlock(io);
        self.endpoint.closed = true;
        self.endpoint.sem.post(io);
    }
};

const HubDialer = struct {
    hub: *Hub,
    from: []const u8,

    fn connectFn(
        ctx: *anyopaque,
        io: std.Io,
        allocator: std.mem.Allocator,
        to: []const u8,
    ) !Conn {
        const self: *HubDialer = @ptrCast(@alignCast(ctx));
        // One critical section covers the drop check, the endpoint lookup
        // and the `pipes` append: concurrent dials otherwise race the array
        // list's growth and orphan one of the two backing buffers (bug
        // 2026-08-29-hub-pipes-append-unsynchronised). It is released before
        // `ep.pushConn`, which takes the endpoint's own mutex - the hub lock
        // is never held across an `Endpoint` call.
        self.hub.mutex.lockUncancelable(io);
        var hub_locked = true;
        errdefer if (hub_locked) self.hub.mutex.unlock(io);
        if (self.hub.isDroppedLocked(self.from, to)) {
            self.hub.mutex.unlock(io);
            hub_locked = false;
            return error.ConnectionRefused;
        }
        const ep = self.hub.endpoints.get(to) orelse {
            self.hub.mutex.unlock(io);
            hub_locked = false;
            return error.ConnectionRefused;
        };
        const hub_alloc = self.hub.allocator;
        const pipe = try hub_alloc.create(Pipe);
        errdefer hub_alloc.destroy(pipe);
        const from = try hub_alloc.dupe(u8, self.from);
        errdefer hub_alloc.free(from);
        const to_dup = try hub_alloc.dupe(u8, to);
        errdefer hub_alloc.free(to_dup);
        pipe.* = .{
            .out = .{ .allocator = hub_alloc },
            .in = .{ .allocator = hub_alloc },
            .from = from,
            .to = to_dup,
        };
        errdefer {
            pipe.out.deinit();
            pipe.in.deinit();
        }

        const from_conn = try hub_alloc.create(PipeConn);
        errdefer hub_alloc.destroy(from_conn);
        from_conn.* = .{
            .allocator = hub_alloc,
            .in = &pipe.in,
            .out = &pipe.out,
        };
        const to_conn = try hub_alloc.create(PipeConn);
        errdefer hub_alloc.destroy(to_conn);
        to_conn.* = .{
            .allocator = hub_alloc,
            .in = &pipe.out,
            .out = &pipe.in,
        };
        // Last fallible step: the errdefers above free the pipe, so the hub
        // must not own it until nothing can still fail.
        try self.hub.pipes.append(hub_alloc, pipe);
        self.hub.mutex.unlock(io);
        hub_locked = false;
        ep.pushConn(io, to_conn.conn());
        _ = allocator; // connections are hub-owned; the caller's allocator is unused
        return from_conn.conn();
    }

    fn deinitFn(ctx: *anyopaque) void {
        const self: *HubDialer = @ptrCast(@alignCast(ctx));
        self.hub.allocator.free(self.from);
        self.hub.allocator.destroy(self);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const test_alloc = std.testing.allocator;
const tio = std.testing.io;

test "hub connect delivers frames both ways" {
    var hub = Hub.init(test_alloc);
    defer hub.deinit(tio);
    var listener = try hub.listen(tio, test_alloc, "node-a");
    defer listener.close(tio);
    var dialer = try hub.dialer(test_alloc, "node-b");
    defer dialer.deinit();

    // The accept side runs as a task; the dialer sends first.
    var group: std.Io.Group = .init;
    try group.concurrent(tio, acceptAndEcho, .{&listener});
    const conn = try dialer.connect(tio, test_alloc, "node-a");
    defer conn.close(tio);

    try conn.send(tio, "ping");
    const reply = try conn.recv(tio, test_alloc);
    defer test_alloc.free(reply);
    try std.testing.expectEqualStrings("pong", reply);
    try group.await(tio);
}

fn acceptAndEcho(listener: *Listener) error{Canceled}!void {
    var conn = listener.accept(tio) catch return;
    defer conn.close(tio);
    const body = conn.recv(tio, test_alloc) catch return;
    defer test_alloc.free(body);
    conn.send(tio, "pong") catch {};
}

fn acceptEchoThenExpectEof(listener: *Listener) error{Canceled}!void {
    var conn = listener.accept(tio) catch return;
    defer conn.close(tio);
    const body = conn.recv(tio, test_alloc) catch return;
    defer test_alloc.free(body);
    conn.send(tio, "pong") catch {};
    if (conn.recv(tio, test_alloc)) |extra| {
        test_alloc.free(extra);
        @panic("drop did not end the live connection: recv returned data");
    } else |err| if (err != error.EndOfStream) {
        @panic("drop did not end the live connection with EndOfStream");
    }
}

test "a dropped edge refuses dials and ends live connections" {
    var hub = Hub.init(test_alloc);
    defer hub.deinit(tio);
    var listener = try hub.listen(tio, test_alloc, "node-a");
    defer listener.close(tio);
    var dialer = try hub.dialer(test_alloc, "node-b");
    defer dialer.deinit();

    // The first connection works end to end; the accept side then blocks on
    // a second recv, which the drop below must end with EndOfStream.
    var group: std.Io.Group = .init;
    try group.concurrent(tio, acceptEchoThenExpectEof, .{&listener});
    var conn = try dialer.connect(tio, test_alloc, "node-a");
    defer conn.close(tio);
    try conn.send(tio, "ping");
    const reply = try conn.recv(tio, test_alloc);
    defer test_alloc.free(reply);
    try std.testing.expectEqualStrings("pong", reply);

    // Dropping the edge ends the live connection and refuses new dials.
    try hub.drop(test_alloc, tio, "node-b", "node-a");
    try group.await(tio);
    try std.testing.expectError(
        error.ConnectionRefused,
        dialer.connect(tio, test_alloc, "node-a"),
    );

    // Heal reopens the edge and a fresh connection works.
    try hub.heal(tio, test_alloc, "node-b", "node-a");
    var group2: std.Io.Group = .init;
    try group2.concurrent(tio, acceptAndEcho, .{&listener});
    var conn2 = try dialer.connect(tio, test_alloc, "node-a");
    defer conn2.close(tio);
    try conn2.send(tio, "ping");
    const reply2 = try conn2.recv(tio, test_alloc);
    defer test_alloc.free(reply2);
    try std.testing.expectEqualStrings("pong", reply2);
    try group2.await(tio);
}

test "a dropped edge with a long address pair still refuses dials" {
    // Bug 2026-08-30-hub-dropped-edge-long-address: the dial-side drop
    // check built the edge key in a fixed 512-byte stack buffer, so a pair
    // whose combined length exceeds it reported "not dropped" and the dial
    // proceeded through the partition.
    var hub = Hub.init(test_alloc);
    defer hub.deinit(tio);
    const long_a = &@as([300]u8, @splat('a'));
    const long_b = &@as([300]u8, @splat('b'));
    var listener = try hub.listen(tio, test_alloc, long_a);
    defer listener.close(tio);
    var dialer = try hub.dialer(test_alloc, long_b);
    defer dialer.deinit();

    try hub.drop(test_alloc, tio, long_b, long_a);
    try std.testing.expectError(
        error.ConnectionRefused,
        dialer.connect(tio, test_alloc, long_a),
    );
}

test "dropping the same edge twice does not leak the second key" {
    var hub = Hub.init(test_alloc);
    defer hub.deinit(tio);
    // The testing allocator fails the test on a leak: before the fix the
    // second `drop` allocated a key the map's `put` then discarded (it keeps
    // the key it already holds), so nothing ever freed it.
    try hub.drop(test_alloc, tio, "node-a", "node-b");
    try hub.drop(test_alloc, tio, "node-a", "node-b");
    try std.testing.expect(hub.isDropped(tio, "node-a", "node-b"));
    try hub.heal(tio, test_alloc, "node-a", "node-b");
    try std.testing.expect(!hub.isDropped(tio, "node-a", "node-b"));
}

test "hub send refuses an oversized frame" {
    var hub = Hub.init(test_alloc);
    defer hub.deinit(tio);
    var listener = try hub.listen(tio, test_alloc, "node-a");
    defer listener.close(tio);
    var dialer = try hub.dialer(test_alloc, "node-b");
    defer dialer.deinit();

    var group: std.Io.Group = .init;
    try group.concurrent(tio, acceptAndClose, .{&listener});
    var conn = try dialer.connect(tio, test_alloc, "node-a");
    defer conn.close(tio);
    try group.await(tio);
    const too_big = try test_alloc.alloc(u8, framing.max_body_bytes + 1);
    defer test_alloc.free(too_big);
    @memset(too_big, 0);
    try std.testing.expectError(error.OversizedFrame, conn.send(tio, too_big));
}

test "pipe reader returns EndOfStream when the peer closes" {
    var hub = Hub.init(test_alloc);
    defer hub.deinit(tio);
    var listener = try hub.listen(tio, test_alloc, "node-a");
    defer listener.close(tio);
    var dialer = try hub.dialer(test_alloc, "node-b");
    defer dialer.deinit();

    var group: std.Io.Group = .init;
    try group.concurrent(tio, acceptAndClose, .{&listener});
    var conn = try dialer.connect(tio, test_alloc, "node-a");
    defer conn.close(tio);
    try group.await(tio);
    try std.testing.expectError(error.EndOfStream, conn.recv(tio, test_alloc));
}

fn acceptAndClose(listener: *Listener) error{Canceled}!void {
    var conn = listener.accept(tio) catch return;
    conn.close(tio);
}

test "hub listen and dialer allocate from the hub's allocator, not the caller's" {
    // Bug 2026-08-31-hub-listen-dialer-allocator-mismatch: `listen`
    // allocated the endpoint, the listener, its address and the map key -
    // and grew the `endpoints` map - from its `allocator` parameter, while
    // `Hub.deinit` and `HubListener.closeFn` free all of it through
    // `hub.allocator`. `dialer` had the same split against
    // `HubDialer.deinitFn`. Every in-tree caller happens to pass the hub's
    // own allocator, so the mismatch has never fired; a host that passes a
    // scratch allocator has its memory handed to the wrong free.
    //
    // A `FailingAllocator` configured never to fail is a counter: the hub is
    // on `test_alloc` and the two calls are handed the counter instead, so
    // whether the hub takes anything from its caller is directly observable
    // rather than inferred from a crash. Both pointers end up in
    // `test_alloc` either way, which is what keeps this test graceful
    // instead of a panic inside somebody else's `free`.
    var counting = std.testing.FailingAllocator.init(test_alloc, .{});
    var hub = Hub.init(test_alloc);
    var listener = try hub.listen(tio, counting.allocator(), "node-a");
    var dialer = try hub.dialer(counting.allocator(), "node-b");
    try std.testing.expectEqual(@as(usize, 0), counting.allocations);
    dialer.deinit();
    listener.close(tio);
    hub.deinit(tio);
}

test "hub listen refuses a duplicate address" {
    var hub = Hub.init(test_alloc);
    defer hub.deinit(tio);
    var l1 = try hub.listen(tio, test_alloc, "node-a");
    defer l1.close(tio);
    try std.testing.expectError(error.AddressInUse, hub.listen(tio, test_alloc, "node-a"));

    // The first listener is untouched: it still accepts and echoes.
    var dialer = try hub.dialer(test_alloc, "node-b");
    defer dialer.deinit();
    var group: std.Io.Group = .init;
    try group.concurrent(tio, acceptAndEcho, .{&l1});
    var conn = try dialer.connect(tio, test_alloc, "node-a");
    defer conn.close(tio);
    try conn.send(tio, "ping");
    const reply = try conn.recv(tio, test_alloc);
    defer test_alloc.free(reply);
    try std.testing.expectEqualStrings("pong", reply);
    try group.await(tio);
}

/// One full hub lifecycle under an allocator that fails at a chosen
/// allocation: init, listen, dial (with the accept side closing any conn
/// that gets through), teardown. Every path must be free of leaks and
/// double-frees — the GPA backing this allocator panics on either.
fn hubRound(failing: std.mem.Allocator) !void {
    var hub = Hub.init(failing);
    defer hub.deinit(tio);
    var listener = try hub.listen(tio, failing, "node-a");
    var group: std.Io.Group = .init;
    try group.concurrent(tio, acceptAndClose, .{&listener});
    defer {
        // Closing the listener wakes the blocked accept with a refusal.
        listener.close(tio);
        group.await(tio) catch {};
    }
    var dialer = try hub.dialer(failing, "node-b");
    defer dialer.deinit();
    if (dialer.connect(tio, failing, "node-a")) |conn| {
        conn.close(tio);
    } else |_| {}
}

test "a closed hub listener is still readable by an accept that races the close" {
    // Bug 2026-08-31-hub-listener-freed-under-accept: `closeFn` retired the
    // endpoint but ran `destroy(self)` on the listener, and `acceptFn`
    // dereferences the listener to reach that endpoint. A close racing a
    // scheduled-but-not-yet-running accept therefore freed the object the
    // accept was about to read, segfaulting in `acceptFn`.
    //
    // The race itself is not schedulable from a test - `Io.Group.async` may
    // run the task eagerly on the calling thread, which serialises it. The
    // invariant is the testable part: after `close`, the listener is still
    // live memory and `accept` observes the close and refuses.
    var hub = Hub.init(test_alloc);
    defer hub.deinit(tio);
    var listener = try hub.listen(tio, test_alloc, "node-a");
    listener.close(tio);
    try std.testing.expectError(error.ConnectionRefused, listener.accept(tio));
}

test "a retired hub listener is freed once, at hub deinit" {
    // The retirement must not turn the old free into a leak: `test_alloc`
    // reports one if the listener or its address outlives `hub.deinit`.
    var hub = Hub.init(test_alloc);
    var l1 = try hub.listen(tio, test_alloc, "node-a");
    var l2 = try hub.listen(tio, test_alloc, "node-b");
    l1.close(tio);
    l2.close(tio);
    // The address is free to re-listen on once its listener has closed.
    var l3 = try hub.listen(tio, test_alloc, "node-a");
    l3.close(tio);
    hub.deinit(tio);
}

test "hub connect and listen never double-free on allocation failure" {
    // Fail one allocation at a time until a round succeeds. Before the fix
    // a failure after the pipe entered hub.pipes freed it twice at deinit.
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        var failing = std.testing.FailingAllocator.init(test_alloc, .{ .fail_index = i });
        if (hubRound(failing.allocator())) |_| break else |_| {}
    }
}

test "a hub send that cannot allocate is refused, not reported as sent" {
    // Bug 2026-08-31-hub-push-drops-frame-on-oom: `Direction.push` and
    // `pushFramed` caught the allocation failure and returned, so
    // `Conn.send` reported success for a frame that was never queued - the
    // sender's retry and error paths never ran and the receiver simply never
    // saw the message, with nothing anywhere reporting a failure.
    //
    // Two failure points, both of which used to swallow: the frame copy, and
    // the chunk-list growth that stores it (which freed the copy and
    // returned just the same).
    for ([_]usize{ 0, 1 }) |fail_index| {
        var failing = std.testing.FailingAllocator.init(test_alloc, .{
            .fail_index = fail_index,
        });
        var out = Direction{ .allocator = failing.allocator() };
        defer out.deinit();
        var in = Direction{ .allocator = failing.allocator() };
        defer in.deinit();
        // Stack-owned on purpose, so it is never closed: `closeFn` destroys
        // the conn through its allocator. Only `send` is exercised here.
        var pc = PipeConn{ .allocator = test_alloc, .in = &in, .out = &out };
        var c = pc.conn();
        try std.testing.expectError(error.SendFailed, c.send(tio, "hello"));
        // A refused send queues no frame: nothing half-landed.
        try std.testing.expectEqual(@as(usize, 0), out.chunks.items.len);
    }
}

test "a partial read leaves a freeable remainder" {
    var dir = Direction{ .allocator = test_alloc };
    defer dir.deinit();
    try dir.push(tio, "hello");
    var first: [4]u8 = undefined;
    var second: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), try dir.readInto(tio, &first));
    try std.testing.expectEqualStrings("hell", &first);
    // The remainder was re-based into its own allocation; freeing it here
    // must not free an interior pointer of the original chunk.
    try std.testing.expectEqual(@as(usize, 1), try dir.readInto(tio, &second));
    try std.testing.expectEqualStrings("o", second[0..1]);
}

/// Pushes `body` into `dir` after `delay_ms`, from another task, so a
/// reader is already parked in the wait when it lands.
fn pushAfter(dir: *Direction, delay_ms: i64, body: []const u8) void {
    std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(delay_ms), .awake) catch {};
    // The reader is what this asserts on; an OOM here would fail the test
    // through the missing frame either way.
    dir.push(tio, body) catch {};
}

test "a read with no data and no close times out rather than blocking forever" {
    // The hub is the fabric the cluster e2e tests run on, so an unbounded
    // wait here does not fail one test - it hangs the whole test binary at
    // 0% CPU (bug 2026-08-31-hub-read-has-no-deadline). Before the deadline
    // this call parked in `Io.Semaphore.wait` and never came back.
    var dir = Direction{ .allocator = test_alloc, .read_timeout_ms = 50 };
    defer dir.deinit();
    var buf: [4]u8 = undefined;
    try std.testing.expectError(error.Timeout, dir.readInto(tio, &buf));
    // A timeout is not a close: the direction still delivers what arrives
    // after it.
    try dir.push(tio, "ok");
    try std.testing.expectEqual(@as(usize, 2), try dir.readInto(tio, &buf));
    try std.testing.expectEqualStrings("ok", buf[0..2]);
}

test "a clean close with nothing left still reads as 0, not a timeout" {
    var dir = Direction{ .allocator = test_alloc, .read_timeout_ms = 50 };
    defer dir.deinit();
    dir.close(tio);
    var buf: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try dir.readInto(tio, &buf));
}

test "a frame pushed while a reader waits still wakes it" {
    // The wait compares a sequence number snapshotted under the mutex, so
    // a push landing between the unlock and the wait changed the value the
    // wait compares against and the wait returns at once. The timeout is
    // generous relative to the delay: this test is about the wakeup, not
    // about the deadline.
    var dir = Direction{ .allocator = test_alloc, .read_timeout_ms = 5_000 };
    defer dir.deinit();
    var group: std.Io.Group = .init;
    try group.concurrent(tio, pushAfter, .{ &dir, @as(i64, 30), "late" });
    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), try dir.readInto(tio, &buf));
    try std.testing.expectEqualStrings("late", buf[0..4]);
    try group.await(tio);
}

test "an empty pushed body is data, not a close" {
    var dir = Direction{ .allocator = test_alloc };
    defer dir.deinit();
    // A zero-length frame body is legal on the wire (framing.zig); reading
    // it must consume it and continue, not report a close.
    try dir.push(tio, "");
    try dir.push(tio, "abc");
    var buf: [3]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try dir.readInto(tio, &buf));
    try std.testing.expectEqualStrings("abc", &buf);
}

/// Dials `address` and writes two frames with a single flush, so the kernel
/// delivers them to the server in one read.
fn twoFramesInOneSend(address: []const u8) error{Canceled}!void {
    const addr = net.IpAddress.parseLiteral(address) catch return;
    const stream = addr.connect(tio, .{ .mode = .stream }) catch return;
    defer stream.close(tio);
    var buf: [256]u8 = undefined;
    var writer = stream.writer(tio, &buf);
    framing.writeFrame(&writer.interface, "frame-one") catch return;
    framing.writeFrame(&writer.interface, "frame-two") catch return;
    writer.interface.flush() catch return;
    // Hold the connection open until the reader has both frames; a close
    // here would be graceful anyway, but waiting keeps the failure mode of
    // the test unambiguous.
    std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(200), .awake) catch {};
}

test "no self-freeing closer keeps its guard inside the allocation it frees" {
    // `close` is the sole destructor of these four: it frees the allocation
    // the struct lives in. A `closed: bool` on them could therefore only be
    // read back out of freed memory, which is a use-after-free whose result
    // depends on what the allocator did with the block - a recycled block
    // reads `false` and the second close frees it a second time (bug
    // 2026-08-29-close-guard-in-freed-allocation). The invariant is
    // structural, so it is checked structurally rather than by provoking
    // the misuse.
    inline for (.{ TcpConn, TcpListener, PipeConn, HubListener }) |T| {
        try std.testing.expect(!@hasField(T, "closed"));
    }
    // The two that do keep a flag are hub-owned: `Direction.close` and the
    // endpoint's close mark state without freeing the struct, so those
    // flags are read from live memory and stay.
    try std.testing.expect(@hasField(Direction, "closed"));
    try std.testing.expect(@hasField(Hub.Endpoint, "closed"));
}

test "a TCP conn keeps the bytes its socket read past the current frame" {
    // A socket read is greedy: the reader hands the kernel its own buffer
    // alongside the caller's slice and keeps whatever comes back beyond what
    // was asked for. When that buffer belonged to one `recvFrame` call, the
    // surplus was consumed from the socket and then dropped on return - and
    // TCP coalesces frames freely, so the surplus is routinely the next
    // frame. Two frames written with one flush reproduce it.
    const listener = try tcpListen(test_alloc, tio, "127.0.0.1:0");
    defer listener.close(tio);
    var address_buf: [32]u8 = undefined;
    const address = try listenerAddress(listener, &address_buf);

    var group: std.Io.Group = .init;
    try group.concurrent(tio, twoFramesInOneSend, .{address});

    const conn = try listener.accept(tio);
    defer conn.close(tio);
    const first = try conn.recv(tio, test_alloc);
    defer test_alloc.free(first);
    const second = try conn.recv(tio, test_alloc);
    defer test_alloc.free(second);
    try std.testing.expectEqualSlices(u8, "frame-one", first);
    try std.testing.expectEqualSlices(u8, "frame-two", second);
    try group.await(tio);
}

test "closing a hub listener frees its address for a new one" {
    // A node restarting in the in-memory fabric re-listens on the address
    // it had. `closeFn` marked the endpoint closed but left it registered,
    // so `listen` answered `AddressInUse` for the life of the hub and no
    // scenario could restart a member.
    var hub = Hub.init(test_alloc);
    defer hub.deinit(tio);

    var first = try hub.listen(tio, test_alloc, "node-a");
    try std.testing.expectError(error.AddressInUse, hub.listen(tio, test_alloc, "node-a"));
    first.close(tio);

    // Taken again by a second listener, which accepts and echoes like any
    // other: the address is genuinely free, not merely absent from the map.
    var second = try hub.listen(tio, test_alloc, "node-a");
    defer second.close(tio);
    var dialer = try hub.dialer(test_alloc, "node-b");
    defer dialer.deinit();
    var group: std.Io.Group = .init;
    try group.concurrent(tio, acceptAndEcho, .{&second});
    var conn = try dialer.connect(tio, test_alloc, "node-a");
    defer conn.close(tio);
    try conn.send(tio, "ping");
    const reply = try conn.recv(tio, test_alloc);
    defer test_alloc.free(reply);
    try std.testing.expectEqualStrings("pong", reply);
    try group.await(tio);
}

/// Where a TCP listener asked for port 0 ended up. A test must not choose a
/// port: `reuse_address` sets SO_REUSEPORT too, so listening on one that
/// another run of the suite holds succeeds, and the kernel then hands this
/// test's connection to that run - which left an `accept` waiting for good.
pub fn listenerAddress(listener: Listener, buf: *[32]u8) ![]const u8 {
    const tcp: *TcpListener = @ptrCast(@alignCast(listener.ctx));
    const port = tcp.server.socket.address.getPort();
    return std.fmt.bufPrint(buf, "127.0.0.1:{d}", .{port});
}

/// A dialed TCP connection and its accepted peer, on a port the system chose.
const TcpPair = struct {
    listener: Listener,
    near: Conn,
    far: Conn,

    fn open() !TcpPair {
        const listener = try tcpListen(test_alloc, tio, "127.0.0.1:0");
        errdefer listener.close(tio);
        var buf: [32]u8 = undefined;
        const address = try listenerAddress(listener, &buf);
        const dial = TcpTransport{ .allocator = test_alloc };
        const near = try dial.transport().connect(tio, test_alloc, address);
        errdefer near.close(tio);
        return .{ .listener = listener, .near = near, .far = try listener.accept(tio) };
    }

    fn close(self: *const TcpPair) void {
        self.near.close(tio);
        self.far.close(tio);
        self.listener.close(tio);
    }

    fn stream(conn: Conn) net.Stream {
        const tcp: *TcpConn = @ptrCast(@alignCast(conn.ctx));
        return tcp.stream;
    }
};

fn afterMs(ms: i64) std.Io.Timeout {
    const wait: std.Io.Timeout = .{ .duration = .{
        .raw = std.Io.Duration.fromMilliseconds(ms),
        .clock = .awake,
    } };
    return wait.toDeadline(tio);
}

test "a TCP frame of any size, the empty one included, arrives whole" {
    const pair = try TcpPair.open();
    defer pair.close();
    // Around the length prefix, the read buffer and the first body chunk.
    const chunk = framing.read_chunk_bytes;
    const sizes = [_]usize{ 0, 1, 3, 16380, 16384, chunk - 4, chunk, chunk + 1, 3 * chunk + 17 };
    const body = try test_alloc.alloc(u8, sizes[sizes.len - 1]);
    defer test_alloc.free(body);
    for (body, 0..) |*b, i| b.* = @truncate(i *% 31);
    for (sizes) |size| {
        var group: std.Io.Group = .init;
        try group.concurrent(tio, sendQuietly, .{ pair.near, body[0..size] });
        const got = try pair.far.recv(tio, test_alloc);
        defer test_alloc.free(got);
        try std.testing.expectEqualSlices(u8, body[0..size], got);
        try group.await(tio);
    }
}

fn sendQuietly(conn: Conn, body: []const u8) error{Canceled}!void {
    conn.send(tio, body) catch {};
}

test "both ends of a TCP connection send small frames at once" {
    // With Nagle's algorithm on, the second of two small frames waits for the
    // acknowledgement of the first, which the peer may delay by 40 ms.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const pair = try TcpPair.open();
    defer pair.close();
    for ([_]Conn{ pair.near, pair.far }) |conn| {
        var on: [4]u8 = @splat(0);
        var len: std.posix.socklen_t = on.len;
        const rc = std.os.linux.getsockopt(
            TcpPair.stream(conn).socket.handle,
            std.posix.IPPROTO.TCP,
            std.posix.TCP.NODELAY,
            &on,
            &len,
        );
        try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));
        try std.testing.expect(!std.mem.eql(u8, &on, &@as([4]u8, @splat(0))));
    }
}

/// Sends a frame's bytes one at a time, `gap_ms` apart.
fn trickle(conn: Conn, frame: []const u8, gap_ms: i64) error{Canceled}!void {
    var writer = TcpPair.stream(conn).writer(tio, &.{});
    for (frame) |*byte| {
        writer.interface.writeAll(byte[0..1]) catch return;
        try std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(gap_ms), .awake);
    }
}

test "a deadline bounds the whole frame, not each read of it" {
    const pair = try TcpPair.open();
    defer pair.close();
    // A peer that always has one more byte never lets a single read wait
    // long. This frame would take five seconds to arrive.
    const frame = "\xF4\x01\x00\x00" ++ @as([500]u8, @splat('x'));
    var group: std.Io.Group = .init;
    try group.concurrent(tio, trickle, .{ pair.far, frame, 10 });
    const start = std.Io.Clock.awake.now(tio);
    try std.testing.expectError(
        error.Timeout,
        pair.near.recvUntil(tio, test_alloc, afterMs(100)),
    );
    const took = start.durationTo(std.Io.Clock.awake.now(tio)).toMilliseconds();
    try std.testing.expect(took >= 90 and took < 3_000);
    group.cancel(tio);
}

test "a frame that trickles in before the deadline is delivered" {
    const pair = try TcpPair.open();
    defer pair.close();
    var group: std.Io.Group = .init;
    try group.concurrent(tio, trickle, .{ pair.far, "\x06\x00\x00\x00slowly", 5 });
    // Null would mean the threaded `Io` no longer takes the timed path, and
    // that every CLI command is back to a second thread per reply.
    const body = (try pair.near.recvUntil(tio, test_alloc, afterMs(20_000))).?;
    defer test_alloc.free(body);
    try std.testing.expectEqualStrings("slowly", body);
    try group.await(tio);
}

test "a frame already queued is delivered even past the deadline" {
    const pair = try TcpPair.open();
    defer pair.close();
    try pair.far.send(tio, "in time");
    const body = (try pair.near.recvUntil(tio, test_alloc, afterMs(-50))).?;
    defer test_alloc.free(body);
    try std.testing.expectEqualStrings("in time", body);
    try std.testing.expectError(
        error.Timeout,
        pair.near.recvUntil(tio, test_alloc, afterMs(-50)),
    );
}

test "a read under a deadline reports a close and an oversized frame by name" {
    const pair = try TcpPair.open();
    defer pair.close();
    var writer = TcpPair.stream(pair.far).writer(tio, &.{});
    var prefix: [framing.len_bytes]u8 = undefined;
    std.mem.writeInt(u32, &prefix, framing.max_body_bytes + 1, .little);
    try writer.interface.writeAll(&prefix);
    try std.testing.expectError(
        error.OversizedFrame,
        pair.near.recvUntil(tio, test_alloc, afterMs(20_000)),
    );
    pair.far.shutdown(tio);
    try std.testing.expectError(
        error.EndOfStream,
        pair.near.recvUntil(tio, test_alloc, afterMs(20_000)),
    );
}

test "a queue of frames is read in order however it is split" {
    // Reads of every size against chunks of every size, with the queue
    // growing and shrinking around them: the bytes come out as they went in,
    // and `test_alloc` reports a chunk freed twice or not at all.
    var random_state = std.Random.DefaultPrng.init(7);
    const random = random_state.random();
    var dir = Direction{ .allocator = test_alloc };
    defer dir.deinit();
    var pushed: u8 = 0;
    var read: u8 = 0;
    var queued: usize = 0;
    for (0..20_000) |_| {
        if (queued == 0 or random.uintLessThan(u8, 100) < 48) {
            var chunk: [9]u8 = undefined;
            const len = random.uintAtMost(usize, chunk.len);
            for (chunk[0..len]) |*b| {
                b.* = pushed;
                pushed +%= 1;
            }
            try dir.push(tio, chunk[0..len]);
            queued += len;
            continue;
        }
        var dest: [12]u8 = undefined;
        const n = try dir.readInto(tio, dest[0..random.intRangeAtMost(usize, 1, dest.len)]);
        try std.testing.expect(n > 0);
        for (dest[0..n]) |b| {
            try std.testing.expectEqual(read, b);
            read +%= 1;
        }
        queued -= n;
    }
}

test "a push or a close wakes every reader that is waiting" {
    var dir = Direction{ .allocator = test_alloc, .read_timeout_ms = 20_000 };
    defer dir.deinit();
    var counts: [3]usize = @splat(99);
    var group: std.Io.Group = .init;
    for (&counts) |*count| try group.concurrent(tio, readOnce, .{ &dir, count });
    // Not required for the result, only for the readers to be waiting.
    std.Io.sleep(tio, std.Io.Duration.fromMilliseconds(20), .awake) catch {};
    try dir.push(tio, "abc");
    dir.close(tio);
    try group.await(tio);
    std.mem.sort(usize, &counts, {}, std.sort.asc(usize));
    try std.testing.expectEqualSlices(usize, &.{ 0, 0, 3 }, &counts);
}

fn readOnce(dir: *Direction, count: *usize) error{Canceled}!void {
    var buf: [8]u8 = undefined;
    count.* = dir.readInto(tio, &buf) catch 77;
}

test "a timed read delivers replies of any size whole" {
    const pair = try TcpPair.open();
    defer pair.close();
    var arena = std.heap.ArenaAllocator.init(test_alloc);
    defer arena.deinit();
    const body = try test_alloc.alloc(u8, 262_144);
    defer test_alloc.free(body);
    for (body, 0..) |*b, i| b.* = @truncate(i *% 31);
    for ([_]usize{ 10, 4096, 4097, 100_000, 65_536, 5, 200_000, 262_144, 0, 7 }) |size| {
        _ = arena.reset(.retain_capacity);
        var group: std.Io.Group = .init;
        try group.concurrent(tio, sendQuietly, .{ pair.far, body[0..size] });
        const deadline = afterMs(20_000);
        const got = (try pair.near.recvUntil(tio, arena.allocator(), deadline)).?;
        try std.testing.expectEqualSlices(u8, body[0..size], got);
        try group.await(tio);
    }
}

/// Writes without a pause until the peer stops taking it.
fn flood(conn: Conn, prefix: []const u8) error{Canceled}!void {
    var writer = TcpPair.stream(conn).writer(tio, &.{});
    writer.interface.writeAll(prefix) catch return;
    const block: [32 * 1024]u8 = @splat('x');
    while (true) writer.interface.writeAll(&block) catch return;
}

test "the stream is shut down at the deadline and what is queued then is still read" {
    // What the client's second task did: past the deadline a peer that never
    // pauses cannot keep the read going, and a frame that is whole in time
    // comes back from a connection that is of no further use.
    {
        const pair = try TcpPair.open();
        defer pair.close();
        var arena = std.heap.ArenaAllocator.init(test_alloc);
        defer arena.deinit();
        try pair.far.send(tio, "in time");
        try pair.far.send(tio, "next");
        const past = afterMs(-50);
        const body = (try pair.near.recvUntil(tio, arena.allocator(), past)).?;
        try std.testing.expectEqualStrings("in time", body);
        // Shut down in both directions: the peer reads the end of the stream.
        try std.testing.expectError(error.EndOfStream, pair.far.recv(tio, test_alloc));
        const rest = (try pair.near.recvUntil(tio, arena.allocator(), afterMs(20_000))).?;
        try std.testing.expectEqualStrings("next", rest);
        try std.testing.expectError(
            error.EndOfStream,
            pair.near.recvUntil(tio, arena.allocator(), afterMs(20_000)),
        );
    }
    const pair = try TcpPair.open();
    defer pair.close();
    var arena = std.heap.ArenaAllocator.init(test_alloc);
    defer arena.deinit();
    var prefix: [framing.len_bytes]u8 = undefined;
    std.mem.writeInt(u32, &prefix, framing.max_body_bytes, .little);
    var group: std.Io.Group = .init;
    try group.concurrent(tio, flood, .{ pair.far, &prefix });
    // Already past: nothing may be read beyond what the socket holds.
    try std.testing.expectError(
        error.Timeout,
        pair.near.recvUntil(tio, arena.allocator(), afterMs(-1)),
    );
    try group.await(tio);
}

test "a deadline is never early" {
    const pair = try TcpPair.open();
    defer pair.close();
    // Not a whole number of milliseconds, which `poll` cannot wait for.
    const wait = std.Io.Duration.fromNanoseconds(3_900_000);
    const limit: std.Io.Timeout = .{ .duration = .{ .raw = wait, .clock = .awake } };
    const start = std.Io.Clock.awake.now(tio);
    try std.testing.expectError(
        error.Timeout,
        pair.near.recvUntil(tio, test_alloc, limit.toDeadline(tio)),
    );
    const took = start.durationTo(std.Io.Clock.awake.now(tio));
    try std.testing.expect(took.nanoseconds >= wait.nanoseconds);
}

test "a host that limits its tasks keeps the read that asks for one" {
    var limited = std.Io.Threaded.init(test_alloc, .{ .concurrent_limit = .limited(1) });
    defer limited.deinit();
    try std.testing.expect(!TimedReader.canTime(limited.io()));
    try std.testing.expect(TimedReader.canTime(tio));
}

test "timed and untimed reads of one connection share its buffer" {
    const pair = try TcpPair.open();
    defer pair.close();
    var arena = std.heap.ArenaAllocator.init(test_alloc);
    defer arena.deinit();
    for ([_][]const u8{ "one", "two", "three", "four" }) |body| try pair.far.send(tio, body);
    const first = (try pair.near.recvUntil(tio, arena.allocator(), afterMs(20_000))).?;
    try std.testing.expectEqualStrings("one", first);
    const second = try pair.near.recv(tio, test_alloc);
    defer test_alloc.free(second);
    try std.testing.expectEqualStrings("two", second);
    const third = (try pair.near.recvUntil(tio, arena.allocator(), afterMs(20_000))).?;
    try std.testing.expectEqualStrings("three", third);
    const fourth = try pair.near.recv(tio, test_alloc);
    defer test_alloc.free(fourth);
    try std.testing.expectEqualStrings("four", fourth);
}
