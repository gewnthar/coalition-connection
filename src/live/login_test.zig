//! Tests for login.zig, over the scripted Valkey and SSO in login_world.zig.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const constants = @import("../constants.zig");
const io = @import("../io/root.zig");
const connections = @import("connections.zig");
const http_request = @import("http_request.zig");
const http_response = @import("http_response.zig");
const login_type = @import("login.zig");
const world_type = @import("login_world.zig");
const keys = @import("../sso/keys.zig");
const authorize = @import("../sso/authorize.zig");
const vectors = @import("../sso/jwt_vectors.zig");
const session = @import("../sessions/session.zig");
const login_wait = @import("../sessions/login_wait.zig");
const driver_type = @import("../valkey/driver.zig");
const StartupAllocator = @import("../startup_allocator.zig").StartupAllocator;

const World = world_type.World;
const Login = login_type.Login(World, world_type.Pool);
const callback_url = "https://auth.example.org/sso/callback";
const secret = "s3cr3t";
const capacity: u32 = 4;
const slots: u32 = 2;
/// Ticks a step may take here: the world answers at once, so a few cover any step.
const ticks_max: u32 = 64;

const Fixture = struct {
    startup: StartupAllocator,
    gpa: std.mem.Allocator,
    table: connections.Table,
    world: World,
    pool: world_type.Pool,
    cache: keys.Cache,
    outgoing: Login.Outgoing,
    driver: Login.Driver,
    login: Login,
    now: u64,
    /// The last answer taken, written whole.
    text: [4096]u8,
    text_len: u32,

    fn setUp(self: *Fixture) !void {
        const bytes: u64 = 4 * 1024 * 1024;
        self.startup = .init(testing.allocator, bytes);
        self.gpa = self.startup.allocator();
        self.table = try connections.Table.initReserved(self.gpa, capacity + slots, slots);
        self.world = .init(&self.table, 7);
        self.pool = .{ .world = &self.world };
        self.cache = .{};
        self.outgoing = .{ .pool = &self.pool, .cache = &self.cache };
        self.driver = try Login.Driver.init(&self.startup, &self.world, &self.table, .{
            .address = io.Address.ipv4(.{ 127, 0, 0, 1 }, 6379),
            .username = "app",
            .password = "pw",
            .size = slots,
        });
        const settings = try login_type.Settings.init(vectors.client_id, secret, callback_url, vectors.now, 0);
        self.login = try Login.init(&self.startup, &self.world, &self.driver, &self.outgoing, &self.cache, capacity, settings);
        self.startup.finishStartup();
        self.now = 0;
        self.text_len = 0;
        // The first ticks connect Valkey and load the signing keys.
        var tick: u32 = 0;
        while (tick < 4) : (tick += 1) _ = self.step();
        assert(self.cache.count > 0);
    }

    fn tearDown(self: *Fixture) void {
        if (!self.login.driver_stopped) self.login.stopDriver(self.now);
        var tick: u32 = 0;
        while (!self.login.finished() and tick < ticks_max) : (tick += 1) _ = self.step();
        assert(self.login.finished());
        self.startup.beginShutdown();
        self.login.deinit(self.gpa);
        self.driver.deinit(self.gpa);
        self.table.deinit(self.gpa);
    }

    /// One tick of the loop the server runs; returns the waits answered, as a bit set.
    fn step(self: *Fixture) u32 {
        self.world.tick += 1;
        self.now = self.world.tick * constants.tick_ns;
        var completions: [16]io.Completion = undefined;
        var polls: u32 = 0;
        while (polls < 8) : (polls += 1) {
            const count = self.world.poll(&completions);
            for (completions[0..count]) |completion| self.driver.onCompletion(completion, self.now);
            if (count < completions.len) break;
        }
        self.login.tick(self.now);
        var answered: u32 = 0;
        while (self.login.nextAnswered()) |index| answered |= @as(u32, 1) << @intCast(index);
        return answered;
    }

    /// Starts `text`'s request on entry `index`, and ticks until it is answered.
    fn ask(self: *Fixture, index: u32, text: []const u8) !http_response.Status {
        var scan: http_request.HeadScan = .{};
        const request = try http_request.parse(text, &scan);
        const route = self.login.match(request.target).?;
        if (!self.login.begin(index, route, &request, self.now)) {
            var tick: u32 = 0;
            while (self.step() & (@as(u32, 1) << @intCast(index)) == 0) : (tick += 1) {
                if (tick == ticks_max) return error.NeverAnswered;
            }
        }
        return self.take(index);
    }

    /// Writes the wait's answer and releases it.
    fn take(self: *Fixture, index: u32) !http_response.Status {
        const response = self.login.response(index);
        self.text_len = try http_response.write(&self.text, response);
        self.login.release(index);
        return response.status;
    }

    fn answer(self: *const Fixture) []const u8 {
        return self.text[0..self.text_len];
    }

    /// The value of the answer's header line starting `prefix`, up to its CRLF.
    fn field(self: *const Fixture, prefix: []const u8) ?[]const u8 {
        const text = self.answer();
        const start = std.mem.find(u8, text, prefix) orelse return null;
        const end = std.mem.findPos(u8, text, start, "\r\n").?;
        return text[start + prefix.len .. end];
    }

    /// A /login, then the callback EVE would send the same browser to.
    fn logIn(self: *Fixture, index: u32, code: []const u8) !http_response.Status {
        try testing.expectEqual(http_response.Status.found, try self.ask(index, "GET /login HTTP/1.1\r\nHost: a\r\n\r\n"));
        const cookie = self.field("Set-Cookie: __Host-login=").?;
        const state = cookie[0..login_wait.token_len].*;
        var buffer: [512]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "GET /sso/callback?code={s}&state={s} HTTP/1.1\r\nHost: a\r\n" ++
            "Cookie: __Host-login={s}\r\n\r\n", .{ code, &state, &state });
        return self.ask(index, text);
    }
};

