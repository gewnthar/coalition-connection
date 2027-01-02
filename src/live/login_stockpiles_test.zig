//! Tests of the stockpiles pages through the login (login_stockpiles.zig): making and
//! changing a stockpile, a paste with lines that name nothing, its characters and alerts,
//! another person's stockpile, the limits, what is short going to a shopping list, things
//! another page sends, and the forms' refusals.

const std = @import("std");
const testing = std.testing;
const http_response = @import("http_response.zig");
const login_type = @import("login.zig");
const login_test = @import("login_test.zig");
const login_groups_test = @import("login_groups_test.zig");
const stockpiles = @import("../users/stockpiles.zig");
const shopping = @import("../users/shopping.zig");
const kinds = @import("../alerts/kinds.zig");
const copied = @import("../pg/stand_in_stockpiles.zig");

const Fixture = login_test.Fixture;
const body = login_test.body;
const plantUser = login_test.plantUser;
const get = login_groups_test.groupGet;
const post = login_groups_test.groupPost;
const Status = http_response.Status;

fn has(f: *Fixture, part: []const u8) bool {
    return std.mem.find(u8, body(f), part) != null;
}

fn allFree(f: *Fixture) !void {
    for (f.login.stockpiles) |*held| try testing.expect(held.free());
}

test "login: a pilot makes a stockpile, pastes into it, sets its amounts and sees it short" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    try testing.expectEqual(login_type.Route.stockpiles, f.login.match("/stockpiles").?);
    try testing.expectEqual(Status.ok, try f.ask(0, get("/stockpiles")));
    try testing.expect(has(&f, "<h1>Stockpiles</h1>"));
    try testing.expect(has(&f, "<a href=\"/stockpiles\">Stockpiles</a>"));
    try testing.expectEqual(Status.ok, try f.ask(1, post("/stockpiles/do", "do=make&name=Home+fuel")));
    try testing.expect(has(&f, "Made the stockpile."));
    // The same thing twice adds up; a line naming nothing is shown back.
    const paste = "do=paste&pile=1&paste=Tritanium%0910%0D%0Atritanium+5%0D%0ANo+Such+Ore%093";
    try testing.expectEqual(Status.ok, try f.ask(2, post("/stockpiles/do", paste)));
    try testing.expect(has(&f, "Added to the stockpile."));
    try testing.expect(has(&f, "No Such Ore"));
    const store = &f.world.users.stockpiles;
    try testing.expectEqual(@as(i64, 15), store.things[0].wanted);
    // Nothing is held, so the front page counts it short.
    try testing.expectEqual(Status.ok, try f.ask(3, get("/")));
    try testing.expect(has(&f, "Stockpiles short</a>: 1 stockpile</p>"));
    try testing.expectEqual(Status.ok, try f.ask(3, post("/stockpiles/do", "do=thing&pile=1&type=34&wanted=400&low=100")));
    try testing.expect(has(&f, "Changed the amounts."));
    try testing.expectEqual(@as(?i64, 100), store.things[0].low);
    // A lower level at or past what is wanted is refused, and nothing changes.
    try testing.expectEqual(Status.bad_request, try f.ask(0, post("/stockpiles/do", "do=thing&pile=1&type=34&wanted=400&low=400")));
    try testing.expectEqual(Status.ok, try f.ask(1, get("/stockpiles/1")));
    try testing.expect(has(&f, "<h1>Home fuel"));
    try testing.expect(has(&f, "Tritanium"));
    try testing.expect(has(&f, "Corporation hangars come with a later release."));
    try testing.expectEqual(Status.ok, try f.ask(2, get("/stockpiles")));
    try testing.expect(has(&f, "Home fuel"));
    try testing.expectEqual(Status.ok, try f.ask(3, post("/stockpiles/do", "do=remove&pile=1&type=34")));
    try testing.expect(has(&f, "Took it off the stockpile."));
    try testing.expectEqual(Status.ok, try f.ask(0, post("/stockpiles/do", "do=remove&pile=1&type=34")));
    try testing.expect(has(&f, "That thing isn't in the stockpile") or has(&f, "That thing isn&#39;t in the stockpile"));
    try allFree(&f);
    try testing.expectEqual(@as(u64, 9), f.login.counts.stockpiles);
}

