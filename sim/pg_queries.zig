//! Postgres query workload for the simulation run.
//!
//! A scripted Postgres answers extended queries sent through the real pool and query types
//! (src/pg/pool.zig, src/pg/query.zig) over a few connections. Each connection logs in
//! after a drawn delay, and now and then its login hangs past the login timeout. Each query
//! binds its job's number and a name, and the server reads the bytes the client wrote: the
//! Parse must carry the statement, the Bind the job's values, and the batch must end in a
//! Sync. Then the server draws its answer: rows built from the job's number (some with a
//! null column), a unique-key error, an answer that starts only after the query timeout,
//! or no answer at all. Some errors refuse the Parse itself, some answers carry a notice,
//! and some leave the connection inside a transaction, which the pool must close rather
//! than hand to the next query. Answers arrive after a drawn delay, a drawn number of bytes a tick,
//! so messages split at every byte. Queries that find every slot busy are refused and come
//! back on a later tick.
//!
//! Checked as the run goes:
//!   - each job ends exactly once, and the way its answer was drawn: rows, the error's
//!     SQLSTATE, or a timeout; a query whose answer starts in time never times out, and
//!     one whose answer is late or missing always does;
//!   - every row holds exactly the values the server put in it, in order;
//!   - a query completes only before its deadline, and the pool closes a connection, and
//!     ends its query, on the tick its deadline falls on;
//!   - the pool's busy slots are exactly the slots with a job, and its connecting slots
//!     exactly those logging in.
//! At the end every job has ended, nothing is busy, and the counts add up.
//!
//! Each job's end folds into a trace hash, and the workload runs twice per seed: both runs
//! must match, count for count.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const constants = cc.constants;
const wire = cc.pg.wire;
const query = cc.pg.query;
const pool_type = cc.pg.pool;

pub const Error = error{InvariantBroken};

/// Connections in the pool: few, so queries meet a full pool often.
const slots: u32 = 4;
/// Jobs the run submits.
const jobs_total: u32 = 600;
/// Ticks a login, or the start of an answer, takes when it isn't late.
const delay_ticks_max: u32 = 5;
/// Most answer bytes that arrive in one tick.
const chunk_max: u32 = 48;
/// Most rows one answer carries.
const rows_max: u32 = 4;
/// Percent of logins that hang, and of answers that never come, come late, or are an error.
const login_hang_percent: u32 = 3;
const silent_percent: u32 = 3;
const late_percent: u32 = 3;
const error_percent: u32 = 10;
const notice_percent: u32 = 10;
const transaction_percent: u32 = 3;

const query_ticks: u64 = constants.postgres_query_timeout_ns / constants.tick_ns;
const login_ticks: u64 = constants.postgres_login_timeout_ns / constants.tick_ns;

const Lookup = query.Statement(
    "SELECT id, active FROM pilots WHERE corporation = $1 AND name = $2",
    &.{ .int8, .text },
    &.{ .int8, .bool },
);

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

pub const Counts = struct {
    logins: u64 = 0,
    login_timeouts: u64 = 0,
    queries: u64 = 0,
    refused: u64 = 0,
    completed: u64 = 0,
    server_errors: u64 = 0,
    timeouts: u64 = 0,
    left_in_transaction: u64 = 0,
    rows: u64 = 0,
    bytes: u64 = 0,
    ticks: u64 = 0,
    trace: u64 = fnv_offset,
};

const Outcome = enum(u8) { rows, server_error, timeout };

/// A connection as the client and the scripted server both see it.
const Connection = struct {
    request: [512]u8 = undefined,
    answer: [2048]u8 = undefined,
    answer_length: u32 = 0,
    /// Answer bytes the client has received, and how many of those it has decoded.
    delivered: u32 = 0,
    decoded: u32 = 0,
    /// The tick the login finishes, or the answer starts arriving.
    ready_tick: u64 = 0,
    /// The login's or the query's deadline, as the pool set it.
    deadline: u64 = 0,
    job: ?u32 = null,
    expected: Outcome = .rows,
    expected_rows: u32 = 0,
    expected_status: query.TransactionStatus = .idle,
    rows_seen: u32 = 0,
    query: query.Query = undefined,
};

const Workload = struct {
    random: std.Random.DefaultPrng,
    pool: pool_type.Pool,
    connections: [slots]Connection,
    ended: [jobs_total]bool,
    submitted: u32,
    counts: Counts,
};

