//! Tests of the shopping lists pages through the login (login_shopping.zig): making and
//! changing a list, a paste with lines that name nothing, another person's list, the
//! limit of lists, and the forms' refusals.

const std = @import("std");
const testing = std.testing;
const http_response = @import("http_response.zig");
const login_type = @import("login.zig");
const login_test = @import("login_test.zig");
const login_groups_test = @import("login_groups_test.zig");
const shopping = @import("../users/shopping.zig");

const Fixture = login_test.Fixture;
const body = login_test.body;
const plantUser = login_test.plantUser;
const get = login_groups_test.groupGet;
const post = login_groups_test.groupPost;

fn has(f: *Fixture, part: []const u8) bool {
    return std.mem.find(u8, body(f), part) != null;
}

fn allFree(f: *Fixture) !void {
    for (f.login.shopping) |*held| try testing.expect(held.free());
}

test "login: a pilot makes a list, pastes into it, changes an amount and sees it" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    try testing.expectEqual(login_type.Route.shopping_lists, f.login.match("/lists").?);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, get("/lists")));
    try testing.expect(has(&f, "<h1>Shopping lists</h1>"));
    try testing.expect(has(&f, "<a href=\"/lists\">Shopping lists</a>"));
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, post("/lists/do", "do=make&name=Rorqual+fuel")));
    try testing.expect(has(&f, "Made the list."));
    // The same thing twice adds up; a line naming nothing is shown back.
    const paste = "do=paste&list=1&paste=Tritanium%0910%0D%0Atritanium+5%0D%0ANo+Such+Ore%093";
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, post("/lists/do", paste)));
    try testing.expect(has(&f, "Added to the list."));
    try testing.expect(has(&f, "No Such Ore"));
    try testing.expectEqual(http_response.Status.ok, try f.ask(3, get("/lists/1")));
    try testing.expect(has(&f, "<h1>Rorqual fuel"));
    try testing.expect(has(&f, "Tritanium\t15\n"));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, post("/lists/do", "do=amount&list=1&type=34&amount=400")));
    try testing.expect(has(&f, "Changed the amount."));
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, get("/lists/1?hide=held")));
    try testing.expect(has(&f, "Tritanium\t400\n"));
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, post("/lists/do", "do=remove&list=1&type=34")));
    try testing.expect(has(&f, "Took it off the list."));
    try allFree(&f);
    try testing.expectEqual(@as(u64, 7), f.login.counts.shopping);
}

test "login: another person's list is missing, and their forms change nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    const store = &f.world.users.shopping;
    store.lists[0] = .{ .id = 5, .user = 999, .name_len = 5 };
    @memcpy(store.lists[0].name[0..5], "Other");
    store.next_id = 6;
    try testing.expectEqual(http_response.Status.not_found, try f.ask(0, get("/lists/5")));
    try testing.expectEqual(http_response.Status.not_found, try f.ask(1, get("/lists/77")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, post("/lists/do", "do=rename&list=5&name=Mine")));
    try testing.expect(has(&f, "That list isn&#39;t yours, or it was deleted.") or has(&f, "That list isn't yours, or it was deleted."));
    try testing.expectEqual(http_response.Status.ok, try f.ask(3, post("/lists/do", "do=paste&list=5&paste=Tritanium%091")));
    try testing.expect(has(&f, "isn"));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, post("/lists/do", "do=delete&list=5")));
    try testing.expect(!has(&f, "Deleted the list."));
    try testing.expectEqualStrings("Other", store.lists[0].name[0..store.lists[0].name_len]);
    try testing.expectEqual(@as(i64, 999), store.lists[0].user);
    try allFree(&f);
}

test "login: a pilot with the most lists is told to delete one; a copy is refused too" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    const store = &f.world.users.shopping;
    for (store.lists[0..shopping.lists_max], 1..) |*list, id| {
        list.* = .{ .id = @intCast(id), .user = @intCast(user), .name_len = 1 };
        list.name[0] = 'L';
    }
    store.next_id = shopping.lists_max + 1;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, post("/lists/do", "do=make&name=One+more")));
    try testing.expect(has(&f, "the most one person may"));
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, post("/lists/do", "do=copy&list=3&name=Again")));
    try testing.expect(has(&f, "the most one person may"));
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, post("/lists/do", "do=delete&list=3")));
    try testing.expect(has(&f, "Deleted the list."));
    try testing.expectEqual(http_response.Status.ok, try f.ask(3, post("/lists/do", "do=copy&list=4&name=Again")));
    try testing.expect(has(&f, "Copied the list."));
    try allFree(&f);
}