test "login: a stockpile's place, characters, alerts and name change; delete takes its things" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    const store = &f.world.users.stockpiles;
    try testing.expectEqual(Status.ok, try f.ask(0, post("/stockpiles/do", "do=make&name=Jita")));
    try testing.expectEqual(Status.ok, try f.ask(1, post("/stockpiles/do", "do=place&pile=1&place=60003760")));
    try testing.expect(has(&f, "Changed where the stockpile is."));
    try testing.expectEqual(@as(?i64, 60003760), store.piles[0].place);
    try testing.expectEqual(Status.ok, try f.ask(2, post("/stockpiles/do", "do=place&pile=1&place=")));
    try testing.expectEqual(@as(?i64, null), store.piles[0].place);
    // Only the person's own characters are ticked; another ID is left out.
    try testing.expectEqual(Status.ok, try f.ask(3, post("/stockpiles/do", "do=characters&pile=1&every=no&c=90000001&c=777")));
    try testing.expect(has(&f, "Changed which characters count."));
    try testing.expect(!store.piles[0].every);
    try testing.expectEqual(@as(i64, 90000001), store.ticks[0].character);
    try testing.expectEqual(@as(i64, 0), store.ticks[1].pile);
    try testing.expectEqual(Status.ok, try f.ask(0, get("/stockpiles/1")));
    try testing.expect(has(&f, "Ann Bee"));
    try testing.expectEqual(Status.ok, try f.ask(1, post("/stockpiles/do", "do=characters&pile=1&every=yes")));
    try testing.expect(store.piles[0].every);
    try testing.expectEqual(@as(i64, 0), store.ticks[0].pile);
    // Ticking alerts chooses their kind; unticking leaves the choice.
    const bit = @as(i64, 1) << kinds.stockpiles_short;
    try testing.expectEqual(Status.ok, try f.ask(2, post("/stockpiles/do", "do=alerts&pile=1&alerts=on")));
    try testing.expect(has(&f, "Alerts are on for this stockpile."));
    try testing.expect(f.world.users.userRow(user).?.alert_kinds & bit != 0);
    try testing.expectEqual(Status.ok, try f.ask(3, post("/stockpiles/do", "do=alerts&pile=1&alerts=off")));
    try testing.expect(has(&f, "Alerts are off for this stockpile."));
    try testing.expect(!store.piles[0].alerts);
    try testing.expectEqual(Status.ok, try f.ask(0, post("/stockpiles/do", "do=rename&pile=1&name=Amarr")));
    try testing.expect(has(&f, "Renamed the stockpile."));
    try testing.expectEqual(Status.ok, try f.ask(1, post("/stockpiles/do", "do=add&pile=1&things=34-5.35-6.")));
    try testing.expectEqual(@as(i64, 2), copied.thingsOf(store, 1));
    try testing.expectEqual(Status.ok, try f.ask(2, post("/stockpiles/do", "do=delete&pile=1")));
    try testing.expect(has(&f, "Deleted the stockpile."));
    try testing.expectEqual(@as(i64, 0), copied.thingsOf(store, 1));
    try testing.expectEqual(Status.not_found, try f.ask(3, get("/stockpiles/1")));
    try allFree(&f);
}

test "login: another person's stockpile is missing, and their forms change nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    const store = &f.world.users.stockpiles;
    store.piles[0] = .{ .id = 5, .user = 999, .name_len = 5 };
    @memcpy(store.piles[0].name[0..5], "Other");
    store.things[0] = .{ .pile = 5, .type_id = 34, .wanted = 9 };
    store.next_id = 6;
    try testing.expectEqual(Status.not_found, try f.ask(0, get("/stockpiles/5")));
    try testing.expectEqual(Status.not_found, try f.ask(1, get("/stockpiles/77")));
    const forms = [_][]const u8{
        "do=rename&pile=5&name=Mine",               "do=place&pile=5&place=60003760",   "do=alerts&pile=5&alerts=on",
        "do=characters&pile=5&every=no&c=90000001", "do=thing&pile=5&type=34&wanted=1", "do=remove&pile=5&type=34",
        "do=paste&pile=5&paste=Tritanium%091",      "do=add&pile=5&things=35-1.",       "do=delete&pile=5",
    };
    inline for (forms, 0..) |form, at| {
        errdefer std.debug.print("form: {s}\n", .{form});
        try testing.expectEqual(Status.ok, try f.ask(@intCast(at % 4), post("/stockpiles/do", form)));
        try testing.expect(has(&f, "isn"));
    }
    try testing.expectEqualStrings("Other", store.piles[0].name[0..store.piles[0].name_len]);
    try testing.expectEqual(@as(i64, 999), store.piles[0].user);
    try testing.expect(store.piles[0].every and !store.piles[0].alerts and store.piles[0].place == null);
    try testing.expectEqual(@as(i64, 9), store.things[0].wanted);
    try testing.expectEqual(@as(i64, 1), copied.thingsOf(store, 5));
    try allFree(&f);
}