test "login: /login redirects to EVE and the callback starts a session for the character" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.found, try f.ask(0, "GET /login HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expect(std.mem.startsWith(u8, f.field("Location: ").?, authorize.endpoint ++ "?response_type=code"));
    try testing.expectEqualStrings("no-store", f.field("Cache-Control: ").?);
    const state = f.field("Set-Cookie: __Host-login=").?[0..login_wait.token_len].*;
    // The verifier waits in Valkey under the state, and is the one the URL's challenge is for.
    const verifier = f.world.valueOf(&login_wait.keyFor(&state)).?[0..login_wait.token_len].*;
    var url: [constants.sso_authorize_url_size_max]u8 = undefined;
    try testing.expectEqualStrings(
        try authorize.urlFor(&f.login.settings.sso, &.{}, &state, &verifier, &url),
        f.field("Location: ").?,
    );
    var buffer: [512]u8 = undefined;
    const callback = try std.fmt.bufPrint(&buffer, "GET /sso/callback?state={s}&code=Ab-9_ HTTP/1.1\r\n" ++
        "Host: a\r\nCookie: x=1; __Host-login={s}\r\n\r\n", .{ &state, &state });
    try testing.expectEqual(http_response.Status.found, try f.ask(1, callback));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expect(std.mem.find(u8, f.answer(), "Set-Cookie: " ++ login_wait.clear_cookie ++ "\r\n") != null);
    // The login is claimed, and the session names the character.
    try testing.expectEqual(@as(?[]const u8, null), f.world.valueOf(&login_wait.keyFor(&state)));
    const id = f.field("Set-Cookie: __Host-session=").?[0..session.id_len].*;
    var digits: [24]u8 = undefined;
    const want = try std.fmt.bufPrint(&digits, "{d}", .{world_type.character_id});
    try testing.expectEqualStrings(want, f.world.valueOf(&session.keyFor(&id)).?);
    // The exchange sent the code and the verifier, under the app's Basic authorization.
    const sent = f.pool.last_request[0..f.pool.last_request_len];
    try testing.expect(std.mem.startsWith(u8, sent, "POST /v2/oauth/token HTTP/1.1\r\nHost: login.eveonline.com\r\n"));
    try testing.expect(std.mem.endsWith(u8, sent, "\r\n\r\ngrant_type=authorization_code&code=Ab-9_&code_verifier=" ++ verifier));
    var basic: [128]u8 = undefined;
    const encoded = std.base64.standard.Encoder.encode(&basic, vectors.client_id ++ ":" ++ secret);
    try testing.expect(std.mem.find(u8, sent, encoded) != null);
    try testing.expectEqual(@as(u64, 1), f.login.counts.sessions);
    try testing.expectEqual(@as(u32, 0), f.login.activeCount());
}

