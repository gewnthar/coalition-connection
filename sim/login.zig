//! Login workload for the simulation run.
//!
//! The server loop with the login routes (src/live/server.zig, `LoginServer`) runs over the
//! scripted Valkey, Postgres and SSO in src/live/login_world.zig, every operation delayed by a drawn
//! number of ticks. Pilots come one after another: each asks for /login on a connection of
//! its own, then brings EVE's callback back with the state from its login cookie, a code
//! and that cookie, on another. Some pilots dawdle on EVE's page before the callback, and
//! some bring it without the cookie, or twice.
//!
//! The script: SSO goes down in spells (every exchange and key fetch fails as a timeout
//! would), Valkey crashes (losing its store, resetting every connection) and refuses
//! connects for a while, and Postgres restarts (resetting every connection, keeping its
//! rows) and refuses connects for a while. No outage starts after `calm_from`.
//!
//! Checked as the run goes:
//!   - every request is answered, within the login's timeout and a write deadline;
//!   - /login answers 302 to EVE or 503; a callback 302 home, 400 or 503, and only
//!     these;
//!   - a callback without its cookie, or a second one with the same state, is 400;
//!   - a callback answered 302 home saw SSO up after it arrived, and its session is in
//!     Valkey, naming the user the character is linked to in Postgres (the first, since
//!     every pilot logs in as the same character) and its name, unless Valkey crashed
//!     since;
//!   - a callback is refused 400 only after a crash lost its login;
//!   - once every outage is over and the keys have had time to load, every pilot logs in;
//!   - at the end, the stop ends every connection and both drivers, the table is empty,
//!     and Postgres holds the one character, the main of user 1.
//! Each answer folds into a trace hash, and the workload runs twice per seed: both runs
//! must match, count for count.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const constants = cc.constants;
const io = cc.io;
const connections = cc.live.connections;
const world_type = cc.live.login_world;
const login_type = cc.live.login;
const keys = cc.sso.keys;
const vectors = cc.sso.jwt_vectors;
const session = cc.sessions.session;
const login_wait = cc.sessions.login_wait;
const tokens = cc.tokens;

pub const Error = error{InvariantBroken};

const World = world_type.World;
const Server = cc.live.server.LoginServer(World, world_type.Pool);
const Login = Server.Login;

const clients: u32 = 4;
const slots: u32 = 2;
const pg_slots: u32 = 1;
const ticks_total: u32 = 40_000;
/// No outage starts from here on.
const calm_from: u32 = 24_000;
/// Every outage has ended by here, and the signing keys have had a fetch interval to load:
/// every pilot from here on logs in.
const settled_from: u32 = calm_from + 7_000;
const delay_max: u32 = 3;
const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;
/// Ticks a request may take: the login's timeout and a write deadline, with a tick to spare.
const answer_ticks_max: u64 = (constants.login_request_timeout_ns + constants.http_write_timeout_ns) / constants.tick_ns + 1;
const callback_url = "https://auth.example.org/sso/callback";

pub const Counts = struct {
    ticks: u64 = 0,
    pilots: u64 = 0,
    redirects: u64 = 0,
    sessions: u64 = 0,
    refused: u64 = 0,
    unavailable: u64 = 0,
    forged: u64 = 0,
    replays: u64 = 0,
    sso_outages: u64 = 0,
    valkey_crashes: u64 = 0,
    postgres_restarts: u64 = 0,
    timed_out: u64 = 0,
    trace: u64 = fnv_offset,
};

/// Where the pilot on its way is.
const Phase = enum { idle, login, callback, replay };