test "login: the lists forms take only POST from the site, and a bad form is refused" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, post("/lists/do", "do=make&name=")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, post("/lists/do", "do=amount&list=1&type=34&amount=0")));
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(2, "POST /lists/do HTTP/1.1\r\nHost: a\r\nOrigin: https://evil.example\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, get("/lists/do")));
    try testing.expectEqualStrings("POST", f.field("Allow: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(0, "POST /lists HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, get("/lists/1?hide=maybe")));
    try allFree(&f);
    // Without a session, a page goes home and a form holds no slot.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(2, "GET /lists HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try allFree(&f);
}

test "login: every slot held by a form answers the next one 503, and none leaks" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    for (f.login.shopping) |*held| held.owned = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, post("/lists/do", "do=make&name=A")));
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(1, get("/lists")));
    for (f.login.shopping) |*held| held.owned = false;
    try allFree(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, post("/lists/do", "do=make&name=A")));
    try allFree(&f);
}

test "login: the stand-in's copied starts and limits match the shopping statements" {
    const copied = @import("../pg/stand_in_shopping.zig");
    const statements = .{
        shopping.Lists,  shopping.Make,     shopping.Copy,     shopping.Rename, shopping.Delete, shopping.SetAmount,
        shopping.Remove, shopping.AddTypes, shopping.AddNamed, shopping.Head,   shopping.Things,
    };
    inline for (statements, copied.starts) |statement, start| {
        try testing.expect(std.mem.startsWith(u8, statement.text, start[0]));
    }
    try testing.expectEqual(shopping.lists_max, copied.shopping.lists_max);
    try testing.expectEqual(shopping.things_max, copied.shopping.things_max);
    try testing.expectEqual(shopping.name_size_max, copied.shopping.name_size_max);
    try testing.expectEqual(shopping.quantity_max, @as(u64, @intCast(copied.shopping.quantity_max)));
    try testing.expectEqual(shopping.adds_max, copied.shopping.adds_max);
    try testing.expectEqual(@backingInt(shopping.Refusal.not_owner), @backingInt(copied.shopping.Refusal.not_owner));
    try testing.expectEqual(@backingInt(shopping.Refusal.too_much), @backingInt(copied.shopping.Refusal.too_much));
}

test "login: things another page sends are added to the list the pilot picks" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    // With no list yet, the pilot is sent to make one.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, post("/lists/do", "do=pick&things=34-100.35-7.")));
    try testing.expect(has(&f, "You have no lists yet."));
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, post("/lists/do", "do=make&name=Rifters")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, post("/lists/do", "do=pick&things=34-100.35-7.")));
    try testing.expect(has(&f, "<option value=\"1\">Rifters (0 things)</option>"));
    try testing.expect(has(&f, "name=\"things\" value=\"34-100.35-7.\""));
    // The same type twice adds up.
    try testing.expectEqual(http_response.Status.ok, try f.ask(3, post("/lists/do", "do=add&list=1&things=34-100.35-7.34-50.")));
    try testing.expect(has(&f, "Added to the list."));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, get("/lists/1")));
    try testing.expect(has(&f, "Tritanium\t150\n"));
    // Things that aren't read strictly are refused, and nothing changes.
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, post("/lists/do", "do=add&list=1&things=34-0.")));
    try allFree(&f);
}

test "login: an invention's tries come to the choice of list; a blueprint's runs wait for the book" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, post("/lists/do", "do=make&name=T2")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, post("/lists/do", "do=invent&things=20410-2.&ppm=340000&count=10&by=successes&decryptor=34202")));
    try testing.expect(has(&f, "What 17 tries at inventing take, with a decryptor for each."));
    try testing.expect(has(&f, "name=\"things\" value=\"20410-34.34202-17.\""));
    // Before the first fill of the book, no blueprint's materials are known.
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(2, post("/lists/do", "do=runs&product=587&me=10&left=0&runs=1")));
    try allFree(&f);
}
