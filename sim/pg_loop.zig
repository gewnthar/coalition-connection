//! Postgres loop workload for the simulation run.
//!
//! The real Postgres driver (src/pg/driver.zig) runs over a scripted network that stands
//! for one Postgres host, through the I/O contract's calls: connects, sends, receives,
//! drops, cancels and releases, each counted on a real connection table
//! (src/live/connections.zig) with the calls the real I/O types make. The table keeps
//! entries for the pool, and clients hold every other entry from the start. Each
//! connection's bytes go to the stand-in Postgres (src/pg/stand_in.zig), which signs the
//! driver in with SCRAM-SHA-256 and answers its queries; its answers come back after a
//! drawn delay, a drawn number of bytes per receive, so every message splits.
//!
//! The script: Postgres goes down (it crashes, resetting every connection, then refuses
//! connects or lets them go unanswered until it is back) and restarts, and in slow spells
//! some answers come later than a query's deadline, and some drops fail until the driver
//! has to cancel. Jobs, each a `SELECT 1`, arrive all along.
//!
//! Checked as the run goes:
//!   - each job ends exactly once, within the wait for a connection plus a query's timeout
//!     of being submitted, never later;
//!   - a job that ends done got its one row;
//!   - once Postgres has been up and calm for a login timeout, a retry wait and a wait,
//!     every job is done: the driver reconnects on its own;
//!   - a connect never finds the table full.
//! At the end Postgres goes down for good: every slot closes, and the table is empty but
//! for the clients. Each job's end folds into a trace hash, and the workload runs twice per
//! seed: both runs must match, count for count.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const constants = cc.constants;
const io = cc.io;
const connections = cc.live.connections;
const wire = cc.pg.wire;
const query = cc.pg.query;
const stand_in = cc.pg.stand_in;
const driver_type = cc.pg.driver;

pub const Error = error{InvariantBroken};

const slots: u32 = 4;
const clients: u32 = 6;
/// Entries: the clients, and one kept for each slot.
const table_size: u32 = clients + slots;
const ticks_total: u32 = 10_000;
/// The last outage or slow spell ends by here; the run then stays calm until the end.
const calm_from: u32 = 7_000;
const outages: u32 = 4;
/// Up to most of a login timeout, so slots try again, and connects go unanswered, while
/// Postgres is still down.
const outage_ticks_max: u32 = 800;
const slow_spells: u32 = 3;
const slow_ticks: u32 = 900;
/// A draining slot may hold a send, a receive and a cancel at once.
const ops_max: u32 = 3 * slots;
const buffer_size: u32 = 512;
const chunk_max: u32 = 24;
const jobs_max: u32 = 4_000;
const password = "simPostgresPassword0123456789abcdef";

const login_ticks: u64 = constants.postgres_login_timeout_ns / constants.tick_ns;
const query_ticks: u64 = constants.postgres_query_timeout_ns / constants.tick_ns;
const retry_ticks: u64 = constants.postgres_retry_wait_ns / constants.tick_ns;
const wait_ticks: u64 = constants.postgres_connection_wait_ns / constants.tick_ns;

comptime {
    assert(ticks_total + login_ticks * 4 < constants.sim_ticks_max);
    assert(calm_from + login_ticks + retry_ticks + wait_ticks + query_ticks < ticks_total);
    assert(table_size <= constants.connection_table_size_max);
    assert(slots <= driver_type.slots_max);
}

pub const Counts = struct {
    jobs: u64 = 0,
    done: u64 = 0,
    unavailable: u64 = 0,
    timeouts: u64 = 0,
    lost: u64 = 0,
    connects: u64 = 0,
    connects_refused: u64 = 0,
    connects_silent: u64 = 0,
    logins: u64 = 0,
    queries: u64 = 0,
    crashes: u64 = 0,
    drops_failed: u64 = 0,
    cancels: u64 = 0,
    accepts_refused: u64 = 0,
    connects_table_full: u64 = 0,
    ticks: u64 = 0,
    trace: u64 = fnv_offset,
};

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

