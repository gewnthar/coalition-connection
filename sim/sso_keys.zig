//! Signing key workload for the simulation run.
//!
//! The real loop side of outgoing HTTPS (src/live/outgoing.zig) and the real key cache
//! (src/sso/keys.zig) run over a scripted outgoing pool. The pool answers the key fetch
//! after a drawn delay with what a scripted EVE SSO serves at that moment: while SSO is
//! down, a connect or handshake error or a timeout; while it is up, now and then a 503 or
//! a reply cut short, and otherwise the key set framed by its length or in drawn chunks.
//! SSO is down at startup, goes down again for drawn stretches, and rotates its key at a
//! drawn tick: the new set holds the new key alone, or both. Tokens arrive each tick: the
//! token signed under the key in use, and now and then a run of tokens naming made-up
//! keys. Other requests, each with its own tag, go through the same pool beside the
//! fetches, and their results are taken at a drawn pace, so the pool fills.
//!
//! Checked as the run goes:
//!   - each token check gives what a model of the keys last loaded says: no key set yet,
//!     the key held, or a key not held;
//!   - fetches start at least `fetch_interval_ns` apart, however many tokens name unknown
//!     keys, and one starts on the first tick a fetch is due;
//!   - each other request's result comes back once, under its tag, as the pool drew it.
//! The run ends with SSO calm for several intervals, after which the new key must be held.
//!
//! Each event folds into a trace hash, and the workload runs twice per seed: both runs
//! must match, count for count.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const constants = cc.constants;
const keys = cc.sso.keys;
const jwt = cc.sso.jwt;
const vectors = cc.sso.jwt_vectors;
const tls = cc.net.tls;
const pool_type = cc.net.pool;
const outgoing = cc.live.outgoing;

pub const Error = error{InvariantBroken};

const ticks_total: u32 = 40_000;
/// The last stretch: SSO up with no faults drawn, several intervals long.
const calm_ticks: u32 = 4 * interval_ticks;
const interval_ticks: u32 = @intCast(keys.fetch_interval_ns / constants.tick_ns);
/// Most ticks a fetch or request takes.
const delay_ticks_max: u32 = 50;
/// Percent of fetches, with SSO up, answered 503 or cut short.
const status_percent: u32 = 10;
const cut_percent: u32 = 5;
/// Per mille of ticks, with SSO up, that start an outage, and its length.
const outage_per_mille: u32 = 1;
const outage_ticks_max: u32 = 3 * interval_ticks;
/// Percent of ticks that check a token, start a run of made-up key IDs, submit a request
/// or take one result.
const token_percent: u32 = 20;
const junk_run_percent: u32 = 1;
const junk_run_max: u32 = 40;
const request_percent: u32 = 30;
const take_percent: u32 = 25;
const tags_window: u32 = 1024;

const new_key_id = "JWT-Signature-Key-2";
/// EVE's EC key, which the cache skips.
const ec_jwk = "{\"alg\":\"ES256\",\"crv\":\"P-256\",\"kid\":\"8878a23f\",\"kty\":\"EC\",\"use\":\"sig\",\"x\":\"a\",\"y\":\"b\"}";

inline fn rsaJwk(comptime id: []const u8) []const u8 {
    return "{\"kty\":\"RSA\",\"alg\":\"RS256\",\"use\":\"sig\",\"kid\":\"" ++ id ++ "\",\"e\":\"" ++
        vectors.exponent ++ "\",\"n\":\"" ++ vectors.modulus ++ "\"}";
}

/// What SSO serves, and what the model says the cache holds.
const Held = enum { none, old, new, both };

const sets = struct {
    const old = "{\"keys\":[" ++ rsaJwk(vectors.key_id) ++ "," ++ ec_jwk ++ "]}";
    const new = "{\"keys\":[" ++ rsaJwk(new_key_id) ++ "," ++ ec_jwk ++ "]}";
    const both = "{\"keys\":[" ++ rsaJwk(vectors.key_id) ++ "," ++ rsaJwk(new_key_id) ++ "," ++ ec_jwk ++ "]}";
};

