//! Tests of the notifications page and its forms through the login
//! (login_notifications.zig), against the stand-in Postgres, which keeps each person's
//! choice of kinds but no alerts.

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
const post = login_groups_test.groupPost;

fn notesFree(f: *const Fixture) bool {
    for (f.login.notes) |*held| if (!held.free()) return false;
    return true;
}

test "login: the notifications page shows the kinds, and its form saves them for the session's user" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expectEqual(login_type.Route.notifications, f.login.match("/notifications").?);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, get("/notifications")));
    try testing.expect(std.mem.find(u8, body(&f), "<p>No alerts yet.</p>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "value=\"1\"> Skill queues</label>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "It needs My characters ticked") != null);
    // Opening the page changed nothing.
    try testing.expectEqual(@as(i64, 0), f.world.users.userRow(user).?.alert_kinds);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, post("/notifications/kinds", "kind=1")));
    try testing.expectEqualStrings("/notifications", f.field("Location: ").?);
    try testing.expectEqual(@as(i64, 2), f.world.users.userRow(user).?.alert_kinds);
    f.world.users.userRow(user).?.features = 2 | 16 | 32 | 64 | 128 | 256 |
        (@as(i64, 1) << @import("../alerts/kinds.zig").all[@import("../alerts/kinds.zig").stockpiles_short - 1].feature);
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, get("/notifications")));
    try testing.expect(std.mem.find(u8, body(&f), "value=\"1\" checked> Skill queues</label>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "It needs") == null);
    // None ticked turns it off; a mark naming no alert of theirs changes nothing.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, post("/notifications/kinds", "")));
    try testing.expectEqual(@as(i64, 0), f.world.users.userRow(user).?.alert_kinds);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, post("/notifications/seen", "up_to=12")));
    try testing.expect(notesFree(&f));
}

test "login: email boxes show and save only while the site sends email" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    f.login.settings.mail_daily_max = 0;
    f.world.users.userRow(user).?.alert_kinds = 2;
    f.world.users.userRow(user).?.alert_emails = 2;
    // Saved with no boxes to show: the stored email choice stays.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, post("/notifications/kinds", "kind=1")));
    try testing.expectEqual(@as(i64, 2), f.world.users.userRow(user).?.alert_kinds);
    try testing.expectEqual(@as(i64, 2), f.world.users.userRow(user).?.alert_emails);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, post("/notifications/kinds", "email=1")));
    try testing.expectEqual(@as(i64, 2), f.world.users.userRow(user).?.alert_emails);
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, get("/notifications")));
    try testing.expect(std.mem.find(u8, body(&f), "This site sends no emails") != null);
    try testing.expect(std.mem.find(u8, body(&f), "name=\"email\"") == null);
    f.login.settings.mail_daily_max = 300;
    // Ticking "also by email" alone turns the kind on too.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(2, post("/notifications/kinds", "email=1")));
    try testing.expectEqual(@as(i64, 2), f.world.users.userRow(user).?.alert_kinds);
    try testing.expectEqual(@as(i64, 2), f.world.users.userRow(user).?.alert_emails);
    try testing.expectEqual(http_response.Status.ok, try f.ask(3, get("/notifications")));
    try testing.expect(std.mem.find(u8, body(&f), "name=\"email\" value=\"1\" checked> also by email") != null);
    try testing.expect(std.mem.find(u8, body(&f), "you have no confirmed address") != null);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, post("/notifications/kinds", "kind=1")));
    try testing.expectEqual(@as(i64, 0), f.world.users.userRow(user).?.alert_emails);
    try testing.expect(notesFree(&f));
}

test "login: the notifications forms check their Origin, then their body, then the session" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, "POST /notifications/kinds HTTP/1.1\r\nHost: a\r\n" ++
        "Origin: https://evil.example\r\n" ++ login_test.planted_cookie ++ "Content-Length: 6\r\n\r\nkind=1"));
    try testing.expectEqual(@as(i64, 0), f.world.users.userRow(user).?.alert_kinds);
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, post("/notifications/kinds", "kind=9")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(2, post("/notifications/seen", "up_to=0")));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, "POST /notifications/kinds HTTP/1.1\r\nHost: a\r\n" ++
        "Origin: https://auth.example.org\r\nContent-Length: 6\r\n\r\nkind=1"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqual(@as(i64, 0), f.world.users.userRow(user).?.alert_kinds);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(0, "GET /notifications/seen HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("POST", f.field("Allow: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(1, "POST /notifications HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
    try testing.expect(notesFree(&f));
}