/// The server's end of one connection, by table index.
const Conn = struct {
    live: bool = false,
    peer: io.PeerId = 0,
    /// Postgres crashed with it open, or the driver dropped it.
    reset: bool = false,
    dropped: bool = false,
    server: stand_in.StandIn = undefined,
    inbound: [buffer_size]u8 = undefined,
    inbound_len: u32 = 0,
    out: [buffer_size]u8 = undefined,
    out_len: u32 = 0,
    out_read: u32 = 0,
    /// The tick the answer starts to arrive.
    out_at: u64 = 0,
};

const Pending = struct {
    submission: io.Submission,
    due: u64,
    /// For a connect: refused at `due`, timed out at `due`, or connected.
    connect: enum { connected, refused, timed_out } = .connected,
    /// For a send: the bytes it takes.
    take: u32 = 0,
    canceled: bool = false,
};

/// The scripted Postgres host, and the I/O type the driver runs on.
const Net = struct {
    random: *std.Random.DefaultPrng,
    table: *connections.Table,
    tick: u64 = 0,
    up: bool = true,
    slow: bool = false,
    /// Down for good, refusing every connect at once, so the run can end.
    gone: bool = false,
    conns: [table_size]Conn = @splat(.{}),
    schema: u32 = 0,
    pending: [ops_max]?Pending = @splat(null),
    sockets: io.Socket = 1000,
    counts: *Counts,

    fn draw(self: *Net, below: u32) u32 {
        assert(below > 0);
        assert(self.tick <= ticks_total + login_ticks * 4);
        return self.random.random().uintLessThan(u32, below);
    }

    pub fn randomBytes(self: *Net, buffer: []u8) io.RandomError!void {
        assert(buffer.len > 0);
        assert(self.tick <= ticks_total + login_ticks * 4);
        self.random.random().bytes(buffer);
    }

    pub fn submit(self: *Net, submission: io.Submission) io.SubmitError!void {
        // Every id the driver hands out is one of its own, so the loop can route it back.
        assert(Driver.owns(submission.id));
        io.real.assertOperationBytes(submission.operation);
        for (self.pending) |each| if (each) |p| assert(p.submission.id != submission.id);
        if (io.operationPeer(submission.operation)) |peer| self.table.assertRoomFor(peer, submission.operation);
        var free: ?u32 = null;
        for (self.pending, 0..) |each, index| {
            if (each == null and free == null) free = @intCast(index);
        }
        const index = free.?;
        var pending: Pending = .{ .submission = submission, .due = self.tick + 1 };
        switch (submission.operation) {
            .connect => |connect| self.drawConnect(&pending, connect),
            .send => |send| pending.take = 1 + self.draw(@intCast(send.bytes.len)),
            .cancel => |cancel| self.cancelOn(cancel.peer),
            .receive => {},
            .accept, .execute => unreachable, // The driver submits neither.
        }
        self.table.operationSubmitted(submission.operation);
        self.pending[index] = pending;
        assert(self.pending[index] != null);
    }

    fn drawConnect(self: *Net, pending: *Pending, connect: io.Connect) void {
        assert(connect.timeout_ns == constants.postgres_login_timeout_ns);
        assert(pending.submission.operation == .connect);
        self.counts.connects += 1;
        if (self.up) {
            pending.due = self.tick + 1 + self.draw(3);
        } else if (!self.gone and self.draw(2) == 0) {
            // The SYN goes unanswered: the connect ends at its deadline.
            pending.connect = .timed_out;
            pending.due = self.tick + login_ticks;
            self.counts.connects_silent += 1;
        } else {
            pending.connect = .refused;
            self.counts.connects_refused += 1;
        }
    }

    fn cancelOn(self: *Net, peer: io.PeerId) void {
        assert(self.table.lookup(peer) != null);
        self.counts.cancels += 1;
        for (&self.pending) |*each| {
            const pending = if (each.*) |*p| p else continue;
            if (io.operationPeer(pending.submission.operation) == peer) pending.canceled = true;
        }
        assert(self.counts.cancels > 0);
    }

    pub fn drop(self: *Net, peer: io.PeerId) io.DropError!void {
        assert(self.table.lookup(peer) != null);
        try self.table.dropAdmit(peer);
        const conn = self.connOf(peer);
        // In a slow spell, half the drops fail: the driver tries again, then cancels.
        if (self.slow and !conn.dropped and self.draw(2) == 0) {
            self.counts.drops_failed += 1;
            return self.table.dropFailed(peer);
        }
        conn.dropped = true;
        assert(conn.live);
    }

    pub fn release(self: *Net, peer: io.PeerId) io.ReleaseError!void {
        const index = @as(connections.IdParts, @bitCast(peer)).index;
        assert(index < table_size);
        _ = try self.table.release(peer);
        assert(self.conns[index].live and self.conns[index].peer == peer);
        self.counts.logins += self.conns[index].server.logins;
        self.counts.queries += self.conns[index].server.queries;
        self.conns[index] = .{};
    }

    fn connOf(self: *Net, peer: io.PeerId) *Conn {
        const index = @as(connections.IdParts, @bitCast(peer)).index;
        assert(index < table_size);
        assert(self.conns[index].live and self.conns[index].peer == peer);
        return &self.conns[index];
    }

    /// Postgres crashes: every connection resets.
    fn crash(self: *Net) void {
        assert(self.up);
        self.up = false;
        self.counts.crashes += 1;
        for (&self.conns) |*conn| {
            if (conn.live) conn.reset = true;
        }
        assert(!self.up);
    }

    /// The pending operation's result, once it is due, or null while it waits.
    fn resultOf(self: *Net, pending: *Pending) ?io.Result {
        assert(pending.due >= 1);
        assert(Driver.owns(pending.submission.id));
        return switch (pending.submission.operation) {
            .connect => self.connectResult(pending),
            .send => |send| self.sendResult(pending, send),
            .receive => |receive| self.receiveResult(pending, receive),
            .cancel => if (pending.due <= self.tick) .{ .cancel = 1 } else null,
            .accept, .execute => unreachable,
        };
    }

    fn connectResult(self: *Net, pending: *Pending) ?io.Result {
        assert(pending.submission.operation == .connect);
        if (pending.due > self.tick) return null;
        switch (pending.connect) {
            .refused => return .{ .connect = error.Refused },
            .timed_out => return .{ .connect = error.TimedOut },
            .connected => if (!self.up) return .{ .connect = error.Refused },
        }
        self.sockets += 1;
        const peer = self.table.acquireConnected(self.sockets) catch |err| switch (err) {
            // Counted, and the run fails: the kept entries must always hold the pool.
            error.TableFull => {
                self.counts.connects_table_full += 1;
                return .{ .connect = error.TableFull };
            },
        };
        const index = @as(connections.IdParts, @bitCast(peer)).index;
        assert(!self.conns[index].live);
        self.conns[index] = .{ .live = true, .peer = peer };
        self.conns[index].server = .init(.{ .user = "app", .database = "coalition", .password = password }, &self.schema);
        return .{ .connect = peer };
    }

    fn sendResult(self: *Net, pending: *Pending, send: io.Send) ?io.Result {
        assert(pending.take >= 1 and pending.take <= send.bytes.len);
        const conn = self.connOf(send.peer);
        if (pending.canceled) return .{ .send = error.Canceled };
        if (conn.reset or conn.dropped) return .{ .send = error.PeerDown };
        if (pending.due > self.tick) return null;
        const bytes = send.bytes[0..pending.take];
        assert(conn.inbound_len + bytes.len <= buffer_size);
        @memcpy(conn.inbound[conn.inbound_len..][0..bytes.len], bytes);
        conn.inbound_len += @intCast(bytes.len);
        self.serve(conn);
        return .{ .send = pending.take };
    }

    fn receiveResult(self: *Net, pending: *Pending, receive: io.Receive) ?io.Result {
        assert(receive.buffer.len > 0);
        const conn = self.connOf(receive.peer);
        if (pending.canceled) return .{ .receive = error.Canceled };
        if (conn.reset) return .{ .receive = error.PeerDown };
        if (conn.dropped) return .{ .receive = 0 };
        if (conn.out_read == conn.out_len or conn.out_at > self.tick) return null;
        const left = conn.out_len - conn.out_read;
        const most: u32 = @intCast(@min(@min(left, chunk_max), receive.buffer.len));
        const count = 1 + self.draw(most);
        @memcpy(receive.buffer[0..count], conn.out[conn.out_read..][0..count]);
        conn.out_read += count;
        assert(conn.out_read <= conn.out_len);
        return .{ .receive = count };
    }

    /// Has the stand-in answer the whole messages in the connection's inbound bytes.
    fn serve(self: *Net, conn: *Conn) void {
        assert(conn.live and !conn.reset);
        // The driver sends one batch and waits for its whole answer.
        assert(conn.out_read == conn.out_len);
        var output: stand_in.Output = .{ .buffer = &conn.out };
        const taken = conn.server.feed(conn.inbound[0..conn.inbound_len], &output) catch unreachable; // Valid bytes.
        if (taken == 0) return;
        @memmove(conn.inbound[0 .. conn.inbound_len - taken], conn.inbound[taken..conn.inbound_len]);
        conn.inbound_len -= taken;
        conn.out_len = output.length;
        conn.out_read = 0;
        const late = self.slow and self.draw(2) == 0;
        conn.out_at = self.tick + if (late) 1 + self.draw(@intCast(2 * query_ticks)) else self.draw(3);
        assert(conn.server.state != .closed); // The password is right.
    }

    pub fn poll(self: *Net, completions: []io.Completion) u32 {
        assert(completions.len > 0);
        var count: u32 = 0;
        for (&self.pending) |*each| {
            if (count == completions.len) break;
            const pending = if (each.*) |*p| p else continue;
            const result = self.resultOf(pending) orelse continue;
            // A connect names no peer, so the table counted nothing for it.
            if (pending.submission.operation != .connect) self.table.operationCompleted(pending.submission.operation);
            completions[count] = .{ .id = pending.submission.id, .result = result };
            count += 1;
            each.* = null;
        }
        assert(count <= completions.len);
        return count;
    }
};