fn now(tick: u64) u64 {
    assert(tick <= constants.sim_ticks_max);
    assert(constants.tick_ns > 0);
    return tick * constants.tick_ns;
}

/// True on `chance` percent of draws. Every caller names its chance at compile time, so the
/// check runs there: 0 or 100 would leave one of the caller's branches never drawn.
fn percent(w: *Workload, comptime chance: u32) bool {
    comptime assert(chance > 0 and chance < 100);
    assert(w.submitted <= jobs_total);
    return w.random.random().uintLessThan(u32, 100) < chance;
}

fn fold(w: *Workload, value: u64) void {
    assert(w.counts.ticks <= constants.sim_ticks_max);
    const before = w.counts.trace;
    w.counts.trace = (w.counts.trace ^ value) *% fnv_prime;
    assert(w.counts.trace != before or value == 0);
}

/// Ends a job, once, the way its answer was drawn.
fn end(w: *Workload, slot: u32, outcome: Outcome, tick: u64) Error!void {
    const connection = &w.connections[slot];
    const job = connection.job orelse return error.InvariantBroken;
    assert(job < jobs_total);
    if (w.ended[job]) return error.InvariantBroken;
    if (outcome != connection.expected) return error.InvariantBroken;
    w.ended[job] = true;
    connection.job = null;
    switch (outcome) {
        .rows => w.counts.completed += 1,
        .server_error => w.counts.server_errors += 1,
        .timeout => w.counts.timeouts += 1,
    }
    fold(w, (tick << 32) | (@as(u64, job) << 8) | @backingInt(outcome));
    fold(w, connection.rows_seen);
    assert(w.connections[slot].job == null);
}

/// Closes every login and query past its deadline; a query ends as timed out.
fn expire(w: *Workload, tick: u64) Error!void {
    var expired: [pool_type.slots_max]pool_type.Slot = undefined;
    const found = w.pool.expire(now(tick), &expired);
    for (expired[0..found]) |slot| {
        // Deadlines are whole ticks, so each expires on the tick it falls on, not later.
        if (w.connections[slot].deadline != now(tick)) return error.InvariantBroken;
        if (w.connections[slot].job == null) {
            // A login that hung: it was drawn to finish only after its deadline.
            if (w.connections[slot].ready_tick < tick) return error.InvariantBroken;
            w.counts.login_timeouts += 1;
            continue;
        }
        try end(w, slot, .timeout, tick);
    }
    // Every expired slot was closed, so none of them can be busy or logging in.
    for (expired[0..found]) |slot| assert(w.pool.states[slot] == .closed);
    assert(found <= slots);
}

/// Opens closed connections and finishes the logins that are due.
fn logins(w: *Workload, tick: u64) void {
    for (&w.connections, 0..) |*connection, index| {
        const state = w.pool.states[index];
        if (state == .connecting and tick >= connection.ready_tick) {
            w.pool.connected(@intCast(index));
            w.counts.logins += 1;
        }
    }
    for (0..slots) |_| {
        const slot = w.pool.connect(now(tick)) catch break;
        const late = percent(w, login_hang_percent);
        const delay: u64 = if (late) login_ticks + 1 else 1 + w.random.random().uintAtMost(u32, delay_ticks_max);
        w.connections[slot].ready_tick = tick + delay;
        w.connections[slot].deadline = w.pool.deadline(slot);
    }
    assert(w.pool.count(.closed) == 0);
    assert(w.pool.count(.connecting) + w.pool.count(.idle) + w.pool.count(.busy) == slots);
}

/// Submits up to two jobs; a job that finds no idle slot waits for a later tick.
fn submit(w: *Workload, tick: u64) Error!void {
    for (0..2) |_| {
        if (w.submitted == jobs_total or !percent(w, 60)) return;
        const slot = w.pool.acquire(now(tick)) catch {
            w.counts.refused += 1;
            return;
        };
        const job = w.submitted;
        const connection = &w.connections[slot];
        // The pool hands out only idle slots, which hold no job.
        assert(connection.job == null);
        var writer: wire.Writer = .init(&connection.request);
        var name_buffer: [16]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buffer, "pilot-{d}", .{job % 10}) catch return error.InvariantBroken;
        const parameters: Lookup.Parameters = .{ .{ .int8 = job }, .{ .text = name } };
        connection.query = query.startExtended(&writer, Lookup, &parameters) catch return error.InvariantBroken;
        try serverRead(writer.written(), job, name);
        connection.job = job;
        connection.rows_seen = 0;
        connection.deadline = w.pool.deadline(slot);
        try script(w, slot, job, tick);
        w.submitted += 1;
        w.counts.queries += 1;
    }
    assert(w.submitted <= jobs_total);
}

