//! Session workload for the simulation run.
//!
//! Pilots log in, make requests, and log out against a scripted Valkey, through the real
//! session and login-wait types (src/sessions/), the real SSO redirect, and the real
//! command encoder, RESP3 decoder and reply parser. The scripted server decodes each
//! command the client wrote, runs it on a small key store with expiries on a simulated
//! clock, and writes its reply; now and then it refuses a command, or answers a GET with a
//! value that is neither a session's value (a user ID and a name) nor a verifier. The clock moves by a drawn number of
//! seconds each step, now and then by days, so waiting logins and sessions expire.
//!
//! Each step draws one action:
//!   - start a login: the redirect draws a state and verifier, which wait in Valkey;
//!   - a callback: for a recent login, a state that was never ours, or text that can't be
//!     a state; now and then two callbacks race with the same state;
//!   - a request: a Cookie header naming a recent session, an ID never issued, or none,
//!     among other cookies;
//!   - a logout of a recent session.
//!
//! Checked as the run goes, against a model of what should exist:
//!   - a callback gets its verifier, and starts a session, exactly when its login was made,
//!     is unclaimed, and its wait hasn't passed; of two racing callbacks, exactly one wins;
//!   - a request finds the session's user exactly when the session was made, isn't logged
//!     out, and its lifetime hasn't passed; never for an ID never issued;
//!   - a logout says a session was there exactly when the request would have found it;
//!   - a refused command or a stored value that isn't one of ours comes back as its named
//!     error, never as a user or a verifier.
//! Each outcome folds into a trace hash, and the workload runs twice per seed: both runs
//! must match, count for count.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const constants = cc.constants;
const resp3 = cc.valkey.resp3;
const commands = cc.valkey.commands;
const session = cc.sessions.session;
const login_wait = cc.sessions.login_wait;
const authorize = cc.sso.authorize;

pub const Error = error{InvariantBroken};

/// Steps the run takes.
const steps_total: u32 = 4_000;
/// Recent logins and sessions a step may pick from; older ones are forgotten by the
/// model, though their keys stay in the store until they expire.
const logins_kept: u32 = 16;
const sessions_kept: u32 = 64;
/// Keys the scripted store holds at once. A session lives a week, and the run makes far
/// fewer than this many in any week.
const store_slots: u32 = 1024;
/// Percent of commands the server refuses, and of GETs it answers with a foreign value.
const refuse_percent: u32 = 4;
const foreign_percent: u32 = 3;
/// Percent of callbacks run as a race of two with the same state.
const race_percent: u32 = 10;
const key_size_max: u32 = 64;
const value_size_max: u32 = 96;

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

comptime {
    for (foreign_values) |value| assert(value.len <= value_size_max);
    assert(foreign_values[9].len == login_wait.token_len);
    assert(session.key_len <= key_size_max and login_wait.key_len <= key_size_max);
    assert(session.value_size_max <= value_size_max and login_wait.token_len <= value_size_max);
    assert(refuse_percent + foreign_percent < 100);
}

pub const Counts = struct {
    logins: u64 = 0,
    callbacks: u64 = 0,
    sessions: u64 = 0,
    unknown: u64 = 0,
    races: u64 = 0,
    states_invalid: u64 = 0,
    unbound: u64 = 0,
    requests: u64 = 0,
    found: u64 = 0,
    absent: u64 = 0,
    forged: u64 = 0,
    logouts: u64 = 0,
    ended: u64 = 0,
    refused: u64 = 0,
    foreign: u64 = 0,
    trace: u64 = fnv_offset,
};

const Fault = enum(u8) { none, refused, foreign };

const Action = enum(u8) { login, callback, session, request, logout };

/// Values a GET may come back with that are neither a session's value nor a verifier,
/// near misses among them.
const foreign_values = [_][]const u8{
    "42",
    "42 ",
    "42 Ann ",
    "0 Ann",
    "0",
    "042",
    "18446744073709551616",
    "-1",
    "0x2a",
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOP=",
    "",
};

/// Names sessions are made for: EVE's rule at its edges, spaces inside included.
const names = [_][]const u8{
    "A",
    "Ann Bee",
    "Ann  Bee Cee",
    "~ !\"#",
    &@as([session.name_size_max]u8, @splat('n')),
};

/// Callback states no redirect could have drawn.
const invalid_states = [_][]const u8{
    "",
    "not-a-state",
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOP+",
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOP=",
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNO-_x",
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNO%2",
};

