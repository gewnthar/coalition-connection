//! Tests of the contracts and projects pages through the login (login_contracts.zig): the
//! person's own characters, why none is shown, and the filter kept in the form.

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

test "login: the contracts page lists the person's characters and says why none is shown" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000003, user, "hashC", "Cid <Dee>"));
    _ = try login_groups_test.plantPerson(&f, 90000009, "Zed Other");
    try testing.expectEqual(login_type.Route.contracts, f.login.match("/contracts").?);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, get("/contracts?character=90000003&type=courier&state=open")));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "<h1>Contracts</h1>") != null);
    try testing.expect(std.mem.find(u8, page, "Cid &lt;Dee&gt;: not shown, not ticked.") != null);
    try testing.expect(std.mem.find(u8, page, "Zed Other") == null);
    try testing.expect(std.mem.find(u8, page, "<option value=\"90000003\" selected>Cid &lt;Dee&gt;</option>") != null);
    try testing.expect(std.mem.find(u8, page, "<option value=\"courier\" selected>Courier</option>") != null);
    try testing.expect(std.mem.find(u8, page, "<option value=\"open\" selected>Open and in progress</option>") != null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, page, "<p>None to show.</p>"));
    try testing.expect(!@import("../html/layout.zig").formsNest(page));
    // Ticked, with no token: each needs a grant.
    f.world.users.userRow(user).?.features = 1 << 5;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, get("/contracts")));
    try testing.expect(std.mem.find(u8, body(&f), "Cid &lt;Dee&gt;: not shown, needs a grant.") != null);
    for (f.login.contracts) |*held| try testing.expect(held.free());
    try testing.expectEqual(@as(u64, 2), f.login.counts.contracts);
}

test "login: the projects page has its own tick, and keeps nothing after it is written" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expectEqual(login_type.Route.contracts, f.login.match("/projects").?);
    f.world.users.userRow(user).?.features = 1 << 5;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, get("/projects")));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "<h1>Corporation projects</h1>") != null);
    // The contracts tick isn't the projects one.
    try testing.expect(std.mem.find(u8, page, ": not shown, not ticked.") != null);
    try testing.expect(std.mem.find(u8, page, "<form") == null);
    for (f.login.contracts) |*held| try testing.expect(held.free());
}

test "login: the contracts page with no session goes home, and takes only GET and HEAD" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /contracts HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(1, "POST /projects HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
}