/// The server's side of a request: Parse with the statement and two typed parameters,
/// Bind with the job's values in binary format, Describe, Execute, and a Sync to end it.
fn serverRead(request: []const u8, job: u32, name: []const u8) Error!void {
    assert(request.len > 0);
    assert(name.len > 0);
    var rest = request;
    const kinds = "PBDES";
    for (kinds) |kind| {
        if (rest.len < wire.header_size or rest[0] != kind) return error.InvariantBroken;
        const length: u32 = @intCast(std.mem.readInt(i32, rest[1..5], .big));
        if (length < 4 or rest.len < 1 + length) return error.InvariantBroken;
        const body = rest[5 .. 1 + length];
        switch (kind) {
            'P' => if (std.mem.find(u8, body, Lookup.text) == null) return error.InvariantBroken,
            'B' => if (!bindMatches(body, job, name)) return error.InvariantBroken,
            else => {},
        }
        rest = rest[1 + length ..];
    }
    if (rest.len != 0) return error.InvariantBroken;
}

/// Whether a Bind body is exactly the unnamed portal and statement, one binary format
/// code, the job as an int8 and the name as text, and one binary result format, built here
/// apart from the client's encoder.
fn bindMatches(body: []const u8, job: u32, name: []const u8) bool {
    assert(name.len < 16);
    assert(job < jobs_total);
    var expected: [64]u8 = undefined;
    var length: usize = 0;
    const head = "\x00\x00" ++ word16(1) ++ word16(1) ++ word16(2) ++ word32(8);
    @memcpy(expected[0..head.len], head);
    length = head.len;
    std.mem.writeInt(i64, expected[length..][0..8], job, .big);
    length += 8;
    std.mem.writeInt(i32, expected[length..][0..4], @intCast(name.len), .big);
    length += 4;
    @memcpy(expected[length..][0..name.len], name);
    length += name.len;
    const tail = word16(1) ++ word16(1);
    @memcpy(expected[length..][0..tail.len], &tail);
    length += tail.len;
    return std.mem.eql(u8, body, expected[0..length]);
}

/// Draws the server's answer to `job` and writes it into the connection's answer buffer.
fn script(w: *Workload, slot: u32, job: u32, tick: u64) Error!void {
    const connection = &w.connections[slot];
    assert(connection.job == job);
    var writer: Answer = .{ .buffer = &connection.answer };
    connection.delivered = 0;
    connection.decoded = 0;
    connection.expected_rows = 0;
    connection.ready_tick = tick + 1 + w.random.random().uintAtMost(u32, delay_ticks_max);
    connection.expected_status = .idle;
    // A notice may come between any two messages; here, after the first.
    const notice = percent(w, notice_percent);
    if (percent(w, error_percent)) {
        connection.expected = .server_error;
        // Half the errors refuse the Parse, and the server skips straight to the Sync; the
        // rest come from running the query, after its description.
        const at_parse = w.random.random().boolean();
        if (!at_parse) writer.message('1', "");
        if (notice) writer.message('N', "SNOTICE\x00C01000\x00\x00");
        if (!at_parse) {
            writer.message('2', "");
            writer.description();
        }
        writer.message('E', "SERROR\x00C23505\x00Mduplicate key\x00\x00");
        writer.message('Z', "I");
    } else {
        connection.expected = .rows;
        connection.expected_rows = w.random.random().uintAtMost(u32, rows_max);
        writer.message('1', "");
        if (notice) writer.message('N', "SNOTICE\x00C01000\x00\x00");
        writer.message('2', "");
        writer.description();
        for (0..connection.expected_rows) |index| writer.row(job, @intCast(index));
        writer.message('C', "SELECT\x00");
        // Now and then the connection is left inside a transaction, as a stray BEGIN
        // would leave it: the pool must close it rather than reuse it.
        if (percent(w, transaction_percent)) connection.expected_status = .in_transaction;
        writer.message('Z', if (connection.expected_status == .idle) "I" else "T");
    }
    if (percent(w, silent_percent)) {
        connection.expected = .timeout;
        connection.ready_tick = std.math.maxInt(u64);
    } else if (percent(w, late_percent)) {
        connection.expected = .timeout;
        connection.ready_tick = tick + query_ticks + 1 + w.random.random().uintAtMost(u32, delay_ticks_max);
    }
    connection.answer_length = writer.length;
    assert(writer.length <= connection.answer.len);
}

