//! Tests for login.zig, over the scripted Valkey, Postgres and SSO in login_world.zig.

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
const tokens = @import("../tokens/root.zig");
const stand_in = @import("../pg/stand_in.zig");
const admin = @import("../admin/root.zig");
const StartupAllocator = @import("../startup_allocator.zig").StartupAllocator;

const World = world_type.World;
const Login = login_type.Login(World, world_type.Pool);
const callback_url = "https://auth.example.org/sso/callback";
const secret = "s3cr3t";
const capacity: u32 = 4;
const slots: u32 = 2;
/// The Postgres driver's connections.
const pg_slots: u32 = 1;
/// Ticks a step may take here: the world answers at once, so a few cover any step but a
/// Postgres job with Postgres down, which waits 2 s (200 ticks) for a connection.
const ticks_max: u32 = 256;

const Fixture = struct {
    startup: StartupAllocator,
    gpa: std.mem.Allocator,
    table: connections.Table,
    world: World,
    pool: world_type.Pool,
    cache: keys.Cache,
    token_keys: tokens.Keys,
    outgoing: Login.Outgoing,
    driver: Login.Driver,
    storage: Login.Storage,
    login: Login,
    now: u64,
    /// The last answer taken, written whole: room for the account page.
    text: [64 * 1024]u8,
    text_len: u32,

    fn setUp(self: *Fixture) !void {
        const bytes: u64 = 8 * 1024 * 1024;
        self.startup = .init(testing.allocator, bytes);
        self.gpa = self.startup.allocator();
        self.table = try connections.Table.initReserved(self.gpa, capacity + slots + pg_slots, slots + pg_slots);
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
        self.storage = try Login.Storage.init(&self.startup, &self.world, &self.table, .{
            .address = io.Address.ipv4(.{ 127, 0, 0, 1 }, world_type.postgres_port),
            .user = world_type.postgres_options.user,
            .database = world_type.postgres_options.database,
            .password = world_type.postgres_password,
            .size = pg_slots,
        });
        const settings = try login_type.Settings.init(vectors.client_id, secret, callback_url, vectors.now, 0);
        self.login = try Login.init(&self.startup, &self.world, &self.driver, &self.outgoing, &self.cache, capacity, settings);
        try tokens.Keys.parse(&tokens.keys.testFile(1, 1), &self.token_keys);
        self.login.attachStorage(&self.storage, &self.token_keys);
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
        if (!self.storage.stopping) self.storage.stop(self.now);
        var tick: u32 = 0;
        while (!(self.login.finished() and self.storage.finished()) and tick < ticks_max) : (tick += 1) _ = self.step();
        assert(self.login.finished() and self.storage.finished());
        self.startup.beginShutdown();
        self.login.deinit(self.gpa);
        self.storage.deinit(self.gpa);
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
            for (completions[0..count]) |completion| {
                if (Login.Storage.owns(completion.id)) {
                    self.storage.onCompletion(completion, self.now);
                } else {
                    self.driver.onCompletion(completion, self.now);
                }
            }
            if (count < completions.len) break;
        }
        self.login.tick(self.now);
        // As the server does: the driver's tick after the login's, its ends to the login.
        self.storage.tick(self.now);
        var taken: u32 = 0;
        while (self.storage.nextDone()) |done| : (taken += 1) {
            assert(taken < constants.postgres_jobs_max);
            self.login.onStored(done);
        }
        var answered: u32 = 0;
        while (self.login.nextAnswered()) |index| answered |= @as(u32, 1) << @intCast(index);
        return answered;
    }

    /// Starts `text`'s request on entry `index`, and ticks until it is answered.
    fn ask(self: *Fixture, index: u32, text: []const u8) !http_response.Status {
        var scan: http_request.HeadScan = .{};
        const request = try http_request.parse(text, &scan);
        const route = self.login.match(request.target).?;
        const request_body = text[request.head_len..][0..request.content_length];
        if (!self.login.begin(index, route, &request, request_body, self.now)) {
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
        return self.logInWith(index, code, "");
    }

    /// `logIn` with `cookies` after the login cookie on the callback, such as a session's.
    fn logInWith(self: *Fixture, index: u32, code: []const u8, cookies: []const u8) !http_response.Status {
        try testing.expectEqual(http_response.Status.found, try self.ask(index, "GET /login HTTP/1.1\r\nHost: a\r\n\r\n"));
        const cookie = self.field("Set-Cookie: __Host-login=").?;
        const state = cookie[0..login_wait.token_len].*;
        var buffer: [512]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "GET /sso/callback?code={s}&state={s} HTTP/1.1\r\nHost: a\r\n" ++
            "Cookie: __Host-login={s}{s}\r\n\r\n", .{ code, &state, &state, cookies });
        return self.ask(index, text);
    }

    /// Whether every exchange's request and reply buffers hold only zeros.
    fn exchangesWiped(self: *const Fixture) bool {
        for (self.login.exchanges) |*exchange| {
            if (!std.mem.allEqual(u8, &exchange.request, 0)) return false;
            if (!std.mem.allEqual(u8, &exchange.reply, 0)) return false;
        }
        return true;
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
    // The login is claimed, the character is a new user's main, and the session names
    // that user and their main.
    try testing.expectEqual(@as(?[]const u8, null), f.world.valueOf(&login_wait.keyFor(&state)));
    const id = f.field("Set-Cookie: __Host-session=").?[0..session.id_len].*;
    try testing.expectEqualStrings("1 " ++ world_type.character_name, f.world.valueOf(&session.keyFor(&id)).?);
    try testing.expectEqual(@as(i64, world_type.character_id), f.world.users.userRow(1).?.main);
    // The exchange sent the code and the verifier, under the app's Basic authorization.
    const sent = f.pool.last_request[0..f.pool.last_request_len];
    try testing.expect(std.mem.startsWith(u8, sent, "POST /v2/oauth/token HTTP/1.1\r\nHost: login.eveonline.com\r\n"));
    try testing.expect(std.mem.endsWith(u8, sent, "\r\n\r\ngrant_type=authorization_code&code=Ab-9_&code_verifier=" ++ verifier));
    var basic: [128]u8 = undefined;
    const encoded = std.base64.standard.Encoder.encode(&basic, vectors.client_id ++ ":" ++ secret);
    try testing.expect(std.mem.find(u8, sent, encoded) != null);
    // The exchange's request and reply, with the code, the secret and the tokens, are gone.
    try testing.expect(f.exchangesWiped());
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
        try testing.expect(f.login.begin(0, .callback, &request, &.{}, f.now));
        try testing.expectEqual(http_response.Status.bad_request, try f.take(0));
        try testing.expectEqualStrings("__Host-login=; Max-Age=0; Path=/; Secure; HttpOnly; SameSite=Lax", f.field("Set-Cookie: ").?);
    }
    // A login that never was, with a state and cookie that agree, is unknown to Valkey.
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, "GET /sso/callback?code=a&state=" ++ state ++ " HTTP/1.1\r\nHost: a" ++ cookie));
    try testing.expectEqual(@as(u64, 0), f.pool.exchanges);
    try testing.expectEqual(@as(u64, refused.len + 1), f.login.counts.refused);
}

test "login: each route takes only its methods, and other paths aren't theirs" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(0, "POST /login HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET", f.field("Allow: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(0, "HEAD /sso/callback?code=a HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("GET", f.field("Allow: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(0, "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
    // The method is checked before the Origin: neither request carries one.
    const logout_methods = [_][]const u8{ "GET", "HEAD", "PUT", "DELETE" };
    for (logout_methods) |method| {
        var buffer: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{s} /logout HTTP/1.1\r\nHost: a\r\n\r\n", .{method});
        try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(0, text));
        try testing.expectEqualStrings("POST", f.field("Allow: ").?);
    }
    try testing.expectEqual(login_type.Route.login, f.login.match("/login?next=/x").?);
    try testing.expectEqual(login_type.Route.callback, f.login.match("/sso/callback").?);
    try testing.expectEqual(login_type.Route.home, f.login.match("/?a=1").?);
    try testing.expectEqual(login_type.Route.logout, f.login.match("/logout").?);
    try testing.expectEqual(login_type.Route.characters, f.login.match("/characters?sort=desc").?);
    try testing.expectEqual(login_type.Route.choose_main, f.login.match("/characters/main").?);
    try testing.expectEqual(login_type.Route.remove_character, f.login.match("/characters/remove").?);
    try testing.expectEqual(@as(?login_type.Route, null), f.login.match("/characters/"));
    const others = [_][]const u8{ "/login/", "/Login", "/logout/", "/sso/callback/", "/sso", "//", "/index.html", "*" };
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
    try testing.expect(!f.login.begin(2, .login, &request, &.{}, f.now));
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
    try testing.expect(!f.exchangesWiped());
    f.pool.stalled = false;
    _ = f.step();
    try testing.expect(f.login.finished());
    try testing.expectEqual(@as(u64, 1), f.login.counts.stale);
    // The reply came after its wait ended, and its buffers were wiped all the same.
    try testing.expect(f.exchangesWiped());
}

test "login: an abandoned wait drops its result, and the entry starts afresh" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    var scan: http_request.HeadScan = .{};
    const request = try http_request.parse("GET /login HTTP/1.1\r\nHost: a\r\n\r\n", &scan);
    try testing.expect(!f.login.begin(3, .login, &request, &.{}, f.now));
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
    try testing.expect(f.login.begin(0, .login, &request, &.{}, f.now));
    try testing.expectEqual(http_response.Status.service_unavailable, try f.take(0));
}

test "login settings: the secret and the callback's path are checked" {
    const id = vectors.client_id;
    try testing.expectError(error.ClientSecretEmpty, login_type.Settings.init(id, "", callback_url, 0, 0));
    try testing.expectError(error.ClientSecretInvalid, login_type.Settings.init(id, "a b", callback_url, 0, 0));
    const long: [constants.sso_client_secret_size_max + 1]u8 = @splat('a');
    try testing.expectError(error.ClientSecretTooLong, login_type.Settings.init(id, &long, callback_url, 0, 0));
    const paths = [_][]const u8{
        "https://a.example",        "https://a.example/",           "https://a.example/login", "https://a.example?x=/y",
        "https://a.example/a%20b",  "https://a.example/a/./b",      "https://a.example//b",    "https://a.example/a/../b",
        "https://a.example/logout", "https://a.example/characters",
    };
    for (paths) |url| try testing.expectError(error.CallbackPathInvalid, login_type.Settings.init(id, secret, url, 0, 0));
    const settings = try login_type.Settings.init(id, secret, "https://a.example:8443/sso/cb?x=1", 0, 0);
    try testing.expectEqualStrings("/sso/cb", settings.callback_path);
    try testing.expectEqualStrings("https://a.example:8443", settings.origin);
    const plain = try login_type.Settings.init(id, secret, callback_url, 0, 0);
    try testing.expectEqualStrings("https://auth.example.org", plain.origin);
    // A browser's Origin leaves out the default port.
    const default_port = try login_type.Settings.init(id, secret, "https://a.example:443/sso/cb", 0, 0);
    try testing.expectEqualStrings("https://a.example", default_port.origin);
    try testing.expectEqualStrings("/sso/cb", default_port.callback_path);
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
    try testing.expect(!f.login.begin(3, .login, &request, &.{}, f.now));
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
        try testing.expect(tick < f.login.settings.timeout_ns / constants.tick_ns + ticks_max);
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
    try testing.expect(!f.login.begin(1, .callback, &request, &.{}, f.now));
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

/// The session cookie a login just set, as a request's Cookie line.
fn sessionCookie(f: *const Fixture, buffer: *[128]u8) ![]const u8 {
    const id = f.field("Set-Cookie: __Host-session=").?[0..session.id_len];
    return std.fmt.bufPrint(buffer, "Cookie: theme=dark; __Host-session={s}\r\n", .{id});
}

/// The answer's body: what follows its head.
fn body(f: *const Fixture) []const u8 {
    const text = f.answer();
    return text[std.mem.find(u8, text, "\r\n\r\n").? + 4 ..];
}

const logged_in_line = "<p>Logged in as <strong>" ++ world_type.character_name ++ "</strong>.</p>\n";
const logout_form = "<form method=\"post\" action=\"/logout\"><button type=\"submit\">Log out</button></form>\n";
const login_line = "<p><a href=\"/login\">Log in with EVE Online</a></p>\n";

test "login: the page offers the login button with no session, and names the character with one" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, "GET / HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expect(std.mem.find(u8, body(&f), login_line) != null);
    try testing.expect(std.mem.find(u8, body(&f), "Logged in") == null);
    try testing.expectEqualStrings("text/html; charset=utf-8", f.field("Content-Type: ").?);
    try testing.expectEqualStrings("no-store", f.field("Cache-Control: ").?);
    try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    try testing.expectEqual(http_response.Status.found, try f.logIn(1, "c"));
    var cookie: [128]u8 = undefined;
    const line = try sessionCookie(&f, &cookie);
    var buffer: [256]u8 = undefined;
    const page = try std.fmt.bufPrint(&buffer, "GET /?x=1 HTTP/1.1\r\nHost: a\r\n{s}\r\n", .{line});
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, page));
    try testing.expect(std.mem.find(u8, body(&f), logged_in_line ++ logout_form) != null);
    try testing.expect(std.mem.find(u8, body(&f), login_line) == null);
    try testing.expect(std.mem.endsWith(u8, body(&f), "</body>\n</html>\n"));
    try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    const length = f.field("Content-Length: ").?;
    var digits: [8]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&digits, "{d}", .{body(&f).len}), length);
    // A HEAD gets the same head, Content-Length included, and no body.
    const head = try std.fmt.bufPrint(&buffer, "HEAD / HTTP/1.1\r\nHost: a\r\n{s}\r\n", .{line});
    try testing.expectEqual(http_response.Status.ok, try f.ask(3, head));
    try testing.expectEqual(@as(usize, 0), body(&f).len);
    try testing.expectEqualStrings(length, f.field("Content-Length: ").?);
    try testing.expectEqual(@as(u64, 3), f.login.counts.pages);
    try testing.expectEqual(@as(u32, 0), f.login.activeCount());
}

test "login: the page escapes the stored name, and clears a cookie that names no session" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const id = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNO-_";
    const key = session.keyFor(id);
    const cookie = "\r\nCookie: __Host-session=" ++ id ++ "\r\n\r\n";
    f.world.put(&key, "7 A<b>&'\" x");
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, "GET / HTTP/1.1\r\nHost: a" ++ cookie));
    try testing.expect(std.mem.find(u8, body(&f), "<strong>A&lt;b&gt;&amp;&#39;&quot; x</strong>") != null);
    try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    // A stored value that can't be a session, a session Valkey doesn't hold, and a cookie
    // that can't name one: each is the page without a session, and the cookie goes.
    const stored_invalid = [_][]const u8{ "7", "7 ", "0 Ann", "7 Ann\x01" };
    for (stored_invalid) |value| {
        f.world.put(&key, value);
        try testing.expectEqual(http_response.Status.ok, try f.ask(0, "GET / HTTP/1.1\r\nHost: a" ++ cookie));
        try testing.expect(std.mem.find(u8, body(&f), login_line) != null);
        try testing.expectEqualStrings(session.clear_cookie, f.field("Set-Cookie: ").?);
    }
    const unknown = "\r\nCookie: __Host-session=" ++ "QQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQ" ++ "\r\n\r\n";
    const garbled = [_][]const u8{
        "GET / HTTP/1.1\r\nHost: a" ++ unknown,
        "GET / HTTP/1.1\r\nHost: a\r\nCookie: __Host-session=bad\r\n\r\n",
        "GET / HTTP/1.1\r\nHost: a\r\nCookie: __Host-session=" ++ id ++ "; __Host-session=" ++ id ++ "\r\n\r\n",
    };
    for (garbled) |text| {
        try testing.expectEqual(http_response.Status.ok, try f.ask(1, text));
        try testing.expect(std.mem.find(u8, body(&f), login_line) != null);
        try testing.expectEqualStrings(session.clear_cookie, f.field("Set-Cookie: ").?);
    }
}

test "login: logout needs the site's Origin, then deletes the session and clears its cookie" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.found, try f.logIn(0, "c"));
    const id = f.field("Set-Cookie: __Host-session=").?[0..session.id_len].*;
    var cookie: [128]u8 = undefined;
    const line = try sessionCookie(&f, &cookie);
    // No Origin, another site's, or the site's with a path: refused, the session kept.
    // The Origin is checked before the cookie: the last carries a garbled one too.
    const origins = [_][]const u8{
        "",
        "Origin: https://evil.example\r\n",
        "Origin: https://auth.example.org.evil.example\r\n",
        "Origin: https://auth.example.org/\r\n",
        "Origin: http://auth.example.org\r\n",
        "Origin: null\r\nCookie: __Host-session=bad\r\n",
    };
    for (origins) |origin| {
        var buffer: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "POST /logout HTTP/1.1\r\nHost: a\r\n{s}{s}Content-Length: 0\r\n\r\n", .{ origin, line });
        try testing.expectEqual(http_response.Status.forbidden, try f.ask(1, text));
        try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
        try testing.expect(f.world.valueOf(&session.keyFor(&id)) != null);
    }
    // The site's Origin, in any case: home, the cookie cleared, the session gone.
    var buffer: [256]u8 = undefined;
    const logout = try std.fmt.bufPrint(&buffer, "POST /logout HTTP/1.1\r\nHost: a\r\nOrigin: HTTPS://Auth.Example.org\r\n{s}Content-Length: 0\r\n\r\n", .{line});
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, logout));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqualStrings(session.clear_cookie, f.field("Set-Cookie: ").?);
    try testing.expectEqual(@as(?[]const u8, null), f.world.valueOf(&session.keyFor(&id)));
    const commands_before = f.world.commands;
    // Again, the session already gone; then with no cookie at all, which sends nothing.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, logout));
    try testing.expectEqual(commands_before + 1, f.world.commands);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, "POST /logout HTTP/1.1\r\nHost: a\r\nOrigin: https://auth.example.org\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings(session.clear_cookie, f.field("Set-Cookie: ").?);
    try testing.expectEqual(commands_before + 1, f.world.commands);
    try testing.expectEqual(@as(u64, origins.len + 3), f.login.counts.logouts);
    try testing.expectEqual(@as(u64, origins.len), f.login.counts.refused);
}

