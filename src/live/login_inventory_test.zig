//! Tests of the inventory page through the login (login_inventory.zig), against the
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

fn inventoriesFree(f: *const Fixture) bool {
    for (f.login.inventories) |*held| if (!held.free()) return false;
    return true;
}

test "login: the inventory page lists the person's characters and says why none is shown" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expect(f.world.users.link(90000003, user, "hashC", "Cid <Dee>"));
    _ = try plantPerson(&f, 90000009, "Zed Other");
    try testing.expectEqual(login_type.Route.inventory, f.login.match("/inventory?q=ore").?);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, get("/inventory")));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "<option value=\"90000001\">Ann Bee</option>") != null);
    try testing.expect(std.mem.find(u8, page, "Cid &lt;Dee&gt;: not shown, not ticked.") != null);
    try testing.expect(std.mem.find(u8, page, "Zed Other") == null);
    try testing.expect(std.mem.find(u8, page, "No items to show.") != null);
    // Ticked, with no token: each needs a grant.
    f.world.users.userRow(user).?.features = 1 << 3;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, get("/inventory?character=90000009&q=a+b")));
    try testing.expect(std.mem.find(u8, body(&f), "Ann Bee: not shown, needs a grant.") != null);
    try testing.expect(std.mem.find(u8, body(&f), "Zed Other") == null);
    try testing.expect(inventoriesFree(&f));
}

test "login: an inventory search past its limits is refused with a note, and reads no rows" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, get("/inventory?q=a+b+c+d+e+f")));
    try testing.expect(std.mem.find(u8, body(&f), "A search is at most 100 bytes of text and 5 words.") != null);
    try testing.expect(std.mem.find(u8, body(&f), "No items to show.") == null);
    try testing.expect(inventoriesFree(&f));
}

test "login: the inventory page with no session goes home, and takes only GET and HEAD" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /inventory HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(1, "POST /inventory HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
    try testing.expect(inventoriesFree(&f));
}