const Entry = struct {
    used: bool = false,
    key: [key_size_max]u8 = undefined,
    key_len: u32 = 0,
    value: [value_size_max]u8 = undefined,
    value_len: u32 = 0,
    /// The second, on the simulated clock, the key is gone at.
    expires_at: u64 = 0,
};

const Login = struct {
    state: login_wait.Token,
    verifier: login_wait.Token,
    expires_at: u64,
    claimed: bool,
};

const Session = struct {
    id: session.Id,
    user: session.UserId,
    /// Index into `names`.
    name: u8,
    expires_at: u64,
    logged_out: bool,
};

/// The random source the redirect and session IDs draw from, apart from the workload's.
const Tokens = struct {
    prng: std.Random.DefaultPrng,

    pub fn randomBytes(self: *Tokens, buffer: []u8) cc.io.RandomError!void {
        assert(buffer.len > 0);
        assert(buffer.len <= constants.io_random_bytes_max);
        self.prng.random().bytes(buffer);
    }
};

const Workload = struct {
    random: std.Random.DefaultPrng,
    tokens: Tokens,
    settings: authorize.Settings,
    url: [constants.sso_authorize_url_size_max]u8,
    store: [store_slots]Entry,
    logins: [logins_kept]?Login,
    sessions: [sessions_kept]?Session,
    /// The simulated clock, in seconds.
    now: u64,
    step: u32,
    next_user: session.UserId,
    /// The fault the server drew for the last command.
    fault: Fault,
    counts: Counts,
};

/// True on `chance` percent of draws. Every caller names its chance at compile time, so the
/// check runs there: 0 or 100 would leave one of the caller's branches never drawn.
fn percent(w: *Workload, comptime chance: u32) bool {
    comptime assert(chance > 0 and chance < 100);
    assert(w.step <= steps_total);
    return w.random.random().uintLessThan(u32, 100) < chance;
}

fn fold(w: *Workload, value: u64) void {
    assert(w.step <= steps_total);
    assert(w.now < std.math.maxInt(u64) / 2);
    w.counts.trace = (w.counts.trace ^ value) *% fnv_prime;
}

/// Records one outcome of the step's action in the trace.
fn outcome(w: *Workload, action: Action, code: u8) void {
    assert(w.step < steps_total);
    assert(code < 16);
    fold(w, (@as(u64, w.step) << 16) | (@as(u64, @backingInt(action)) << 8) | code);
}

// ---- The scripted server -----------------------------------------------------------------

fn findKey(w: *Workload, key: []const u8) ?*Entry {
    assert(key.len > 0 and key.len <= key_size_max);
    assert(w.now < std.math.maxInt(u64) / 2);
    for (&w.store) |*entry| {
        if (!entry.used) continue;
        if (entry.expires_at <= w.now) {
            // Expired: as good as gone.
            entry.used = false;
            continue;
        }
        if (std.mem.eql(u8, entry.key[0..entry.key_len], key)) return entry;
    }
    return null;
}

fn freeEntry(w: *Workload) Error!*Entry {
    assert(w.now < std.math.maxInt(u64) / 2);
    assert(w.step < steps_total);
    for (&w.store) |*entry| {
        if (!entry.used or entry.expires_at <= w.now) return entry;
    }
    return error.InvariantBroken;
}

/// Runs one decoded command on the store and writes its reply into `reply`.
fn execute(w: *Workload, arguments: []const resp3.Value, reply: []u8) Error![]const u8 {
    assert(arguments.len >= 2);
    assert(reply.len >= 2 * value_size_max);
    // The encoder sends every argument as a bulk string.
    var texts: [5][]const u8 = undefined;
    if (arguments.len > texts.len) return error.InvariantBroken;
    for (arguments, 0..) |argument, index| {
        if (argument != .bulk_string) return error.InvariantBroken;
        texts[index] = argument.bulk_string;
    }
    const name = texts[0];
    const key = texts[1];
    if (key.len == 0 or key.len > key_size_max) return error.InvariantBroken;
    if (std.mem.eql(u8, name, "SET")) {
        if (arguments.len != 5 or !std.mem.eql(u8, texts[3], "EX")) return error.InvariantBroken;
        const value = texts[2];
        const seconds = std.fmt.parseInt(u32, texts[4], 10) catch return error.InvariantBroken;
        if (value.len > value_size_max or seconds == 0) return error.InvariantBroken;
        const entry = findKey(w, key) orelse try freeEntry(w);
        entry.* = .{ .used = true, .key_len = @intCast(key.len), .value_len = @intCast(value.len), .expires_at = w.now + seconds };
        @memcpy(entry.key[0..key.len], key);
        @memcpy(entry.value[0..value.len], value);
        return "+OK\r\n";
    }
    if (arguments.len != 2) return error.InvariantBroken;
    const found = findKey(w, key);
    if (std.mem.eql(u8, name, "DEL")) {
        const entry = found orelse return ":0\r\n";
        entry.used = false;
        return ":1\r\n";
    }
    if (!std.mem.eql(u8, name, "GET")) return error.InvariantBroken;
    const entry = found orelse return "_\r\n";
    const value = entry.value[0..entry.value_len];
    return std.fmt.bufPrint(reply, "${d}\r\n{s}\r\n", .{ value.len, value }) catch error.InvariantBroken;
}