test "login: with Valkey down the page with a session and the logout are answered 503" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const cookie = "Cookie: __Host-session=" ++ "QQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQ" ++ "\r\n";
    f.world.valkey_down = true;
    f.world.crash();
    const texts = [_][]const u8{
        "GET / HTTP/1.1\r\nHost: a\r\n" ++ cookie ++ "\r\n",
        "POST /logout HTTP/1.1\r\nHost: a\r\nOrigin: https://auth.example.org\r\n" ++ cookie ++ "Content-Length: 0\r\n\r\n",
    };
    for (texts) |text| {
        var scan: http_request.HeadScan = .{};
        const request = try http_request.parse(text, &scan);
        try testing.expect(!f.login.begin(2, f.login.match(request.target).?, &request, &.{}, f.now));
        var tick: u32 = 0;
        while (f.step() & (1 << 2) == 0) : (tick += 1) try testing.expect(tick < 1_000);
        try testing.expectEqual(http_response.Status.service_unavailable, try f.take(2));
        // The session may still be there: its cookie stays.
        try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    }
    // With no session to look up, the page needs no Valkey.
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, "GET / HTTP/1.1\r\nHost: a\r\n\r\n"));
    f.world.valkey_down = false;
}

test "login: after the driver stops, only what needs Valkey is answered 503" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.login.stopDriver(f.now);
    const garbled = "Cookie: __Host-session=bad\r\n";
    const unknown = "Cookie: __Host-session=QQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQ\r\n";
    const origin = "Origin: https://auth.example.org\r\n";
    const cases = [_]struct { text: []const u8, status: http_response.Status, clears: ?[]const u8 }{
        .{ .text = "GET / HTTP/1.1\r\nHost: a\r\n\r\n", .status = .ok, .clears = null },
        .{ .text = "GET / HTTP/1.1\r\nHost: a\r\n" ++ garbled ++ "\r\n", .status = .ok, .clears = session.clear_cookie },
        .{ .text = "GET / HTTP/1.1\r\nHost: a\r\n" ++ unknown ++ "\r\n", .status = .service_unavailable, .clears = null },
        .{ .text = "POST /logout HTTP/1.1\r\nHost: a\r\n" ++ unknown ++ "Content-Length: 0\r\n\r\n", .status = .forbidden, .clears = null },
        .{ .text = "POST /logout HTTP/1.1\r\nHost: a\r\n" ++ origin ++ "Content-Length: 0\r\n\r\n", .status = .see_other, .clears = session.clear_cookie },
        .{ .text = "POST /logout HTTP/1.1\r\nHost: a\r\n" ++ origin ++ unknown ++ "Content-Length: 0\r\n\r\n", .status = .service_unavailable, .clears = null },
        .{ .text = "GET /sso/callback HTTP/1.1\r\nHost: a\r\n\r\n", .status = .bad_request, .clears = login_wait.clear_cookie },
    };
    for (cases) |case| {
        var scan: http_request.HeadScan = .{};
        const request = try http_request.parse(case.text, &scan);
        // Each is answered at once: nothing waits on a stopped driver.
        try testing.expect(f.login.begin(0, f.login.match(request.target).?, &request, &.{}, f.now));
        try testing.expectEqual(case.status, try f.take(0));
        if (case.clears) |cookie| {
            try testing.expectEqualStrings(cookie, f.field("Set-Cookie: ").?);
        } else {
            try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
        }
    }
}

test "login: a login over an existing session deletes it, leaving one session" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.found, try f.logIn(0, "c"));
    const old = f.field("Set-Cookie: __Host-session=").?[0..session.id_len].*;
    try testing.expect(f.world.valueOf(&session.keyFor(&old)) != null);
    const sessions_before = f.world.storeCount();
    try testing.expectEqual(http_response.Status.found, try f.logInWith(1, "c", "; __Host-session=" ++ old));
    const new = f.field("Set-Cookie: __Host-session=").?[0..session.id_len].*;
    try testing.expect(!std.mem.eql(u8, &old, &new));
    try testing.expectEqual(@as(?[]const u8, null), f.world.valueOf(&session.keyFor(&old)));
    try testing.expect(f.world.valueOf(&session.keyFor(&new)) != null);
    try testing.expectEqual(sessions_before, f.world.storeCount());
    // A cookie naming no session, or a garbled one, changes nothing: the login still works.
    const unknown = "QQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQ";
    try testing.expectEqual(http_response.Status.found, try f.logInWith(2, "c", "; __Host-session=" ++ unknown));
    try testing.expectEqual(http_response.Status.found, try f.logInWith(3, "c", "; __Host-session=bad"));
    try testing.expect(f.world.valueOf(&session.keyFor(&new)) != null);
    try testing.expectEqual(sessions_before + 2, f.world.storeCount());
    try testing.expectEqual(@as(u64, 4), f.login.counts.sessions);
}

/// A session ID no login drew, for a test to plant a session under.
const planted_id: session.Id = @splat('Q');

/// Plants a user in Postgres whose main is another character, "Ann Bee", and a session
/// naming them under `planted_id`. Returns the user's ID.
fn plantUser(f: *Fixture) !i64 {
    const ann: i64 = 90000001;
    const user = f.world.users.newUser(ann).?;
    try testing.expect(f.world.users.link(ann, user, "hashA", "Ann Bee"));
    var value: [32]u8 = undefined;
    f.world.put(&session.keyFor(&planted_id), try std.fmt.bufPrint(&value, "{d} Ann Bee", .{user}));
    return user;
}

test "login: a login over a user's session links the character as their alt, named for their main" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expectEqual(http_response.Status.found, try f.logInWith(0, "c", "; __Host-session=" ++ planted_id));
    const id = f.field("Set-Cookie: __Host-session=").?[0..session.id_len].*;
    var want: [32]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "{d} Ann Bee", .{user}), f.world.valueOf(&session.keyFor(&id)).?);
    try testing.expectEqual(user, f.world.users.characterRow(world_type.character_id).?.user);
    try testing.expectEqual(@as(i64, 90000001), f.world.users.userRow(user).?.main);
    // The old session is gone, and a later login with no session finds the same user.
    try testing.expectEqual(@as(?[]const u8, null), f.world.valueOf(&session.keyFor(&planted_id)));
    try testing.expectEqual(http_response.Status.found, try f.logIn(1, "c"));
    const again = f.field("Set-Cookie: __Host-session=").?[0..session.id_len].*;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "{d} Ann Bee", .{user}), f.world.valueOf(&session.keyFor(&again)).?);
}

test "login: a character another user holds is refused 400, and the session that was there stays" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    // The character is already its own user's.
    try testing.expectEqual(http_response.Status.found, try f.logIn(0, "c"));
    const user = try plantUser(&f);
    try testing.expect(user != 1);
    try testing.expectEqual(http_response.Status.bad_request, try f.logInWith(1, "c", "; __Host-session=" ++ planted_id));
    try testing.expect(std.mem.find(u8, f.answer(), "Set-Cookie: " ++ login_wait.clear_cookie ++ "\r\n") != null);
    try testing.expect(f.field("Set-Cookie: __Host-session=") == null);
    try testing.expect(f.world.valueOf(&session.keyFor(&planted_id)) != null);
    try testing.expectEqual(@as(i64, 1), f.world.users.characterRow(world_type.character_id).?.user);
    try testing.expectEqual(@as(u32, 1), f.world.users.countOf(user));
}

test "login: a character added to a user at the cap is refused 400, storing nothing, and the session stays" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.world.users.characters_per_user = 1;
    const user = try plantUser(&f);
    try testing.expectEqual(http_response.Status.bad_request, try f.logInWith(0, "c", "; __Host-session=" ++ planted_id));
    try testing.expect(f.field("Set-Cookie: __Host-session=") == null);
    try testing.expect(f.world.valueOf(&session.keyFor(&planted_id)) != null);
    try testing.expect(f.world.users.characterRow(world_type.character_id) == null);
    try testing.expectEqual(@as(u32, 0), f.world.users.tokenCount());
    try testing.expectEqual(@as(u32, 1), f.world.users.countOf(user));
    // One more place, and the same login links it.
    f.world.users.characters_per_user = 2;
    try testing.expectEqual(http_response.Status.found, try f.logInWith(1, "c", "; __Host-session=" ++ planted_id));
    try testing.expectEqual(user, f.world.users.characterRow(world_type.character_id).?.user);
}

test "login: a session value that names no user links the character to a user of its own" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.world.put(&session.keyFor(&planted_id), "garbled");
    try testing.expectEqual(http_response.Status.found, try f.logInWith(0, "c", "; __Host-session=" ++ planted_id));
    try testing.expectEqual(@as(i64, 1), f.world.users.characterRow(world_type.character_id).?.user);
    try testing.expectEqual(@as(?[]const u8, null), f.world.valueOf(&session.keyFor(&planted_id)));
}

test "login: with Postgres down, or its driver stopping, the callback is answered 503 and its login is spent" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.world.postgres_down = true;
    f.world.restartPostgres();
    try testing.expectEqual(http_response.Status.service_unavailable, try f.logIn(0, "c"));
    try testing.expect(std.mem.find(u8, f.answer(), "Set-Cookie: " ++ login_wait.clear_cookie ++ "\r\n") != null);
    try testing.expect(f.field("Set-Cookie: __Host-session=") == null);
    try testing.expect(f.world.users.characterRow(world_type.character_id) == null);
    // Back up: the next login links.
    f.world.postgres_down = false;
    var tick: u32 = 0;
    while (tick < constants.postgres_retry_wait_ns / constants.tick_ns + ticks_max) : (tick += 1) _ = f.step();
    try testing.expectEqual(http_response.Status.found, try f.logIn(1, "c"));
    try testing.expectEqual(@as(i64, 1), f.world.users.characterRow(world_type.character_id).?.user);
    // Stopping: a callback that reaches its link is answered 503 at once.
    f.storage.stop(f.now);
    try testing.expectEqual(http_response.Status.service_unavailable, try f.logIn(2, "c"));
    try testing.expect(f.field("Set-Cookie: __Host-session=") == null);
}

test "login: a wait abandoned while its link is out drops the job's end, and the slot is used again" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.found, try f.ask(0, "GET /login HTTP/1.1\r\nHost: a\r\n\r\n"));
    const state = f.field("Set-Cookie: __Host-login=").?[0..login_wait.token_len].*;
    var buffer: [512]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "GET /sso/callback?code=c&state={s} HTTP/1.1\r\nHost: a\r\n" ++
        "Cookie: __Host-login={s}\r\n\r\n", .{ &state, &state });
    var scan: http_request.HeadScan = .{};
    const request = try http_request.parse(text, &scan);
    try testing.expect(!f.login.begin(1, .callback, &request, &.{}, f.now));
    var tick: u32 = 0;
    while (f.login.waits[1].step != .linking) : (tick += 1) {
        try testing.expect(tick < ticks_max);
        try testing.expectEqual(@as(u32, 0), f.step());
    }
    f.login.abandon(1);
    const stale_before = f.login.counts.stale;
    tick = 0;
    while (f.login.links[0].tag != null) : (tick += 1) {
        try testing.expect(tick < ticks_max);
        try testing.expectEqual(@as(u32, 0), f.step());
    }
    try testing.expectEqual(stale_before + 1, f.login.counts.stale);
    // The job ran to its end: the character is linked, though no session was made.
    try testing.expectEqual(@as(i64, 1), f.world.users.characterRow(world_type.character_id).?.user);
    try testing.expectEqual(@as(u64, 0), f.login.counts.sessions);
    // The entry and the slot start afresh: the next login links and logs in as that user.
    try testing.expectEqual(http_response.Status.found, try f.logIn(1, "c"));
    const id = f.field("Set-Cookie: __Host-session=").?[0..session.id_len].*;
    try testing.expectEqualStrings("1 " ++ world_type.character_name, f.world.valueOf(&session.keyFor(&id)).?);
}

/// The planted session's Cookie line, and a request for `target` carrying it.
const planted_cookie = "Cookie: __Host-session=" ++ planted_id ++ "\r\n";

/// The form that sets a character's label, showing the label it has (escaped).
fn labelForm(comptime id: []const u8, comptime label: []const u8) []const u8 {
    return comptime " <form method=\"post\" action=\"/characters/label\"><input type=\"hidden\" name=\"character\" " ++
        "value=\"" ++ id ++ "\"><input name=\"label\" aria-label=\"Account label\" value=\"" ++ label ++
        "\"> <button type=\"submit\">Set label</button></form>";
}

/// An alt's row on the characters page, with the buttons that make it the main and remove
/// it, and its label's form.
fn altRowLabelled(comptime name: []const u8, comptime id: []const u8, comptime label: []const u8) []const u8 {
    return comptime "<li>" ++ name ++ " <form method=\"post\" action=\"/characters/main\">" ++
        "<button type=\"submit\" name=\"character\" value=\"" ++ id ++ "\">Make main</button></form>" ++
        " <form method=\"post\" action=\"/characters/remove\"><label><input type=\"checkbox\" name=\"confirm\" " ++
        "value=\"yes\" required> Confirm</label> <button type=\"submit\" name=\"character\" value=\"" ++ id ++
        "\">Remove</button></form>" ++ labelForm(id, label) ++ "</li>\n";
}

/// An alt's row with no label.
fn altRow(comptime name: []const u8, comptime id: []const u8) []const u8 {
    return altRowLabelled(name, id, "");
}

/// The main's row, with its label's form.
fn mainRow(comptime name: []const u8, comptime id: []const u8, comptime label: []const u8) []const u8 {
    return comptime "<li><strong>" ++ name ++ "</strong> (main)" ++ labelForm(id, label) ++ "</li>\n";
}

fn listsFree(f: *const Fixture) bool {
    for (f.login.lists) |*listing| if (!listing.free()) return false;
    return true;
}

test "login: the characters page lists the user's characters, the main first, either way" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000002, user, "hashZ", "Zed <b>"));
    try testing.expect(f.world.users.link(90000003, user, "hashB", "Bob Cee"));
    try testing.expect(f.world.users.link(90000004, user + 1, "hashO", "Abe Other"));
    const ascending = comptime "<ul>\n" ++ mainRow("Ann Bee", "90000001", "") ++ altRow("Bob Cee", "90000003") ++
        altRow("Zed &lt;b&gt;", "90000002") ++ "</ul>\n";
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, "GET /characters HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expect(std.mem.find(u8, body(&f), ascending) != null);
    try testing.expect(std.mem.find(u8, body(&f), "<a href=\"/characters?sort=desc\">Sort Z to A</a>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<a href=\"/login\">Add a character</a>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "Abe Other") == null);
    try testing.expect(std.mem.endsWith(u8, body(&f), "</body>\n</html>\n"));
    try testing.expectEqualStrings("text/html; charset=utf-8", f.field("Content-Type: ").?);
    try testing.expectEqualStrings("no-store", f.field("Cache-Control: ").?);
    try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    const length = f.field("Content-Length: ").?;
    var digits: [8]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&digits, "{d}", .{body(&f).len}), length);
    var copy: [8]u8 = undefined;
    @memcpy(copy[0..length.len], length);
    const kept = copy[0..length.len];

    const descending = comptime "<ul>\n" ++ mainRow("Ann Bee", "90000001", "") ++ altRow("Zed &lt;b&gt;", "90000002") ++
        altRow("Bob Cee", "90000003") ++ "</ul>\n";
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, "GET /characters?sort=desc HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expect(std.mem.find(u8, body(&f), descending) != null);
    try testing.expect(std.mem.find(u8, body(&f), "<a href=\"/characters\">Sort A to Z</a>") != null);
    // Any other sort, or one named twice, is A to Z.
    const others = [_][]const u8{
        "GET /characters?sort=DESC HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n",
        "GET /characters?sort=desc&sort=desc HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n",
        "GET /characters?sort= HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n",
    };
    for (others) |text| {
        try testing.expectEqual(http_response.Status.ok, try f.ask(2, text));
        try testing.expect(std.mem.find(u8, body(&f), ascending) != null);
    }
    // A HEAD gets the same head, Content-Length included, and no body.
    try testing.expectEqual(http_response.Status.ok, try f.ask(3, "HEAD /characters HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expectEqual(@as(usize, 0), body(&f).len);
    try testing.expectEqualStrings(kept, f.field("Content-Length: ").?);
    try testing.expectEqual(@as(u64, 6), f.login.counts.characters);
    try testing.expectEqual(@as(u32, 0), f.login.activeCount());
    try testing.expect(listsFree(&f));
}

test "login: the home page links the characters page, which lists a new user's one character" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.found, try f.logIn(0, "c"));
    var cookie: [128]u8 = undefined;
    const line = try sessionCookie(&f, &cookie);
    var buffer: [256]u8 = undefined;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try std.fmt.bufPrint(&buffer, "GET / HTTP/1.1\r\nHost: a\r\n{s}\r\n", .{line})));
    try testing.expect(std.mem.find(u8, body(&f), logout_form ++ "<p><a href=\"/characters\">Your characters</a></p>\n" ++
        "<p><a href=\"/account\">Your account: timezone and when you play</a></p>\n") != null);
    const page = try std.fmt.bufPrint(&buffer, "GET /characters HTTP/1.1\r\nHost: a\r\n{s}\r\n", .{line});
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, page));
    try testing.expect(std.mem.find(u8, body(&f), comptime "<ul>\n" ++ mainRow(world_type.character_name, std.fmt.comptimePrint("{d}", .{world_type.character_id}), "") ++ "</ul>\n") != null);
}

