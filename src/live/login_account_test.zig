//! Tests of the account page and the leave of absence (login_account.zig).

const std = @import("std");
const testing = std.testing;
const http_request = @import("http_request.zig");
const http_response = @import("http_response.zig");
const login_type = @import("login.zig");
const vectors = @import("../sso/jwt_vectors.zig");
const session = @import("../sessions/session.zig");
const login_characters_test = @import("login_characters_test.zig");
const login_test = @import("login_test.zig");

const Fixture = login_test.Fixture;
const body = login_test.body;
const plantUser = login_test.plantUser;
const planted_cookie = login_test.planted_cookie;
const planted_id = login_test.planted_id;
const ticks_max = login_test.ticks_max;
const site_origin = login_characters_test.site_origin;

fn accountsFree(f: *const Fixture) bool {
    for (f.login.accounts) |held| if (held.tag != null) return false;
    return true;
}

fn saveText(buffer: *[1024]u8, origin: []const u8, cookie: []const u8, form: []const u8) ![]const u8 {
    return std.mem.print(buffer, "POST /account/save HTTP/1.1\r\nHost: a\r\n{s}{s}" ++
        "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}", .{ origin, cookie, form.len, form });
}

pub const account_text = "GET /account HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n";

test "login: the account page shows nothing set, saves the form, and shows it back in EVE time" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expectEqualStrings("text/html; charset=utf-8", f.field("Content-Type: ").?);
    try testing.expectEqualStrings("no-store", f.field("Cache-Control: ").?);
    try testing.expect(std.mem.find(u8, body(&f), "Timezone: <strong>Not set</strong>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<form method=\"post\" action=\"/account/save\">") != null);
    var buffer: [1024]u8 = undefined;
    const form = "timezone=Europe%2FBerlin&mode=weekday&every_start=&every_end=&start0=&end0=&start1=&end1=" ++
        "&start2=&end2=&start3=&end3=&start4=&end4=&start5=20%3A00&end5=02%3A00&off6=yes&start6=&end6=";
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try saveText(&buffer, site_origin, planted_cookie, form)));
    try testing.expectEqualStrings("/account", f.field("Location: ").?);
    try testing.expectEqual(@as(usize, 0), body(&f).len);
    const row = f.world.users.userRow(user).?;
    try testing.expectEqualStrings("Europe/Berlin", row.timezoneSlice().?);
    try testing.expectEqualStrings("w -,-,-,-,-,2000-0200,-", row.availabilitySlice().?);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "Timezone: <strong>Europe/Berlin</strong>") != null);
    try testing.expect(std.mem.find(u8, page, "<li>Friday: 20:00 to 02:00</li>") != null);
    try testing.expect(std.mem.find(u8, page, "<option value=\"Europe/Berlin\" selected>Berlin</option>") != null);
    // The week is the one holding the login's clock now: Berlin's Friday evening in CET.
    var now_days = @divFloor(vectors.now, 86_400);
    now_days -= @mod(now_days + 4, 7);
    var row_text: [160]u8 = undefined;
    const friday = @import("../tz/root.zig").civil.civilFromDays(now_days + 5);
    try testing.expect(std.mem.find(u8, page, try std.mem.print(&row_text, "<tr><th>Friday {d}-{d:0>2}-{d:0>2}</th><td>20:00 to 02:00</td>", .{
        @as(u32, @intCast(friday.year)), friday.month, friday.day,
    })) != null);
    try testing.expectEqual(@as(u64, 2), f.login.counts.accounts);
    try testing.expectEqual(@as(u64, 1), f.login.counts.saves);
    try testing.expect(accountsFree(&f));
    // A HEAD gets the head and no body.
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, "HEAD /account HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expectEqual(@as(usize, 0), body(&f).len);
}