const Workload = struct {
    startup: cc.StartupAllocator,
    gpa: std.mem.Allocator,
    table: connections.Table,
    world: World,
    pool: world_type.Pool,
    cache: keys.Cache,
    token_keys: tokens.Keys,
    outgoing: Login.Outgoing,
    driver: Login.Driver,
    storage: Server.Storage,
    login: Login,
    server: Server,
    counts: Counts,
    phase: Phase,
    /// When the request on its way arrived, whether SSO was up at some tick since, and
    /// whether Valkey crashed since.
    asked_at: u64,
    sso_up_since: bool,
    /// Valkey crashed since the pilot began.
    crashed_since: bool,
    /// When the current outage ends.
    sso_back_at: u64,
    valkey_back_at: u64,
    postgres_back_at: u64,
    releases: u64,
    /// A pilot may dawdle on EVE's login page: its callback comes no sooner than this.
    callback_at: u64,
    state: login_wait.Token,
    request: [512]u8,
    forged: bool,
};

fn fold(w: *Workload, value: u64) void {
    assert(w.counts.trace != 0);
    w.counts.trace = (w.counts.trace ^ value) *% fnv_prime;
}

fn setUp(w: *Workload, seed: u64) Error!void {
    w.startup = .init(std.heap.page_allocator, 64 * 1024 * 1024);
    w.gpa = w.startup.allocator();
    w.table = connections.Table.initReserved(w.gpa, clients + slots + pg_slots, slots + pg_slots) catch return error.InvariantBroken;
    w.world = .init(&w.table, seed);
    w.world.delay_max = delay_max;
    w.pool = .{ .world = &w.world };
    w.cache = .{};
    w.outgoing = .{ .pool = &w.pool, .cache = &w.cache };
    const valkey: cc.valkey.driver.Settings = .{ .address = io.Address.ipv4(.{ 127, 0, 0, 1 }, 6379), .username = "app", .password = "pw", .size = slots };
    w.driver = Login.Driver.init(&w.startup, &w.world, &w.table, valkey) catch return error.InvariantBroken;
    const postgres: cc.pg.driver.Settings = .{
        .address = io.Address.ipv4(.{ 127, 0, 0, 1 }, world_type.postgres_port),
        .user = world_type.postgres_options.user,
        .database = world_type.postgres_options.database,
        .password = world_type.postgres_password,
        .size = pg_slots,
    };
    w.storage = Server.Storage.init(&w.startup, &w.world, &w.table, postgres) catch return error.InvariantBroken;
    const settings = login_type.Settings.init(vectors.client_id, "s", callback_url, vectors.now, 0) catch return error.InvariantBroken;
    w.login = Login.init(&w.startup, &w.world, &w.driver, &w.outgoing, &w.cache, w.table.capacity(), settings) catch return error.InvariantBroken;
    w.server = Server.init(&w.startup, &w.world, &w.table, 3, 2, .{ .login_ns = settings.timeout_ns }) catch return error.InvariantBroken;
    w.server.attachLogin(&w.login);
    w.server.attachStorage(&w.storage);
    // One made-up key: the simulation stores sealed tokens and never opens them.
    var key_file: [tokens.keys.record_size]u8 = @splat(0x5a);
    key_file[0] = 1;
    tokens.Keys.parse(&key_file, &w.token_keys) catch return error.InvariantBroken;
    w.login.attachStorage(&w.storage, &w.token_keys);
    w.startup.finishStartup();
    w.counts = .{};
    w.phase = .idle;
    w.sso_back_at = 0;
    w.valkey_back_at = 0;
    w.postgres_back_at = 0;
    w.releases = 0;
    w.callback_at = 0;
    w.forged = false;
}

fn tearDown(w: *Workload) void {
    assert(w.server.finished());
    w.startup.beginShutdown();
    w.server.deinit(w.gpa);
    w.login.deinit(w.gpa);
    w.storage.deinit(w.gpa);
    w.driver.deinit(w.gpa);
    w.table.deinit(w.gpa);
}

