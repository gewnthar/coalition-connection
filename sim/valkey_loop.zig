//! Valkey loop workload for the simulation run.
//!
//! The real Valkey driver (src/valkey/driver.zig) runs over a scripted network that stands
//! for one Valkey host, through the I/O contract's calls: connects, sends, receives, drops,
//! cancels and releases, each counted on a real connection table (src/live/connections.zig)
//! with the calls the real I/O types make. The table keeps entries for the pool, and
//! clients hold every other entry from the start, so the run also shows a full table never
//! locks the pool out. The scripted Valkey reads each command from the bytes sent, keeps a
//! store of keys, and answers after a drawn delay, a drawn number of bytes per receive.
//!
//! The script: Valkey goes down (it crashes, resetting every connection and losing its
//! store, then refuses connects or lets them go unanswered until it is back) and restarts,
//! and in slow spells some answers come later than a command's deadline, and some drops
//! fail until the driver has to cancel. Jobs (GET, SET with an expiry, DEL on a few keys,
//! never two at once on one key) arrive all along.
//!
//! Checked as the run goes, against a model of the store:
//!   - each job ends exactly once, within the wait for a connection plus a command's
//!     timeout of being submitted, never later;
//!   - a GET's value and a DEL's flag match the model; a SET or DEL that ended in an error
//!     leaves its key unknown until the next one that worked, since Valkey may have
//!     applied it; a crash empties every key no job is on;
//!   - once Valkey has been up and calm for a login timeout and a wait, every job ends with
//!     a result: the driver reconnects on its own;
//!   - a connect never finds the table full.
//! At the end Valkey goes down for good: every slot closes, and the table is empty but for
//! the clients. Each job's end folds into a trace hash, and the workload runs twice per
//! seed: both runs must match, count for count.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const constants = cc.constants;
const io = cc.io;
const connections = cc.live.connections;
const commands = cc.valkey.commands;
const driver_type = cc.valkey.driver;

pub const Error = error{InvariantBroken};

const slots: u32 = 4;
const clients: u32 = 6;
/// Entries: the clients, and one kept for each slot.
const table_size: u32 = clients + slots;
const keys_count: u32 = 8;
const ticks_total: u32 = 9_000;
/// The last outage or slow spell ends by here; the run then stays calm until the end.
const calm_from: u32 = 6_500;
const outages: u32 = 4;
/// Up to twice a login timeout, so slots try again while Valkey is still down.
const outage_ticks_max: u32 = 1_100;
const slow_spells: u32 = 3;
const slow_ticks: u32 = 600;
/// A draining slot may hold a send, a receive and a cancel at once.
const ops_max: u32 = 3 * slots;
const buffer_size: u32 = 128;
const chunk_max: u32 = 7;

const login_ticks: u64 = constants.valkey_login_timeout_ns / constants.tick_ns;
const command_ticks: u64 = constants.valkey_command_timeout_ns / constants.tick_ns;
const wait_ticks: u64 = constants.valkey_connection_wait_ns / constants.tick_ns;
const jobs_max: u32 = 4_000;

const hello_accepted = "%2\r\n$6\r\nserver\r\n$6\r\nvalkey\r\n$5\r\nproto\r\n:3\r\n";

comptime {
    assert(ticks_total + login_ticks * 4 < constants.sim_ticks_max);
    assert(calm_from + login_ticks + wait_ticks + command_ticks < ticks_total);
    assert(table_size <= constants.connection_table_size_max);
}

pub const Counts = struct {
    jobs: u64 = 0,
    results: u64 = 0,
    unavailable: u64 = 0,
    timeouts: u64 = 0,
    lost: u64 = 0,
    gets_hit: u64 = 0,
    connects: u64 = 0,
    connects_refused: u64 = 0,
    connects_silent: u64 = 0,
    logins: u64 = 0,
    crashes: u64 = 0,
    drops_failed: u64 = 0,
    cancels: u64 = 0,
    accepts_refused: u64 = 0,
    connects_table_full: u64 = 0,
    clients_returned: u64 = 0,
    ticks: u64 = 0,
    trace: u64 = fnv_offset,
};

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

/// A key's value in the model: known to be absent, known to be job n's value, or unknown.
const Model = union(enum) { absent, job: u32, unknown };