test "login: an account save from another site, in a bad form or with no session changes nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    var buffer: [1024]u8 = undefined;
    const good = "timezone=UTC&mode=every&every_start=18%3A00&every_end=23%3A00";
    // No Origin, or another site's: 403, before the body is read.
    for ([_][]const u8{ "", "Origin: https://evil.example\r\n" }) |origin| {
        try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, try saveText(&buffer, origin, planted_cookie, good)));
    }
    // The Origin is checked before the form: a bad form from another site is 403.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, try saveText(&buffer, "", planted_cookie, "mode=none")));
    // A form the page's rules refuse: 400, before the cookie is read.
    const forms = [_][]const u8{
        "mode=none",
        "timezone=Mars%2FBase&mode=none",
        "timezone=UTC&mode=every&every_start=18%3A00&every_end=18%3A00",
        "timezone=UTC&mode=weekday&start1=10%3A00",
    };
    for (forms) |form| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try saveText(&buffer, site_origin, "Cookie: __Host-session=bad\r\n", form)));
        try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    }
    // No session, or one Valkey no longer holds: home, the latter clearing its cookie.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(2, try saveText(&buffer, site_origin, "", good)));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    const gone = "Cookie: __Host-session=" ++ @as([session.id_len]u8, @splat('Z')) ++ "\r\n";
    try testing.expectEqual(http_response.Status.see_other, try f.ask(2, try saveText(&buffer, site_origin, gone, good)));
    try testing.expect(f.field("Set-Cookie: ") != null);
    // Postgres refusing: 503.
    f.world.users.refuse_account = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(3, try saveText(&buffer, site_origin, planted_cookie, good)));
    try testing.expect(f.world.users.userRow(user).?.timezoneSlice() == null);
    try testing.expect(f.world.users.userRow(user).?.availabilitySlice() == null);
    // Then it saves.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try saveText(&buffer, site_origin, planted_cookie, good)));
    try testing.expectEqualStrings("d 1800-2300", f.world.users.userRow(user).?.availabilitySlice().?);
    try testing.expect(accountsFree(&f));
    // Only POST; the page only GET and HEAD.
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, "GET /account/save HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("POST", f.field("Allow: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, "POST /account HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
    try testing.expectEqual(login_type.Route.account, f.login.match("/account?x=1").?);
    try testing.expectEqual(login_type.Route.save_account, f.login.match("/account/save").?);
    try testing.expectEqual(@as(?login_type.Route, null), f.login.match("/account/"));
}

test "login: the account page with no session goes home, and a user Postgres doesn't hold is refused" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /account HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /account HTTP/1.1\r\nHost: a\r\nCookie: __Host-session=bad\r\n\r\n"));
    try testing.expect(f.field("Set-Cookie: ") != null);
    // A session naming a user Postgres doesn't hold.
    var value: [32]u8 = undefined;
    f.world.put(&session.keyFor(&planted_id), try std.mem.print(&value, "{d} Ann Bee", .{@as(i64, 77)}));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, account_text));
    var buffer: [1024]u8 = undefined;
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try saveText(&buffer, site_origin, planted_cookie, "timezone=&mode=none")));
    try testing.expect(accountsFree(&f));
}

test "login: with Postgres down or stopping the account page is answered 503, and every slot in use too" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    for (f.login.accounts) |*held| held.tag = 1;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, account_text));
    for (f.login.accounts) |*held| held.tag = null;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    f.world.postgres_down = true;
    f.world.restartPostgres();
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(1, account_text));
    try testing.expect(accountsFree(&f));
    f.world.postgres_down = false;
    f.storage.stop(f.now);
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(2, account_text));
    try testing.expect(accountsFree(&f));
}

fn leaveText(buffer: *[1024]u8, origin: []const u8, cookie: []const u8, form: []const u8) ![]const u8 {
    return std.mem.print(buffer, "POST /account/leave HTTP/1.1\r\nHost: a\r\n{s}{s}" ++
        "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}", .{ origin, cookie, form.len, form });
}

/// The login's clock in these tests, 2025-12-06 05:46:40 UTC, and the day it falls on.
const leave_today: i64 = 20_428;

