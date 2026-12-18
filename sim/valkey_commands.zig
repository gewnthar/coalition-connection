//! Valkey command workload for the simulation run.
//!
//! A scripted Valkey answers commands sent through the real pool and command types
//! (src/valkey/pool.zig, src/valkey/commands.zig) over a few connections, with every reply
//! read by the real RESP3 decoder. Each connection logs in with HELLO and AUTH: the server
//! checks the bytes, then after a drawn delay accepts, refuses the password, or hangs past
//! the login timeout. Each job sends one command (GET, SET with an expiry, DEL, EXPIRE, a
//! push or a pop) on keys and values built from its number, and the server checks the
//! bytes the client wrote against a copy built here apart from the encoder. Then it draws
//! its answer: the command's reply (a value or a null, a flag, a length), an error, a
//! reply of a type the command can't get (which closes the connection), a push's list
//! length as long as the values pushed or longer, a shorter one (which the client refuses,
//! keeping the connection since the reply was whole), an answer that
//! starts on or after the command's deadline, or no answer at all. A closed connection
//! logs in again only once the pool's retry time has passed. Answers arrive
//! after a drawn delay, a drawn number of bytes a tick, so replies split at every byte.
//! Commands that find every slot busy are refused and come back on a later tick.
//!
//! Checked as the run goes:
//!   - each job ends exactly once, the way its answer was drawn: the result the server
//!     meant, the error it sent, a short push, a closed connection, or a timeout; a command whose answer starts in time never
//!     times out, and one whose answer is late or missing always does;
//!   - a reply is taken only once all of it has arrived, and it takes all the bytes sent;
//!   - a login or command completes only before its deadline, and the pool closes a
//!     connection, ending its command, on the tick its deadline falls on;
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
const resp3 = cc.valkey.resp3;
const commands = cc.valkey.commands;
const pool_type = cc.valkey.pool;

pub const Error = error{InvariantBroken};

/// Connections in the pool: few, so commands meet a full pool often.
const slots: u32 = 4;
/// Jobs the run submits.
const jobs_total: u32 = 600;
/// Ticks a login, or the start of an answer, takes when it isn't late.
const delay_ticks_max: u32 = 5;
/// Most answer bytes that arrive in one tick.
const chunk_max: u32 = 16;
/// Most values one push sends.
const push_values_max: u32 = 4;
/// Percent of logins that hang or are refused, and of answers that never come, come late,
/// or are an error.
const login_hang_percent: u32 = 3;
const login_refuse_percent: u32 = 3;
const silent_percent: u32 = 3;
const late_percent: u32 = 3;
const error_percent: u32 = 10;
/// Percent of answers of a type the command can't get, which close the connection.
const broken_percent: u32 = 3;
/// Percent of push answers naming a list shorter than the values pushed, and the most a
/// push's list may hold beyond them (0 extra: exactly as many as pushed).
const short_percent: u32 = 10;
const push_extra_max: u32 = 3;

const command_ticks: u64 = constants.valkey_command_timeout_ns / constants.tick_ns;
const login_ticks: u64 = constants.valkey_login_timeout_ns / constants.tick_ns;

const username = "app";
const password = "secret\r\npass";
const hello_accepted = "%2\r\n$6\r\nserver\r\n$6\r\nvalkey\r\n$5\r\nproto\r\n:3\r\n";
const hello_refused = "-WRONGPASS invalid username-password pair\r\n";
const error_line = "ERR drawn by the simulation";

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

comptime {
    assert(push_values_max <= commands.push_values_max);
    assert(slots <= pool_type.slots_max);
    assert(delay_ticks_max > 0 and delay_ticks_max < command_ticks);
}

pub const Counts = struct {
    logins: u64 = 0,
    login_timeouts: u64 = 0,
    login_refused: u64 = 0,
    commands: u64 = 0,
    refused: u64 = 0,
    completed: u64 = 0,
    nulls: u64 = 0,
    server_errors: u64 = 0,
    broken: u64 = 0,
    /// Pushes refused because their reply named fewer values than they pushed.
    pushes_short: u64 = 0,
    /// Pushes whose reply, taken, named exactly the values pushed, and those naming more (a
    /// list that held values before).
    pushes_exact: u64 = 0,
    pushes_long: u64 = 0,
    timeouts: u64 = 0,
    bytes: u64 = 0,
    ticks: u64 = 0,
    trace: u64 = fnv_offset,
};