const Driver = driver_type.Driver(Net);

/// One job: a `SELECT 1` through the driver.
const Job = struct {
    query: query.Query = undefined,
    rows: u32 = 0,
    submitted: u64 = 0,
    ended: bool = false,

    fn exchange(self: *Job) driver_type.Exchange {
        assert(!self.ended);
        assert(self.rows == 0);
        return .{ .context = self, .start = start, .receive = receive };
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(!self.ended);
        self.query = query.startSimple(writer, "SELECT 1") catch return error.ExchangeFailed;
    }

    fn receive(context: *anyopaque, frame: wire.Frame, _: *wire.Writer) error{ExchangeFailed}!driver_type.Exchange.Step {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(!self.ended);
        switch (self.query.receive(frame) catch return error.ExchangeFailed) {
            .pending => return .pending,
            .row => |row| {
                var taken = row;
                const field = taken.field() catch return error.ExchangeFailed;
                if (field == null or !std.mem.eql(u8, field.?, "1")) return error.ExchangeFailed;
                self.rows += 1;
                return .pending;
            },
            .done => |outcome| {
                if (outcome.sqlstate != null) return error.ExchangeFailed;
                return .{ .done = outcome.status };
            },
        }
    }
};

const Workload = struct {
    random: std.Random.DefaultPrng,
    table: connections.Table,
    net: Net,
    driver: Driver,
    jobs: [jobs_max]Job,
    jobs_count: u32,
    /// Ticks at which outages and slow spells start, and how long each outage lasts.
    outage_at: [outages]u64,
    outage_ticks: [outages]u64,
    slow_at: [slow_spells]u64,
    /// Jobs submitted from here on, while calm, must all be done.
    settled_at: u64,
    clients: [clients]io.PeerId,
    counts: Counts,
};