test "login: a leave saves in the pilot's days, shows on the account page, and ends now" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expectEqual(leave_today, @divFloor(vectors.now, 86_400));
    var buffer: [1024]u8 = undefined;
    // No timezone saved: the days are UTC's.
    const form = "action=save&start=2025-12-06&end=2025-12-10&note=Moving+house";
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, try leaveText(&buffer, site_origin, planted_cookie, form)));
    try testing.expectEqualStrings("/account", f.field("Location: ").?);
    var row = f.world.users.userRow(user).?;
    try testing.expectEqual(@as(?i64, leave_today * 86_400), row.leave_start);
    try testing.expectEqual(@as(?i64, (leave_today + 5) * 86_400), row.leave_end);
    try testing.expectEqualStrings("Moving house", row.leaveNoteSlice().?);
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, account_text));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "<p>On leave from <strong>Sat 2025-12-06</strong> to <strong>Wed 2025-12-10</strong>, the last day included.</p>") != null);
    try testing.expect(std.mem.find(u8, page, "Your note to leadership: Moving house</p>") != null);
    try testing.expect(std.mem.find(u8, page, ">End now</button>") != null);
    try testing.expect(std.mem.find(u8, page, "Timezone: <strong>Not set</strong>") != null);
    // End now: the running leave is cleared.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try leaveText(&buffer, site_origin, planted_cookie, "action=end")));
    try testing.expectEqualStrings("/account", f.field("Location: ").?);
    row = f.world.users.userRow(user).?;
    try testing.expectEqual(@as(?i64, null), row.leave_start);
    try testing.expectEqual(@as(?[]const u8, null), row.leaveNoteSlice());
    // In Tokyo (UTC+9) it is already the 6th at 14:46, so the 6th is today there too, and
    // the leave starts at Tokyo's midnight.
    const tokyo = "timezone=Asia%2FTokyo&mode=none";
    try testing.expectEqual(http_response.Status.see_other, try f.ask(2, try saveText(&buffer, site_origin, planted_cookie, tokyo)));
    const replaced = "action=save&start=2025-12-07&end=2025-12-07&note=";
    try testing.expectEqual(http_response.Status.see_other, try f.ask(2, try leaveText(&buffer, site_origin, planted_cookie, replaced)));
    row = f.world.users.userRow(user).?;
    try testing.expectEqual(@as(?i64, (leave_today + 1) * 86_400 - 9 * 3600), row.leave_start);
    try testing.expectEqual(@as(?i64, (leave_today + 2) * 86_400 - 9 * 3600), row.leave_end);
    try testing.expectEqual(@as(?[]const u8, null), row.leaveNoteSlice());
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "<p>Leave to come, from <strong>Sun 2025-12-07</strong> to <strong>Sun 2025-12-07</strong>") != null);
    try testing.expect(std.mem.find(u8, body(&f), ">Cancel</button>") != null);
    // Cancel, the same form as End now: the leave is cleared.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try leaveText(&buffer, site_origin, planted_cookie, "action=end")));
    row = f.world.users.userRow(user).?;
    try testing.expectEqual(@as(?i64, null), row.leave_start);
    try testing.expectEqual(@as(?i64, null), row.leave_end);
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "<p>You have no leave set.</p>") != null);
    // A stored leave the app refuses (a note with a control character, which the migration
    // leaves to the app) still shows the page, without it, and the form replaces it.
    row = f.world.users.userRow(user).?;
    row.leave_start = leave_today * 86_400;
    row.leave_end = (leave_today + 1) * 86_400;
    row.leave_note[0] = '\n';
    row.leave_note_len = 1;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "<p>You have no leave set.</p>") != null);
    try testing.expectEqual(@as(u64, 4), f.login.counts.leaves);
    try testing.expect(accountsFree(&f));
}

