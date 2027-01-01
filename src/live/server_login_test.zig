//! The server loop with the login routes (`LoginServer`), over the scripted world in
//! login_world.zig: clients reach /login and the callback through the loop, the Valkey
//! and Postgres drivers' completions come back through it, the callback's link job goes
//! back to the login, and a stop ends both drivers too.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const constants = @import("../constants.zig");
const io = @import("../io/root.zig");
const connections = @import("connections.zig");
const server_type = @import("server.zig");
const login_type = @import("login.zig");
const world_type = @import("login_world.zig");
const keys = @import("../sso/keys.zig");
const vectors = @import("../sso/jwt_vectors.zig");
const login_wait = @import("../sessions/login_wait.zig");
const session = @import("../sessions/session.zig");
const tokens = @import("../tokens/root.zig");
const StartupAllocator = @import("../startup_allocator.zig").StartupAllocator;

const World = world_type.World;
const Server = server_type.LoginServer(World, world_type.Pool);
const Login = Server.Login;
const clients: u32 = 4;
const slots: u32 = 2;
const pg_slots: u32 = 1;
const ticks_max: u32 = 400;

const Run = struct {
    startup: StartupAllocator,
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

    fn setUp(run: *Run) !void {
        run.startup = .init(testing.allocator, 32 * 1024 * 1024);
        run.gpa = run.startup.allocator();
        run.table = try connections.Table.initReserved(run.gpa, clients + slots + pg_slots, slots + pg_slots);
        run.world = .init(&run.table, 11);
        run.pool = .{ .world = &run.world };
        run.cache = .{};
        run.outgoing = .{ .pool = &run.pool, .cache = &run.cache };
        run.driver = try Login.Driver.init(&run.startup, &run.world, &run.table, .{
            .address = io.Address.ipv4(.{ 127, 0, 0, 1 }, 6379),
            .username = "app",
            .password = "pw",
            .size = slots,
        });
        run.storage = try Server.Storage.init(&run.startup, &run.world, &run.table, .{
            .address = io.Address.ipv4(.{ 127, 0, 0, 1 }, world_type.postgres_port),
            .user = world_type.postgres_options.user,
            .database = world_type.postgres_options.database,
            .password = world_type.postgres_password,
            .size = pg_slots,
        });
        const settings = try login_type.Settings.init(vectors.client_id, "s", "https://a.example/sso/callback", vectors.now, 0);
        run.login = try Login.init(&run.startup, &run.world, &run.driver, &run.outgoing, &run.cache, run.table.capacity(), settings);
        run.server = try .init(&run.startup, &run.world, &run.table, 3, 2, .{ .login_ns = settings.timeout_ns });
        run.server.attachLogin(&run.login);
        run.server.attachStorage(&run.storage);
        try tokens.Keys.parse(&tokens.keys.testFile(1, 1), &run.token_keys);
        run.login.attachStorage(&run.storage, &run.token_keys);
        run.startup.finishStartup();
    }

    fn tearDown(run: *Run) void {
        run.startup.beginShutdown();
        run.server.deinit(run.gpa);
        run.login.deinit(run.gpa);
        run.storage.deinit(run.gpa);
        run.driver.deinit(run.gpa);
        run.table.deinit(run.gpa);
    }

    fn step(run: *Run) void {
        run.world.tick += 1;
        _ = run.server.tick();
        run.server.checkInvariants();
    }

    /// Ticks until the client that arrived `nth` among those open has been sent a whole
    /// response, or, with `closes`, until its connection is released, then returns what
    /// it was sent.
    fn response(run: *Run, nth: u32, closes: bool) ![]const u8 {
        const closed_before = run.server.counts.releases;
        var tick: u32 = 0;
        while (tick < ticks_max) : (tick += 1) {
            run.step();
            if (closes) {
                if (run.server.counts.releases > closed_before) return run.world.closed_sent[0..run.world.closed_sent_len];
                continue;
            }
            const peer = run.world.clientPeer(nth) orelse continue;
            const sent = run.world.sentTo(peer);
            // Every login answer carries no body; the page carries one.
            const head_end = std.mem.find(u8, sent, "\r\n\r\n") orelse continue;
            if (std.mem.find(u8, sent, "Content-Length: 0\r\n") != null or sent.len > head_end + 4) return sent;
        }
        return error.NeverAnswered;
    }
};

fn header(text: []const u8, prefix: []const u8) ?[]const u8 {
    const start = std.mem.find(u8, text, prefix) orelse return null;
    const end = std.mem.findPos(u8, text, start, "\r\n").?;
    return text[start + prefix.len .. end];
}