fn nowOf(tick: u64) u64 {
    assert(tick <= ticks_total + login_ticks * 4);
    const now = tick * constants.tick_ns;
    assert(now / constants.tick_ns == tick);
    return now;
}

fn fold(w: *Workload, value: u64) void {
    assert(w.jobs_count <= jobs_max);
    assert(value <= std.math.maxInt(u32)); // Tags and outcome numbers.
    w.counts.trace = (w.counts.trace ^ value) *% fnv_prime;
}

/// Draws the script: outages and slow spells spread over the ticks before `calm_from`.
fn drawScript(w: *Workload) void {
    const random = w.random.random();
    const span = calm_from / outages;
    for (0..outages) |index| {
        const start: u64 = @as(u64, @intCast(index)) * span + 200;
        w.outage_at[index] = start + random.uintLessThan(u64, span - outage_ticks_max - 200);
        w.outage_ticks[index] = 1 + random.uintLessThan(u64, outage_ticks_max);
    }
    const slow_span = calm_from / slow_spells;
    for (0..slow_spells) |index| {
        const start: u64 = @as(u64, @intCast(index)) * slow_span;
        w.slow_at[index] = start + random.uintLessThan(u64, slow_span - slow_ticks);
    }
    w.settled_at = calm_from + login_ticks + retry_ticks + wait_ticks + query_ticks;
    assert(w.outage_at[outages - 1] + outage_ticks_max < calm_from);
    assert(w.settled_at < ticks_total);
}

