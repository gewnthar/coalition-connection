//! Tests of the characters page and its forms (login_characters.zig).

const std = @import("std");
const testing = std.testing;
const http_request = @import("http_request.zig");
const http_response = @import("http_response.zig");
const login_type = @import("login.zig");
const world_type = @import("login_world.zig");
const session = @import("../sessions/session.zig");
const login_test = @import("login_test.zig");

const Fixture = login_test.Fixture;
const altRow = login_test.altRow;
const altRowLabelled = login_test.altRowLabelled;
const body = login_test.body;
const listsFree = login_test.listsFree;
const logout_form = login_test.logout_form;
const mainRow = login_test.mainRow;
const plantUser = login_test.plantUser;
const planted_cookie = login_test.planted_cookie;
const planted_id = login_test.planted_id;
const sessionCookie = login_test.sessionCookie;
const ticks_max = login_test.ticks_max;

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
    try testing.expect(std.mem.find(u8, body(&f), "<h2>Pages</h2>\n<p><a href=\"/characters\">Your characters</a></p>\n" ++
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
        "<p><a href=\"/account\">Your account: timezone and when you play</a></p>\n") != null);
    const page = try std.fmt.bufPrint(&buffer, "GET /characters HTTP/1.1\r\nHost: a\r\n{s}\r\n", .{line});
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, page));
    // The vectors' token was granted one known scope, so its character holds a token.
    const id = comptime std.fmt.comptimePrint("{d}", .{world_type.character_id});
    const row = comptime mainRow(world_type.character_name, id, "");
    const with_access = comptime row[0 .. row.len - "</li>\n".len] ++ " <form method=\"post\" action=\"/characters/access\">" ++
        "<button type=\"submit\" name=\"character\" value=\"" ++ id ++ "\">Remove access</button></form></li>\n";
    try testing.expect(std.mem.find(u8, body(&f), comptime "<ul>\n" ++ with_access ++ "</ul>\n") != null);
    try testing.expectEqual(@as(i64, 1), f.world.users.tokenRow(world_type.character_id).?.scopes);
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

pub const site_origin = "Origin: https://auth.example.org\r\n";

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
pub fn removeText(buffer: *[512]u8, origin: []const u8, cookie: []const u8, form: []const u8) ![]const u8 {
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
    try testing.expect(std.mem.find(u8, body(&f), "<li><h2>") == null);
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

fn featuresText(buffer: *[512]u8, path: []const u8, origin: []const u8, form: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "POST {s} HTTP/1.1\r\nHost: a\r\n{s}{s}" ++
        "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}", .{ path, origin, planted_cookie, form.len, form });
}

test "login: chosen features show on every character, a grant asks for them, and access is removed" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000002, user, "hashB", "Bob Cee"));
    f.world.users.plantToken(90000002);
    f.world.users.tokenRow(90000002).?.scopes = 0b11111;
    var buffer: [512]u8 = undefined;
    const page = "GET /characters HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n";
    // Nothing chosen: no box ticked, no state on any row, but a token can still go.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, page));
    try testing.expect(std.mem.find(u8, body(&f), "name=\"feature\" value=\"1\">") != null);
    try testing.expect(std.mem.find(u8, body(&f), "needs a grant") == null);
    try testing.expect(std.mem.find(u8, body(&f), "<a href=\"/login\">Add a character</a>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "name=\"character\" value=\"90000002\">Remove access") != null);
    try testing.expect(std.mem.find(u8, body(&f), "esi-wallet.read_character_wallet.v1") != null);

    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try featuresText(&buffer, "/characters/features", site_origin, "feature=1")));
    try testing.expectEqualStrings("/characters", f.field("Location: ").?);
    try testing.expectEqual(@as(i64, 0b10), f.world.users.userRow(user).?.features);
    try testing.expectEqual(@as(u32, 1), f.world.users.audits);
    try testing.expectEqualStrings("feature.chosen", f.world.users.audit_action[0..f.world.users.audit_action_len]);
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, page));
    try testing.expect(std.mem.find(u8, body(&f), "name=\"feature\" value=\"1\" checked>") != null);
    // The main holds no token and needs a grant; the alt's token covers the feature.
    const ann = comptime "<span>My characters: needs a grant</span> <form method=\"get\" action=\"/login\">" ++
        "<input type=\"hidden\" name=\"features\" value=\"2\"> <button type=\"submit\">Grant</button>";
    try testing.expect(std.mem.find(u8, body(&f), ann) != null);
    try testing.expect(std.mem.find(u8, body(&f), "<span>My characters: granted</span> <form method=\"post\" action=\"/characters/access\">") != null);
    try testing.expect(std.mem.find(u8, body(&f), "name=\"features\" value=\"2\"> <button type=\"submit\">Add a character") != null);
    // A token short of a chosen feature: its Grant asks for the scopes it holds too.
    f.world.users.tokenRow(90000002).?.scopes = 0b1;
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, page));
    try testing.expect(std.mem.find(u8, body(&f), "value=\"2\"><input type=\"hidden\" name=\"scopes\" value=\"1\"> <button type=\"submit\">Grant") != null);
    f.world.users.tokenRow(90000002).?.scopes = 0b11111;

    // Remove access takes the token, logged; another's character or none is refused.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try featuresText(&buffer, "/characters/access", site_origin, "character=90000002")));
    try testing.expect(f.world.users.tokenRow(90000002) == null);
    try testing.expectEqual(@as(u32, 2), f.world.users.audits);
    try testing.expectEqualStrings("access.removed", f.world.users.audit_action[0..f.world.users.audit_action_len]);
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, try featuresText(&buffer, "/characters/access", site_origin, "character=90000009")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, try featuresText(&buffer, "/characters/access", site_origin, "x=1")));
    // A character of theirs with no token: nothing to remove, nothing logged.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, try featuresText(&buffer, "/characters/access", site_origin, "character=90000002")));
    try testing.expectEqual(@as(u32, 2), f.world.users.audits);

    // A form naming anything but known features, once each, is refused; another site too.
    for ([_][]const u8{ "feature=10", "feature=1&feature=1", "x=1", "feature=", "feature=01x", "feature=1&" }) |form| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, try featuresText(&buffer, "/characters/features", site_origin, form)));
    }
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, try featuresText(&buffer, "/characters/features", "Origin: https://evil.example\r\n", "")));
    try testing.expectEqual(@as(i64, 0b10), f.world.users.userRow(user).?.features);
    // No box ticked drops every feature.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try featuresText(&buffer, "/characters/features", site_origin, "")));
    try testing.expectEqual(@as(i64, 0), f.world.users.userRow(user).?.features);
    try testing.expectEqualStrings("feature.dropped", f.world.users.audit_action[0..f.world.users.audit_action_len]);
    // Features posted: one choice, six refused, one from another site, one emptied; and
    // four removals.
    try testing.expectEqual(@as(u64, 1 + 6 + 1 + 1 + 4), f.login.counts.features);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(0, "GET /characters/features HTTP/1.1\r\nHost: a\r\n\r\n"));
}