/// Takes SSO or Valkey down now and then before `calm_from`, and brings them back.
fn script(w: *Workload) void {
    const tick = w.world.tick;
    assert(tick <= ticks_total);
    if (w.pool.sso_down and tick >= w.sso_back_at) w.pool.sso_down = false;
    if (w.world.valkey_down and tick >= w.valkey_back_at) w.world.valkey_down = false;
    if (w.world.postgres_down and tick >= w.postgres_back_at) w.world.postgres_down = false;
    if (tick >= calm_from) return;
    if (!w.world.postgres_down and w.world.draw(3_000) == 0) {
        w.world.restartPostgres();
        w.world.postgres_down = true;
        w.postgres_back_at = tick + 50 + w.world.draw(400);
        w.counts.postgres_restarts += 1;
    }
    if (!w.pool.sso_down and w.world.draw(2_000) == 0) {
        w.pool.sso_down = true;
        w.sso_back_at = tick + 100 + w.world.draw(3_000);
        w.counts.sso_outages += 1;
    }
    if (!w.world.valkey_down and w.world.draw(3_000) == 0) {
        w.world.crash();
        w.world.valkey_down = true;
        w.valkey_back_at = tick + 50 + w.world.draw(400);
        w.crashed_since = true;
        w.counts.valkey_crashes += 1;
    }
}

/// Sends the next pilot's request when the last one's connection is gone.
fn ask(w: *Workload) void {
    assert(w.world.arrivals_count == 0);
    const text: []const u8 = switch (w.phase) {
        .idle => login: {
            w.phase = .login;
            w.counts.pilots += 1;
            w.crashed_since = false;
            break :login "GET /login HTTP/1.1\r\nHost: a\r\nX-Real-IP: 192.0.2.1\r\nConnection: close\r\n\r\n";
        },
        .login, .replay => unreachable, // Moved on when the answer came.
        .callback => callback: {
            w.forged = w.world.draw(10) == 0;
            const result = if (w.forged)
                std.fmt.bufPrint(&w.request, "GET /sso/callback?code=c&state={s} HTTP/1.1\r\nHost: a\r\nX-Real-IP: 192.0.2.1\r\n" ++
                    "Cookie: x=1\r\nConnection: close\r\n\r\n", .{&w.state})
            else
                std.fmt.bufPrint(&w.request, "GET /sso/callback?code=c&state={s} HTTP/1.1\r\nHost: a\r\nX-Real-IP: 192.0.2.1\r\n" ++
                    "Cookie: __Host-login={s}\r\nConnection: close\r\n\r\n", .{ &w.state, &w.state });
            break :callback result catch unreachable;
        },
    };
    w.world.arrive(text, false);
    w.asked_at = w.world.tick;
    w.sso_up_since = !w.pool.sso_down;
}

/// Reads the answer the pilot's request got, once its connection is released.
fn answered(w: *Workload) Error!void {
    const sent = w.world.closed_sent[0..w.world.closed_sent_len];
    if (sent.len < "HTTP/1.1 000".len) return error.InvariantBroken;
    const status = std.fmt.parseUnsigned(u16, sent["HTTP/1.1 ".len..][0..3], 10) catch return error.InvariantBroken;
    fold(w, (@as(u64, status) << 8) | @backingInt(w.phase));
    if (w.world.tick - w.asked_at > answer_ticks_max) return error.InvariantBroken;
    if (status == 503) w.counts.unavailable += 1;
    const calm = w.asked_at >= settled_from;
    switch (w.phase) {
        .login => {
            if (status == 302) {
                w.counts.redirects += 1;
                const cookie = header(sent, "Set-Cookie: __Host-login=") orelse return error.InvariantBroken;
                w.state = cookie[0..login_wait.token_len].*;
                w.phase = .callback;
                w.callback_at = w.world.tick + if (w.world.draw(8) == 0) w.world.draw(1_500) else 0;
                return;
            }
            if (status != 503 or calm) return error.InvariantBroken;
            w.phase = .idle;
        },
        .callback, .replay => try answeredCallback(w, sent, status, calm),
        .idle => unreachable, // Nothing was asked.
    }
}