/// Moves Postgres through the script at `tick`.
fn script(w: *Workload, tick: u64) void {
    assert(tick <= ticks_total + login_ticks * 4);
    for (w.outage_at, w.outage_ticks) |at, length| {
        if (tick == at) w.net.crash();
        if (tick == at + length) w.net.up = true;
    }
    var slow = false;
    for (w.slow_at) |at| slow = slow or (tick >= at and tick < at + slow_ticks);
    w.net.slow = slow;
    if (tick == ticks_total) {
        w.net.crash(); // Down for good.
        w.net.gone = true;
    }
    assert(!w.net.slow or tick < calm_from);
}

fn submitJobs(w: *Workload, tick: u64) Error!void {
    assert(tick < ticks_total);
    // About one job every eight ticks: a job takes a few ticks of round trips, so four
    // slots keep up while Postgres is up and calm.
    const arrivals: u32 = @intFromBool(w.random.random().uintLessThan(u32, 8) == 0);
    for (0..arrivals) |_| {
        if (w.jobs_count == jobs_max) return;
        const job = &w.jobs[w.jobs_count];
        job.* = .{ .submitted = tick };
        w.driver.submit(w.jobs_count, job.exchange(), nowOf(tick)) catch return error.InvariantBroken;
        w.jobs_count += 1;
        w.counts.jobs += 1;
    }
    assert(w.jobs_count <= jobs_max);
}

/// Checks one ended job against its bounds.
fn ended(w: *Workload, done: driver_type.Done, tick: u64) Error!void {
    assert(w.jobs_count <= jobs_max);
    assert(tick <= ticks_total + login_ticks * 4);
    if (done.tag >= w.jobs_count) return error.InvariantBroken;
    const job = &w.jobs[@intCast(done.tag)];
    if (job.ended) return error.InvariantBroken;
    if (tick - job.submitted > wait_ticks + query_ticks) return error.InvariantBroken;
    job.ended = true;
    fold(w, done.tag);
    done.result catch |err| {
        // Folded as fixed numbers: an error's integer may differ between builds.
        switch (err) {
            error.ConnectionUnavailable => {
                w.counts.unavailable += 1;
                fold(w, 1);
            },
            error.TimedOut => {
                w.counts.timeouts += 1;
                fold(w, 2);
            },
            error.ConnectionLost => {
                w.counts.lost += 1;
                fold(w, 3);
            },
            // The stand-in answers every query it is sent.
            error.ExchangeFailed => return error.InvariantBroken,
        }
        if (job.submitted >= w.settled_at and tick < ticks_total) return error.InvariantBroken;
        return;
    };
    if (job.rows != 1) return error.InvariantBroken;
    w.counts.done += 1;
    fold(w, 4);
}