/// Sends `command` through the encoder, the scripted server and the reply parser, as the
/// pool would, and returns its parsed result.
fn send(w: *Workload, command: commands.Command) Error!commands.Result {
    const static = struct {
        var request: [256]u8 = undefined;
        var reply: [256]u8 = undefined;
        var values: [16]resp3.Value = undefined;
    };
    assert(w.step < steps_total);
    const length = commands.encode(&static.request, command) catch return error.InvariantBroken;
    const decoded = resp3.decode(static.request[0..length], &static.values) catch return error.InvariantBroken;
    if (decoded.consumed != length or static.values[0] != .array) return error.InvariantBroken;
    const kind = std.meta.activeTag(command);
    w.fault = .none;
    var answer: []const u8 = undefined;
    if (percent(w, refuse_percent)) {
        w.fault = .refused;
        answer = "-ERR drawn by the simulation\r\n";
    } else if (kind == .get and percent(w, foreign_percent)) {
        w.fault = .foreign;
        const value = foreign_values[w.random.random().uintLessThan(u32, foreign_values.len)];
        answer = std.fmt.bufPrint(&static.reply, "${d}\r\n{s}\r\n", .{ value.len, value }) catch
            return error.InvariantBroken;
    } else {
        answer = try execute(w, static.values[1..decoded.count], &static.reply);
    }
    const reply = resp3.decode(answer, &static.values) catch return error.InvariantBroken;
    if (reply.consumed != answer.len) return error.InvariantBroken;
    const result = commands.parse(kind, commands.pushedOf(command), static.values[0..reply.count]) catch return error.InvariantBroken;
    assert((result == .refused) == (w.fault == .refused));
    return result;
}

// ---- Actions -----------------------------------------------------------------------------

/// Starts a login: the redirect's state and verifier wait in Valkey.
fn startLogin(w: *Workload) Error!void {
    assert(w.counts.logins <= w.step);
    const login = authorize.authorize(Tokens, &w.tokens, &w.settings, &.{"publicData"}, &w.url) catch
        return error.InvariantBroken;
    assert(!std.mem.eql(u8, &login.state, &login.verifier));
    const key = login_wait.keyFor(&login.state);
    w.counts.logins += 1;
    const stored = login_wait.stored(try send(w, login_wait.store(&key, &login.verifier)));
    if (stored) |_| {
        if (w.fault != .none) return error.InvariantBroken;
        const slot = w.counts.logins % logins_kept;
        w.logins[slot] = .{ .state = login.state, .verifier = login.verifier, .expires_at = w.now + constants.login_wait_seconds, .claimed = false };
        outcome(w, .login, 0);
    } else |err| switch (err) {
        error.StoreRefused => {
            if (w.fault != .refused) return error.InvariantBroken;
            w.counts.refused += 1;
            outcome(w, .login, 1);
        },
    }
}

/// The callback's first step for `state`: its key and verifier, or the error a caller sees.
fn fetchVerifier(w: *Workload, key: *const login_wait.Key) Error!login_wait.ClaimError!login_wait.Token {
    assert(std.mem.startsWith(u8, key, login_wait.key_prefix));
    assert(w.step < steps_total);
    const result = login_wait.verifierOf(try send(w, login_wait.fetch(key)));
    if (result) |_| {
        if (w.fault != .none) return error.InvariantBroken;
    } else |err| switch (err) {
        error.StoreRefused => if (w.fault != .refused) return error.InvariantBroken,
        error.StoredValueInvalid => if (w.fault != .foreign) return error.InvariantBroken,
        error.LoginUnknown => if (w.fault != .none) return error.InvariantBroken,
        error.LoginClaimed => return error.InvariantBroken,
    }
    return result;
}