test "login: the characters page with no session goes home, clearing a cookie that names none" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /characters HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    try testing.expectEqualStrings("no-store", f.field("Cache-Control: ").?);
    const garbled = [_][]const u8{
        // Valkey holds no such session.
        "GET /characters HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n",
        "GET /characters HTTP/1.1\r\nHost: a\r\nCookie: __Host-session=bad\r\n\r\n",
        "GET /characters HTTP/1.1\r\nHost: a\r\nCookie: __Host-session=" ++ planted_id ++ "; __Host-session=" ++ planted_id ++ "\r\n\r\n",
    };
    for (garbled) |text| {
        try testing.expectEqual(http_response.Status.see_other, try f.ask(1, text));
        try testing.expectEqualStrings("/", f.field("Location: ").?);
        try testing.expectEqualStrings(session.clear_cookie, f.field("Set-Cookie: ").?);
    }
    // A stored value that can't be a session is the same.
    f.world.put(&session.keyFor(&planted_id), "0 Ann");
    try testing.expectEqual(http_response.Status.see_other, try f.ask(2, garbled[0]));
    try testing.expectEqualStrings(session.clear_cookie, f.field("Set-Cookie: ").?);
    // Only GET and HEAD.
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, "POST /characters HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
    try testing.expect(listsFree(&f));
}

test "login: a session whose user has no characters gets the page saying so" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.world.put(&session.keyFor(&planted_id), "5 Ann Bee");
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, "GET /characters HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expect(std.mem.find(u8, body(&f), "<p>No characters yet.</p>\n") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<ul>") == null);
}

test "login: with Postgres refusing, down or stopping, the characters page is answered 503" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    const text = "GET /characters HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n";
    f.world.users.refuse_list = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, text));
    try testing.expect(listsFree(&f));
    // The connection stayed: the next page is read on it.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, text));
    f.world.postgres_down = true;
    f.world.restartPostgres();
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(1, text));
    try testing.expect(listsFree(&f));
    f.world.postgres_down = false;
    f.storage.stop(f.now);
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(2, text));
    try testing.expect(listsFree(&f));
}

test "login: a characters wait abandoned with its list out or held frees the list" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    var scan: http_request.HeadScan = .{};
    const request = try http_request.parse("GET /characters HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n", &scan);
    // Abandoned while its job is out: the job's end is dropped, and the list is free.
    try testing.expect(!f.login.begin(0, .characters, &request, &.{}, f.now));
    var tick: u32 = 0;
    while (f.login.waits[0].step != .listing) : (tick += 1) {
        try testing.expect(tick < ticks_max);
        try testing.expectEqual(@as(u32, 0), f.step());
    }
    f.login.abandon(0);
    const stale_before = f.login.counts.stale;
    tick = 0;
    while (!listsFree(&f)) : (tick += 1) {
        try testing.expect(tick < ticks_max);
        try testing.expectEqual(@as(u32, 0), f.step());
    }
    try testing.expectEqual(stale_before + 1, f.login.counts.stale);
    // Abandoned once answered, before its page was written: the wait held the list.
    try testing.expect(!f.login.begin(1, .characters, &request, &.{}, f.now));
    tick = 0;
    while (f.step() & 0b10 == 0) : (tick += 1) try testing.expect(tick < ticks_max);
    try testing.expect(!listsFree(&f));
    try testing.expectEqual(login_type.Answer.characters_page, f.login.waits[1].answer);
    f.login.abandon(1);
    try testing.expect(listsFree(&f));
}

test "login: every list in use answers the characters page 503 at once" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    for (f.login.lists) |*listing| listing.owned = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, "GET /characters HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    for (f.login.lists) |*listing| listing.owned = false;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, "GET /characters HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
}

test "login: a characters wait that times out with its list out frees the list when the job ends" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    var scan: http_request.HeadScan = .{};
    const request = try http_request.parse("GET /characters HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n", &scan);
    try testing.expect(!f.login.begin(0, .characters, &request, &.{}, f.now));
    var tick: u32 = 0;
    while (f.login.waits[0].step != .listing) : (tick += 1) {
        try testing.expect(tick < ticks_max);
        try testing.expectEqual(@as(u32, 0), f.step());
    }
    // The job is out: its wait runs out of time first.
    f.login.waits[0].deadline = f.now;
    const timed_out = f.login.counts.timed_out;
    tick = 0;
    while (f.step() & 1 == 0) : (tick += 1) try testing.expect(tick < ticks_max);
    try testing.expectEqual(timed_out + 1, f.login.counts.timed_out);
    try testing.expectEqual(http_response.Status.service_unavailable, try f.take(0));
    tick = 0;
    while (!listsFree(&f)) : (tick += 1) {
        try testing.expect(tick < ticks_max);
        try testing.expectEqual(@as(u32, 0), f.step());
    }
    // Nothing of the user's list is left in the slot for the next user.
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, std.mem.asBytes(&f.login.lists[0].job), "Ann Bee"));
}

test "login: a stored name that can't be EVE's answers the characters page 503, and frees the list" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000002, user, "hashB", " Bad"));
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, "GET /characters HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expect(listsFree(&f));
    // Mended, the page reads again on a new connection.
    f.world.users.characterRow(90000002).?.name[0] = 'B';
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, "GET /characters HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expect(std.mem.find(u8, body(&f), altRow("BBad", "90000002")) != null);
}

/// The character's stored token row, opened with the fixture's keys.
fn openStored(f: *Fixture, plain: *tokens.Plain) !*stand_in.Users.Token {
    const row = f.world.users.tokenRow(world_type.character_id) orelse return error.TestUnexpectedResult;
    const stored: tokens.Stored = .{
        .version = @intCast(row.version),
        .key_id = @intCast(row.key_id),
        .nonce = &row.nonce,
        .tag = &row.tag,
        .ciphertext = row.ciphertextSlice(),
    };
    try tokens.seal.open(&f.token_keys, stored, .esi_refresh, world_type.character_id, plain);
    return row;
}

test "login: a login stores its refresh token sealed, one row per character, replaced by the next" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.found, try f.logIn(0, "c"));
    var plain: tokens.Plain = .{};
    defer plain.wipe();
    var row = try openStored(&f, &plain);
    try testing.expectEqualStrings("abc", plain.slice());
    try testing.expectEqual(@as(u32, 1), row.stores);
    try testing.expectEqual(@as(i16, f.token_keys.current()), row.key_id);
    // The row holds the token sealed, never in the clear.
    try testing.expect(std.mem.find(u8, row.ciphertextSlice(), "abc") == null);
    const first_nonce = row.nonce;
    plain.wipe();
    try testing.expectEqual(http_response.Status.found, try f.logIn(1, "c"));
    row = try openStored(&f, &plain);
    try testing.expectEqualStrings("abc", plain.slice());
    try testing.expectEqual(@as(u32, 2), row.stores);
    try testing.expectEqual(@as(u32, 1), f.world.users.tokenCount());
    try testing.expect(!std.mem.eql(u8, &first_nonce, &row.nonce));
    try testing.expect(f.exchangesWiped());
}

// The reply's parsing is pinned by sso/token_endpoint.zig's tokenFields test; this one shows each such
// reply ends the login before it links.
test "login: a reply without one refresh token is answered 503, linking and storing nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const replies = [_]world_type.ExchangeReply{ .no_refresh, .refresh_twice, .refresh_empty };
    for (replies, 0..) |exchange_reply, index| {
        f.pool.exchange_reply = exchange_reply;
        try testing.expectEqual(http_response.Status.service_unavailable, try f.logIn(@intCast(index), "c"));
        try testing.expect(f.field("Set-Cookie: __Host-session=") == null);
    }
    try testing.expect(f.world.users.characterRow(world_type.character_id) == null);
    try testing.expectEqual(@as(u32, 0), f.world.users.tokenCount());
    try testing.expectEqual(@as(u64, 0), f.login.counts.sessions);
    try testing.expect(f.exchangesWiped());
}

test "login: a store Postgres refuses is answered 503 and starts no session" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.world.users.token_refusal = "53100";
    try testing.expectEqual(http_response.Status.service_unavailable, try f.logIn(0, "c"));
    try testing.expect(f.field("Set-Cookie: __Host-session=") == null);
    try testing.expectEqual(@as(u64, 0), f.login.counts.sessions);
    try testing.expectEqual(@as(u32, 0), f.world.users.tokenCount());
    // The link stood; the retry finds it, stores the token and starts the session.
    try testing.expect(f.world.users.characterRow(world_type.character_id) != null);
    f.world.users.token_refusal = null;
    try testing.expectEqual(http_response.Status.found, try f.logIn(1, "c"));
    try testing.expectEqual(@as(u32, 1), f.world.users.tokenCount());
    try testing.expectEqual(@as(u64, 1), f.login.counts.sessions);
}

test "login: a seal that can't draw its nonce is answered 503, linking nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.found, try f.ask(0, "GET /login HTTP/1.1\r\nHost: a\r\n\r\n"));
    const state = f.field("Set-Cookie: __Host-login=").?[0..login_wait.token_len].*;
    var buffer: [512]u8 = undefined;
    const callback = try std.fmt.bufPrint(&buffer, "GET /sso/callback?code=c&state={s} HTTP/1.1\r\nHost: a\r\n" ++
        "Cookie: __Host-login={s}\r\n\r\n", .{ &state, &state });
    f.world.random_down = true;
    const exchanges = f.pool.exchanges;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, callback));
    f.world.random_down = false;
    // The login was claimed and its exchange made: the seal is what failed.
    try testing.expectEqual(exchanges + 1, f.pool.exchanges);
    try testing.expect(std.mem.find(u8, f.answer(), "Set-Cookie: " ++ login_wait.clear_cookie ++ "\r\n") != null);
    try testing.expect(f.world.users.characterRow(world_type.character_id) == null);
    try testing.expectEqual(@as(u32, 0), f.world.users.tokenCount());
    try testing.expect(f.exchangesWiped());
}

fn choicesFree(f: *const Fixture) bool {
    for (f.login.choices) |choice| if (choice.tag != null) return false;
    return true;
}

/// A choice of main as the characters page's button posts it, with `origin` and `cookie`
/// lines (or empty) and `form` as its body.
fn chooseText(buffer: *[512]u8, origin: []const u8, cookie: []const u8, form: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "POST /characters/main HTTP/1.1\r\nHost: a\r\n{s}{s}" ++
        "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}", .{ origin, cookie, form.len, form });
}

const site_origin = "Origin: https://auth.example.org\r\n";

test "login: choosing a main makes it the user's main, renames the session, and shows at once" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000002, user, "hashB", "Bob Cee"));
    var buffer: [512]u8 = undefined;
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, try chooseText(&buffer, site_origin, planted_cookie, "character=90000002")));
    try testing.expectEqualStrings("/characters", f.field("Location: ").?);
    try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    try testing.expectEqualStrings("no-store", f.field("Cache-Control: ").?);
    try testing.expectEqual(@as(i64, 90000002), f.world.users.userRow(user).?.main);
    var want: [32]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "{d} Bob Cee", .{user}), f.world.valueOf(&session.keyFor(&planted_id)).?);
    // The home page and the characters page both show the new main.
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, "GET / HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expect(std.mem.find(u8, body(&f), "Logged in as <strong>Bob Cee</strong>") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, "GET /characters HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    const rows = comptime "<ul>\n" ++ mainRow("Bob Cee", "90000002", "") ++ altRow("Ann Bee", "90000001") ++ "</ul>\n";
    try testing.expect(std.mem.find(u8, body(&f), rows) != null);
    // Choosing the main it already is changes nothing, and still answers 303.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try chooseText(&buffer, site_origin, planted_cookie, "x=1&character=90000002")));
    try testing.expectEqual(@as(i64, 90000002), f.world.users.userRow(user).?.main);
    try testing.expectEqual(@as(u64, 2), f.login.counts.choices);
    try testing.expectEqual(@as(u32, 0), f.login.activeCount());
    try testing.expect(choicesFree(&f));
}

test "login: a choice of main from another site, or naming no character of the user's, changes nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    const other = f.world.users.newUser(90000004).?;
    try testing.expect(f.world.users.link(90000004, other, "hashO", "Abe Other"));
    var buffer: [512]u8 = undefined;
    const value_before = "Ann Bee";
    // No Origin, or another site's: 403, before the body or the cookie is read.
    for ([_][]const u8{ "", "Origin: https://evil.example\r\n" }) |origin| {
        try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, try chooseText(&buffer, origin, "Cookie: __Host-session=bad\r\n", "x")));
    }
    // A body that names no character as an ID: 400, before the cookie is read.
    const forms = [_][]const u8{ "", "character=", "character=0", "character=abc", "character=-1", "character=1&character=2", "character=%31", "x=1" };
    for (forms) |form| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try chooseText(&buffer, site_origin, "Cookie: __Host-session=bad\r\n", form)));
        try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    }
    // Another user's character, or one nobody holds: 400, the main and the session kept.
    for ([_][]const u8{ "character=90000004", "character=90000009" }) |form| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(2, try chooseText(&buffer, site_origin, planted_cookie, form)));
        try testing.expectEqual(@as(i64, 90000001), f.world.users.userRow(user).?.main);
        try testing.expectEqual(@as(i64, 90000004), f.world.users.userRow(other).?.main);
        try testing.expect(std.mem.endsWith(u8, f.world.valueOf(&session.keyFor(&planted_id)).?, value_before));
    }
    // No session: home; a garbled cookie goes too.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try chooseText(&buffer, site_origin, "", "character=90000001")));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try chooseText(&buffer, site_origin, "Cookie: __Host-session=bad\r\n", "character=90000001")));
    try testing.expectEqualStrings(session.clear_cookie, f.field("Set-Cookie: ").?);
    // Only POST.
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, "GET /characters/main HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("POST", f.field("Allow: ").?);
    try testing.expect(choicesFree(&f));
}

test "login: with Postgres refusing, down or stopping, a choice of main is answered 503" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000002, user, "hashB", "Bob Cee"));
    var buffer: [512]u8 = undefined;
    const text = try chooseText(&buffer, site_origin, planted_cookie, "character=90000002");
    f.world.users.refuse_choose = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, text));
    try testing.expectEqual(@as(i64, 90000001), f.world.users.userRow(user).?.main);
    try testing.expect(choicesFree(&f));
    f.world.postgres_down = true;
    f.world.restartPostgres();
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(1, text));
    try testing.expect(choicesFree(&f));
    f.world.postgres_down = false;
    f.storage.stop(f.now);
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(2, text));
    try testing.expect(choicesFree(&f));
    try testing.expect(std.mem.endsWith(u8, f.world.valueOf(&session.keyFor(&planted_id)).?, " Ann Bee"));
}

test "login: a session that ends while its choice runs stays ended, and the browser goes home" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000002, user, "hashB", "Bob Cee"));
    var buffer: [512]u8 = undefined;
    const text = try chooseText(&buffer, site_origin, planted_cookie, "character=90000002");
    var scan: http_request.HeadScan = .{};
    const request = try http_request.parse(text, &scan);
    try testing.expect(!f.login.begin(0, .choose_main, &request, text[request.head_len..], f.now));
    var tick: u32 = 0;
    while (f.login.waits[0].step != .choosing) : (tick += 1) {
        try testing.expect(tick < 1_000);
        try testing.expectEqual(@as(u32, 0), f.step());
    }
    // The session expires, or logs out elsewhere, before the rename.
    f.world.remove(&session.keyFor(&planted_id));
    while (f.step() & 1 == 0) : (tick += 1) try testing.expect(tick < 2_000);
    try testing.expectEqual(http_response.Status.see_other, try f.take(0));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqualStrings(session.clear_cookie, f.field("Set-Cookie: ").?);
    // The main changed, but no session came back from the rename.
    try testing.expectEqual(@as(i64, 90000002), f.world.users.userRow(user).?.main);
    try testing.expectEqual(@as(?[]const u8, null), f.world.valueOf(&session.keyFor(&planted_id)));
}