/// One tick: the script, every completion, the driver's tick, then every job ended.
fn step(w: *Workload, tick: u64) Error!void {
    assert(tick <= ticks_total + login_ticks * 4);
    assert(tick == 0 or w.net.tick == tick - 1);
    w.net.tick = tick;
    script(w, tick);
    const now = nowOf(tick);
    var completions: [ops_max]io.Completion = undefined;
    var polls: u32 = 0;
    while (polls < ops_max) : (polls += 1) {
        const count = w.net.poll(&completions);
        for (completions[0..count]) |completion| {
            if (!Driver.owns(completion.id)) return error.InvariantBroken;
            w.driver.onCompletion(completion, now);
        }
        if (count == 0) break;
    }
    w.driver.tick(now);
    var taken: u32 = 0;
    while (taken < driver_type.jobs_max) : (taken += 1) {
        const done = w.driver.nextDone() orelse break;
        try ended(w, done, tick);
    }
    if (tick < ticks_total) try submitJobs(w, tick);
}

fn setUp(w: *Workload, seed: u64, startup: *cc.StartupAllocator) Error!void {
    assert(startup.allocationAllowed());
    const gpa = startup.allocator();
    w.random = .init(seed);
    w.counts = .{};
    w.table = connections.Table.initReserved(gpa, table_size, slots) catch return error.InvariantBroken;
    // Clients hold every entry accepts may take; the next accept is refused.
    for (&w.clients, 0..) |*client, index| client.* = w.table.acquire(@intCast(100 + index)) catch return error.InvariantBroken;
    if (w.table.acquire(99)) |_| return error.InvariantBroken else |_| w.counts.accepts_refused += 1;
    w.net = .{ .random = &w.random, .table = &w.table, .counts = &w.counts };
    w.driver = Driver.init(startup, &w.net, &w.table, .{
        .address = io.Address.ipv4(.{ 10, 0, 0, 4 }, 5432),
        .user = "app",
        .database = "coalition",
        .password = password,
        .size = slots,
    }) catch return error.InvariantBroken;
    w.jobs_count = 0;
    drawScript(w);
    assert(w.table.acceptFull());
}

fn runOnce(seed: u64, w: *Workload) Error!Counts {
    const per_slot: u64 = constants.postgres_message_size_max + constants.postgres_send_size_max;
    const budget: u64 = slots * per_slot + table_size * connections.entry_bytes;
    var startup: cc.StartupAllocator = .init(std.heap.page_allocator, budget);
    const gpa = startup.allocator();
    try setUp(w, seed, &startup);
    startup.finishStartup();
    var tick: u64 = 0;
    while (tick <= ticks_total) : (tick += 1) try step(w, tick);
    // Postgres is down for good: every slot closes once its operations are back.
    const end = ticks_total + login_ticks * 4;
    while (tick < end and !finished(w)) : (tick += 1) try step(w, tick);
    if (!finished(w)) return error.InvariantBroken;
    w.counts.ticks = tick;
    for (w.jobs[0..w.jobs_count]) |job| if (!job.ended) return error.InvariantBroken;
    if (w.counts.connects_table_full != 0 or w.table.count() != clients) return error.InvariantBroken;
    const c = w.counts;
    if (c.done + c.unavailable + c.timeouts + c.lost != c.jobs) return error.InvariantBroken;
    w.driver.stop(nowOf(tick));
    if (!w.driver.finished()) return error.InvariantBroken;
    startup.beginShutdown();
    w.driver.deinit(gpa);
    w.table.deinit(gpa);
    return c;
}

fn finished(w: *const Workload) bool {
    assert(w.jobs_count <= jobs_max);
    assert(w.net.tick >= ticks_total);
    for (w.net.pending) |each| if (each != null) return false;
    for (0..slots) |index| if (w.driver.phase(@intCast(index)) != .closed) return false;
    return w.driver.waitingCount() == 0;
}

/// Runs the workload twice with the same seed and checks that both runs did the same
/// thing, count for count.
pub fn run(seed: u64) Error!Counts {
    // The workload holds every job, so it lives in static memory rather than on the stack.
    const static = struct {
        var workload: Workload = undefined;
    };
    const counts = try runOnce(seed, &static.workload);
    const again = try runOnce(seed, &static.workload);
    if (!std.meta.eql(counts, again)) return error.InvariantBroken;
    assert(counts.trace != fnv_offset);
    assert(counts.jobs > 0);
    return counts;
}