/// The callback's second step: whether this callback claimed the login.
fn claimLogin(w: *Workload, key: *const login_wait.Key) Error!login_wait.ClaimError!void {
    assert(std.mem.startsWith(u8, key, login_wait.key_prefix));
    assert(w.step < steps_total);
    const result = login_wait.claimed(try send(w, login_wait.claim(key)));
    if (result) |_| {
        if (w.fault != .none) return error.InvariantBroken;
    } else |err| switch (err) {
        error.StoreRefused => if (w.fault != .refused) return error.InvariantBroken,
        error.LoginClaimed => if (w.fault != .none) return error.InvariantBroken,
        error.LoginUnknown, error.StoredValueInvalid => return error.InvariantBroken,
    }
    return result;
}

/// Runs a callback for a recent login from its own browser, the same from a browser
/// that didn't start it, a well-formed state no login drew, or text that can't be a state.
fn callback(w: *Workload) Error!void {
    assert(w.counts.callbacks <= w.step);
    w.counts.callbacks += 1;
    const draw = w.random.random().uintLessThan(u32, 10);
    var cookies_buffer: [128]u8 = undefined;
    if (draw == 0) {
        const text = invalid_states[w.random.random().uintLessThan(u32, invalid_states.len)];
        if (login_wait.callbackKey(text, "")) |_| return error.InvariantBroken else |err| {
            if (err != error.StateInvalid) return error.InvariantBroken;
        }
        w.counts.states_invalid += 1;
        return outcome(w, .callback, 0);
    }
    var state: login_wait.Token = undefined;
    var model: ?*Login = null;
    if (draw == 1) {
        // A well-formed state that no login drew, from a browser that holds it.
        _ = std.base64.url_safe_no_pad.Encoder.encode(&state, &@as([32]u8, @splat(@intCast(w.step % 251))));
    } else {
        const slot = w.random.random().uintLessThan(u32, logins_kept);
        if (w.logins[slot]) |*login| {
            state = login.state;
            model = login;
        } else return outcome(w, .callback, 1);
    }
    assert((model == null) == (draw == 1));
    // Draw 2: the callback URL opened in a browser that started another login, or none.
    var cookie_state = state;
    if (draw == 2) cookie_state[w.random.random().uintLessThan(u32, login_wait.token_len)] ^= 1;
    const cookies = std.fmt.bufPrint(&cookies_buffer, "lang=en; {s}={s}", .{ login_wait.cookie_name, &cookie_state }) catch
        return error.InvariantBroken;
    const key = login_wait.callbackKey(&state, if (percent(w, 50) or draw != 2) cookies else "lang=en") catch |err| {
        if (err != error.StateNotBound or draw != 2) return error.InvariantBroken;
        w.counts.unbound += 1;
        return outcome(w, .callback, 10);
    };
    if (draw == 2) return error.InvariantBroken;
    if (percent(w, race_percent)) return race(w, &key, model);
    try claimOnce(w, &key, model);
}

/// One callback, alone with its state: fetch, then claim, then a session.
fn claimOnce(w: *Workload, key: *const login_wait.Key, model: ?*Login) Error!void {
    assert(std.mem.startsWith(u8, key, login_wait.key_prefix));
    assert(model == null or std.mem.endsWith(u8, key, &model.?.state));
    const verifier = try fetchVerifier(w, key);
    try checkFetched(w, model, verifier);
    _ = verifier catch return;
    // With no other callback for this state, the claim fails only when it is refused.
    const claim = try claimLogin(w, key);
    claim catch |err| {
        if (err != error.StoreRefused) return error.InvariantBroken;
        w.counts.refused += 1;
        return outcome(w, .callback, 9);
    };
    model.?.claimed = true;
    try startSession(w);
}