test "login: a callback that can't be this browser's login is refused at once, clearing its cookie" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const state = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNO-_";
    const cookie = "\r\nCookie: __Host-login=" ++ state ++ "\r\n\r\n";
    const refused = [_][]const u8{
        "GET /sso/callback?state=" ++ state ++ " HTTP/1.1\r\nHost: a" ++ cookie,
        "GET /sso/callback?code=a&state=" ++ state ++ "&code=b HTTP/1.1\r\nHost: a" ++ cookie,
        "GET /sso/callback?code=a%2b&state=" ++ state ++ " HTTP/1.1\r\nHost: a" ++ cookie,
        "GET /sso/callback?code=a+b&state=" ++ state ++ " HTTP/1.1\r\nHost: a" ++ cookie,
        "GET /sso/callback?code=&state=" ++ state ++ " HTTP/1.1\r\nHost: a" ++ cookie,
        "GET /sso/callback?code=a HTTP/1.1\r\nHost: a" ++ cookie,
        "GET /sso/callback?code=a&state=" ++ state ++ " HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET /sso/callback?code=a&state=x" ++ state[1..] ++ " HTTP/1.1\r\nHost: a" ++ cookie,
        "GET /sso/callback HTTP/1.1\r\nHost: a" ++ cookie,
    };
    for (refused) |text| {
        var scan: http_request.HeadScan = .{};
        const request = try http_request.parse(text, &scan);
        try testing.expect(f.login.begin(0, .callback, &request, f.now));
        try testing.expectEqual(http_response.Status.bad_request, try f.take(0));
        try testing.expectEqualStrings("__Host-login=; Max-Age=0; Path=/; Secure; HttpOnly; SameSite=Lax", f.field("Set-Cookie: ").?);
    }
    // A login that never was, with a state and cookie that agree, is unknown to Valkey.
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, "GET /sso/callback?code=a&state=" ++ state ++ " HTTP/1.1\r\nHost: a" ++ cookie));
    try testing.expectEqual(@as(u64, 0), f.pool.exchanges);
    try testing.expectEqual(@as(u64, refused.len + 1), f.login.counts.refused);
}

test "login: only GET reaches the routes, and other paths aren't theirs" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(0, "POST /login HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET", f.field("Allow: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(0, "HEAD /sso/callback?code=a HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqual(login_type.Route.login, f.login.match("/login?next=/x").?);
    try testing.expectEqual(login_type.Route.callback, f.login.match("/sso/callback").?);
    const others = [_][]const u8{ "/", "/login/", "/Login", "/sso/callback/", "/sso", "*" };
    for (others) |target| try testing.expectEqual(@as(?login_type.Route, null), f.login.match(target));
}

test "login: a replayed callback finds its login claimed, and a code EVE refuses is refused" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.found, try f.ask(0, "GET /login HTTP/1.1\r\nHost: a\r\n\r\n"));
    const state = f.field("Set-Cookie: __Host-login=").?[0..login_wait.token_len].*;
    var buffer: [512]u8 = undefined;
    const callback = try std.fmt.bufPrint(&buffer, "GET /sso/callback?code=c&state={s} HTTP/1.1\r\nHost: a\r\n" ++
        "Cookie: __Host-login={s}\r\n\r\n", .{ &state, &state });
    try testing.expectEqual(http_response.Status.found, try f.ask(0, callback));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, callback));
    try testing.expectEqual(@as(u64, 1), f.pool.exchanges);
    f.pool.exchange_reply = .refused;
    try testing.expectEqual(http_response.Status.bad_request, try f.logIn(1, "c"));
    f.pool.exchange_reply = .garbled;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.logIn(1, "c"));
    try testing.expectEqual(@as(u64, 1), f.login.counts.sessions);
}

test "login: with SSO down the callback is answered 503 and its login is spent" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.pool.sso_down = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.logIn(0, "c"));
    try testing.expectEqual(@as(u32, 0), f.world.storeCount());
    // Back up: the next login goes through.
    f.pool.sso_down = false;
    try testing.expectEqual(http_response.Status.found, try f.logIn(0, "c"));
}

test "login: signing keys that never loaded answer 503, then logins work once they load" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.cache.count = 0; // As if SSO had been down since startup.
    f.cache.started_ns = f.now;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.logIn(0, "c"));
    var tick: u32 = 0;
    const interval_ticks = keys.fetch_interval_ns / constants.tick_ns;
    while (tick <= interval_ticks) : (tick += 1) _ = f.step();
    try testing.expect(f.cache.count > 0);
    try testing.expectEqual(http_response.Status.found, try f.logIn(0, "c"));
}

