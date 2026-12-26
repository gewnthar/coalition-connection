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