const Outcome = enum(u8) { result, server_error, broken, short, timeout };

/// A connection as the client and the scripted server both see it.
const Connection = struct {
    request: [256]u8 = undefined,
    answer: [256]u8 = undefined,
    answer_length: u32 = 0,
    /// Answer bytes the client has received.
    delivered: u32 = 0,
    /// The tick the answer starts arriving.
    ready_tick: u64 = 0,
    /// The login's or the command's deadline, as the pool set it.
    deadline: u64 = 0,
    job: ?u32 = null,
    kind: commands.Kind = .hello,
    /// Values the job's push sent (`commands.pushedOf`), 0 for any other command.
    pushed: u32 = 0,
    expected: Outcome = .result,
    /// The result the server meant, when `expected` is `.result`.
    expected_result: commands.Result = .ok,
    /// Backing for an expected value: "v" and the job's number.
    expected_value: [16]u8 = undefined,
    values: [32]resp3.Value = undefined,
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

/// Ticks from 1 to delay_ticks_max + 1.
fn delay(w: *Workload) u64 {
    assert(w.submitted <= jobs_total);
    const ticks = 1 + w.random.random().uintAtMost(u32, delay_ticks_max);
    assert(ticks >= 1 and ticks <= delay_ticks_max + 1);
    return ticks;
}

fn fold(w: *Workload, value: u64) void {
    assert(w.counts.ticks <= constants.sim_ticks_max);
    assert(w.submitted <= jobs_total);
    w.counts.trace = (w.counts.trace ^ value) *% fnv_prime;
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
        .result => w.counts.completed += 1,
        .server_error => w.counts.server_errors += 1,
        .broken => w.counts.broken += 1,
        .short => w.counts.pushes_short += 1,
        .timeout => w.counts.timeouts += 1,
    }
    fold(w, (tick << 32) | (@as(u64, job) << 8) | @backingInt(outcome));
    fold(w, @backingInt(connection.kind));
    assert(w.connections[slot].job == null);
}

/// Closes every login and command past its deadline; a command ends as timed out.
fn expire(w: *Workload, tick: u64) Error!void {
    var expired: [pool_type.slots_max]pool_type.Slot = undefined;
    const found = w.pool.expire(now(tick), &expired);
    for (expired[0..found]) |slot| {
        // Deadlines are whole ticks, so each expires on the tick it falls on, not later.
        if (w.connections[slot].deadline != now(tick)) return error.InvariantBroken;
        if (w.connections[slot].job == null) {
            // A login that hung: it was drawn to answer on its deadline's tick or later.
            if (w.connections[slot].ready_tick < tick) return error.InvariantBroken;
            w.counts.login_timeouts += 1;
            continue;
        }
        try end(w, slot, .timeout, tick);
    }
    for (expired[0..found]) |slot| assert(w.pool.states[slot] == .closed);
    assert(found <= slots);
}

/// Opens every closed connection: each sends HELLO, and the server draws its answer.
fn logins(w: *Workload, tick: u64) Error!void {
    for (0..slots) |_| {
        const slot = w.pool.connect(now(tick)) catch break;
        const connection = &w.connections[slot];
        assert(connection.job == null);
        const length = commands.encode(&connection.request, .{
            .hello = .{ .username = username, .password = password },
        }) catch return error.InvariantBroken;
        try serverRead(connection.request[0..length], &.{ "HELLO", "3", "AUTH", username, password });
        connection.kind = .hello;
        connection.pushed = 0;
        connection.deadline = w.pool.deadline(slot);
        connection.delivered = 0;
        const answer = if (percent(w, login_refuse_percent)) hello_refused else hello_accepted;
        @memcpy(connection.answer[0..answer.len], answer);
        connection.answer_length = answer.len;
        const late = percent(w, login_hang_percent);
        // A hung login's answer may start on its deadline's tick: the deadline wins.
        connection.ready_tick = tick + if (late) login_ticks + delay(w) - 1 else delay(w);
    }
    // A slot still closed is one waiting out its retry time.
    for (w.pool.states, 0..) |state, index| {
        if (index < slots and state == .closed and w.pool.retry_at[index] <= now(tick)) return error.InvariantBroken;
    }
    assert(w.pool.count(.closed) <= slots);
}