test "login: a choice abandoned while its job is out drops the job's end, and the slot is used again" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000002, user, "hashB", "Bob Cee"));
    var buffer: [512]u8 = undefined;
    const text = try chooseText(&buffer, site_origin, planted_cookie, "character=90000002");
    var scan: http_request.HeadScan = .{};
    const request = try http_request.parse(text, &scan);
    try testing.expect(!f.login.begin(0, .choose_main, &request, text[request.head_len..], f.now));
    var tick: u32 = 0;
    while (f.login.waits[0].step != .choosing) : (tick += 1) {
        try testing.expect(tick < 1_000);
        _ = f.step();
    }
    const stale_before = f.login.counts.stale;
    f.login.abandon(0);
    while (!choicesFree(&f)) : (tick += 1) {
        try testing.expect(tick < 2_000);
        try testing.expectEqual(@as(u32, 0), f.step());
    }
    try testing.expectEqual(stale_before + 1, f.login.counts.stale);
    // The main is made, but the session keeps the old name until it ends: no rename
    // follows a dropped end (the module's doc names this gap).
    try testing.expectEqual(@as(i64, 90000002), f.world.users.userRow(user).?.main);
    try testing.expect(std.mem.endsWith(u8, f.world.valueOf(&session.keyFor(&planted_id)).?, " Ann Bee"));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, text));
}

test "login: every choice in use answers a choice of main 503, changing nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000002, user, "hashB", "Bob Cee"));
    var buffer: [512]u8 = undefined;
    const text = try chooseText(&buffer, site_origin, planted_cookie, "character=90000002");
    // Tags no job of this login's carries: index 0's turn 0 is never drawn.
    for (f.login.choices) |*choice| choice.tag = 0;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, text));
    try testing.expectEqual(@as(i64, 90000001), f.world.users.userRow(user).?.main);
    for (f.login.choices) |*choice| choice.tag = null;
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, text));
    try testing.expectEqual(@as(i64, 90000002), f.world.users.userRow(user).?.main);
}

test "login: a choice that times out with its job out frees the slot when the job ends" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000002, user, "hashB", "Bob Cee"));
    var buffer: [512]u8 = undefined;
    const text = try chooseText(&buffer, site_origin, planted_cookie, "character=90000002");
    var scan: http_request.HeadScan = .{};
    const request = try http_request.parse(text, &scan);
    try testing.expect(!f.login.begin(0, .choose_main, &request, text[request.head_len..], f.now));
    var tick: u32 = 0;
    while (f.login.waits[0].step != .choosing) : (tick += 1) {
        try testing.expect(tick < 1_000);
        try testing.expectEqual(@as(u32, 0), f.step());
    }
    // Its time runs out while the job is out: 503 on the next tick, the slot still held.
    f.login.waits[0].deadline = f.now;
    const stale_before = f.login.counts.stale;
    try testing.expectEqual(@as(u32, 1), f.step() & 1);
    try testing.expectEqual(http_response.Status.service_unavailable, try f.take(0));
    try testing.expectEqual(@as(u64, 1), f.login.counts.timed_out);
    while (!choicesFree(&f)) : (tick += 1) {
        try testing.expect(tick < 2_000);
        try testing.expectEqual(@as(u32, 0), f.step());
    }
    try testing.expectEqual(stale_before + 1, f.login.counts.stale);
}

/// A removal as the characters page's button posts it, with `origin` and `cookie` lines (or
/// empty) and `form` as its body.
fn removeText(buffer: *[512]u8, origin: []const u8, cookie: []const u8, form: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "POST /characters/remove HTTP/1.1\r\nHost: a\r\n{s}{s}" ++
        "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}", .{ origin, cookie, form.len, form });
}

test "login: removing a confirmed alt takes it and its token, and the page shows it gone" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000002, user, "hashB", "Bob Cee"));
    f.world.users.plantToken(90000002);
    var buffer: [512]u8 = undefined;
    const form = "confirm=yes&character=90000002";
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, try removeText(&buffer, site_origin, planted_cookie, form)));
    try testing.expectEqualStrings("/characters", f.field("Location: ").?);
    try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    try testing.expectEqualStrings("no-store", f.field("Cache-Control: ").?);
    try testing.expect(f.world.users.characterRow(90000002) == null);
    try testing.expectEqual(@as(u32, 0), f.world.users.tokenCount());
    try testing.expectEqual(@as(i64, 90000001), f.world.users.userRow(user).?.main);
    // The session still names the main: a removal renames nothing.
    try testing.expect(std.mem.endsWith(u8, f.world.valueOf(&session.keyFor(&planted_id)).?, " Ann Bee"));
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, "GET /characters HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expect(std.mem.find(u8, body(&f), comptime "<ul>\n" ++ mainRow("Ann Bee", "90000001", "") ++ "</ul>\n") != null);
    // The same removal again finds nothing to remove: 400.
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(2, try removeText(&buffer, site_origin, planted_cookie, "character=90000002&confirm=yes")));
    try testing.expectEqual(@as(u64, 2), f.login.counts.removals);
    try testing.expectEqual(@as(u64, 0), f.login.counts.choices);
    try testing.expectEqual(@as(u32, 0), f.login.activeCount());
    try testing.expect(choicesFree(&f));
}

test "login: a removal from another site, unconfirmed, of the main, or of no character of the user's changes nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000002, user, "hashB", "Bob Cee"));
    const other = f.world.users.newUser(90000004).?;
    try testing.expect(f.world.users.link(90000004, other, "hashO", "Abe Other"));
    var buffer: [512]u8 = undefined;
    // No Origin, or another site's: 403, before the body or the cookie is read.
    for ([_][]const u8{ "", "Origin: https://evil.example\r\n" }) |origin| {
        try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, try removeText(&buffer, origin, planted_cookie, "confirm=yes&character=90000002")));
        // The Origin is checked before the body: a bad body from another site is 403 too.
        try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, try removeText(&buffer, origin, planted_cookie, "x")));
    }
    // No character ID, or no confirmation: 400, before the cookie is read.
    const forms = [_][]const u8{
        "",                            "confirm=yes",                                "character=90000002",
        "character=90000002&confirm=", "character=90000002&confirm=no",              "character=90000002&confirm=YES",
        "character=0&confirm=yes",     "character=90000002&confirm=yes&confirm=yes", "character=x&confirm=yes",
    };
    for (forms) |form| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try removeText(&buffer, site_origin, "Cookie: __Host-session=bad\r\n", form)));
        try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    }
    // The main, another user's character, or one nobody holds: 400 after the job.
    for ([_][]const u8{ "confirm=yes&character=90000001", "confirm=yes&character=90000004", "confirm=yes&character=90000009" }) |form| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(2, try removeText(&buffer, site_origin, planted_cookie, form)));
    }
    try testing.expectEqual(@as(u32, 2), f.world.users.countOf(user));
    try testing.expectEqual(@as(u32, 1), f.world.users.countOf(other));
    try testing.expectEqual(@as(i64, 90000001), f.world.users.userRow(user).?.main);
    try testing.expectEqual(@as(u64, 4 + forms.len + 3), f.login.counts.removals);
    // No session: home; a garbled cookie goes too.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try removeText(&buffer, site_origin, "", "confirm=yes&character=90000002")));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try removeText(&buffer, site_origin, "Cookie: __Host-session=bad\r\n", "confirm=yes&character=90000002")));
    try testing.expectEqualStrings(session.clear_cookie, f.field("Set-Cookie: ").?);
    try testing.expectEqual(@as(u32, 2), f.world.users.countOf(user));
    // Only POST.
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, "GET /characters/remove HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("POST", f.field("Allow: ").?);
    try testing.expect(choicesFree(&f));
}

test "login: with Postgres refusing a removal, it is answered 503 and the character stays" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000002, user, "hashB", "Bob Cee"));
    var buffer: [512]u8 = undefined;
    const text = try removeText(&buffer, site_origin, planted_cookie, "confirm=yes&character=90000002");
    f.world.users.refuse_remove = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, text));
    try testing.expectEqual(@as(u32, 2), f.world.users.countOf(user));
    try testing.expect(choicesFree(&f));
    // The retry works.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, text));
    try testing.expectEqual(@as(u32, 1), f.world.users.countOf(user));
}

/// A label as the characters page's form posts it, with `origin` and `cookie` lines (or
/// empty) and `form` as its body.
fn labelText(buffer: *[512]u8, origin: []const u8, cookie: []const u8, form: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "POST /characters/label HTTP/1.1\r\nHost: a\r\n{s}{s}" ++
        "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}", .{ origin, cookie, form.len, form });
}

test "login: labelling characters groups the page by label, and an empty label clears one" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000002, user, "hashB", "Bob Cee"));
    try testing.expect(f.world.users.link(90000003, user, "hashC", "Cid Dee"));
    try testing.expect(f.world.users.link(90000004, user, "hashD", "Dan Eff"));
    var buffer: [512]u8 = undefined;
    // Decoded, trimmed and escaped on the page; the main takes one too.
    const forms = [_][]const u8{
        "character=90000003&label=+Account+%3C2%3E+",
        "label=Account+1&character=90000004",
        "character=90000001&label=Account+1",
    };
    for (forms) |form| {
        try testing.expectEqual(http_response.Status.see_other, try f.ask(0, try labelText(&buffer, site_origin, planted_cookie, form)));
        try testing.expectEqualStrings("/characters", f.field("Location: ").?);
        try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    }
    try testing.expectEqualStrings("Account <2>", f.world.users.characterRow(90000003).?.labelSlice().?);
    // A label renames nothing: the session still names the main.
    try testing.expect(std.mem.endsWith(u8, f.world.valueOf(&session.keyFor(&planted_id)).?, " Ann Bee"));
    const grouped = comptime "<ul>\n" ++ mainRow("Ann Bee", "90000001", "Account 1") ++
        "<li><h2>Account 1</h2></li>\n" ++ altRowLabelled("Dan Eff", "90000004", "Account 1") ++
        "<li><h2>Account &lt;2&gt;</h2></li>\n" ++ altRowLabelled("Cid Dee", "90000003", "Account &lt;2&gt;") ++
        "<li><h2>No label</h2></li>\n" ++ altRow("Bob Cee", "90000002") ++ "</ul>\n";
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, "GET /characters HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expect(std.mem.find(u8, body(&f), grouped) != null);
    // An empty label, or only spaces, clears it; with no labels left after the main, no headings.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(2, try labelText(&buffer, site_origin, planted_cookie, "character=90000003&label=")));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(2, try labelText(&buffer, site_origin, planted_cookie, "character=90000004&label=++")));
    try testing.expect(f.world.users.characterRow(90000003).?.labelSlice() == null);
    try testing.expect(f.world.users.characterRow(90000004).?.labelSlice() == null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(3, "GET /characters?sort=desc HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    const plain = comptime "<ul>\n" ++ mainRow("Ann Bee", "90000001", "Account 1") ++ altRow("Dan Eff", "90000004") ++
        altRow("Cid Dee", "90000003") ++ altRow("Bob Cee", "90000002") ++ "</ul>\n";
    try testing.expect(std.mem.find(u8, body(&f), plain) != null);
    try testing.expect(std.mem.find(u8, body(&f), "<h2>") == null);
    try testing.expectEqual(@as(u64, forms.len + 2), f.login.counts.labels);
    try testing.expectEqual(@as(u32, 0), f.login.activeCount());
    try testing.expect(choicesFree(&f));
}

test "login: a label from another site, refused by the rules, or on no character of the user's changes nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000002, user, "hashB", "Bob Cee"));
    const other = f.world.users.newUser(90000004).?;
    try testing.expect(f.world.users.link(90000004, other, "hashO", "Abe Other"));
    var buffer: [512]u8 = undefined;
    // No Origin, or another site's: 403, before the body is read.
    for ([_][]const u8{ "", "Origin: https://evil.example\r\n" }) |origin| {
        try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, try labelText(&buffer, origin, planted_cookie, "character=90000002&label=A")));
    }
    // No character, no label field, or a label the rules refuse: 400, before the cookie is read.
    const forms = [_][]const u8{
        "label=A",
        "character=90000002",
        "character=90000002&label=A&label=B",
        "character=90000002&label=%ZZ",
        "character=90000002&label=a%0Ab",
        "character=90000002&label=%E2%80%AE",
        "character=90000002&label=%FF",
        "character=90000002&label=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    };
    for (forms) |form| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try labelText(&buffer, site_origin, "Cookie: __Host-session=bad\r\n", form)));
        try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    }
    // Another user's character, or one nobody holds: 400 after the job.
    for ([_][]const u8{ "character=90000004&label=Mine", "character=90000009&label=Mine" }) |form| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(2, try labelText(&buffer, site_origin, planted_cookie, form)));
    }
    try testing.expect(f.world.users.characterRow(90000004).?.labelSlice() == null);
    try testing.expect(f.world.users.characterRow(90000002).?.labelSlice() == null);
    // Postgres refusing: 503, and the label stays as it was.
    f.world.users.refuse_label = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(3, try labelText(&buffer, site_origin, planted_cookie, "character=90000002&label=A")));
    try testing.expect(f.world.users.characterRow(90000002).?.labelSlice() == null);
    // No session: home. Only POST.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try labelText(&buffer, site_origin, "", "character=90000002&label=A")));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, "GET /characters/label HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("POST", f.field("Allow: ").?);
    try testing.expectEqual(@as(u64, 2 + forms.len + 2 + 2 + 1), f.login.counts.labels);
    try testing.expect(choicesFree(&f));
}

fn accountsFree(f: *const Fixture) bool {
    for (f.login.accounts) |held| if (held.tag != null) return false;
    return true;
}

fn saveText(buffer: *[1024]u8, origin: []const u8, cookie: []const u8, form: []const u8) ![]const u8 {
    return std.mem.print(buffer, "POST /account/save HTTP/1.1\r\nHost: a\r\n{s}{s}" ++
        "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}", .{ origin, cookie, form.len, form });
}

const account_text = "GET /account HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n";

test "login: the account page shows nothing set, saves the form, and shows it back in EVE time" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expectEqualStrings("text/html; charset=utf-8", f.field("Content-Type: ").?);
    try testing.expectEqualStrings("no-store", f.field("Cache-Control: ").?);
    try testing.expect(std.mem.find(u8, body(&f), "Timezone: <strong>Not set</strong>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<form method=\"post\" action=\"/account/save\">") != null);
    var buffer: [1024]u8 = undefined;
    const form = "timezone=Europe%2FBerlin&mode=weekday&every_start=&every_end=&start0=&end0=&start1=&end1=" ++
        "&start2=&end2=&start3=&end3=&start4=&end4=&start5=20%3A00&end5=02%3A00&off6=yes&start6=&end6=";
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try saveText(&buffer, site_origin, planted_cookie, form)));
    try testing.expectEqualStrings("/account", f.field("Location: ").?);
    try testing.expectEqual(@as(usize, 0), body(&f).len);
    const row = f.world.users.userRow(user).?;
    try testing.expectEqualStrings("Europe/Berlin", row.timezoneSlice().?);
    try testing.expectEqualStrings("w -,-,-,-,-,2000-0200,-", row.availabilitySlice().?);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "Timezone: <strong>Europe/Berlin</strong>") != null);
    try testing.expect(std.mem.find(u8, page, "<li>Friday: 20:00 to 02:00</li>") != null);
    try testing.expect(std.mem.find(u8, page, "<option value=\"Europe/Berlin\" selected>Berlin</option>") != null);
    // The week is the one holding the login's clock now: Berlin's Friday evening in CET.
    var now_days = @divFloor(vectors.now, 86_400);
    now_days -= @mod(now_days + 4, 7);
    var row_text: [160]u8 = undefined;
    const friday = @import("../tz/root.zig").civil.civilFromDays(now_days + 5);
    try testing.expect(std.mem.find(u8, page, try std.mem.print(&row_text, "<tr><th>Friday {d}-{d:0>2}-{d:0>2}</th><td>20:00 to 02:00</td>", .{
        @as(u32, @intCast(friday.year)), friday.month, friday.day,
    })) != null);
    try testing.expectEqual(@as(u64, 2), f.login.counts.accounts);
    try testing.expectEqual(@as(u64, 1), f.login.counts.saves);
    try testing.expect(accountsFree(&f));
    // A HEAD gets the head and no body.
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, "HEAD /account HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expectEqual(@as(usize, 0), body(&f).len);
}