/// Checks a callback's fetch against the model, and counts it.
fn checkFetched(w: *Workload, model: ?*Login, verifier: login_wait.ClaimError!login_wait.Token) Error!void {
    assert(w.step < steps_total);
    assert(model == null or session.isBase64Url(&model.?.verifier));
    const live = if (model) |login| !login.claimed and w.now < login.expires_at else false;
    if (verifier) |token| {
        if (!live or !std.mem.eql(u8, &token, &model.?.verifier)) return error.InvariantBroken;
        outcome(w, .callback, 2);
    } else |err| switch (err) {
        error.LoginUnknown => {
            if (live) return error.InvariantBroken;
            w.counts.unknown += 1;
            outcome(w, .callback, 3);
        },
        error.StoreRefused => {
            w.counts.refused += 1;
            outcome(w, .callback, 4);
        },
        error.StoredValueInvalid => {
            w.counts.foreign += 1;
            outcome(w, .callback, 5);
        },
        error.LoginClaimed => return error.InvariantBroken,
    }
}

/// Two callbacks with one state both fetch, then both claim: at most one wins, and one
/// does exactly when the login is live and the server faulted neither claim.
fn race(w: *Workload, key: *const login_wait.Key, model: ?*Login) Error!void {
    assert(std.mem.startsWith(u8, key, login_wait.key_prefix));
    w.counts.races += 1;
    const live = if (model) |login| !login.claimed and w.now < login.expires_at else false;
    const first = try fetchVerifier(w, key);
    const second = try fetchVerifier(w, key);
    try checkFetched(w, model, first);
    try checkFetched(w, model, second);
    _ = first catch return outcome(w, .callback, 6);
    _ = second catch return outcome(w, .callback, 6);
    assert(live);
    const claim_first = try claimLogin(w, key);
    const fault_first = w.fault;
    const claim_second = try claimLogin(w, key);
    const fault_second = w.fault;
    const won_first = if (claim_first) |_| true else |_| false;
    const won_second = if (claim_second) |_| true else |_| false;
    const wins = @as(u32, @intFromBool(won_first)) + @intFromBool(won_second);
    if (wins > 1) return error.InvariantBroken;
    // The first claim deletes the key unless the server refused it; then the second does,
    // unless it is refused too.
    if (fault_first == .none and !won_first) return error.InvariantBroken;
    if (fault_first == .refused and fault_second == .none and !won_second) return error.InvariantBroken;
    if (wins == 0) return outcome(w, .callback, 7);
    model.?.claimed = true;
    outcome(w, .callback, 8);
    try startSession(w);
}

/// A claimed login becomes a session for a new user.
fn startSession(w: *Workload) Error!void {
    assert(w.next_user > 0);
    assert(w.counts.sessions < w.counts.callbacks);
    const id = session.newId(Tokens, &w.tokens) catch return error.InvariantBroken;
    const key = session.keyFor(&id);
    var text: session.ValueText = undefined;
    const user = w.next_user;
    w.next_user += 1;
    const name: u8 = @intCast(user % names.len);
    if (session.created(try send(w, session.create(&key, user, names[name], &text)))) |_| {
        w.counts.sessions += 1;
        const slot = w.counts.sessions % sessions_kept;
        w.sessions[slot] = .{ .id = id, .user = user, .name = name, .expires_at = w.now + constants.session_lifetime_seconds, .logged_out = false };
        outcome(w, .session, 0);
    } else |err| switch (err) {
        error.StoreRefused => {
            if (w.fault != .refused) return error.InvariantBroken;
            w.counts.refused += 1;
            outcome(w, .session, 1);
        },
    }
}

/// A request whose Cookie header names a recent session, an ID never issued, or none.
fn request(w: *Workload) Error!void {
    assert(w.counts.requests <= w.step);
    w.counts.requests += 1;
    var header_buffer: [256]u8 = undefined;
    const slot = w.random.random().uintLessThan(u32, sessions_kept + 2);
    var model: ?*Session = null;
    const header: []const u8 = if (slot == sessions_kept)
        "theme=dark; lang=en"
    else blk: {
        var id: session.Id = @splat('Q');
        id[0] = 'a' + @as(u8, @intCast(w.step % 26));
        if (slot < sessions_kept) if (w.sessions[slot]) |*known| {
            id = known.id;
            model = known;
        };
        break :blk std.fmt.bufPrint(&header_buffer, "theme=dark; {s}={s}; lang=en", .{ session.cookie_name, &id }) catch
            return error.InvariantBroken;
    };
    const id = (session.idFromCookies(header) catch return error.InvariantBroken) orelse {
        if (slot != sessions_kept) return error.InvariantBroken;
        return outcome(w, .request, 0);
    };
    assert(model == null or std.mem.eql(u8, &id, &model.?.id));
    const key = session.keyFor(&id);
    const found = session.holderOf(try send(w, session.lookup(&key)));
    try checkLookup(w, model, found);
}