/// The server's side of a request: exactly `arguments`, encoded here as RESP arrays of bulk
/// strings, apart from the client's encoder.
fn serverRead(request: []const u8, arguments: []const []const u8) Error!void {
    assert(request.len > 0);
    assert(arguments.len > 0);
    var expected: [256]u8 = undefined;
    var length: usize = 0;
    const head = std.mem.print(&expected, "*{d}\r\n", .{arguments.len}) catch return error.InvariantBroken;
    length = head.len;
    for (arguments) |argument| {
        const written = std.mem.print(expected[length..], "${d}\r\n{s}\r\n", .{ argument.len, argument }) catch
            return error.InvariantBroken;
        length += written.len;
    }
    if (!std.mem.eql(u8, request, expected[0..length])) return error.InvariantBroken;
}

/// Names and arguments the job's command sends, for the server's copy.
const Job = struct {
    command: commands.Command,
    arguments: [2 + push_values_max][]const u8,
    count: u32,
};

/// Text a job's command points into, kept by the caller for as long as the command.
const JobText = struct {
    text: [4][16]u8 = undefined,
    values: [push_values_max][]const u8 = undefined,
};

/// Builds the command for `job` from text kept in `storage`, which outlives it.
fn jobCommand(w: *Workload, job: u32, storage: *JobText) Error!Job {
    assert(job < jobs_total);
    const text = &storage.text;
    const key = std.mem.print(&text[0], "k:{d}", .{job % 16}) catch return error.InvariantBroken;
    const value = std.mem.print(&text[1], "v{d}", .{job}) catch return error.InvariantBroken;
    const seconds = 1 + job % 3600;
    const seconds_text = std.mem.print(&text[2], "{d}", .{seconds}) catch return error.InvariantBroken;
    // A value may hold any byte, CR and LF among them.
    const second_value = std.mem.print(&text[3], "w\r\n{d}", .{job}) catch return error.InvariantBroken;
    const side: commands.Side = if (w.random.random().boolean()) .left else .right;
    storage.values = .{ value, "", second_value, key };
    const values: []const []const u8 = &storage.values;
    const pushed = 1 + w.random.random().uintLessThan(u32, push_values_max);
    const kinds = [_]commands.Kind{ .get, .set, .replace, .del, .expire, .push, .pop };
    var result: Job = .{ .command = undefined, .arguments = undefined, .count = 2 };
    result.arguments[1] = key;
    switch (kinds[w.random.random().uintLessThan(usize, kinds.len)]) {
        .hello => unreachable, // Not drawn: logins send HELLO.
        .get => result.command = .{ .get = key },
        .del => result.command = .{ .del = key },
        .set => result.command = .{ .set = .{ .key = key, .value = value, .seconds = seconds } },
        .replace => result.command = .{ .replace = .{ .key = key, .value = value } },
        .expire => result.command = .{ .expire = .{ .key = key, .seconds = seconds } },
        .push => result.command = .{ .push = .{ .side = side, .key = key, .values = values[0..pushed] } },
        .pop => result.command = .{ .pop = .{ .side = side, .key = key } },
    }
    switch (result.command) {
        .hello => unreachable, // Not drawn above.
        .get => result.arguments[0] = "GET",
        .del => result.arguments[0] = "DEL",
        .set => {
            result.arguments[0..5].* = .{ "SET", key, value, "EX", seconds_text };
            result.count = 5;
        },
        .replace => {
            result.arguments[0..5].* = .{ "SET", key, value, "XX", "KEEPTTL" };
            result.count = 5;
        },
        .expire => {
            result.arguments[0..3].* = .{ "EXPIRE", key, seconds_text };
            result.count = 3;
        },
        .push => {
            result.arguments[0] = if (side == .left) "LPUSH" else "RPUSH";
            @memcpy(result.arguments[2..][0..pushed], values[0..pushed]);
            result.count = 2 + pushed;
        },
        .pop => result.arguments[0] = if (side == .left) "LPOP" else "RPOP",
    }
    assert(result.count >= 2 and result.count <= result.arguments.len);
    return result;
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
        var storage: JobText = .{};
        const drawn = try jobCommand(w, job, &storage);
        const length = commands.encode(&connection.request, drawn.command) catch return error.InvariantBroken;
        try serverRead(connection.request[0..length], drawn.arguments[0..drawn.count]);
        connection.job = job;
        connection.kind = std.meta.activeTag(drawn.command);
        connection.pushed = commands.pushedOf(drawn.command);
        connection.deadline = w.pool.deadline(slot);
        try script(w, slot, job, tick);
        w.submitted += 1;
        w.counts.commands += 1;
    }
    assert(w.submitted <= jobs_total);
}