/// Builds backend messages into a fixed buffer, for the scripted server.
const Answer = struct {
    buffer: *[2048]u8,
    length: u32 = 0,

    fn message(self: *Answer, kind: u8, body: []const u8) void {
        assert(self.length + 5 + body.len <= self.buffer.len);
        assert(kind != 0);
        self.buffer[self.length] = kind;
        std.mem.writeInt(i32, self.buffer[self.length + 1 ..][0..4], @intCast(body.len + 4), .big);
        @memcpy(self.buffer[self.length + 5 ..][0..body.len], body);
        self.length += @intCast(5 + body.len);
    }

    fn description(self: *Answer) void {
        const id = "id\x00" ++ word32(0) ++ word16(0) ++ word32(20) ++ word16(8) ++ word32(-1) ++ word16(1);
        const active = "active\x00" ++ word32(0) ++ word16(0) ++ word32(16) ++ word16(1) ++ word32(-1) ++ word16(1);
        const body = word16(2) ++ id ++ active;
        assert(body.len > 2);
        self.message('T', body);
        assert(self.length >= 5 + body.len);
    }

    /// Row `index` of `job`: id job * 10 + index, active when index is even, and a null
    /// active on the fourth row.
    fn row(self: *Answer, job: u32, index: u32) void {
        assert(index < rows_max);
        var body: [2 + 4 + 8 + 4 + 1]u8 = undefined;
        std.mem.writeInt(i16, body[0..2], 2, .big);
        std.mem.writeInt(i32, body[2..6], 8, .big);
        std.mem.writeInt(i64, body[6..14], rowId(job, index), .big);
        if (index == 3) {
            std.mem.writeInt(i32, body[14..18], -1, .big);
            self.message('D', body[0..18]);
        } else {
            std.mem.writeInt(i32, body[14..18], 1, .big);
            body[18] = @intFromBool(index % 2 == 0);
            self.message('D', &body);
        }
        assert(self.length > 0);
    }
};

fn rowId(job: u32, index: u32) i64 {
    assert(job < jobs_total);
    assert(index < rows_max);
    return @as(i64, job) * 10 + index;
}

fn word16(comptime value: i16) [2]u8 {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(i16, &bytes, value, .big);
    return bytes;
}

fn word32(comptime value: i32) [4]u8 {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(i32, &bytes, value, .big);
    return bytes;
}

/// Hands each busy connection the answer bytes due this tick and takes every whole message
/// they complete.
fn deliver(w: *Workload, tick: u64) Error!void {
    for (&w.connections, 0..) |*connection, index| {
        if (connection.job == null or tick < connection.ready_tick) continue;
        // The pool expires deadlines first, so whatever is still busy is before its own.
        if (now(tick) >= w.pool.deadline(@intCast(index))) return error.InvariantBroken;
        const chunk = 1 + w.random.random().uintLessThan(u32, chunk_max);
        const arrived = @min(chunk, connection.answer_length - connection.delivered);
        connection.delivered += arrived;
        assert(connection.delivered <= connection.answer_length);
        assert(w.pool.states[index] == .busy);
        w.counts.bytes += arrived;
        try decode(w, @intCast(index), tick);
    }
}