fn checkLookup(w: *Workload, model: ?*Session, found: session.LookupError!?session.Holder) Error!void {
    assert(w.step < steps_total);
    assert(model == null or model.?.user != 0);
    const live = if (model) |known| !known.logged_out and w.now < known.expires_at else false;
    if (found) |user| {
        if (w.fault != .none) return error.InvariantBroken;
        if (user) |holder| {
            if (!live or holder.user != model.?.user) return error.InvariantBroken;
            if (!std.mem.eql(u8, holder.nameSlice(), names[model.?.name])) return error.InvariantBroken;
            w.counts.found += 1;
            return outcome(w, .request, 1);
        }
        if (live) return error.InvariantBroken;
        if (model == null) w.counts.forged += 1 else w.counts.absent += 1;
        outcome(w, .request, 2);
    } else |err| switch (err) {
        error.StoreRefused => {
            if (w.fault != .refused) return error.InvariantBroken;
            w.counts.refused += 1;
            outcome(w, .request, 3);
        },
        error.StoredValueInvalid => {
            if (w.fault != .foreign) return error.InvariantBroken;
            w.counts.foreign += 1;
            outcome(w, .request, 4);
        },
    }
}

/// Logs out a recent session.
fn logout(w: *Workload) Error!void {
    const slot = w.random.random().uintLessThan(u32, sessions_kept);
    const known: *Session = if (w.sessions[slot]) |*kept| kept else return outcome(w, .logout, 0);
    assert(w.counts.logouts < w.step + 1);
    w.counts.logouts += 1;
    const live = !known.logged_out and w.now < known.expires_at;
    const key = session.keyFor(&known.id);
    if (session.loggedOut(try send(w, session.logout(&key)))) |existed| {
        if (w.fault != .none or existed != live) return error.InvariantBroken;
        known.logged_out = true;
        if (existed) w.counts.ended += 1;
        assert(w.counts.ended <= w.counts.logouts);
        outcome(w, .logout, @as(u8, @intFromBool(existed)) + 1);
    } else |err| switch (err) {
        error.StoreRefused => {
            if (w.fault != .refused) return error.InvariantBroken;
            w.counts.refused += 1;
            outcome(w, .logout, 3);
        },
    }
}

/// Seconds the clock moves before a step: mostly under a minute, now and then up to an
/// hour, and rarely up to two days.
fn advance(w: *Workload) void {
    const before = w.now;
    const draw = w.random.random().uintLessThan(u32, 100);
    const limit: u32 = if (draw < 90) 60 else if (draw < 98) 3_600 else 2 * 86_400;
    w.now += w.random.random().uintAtMost(u32, limit);
    assert(w.now >= before);
    assert(w.now - before <= 2 * 86_400);
}

fn runOnce(seed: u64, w: *Workload) Error!Counts {
    w.* = .{
        .random = .init(seed),
        .tokens = .{ .prng = .init(seed ^ 0x5e55_1015) },
        .settings = authorize.Settings.init("coalition", "https://auth.example.org/sso/callback") catch
            return error.InvariantBroken,
        .url = undefined,
        .store = @splat(.{}),
        .logins = @splat(null),
        .sessions = @splat(null),
        .now = 0,
        .step = 0,
        .next_user = 1,
        .fault = .none,
        .counts = .{},
    };
    while (w.step < steps_total) : (w.step += 1) {
        advance(w);
        switch (w.random.random().uintLessThan(u32, 10)) {
            0, 1, 2 => try startLogin(w),
            3, 4, 5 => try callback(w),
            6, 7, 8 => try request(w),
            else => try logout(w),
        }
    }
    assert(w.step == steps_total);
    assert(w.counts.callbacks + w.counts.logins + w.counts.requests <= steps_total);
    return w.counts;
}

pub fn run(seed: u64) Error!Counts {
    // The workload holds the store and the redirect's URL buffer, so it lives in static
    // memory rather than on the stack.
    const static = struct {
        var workload: Workload = undefined;
    };
    const counts = try runOnce(seed, &static.workload);
    const again = try runOnce(seed, &static.workload);
    if (!std.meta.eql(counts, again)) return error.InvariantBroken;
    assert(counts.trace != fnv_offset);
    assert(counts.logins > 0 and counts.requests > 0);
    return counts;
}