test "login: an account save from another site, in a bad form or with no session changes nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    var buffer: [1024]u8 = undefined;
    const good = "timezone=UTC&mode=every&every_start=18%3A00&every_end=23%3A00";
    // No Origin, or another site's: 403, before the body is read.
    for ([_][]const u8{ "", "Origin: https://evil.example\r\n" }) |origin| {
        try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, try saveText(&buffer, origin, planted_cookie, good)));
    }
    // The Origin is checked before the form: a bad form from another site is 403.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, try saveText(&buffer, "", planted_cookie, "mode=none")));
    // A form the page's rules refuse: 400, before the cookie is read.
    const forms = [_][]const u8{
        "mode=none",
        "timezone=Mars%2FBase&mode=none",
        "timezone=UTC&mode=every&every_start=18%3A00&every_end=18%3A00",
        "timezone=UTC&mode=weekday&start1=10%3A00",
    };
    for (forms) |form| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try saveText(&buffer, site_origin, "Cookie: __Host-session=bad\r\n", form)));
        try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    }
    // No session, or one Valkey no longer holds: home, the latter clearing its cookie.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(2, try saveText(&buffer, site_origin, "", good)));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    const gone = "Cookie: __Host-session=" ++ @as([session.id_len]u8, @splat('Z')) ++ "\r\n";
    try testing.expectEqual(http_response.Status.see_other, try f.ask(2, try saveText(&buffer, site_origin, gone, good)));
    try testing.expect(f.field("Set-Cookie: ") != null);
    // Postgres refusing: 503.
    f.world.users.refuse_account = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(3, try saveText(&buffer, site_origin, planted_cookie, good)));
    try testing.expect(f.world.users.userRow(user).?.timezoneSlice() == null);
    try testing.expect(f.world.users.userRow(user).?.availabilitySlice() == null);
    // Then it saves.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try saveText(&buffer, site_origin, planted_cookie, good)));
    try testing.expectEqualStrings("d 1800-2300", f.world.users.userRow(user).?.availabilitySlice().?);
    try testing.expect(accountsFree(&f));
    // Only POST; the page only GET and HEAD.
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, "GET /account/save HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("POST", f.field("Allow: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, "POST /account HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
    try testing.expectEqual(login_type.Route.account, f.login.match("/account?x=1").?);
    try testing.expectEqual(login_type.Route.save_account, f.login.match("/account/save").?);
    try testing.expectEqual(@as(?login_type.Route, null), f.login.match("/account/"));
}

test "login: the account page with no session goes home, and a user Postgres doesn't hold is refused" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /account HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /account HTTP/1.1\r\nHost: a\r\nCookie: __Host-session=bad\r\n\r\n"));
    try testing.expect(f.field("Set-Cookie: ") != null);
    // A session naming a user Postgres doesn't hold.
    var value: [32]u8 = undefined;
    f.world.put(&session.keyFor(&planted_id), try std.mem.print(&value, "{d} Ann Bee", .{@as(i64, 77)}));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, account_text));
    var buffer: [1024]u8 = undefined;
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try saveText(&buffer, site_origin, planted_cookie, "timezone=&mode=none")));
    try testing.expect(accountsFree(&f));
}

test "login: with Postgres down or stopping the account page is answered 503, and every slot in use too" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    for (f.login.accounts) |*held| held.tag = 1;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, account_text));
    for (f.login.accounts) |*held| held.tag = null;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    f.world.postgres_down = true;
    f.world.restartPostgres();
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(1, account_text));
    try testing.expect(accountsFree(&f));
    f.world.postgres_down = false;
    f.storage.stop(f.now);
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(2, account_text));
    try testing.expect(accountsFree(&f));
}

fn leaveText(buffer: *[1024]u8, origin: []const u8, cookie: []const u8, form: []const u8) ![]const u8 {
    return std.mem.print(buffer, "POST /account/leave HTTP/1.1\r\nHost: a\r\n{s}{s}" ++
        "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}", .{ origin, cookie, form.len, form });
}

/// The login's clock in these tests, 2025-12-06 05:46:40 UTC, and the day it falls on.
const leave_today: i64 = 20_428;

test "login: a leave saves in the pilot's days, shows on the account page, and ends now" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expectEqual(leave_today, @divFloor(vectors.now, 86_400));
    var buffer: [1024]u8 = undefined;
    // No timezone saved: the days are UTC's.
    const form = "action=save&start=2025-12-06&end=2025-12-10&note=Moving+house";
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, try leaveText(&buffer, site_origin, planted_cookie, form)));
    try testing.expectEqualStrings("/account", f.field("Location: ").?);
    var row = f.world.users.userRow(user).?;
    try testing.expectEqual(@as(?i64, leave_today * 86_400), row.leave_start);
    try testing.expectEqual(@as(?i64, (leave_today + 5) * 86_400), row.leave_end);
    try testing.expectEqualStrings("Moving house", row.leaveNoteSlice().?);
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, account_text));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "<p>On leave from <strong>Sat 2025-12-06</strong> to <strong>Wed 2025-12-10</strong>, the last day included.</p>") != null);
    try testing.expect(std.mem.find(u8, page, "Your note to leadership: Moving house</p>") != null);
    try testing.expect(std.mem.find(u8, page, ">End now</button>") != null);
    try testing.expect(std.mem.find(u8, page, "Timezone: <strong>Not set</strong>") != null);
    // End now: the running leave is cleared.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try leaveText(&buffer, site_origin, planted_cookie, "action=end")));
    try testing.expectEqualStrings("/account", f.field("Location: ").?);
    row = f.world.users.userRow(user).?;
    try testing.expectEqual(@as(?i64, null), row.leave_start);
    try testing.expectEqual(@as(?[]const u8, null), row.leaveNoteSlice());
    // In Tokyo (UTC+9) it is already the 6th at 14:46, so the 6th is today there too, and
    // the leave starts at Tokyo's midnight.
    const tokyo = "timezone=Asia%2FTokyo&mode=none";
    try testing.expectEqual(http_response.Status.see_other, try f.ask(2, try saveText(&buffer, site_origin, planted_cookie, tokyo)));
    const replaced = "action=save&start=2025-12-07&end=2025-12-07&note=";
    try testing.expectEqual(http_response.Status.see_other, try f.ask(2, try leaveText(&buffer, site_origin, planted_cookie, replaced)));
    row = f.world.users.userRow(user).?;
    try testing.expectEqual(@as(?i64, (leave_today + 1) * 86_400 - 9 * 3600), row.leave_start);
    try testing.expectEqual(@as(?i64, (leave_today + 2) * 86_400 - 9 * 3600), row.leave_end);
    try testing.expectEqual(@as(?[]const u8, null), row.leaveNoteSlice());
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "<p>Leave to come, from <strong>Sun 2025-12-07</strong> to <strong>Sun 2025-12-07</strong>") != null);
    try testing.expect(std.mem.find(u8, body(&f), ">Cancel</button>") != null);
    // Cancel, the same form as End now: the leave is cleared.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try leaveText(&buffer, site_origin, planted_cookie, "action=end")));
    row = f.world.users.userRow(user).?;
    try testing.expectEqual(@as(?i64, null), row.leave_start);
    try testing.expectEqual(@as(?i64, null), row.leave_end);
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "<p>You have no leave set.</p>") != null);
    // A stored leave the app refuses (a note with a control character, which the migration
    // leaves to the app) still shows the page, without it, and the form replaces it.
    row = f.world.users.userRow(user).?;
    row.leave_start = leave_today * 86_400;
    row.leave_end = (leave_today + 1) * 86_400;
    row.leave_note[0] = '\n';
    row.leave_note_len = 1;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "<p>You have no leave set.</p>") != null);
    try testing.expectEqual(@as(u64, 4), f.login.counts.leaves);
    try testing.expect(accountsFree(&f));
}

test "login: a leave from another site, in a bad form, out of its days or with no session changes nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    var buffer: [1024]u8 = undefined;
    const good = "action=save&start=2025-12-08&end=2025-12-09&note=";
    // No Origin, or another site's: 403, before the body is read.
    for ([_][]const u8{ "", "Origin: https://evil.example\r\n" }) |origin| {
        try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, try leaveText(&buffer, origin, planted_cookie, good)));
        try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, try leaveText(&buffer, origin, planted_cookie, "action=end")));
    }
    // A form the rules refuse: 400, before the cookie is read.
    const forms = [_][]const u8{
        "action=pause",
        "action=save&start=2025-12-08&end=2025-12-07&note=",
        "action=save&start=2025-12-08&end=2026-12-08&note=",
        "action=save&start=2025-02-30&end=2025-12-09&note=",
        "action=save&start=2025-12-08&end=2025-12-09&note=%FF",
    };
    for (forms) |form| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try leaveText(&buffer, site_origin, "Cookie: __Host-session=bad\r\n", form)));
        try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    }
    // Days the pilot's today rules out: 400 once the timezone is read. Yesterday, and 91
    // days ahead.
    for ([_][]const u8{ "action=save&start=2025-12-05&end=2025-12-09&note=", "action=save&start=2026-03-07&end=2026-03-08&note=" }) |form| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(2, try leaveText(&buffer, site_origin, planted_cookie, form)));
    }
    try testing.expectEqual(@as(?i64, null), f.world.users.userRow(user).?.leave_start);
    // No session: home. Postgres refusing: 503. Only POST.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try leaveText(&buffer, site_origin, "", good)));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    f.world.users.refuse_leave = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(3, try leaveText(&buffer, site_origin, planted_cookie, good)));
    try testing.expectEqual(@as(?i64, null), f.world.users.userRow(user).?.leave_start);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try leaveText(&buffer, site_origin, planted_cookie, "action=save&start=2026-03-06&end=2026-03-06&note=")));
    try testing.expect(f.world.users.userRow(user).?.leave_start != null);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, "GET /account/leave HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("POST", f.field("Allow: ").?);
    try testing.expectEqual(login_type.Route.save_leave, f.login.match("/account/leave").?);
    // A user Postgres doesn't hold: 400, for a save and an end alike.
    var value: [32]u8 = undefined;
    f.world.put(&session.keyFor(&planted_id), try std.mem.print(&value, "{d} Ann Bee", .{@as(i64, 77)}));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try leaveText(&buffer, site_origin, planted_cookie, good)));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try leaveText(&buffer, site_origin, planted_cookie, "action=end")));
    try testing.expect(accountsFree(&f));
}

test "login: an account wait abandoned with its job out drops the job's end, and the slot is free" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    var scan: http_request.HeadScan = .{};
    const request = try http_request.parse(account_text, &scan);
    try testing.expect(!f.login.begin(0, .account, &request, &.{}, f.now));
    var tick: u32 = 0;
    while (f.login.waits[0].step != .accounting) : (tick += 1) {
        try testing.expect(tick < ticks_max);
        try testing.expectEqual(@as(u32, 0), f.step());
    }
    const slot = for (f.login.accounts, 0..) |held, at| {
        if (held.tag != null) break at;
    } else unreachable;
    f.login.abandon(0);
    const stale_before = f.login.counts.stale;
    tick = 0;
    while (!accountsFree(&f)) : (tick += 1) {
        try testing.expect(tick < ticks_max);
        try testing.expectEqual(@as(u32, 0), f.step());
    }
    try testing.expectEqual(stale_before + 1, f.login.counts.stale);
    // The job's copy is wiped with its slot.
    try testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&f.login.accounts[slot].job), 0));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
}

// ---- The admin space -----------------------------------------------------------------------

const admin_get = "GET /admin/ HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n";
const home_get = "GET / HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n";
const admin_link = "<p><a href=\"/admin/\">Admin</a></p>\n";

/// Plants a user (Ann Bee, 90000001, with a session) and gives them an alt, 90000002, that
/// the config names as a first admin.
fn plantAdmin(f: *Fixture) !i64 {
    const user = try plantUser(f);
    try testing.expect(f.world.users.link(90000002, user, "hashB", "Bob Cee"));
    f.login.settings.first_admins = try admin.FirstAdmins.parse("90000009, 90000002");
    return user;
}

test "login: the admin space with no session sends the browser to log in" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /admin/ HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings(login_type.login_path, f.field("Location: ").?);
    try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    try testing.expectEqualStrings("no-store", f.field("Cache-Control: ").?);
    // A cookie Valkey holds no session for, or a garbled one, is cleared on the way.
    for ([_][]const u8{ admin_get, "GET /admin/ HTTP/1.1\r\nHost: a\r\nCookie: __Host-session=bad\r\n\r\n" }) |text| {
        try testing.expectEqual(http_response.Status.see_other, try f.ask(1, text));
        try testing.expectEqualStrings(login_type.login_path, f.field("Location: ").?);
        try testing.expectEqualStrings(session.clear_cookie, f.field("Set-Cookie: ").?);
    }
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(2, "POST /admin/ HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
    try testing.expectEqual(login_type.Route.admin, f.login.match("/admin/?x=1").?);
    try testing.expectEqual(@as(?login_type.Route, null), f.login.match("/admin"));
    try testing.expectEqual(@as(u64, 4), f.login.counts.admins);
}

test "login: a member who is no first admin gets 403, and the home page doesn't link the admin space" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    // With no first admins named, nobody is one, and no job runs: the refusal planted for
    // the next list is still there after both.
    f.world.users.refuse_list = true;
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, admin_get));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, home_get));
    try testing.expect(std.mem.find(u8, body(&f), admin_link) == null);
    try testing.expect(f.world.users.refuse_list);
    f.world.users.refuse_list = false;
    // Named, but none of them is this user's.
    f.login.settings.first_admins = try admin.FirstAdmins.parse("90000002");
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(1, admin_get));
    try testing.expectEqual(@as(usize, 0), body(&f).len);
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, home_get));
    try testing.expect(std.mem.find(u8, body(&f), admin_link) == null);
    try testing.expect(std.mem.find(u8, body(&f), account_line) != null);
    try testing.expect(listsFree(&f));
}

test "login: a first admin gets the menu and the home page's link, until the character is theirs no more" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantAdmin(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, admin_get));
    try testing.expectEqualStrings("text/html; charset=utf-8", f.field("Content-Type: ").?);
    try testing.expect(std.mem.find(u8, body(&f), "<h1>Admin</h1>\n") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<li><a href=\"/admin/leave\">Do-not-kick list</a></li>\n" ++
        "<li><a href=\"/admin/availability\">Availability overview</a></li>\n") != null);
    // The menu is no page view: it writes no audit entry.
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    try testing.expect(std.mem.endsWith(u8, body(&f), "</body>\n</html>\n"));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, "HEAD /admin/ HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expectEqual(@as(usize, 0), body(&f).len);
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, home_get));
    try testing.expect(std.mem.find(u8, body(&f), account_line ++ groups_line ++ admin_link) != null);
    const length = f.field("Content-Length: ").?.len;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, "HEAD / HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expectEqual(@as(usize, 0), body(&f).len);
    try testing.expectEqual(length, f.field("Content-Length: ").?.len);
    // The character goes to another person (sold): the next request finds no admin.
    const other = f.world.users.newUser(90000003).?;
    try testing.expect(other != user);
    f.world.users.characterRow(90000002).?.user = other;
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(2, admin_get));
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, home_get));
    try testing.expect(std.mem.find(u8, body(&f), admin_link) == null);
    try testing.expect(listsFree(&f));
}

test "login: with Postgres refusing or stopping, the admin space is 503 and the home page drops its link" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantAdmin(&f);
    f.world.users.refuse_list = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, admin_get));
    try testing.expect(listsFree(&f));
    f.world.users.refuse_list = true;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, home_get));
    try testing.expect(std.mem.find(u8, body(&f), logged_in_line_ann) != null);
    try testing.expect(std.mem.find(u8, body(&f), admin_link) == null);
    try testing.expect(listsFree(&f));
    f.storage.stop(f.now);
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(1, admin_get));
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, home_get));
    try testing.expect(std.mem.find(u8, body(&f), admin_link) == null);
    try testing.expect(listsFree(&f));
}

const logged_in_line_ann = "<p>Logged in as <strong>Ann Bee</strong>.</p>\n";

test "login: a first admin whose character is removed loses access on the next request" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantAdmin(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, admin_get));
    var buffer: [512]u8 = undefined;
    const form = "confirm=yes&character=90000002";
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try removeText(&buffer, site_origin, planted_cookie, form)));
    try testing.expect(f.world.users.characterRow(90000002) == null);
    // The session is the same one, unchanged: only Postgres says the access is gone.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(2, admin_get));
    try testing.expect(listsFree(&f));
}

test "login: every list in use answers the admin space 503, and the home page goes without its link" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantAdmin(&f);
    for (f.login.lists) |*listing| listing.owned = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, admin_get));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, home_get));
    try testing.expect(std.mem.find(u8, body(&f), admin_link) == null);
    try testing.expectEqual(@as(u64, 1), f.login.counts.admin_links_dropped);
    for (f.login.lists) |*listing| listing.owned = false;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, home_get));
    try testing.expect(std.mem.find(u8, body(&f), admin_link) != null);
    try testing.expectEqual(@as(u64, 1), f.login.counts.admin_links_dropped);
}

// ---- The admin pages ------------------------------------------------------------------------

const leave_get = "GET /admin/leave HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n";
const day: i64 = 24 * 60 * 60;

fn viewsFree(f: *const Fixture) bool {
    for (f.login.views) |*held| if (!held.free()) return false;
    return true;
}

fn availabilityGet(comptime query: []const u8) []const u8 {
    return "GET /admin/availability" ++ query ++ " HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n";
}

/// Plants another user whose main is `name` (character `id`), with a leave from `start` to
/// `end` days after the login's clock started, or none.
fn plantAway(f: *Fixture, id: i64, comptime name: []const u8, start: i64, end: i64) !i64 {
    const user = f.world.users.newUser(id).?;
    try testing.expect(f.world.users.link(id, user, "hashZ", name));
    const row = f.world.users.userRow(user).?;
    row.leave_start = vectors.now + start * day;
    row.leave_end = vectors.now + end * day;
    return user;
}