/// Draws the server's answer to `job` and writes it into the connection's answer buffer.
fn script(w: *Workload, slot: u32, job: u32, tick: u64) Error!void {
    const connection = &w.connections[slot];
    assert(connection.job == job);
    connection.delivered = 0;
    connection.ready_tick = tick + delay(w);
    connection.expected = .result;
    const value = std.mem.print(&connection.expected_value, "v{d}", .{job}) catch return error.InvariantBroken;
    const random = w.random.random();
    const answer: []const u8 = if (percent(w, error_percent)) blk: {
        connection.expected = .server_error;
        break :blk "-" ++ error_line ++ "\r\n";
    } else if (percent(w, broken_percent)) blk: {
        // An empty array answers none of the commands jobs send.
        connection.expected = .broken;
        break :blk "*0\r\n";
    } else switch (connection.kind) {
        .hello => unreachable, // Jobs never send HELLO.
        .set => blk: {
            connection.expected_result = .ok;
            break :blk "+OK\r\n";
        },
        .get, .pop => if (random.boolean()) blk: {
            connection.expected_result = .{ .value = value };
            break :blk std.mem.print(&connection.answer, "${d}\r\n{s}\r\n", .{ value.len, value }) catch
                return error.InvariantBroken;
        } else blk: {
            connection.expected_result = .{ .value = null };
            break :blk "_\r\n";
        },
        .del, .expire => blk: {
            const flag = random.boolean();
            connection.expected_result = .{ .flag = flag };
            break :blk if (flag) ":1\r\n" else ":0\r\n";
        },
        .replace => blk: {
            const flag = random.boolean();
            connection.expected_result = .{ .flag = flag };
            break :blk if (flag) "+OK\r\n" else "_\r\n";
        },
        .push => try pushAnswer(w, connection),
    };
    // A formatted answer is already in place; a literal one is copied in.
    if (@intFromPtr(answer.ptr) != @intFromPtr(&connection.answer)) @memcpy(connection.answer[0..answer.len], answer);
    connection.answer_length = @intCast(answer.len);
    if (percent(w, silent_percent)) {
        connection.expected = .timeout;
        connection.ready_tick = std.math.maxInt(u64);
    } else if (percent(w, late_percent)) {
        connection.expected = .timeout;
        // The answer may start on the deadline's tick: the deadline wins.
        connection.ready_tick = tick + command_ticks + delay(w) - 1;
    }
    assert(connection.answer_length > 0);
}

/// Writes a push's answer: a list of as many values as pushed or more, or one shorter
/// that the client must refuse.
fn pushAnswer(w: *Workload, connection: *Connection) Error![]const u8 {
    // submit sets the push's count, and script draws a timeout only after this.
    assert(connection.pushed >= 1 and connection.pushed <= push_values_max);
    assert(connection.expected == .result);
    const random = w.random.random();
    const list_length: u64 = if (percent(w, short_percent)) blk: {
        connection.expected = .short;
        break :blk random.uintLessThan(u32, connection.pushed);
    } else blk: {
        const extra = random.uintAtMost(u32, push_extra_max);
        connection.expected_result = .{ .length = connection.pushed + extra };
        break :blk connection.pushed + extra;
    };
    return std.mem.print(&connection.answer, ":{d}\r\n", .{list_length}) catch error.InvariantBroken;
}

/// Hands each connection waiting for an answer the bytes due this tick, and takes the
/// reply once it is whole.
fn deliver(w: *Workload, tick: u64) Error!void {
    for (&w.connections, 0..) |*connection, index| {
        const state = w.pool.states[index];
        if (state != .connecting and state != .busy) continue;
        if (tick < connection.ready_tick) continue;
        // The pool expires deadlines first, so whatever still waits is before its own.
        if (now(tick) >= w.pool.deadline(@intCast(index))) return error.InvariantBroken;
        const chunk = 1 + w.random.random().uintLessThan(u32, chunk_max);
        const arrived = @min(chunk, connection.answer_length - connection.delivered);
        connection.delivered += arrived;
        assert(connection.delivered <= connection.answer_length);
        w.counts.bytes += arrived;
        assert(arrived > 0);
        try take(w, @intCast(index), tick);
    }
}

