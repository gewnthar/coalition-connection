//! Tests of the mercenary dens page through the login (login_dens.zig): the person's own
//! characters, and why none is shown.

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

test "login: the dens page lists the person's characters and says why none is shown" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000003, user, "hashC", "Cid <Dee>"));
    _ = try login_groups_test.plantPerson(&f, 90000009, "Zed Other");
    try testing.expectEqual(login_type.Route.dens, f.login.match("/dens").?);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, get("/dens")));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "<h1>Mercenary dens</h1>") != null);
    try testing.expect(std.mem.find(u8, page, "Cid &lt;Dee&gt;: not shown, not ticked.") != null);
    try testing.expect(std.mem.find(u8, page, "Zed Other") == null);
    try testing.expect(std.mem.find(u8, page, "No mercenary dens to show.") != null);
    // Ticked, with no token: each needs a grant.
    f.world.users.userRow(user).?.features = 1 << 8;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, get("/dens")));
    try testing.expect(std.mem.find(u8, body(&f), "Cid &lt;Dee&gt;: not shown, needs a grant.") != null);
    for (f.login.dens) |*held| try testing.expect(held.free());
    try testing.expectEqual(@as(u64, 2), f.login.counts.dens);
}

test "login: the dens page with no session goes home, and takes only GET and HEAD" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /dens HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(1, "POST /dens HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
}