test "login: a leave from another site, in a bad form, out of its days or with no session changes nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    var buffer: [1024]u8 = undefined;
    const good = "action=save&start=2025-12-08&end=2025-12-09&note=";
    // No Origin, or another site's: 403, before the body is read.
    for ([_][]const u8{ "", "Origin: https://evil.example\r\n" }) |origin| {
        try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, try leaveText(&buffer, origin, planted_cookie, good)));
        try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, try leaveText(&buffer, origin, planted_cookie, "action=end")));
    }
    // A form the rules refuse: 400, before the cookie is read.
    const forms = [_][]const u8{
        "action=pause",
        "action=save&start=2025-12-08&end=2025-12-07&note=",
        "action=save&start=2025-12-08&end=2026-12-08&note=",
        "action=save&start=2025-02-30&end=2025-12-09&note=",
        "action=save&start=2025-12-08&end=2025-12-09&note=%FF",
    };
    for (forms) |form| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try leaveText(&buffer, site_origin, "Cookie: __Host-session=bad\r\n", form)));
        try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    }
    // Days the pilot's today rules out: 400 once the timezone is read. Yesterday, and 91
    // days ahead.
    for ([_][]const u8{ "action=save&start=2025-12-05&end=2025-12-09&note=", "action=save&start=2026-03-07&end=2026-03-08&note=" }) |form| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(2, try leaveText(&buffer, site_origin, planted_cookie, form)));
    }
    try testing.expectEqual(@as(?i64, null), f.world.users.userRow(user).?.leave_start);
    // No session: home. Postgres refusing: 503. Only POST.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try leaveText(&buffer, site_origin, "", good)));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    f.world.users.refuse_leave = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(3, try leaveText(&buffer, site_origin, planted_cookie, good)));
    try testing.expectEqual(@as(?i64, null), f.world.users.userRow(user).?.leave_start);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, try leaveText(&buffer, site_origin, planted_cookie, "action=save&start=2026-03-06&end=2026-03-06&note=")));
    try testing.expect(f.world.users.userRow(user).?.leave_start != null);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, "GET /account/leave HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("POST", f.field("Allow: ").?);
    try testing.expectEqual(login_type.Route.save_leave, f.login.match("/account/leave").?);
    // A user Postgres doesn't hold: 400, for a save and an end alike.
    var value: [32]u8 = undefined;
    f.world.put(&session.keyFor(&planted_id), try std.mem.print(&value, "{d} Ann Bee", .{@as(i64, 77)}));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try leaveText(&buffer, site_origin, planted_cookie, good)));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try leaveText(&buffer, site_origin, planted_cookie, "action=end")));
    try testing.expect(accountsFree(&f));
}

test "login: an account wait abandoned with its job out drops the job's end, and the slot is free" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    var scan: http_request.HeadScan = .{};
    const request = try http_request.parse(account_text, &scan);
    try testing.expect(!f.login.begin(0, .account, &request, &.{}, f.now));
    var tick: u32 = 0;
    while (f.login.waits[0].step != .accounting) : (tick += 1) {
        try testing.expect(tick < ticks_max);
        try testing.expectEqual(@as(u32, 0), f.step());
    }
    const slot = for (f.login.accounts, 0..) |held, at| {
        if (held.tag != null) break at;
    } else unreachable;
    f.login.abandon(0);
    const stale_before = f.login.counts.stale;
    tick = 0;
    while (!accountsFree(&f)) : (tick += 1) {
        try testing.expect(tick < ticks_max);
        try testing.expectEqual(@as(u32, 0), f.step());
    }
    try testing.expectEqual(stale_before + 1, f.login.counts.stale);
    // The job's copy is wiped with its slot.
    try testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&f.login.accounts[slot].job), 0));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
}

// ---- The admin space -----------------------------------------------------------------------

fn setupsFree(f: *const Fixture) bool {
    for (f.login.setups) |*held| if (!held.free()) return false;
    return true;
}

test "login: the account page opens with the setup checklist, and a refused read answers 503 with every slot free" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    const page = body(&f);
    const setup_at = std.mem.find(u8, page, "<h2>Setup</h2>\n<p>None of this is required").?;
    try testing.expect(setup_at < std.mem.find(u8, page, "<h2>Saved</h2>").?);
    try testing.expect(std.mem.find(u8, page, "<li>Not yet: <a href=\"#timezone\">set your timezone</a>.</li>") != null);
    try testing.expect(std.mem.find(u8, page, "<li>Not yet: <a href=\"#play\">say when you usually play</a>.</li>") != null);
    try testing.expect(std.mem.find(u8, page, "<fieldset id=\"play\">") != null);
    // Email is off in this config: no email line.
    try testing.expect(std.mem.find(u8, page, "contact email") == null);
    try testing.expect(setupsFree(&f));
    // A ticked feature that the one character lacks names it.
    f.world.users.userRow(user).?.features = @as(i64, 1) << 1;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "<li>Done: you ticked a feature for the app to read.</li>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<li>Not yet: My characters: 0 of 1 characters have it. <a href=\"/characters\">Grant it</a> to Ann Bee.</li>") != null);
    try testing.expect(setupsFree(&f));
    f.world.users.refuse_setup = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, account_text));
    try testing.expect(setupsFree(&f) and accountsFree(&f));
    try testing.expectEqual(@as(u32, 0), f.login.activeCount());
}