/// Decodes what has arrived; a whole reply ends the login or the command.
fn take(w: *Workload, slot: u32, tick: u64) Error!void {
    const connection = &w.connections[slot];
    assert(connection.delivered <= connection.answer_length);
    assert(w.pool.states[slot] == .connecting or w.pool.states[slot] == .busy);
    const reply = resp3.decode(connection.answer[0..connection.delivered], &connection.values) catch |err| switch (err) {
        error.Incomplete => {
            // Only a reply cut short is incomplete.
            if (connection.delivered == connection.answer_length) return error.InvariantBroken;
            return;
        },
        else => return error.InvariantBroken,
    };
    if (reply.consumed != connection.answer_length) return error.InvariantBroken;
    const result = commands.parse(connection.kind, connection.pushed, connection.values[0..reply.count]) catch |err| switch (err) {
        // The connection no longer follows the protocol: the loop closes it.
        error.ReplyUnexpected => {
            if (connection.job == null) return error.InvariantBroken;
            try end(w, slot, .broken, tick);
            w.pool.close(slot, now(tick));
            return;
        },
        // The reply was whole, so the connection stays: only the push fails.
        error.PushLengthShort => {
            if (connection.job == null or connection.kind != .push) return error.InvariantBroken;
            try end(w, slot, .short, tick);
            w.pool.release(slot);
            return;
        },
    };
    if (w.pool.states[slot] == .connecting) return login(w, slot, result, tick);
    if (result == .refused) {
        if (!std.mem.eql(u8, result.refused, error_line)) return error.InvariantBroken;
        try end(w, slot, .server_error, tick);
    } else {
        if (!resultsEqual(result, connection.expected_result)) return error.InvariantBroken;
        if (result == .value and result.value == null) w.counts.nulls += 1;
        if (result == .length) {
            if (result.length == connection.pushed) w.counts.pushes_exact += 1 else w.counts.pushes_long += 1;
        }
        try end(w, slot, .result, tick);
    }
    w.pool.release(slot);
    assert(w.pool.states[slot] == .idle);
}

/// A login's reply: an accepted one frees the slot for commands, a refused one closes it.
fn login(w: *Workload, slot: u32, result: commands.Result, tick: u64) Error!void {
    assert(w.pool.states[slot] == .connecting);
    assert(w.connections[slot].job == null);
    const refused = std.mem.eql(u8, w.connections[slot].answer[0..w.connections[slot].answer_length], hello_refused);
    switch (result) {
        .ok => {
            if (refused) return error.InvariantBroken;
            w.pool.connected(slot);
            w.counts.logins += 1;
        },
        .refused => |line| {
            if (!refused or !std.mem.startsWith(u8, line, "WRONGPASS")) return error.InvariantBroken;
            w.pool.close(slot, now(tick));
            w.counts.login_refused += 1;
        },
        else => return error.InvariantBroken,
    }
}

fn resultsEqual(got: commands.Result, want: commands.Result) bool {
    assert(want != .refused);
    assert(got != .refused);
    if (std.meta.activeTag(got) != std.meta.activeTag(want)) return false;
    return switch (want) {
        .ok => true,
        .value => |bytes| if (bytes) |expected|
            got.value != null and std.mem.eql(u8, got.value.?, expected)
        else
            got.value == null,
        .flag => |flag| got.flag == flag,
        .length => |length| got.length == length,
        .refused => unreachable, // Asserted above.
    };
}

/// The pool's busy slots are those with a job.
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
        .random = .init(seed ^ 0x51ed270b7a1c3e5f),
        .pool = .init(slots, .{}),
        .connections = @splat(.{}),
        .ended = @splat(false),
        .submitted = 0,
        .counts = .{},
    };
    var tick: u64 = 0;
    while (tick < constants.sim_ticks_max) : (tick += 1) {
        try expire(w, tick);
        try logins(w, tick);
        try submit(w, tick);
        try deliver(w, tick);
        try checkSlots(w);
        if (w.submitted == jobs_total and w.pool.count(.busy) == 0) break;
    }
    w.counts.ticks = tick;
    if (tick == constants.sim_ticks_max) return error.InvariantBroken;
    for (w.ended) |ended| if (!ended) return error.InvariantBroken;
    const c = w.counts;
    if (c.completed + c.server_errors + c.broken + c.pushes_short + c.timeouts != jobs_total) return error.InvariantBroken;
    if (c.commands != jobs_total) return error.InvariantBroken;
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
    assert(counts.commands == jobs_total);
    return counts;
}