test "login: the do-not-kick list writes its audit entry, then lists who is away, soonest back first" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    // Planted latest back first, so only the statement's order puts them right; Dee and
    // Bea come back at the same moment and go by name.
    _ = try plantAway(&f, 90000005, "Dee Eff", 13, 16);
    _ = try plantAway(&f, 90000007, "Bea Fox", 12, 16);
    _ = try plantAway(&f, 90000004, "Cee Dee", 20, 30); // Starts too late for the list.
    _ = try plantAway(&f, 90000006, "Eve Gee", -9, 0); // Over the moment the page is read.
    const user = try plantAdmin(&f);
    const ann = f.world.users.userRow(user).?;
    ann.leave_start = vectors.now - day;
    ann.leave_end = vectors.now + 3 * day;
    @memcpy(ann.leave_note[0..12], "Moving house");
    ann.leave_note_len = 12;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, leave_get));
    try testing.expectEqualStrings("text/html; charset=utf-8", f.field("Content-Type: ").?);
    const page = body(&f);
    const ann_row = "<tr><td>Ann Bee</td><td>2</td><td>Fri 2025-12-05 05:46</td><td>Tue 2025-12-09 05:46</td><td>Moving house</td></tr>\n";
    const dee_row = "<tr><td>Dee Eff</td><td>1</td><td>Fri 2025-12-19 05:46</td><td>Mon 2025-12-22 05:46</td><td></td></tr>\n";
    const bea_row = "<tr><td>Bea Fox</td><td>1</td><td>Thu 2025-12-18 05:46</td><td>Mon 2025-12-22 05:46</td><td></td></tr>\n";
    try testing.expect(std.mem.find(u8, page, ann_row ++ bea_row ++ dee_row ++ "</table>\n") != null);
    try testing.expect(std.mem.find(u8, page, "Cee Dee") == null);
    try testing.expect(std.mem.find(u8, page, "Eve Gee") == null);
    try testing.expectEqual(@as(u32, 1), f.world.users.audits);
    try testing.expectEqual(user, f.world.users.audit_actor);
    try testing.expectEqualStrings("admin.leave_list.viewed", f.world.users.audit_action[0..f.world.users.audit_action_len]);
    // A HEAD is a view too.
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, "HEAD /admin/leave HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expectEqual(@as(usize, 0), body(&f).len);
    try testing.expectEqual(@as(u32, 2), f.world.users.audits);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: each admin page refuses anyone without its permission, and writes no entry" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, leave_get));
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, availabilityGet("")));
    // Named, but none of them is this user's.
    f.login.settings.first_admins = try admin.FirstAdmins.parse("90000002");
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(1, leave_get));
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(1, availabilityGet("?cell=3")));
    try testing.expectEqual(@as(usize, 0), body(&f).len);
    // With no session, the browser goes to log in.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(2, "GET /admin/leave HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings(login_type.login_path, f.field("Location: ").?);
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: an admin page answers 503 when its audit entry can't be written, and reads nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantAdmin(&f);
    f.world.users.refuse_audit = true;
    f.world.users.refuse_view = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, leave_get));
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    // The page's read never ran: the refusal planted for it is still there.
    try testing.expect(f.world.users.refuse_view);
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, availabilityGet("")));
    try testing.expectEqual(@as(u32, 1), f.world.users.audits);
    try testing.expect(!f.world.users.refuse_view);
    // Every view slot in use: 503 at once, and no entry.
    for (f.login.views) |*held| held.owned = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(1, leave_get));
    try testing.expectEqual(@as(u32, 1), f.world.users.audits);
    for (f.login.views) |*held| held.owned = false;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, leave_get));
    try testing.expectEqual(@as(u32, 2), f.world.users.audits);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: the availability overview counts each hour, in EVE time or the viewer's timezone" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantAdmin(&f);
    const ann = f.world.users.userRow(user).?;
    @memcpy(ann.timezone[0..13], "Europe/Berlin");
    ann.timezone_len = 13;
    @memcpy(ann.availability[0..11], "d 2000-2200");
    ann.availability_len = 11;
    _ = try plantAway(&f, 90000004, "Cee Dee", 30, 31); // No times saved: unknown.
    // Saturday 2025-12-06 in EVE time; Ann plays 19:00 to 21:00 UTC, cell 19 and 20.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, availabilityGet("?cell=19")));
    var page = body(&f);
    try testing.expect(std.mem.find(u8, page, "<th>Sat 12-06</th>") != null);
    try testing.expect(std.mem.find(u8, page, "<p>Saved no timezone or times, so not counted: 1.</p>") != null);
    try testing.expect(std.mem.find(u8, page, "?cell=18\">0</a>") != null);
    try testing.expect(std.mem.find(u8, page, "?cell=19\">1</a>") != null);
    try testing.expect(std.mem.find(u8, page, "?cell=20\">1</a>") != null);
    try testing.expect(std.mem.find(u8, page, "<h2>Sat 2025-12-06 19:00</h2>\n<ul>\n<li>Ann Bee</li>\n</ul>\n") != null);
    try testing.expectEqualStrings("admin.availability.viewed", f.world.users.audit_action[0..f.world.users.audit_action_len]);
    // In Ann's own timezone, the same evening is 20:00 to 22:00.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, availabilityGet("?in=local&cell=20")));
    page = body(&f);
    try testing.expect(std.mem.find(u8, page, "Times are in your timezone, Europe/Berlin.") != null);
    try testing.expect(std.mem.find(u8, page, "?cell=20&amp;in=local\">1</a>") != null);
    try testing.expect(std.mem.find(u8, page, "?cell=22&amp;in=local\">0</a>") != null);
    try testing.expect(std.mem.find(u8, page, "<li>Ann Bee</li>") != null);
    try testing.expectEqual(@as(u32, 2), f.world.users.audits);
    // A viewer with no timezone gets EVE time, and says so.
    ann.timezone_len = null;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, availabilityGet("?in=local")));
    try testing.expect(std.mem.find(u8, body(&f), "so times are EVE time (UTC).") != null);
    try testing.expectEqual(@as(u32, 3), f.world.users.audits);
    // A query it can't take is the request's fault, before anything is read or written.
    for ([_][]const u8{ availabilityGet("?cell=168"), availabilityGet("?in=utc"), availabilityGet("?cell=1&cell=2"), availabilityGet("?cell=%31") }) |text| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(2, text));
    }
    try testing.expectEqual(@as(u32, 3), f.world.users.audits);
    // The session and the permission come first: a bad query from someone who may not see
    // the page, or isn't logged in, gets that answer instead.
    f.login.settings.first_admins = try admin.FirstAdmins.parse("90000009");
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(2, availabilityGet("?cell=168")));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, "GET /admin/availability?cell=168 HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings(login_type.login_path, f.field("Location: ").?);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

const account_line = "<p><a href=\"/account\">Your account: timezone and when you play</a></p>\n";
const groups_line = "<p><a href=\"/groups\">Your groups</a></p>\n";

// ---- The groups admin pages -------------------------------------------------------------

/// A groups form posted from the site with the planted session.
fn groupPost(comptime path: []const u8, comptime form_body: []const u8) []const u8 {
    return comptime "POST " ++ path ++ " HTTP/1.1\r\nHost: a\r\nOrigin: https://auth.example.org\r\n" ++ planted_cookie ++
        std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n", .{form_body.len}) ++ form_body;
}

fn groupGet(comptime target: []const u8) []const u8 {
    return comptime "GET " ++ target ++ " HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n";
}

fn lastAudit(f: *const Fixture) []const u8 {
    return f.world.users.audit_action[0..f.world.users.audit_action_len];
}

/// Plants another person whose one character, `id`, is `name`.
fn plantPerson(f: *Fixture, id: i64, comptime name: []const u8) !i64 {
    const user = f.world.users.newUser(id).?;
    try testing.expect(f.world.users.link(id, user, "hashP", name));
    return user;
}

test "login: the groups pages and their forms refuse anyone without the groups permission" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    f.login.settings.first_admins = try admin.FirstAdmins.parse("90000002");
    const create = groupPost("/admin/groups/create", "name=Caps&description=&kind=open");
    try testing.expectEqual(login_type.Route.admin_form, f.login.match("/admin/groups/create").?);
    try testing.expectEqual(login_type.Route.admin, f.login.match("/admin/group?id=1").?);
    for ([_][]const u8{ groupGet("/admin/groups"), groupGet("/admin/group?id=1"), groupGet("/admin/requests"), create }) |text| {
        try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, text));
    }
    // Refused for the permission before its fields: a form that couldn't be read is 403 too.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, groupPost("/admin/group/delete", "group=1")));
    try testing.expectEqual(@as(u32, 0), f.world.groups.counts()[0]);
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    // From another site: refused before the session is read.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(1, "POST /admin/groups/create HTTP/1.1\r\nHost: a\r\n" ++
        "Origin: https://evil.example\r\n" ++ planted_cookie ++ "Content-Length: 0\r\n\r\n"));
    // With no session: to the login. A GET of a form's address is refused for its method.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, "POST /admin/group/edit HTTP/1.1\r\nHost: a\r\n" ++
        "Origin: https://auth.example.org\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("/login", f.field("Location: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(2, groupGet("/admin/groups/create")));
    try testing.expectEqualStrings("POST", f.field("Allow: ").?);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: an admin makes a group, sees it listed, edits it, and deletes it only with the box ticked" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantAdmin(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/groups")));
    try testing.expect(std.mem.find(u8, body(&f), "<p>No groups yet.</p>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "action=\"/admin/groups/create\"") != null);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/groups/create", "name=Cap+%3Cpilots%3E&description=Big+ships&kind=request")));
    try testing.expectEqualStrings("/admin/group?id=1", f.field("Location: ").?);
    try testing.expectEqualStrings("group.create", lastAudit(&f));
    try testing.expectEqual(user, f.world.users.audit_actor);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/groups")));
    try testing.expect(std.mem.find(u8, body(&f), "<button type=\"submit\" name=\"id\" value=\"1\">Cap &lt;pilots&gt;</button></form></td><td>request</td><td></td><td>0</td><td>0</td></tr>") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/group?id=1")));
    try testing.expect(std.mem.find(u8, body(&f), "<h1>Group: Cap &lt;pilots&gt;</h1>\n<p>Kind: request</p>\n<p>Big ships</p>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<p>No members.</p>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<option value=\"request\" selected>") != null);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/edit", "group=1&name=Capitals&description=&kind=hidden")));
    try testing.expectEqualStrings("/admin/group?id=1", f.field("Location: ").?);
    try testing.expectEqualStrings("group.edit", lastAudit(&f));
    try testing.expectEqualStrings("Capitals", f.world.groups.groupRow(1).?.nameSlice());
    // A delete with its box unticked is refused, and the group stays.
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupPost("/admin/group/delete", "group=1")));
    try testing.expect(f.world.groups.groupRow(1) != null);
    try testing.expectEqual(@as(u32, 2), f.world.users.audits);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/delete", "group=1&confirm=yes")));
    try testing.expectEqualStrings("/admin/groups", f.field("Location: ").?);
    try testing.expectEqualStrings("group.delete", lastAudit(&f));
    try testing.expect(f.world.groups.groupRow(1) == null);
    // Gone: its page isn't found, and a second delete says so.
    try testing.expectEqual(http_response.Status.not_found, try f.ask(0, groupGet("/admin/group?id=1")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/admin/group/delete", "group=1&confirm=yes")));
    try testing.expect(std.mem.find(u8, body(&f), "That group no longer exists, so nothing changed.") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<a href=\"/admin/groups\">Back to the groups</a>") != null);
    try testing.expectEqual(@as(u32, 3), f.world.users.audits);
    // A group's page needs its group; a page past the last is the query's fault.
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupGet("/admin/group")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupGet("/admin/groups?page=32")));
    // A page past the rows comes back with none, so nothing says how many there are.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/groups/create", "name=Caps&description=&kind=open")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/groups?page=0")));
    try testing.expectEqual(http_response.Status.not_found, try f.ask(0, groupGet("/admin/groups?page=1")));
    try testing.expectEqual(http_response.Status.not_found, try f.ask(0, groupGet("/admin/requests?page=1")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/requests")));
    try testing.expectEqual(http_response.Status.not_found, try f.ask(0, groupGet("/admin/group?id=3&page=0")));
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: a groups form from another site is refused before its session or permission is read" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantAdmin(&f);
    const body_text = "name=Caps&description=&kind=open";
    const head = "POST /admin/groups/create HTTP/1.1\r\nHost: a\r\nOrigin: https://evil.example\r\n";
    const length = std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n", .{body_text.len});
    // No session: 403 for the Origin, not 303 to the login.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, head ++ length ++ body_text));
    // An admin's session and a form the rules take: still 403, nothing made, no entry.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, head ++ planted_cookie ++ length ++ body_text));
    try testing.expectEqual(@as(u32, 0), f.world.groups.counts()[0]);
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    // The same form from the site is made.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/groups/create", body_text)));
    try testing.expectEqual(@as(u32, 1), f.world.groups.counts()[0]);
}

test "login: an admin adds people by any character's exact name, gives and takes leadership, and removes them" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantAdmin(&f);
    const dee = try plantPerson(&f, 90000004, "Dee Eff");
    try testing.expectEqual(@as(i64, 2), dee); // The forms below name Dee by this ID.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/groups/create", "name=Caps&description=&kind=open")));
    // Bob Cee is the admin's alt: the admin is added, not a person of Bob's own.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/member", "group=1&action=add&name=Bob+Cee")));
    try testing.expectEqualStrings("/admin/group?id=1", f.field("Location: ").?);
    try testing.expectEqualStrings("group.add", lastAudit(&f));
    try testing.expect(f.world.groups.memberRow(1, user) != null);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/member", "group=1&action=add&name=Dee+Eff")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/admin/group/member", "group=1&action=add&name=Dee+Eff")));
    try testing.expect(std.mem.find(u8, body(&f), "They are already a member of that group, so nothing changed.") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<button type=\"submit\" name=\"id\" value=\"1\">Back to the group</button>") != null);
    // Not an exact name: nobody is added, and no entry is written.
    const audits = f.world.users.audits;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/admin/group/member", "group=1&action=add&name=dee+eff")));
    try testing.expect(std.mem.find(u8, body(&f), "No character has exactly that name, so nobody was added.") != null);
    try testing.expectEqual(audits, f.world.users.audits);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/member", "group=1&action=lead&user=2")));
    try testing.expectEqualStrings("group.leader_give", lastAudit(&f));
    try testing.expect(f.world.groups.memberRow(1, dee).?.leader);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/groups")));
    try testing.expect(std.mem.find(u8, body(&f), "<td>open</td><td>Dee Eff</td><td>2</td><td>0</td>") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/group?id=1")));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Ann Bee</td><td>no</td>") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Dee Eff</td><td>yes</td>") != null);
    try testing.expect(std.mem.find(u8, page, "value=\"unlead\">Take leadership</button>") != null);
    try testing.expect(std.mem.find(u8, page, "Ann Bee").? < std.mem.find(u8, page, "Dee Eff").?);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/member", "group=1&action=unlead&user=2")));
    try testing.expectEqualStrings("group.leader_take", lastAudit(&f));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/member", "group=1&action=remove&user=2")));
    try testing.expectEqualStrings("group.remove", lastAudit(&f));
    try testing.expect(f.world.groups.memberRow(1, dee) == null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/admin/group/member", "group=1&action=remove&user=2")));
    try testing.expect(std.mem.find(u8, body(&f), "They aren&#39;t a member of that group, so nothing changed.") != null);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: waiting requests are listed oldest first, approved or refused, and one answered meanwhile says so" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantAdmin(&f);
    const dee = try plantPerson(&f, 90000004, "Dee Eff");
    const eve = try plantPerson(&f, 90000005, "Eve Gee");
    try testing.expect(dee == 2 and eve == 3); // The forms below name them by these IDs.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/groups/create", "name=Caps&description=&kind=request")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/requests")));
    try testing.expect(std.mem.find(u8, body(&f), "<p>No requests wait.</p>") != null);
    // Eve asks first, then Dee.
    for ([_]i64{ eve, dee }, [_][]const u8{ "Let me in", "Please & thanks" }, 0..) |person, note, at| {
        f.world.groups.made += 1;
        f.world.groups.requests[at] = .{ .group = 1, .user = person, .note_len = @intCast(note.len), .order = f.world.groups.made };
        @memcpy(f.world.groups.requests[at].note[0..note.len], note);
    }
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/requests")));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "Eve Gee</td><td>") != null);
    try testing.expect(std.mem.find(u8, page, "Eve Gee").? < std.mem.find(u8, page, "Dee Eff").?);
    try testing.expect(std.mem.find(u8, page, "<td>Please &amp; thanks</td>") != null);
    try testing.expect(std.mem.find(u8, page, "value=\"approve\">Approve</button>") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/groups")));
    try testing.expect(std.mem.find(u8, body(&f), "<td>request</td><td></td><td>0</td><td>2</td>") != null);
    const audits = f.world.users.audits;
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/requests/decide", "decision=approve&group=1&user=3")));
    try testing.expectEqualStrings("/admin/requests", f.field("Location: ").?);
    try testing.expectEqualStrings("group.approve", lastAudit(&f));
    try testing.expectEqual(user, f.world.users.audit_actor);
    try testing.expect(f.world.groups.memberRow(1, eve) != null);
    // Approved already: a second approval changes nothing and says so, writing no entry.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/admin/requests/decide", "decision=approve&group=1&user=3")));
    try testing.expect(std.mem.find(u8, body(&f), "That request was already answered or cancelled, so nothing changed.") != null);
    try testing.expectEqual(audits + 1, f.world.users.audits);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/requests/decide", "decision=refuse&group=1&user=2")));
    try testing.expectEqualStrings("group.refuse", lastAudit(&f));
    try testing.expect(f.world.groups.memberRow(1, dee) == null and f.world.groups.requestRow(1, dee) == null);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: a groups form the rules refuse is 400, a refused change says why or is 503, and so is a refused read" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantAdmin(&f);
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupPost("/admin/groups/create", "name=++&description=&kind=open")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupPost("/admin/groups/create", "name=A&description=&kind=secret")));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/groups/create", "name=Caps&description=&kind=open")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/admin/groups/create", "name=CAPS&description=&kind=open")));
    try testing.expect(std.mem.find(u8, body(&f), "Another group already has that name, ignoring case, so nothing changed.") != null);
    f.world.groups.refuse_change = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, groupPost("/admin/group/edit", "group=1&name=B&description=&kind=open")));
    try testing.expectEqualStrings("Caps", f.world.groups.groupRow(1).?.nameSlice());
    f.world.groups.refuse_read = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, groupGet("/admin/groups")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/groups")));
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

