//! Tests of the My characters pages through the login (login_my_characters.zig), against the
//! stand-in Postgres, which keeps characters and tokens but nothing read.

const std = @import("std");
const testing = std.testing;
const http_response = @import("http_response.zig");
const login_type = @import("login.zig");
const login_test = @import("login_test.zig");
const login_groups_test = @import("login_groups_test.zig");

const Fixture = login_test.Fixture;
const body = login_test.body;
const plantUser = login_test.plantUser;
const plantPerson = login_groups_test.plantPerson;
const get = login_groups_test.groupGet;

fn minesFree(f: *const Fixture) bool {
    for (f.login.mines) |*held| if (!held.free()) return false;
    return true;
}

test "login: My characters lists the person's characters grouped by label, and says why each part is missing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000003, user, "hashC", "Cid <Dee>"));
    f.world.users.setLabel(90000003, "Alts");
    _ = try plantPerson(&f, 90000009, "Zed Other");
    try testing.expectEqual(login_type.Route.my_characters, f.login.match("/my-characters?sort=wallet").?);
    try testing.expectEqual(login_type.Route.my_characters, f.login.match("/my-characters/90000001").?);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, get("/my-characters")));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "<a href=\"/my-characters/90000001\">Ann Bee</a>") != null);
    // Names are escaped, and the labelled group comes before "No label".
    const alts = std.mem.find(u8, page, "<th colspan=\"11\">Alts</th>").?;
    const cid = std.mem.find(u8, page, "Cid &lt;Dee&gt;").?;
    const none = std.mem.find(u8, page, "No label").?;
    try testing.expect(alts < cid and cid < none);
    try testing.expect(std.mem.find(u8, page, "Zed Other") == null);
    try testing.expect(std.mem.find(u8, page, "not ticked") != null);
    try testing.expect(std.mem.find(u8, page, "Times are in UTC") != null);
    try testing.expect(std.mem.find(u8, page, "http-equiv=\"refresh\"") == null);
    try testing.expect(std.mem.find(u8, page, "Characters: 2. Skill points: 0. Wallets: 0.00 ISK.") != null);
    // Ticked, with no token: every part needs a grant, the industry jobs too.
    f.world.users.userRow(user).?.features = (1 << 1) | (1 << 7);
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, get("/my-characters")));
    try testing.expect(std.mem.find(u8, body(&f), "not ticked") == null);
    try testing.expect(std.mem.find(u8, body(&f), "needs a grant") != null);
    try testing.expect(minesFree(&f));
}

test "login: another person's character is 404, as one that doesn't exist; the pilot's own opens" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    _ = try plantPerson(&f, 90000009, "Zed Other");
    try testing.expectEqual(http_response.Status.not_found, try f.ask(0, get("/my-characters/90000009")));
    try testing.expectEqual(http_response.Status.not_found, try f.ask(1, get("/my-characters/90000077")));
    try testing.expectEqual(http_response.Status.not_found, try f.ask(2, get("/my-characters/0")));
    try testing.expectEqual(http_response.Status.not_found, try f.ask(3, get("/my-characters/x")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, get("/my-characters/90000001")));
    try testing.expect(std.mem.find(u8, body(&f), "<h1>Ann Bee</h1>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<h2>Skills</h2>") != null);
    try testing.expect(minesFree(&f));
}

test "login: My characters with no session goes home, and takes only GET and HEAD" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /my-characters HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(1, "POST /my-characters HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
    try testing.expect(minesFree(&f));
}
