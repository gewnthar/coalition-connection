//! Tests of the industry overview through the login (industry_page.zig), on the stand-in
//! Postgres, which keeps no skills, jobs or colonies.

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

test "login: the industry overview lists the person's characters and says why each part is missing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000003, user, "hashC", "Cid <Dee>"));
    _ = try login_groups_test.plantPerson(&f, 90000009, "Zed Other");
    try testing.expectEqual(login_type.Route.industry, f.login.match("/industry").?);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, get("/industry")));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "<h1>Industry</h1>") != null);
    try testing.expect(std.mem.find(u8, page, "<summary><strong>Cid &lt;Dee&gt;</strong>") != null);
    try testing.expect(std.mem.find(u8, page, "Manufacturing: skills not ticked; jobs not ticked") != null);
    try testing.expect(std.mem.find(u8, page, "Planets: skills not ticked; colonies not ticked") != null);
    try testing.expect(std.mem.find(u8, page, "Zed Other") == null);
    try testing.expect(std.mem.find(u8, page, "<a href=\"/industry\">Industry</a>") != null);
    // Ticked, with no token: each needs a grant.
    f.world.users.userRow(user).?.features = (1 << 1) | (1 << 4) | (1 << 7);
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, get("/industry")));
    try testing.expect(std.mem.find(u8, body(&f), "Science: skills needs a grant; jobs needs a grant") != null);
    try testing.expect(std.mem.find(u8, body(&f), "Planets: skills needs a grant; colonies needs a grant") != null);
    for (f.login.industry) |*held| try testing.expect(held.free());
    try testing.expectEqual(@as(u64, 2), f.login.counts.industry);
}

test "login: the industry overview with no session goes home, and takes only GET and HEAD" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /industry HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(1, "POST /industry HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
}