/// A token whose header names `id`: refused at the key lookup, before its signature.
const Junk = struct { id: []const u8, token: []const u8 };

inline fn junk(comptime id: []const u8) Junk {
    const header = "{\"alg\":\"RS256\",\"kid\":\"" ++ id ++ "\"}";
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const token = comptime blk: {
        var buffer: [encoder.calcSize(header.len)]u8 = undefined;
        _ = encoder.encode(&buffer, header);
        const whole = buffer ++ ".e30.AAAA".*;
        break :blk whole;
    };
    return .{ .id = id, .token = &token };
}

const junk_tokens = [_]Junk{ junk("made-up-1"), junk("made-up-2"), junk("x") };

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

comptime {
    assert(keys.fetch_interval_ns % constants.tick_ns == 0);
    // The rotation always comes before the calm stretch (runOnce draws it).
    assert(2 * interval_ticks + ticks_total / 2 < ticks_total - calm_ticks);
    assert(ticks_total <= constants.sim_ticks_max);
    assert(outgoing.requests_max < tags_window);
}

pub const Counts = struct {
    ticks: u64 = 0,
    fetches: u64 = 0,
    loads: u64 = 0,
    fetch_failed: u64 = 0,
    refused: u64 = 0,
    chunked: u64 = 0,
    outages: u64 = 0,
    rotated_both: u64 = 0,
    checks: u64 = 0,
    verified: u64 = 0,
    unavailable: u64 = 0,
    unknown: u64 = 0,
    requests: u64 = 0,
    pool_full: u64 = 0,
    done: u64 = 0,
    trace: u64 = fnv_offset,
};

/// A pool slot in the scripted pool.
const Slot = struct {
    busy: bool = false,
    due: u64 = 0,
    request: tls.Request = undefined,
    /// For requests other than the key fetch: the result drawn at submit.
    result: tls.FetchError!u32 = 0,
};

/// The scripted pool: completes each request on its drawn tick, in slot order.
const ScriptPool = struct {
    world: *World,
    slots: [pool_type.requests_max]Slot = @splat(.{}),
    /// The slot the last submission took.
    last: u32 = 0,

    pub fn submit(self: *ScriptPool, request: tls.Request) pool_type.SubmitError!u32 {
        assert(request.bytes.len > 0);
        assert(request.response.len > 0);
        const w = self.world;
        const slot = for (&self.slots, 0..) |*slot, index| {
            if (!slot.busy) break index;
        } else return error.PoolFull;
        const entry = &self.slots[slot];
        entry.* = .{ .busy = true, .due = w.tick + 1 + w.draw(delay_ticks_max), .request = request };
        if (!std.mem.eql(u8, request.bytes, keys.request)) {
            entry.result = if (w.percent(10)) error.Timeout else @intCast(request.bytes.len);
        }
        self.last = @intCast(slot);
        return self.last;
    }

    pub fn poll(self: *ScriptPool) ?pool_type.Completion {
        assert(self.world.tick <= ticks_total);
        assert(self.last < pool_type.requests_max);
        for (&self.slots, 0..) |*slot, index| {
            if (!slot.busy or slot.due > self.world.tick) continue;
            slot.busy = false;
            const is_keys = std.mem.eql(u8, slot.request.bytes, keys.request);
            const result = if (is_keys) self.world.answerKeys(slot.request.response) else slot.result;
            return .{ .slot = @intCast(index), .result = result };
        }
        return null;
    }
};