test "login: a pilot with the most stockpiles is told to delete one; a full stockpile adds nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    const store = &f.world.users.stockpiles;
    for (store.piles[0..stockpiles.stockpiles_max], 1..) |*pile, id| {
        pile.* = .{ .id = @intCast(id), .user = @intCast(user), .name_len = 1 };
        pile.name[0] = 'S';
    }
    store.next_id = stockpiles.stockpiles_max + 1;
    try testing.expectEqual(Status.ok, try f.ask(0, post("/stockpiles/do", "do=make&name=One+more")));
    try testing.expect(has(&f, "the most one person may"));
    try testing.expectEqual(Status.ok, try f.ask(1, get("/stockpiles")));
    try testing.expectEqual(Status.ok, try f.ask(2, post("/stockpiles/do", "do=delete&pile=3")));
    try testing.expectEqual(Status.ok, try f.ask(3, post("/stockpiles/do", "do=make&name=One+more")));
    try testing.expect(has(&f, "Made the stockpile."));
    // A stockpile wanting the most things takes more of one it has, and no new one.
    for (store.things[0..stockpiles.things_max], 0..) |*thing, at| {
        thing.* = .{ .pile = 1, .type_id = if (at == 0) 34 else @intCast(1000 + at), .wanted = 1 };
    }
    try testing.expectEqual(Status.ok, try f.ask(0, post("/stockpiles/do", "do=add&pile=1&things=35-1.")));
    try testing.expect(has(&f, "Nothing was added: the stockpile would want more than 200 things"));
    try testing.expectEqual(Status.ok, try f.ask(1, post("/stockpiles/do", "do=add&pile=1&things=34-2.")));
    try testing.expect(has(&f, "Added to the stockpile."));
    try testing.expectEqual(@as(i64, 3), store.things[0].wanted);
    try testing.expectEqual(@as(i64, stockpiles.things_max), copied.thingsOf(store, 1));
    try allFree(&f);
}

test "login: what is short goes on a shopping list, and a shopping list fills a stockpile" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    const lists = &f.world.users.shopping;
    try testing.expectEqual(Status.ok, try f.ask(0, post("/stockpiles/do", "do=make&name=Ships")));
    try testing.expectEqual(Status.ok, try f.ask(1, post("/lists/do", "do=make&name=Buy")));
    try testing.expectEqual(Status.ok, try f.ask(2, post("/stockpiles/do", "do=to_list&pile=1&list=1")));
    try testing.expect(has(&f, "Nothing is short, so nothing was put on the list."));
    try testing.expectEqual(Status.ok, try f.ask(3, post("/stockpiles/do", "do=add&pile=1&things=35-7.34-3.")));
    try testing.expectEqual(Status.ok, try f.ask(0, post("/stockpiles/do", "do=to_list&pile=1&list=1")));
    try testing.expect(has(&f, "Put what is short on the shopping list."));
    try testing.expectEqual(@as(i64, 2), @import("../pg/stand_in_shopping.zig").thingsOf(lists, 1));
    try testing.expectEqual(Status.ok, try f.ask(1, get("/lists/1")));
    try testing.expect(has(&f, "Pyerite\t7\n"));
    // A list that isn't theirs is refused either way.
    try testing.expectEqual(Status.ok, try f.ask(2, post("/stockpiles/do", "do=to_list&pile=1&list=9")));
    try testing.expect(has(&f, "That stockpile or list isn"));
    try testing.expectEqual(Status.ok, try f.ask(3, post("/stockpiles/do", "do=make&name=Copy")));
    try testing.expectEqual(Status.ok, try f.ask(0, post("/stockpiles/do", "do=from_list&pile=2&list=1")));
    try testing.expect(has(&f, "Added to the stockpile."));
    try testing.expectEqual(@as(i64, 2), copied.thingsOf(&f.world.users.stockpiles, 2));
    try allFree(&f);
}