fn decode(w: *Workload, slot: u32, tick: u64) Error!void {
    const connection = &w.connections[slot];
    assert(connection.job != null);
    for (0..connection.answer.len) |_| {
        assert(connection.decoded <= connection.delivered);
        const input = connection.answer[connection.decoded..connection.delivered];
        const frame = wire.decodeFrame(input) catch |err| switch (err) {
            error.Incomplete => return,
            else => return error.InvariantBroken,
        };
        connection.decoded += frame.consumed;
        const step = connection.query.receive(frame) catch return error.InvariantBroken;
        switch (step) {
            .pending => {},
            .row => |row| try checkRow(w, connection, row),
            .done => |outcome| {
                if (connection.decoded != connection.answer_length) return error.InvariantBroken;
                if (outcome.rows != connection.rows_seen) return error.InvariantBroken;
                const kind: Outcome = if (outcome.sqlstate) |code| blk: {
                    if (!std.mem.eql(u8, &code, "23505")) return error.InvariantBroken;
                    break :blk .server_error;
                } else .rows;
                if (kind == .rows and connection.rows_seen != connection.expected_rows) return error.InvariantBroken;
                if (outcome.status != connection.expected_status) return error.InvariantBroken;
                try end(w, slot, kind, tick);
                const kept = w.pool.release(slot, outcome.status);
                if (kept != (outcome.status == .idle)) return error.InvariantBroken;
                w.counts.left_in_transaction += @intFromBool(!kept);
                return;
            },
        }
    }
    // Every message is at least five bytes, so the loop runs out of answer first.
    return error.InvariantBroken;
}

fn checkRow(w: *Workload, connection: *Connection, row_given: query.Row) Error!void {
    assert(connection.job != null);
    assert(connection.rows_seen < rows_max);
    var row = row_given;
    const index = connection.rows_seen;
    const id_bytes = (row.field() catch return error.InvariantBroken) orelse return error.InvariantBroken;
    const id = query.decodeInt(i64, id_bytes) catch return error.InvariantBroken;
    if (id != rowId(connection.job.?, index)) return error.InvariantBroken;
    const active = row.field() catch return error.InvariantBroken;
    if (index == 3) {
        if (active != null) return error.InvariantBroken;
    } else {
        const flag = query.decodeBool(active orelse return error.InvariantBroken) catch return error.InvariantBroken;
        if (flag != (index % 2 == 0)) return error.InvariantBroken;
    }
    connection.rows_seen += 1;
    w.counts.rows += 1;
}

/// The pool's busy slots are those with a job, and its connecting slots those without one.
fn checkSlots(w: *const Workload) Error!void {
    assert(w.pool.size == slots);
    for (w.connections, 0..) |connection, index| {
        const state = w.pool.states[index];
        if ((state == .busy) != (connection.job != null)) return error.InvariantBroken;
    }
    assert(w.submitted <= jobs_total);
}

fn runOnce(seed: u64, w: *Workload) Error!Counts {
    w.* = .{
        .random = .init(seed ^ 0x9e3779b97f4a7c15),
        // No retry wait: this workload checks queries and their deadlines, and a slot that
        // closes logs in again on the same tick; sim/pg_loop.zig waits as the server does.
        .pool = .init(slots, .{ .retry_ns = 0 }),
        .connections = @splat(.{}),
        .ended = @splat(false),
        .submitted = 0,
        .counts = .{},
    };
    var tick: u64 = 0;
    while (tick < constants.sim_ticks_max) : (tick += 1) {
        try expire(w, tick);
        logins(w, tick);
        try submit(w, tick);
        try deliver(w, tick);
        try checkSlots(w);
        if (w.submitted == jobs_total and w.pool.count(.busy) == 0) break;
    }
    w.counts.ticks = tick;
    if (tick == constants.sim_ticks_max) return error.InvariantBroken;
    for (w.ended) |ended| if (!ended) return error.InvariantBroken;
    const c = w.counts;
    if (c.completed + c.server_errors + c.timeouts != jobs_total) return error.InvariantBroken;
    if (c.queries != jobs_total) return error.InvariantBroken;
    assert(w.pool.count(.busy) == 0);
    assert(w.submitted == jobs_total);
    return c;
}

/// Runs the workload twice with the same seed and checks that both runs did the same
/// thing, count for count.
pub fn run(seed: u64) Error!Counts {
    // The workload holds every connection's buffers, so it lives in static memory rather
    // than on the stack.
    const static = struct {
        var workload: Workload = undefined;
    };
    const counts = try runOnce(seed, &static.workload);
    const again = try runOnce(seed, &static.workload);
    if (!std.meta.eql(counts, again)) return error.InvariantBroken;
    assert(counts.trace != fnv_offset);
    assert(counts.queries == jobs_total);
    return counts;
}