const World = struct {
    random: std.Random.DefaultPrng,
    tick: u64 = 0,
    /// SSO answers nothing until this tick.
    down_until: u64,
    rotate_at: u64,
    /// After the rotation: whether SSO serves both keys or the new one alone.
    rotate_both: bool,
    /// What the last fetch that loaded served, as the model sees it.
    held: Held = .none,
    /// What the fetch in flight will load if its reply is whole.
    pending: Held = .none,
    junk_left: u32 = 0,
    last_start: ?u64 = null,
    next_tag: u64 = 0,
    open: [tags_window]?(tls.FetchError!u32) = @splat(null),
    counts: Counts = .{},

    fn draw(w: *World, below: u32) u32 {
        assert(below > 0);
        assert(w.tick <= ticks_total);
        return w.random.random().uintLessThan(u32, below);
    }

    /// True on `chance` percent of draws. Every caller names its chance at compile time, so the
    /// check runs there: 0 or 100 would leave one of the caller's branches never drawn.
    fn percent(w: *World, comptime chance: u32) bool {
        comptime assert(chance > 0 and chance < 100);
        assert(w.tick <= ticks_total);
        return w.draw(100) < chance;
    }

    fn calm(w: *const World) bool {
        assert(w.tick <= ticks_total);
        assert(calm_ticks < ticks_total);
        return w.tick >= ticks_total - calm_ticks;
    }

    fn serving(w: *const World) Held {
        assert(w.tick <= ticks_total);
        assert(w.rotate_at < ticks_total - calm_ticks);
        if (w.tick < w.rotate_at) return .old;
        return if (w.rotate_both) .both else .new;
    }

    fn fold(w: *World, value: u64) void {
        assert(w.tick <= ticks_total);
        w.counts.trace = (w.counts.trace ^ value) *% fnv_prime;
        assert(w.counts.done <= w.counts.requests);
    }

    /// The scripted SSO's answer to a key fetch, written into `response`.
    fn answerKeys(w: *World, response: []u8) tls.FetchError!u32 {
        assert(response.len == keys.reply_size_max);
        assert(w.pending == .none);
        if (w.tick < w.down_until) {
            const errors = [_]tls.FetchError{ error.ConnectFailed, error.HandshakeFailed, error.Timeout };
            const index = w.draw(errors.len);
            w.fold(index);
            return errors[index];
        }
        if (!w.calm() and w.percent(status_percent)) {
            return copy(response, "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n");
        }
        const served = w.serving();
        const body = switch (served) {
            .old => sets.old,
            .new => sets.new,
            .both => sets.both,
            .none => unreachable,
        };
        if (!w.calm() and w.percent(cut_percent)) {
            var head: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&head, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{body.len + 1}) catch unreachable;
            const len = copy(response, text);
            return len + copy(response[len..], body);
        }
        w.pending = served;
        w.fold(@backingInt(served));
        return if (w.random.random().boolean()) w.chunked(response, body) else sized(response, body);
    }

    /// The body in chunks of drawn sizes.
    fn chunked(w: *World, response: []u8, body: []const u8) u32 {
        assert(body.len > 0);
        w.counts.chunked += 1;
        var len = copy(response, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n");
        var at: usize = 0;
        while (at < body.len) {
            const size = @min(body.len - at, 1 + w.draw(64));
            var line: [16]u8 = undefined;
            len += copy(response[len..], std.fmt.bufPrint(&line, "{x}\r\n", .{size}) catch unreachable);
            len += copy(response[len..], body[at..][0..size]);
            len += copy(response[len..], "\r\n");
            at += size;
        }
        len += copy(response[len..], "0\r\n\r\n");
        assert(at == body.len);
        return len;
    }
};

fn sized(response: []u8, body: []const u8) u32 {
    assert(body.len > 0);
    var head: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&head, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{body.len}) catch unreachable;
    const len = copy(response, text);
    assert(len + body.len <= response.len);
    return len + copy(response[len..], body);
}

fn copy(into: []u8, text: []const u8) u32 {
    assert(text.len <= into.len);
    assert(into.len <= keys.reply_size_max);
    @memcpy(into[0..text.len], text);
    return @intCast(text.len);
}

const Driver = outgoing.Outgoing(ScriptPool);

const Workload = struct {
    world: World,
    pool: ScriptPool,
    cache: keys.Cache,
    driver: Driver,
    response: [8]u8,
};