// ---- The pilot's groups page ------------------------------------------------------------

/// Plants group `id`, named `name`, of `kind`, described by `description`.
fn plantGroup(f: *Fixture, id: i64, comptime name: []const u8, kind: stand_in.Groups.Kind, comptime description: []const u8) void {
    const row = &f.world.groups.groups[@intCast(id - 1)];
    row.* = .{ .id = id, .kind = kind, .name_len = name.len, .description_len = description.len };
    @memcpy(row.name[0..name.len], name);
    @memcpy(row.description[0..description.len], description);
    f.world.groups.next_group = @max(f.world.groups.next_group, id + 1);
}

/// Plants `user` in group `group`, a leader when `leader`.
fn plantMember(f: *Fixture, group: i64, user: i64, leader: bool) void {
    for (&f.world.groups.members) |*row| if (row.group == 0) {
        f.world.groups.made += 1;
        row.* = .{ .group = group, .user = user, .leader = leader, .order = f.world.groups.made };
        return;
    };
    unreachable;
}

/// Plants `user`'s request to join `group`, with `note`.
fn plantRequest(f: *Fixture, group: i64, user: i64, comptime note: []const u8) void {
    for (&f.world.groups.requests) |*row| if (row.group == 0) {
        f.world.groups.made += 1;
        row.* = .{ .group = group, .user = user, .note_len = note.len, .order = f.world.groups.made };
        @memcpy(row.note[0..note.len], note);
        return;
    };
    unreachable;
}

fn groupingsFree(f: *const Fixture) bool {
    for (f.login.groupings) |*held| if (!held.free()) return false;
    return true;
}

test "login: the groups page shows each part that has rows, never a hidden group to an outsider" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const ann = try plantUser(&f);
    const dee = try plantPerson(&f, 90000004, "Dee Eff");
    try testing.expectEqual(login_type.Route.groups, f.login.match("/groups?page=1").?);
    try testing.expectEqual(login_type.Route.group_change, f.login.match("/groups/change").?);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/groups")));
    try testing.expect(std.mem.find(u8, body(&f), "<p>No groups to show yet.</p>") != null);
    plantGroup(&f, 1, "Caps", .request, "Big ships");
    plantGroup(&f, 2, "Miners", .open, "Rocks & ore");
    plantGroup(&f, 3, "Spies", .hidden, "");
    plantGroup(&f, 4, "Haulers", .request, "");
    plantGroup(&f, 5, "Scouts", .hidden, "");
    plantMember(&f, 1, ann, true);
    plantMember(&f, 3, ann, false);
    plantRequest(&f, 4, ann, "Me too");
    plantRequest(&f, 1, dee, "Let <me> in");
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/groups")));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "<h2>Requests waiting on groups you lead</h2>") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Caps</td><td>Dee Eff</td><td>Let &lt;me&gt; in</td>") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"user\" value=\"2\"><button type=\"submit\" name=\"action\" value=\"approve\">") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Caps</td><td>request</td><td>leader</td>") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Spies</td><td>hidden</td><td>member</td>") != null);
    try testing.expect(std.mem.find(u8, page, "<h2>Your waiting requests</h2>\n<table>\n<tr><th>Group</th><th></th></tr>\n<tr><td>Haulers</td>") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Miners</td><td>open</td><td>Rocks &amp; ore</td>") != null);
    try testing.expect(std.mem.find(u8, page, "value=\"join\">Join</button>") != null);
    // Scouts is hidden and Ann isn't in it: it shows nowhere.
    try testing.expect(std.mem.find(u8, page, "Scouts") == null);
    try testing.expect(std.mem.find(u8, page, "Showing 1 to 1 of 1.") != null);
    // Dee leads nothing and is in nothing: only the joinable groups, Spies and Scouts not among them.
    var value: [32]u8 = undefined;
    f.world.put(&session.keyFor(&planted_id), try std.fmt.bufPrint(&value, "{d} Dee Eff", .{dee}));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/groups")));
    const theirs = body(&f);
    try testing.expect(std.mem.find(u8, theirs, "<h2>Requests waiting") == null);
    try testing.expect(std.mem.find(u8, theirs, "<h2>Your groups</h2>") == null);
    try testing.expect(std.mem.find(u8, theirs, "<h2>Your waiting requests</h2>\n<table>\n<tr><th>Group</th><th></th></tr>\n<tr><td>Caps</td>") != null);
    try testing.expect(std.mem.find(u8, theirs, "Spies") == null and std.mem.find(u8, theirs, "Scouts") == null);
    try testing.expect(std.mem.find(u8, theirs, "<tr><td>Haulers</td><td>request</td><td></td><td><form") != null);
    try testing.expect(std.mem.find(u8, theirs, "Haulers").? > std.mem.find(u8, theirs, "Groups you can join").?);
    try testing.expect(std.mem.find(u8, theirs, "Miners").? > std.mem.find(u8, theirs, "Haulers").?);
    // A page past the joinable groups isn't found; one past the last page is the query's fault.
    try testing.expectEqual(http_response.Status.not_found, try f.ask(0, groupGet("/groups?page=1")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupGet("/groups?page=32")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, "HEAD /groups HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expect(groupingsFree(&f) and viewsFree(&f));
}

test "login: the home page links the groups page, which with no session goes home" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/")));
    try testing.expect(std.mem.find(u8, body(&f), account_line ++ groups_line) != null);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /groups HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    // Without a session even a query the page refuses goes home: the session comes first.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /groups?page=x HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(0, groupPost("/groups", "")));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(0, groupGet("/groups/change")));
    try testing.expectEqualStrings("POST", f.field("Allow: ").?);
}

test "login: a pilot joins, asks with a note, cancels and leaves, each as themselves" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const ann = try plantUser(&f);
    const dee = try plantPerson(&f, 90000004, "Dee Eff");
    plantGroup(&f, 1, "Caps", .request, "");
    plantGroup(&f, 2, "Miners", .open, "");
    // A form that names another user acts for the session's user all the same.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/groups/change", "action=join&group=2&user=2")));
    try testing.expectEqualStrings("/groups", f.field("Location: ").?);
    try testing.expectEqualStrings("group.join", lastAudit(&f));
    try testing.expectEqual(ann, f.world.users.audit_actor);
    try testing.expect(f.world.groups.memberRow(2, ann) != null and f.world.groups.memberRow(2, dee) == null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=join&group=2")));
    try testing.expect(std.mem.find(u8, body(&f), "You are already in that group, so nothing changed.") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<a href=\"/groups\">Back to your groups</a>") != null);
    // A request group can't be joined at once, only asked; asking writes no audit entry.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=join&group=1")));
    try testing.expect(std.mem.find(u8, body(&f), "That group no longer lets pilots join at once, so nothing changed.") != null);
    const audits = f.world.users.audits;
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/groups/change", "action=ask&group=1&note=Big+ships+please")));
    try testing.expectEqualStrings("Big ships please", f.world.groups.requestRow(1, ann).?.noteSlice());
    try testing.expectEqual(audits, f.world.users.audits);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=ask&group=1&note=")));
    try testing.expect(std.mem.find(u8, body(&f), "You have already asked to join that group, so nothing changed.") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=ask&group=2&note=")));
    try testing.expect(std.mem.find(u8, body(&f), "That group no longer takes requests, or you are already in it, so nothing changed.") != null);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/groups/change", "action=cancel&group=1")));
    try testing.expect(f.world.groups.requestRow(1, ann) == null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=cancel&group=1")));
    try testing.expect(std.mem.find(u8, body(&f), "That request was already answered or cancelled, so nothing changed.") != null);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/groups/change", "action=leave&group=2")));
    try testing.expectEqualStrings("group.leave", lastAudit(&f));
    try testing.expect(f.world.groups.memberRow(2, ann) == null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=leave&group=2")));
    try testing.expect(std.mem.find(u8, body(&f), "You aren&#39;t in that group, so nothing changed.") != null);
    try testing.expect(groupingsFree(&f));
}

test "login: a leader approves or refuses, and a non-leader, a lost role or a decided request change nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const ann = try plantUser(&f);
    const dee = try plantPerson(&f, 90000004, "Dee Eff");
    const eve = try plantPerson(&f, 90000005, "Eve Gee");
    try testing.expect(dee == 2 and eve == 3); // The forms below name them by these IDs.
    plantGroup(&f, 1, "Caps", .request, "");
    plantRequest(&f, 1, dee, "Hi");
    plantRequest(&f, 1, eve, "Hello");
    // Not a leader, nor even a member: refused, and nothing changes.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=approve&group=1&user=2")));
    try testing.expect(std.mem.find(u8, body(&f), "You don&#39;t lead that group, or it no longer takes requests, so nothing changed.") != null);
    plantMember(&f, 1, ann, false);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=refuse&group=1&user=2")));
    try testing.expect(std.mem.find(u8, body(&f), "You don&#39;t lead that group, or it no longer takes requests, so nothing changed.") != null);
    try testing.expect(f.world.groups.requestRow(1, dee) != null);
    // Even an admin decides here only as a leader: the groups permission is the admin pages'.
    f.login.settings.first_admins = try admin.FirstAdmins.parse("90000001");
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=approve&group=1&user=2")));
    try testing.expect(f.world.groups.memberRow(1, dee) == null);
    f.world.groups.memberRow(1, ann).?.leader = true;
    const audits = f.world.users.audits;
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/groups/change", "action=approve&group=1&user=2")));
    try testing.expectEqualStrings("/groups", f.field("Location: ").?);
    try testing.expectEqualStrings("group.approve", lastAudit(&f));
    try testing.expectEqual(ann, f.world.users.audit_actor);
    try testing.expect(f.world.groups.memberRow(1, dee) != null);
    // Decided already, by this leader or another: nothing changes and no entry is written.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=refuse&group=1&user=2")));
    try testing.expect(std.mem.find(u8, body(&f), "That request was already answered or cancelled, so nothing changed.") != null);
    try testing.expectEqual(audits + 1, f.world.users.audits);
    // The role taken away while the page was open: the statement sees it, and refuses.
    f.world.groups.memberRow(1, ann).?.leader = false;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=refuse&group=1&user=3")));
    try testing.expect(std.mem.find(u8, body(&f), "You don&#39;t lead that group, or it no longer takes requests, so nothing changed.") != null);
    try testing.expect(f.world.groups.requestRow(1, eve) != null);
    f.world.groups.memberRow(1, ann).?.leader = true;
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/groups/change", "action=refuse&group=1&user=3")));
    try testing.expectEqualStrings("group.refuse", lastAudit(&f));
    try testing.expect(f.world.groups.requestRow(1, eve) == null and f.world.groups.memberRow(1, eve) == null);
    // Another leader decides first: this leader's decision then changes nothing.
    const fay = try plantPerson(&f, 90000006, "Fay Hay");
    try testing.expectEqual(@as(i64, 4), fay);
    plantRequest(&f, 1, fay, "");
    f.world.groups.memberRow(1, dee).?.leader = true;
    var value: [32]u8 = undefined;
    f.world.put(&session.keyFor(&planted_id), try std.fmt.bufPrint(&value, "{d} Dee Eff", .{dee}));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/groups/change", "action=approve&group=1&user=4")));
    try testing.expectEqual(dee, f.world.users.audit_actor);
    f.world.put(&session.keyFor(&planted_id), try std.fmt.bufPrint(&value, "{d} Ann Bee", .{ann}));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=refuse&group=1&user=4")));
    try testing.expect(std.mem.find(u8, body(&f), "That request was already answered or cancelled, so nothing changed.") != null);
    try testing.expect(f.world.groups.memberRow(1, fay) != null);
    // A group turned hidden under its leader takes no decision: hiding it deleted its requests.
    plantRequest(&f, 1, fay, "");
    f.world.groups.groupRow(1).?.kind = .hidden;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=refuse&group=1&user=4")));
    try testing.expect(std.mem.find(u8, body(&f), "or it no longer takes requests, so nothing changed.") != null);
    try testing.expect(groupingsFree(&f));
}

test "login: a group turned hidden or deleted while the page was open says so" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    plantGroup(&f, 1, "Caps", .request, "");
    plantGroup(&f, 2, "Miners", .open, "");
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/groups")));
    try testing.expect(std.mem.find(u8, body(&f), "Caps") != null);
    f.world.groups.groupRow(1).?.kind = .hidden;
    f.world.groups.groupRow(2).?.* = .{};
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=ask&group=1&note=")));
    try testing.expect(std.mem.find(u8, body(&f), "That group no longer exists, or you can no longer see it, so nothing changed.") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=join&group=2")));
    try testing.expect(std.mem.find(u8, body(&f), "That group no longer exists, or you can no longer see it, so nothing changed.") != null);
    try testing.expectEqual(@as(u32, 0), f.world.groups.counts()[1] + f.world.groups.counts()[2]);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/groups")));
    try testing.expect(std.mem.find(u8, body(&f), "<p>No groups to show yet.</p>") != null);
}

test "login: a groups page form checks its Origin, then the session, then its fields" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const ann = try plantUser(&f);
    plantGroup(&f, 1, "Miners", .open, "");
    const form_body = "action=join&group=1";
    const length = std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n", .{form_body.len});
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, "POST /groups/change HTTP/1.1\r\nHost: a\r\nOrigin: https://evil.example\r\n" ++
        planted_cookie ++ length ++ form_body));
    // From another site with no session: 403 for the Origin, before the session sends it home.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, "POST /groups/change HTTP/1.1\r\nHost: a\r\nOrigin: https://evil.example\r\n" ++
        length ++ form_body));
    try testing.expect(f.world.groups.memberRow(1, ann) == null);
    // No session: home, even for a form the page's rules refuse.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "POST /groups/change HTTP/1.1\r\nHost: a\r\nOrigin: https://auth.example.org\r\n" ++
        "Content-Length: 11\r\n\r\naction=nope"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupPost("/groups/change", "action=nope&group=1")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupPost("/groups/change", "action=approve&group=1")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupGet("/groups?page=x")));
    try testing.expect(f.world.groups.memberRow(1, ann) == null);
    // A refused change or read is a retry.
    f.world.groups.refuse_change = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, groupPost("/groups/change", form_body)));
    f.world.groups.refuse_read = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, groupGet("/groups")));
    // Every slot held: 503 at once, and nothing changes; then a free slot serves it.
    for (f.login.groupings) |*held| held.owned = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, groupPost("/groups/change", form_body)));
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, groupGet("/groups")));
    try testing.expect(f.world.groups.memberRow(1, ann) == null);
    for (f.login.groupings) |*held| held.owned = false;
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/groups/change", form_body)));
    try testing.expect(f.world.groups.memberRow(1, ann) != null);
    try testing.expect(groupingsFree(&f));
}

// ---- The users admin pages --------------------------------------------------------------

