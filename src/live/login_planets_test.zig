//! Tests of the planet planners through the login (planets_page.zig): a page for anyone
//! signed in, worked out from the book and the address alone.

const std = @import("std");
const testing = std.testing;
const http_response = @import("http_response.zig");
const login_type = @import("login.zig");
const login_test = @import("login_test.zig");
const login_groups_test = @import("login_groups_test.zig");

const Fixture = login_test.Fixture;
const body = login_test.body;
const plantUser = login_test.plantUser;
const get = login_groups_test.groupGet;

test "login: the planet planners open for anyone signed in, with the address's choices" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    try testing.expectEqual(login_type.Route.planets, f.login.match("/planets/plan?p=9848&n=72").?);
    try testing.expectEqual(@as(?login_type.Route, null), f.login.match("/planets/plan/1"));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, get("/planets/plan?n=72&have=lava")));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "<h1>Planets</h1>") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"n\" min=\"1\" max=\"1000000\" required value=\"72\"") != null);
    try testing.expect(std.mem.find(u8, page, "value=\"lava\" checked> Lava") != null);
    try testing.expectEqual(@as(u64, 1), f.login.counts.planets);
}

test "login: the planet planners with no session go home, and take only GET and HEAD" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /planets/plan HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(1, "POST /planets/plan HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
}

test "login: the planets page lists the person's characters and says why none is shown" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000003, user, "hashC", "Cid <Dee>"));
    _ = try login_groups_test.plantPerson(&f, 90000009, "Zed Other");
    try testing.expectEqual(login_type.Route.colonies, f.login.match("/planets").?);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, get("/planets")));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "Cid &lt;Dee&gt;: not shown, not ticked.") != null);
    try testing.expect(std.mem.find(u8, page, "Zed Other") == null);
    try testing.expect(std.mem.find(u8, page, "No colonies to show.") != null);
    try testing.expect(std.mem.find(u8, page, "<a href=\"/planets/plan\">") != null);
    // Ticked, with no token: each needs a grant.
    f.world.users.userRow(user).?.features = 1 << 4;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, get("/planets")));
    try testing.expect(std.mem.find(u8, body(&f), "Cid &lt;Dee&gt;: not shown, needs a grant.") != null);
    for (f.login.colonies) |*held| try testing.expect(held.free());
    try testing.expectEqual(@as(u64, 2), f.login.counts.colonies);
}

test "login: the planets page with no session goes home" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /planets HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
}