/// The check the model expects for a token naming `kid`.
fn expected(held: Held, kid: []const u8) keys.VerifyError!void {
    assert(kid.len > 0);
    assert(kid.len <= jwt.key_id_size_max);
    if (held == .none) return error.KeysUnavailable;
    const old = std.mem.eql(u8, kid, vectors.key_id);
    const new = std.mem.eql(u8, kid, new_key_id);
    if (old and (held == .old or held == .both)) return;
    if (new and (held == .new or held == .both)) return;
    return error.KeyUnknown;
}

/// One token check against the model.
fn checkToken(wl: *Workload) Error!void {
    const w = &wl.world;
    assert(w.tick < ticks_total);
    assert(w.counts.checks <= w.tick);
    var kid: []const u8 = undefined;
    var token: []const u8 = undefined;
    if (w.junk_left > 0) {
        w.junk_left -= 1;
        const picked = junk_tokens[w.draw(junk_tokens.len)];
        token = picked.token;
        kid = picked.id;
    } else if (w.serving() == .old or (w.serving() == .both and w.random.random().boolean())) {
        token = vectors.valid;
        kid = vectors.key_id;
    } else {
        token = vectors.kid_other;
        kid = new_key_id;
    }
    var character: jwt.Character = undefined;
    const got = wl.cache.verify(token, vectors.client_id, vectors.now, &character);
    const want = expected(w.held, kid);
    w.counts.checks += 1;
    if (want) |_| {
        got catch return error.InvariantBroken;
        w.counts.verified += 1;
    } else |want_err| {
        if (got) |_| return error.InvariantBroken else |got_err| if (got_err != want_err) return error.InvariantBroken;
        if (want_err == error.KeysUnavailable) w.counts.unavailable += 1 else w.counts.unknown += 1;
    }
    w.fold(w.counts.checks ^ (@as(u64, w.counts.verified) << 32));
}

/// Submits one tagged request, or counts a refusal.
fn submitRequest(wl: *Workload) Error!void {
    const w = &wl.world;
    assert(w.tick < ticks_total);
    const tag = w.next_tag;
    const index: u32 = @intCast(tag % tags_window);
    if (w.open[index] != null) return error.InvariantBroken;
    wl.driver.submit(tag, .{ .host = .esi, .bytes = "esi", .response = &wl.response }) catch |err| switch (err) {
        error.PoolFull => {
            w.counts.pool_full += 1;
            return;
        },
    };
    // The pool drew the result at submit; read it back so the model can check it.
    const slot = wl.pool.slots[wl.pool.last];
    const owned = switch (wl.driver.owners[wl.pool.last]) {
        .request => |owner| owner == tag,
        .free, .keys, .mail, .hook, .stream => false,
    };
    if (!slot.busy or !owned) return error.InvariantBroken;
    w.open[index] = slot.result;
    w.next_tag += 1;
    w.counts.requests += 1;
    assert(w.next_tag == w.counts.requests);
}

/// Takes one result, if any, and checks it against what the pool drew.
fn takeResult(wl: *Workload) Error!void {
    const w = &wl.world;
    assert(w.tick <= ticks_total);
    const done = wl.driver.nextDone() orelse return;
    const index: u32 = @intCast(done.tag % tags_window);
    const want = w.open[index] orelse return error.InvariantBroken;
    w.open[index] = null;
    const same = if (want) |len| (if (done.result) |got| got == len else |_| false) else |want_err| (if (done.result) |_| false else |got_err| got_err == want_err);
    if (!same) return error.InvariantBroken;
    w.counts.done += 1;
    w.fold(done.tag);
    assert(w.counts.done <= w.counts.requests);
}