test "login: things another page sends come to the choice of stockpile; a search finds by name" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    try testing.expectEqual(Status.ok, try f.ask(0, post("/stockpiles/do", "do=pick&things=34-100.35-7.")));
    try testing.expect(has(&f, "You have no stockpiles yet."));
    try testing.expectEqual(Status.ok, try f.ask(1, post("/stockpiles/do", "do=make&name=Rifters")));
    try testing.expectEqual(Status.ok, try f.ask(2, post("/stockpiles/do", "do=pick&things=34-100.35-7.")));
    try testing.expect(has(&f, "Rifters"));
    try testing.expect(has(&f, "name=\"things\" value=\"34-100.35-7.\""));
    try testing.expectEqual(Status.ok, try f.ask(3, post("/stockpiles/do", "do=add&pile=1&things=34-100.35-7.34-50.")));
    try testing.expect(has(&f, "Added to the stockpile."));
    try testing.expectEqual(@as(i64, 150), f.world.users.stockpiles.things[0].wanted);
    try testing.expectEqual(Status.ok, try f.ask(0, get("/stockpiles/1?find=rit")));
    try testing.expect(has(&f, "Tritanium"));
    try testing.expectEqual(Status.ok, try f.ask(1, post("/stockpiles/do", "do=one&pile=1&type=36&wanted=4")));
    try testing.expectEqual(@as(i64, 3), copied.thingsOf(&f.world.users.stockpiles, 1));
    try testing.expectEqual(Status.bad_request, try f.ask(2, get("/stockpiles/1?find=r")));
    try allFree(&f);
}

test "login: the stockpiles forms take only POST from the site, and a bad form is refused" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    try testing.expectEqual(Status.bad_request, try f.ask(0, post("/stockpiles/do", "do=make&name=")));
    try testing.expectEqual(Status.bad_request, try f.ask(1, post("/stockpiles/do", "do=thing&pile=1&type=34&wanted=0")));
    try testing.expectEqual(Status.forbidden, try f.ask(2, "POST /stockpiles/do HTTP/1.1\r\nHost: a\r\nOrigin: https://evil.example\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqual(Status.method_not_allowed, try f.ask(3, get("/stockpiles/do")));
    try testing.expectEqualStrings("POST", f.field("Allow: ").?);
    try allFree(&f);
    try testing.expectEqual(Status.see_other, try f.ask(0, "GET /stockpiles HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    // Every slot held: the next form or page answers 503, and none leaks.
    for (f.login.stockpiles) |*held| held.owned = true;
    try testing.expectEqual(Status.service_unavailable, try f.ask(1, post("/stockpiles/do", "do=make&name=A")));
    try testing.expectEqual(Status.service_unavailable, try f.ask(2, get("/stockpiles")));
    for (f.login.stockpiles) |*held| held.owned = false;
    try allFree(&f);
    try testing.expectEqual(Status.ok, try f.ask(3, post("/stockpiles/do", "do=make&name=A")));
    try allFree(&f);
}

test "login: the stand-in's copied starts and limits match the stockpiles statements" {
    const statements = .{
        stockpiles.Stockpiles, stockpiles.Make,          stockpiles.Rename,   stockpiles.Delete, stockpiles.SetPlace,
        stockpiles.SetAlerts,  stockpiles.SetCharacters, stockpiles.SetThing, stockpiles.Remove, stockpiles.AddTypes,
        stockpiles.AddNamed,   stockpiles.AddList,       stockpiles.ToList,   stockpiles.Head,   stockpiles.Characters,
        stockpiles.Things,     stockpiles.Find,
    };
    inline for (statements, copied.starts) |statement, start| {
        try testing.expect(std.mem.startsWith(u8, statement.text, start[0]));
    }
    // A shopping list's adds don't start as a stockpile's, which the stand-in tries first.
    inline for (.{ shopping.AddTypes, shopping.AddNamed }) |statement| {
        inline for (copied.starts) |start| try testing.expect(!std.mem.startsWith(u8, statement.text, start[0]));
    }
    try testing.expectEqual(stockpiles.stockpiles_max, copied.stockpiles.stockpiles_max);
    try testing.expectEqual(stockpiles.things_max, copied.stockpiles.things_max);
    try testing.expectEqual(stockpiles.found_max, copied.stockpiles.found_max);
    try testing.expectEqual(stockpiles.name_size_max, copied.stockpiles.name_size_max);
    try testing.expectEqual(kinds.stockpiles_short, copied.stockpiles.alert_kind);
}