test "server with login: a client logs in through the loop, and a stop ends the driver" {
    var run: Run = undefined;
    try run.setUp();
    defer run.tearDown();
    run.world.arrive("GET /login HTTP/1.1\r\nHost: a\r\n\r\n", false);
    const redirect = try run.response(0, false);
    try testing.expect(std.mem.startsWith(u8, redirect, "HTTP/1.1 302 Found\r\n"));
    const state = header(redirect, "Set-Cookie: __Host-login=").?[0..login_wait.token_len].*;
    var buffer: [512]u8 = undefined;
    const callback = try std.fmt.bufPrint(&buffer, "GET /sso/callback?code=c&state={s} HTTP/1.1\r\nHost: a\r\n" ++
        "Cookie: __Host-login={s}\r\nConnection: close\r\n\r\n", .{ &state, &state });
    run.world.arrive(callback, false);
    const home = try run.response(1, true);
    try testing.expect(std.mem.startsWith(u8, home, "HTTP/1.1 302 Found\r\n"));
    try testing.expectEqualStrings("/", header(home, "Location: ").?);
    try testing.expect(header(home, "Set-Cookie: __Host-session=") != null);
    try testing.expectEqualStrings("close", header(home, "Connection: ").?);
    // The page names the character, with its body, through the loop.
    var page_buffer: [256]u8 = undefined;
    const page = try std.fmt.bufPrint(&page_buffer, "GET / HTTP/1.1\r\nHost: a\r\nCookie: __Host-session={s}\r\n\r\n", .{
        header(home, "Set-Cookie: __Host-session=").?[0..session.id_len],
    });
    run.world.arrive(page, false);
    const named = try run.response(1, false);
    try testing.expect(std.mem.startsWith(u8, named, "HTTP/1.1 200 OK\r\n"));
    // Nothing is set up yet: the list holds only the setup line, counting the three items,
    // none done.
    try testing.expect(std.mem.endsWith(u8, named, "<strong>Gewnthar Test</strong>.</p>\n" ++
        "<form method=\"post\" action=\"/logout\"><button type=\"submit\">Log out</button></form>\n" ++
        "<h2>What needs you</h2>\n<p><a href=\"/account\">Setup</a>: 0 of 3 done</p>\n<h2>Pages</h2>\n" ++
        "<p><a href=\"/characters\">Your characters</a></p>\n" ++
        "<p><a href=\"/my-characters\">My characters: skills, places, ships and wallets</a></p>\n" ++
        "<p><a href=\"/inventory\">Inventory: everything your characters own, and where</a></p>\n" ++
        "<p><a href=\"/blueprints\">Blueprints: every original and copy you own, and its research</a></p>\n" ++
        "<p><a href=\"/build\">Build: can I build it, and what does it take</a></p>\n" ++
        "<p><a href=\"/industry\">Industry: slots, planets, jobs and colonies of every character</a></p>\n" ++
        "<p><a href=\"/planets\">Planets: your colonies, and the planners</a></p>\n" ++
        "<p><a href=\"/dens\">Mercenary dens: your dens and the operations they offer</a></p>\n" ++
        "<p><a href=\"/contracts\">Contracts: yours and your corporations'</a></p>\n" ++
        "<p><a href=\"/projects\">Projects: your corporations' projects and their pay</a></p>\n" ++
        "<p><a href=\"/notifications\">Notifications</a></p>\n" ++
        "<p><a href=\"/account\">Your account: timezone and when you play</a></p>\n<p><a href=\"/groups\">Your groups</a></p>\n</body>\n</html>\n"));
    // Other paths still get the router's answer, beside the login's routes.
    run.world.arrive("GET /x HTTP/1.1\r\nHost: a\r\n\r\n", false);
    try testing.expect(std.mem.startsWith(u8, try run.response(2, false), "HTTP/1.1 404 Not Found\r\n"));
    try testing.expectEqual(@as(u64, 3), run.server.counts.login_waits);
    try testing.expectEqual(@as(u64, 1), run.login.counts.sessions);
    // The stop closes the idle clients, then stops the driver once no wait is left; the
    // last client ends the accept in flight.
    run.server.stop();
    run.world.arrive("", true);
    var tick: u32 = 0;
    while (!run.server.finished()) : (tick += 1) {
        try testing.expect(tick < ticks_max);
        run.step();
    }
    try testing.expect(run.driver.finished() and run.storage.finished());
    try testing.expectEqual(@as(u32, 0), run.table.count());
    // The callback's link made the character a user's main in Postgres.
    try testing.expectEqual(@as(i64, 1), run.world.users.characterRow(world_type.character_id).?.user);
}

test "server with login: a stop waits for a stalled callback's 503 at the timeout, then for its exchange" {
    var run: Run = undefined;
    try run.setUp();
    defer run.tearDown();
    run.pool.stalled = true;
    run.world.arrive("GET /login HTTP/1.1\r\nHost: a\r\n\r\n", false);
    _ = try run.response(0, false);
    const state = header(run.world.sentTo(run.world.clientPeer(0).?), "Set-Cookie: __Host-login=").?[0..login_wait.token_len].*;
    var buffer: [512]u8 = undefined;
    const callback = try std.fmt.bufPrint(&buffer, "GET /sso/callback?code=c&state={s} HTTP/1.1\r\nHost: a\r\n" ++
        "Cookie: __Host-login={s}\r\n\r\n", .{ &state, &state });
    run.world.arrive(callback, false);
    // The callback reaches the exchange, which stalls.
    var tick: u32 = 0;
    while (run.login.activeCount() == 0 or run.pool.exchanges == 0) : (tick += 1) {
        try testing.expect(tick < ticks_max);
        run.step();
    }
    try testing.expectEqual(@as(u32, 1), run.login.activeCount());
    // The stop closes the idle client but not the waiting one, which is answered 503 at
    // the login's timeout; the driver stops only then, and the server finishes only once
    // the exchange comes back.
    run.server.stop();
    run.world.arrive("", true);
    const timeout_ticks: u32 = @intCast(constants.login_request_timeout_ns / constants.tick_ns);
    tick = 0;
    while (run.login.activeCount() > 0) : (tick += 1) {
        try testing.expect(tick <= timeout_ticks + ticks_max);
        run.step();
    }
    try testing.expectEqual(@as(u64, 1), run.login.counts.timed_out);
    // Answered 503, and written into a response.
    try testing.expectEqual(@as(u64, 1), run.login.counts.unavailable);
    try testing.expect(!run.login.finished());
    run.pool.stalled = false;
    tick = 0;
    while (!run.server.finished()) : (tick += 1) {
        try testing.expect(tick < ticks_max);
        run.step();
    }
    try testing.expectEqual(@as(u64, 1), run.login.counts.stale);
    // The redirect and the 503 both went out whole before the end.
    try testing.expectEqual(@as(u64, 2), run.server.counts.responses);
}