/// The fetch checks around one driver tick.
fn tickDriver(wl: *Workload) Error!void {
    const w = &wl.world;
    const cache = &wl.cache;
    assert(w.tick < ticks_total);
    assert(w.pending == .none);
    const fetches_before = cache.counts.fetches;
    const loads_before = cache.counts.loads;
    const now = w.tick * constants.tick_ns;
    const due_before = !cache.fetching and (cache.count == 0 or cache.wanted);
    wl.driver.tick(now);
    wl.driver.checkInvariants();
    if (cache.counts.loads != loads_before) {
        if (cache.counts.loads != loads_before + 1 or w.pending == .none) return error.InvariantBroken;
        w.held = w.pending;
    }
    // Every whole key set served must load.
    if (w.pending != .none and cache.counts.loads == loads_before) return error.InvariantBroken;
    w.pending = .none;
    if (cache.counts.fetches != fetches_before) {
        if (w.last_start) |last| if (now - last < keys.fetch_interval_ns) return error.InvariantBroken;
        w.last_start = now;
        w.fold(now);
    } else if (due_before and !cache.fetching) {
        // Keys missing or wanted, and none in flight: only the interval holds a fetch back.
        const last = w.last_start orelse return error.InvariantBroken;
        if (now - last >= keys.fetch_interval_ns) return error.InvariantBroken;
    }
    assert(cache.counts.fetches >= fetches_before);
}

/// One tick of the world: outages, the driver, then tokens and requests.
fn step(wl: *Workload) Error!void {
    const w = &wl.world;
    assert(w.tick < ticks_total);
    assert(w.counts.done <= w.counts.requests);
    if (!w.calm() and w.tick >= w.down_until and w.draw(1000) < outage_per_mille) {
        w.down_until = @min(w.tick + 1 + w.draw(outage_ticks_max), ticks_total - calm_ticks);
        w.counts.outages += 1;
    }
    try tickDriver(wl);
    if (w.junk_left == 0 and w.percent(junk_run_percent)) w.junk_left = 1 + w.draw(junk_run_max);
    if (w.junk_left > 0 or w.percent(token_percent)) try checkToken(wl);
    if (w.percent(request_percent)) try submitRequest(wl);
    if (w.percent(take_percent)) try takeResult(wl);
    w.tick += 1;
}

fn runOnce(seed: u64, wl: *Workload) Error!Counts {
    assert(interval_ticks > delay_ticks_max);
    const random_start = std.Random.DefaultPrng.init(seed);
    var draw = random_start;
    const rotate_at = 2 * interval_ticks + draw.random().uintLessThan(u32, ticks_total / 2);
    wl.world = .{
        .random = draw,
        .down_until = 1 + draw.random().uintLessThan(u32, 2 * interval_ticks),
        .rotate_at = rotate_at,
        .rotate_both = draw.random().boolean(),
    };
    wl.world.counts.rotated_both = @intFromBool(wl.world.rotate_both);
    wl.pool = .{ .world = &wl.world };
    wl.cache = .{};
    wl.driver = .{ .pool = &wl.pool, .cache = &wl.cache };
    while (wl.world.tick < ticks_total) try step(wl);
    assert(wl.world.tick == ticks_total);
    // Calm for several intervals after the rotation: the new key must be held by now.
    if (expected(wl.world.held, new_key_id)) |_| {} else |_| return error.InvariantBroken;
    const c = &wl.cache.counts;
    wl.world.counts.ticks = wl.world.tick;
    wl.world.counts.fetches = c.fetches;
    wl.world.counts.loads = c.loads;
    wl.world.counts.fetch_failed = c.fetch_failed;
    wl.world.counts.refused = c.refused;
    if (c.fetches > 1 + ticks_total / interval_ticks) return error.InvariantBroken;
    if (c.loads + c.fetch_failed + c.refused + @intFromBool(wl.cache.fetching) != c.fetches) return error.InvariantBroken;
    return wl.world.counts;
}

pub fn run(seed: u64) Error!Counts {
    // The workload holds the key cache's reply buffer, so it lives in static memory.
    const static = struct {
        var workload: Workload = undefined;
    };
    const counts = try runOnce(seed, &static.workload);
    const again = try runOnce(seed, &static.workload);
    if (!std.meta.eql(counts, again)) return error.InvariantBroken;
    assert(counts.trace != fnv_offset);
    assert(counts.fetches > 0 and counts.checks > 0);
    return counts;
}