fn answeredCallback(w: *Workload, sent: []const u8, status: u16, calm: bool) Error!void {
    assert(w.phase == .callback or w.phase == .replay);
    const replay = w.phase == .replay;
    w.phase = .idle;
    if (w.forged or replay) {
        if (status != 400 and status != 503) return error.InvariantBroken;
        if (status == 400) {
            if (w.forged) w.counts.forged += 1 else w.counts.replays += 1;
        }
        if (calm and status != 400) return error.InvariantBroken;
        return;
    }
    switch (status) {
        302 => {
            if (!w.sso_up_since) return error.InvariantBroken;
            w.counts.sessions += 1;
            const cookie = header(sent, "Set-Cookie: __Host-session=") orelse return error.InvariantBroken;
            const id: session.Id = cookie[0..session.id_len].*;
            const stored = w.world.valueOf(&session.keyFor(&id));
            if (!w.crashed_since) {
                const want = "1 " ++ world_type.character_name;
                if (stored == null or !std.mem.eql(u8, stored.?, want)) return error.InvariantBroken;
            }
            // Now and then the pilot's browser sends the same callback again.
            if (w.world.draw(8) == 0) w.phase = .replay;
        },
        400 => {
            // A crash lost the login before its callback came.
            if (!w.crashed_since or calm) return error.InvariantBroken;
            w.counts.refused += 1;
        },
        503 => if (calm) return error.InvariantBroken,
        else => return error.InvariantBroken,
    }
}

fn header(text: []const u8, prefix: []const u8) ?[]const u8 {
    const start = std.mem.find(u8, text, prefix) orelse return null;
    const end = std.mem.findPos(u8, text, start, "\r\n") orelse return null;
    return text[start + prefix.len .. end];
}

fn step(w: *Workload) Error!void {
    w.world.tick += 1;
    script(w);
    if (!w.pool.sso_down) w.sso_up_since = true;
    _ = w.server.tick();
    w.server.checkInvariants();
    w.outgoing.checkInvariants();
    if (w.server.counts.releases > w.releases) {
        w.releases = w.server.counts.releases;
        try answered(w);
        if (w.phase == .replay) {
            // The replay is the same request, sent again.
            w.world.arrive(w.request[0..requestLen(w)], false);
            w.asked_at = w.world.tick;
            return;
        }
    }
    const waiting = w.world.arrivals_count > 0 or w.table.accepted > 0 or w.world.tick < w.callback_at;
    if (!waiting and w.world.tick < ticks_total - answer_ticks_max) ask(w);
}

fn requestLen(w: *const Workload) usize {
    const end = std.mem.find(u8, &w.request, "\r\n\r\n") orelse unreachable;
    assert(end + 4 <= w.request.len);
    return end + 4;
}

fn runOnce(seed: u64, w: *Workload) Error!Counts {
    try setUp(w, seed);
    while (w.world.tick < ticks_total) try step(w);
    // Everything is calm by now, so the last pilots logged in.
    if (w.pool.sso_down or w.world.valkey_down or w.world.postgres_down) return error.InvariantBroken;
    w.server.stop();
    w.world.arrive("", true);
    var tick: u32 = 0;
    while (!w.server.finished()) : (tick += 1) {
        if (tick == answer_ticks_max) return error.InvariantBroken;
        w.world.tick += 1;
        _ = w.server.tick();
        w.server.checkInvariants();
    }
    if (w.table.count() != 0 or !w.driver.finished() or !w.storage.finished()) return error.InvariantBroken;
    const linked = w.world.users.characterRow(world_type.character_id) orelse return error.InvariantBroken;
    if (linked.user != 1 or w.world.users.userRow(1).?.main != world_type.character_id) return error.InvariantBroken;
    w.counts.ticks = w.world.tick;
    w.counts.timed_out = w.login.counts.timed_out;
    const counts = w.counts;
    tearDown(w);
    return counts;
}

pub fn run(seed: u64) Error!Counts {
    // The world holds the clients' and Valkey's buffers, so it lives in static memory.
    const static = struct {
        var workload: Workload = undefined;
    };
    const counts = try runOnce(seed, &static.workload);
    const again = try runOnce(seed, &static.workload);
    if (!std.meta.eql(counts, again)) return error.InvariantBroken;
    assert(counts.trace != fnv_offset);
    assert(counts.pilots > 0 and counts.sessions > 0);
    return counts;
}