test "login: the users pages refuse anyone without the users permission, and write no entry" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expectEqual(@as(i64, 1), user);
    f.login.settings.first_admins = try admin.FirstAdmins.parse("90000002");
    try testing.expectEqual(login_type.Route.admin, f.login.match("/admin/users?name=a").?);
    try testing.expectEqual(login_type.Route.admin, f.login.match("/admin/user?id=1").?);
    // Refused for the permission before the query: one it couldn't read is 403 too.
    for ([_][]const u8{ groupGet("/admin/users"), groupGet("/admin/user?id=1"), groupGet("/admin/user"), groupGet("/admin/users?page=x") }) |text| {
        try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, text));
    }
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    // With no session: to the login. Neither page takes a POST.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, "GET /admin/user?id=1 HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("/login", f.field("Location: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(2, "POST /admin/users HTTP/1.1\r\nHost: a\r\n" ++
        "Origin: https://auth.example.org\r\n" ++ planted_cookie ++ "Content-Length: 0\r\n\r\n"));
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: the people list finds each person once by the start of any character's name, ignoring case" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantAdmin(&f); // Ann Bee, with Bob Cee: user 1.
    const dee = try plantPerson(&f, 90000004, "Dee Eff");
    try testing.expect(f.world.users.link(90000005, dee, "hashP", "bobby Two"));
    _ = try plantPerson(&f, 90000006, "Abe Gee");
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/users")));
    var page = body(&f);
    const abe_row = "name=\"id\" value=\"3\">Abe Gee</button></form></td><td>1</td></tr>\n";
    const ann_row = "name=\"id\" value=\"1\">Ann Bee</button></form></td><td>2</td></tr>\n";
    const dee_row = "name=\"id\" value=\"2\">Dee Eff</button></form></td><td>2</td></tr>\n";
    try testing.expect(std.mem.find(u8, page, abe_row ++ "<tr><td><form method=\"get\" action=\"/admin/user\"><button type=\"submit\" " ++
        ann_row ++ "<tr><td><form method=\"get\" action=\"/admin/user\"><button type=\"submit\" " ++ dee_row ++ "</table>\n") != null);
    try testing.expect(std.mem.find(u8, page, "Showing 1 to 3 of 3.") != null);
    // The list writes no entry: only a person's page does.
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    // "BOB" starts Bob Cee (Ann's) and bobby Two (Dee's): two people, each once.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/users?name=+BOB")));
    page = body(&f);
    try testing.expect(std.mem.find(u8, page, ann_row) != null and std.mem.find(u8, page, dee_row) != null);
    try testing.expect(std.mem.find(u8, page, "Abe Gee") == null);
    try testing.expect(std.mem.find(u8, page, "Showing 1 to 2 of 2.") != null);
    try testing.expect(std.mem.find(u8, page, "<input name=\"name\" value=\"BOB\">") != null);
    // Nothing typed acts as a pattern.
    for ([_][]const u8{ groupGet("/admin/users?name=%25"), groupGet("/admin/users?name=_ob"), groupGet("/admin/users?name=ob") }) |text| {
        try testing.expectEqual(http_response.Status.ok, try f.ask(0, text));
        try testing.expect(std.mem.find(u8, body(&f), "No one has a character whose name starts with that.") != null);
    }
    // A page past the people found is not found; a query it can't take is the request's fault.
    try testing.expectEqual(http_response.Status.not_found, try f.ask(0, groupGet("/admin/users?page=1")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupGet("/admin/users?page=512")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupGet("/admin/users?name=%0A")));
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: a person's page writes its entry naming them, then shows their characters, groups and leave" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantAdmin(&f);
    try testing.expectEqual(@as(i64, 1), user);
    f.world.users.setLabel(90000002, "Alt <account>");
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/groups/create", "name=Caps&description=&kind=open")));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/member", "group=1&action=add&name=Bob+Cee")));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/member", "group=1&action=lead&user=1")));
    const ann = f.world.users.userRow(user).?;
    ann.leave_start = vectors.now - day;
    ann.leave_end = vectors.now + 3 * day;
    @memcpy(ann.leave_note[0..12], "Moving house");
    ann.leave_note_len = 12;
    const audits = f.world.users.audits;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/user?id=1")));
    const page = body(&f);
    try testing.expectEqual(audits + 1, f.world.users.audits);
    try testing.expectEqualStrings("admin.user.viewed", lastAudit(&f));
    try testing.expectEqual(user, f.world.users.audit_actor);
    try testing.expectEqual(user, f.world.users.audit_subject);
    try testing.expect(std.mem.find(u8, page, "<h1>User: Ann Bee</h1>") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Ann Bee</td><td>yes</td><td></td></tr>\n" ++
        "<tr><td>Bob Cee</td><td>no</td><td>Alt &lt;account&gt;</td></tr>\n</table>\n") != null);
    // The viewer holds the groups permission too: the group's name opens its page.
    try testing.expect(std.mem.find(u8, page, "name=\"id\" value=\"1\">Caps</button></form></td><td>yes</td></tr>") != null);
    try testing.expect(std.mem.find(u8, page, "<p>Away from Fri 2025-12-05 05:46 until Tue 2025-12-09 05:46, EVE time (UTC).</p>\n<p>Note: Moving house</p>") != null);
    // Never an owner hash, a token or a form that changes anything.
    try testing.expect(std.mem.find(u8, page, "hash") == null);
    try testing.expect(std.mem.find(u8, page, "method=\"post\"") == null);
    // Someone who isn't there: the entry is still written first, then the page isn't found.
    try testing.expectEqual(http_response.Status.not_found, try f.ask(0, groupGet("/admin/user?id=77")));
    try testing.expectEqual(audits + 2, f.world.users.audits);
    try testing.expectEqual(@as(i64, 77), f.world.users.audit_subject);
    // A query it can't take is the request's fault, before any entry.
    for ([_][]const u8{ groupGet("/admin/user"), groupGet("/admin/user?id=0"), groupGet("/admin/user?id=01") }) |text| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, text));
    }
    try testing.expectEqual(audits + 2, f.world.users.audits);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: a person's page answers 503 when its entry can't be written, and reads nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantAdmin(&f);
    f.world.users.refuse_audit = true;
    f.world.groups.refuse_read = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, groupGet("/admin/user?id=1")));
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    // The person's read never ran: the refusal planted for it is still there.
    try testing.expect(f.world.groups.refuse_read);
    // Written, then the read refused: 503 too.
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, groupGet("/admin/user?id=1")));
    try testing.expectEqual(@as(u32, 1), f.world.users.audits);
    try testing.expect(!f.world.groups.refuse_read);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/user?id=1")));
    try testing.expectEqual(@as(u32, 2), f.world.users.audits);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

// ---- The contact email and the privacy page ----------------------------------------------

const contact = @import("../users/contact.zig");
const mail_message = @import("../mail/message.zig");

fn contactsFree(f: *const Fixture) bool {
    for (f.login.contacts) |*held| if (!held.free()) return false;
    return true;
}

fn postText(buffer: *[1024]u8, path: []const u8, origin: []const u8, cookie: []const u8, form: []const u8) ![]const u8 {
    return std.mem.print(buffer, "POST {s} HTTP/1.1\r\nHost: a\r\n{s}{s}" ++
        "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}", .{ path, origin, cookie, form.len, form });
}

/// The token in the last confirmation email the stand-in queued, opened as the sweep would.
fn mailedToken(f: *Fixture, user: i64, recipient: []const u8) !contact.TokenText {
    const mail = &f.world.users.last_mail;
    try testing.expectEqual(@as(i16, 1), mail.kind);
    var plain: [mail_message.size_max]u8 = undefined;
    defer std.crypto.secureZero(u8, &plain);
    const stored: tokens.seal.Stored = .{ .version = 1, .key_id = @intCast(mail.key_id), .nonce = &mail.nonce, .tag = &mail.tag, .ciphertext = mail.ciphertext[0..mail.len] };
    const opened = try mail_message.openMessage(&f.token_keys, stored, .contact_confirm, @intCast(user), &plain);
    try testing.expectEqualStrings(recipient, opened.recipient);
    const link = "https://auth.example.org/contact?t=";
    const at = std.mem.find(u8, opened.text, link).? + link.len;
    return opened.text[at..][0..contact.token_text_length].*;
}

fn confirmText(buffer: *[1024]u8, cookie: []const u8, token: []const u8) ![]const u8 {
    var form: [64]u8 = undefined;
    return postText(buffer, "/contact/confirm", site_origin, cookie, try std.mem.print(&form, "t={s}", .{token}));
}

test "login: the privacy page needs no session, and the login page and the account page link it" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, "GET /privacy HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("text/html; charset=utf-8", f.field("Content-Type: ").?);
    try testing.expect(std.mem.find(u8, body(&f), "<h1>Privacy</h1>") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, "HEAD /privacy HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqual(@as(usize, 0), body(&f).len);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(0, "POST /privacy HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, "GET / HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expect(std.mem.find(u8, body(&f), "<a href=\"/privacy\">") != null);
    _ = try plantUser(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "<a href=\"/privacy\">") != null);
    try testing.expectEqual(@as(u64, 3), f.login.counts.privacies);
}

test "login: with email off the contact email's pages are 404, and the account page leaves it out" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "Contact email") == null);
    const token = contact.encodeToken(&@as([contact.token_length]u8, @splat(3)));
    try testing.expectEqual(http_response.Status.not_found, try f.ask(1, "GET /contact?t=" ++ token ++ " HTTP/1.1\r\nHost: a\r\n\r\n"));
    var buffer: [1024]u8 = undefined;
    try testing.expectEqual(http_response.Status.not_found, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=a%40b.co")));
    try testing.expectEqual(http_response.Status.not_found, try f.ask(1, try confirmText(&buffer, planted_cookie, &token)));
    // The Origin still comes first, and a removal still works, so an address kept from
    // before can go.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(1, try postText(&buffer, "/account/contact", "", planted_cookie, "address=a%40b.co")));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try postText(&buffer, "/account/contact/remove", site_origin, planted_cookie, "confirm=yes")));
    try testing.expectEqual(@as(u32, 0), f.world.users.contact_mails);
    try testing.expect(contactsFree(&f));
}

test "login: a pilot sets an address, confirms it from the email's link, changes it and removes it" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.login.settings.mail_daily_max = 300;
    const user = try plantUser(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "<p>You have no confirmed address.</p>") != null);
    var buffer: [1024]u8 = undefined;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=ann%40example.org")));
    try testing.expect(std.mem.find(u8, body(&f), "We sent a confirmation link") != null);
    try testing.expectEqual(@as(u32, 1), f.world.users.contact_mails);
    // Only the hash is kept: no byte of the address or token is stored in the clear.
    const row = f.world.users.contactRow(user).?;
    try testing.expect(row.confirmed == null and row.pending != null);
    try testing.expect(std.mem.find(u8, row.pending.?.ciphertext[0..row.pending.?.len], "ann@") == null);
    const token = try mailedToken(&f, user, "ann@example.org");
    try testing.expectEqualSlices(u8, &contact.hashToken(&contact.decodeToken(&token).?), &row.hash);
    // The account page shows it waiting; the link opens a page with a button that sends no
    // referrer, and confirms nothing by itself.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "Waiting for you to confirm: <strong>ann@example.org</strong>") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, "GET /contact?t=" ++ token ++ " HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("strict-origin", f.field("Referrer-Policy: ").?);
    try testing.expect(std.mem.find(u8, body(&f), "name=\"t\" value=\"" ++ token ++ "\"") != null);
    try testing.expect(f.world.users.contactRow(user).?.confirmed == null);
    // The button's POST confirms it, once.
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, try confirmText(&buffer, planted_cookie, &token)));
    try testing.expectEqualStrings("strict-origin", f.field("Referrer-Policy: ").?);
    try testing.expect(std.mem.find(u8, body(&f), "Your contact email is confirmed.") != null);
    try testing.expectEqualStrings("contact.confirmed", f.world.users.audit_action[0..f.world.users.audit_action_len]);
    try testing.expectEqual(user, f.world.users.audit_subject);
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, try confirmText(&buffer, planted_cookie, &token)));
    try testing.expect(std.mem.find(u8, body(&f), "This link changed nothing") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "Your address: <strong>ann@example.org</strong>") != null);
    // A new address waits beside the old one; a token one byte off changes nothing.
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=bee%40example.org")));
    const second = try mailedToken(&f, user, "bee@example.org");
    var wrong = second;
    wrong[0] = if (wrong[0] == 'A') 'B' else 'A';
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, try confirmText(&buffer, planted_cookie, &wrong)));
    try testing.expect(std.mem.find(u8, body(&f), "This link changed nothing") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "Your address: <strong>ann@example.org</strong>") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, try confirmText(&buffer, planted_cookie, &second)));
    try testing.expectEqualStrings("contact.changed", f.world.users.audit_action[0..f.world.users.audit_action_len]);
    // A third email goes; a fourth that day is held, and says so.
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=cee%40example.org")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=dee%40example.org")));
    try testing.expect(std.mem.find(u8, body(&f), "three confirmation emails today") != null);
    try testing.expectEqual(@as(u32, 3), f.world.users.contact_mails);
    // Removing needs the box ticked, then clears both.
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try postText(&buffer, "/account/contact/remove", site_origin, planted_cookie, "")));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try postText(&buffer, "/account/contact/remove", site_origin, planted_cookie, "confirm=yes")));
    try testing.expectEqualStrings("/account", f.field("Location: ").?);
    try testing.expectEqualStrings("contact.removed", f.world.users.audit_action[0..f.world.users.audit_action_len]);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "<p>You have no confirmed address.</p>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "Waiting for you") == null);
    try testing.expect(contactsFree(&f));
}

test "login: a contact form from another site, with no session, by the wrong pilot or late changes nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.login.settings.mail_daily_max = 300;
    const user = try plantUser(&f);
    var buffer: [1024]u8 = undefined;
    const paths = [_][]const u8{ "/account/contact", "/account/contact/remove", "/contact/confirm" };
    for (paths) |path| {
        // Another site's Origin first, whatever else; then the session.
        for ([_][]const u8{ "", "Origin: https://evil.example\r\n" }) |origin| {
            try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, try postText(&buffer, path, origin, planted_cookie, "")));
        }
        try testing.expectEqual(http_response.Status.see_other, try f.ask(0, try postText(&buffer, path, site_origin, "", "")));
        try testing.expectEqualStrings("/", f.field("Location: ").?);
    }
    // Fields judged after the session: an address the rules refuse is 400; a token no link
    // carries says the link changed nothing.
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=not-an-address")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try confirmText(&buffer, planted_cookie, "short")));
    try testing.expect(std.mem.find(u8, body(&f), "This link changed nothing") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, "GET /contact?t=short HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expect(std.mem.find(u8, body(&f), "This link changed nothing") != null);
    // Postgres refusing: 503, or the limit it names.
    f.world.users.contact_refusal = "57014";
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=ann%40example.org")));
    f.world.users.contact_refusal = "UM002";
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=ann%40example.org")));
    try testing.expect(std.mem.find(u8, body(&f), "as many emails as it sends one person in a day") != null);
    f.world.users.contact_refusal = "57014";
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(1, account_text));
    try testing.expectEqual(@as(u32, 0), f.world.users.contact_mails);
    // Another pilot holding the link: their own session finds nothing of theirs waiting.
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=ann%40example.org")));
    const token = try mailedToken(&f, user, "ann@example.org");
    const other_id: session.Id = @splat('R');
    const other = f.world.users.newUser(90000002).?;
    try testing.expect(f.world.users.link(90000002, other, "hashB", "Bo Cee"));
    var value: [32]u8 = undefined;
    f.world.put(&session.keyFor(&other_id), try std.fmt.bufPrint(&value, "{d} Bo Cee", .{other}));
    const other_cookie = "Cookie: __Host-session=" ++ other_id ++ "\r\n";
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, try confirmText(&buffer, other_cookie, &token)));
    try testing.expect(std.mem.find(u8, body(&f), "This link changed nothing") != null);
    // A link that has ended changes nothing either, in the same words.
    f.world.users.contactRow(user).?.live = false;
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, try confirmText(&buffer, planted_cookie, &token)));
    try testing.expect(std.mem.find(u8, body(&f), "This link changed nothing") != null);
    try testing.expect(f.world.users.contactRow(user).?.confirmed == null);
    // Only POST; the link's page only GET and HEAD.
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, "GET /account/contact HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("POST", f.field("Allow: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, "POST /contact HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
    try testing.expect(contactsFree(&f));
}

test "login: a stored address the page can't show can still be removed, and the day's cap holds" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.login.settings.mail_daily_max = 2;
    const user = try plantUser(&f);
    var buffer: [1024]u8 = undefined;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=ann%40example.org")));
    // A link that ended hides the address, but the removal stays on offer.
    f.world.users.contactRow(user).?.live = false;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "Waiting for you") == null);
    try testing.expect(std.mem.find(u8, body(&f), "action=\"/account/contact/remove\"") != null);
    // A row the app refuses still shows the page, with only the removal.
    f.world.users.contactRow(user).?.pending.?.len = 2;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "action=\"/account/contact/remove\"") != null);
    try testing.expect(std.mem.find(u8, body(&f), "ann@") == null);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try postText(&buffer, "/account/contact/remove", site_origin, planted_cookie, "confirm=yes")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "action=\"/account/contact/remove\"") == null);
    // The install's cap from the config reaches the queue: the third email that day is held.
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=bee%40example.org")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=cee%40example.org")));
    try testing.expect(std.mem.find(u8, body(&f), "as many emails as it sends in a day") != null);
    try testing.expectEqual(@as(u32, 2), f.world.users.contact_mails);
    // The page buffer keeps no address once its answer is written.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, f.login.characters_buffer, "bee@example.org") == null);
    try testing.expect(contactsFree(&f));
}

test "login: another pilot with an address of their own waiting can't confirm with someone else's link" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.login.settings.mail_daily_max = 300;
    const user = try plantUser(&f);
    var buffer: [1024]u8 = undefined;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=ann%40example.org")));
    const token = try mailedToken(&f, user, "ann@example.org");
    const other_id: session.Id = @splat('R');
    const other = f.world.users.newUser(90000002).?;
    try testing.expect(f.world.users.link(90000002, other, "hashB", "Bo Cee"));
    var value: [32]u8 = undefined;
    f.world.put(&session.keyFor(&other_id), try std.fmt.bufPrint(&value, "{d} Bo Cee", .{other}));
    const other_cookie = "Cookie: __Host-session=" ++ other_id ++ "\r\n";
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, other_cookie, "address=bo%40example.org")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, try confirmText(&buffer, other_cookie, &token)));
    try testing.expect(std.mem.find(u8, body(&f), "This link changed nothing") != null);
    try testing.expect(f.world.users.contactRow(other).?.confirmed == null);
    try testing.expect(f.world.users.contactRow(user).?.confirmed == null);
    try testing.expect(contactsFree(&f));
}