test "login: with Valkey down /login is answered 503 within the wait for a connection" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.world.valkey_down = true;
    f.world.crash();
    const before = f.now;
    var scan: http_request.HeadScan = .{};
    const request = try http_request.parse("GET /login HTTP/1.1\r\nHost: a\r\n\r\n", &scan);
    try testing.expect(!f.login.begin(2, .login, &request, f.now));
    var tick: u32 = 0;
    while (f.step() & (1 << 2) == 0) : (tick += 1) try testing.expect(tick < 1_000);
    try testing.expectEqual(http_response.Status.service_unavailable, try f.take(2));
    try testing.expect(f.now - before <= constants.valkey_connection_wait_ns + 2 * constants.tick_ns);
    f.world.valkey_down = false;
}

test "login: a step that never ends is answered 503 at the timeout, and its exchange is held until it comes back" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.pool.stalled = true;
    const before = f.now;
    const timeout_ticks: u32 = @intCast(constants.login_request_timeout_ns / constants.tick_ns);
    try testing.expectError(error.NeverAnswered, f.logIn(0, "c"));
    // Answered at the deadline, not before.
    var tick: u32 = 0;
    while (f.step() & 1 == 0) : (tick += 1) try testing.expect(tick <= timeout_ticks);
    try testing.expect(f.now - before >= constants.login_request_timeout_ns);
    try testing.expectEqual(http_response.Status.service_unavailable, try f.take(0));
    try testing.expectEqual(@as(u64, 1), f.login.counts.timed_out);
    // The exchange is still out: the driver may stop, but the login isn't finished.
    f.login.stopDriver(f.now);
    tick = 0;
    while (!f.driver.finished() and tick < ticks_max) : (tick += 1) _ = f.step();
    try testing.expect(f.driver.finished() and !f.login.finished());
    f.pool.stalled = false;
    _ = f.step();
    try testing.expect(f.login.finished());
    try testing.expectEqual(@as(u64, 1), f.login.counts.stale);
}

test "login: an abandoned wait drops its result, and the entry starts afresh" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    var scan: http_request.HeadScan = .{};
    const request = try http_request.parse("GET /login HTTP/1.1\r\nHost: a\r\n\r\n", &scan);
    try testing.expect(!f.login.begin(3, .login, &request, f.now));
    f.login.abandon(3);
    var tick: u32 = 0;
    while (f.login.counts.stale == 0) : (tick += 1) {
        try testing.expect(tick < ticks_max);
        try testing.expectEqual(@as(u32, 0), f.step());
    }
    try testing.expectEqual(@as(u64, 1), f.login.counts.abandoned);
    try testing.expectEqual(http_response.Status.found, try f.logIn(3, "c"));
}

test "login: after the driver stops, a login is answered 503 at once" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.login.stopDriver(f.now);
    var scan: http_request.HeadScan = .{};
    const request = try http_request.parse("GET /login HTTP/1.1\r\nHost: a\r\n\r\n", &scan);
    try testing.expect(f.login.begin(0, .login, &request, f.now));
    try testing.expectEqual(http_response.Status.service_unavailable, try f.take(0));
}

test "login settings: the secret and the callback's path are checked" {
    const id = vectors.client_id;
    try testing.expectError(error.ClientSecretEmpty, login_type.Settings.init(id, "", callback_url, 0, 0));
    try testing.expectError(error.ClientSecretInvalid, login_type.Settings.init(id, "a b", callback_url, 0, 0));
    const long: [constants.sso_client_secret_size_max + 1]u8 = @splat('a');
    try testing.expectError(error.ClientSecretTooLong, login_type.Settings.init(id, &long, callback_url, 0, 0));
    const paths = [_][]const u8{
        "https://a.example",       "https://a.example/",      "https://a.example/login", "https://a.example?x=/y",
        "https://a.example/a%20b", "https://a.example/a/./b", "https://a.example//b",    "https://a.example/a/../b",
    };
    for (paths) |url| try testing.expectError(error.CallbackPathInvalid, login_type.Settings.init(id, secret, url, 0, 0));
    const settings = try login_type.Settings.init(id, secret, "https://a.example:8443/sso/cb?x=1", 0, 0);
    try testing.expectEqualStrings("/sso/cb", settings.callback_path);
    try testing.expectError(error.CallbackUrlNotHttps, login_type.Settings.init(id, secret, "http://a.example/cb", 0, 0));
}