test "login: the features form's body is read field by field" {
    const characters = @import("login_characters.zig");
    try testing.expectEqual(@as(?u64, 0), characters.featuresOfForm(""));
    try testing.expectEqual(@as(?u64, 0b10), characters.featuresOfForm("feature=1"));
    try testing.expectEqual(@as(?u64, 0b110), characters.featuresOfForm("feature=1&feature=2"));
    for ([_][]const u8{ "feature=0", "feature=10", "feature=63", "feature=100", "feature=1&feature=1", "&", "feature=1&x=2", "Feature=1" }) |text| {
        try testing.expectEqual(@as(?u64, null), characters.featuresOfForm(text));
    }
}

/// A training plan form's post to `path`, with `origin` and `cookie` lines and `form`.
fn planText(buffer: *[1024]u8, comptime path: []const u8, origin: []const u8, cookie: []const u8, form: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "POST " ++ path ++ " HTTP/1.1\r\nHost: a\r\n{s}{s}" ++
        "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}", .{ origin, cookie, form.len, form });
}

test "login: a training plan's add and remove go to the character's page, and a bad form or another's character is refused" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000002, user, "hashB", "Bob Cee"));
    const other = f.world.users.newUser(90000004).?;
    try testing.expect(f.world.users.link(90000004, other, "hashO", "Abe Other"));
    var buffer: [1024]u8 = undefined;
    // An add, its goal's dots and underscore as a browser may escape them, and a remove.
    const adds = [_][]const u8{ "character=90000002&type=587&goal=1_3380-5.3387-4", "character=90000002&type=0&goal=6%5F24625-4", "goal=5_3380-1&type=587&character=90000002" };
    for (adds) |form| {
        try testing.expectEqual(http_response.Status.see_other, try f.ask(0, try planText(&buffer, "/training/add", site_origin, planted_cookie, form)));
        try testing.expectEqualStrings("/my-characters/90000002", f.field("Location: ").?);
    }
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try planText(&buffer, "/training/remove", site_origin, planted_cookie, "character=90000002&skill=3380&level=5")));
    try testing.expectEqualStrings("/my-characters/90000002", f.field("Location: ").?);
    // Another site: 403. A form the rules refuse: 400 before the job.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(2, try planText(&buffer, "/training/add", "Origin: https://evil.example\r\n", planted_cookie, adds[0])));
    const bad = [_][]const u8{
        "character=90000002&type=587",
        "character=90000002&type=587&goal=1-3380-5",
        "character=90000002&type=587&goal=7_3380-5",
        "character=90000002&type=587&goal=0_3380-5",
        "character=90000002&type=587&goal=6_3380-5",
        "character=90000002&type=0&goal=1_3380-5",
        "character=90000002&type=587&goal=1_3380-6",
        "character=90000002&type=587&goal=1_",
        "character=90000002&type=x&goal=1_3380-5",
        "character=2147483648&type=587&goal=1_3380-5",
    };
    for (bad) |form| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(2, try planText(&buffer, "/training/add", site_origin, planted_cookie, form)));
    }
    for ([_][]const u8{ "character=90000002&skill=3380", "character=90000002&skill=3380&level=0", "character=90000002&skill=0&level=1" }) |form| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(3, try planText(&buffer, "/training/remove", site_origin, planted_cookie, form)));
    }
    // Another person's character, or one nobody holds: 400 after the job.
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(3, try planText(&buffer, "/training/add", site_origin, planted_cookie, "character=90000004&type=587&goal=1_3380-1")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(3, try planText(&buffer, "/training/remove", site_origin, planted_cookie, "character=90000009&skill=3380&level=1")));
    // No session: home. Only POST.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try planText(&buffer, "/training/add", site_origin, "", adds[0])));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, "GET /training/add HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqual(@as(u64, adds.len + 1 + 1 + bad.len + 3 + 2 + 1 + 1), f.login.counts.plans);
    try testing.expectEqual(@as(u32, 0), f.login.activeCount());
    try testing.expect(choicesFree(&f));
}