/// The server's end of one connection, by table index.
const Conn = struct {
    live: bool = false,
    peer: io.PeerId = 0,
    /// Valkey crashed with it open, or the driver dropped it.
    reset: bool = false,
    dropped: bool = false,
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

/// The scripted Valkey host, and the I/O type the driver runs on.
const Net = struct {
    random: *std.Random.DefaultPrng,
    table: *connections.Table,
    tick: u64 = 0,
    up: bool = true,
    slow: bool = false,
    /// Down for good, refusing every connect at once, so the run can end.
    gone: bool = false,
    conns: [table_size]Conn = @splat(.{}),
    store: [keys_count]?u32 = @splat(null),
    pending: [ops_max]?Pending = @splat(null),
    sockets: io.Socket = 1000,
    counts: *Counts,

    fn draw(self: *Net, below: u32) u32 {
        assert(below > 0);
        assert(self.tick <= ticks_total + login_ticks * 4);
        return self.random.random().uintLessThan(u32, below);
    }

    pub fn submit(self: *Net, submission: io.Submission) io.SubmitError!void {
        // Every id the driver hands out is one of its own, so the loop can route it back.
        assert(Driver.owns(submission.id));
        // The checks the real types make on the bytes, and distinct ids in flight.
        io.real.assertOperationBytes(submission.operation);
        for (self.pending) |each| if (each) |p| assert(p.submission.id != submission.id);
        if (io.operationPeer(submission.operation)) |peer| self.table.assertRoomFor(peer, submission.operation);
        var free: ?u32 = null;
        for (self.pending, 0..) |each, index| {
            if (each == null and free == null) free = @intCast(index);
        }
        // The driver keeps an operation and a cancel per slot at most.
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
        assert(connect.timeout_ns == constants.valkey_login_timeout_ns);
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
        self.conns[index] = .{};
    }

    fn connOf(self: *Net, peer: io.PeerId) *Conn {
        const index = @as(connections.IdParts, @bitCast(peer)).index;
        assert(index < table_size);
        assert(self.conns[index].live and self.conns[index].peer == peer);
        return &self.conns[index];
    }

    /// Valkey crashes: every connection resets and the store is lost.
    fn crash(self: *Net) void {
        assert(self.up);
        self.up = false;
        self.counts.crashes += 1;
        for (&self.conns) |*conn| {
            if (conn.live) conn.reset = true;
        }
        self.store = @splat(null);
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

    /// Answers the one whole command in the connection's inbound bytes, if there is one.
    fn serve(self: *Net, conn: *Conn) void {
        assert(conn.live and !conn.reset);
        var arguments: [5][]const u8 = undefined;
        const parsed = parseCommand(conn.inbound[0..conn.inbound_len], &arguments) orelse return;
        // The driver sends one command and waits for its answer.
        assert(parsed.consumed == conn.inbound_len);
        assert(conn.out_read == conn.out_len);
        conn.inbound_len = 0;
        conn.out_len = 0;
        conn.out_read = 0;
        self.answer(conn, arguments[0..parsed.count]);
        const late = self.slow and self.draw(2) == 0;
        conn.out_at = self.tick + if (late) 1 + self.draw(2 * command_ticks) else self.draw(3);
    }

    fn answer(self: *Net, conn: *Conn, arguments: []const []const u8) void {
        assert(arguments.len >= 2);
        const name = arguments[0];
        var writer: std.Io.Writer = .fixed(&conn.out);
        if (std.mem.eql(u8, name, "HELLO")) {
            assert(arguments.len == 5 and std.mem.eql(u8, arguments[1], "3"));
            assert(std.mem.eql(u8, arguments[3], "app") and std.mem.eql(u8, arguments[4], "secret"));
            writer.writeAll(hello_accepted) catch unreachable; // The buffer holds it.
            self.counts.logins += 1;
        } else {
            const key = keyIndex(arguments[1]);
            if (std.mem.eql(u8, name, "GET")) {
                if (self.store[key]) |job| {
                    writer.print("$9\r\nv{d:0>8}\r\n", .{job}) catch unreachable;
                } else writer.writeAll("_\r\n") catch unreachable;
            } else if (std.mem.eql(u8, name, "SET")) {
                assert(arguments.len == 5 and std.mem.eql(u8, arguments[3], "EX"));
                self.store[key] = jobOf(arguments[2]);
                writer.writeAll("+OK\r\n") catch unreachable;
            } else {
                assert(std.mem.eql(u8, name, "DEL"));
                writer.print(":{d}\r\n", .{@intFromBool(self.store[key] != null)}) catch unreachable;
                self.store[key] = null;
            }
        }
        conn.out_len = @intCast(writer.end);
        assert(conn.out_len > 0);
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

const Parsed = struct { consumed: u32, count: u32 };

/// Reads one RESP command, an array of bulk strings, from the front of `input`: null until
/// all of it has arrived.
fn parseCommand(input: []const u8, arguments: *[5][]const u8) ?Parsed {
    assert(input.len <= buffer_size);
    if (input.len < 4) return null;
    assert(input[0] == '*');
    const count: u32 = input[1] - '0';
    assert(count >= 2 and count <= 5 and input[2] == '\r');
    var at: u32 = 4;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const line_end = std.mem.findScalarPos(u8, input, at, '\r') orelse return null;
        assert(input[at] == '$');
        const length = std.fmt.parseInt(u32, input[at + 1 .. line_end], 10) catch unreachable;
        const start = line_end + 2;
        if (start + length + 2 > input.len) return null;
        arguments[index] = input[start..][0..length];
        at = @intCast(start + length + 2);
    }
    assert(at <= input.len);
    return .{ .consumed = at, .count = count };
}

fn keyIndex(key: []const u8) u32 {
    assert(key.len == 2 and key[0] == 'k');
    const index: u32 = key[1] - '0';
    assert(index < keys_count);
    return index;
}

/// The job whose value `value` is: "v" and its number in eight digits.
fn jobOf(value: []const u8) u32 {
    assert(value.len == 9 and value[0] == 'v');
    const job = std.fmt.parseInt(u32, value[1..], 10) catch unreachable;
    assert(job < jobs_max);
    return job;
}

const Kind = enum(u8) { get, set, del };

const Job = struct {
    key: u32,
    kind: Kind,
    submitted: u64,
    ended: bool,
};

const Driver = driver_type.Driver(Net);

const Workload = struct {
    random: std.Random.DefaultPrng,
    table: connections.Table,
    net: Net,
    driver: Driver,
    model: [keys_count]Model,
    /// The job on each key, if any: never two at once.
    busy: [keys_count]?u32,
    jobs: [jobs_max]Job,
    jobs_count: u32,
    /// Each job's value: "v" and its number in eight digits.
    values: [jobs_max][9]u8,
    /// Ticks at which outages and slow spells start, and how long each outage lasts.
    outage_at: [outages]u64,
    outage_ticks: [outages]u64,
    slow_at: [slow_spells]u64,
    /// Jobs submitted from here on, while calm, must all get results.
    settled_at: u64,
    /// The clients holding every entry accepts may take.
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
    w.settled_at = calm_from + login_ticks + wait_ticks + command_ticks;
    assert(w.outage_at[outages - 1] + outage_ticks_max < calm_from);
    assert(w.settled_at < ticks_total);
}

/// Moves Valkey through the script at `tick`.
fn script(w: *Workload, tick: u64) void {
    assert(tick <= ticks_total + login_ticks * 4);
    for (w.outage_at, w.outage_ticks) |at, length| {
        if (tick == at) crashAll(w);
        if (tick == at + length) w.net.up = true;
    }
    var slow = false;
    for (w.slow_at) |at| slow = slow or (tick >= at and tick < at + slow_ticks);
    w.net.slow = slow;
    if (tick == ticks_total) {
        crashAll(w); // Down for good.
        w.net.gone = true;
    }
    assert(!w.net.slow or tick < calm_from);
}

/// Valkey crashes: its store is lost, so every key no job is on is known absent, and a
/// key with a job on it is unknown until that job ends.
fn crashAll(w: *Workload) void {
    assert(w.net.up);
    w.net.crash();
    for (&w.model, w.busy) |*model, busy| model.* = if (busy == null) .absent else .unknown;
    assert(!w.net.up);
}

fn submitJobs(w: *Workload, tick: u64) Error!void {
    assert(tick < ticks_total);
    const random = w.random.random();
    const arrivals = random.uintLessThan(u32, 3);
    for (0..arrivals) |_| {
        if (w.jobs_count == jobs_max) return;
        const key = random.uintLessThan(u32, keys_count);
        if (w.busy[key] != null) continue;
        const job = w.jobs_count;
        const kind: Kind = @fromBackingInt(@intCast(random.uintLessThan(u8, 3)));
        _ = std.fmt.bufPrint(&w.values[job], "v{d:0>8}", .{job}) catch unreachable;
        const key_text = &key_names[key];
        const command: commands.Command = switch (kind) {
            .get => .{ .get = key_text },
            .set => .{ .set = .{ .key = key_text, .value = &w.values[job], .seconds = 60 } },
            .del => .{ .del = key_text },
        };
        w.driver.submit(job, command, nowOf(tick)) catch return error.InvariantBroken;
        w.jobs[job] = .{ .key = key, .kind = kind, .submitted = tick, .ended = false };
        w.busy[key] = job;
        w.jobs_count += 1;
        w.counts.jobs += 1;
    }
    assert(w.jobs_count <= jobs_max);
}

const key_names = [keys_count][2]u8{ "k0".*, "k1".*, "k2".*, "k3".*, "k4".*, "k5".*, "k6".*, "k7".* };

/// Checks one ended job against the model and its bounds, then updates the model.
fn ended(w: *Workload, done: driver_type.Done, tick: u64) Error!void {
    assert(w.jobs_count <= jobs_max);
    assert(tick <= ticks_total + login_ticks * 4);
    if (done.tag >= w.jobs_count) return error.InvariantBroken;
    const job = &w.jobs[@intCast(done.tag)];
    if (job.ended or w.busy[job.key] != @as(u32, @intCast(done.tag))) return error.InvariantBroken;
    if (tick - job.submitted > wait_ticks + command_ticks) return error.InvariantBroken;
    job.ended = true;
    w.busy[job.key] = null;
    fold(w, done.tag);
    const result = done.result catch |err| {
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
            else => return error.InvariantBroken, // The workload sends only valid commands.
        }
        // Valkey may have applied a SET or DEL whose answer never came.
        if (err != error.ConnectionUnavailable and job.kind != .get) w.model[job.key] = .unknown;
        if (job.submitted >= w.settled_at and tick < ticks_total) return error.InvariantBroken;
        return;
    };
    w.counts.results += 1;
    try checkResult(w, job, @intCast(done.tag), result);
}

fn checkResult(w: *Workload, job: *const Job, tag: u32, result: cc.valkey.commands.Result) Error!void {
    assert(job.ended);
    const model = w.model[job.key];
    switch (job.kind) {
        .get => {
            const value = result.value;
            fold(w, @intFromBool(value != null));
            if (value != null) w.counts.gets_hit += 1;
            switch (model) {
                .unknown => {},
                .absent => if (value != null) return error.InvariantBroken,
                .job => |holder| if (value == null or !std.mem.eql(u8, value.?, &w.values[holder])) return error.InvariantBroken,
            }
        },
        .set => {
            if (result != .ok) return error.InvariantBroken;
            w.model[job.key] = .{ .job = tag };
        },
        .del => {
            const existed = result.flag;
            if (model != .unknown and existed != (model != .absent)) return error.InvariantBroken;
            w.model[job.key] = .absent;
        },
    }
    assert(w.busy[job.key] == null);
}

/// One tick: the script, every completion, the driver's tick, then every result.
fn step(w: *Workload, tick: u64) Error!void {
    assert(tick <= ticks_total + login_ticks * 4);
    assert(tick == 0 or w.net.tick == tick - 1);
    if (tick == w.settled_at) try clientReturns(w);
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
    while (taken < driver_type.commands_max) : (taken += 1) {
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
        .address = io.Address.ipv4(.{ 10, 0, 0, 3 }, 6379),
        .username = "app",
        .password = "secret",
        .size = slots,
    }) catch return error.InvariantBroken;
    w.model = @splat(.absent);
    w.busy = @splat(null);
    w.jobs_count = 0;
    drawScript(w);
    assert(w.table.acceptFull());
}

fn runOnce(seed: u64, w: *Workload) Error!Counts {
    assert(slots <= driver_type.slots_max);
    assert(keys_count <= key_names.len);
    const budget: u64 = 2 * @as(u64, slots) * constants.valkey_message_size_max + table_size * connections.entry_bytes;
    var startup: cc.StartupAllocator = .init(std.heap.page_allocator, budget);
    const gpa = startup.allocator();
    try setUp(w, seed, &startup);
    startup.finishStartup();
    var tick: u64 = 0;
    while (tick <= ticks_total) : (tick += 1) try step(w, tick);
    // Valkey is down for good: every slot closes once its operation is back.
    const end = ticks_total + login_ticks * 4;
    while (tick < end and !finished(w)) : (tick += 1) try step(w, tick);
    if (!finished(w)) return error.InvariantBroken;
    w.counts.ticks = tick;
    for (w.jobs[0..w.jobs_count]) |job| if (!job.ended) return error.InvariantBroken;
    if (w.counts.connects_table_full != 0 or w.table.count() != clients) return error.InvariantBroken;
    const c = w.counts;
    if (c.results + c.unavailable + c.timeouts + c.lost != c.jobs) return error.InvariantBroken;
    if (c.clients_returned != 1) return error.InvariantBroken;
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
    // The workload holds every job and the driver's reply table, so it lives in static
    // memory rather than on the stack.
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

/// With the pool connected, a client leaves and another takes its entry: the pool's
/// connections never cost clients one of theirs.
fn clientReturns(w: *Workload) Error!void {
    assert(w.net.up and !w.net.gone);
    if (w.table.count() <= clients) return error.InvariantBroken; // The pool is connected.
    w.table.setState(w.clients[0], .closing);
    _ = w.table.release(w.clients[0]) catch return error.InvariantBroken;
    w.clients[0] = w.table.acquire(99) catch return error.InvariantBroken;
    w.counts.clients_returned += 1;
    assert(w.table.acceptFull());
}