test "login: a wait that ends while its command waits for a connection still sends its own bytes" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    var scan: http_request.HeadScan = .{};
    const request = try http_request.parse("GET /login HTTP/1.1\r\nHost: a\r\n\r\n", &scan);
    // The first login's SET is queued, not yet encoded, when its wait ends and the same
    // entry starts another login.
    try testing.expect(!f.login.begin(3, .login, &request, f.now));
    f.login.abandon(3);
    try testing.expectEqual(http_response.Status.found, try f.ask(3, "GET /login HTTP/1.1\r\nHost: a\r\n\r\n"));
    var tick: u32 = 0;
    while (f.login.counts.stale == 0) : (tick += 1) {
        try testing.expect(tick < ticks_max);
        _ = f.step();
    }
    // Two logins wait in Valkey, each under its own state with a verifier: neither SET was
    // written from the other's buffers.
    try testing.expectEqual(@as(u32, 2), f.world.storeCount());
    for (f.world.store) |entry| {
        if (entry.key_len == 0) continue;
        try testing.expect(std.mem.startsWith(u8, entry.key[0..entry.key_len], login_wait.key_prefix));
        try testing.expect(session.isBase64Url(entry.key[login_wait.key_prefix.len..entry.key_len]));
        try testing.expectEqual(@as(u8, login_wait.token_len), entry.value_len);
        try testing.expect(session.isBase64Url(entry.value[0..entry.value_len]));
    }
}

test "login: a callback finding every exchange in use is answered 503" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.pool.stalled = true;
    var index: u32 = 0;
    while (index <= login_type.exchanges_max) : (index += 1) {
        const status = f.logIn(index, "c");
        if (index < login_type.exchanges_max) {
            try testing.expectError(error.NeverAnswered, status);
        } else {
            try testing.expectEqual(http_response.Status.service_unavailable, try status);
        }
    }
    try testing.expectEqual(@as(u64, login_type.exchanges_max), f.pool.exchanges);
    // The stalled ones end at their timeout; then the pool gives every exchange back.
    var tick: u32 = 0;
    while (f.login.activeCount() > f.login.answered_count) : (tick += 1) {
        try testing.expect(tick < 5_000);
        const answered = f.step();
        var bit: u32 = 0;
        while (bit < capacity) : (bit += 1) {
            if (answered & (@as(u32, 1) << @intCast(bit)) != 0) _ = try f.take(bit);
        }
    }
    f.pool.stalled = false;
}

test "login: the method is checked before the stopped driver" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.login.stopDriver(f.now);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(0, "POST /login HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, "GET /login HTTP/1.1\r\nHost: a\r\n\r\n"));
}

test "login: a callback answered 503 before its login was claimed keeps the login cookie" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.found, try f.ask(0, "GET /login HTTP/1.1\r\nHost: a\r\n\r\n"));
    const state = f.field("Set-Cookie: __Host-login=").?[0..login_wait.token_len].*;
    var buffer: [512]u8 = undefined;
    const callback = try std.fmt.bufPrint(&buffer, "GET /sso/callback?code=c&state={s} HTTP/1.1\r\nHost: a\r\n" ++
        "Cookie: __Host-login={s}\r\n\r\n", .{ &state, &state });
    // Valkey stops answering: the GET waits for a connection and ends unavailable.
    f.world.valkey_down = true;
    for (&f.world.conns) |*conn| if (conn.peer != null) {
        conn.broken = true;
    };
    var scan: http_request.HeadScan = .{};
    const request = try http_request.parse(callback, &scan);
    try testing.expect(!f.login.begin(1, .callback, &request, f.now));
    var waited: u32 = 0;
    while (f.step() & 2 == 0) : (waited += 1) try testing.expect(waited < 1_000);
    try testing.expectEqual(http_response.Status.service_unavailable, try f.take(1));
    try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    // Back, with its store: the same callback goes through, and now clears the cookie.
    f.world.valkey_down = false;
    var tick: u32 = 0;
    while (tick < 600) : (tick += 1) _ = f.step();
    try testing.expectEqual(http_response.Status.found, try f.ask(1, callback));
    try testing.expect(std.mem.find(u8, f.answer(), "Set-Cookie: " ++ login_wait.clear_cookie ++ "\r\n") != null);
}
