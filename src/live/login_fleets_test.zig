//! Tests of the fleets page through the login (login_fleets.zig): who may record, a
//! Record's checks in order, a join link's page, and the forms' refusals.

const std = @import("std");
const testing = std.testing;
const http_response = @import("http_response.zig");
const login_type = @import("login.zig");
const login_test = @import("login_test.zig");
const login_groups_test = @import("login_groups_test.zig");
const admin = @import("../admin/root.zig");

const Fixture = login_test.Fixture;
const body = login_test.body;
const plantUser = login_test.plantUser;
const get = login_groups_test.groupGet;
const post = login_groups_test.groupPost;

fn has(f: *Fixture, part: []const u8) bool {
    return std.mem.find(u8, body(f), part) != null;
}

test "login: the fleets page tells a pilot who isn't a commander who may record" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    try testing.expectEqual(login_type.Route.fleets, f.login.match("/fleets").?);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, get("/fleets")));
    try testing.expect(has(&f, "<h1>Fleets</h1>"));
    try testing.expect(has(&f, "Recording fleets is for fleet commanders"));
    try testing.expect(!has(&f, "<select"));
    for (f.login.fleets) |*held| try testing.expect(held.free());
}

test "login: a first admin is a commander, offered a grant until a token holds the fleet scope" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    f.login.settings.first_admins = try admin.FirstAdmins.parse("90000001");
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, get("/fleets")));
    try testing.expect(has(&f, "None of your characters has fleet access yet"));
    try testing.expect(has(&f, "Ann Bee: no fleet access yet"));
    try testing.expect(has(&f, "name=\"scopes\" value=\"0\">"));
    // A token without the fleet scope: the Record says so, and asks for no read.
    f.world.users.plantToken(90000001);
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, post("/fleets/do", "do=record&character=90000001&name=Home")));
    try testing.expect(has(&f, "That character has no fleet access yet"));
    // Another person's character is refused as not theirs, before the scope.
    _ = try login_groups_test.plantPerson(&f, 90000009, "Zed Other");
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, post("/fleets/do", "do=record&character=90000009&name=Home")));
    try testing.expect(has(&f, "That character isn&#39;t one of yours") or has(&f, "That character isn't one of yours"));
    for (f.login.fleets) |*held| try testing.expect(held.free());
    try testing.expectEqual(@as(u64, 3), f.login.counts.fleets);
}

test "login: a Record by someone who isn't a commander is refused first" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, post("/fleets/do", "do=record&character=90000001&name=Home")));
    try testing.expect(has(&f, "Recording fleets is for fleet commanders."));
}

test "login: a join link opens a button and stores nothing; a bad key is not found" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    const key = "ab" ++ "00112233445566778899aabbccddeeff00112233445566778899aabbccddee";
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, get("/fleets/join?key=" ++ key)));
    try testing.expect(has(&f, "name=\"key\" value=\"" ++ key ++ "\">"));
    try testing.expect(has(&f, "Count me in"));
    try testing.expectEqual(http_response.Status.not_found, try f.ask(1, get("/fleets/join?key=00")));
    for (f.login.fleets) |*held| try testing.expect(held.free());
}

test "login: the fleets forms take only POST from the site, and a bad form is refused" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, post("/fleets/do", "do=record&character=0&name=x")));
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(1, "POST /fleets/do HTTP/1.1\r\nHost: a\r\nOrigin: https://evil.example\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(2, get("/fleets/do")));
    try testing.expectEqualStrings("POST", f.field("Allow: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, "POST /fleets HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /fleets HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
}

test "login: only a first admin gives the fleet commander permission, and its page leads back" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    // Not a first admin: the statement refuses, and the page says so.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, post("/fleets/do", "do=commander&user=7&change=give")));
    try testing.expect(has(&f, "Only an admin may give or take the fleet commander permission."));
    try testing.expect(has(&f, "name=\"id\" value=\"7\">Back to their page"));
    f.login.settings.first_admins = try admin.FirstAdmins.parse("90000001");
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, post("/fleets/do", "do=commander&user=7&change=give")));
    try testing.expect(has(&f, "They may record fleets now."));
    // The stand-in keeps no commanders' rows: a take finds nothing to take.
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, post("/fleets/do", "do=commander&user=7&change=take")));
    try testing.expect(has(&f, "It was so already, so nothing changed."));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(3, post("/fleets/do", "do=commander&user=7&change=maybe")));
    for (f.login.fleets) |*held| try testing.expect(held.free());
}
