//! Tests of the admin space (login_admin.zig).

const std = @import("std");
const testing = std.testing;
const http_response = @import("http_response.zig");
const html = @import("../html/root.zig");
const login_type = @import("login.zig");
const vectors = @import("../sso/jwt_vectors.zig");
const session = @import("../sessions/session.zig");
const admin = @import("../admin/root.zig");
const login_characters_test = @import("login_characters_test.zig");
const login_groups_test = @import("login_groups_test.zig");
const login_test = @import("login_test.zig");

const Fixture = login_test.Fixture;
const body = login_test.body;
const listsFree = login_test.listsFree;
const plantUser = login_test.plantUser;
const planted_cookie = login_test.planted_cookie;
const removeText = login_characters_test.removeText;
const site_origin = login_characters_test.site_origin;
const account_line = login_groups_test.account_line;
const groupGet = login_groups_test.groupGet;
const groupPost = login_groups_test.groupPost;
const groups_line = login_groups_test.groups_line;
const lastAudit = login_groups_test.lastAudit;
const plantPerson = login_groups_test.plantPerson;

const admin_get = "GET /admin/ HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n";
const home_get = "GET / HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n";
const admin_link = "<p><a href=\"/admin/\">Admin</a></p>\n";

/// Plants a user (Ann Bee, 90000001, with a session) and gives them an alt, 90000002, that
/// the config names as a first admin.
pub fn plantAdmin(f: *Fixture) !i64 {
    const user = try plantUser(f);
    try testing.expect(f.world.users.link(90000002, user, "hashB", "Bob Cee"));
    f.login.settings.first_admins = try admin.FirstAdmins.parse("90000009, 90000002");
    return user;
}

test "login: the admin space with no session sends the browser to log in" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /admin/ HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings(login_type.login_path, f.field("Location: ").?);
    try testing.expectEqual(@as(?[]const u8, null), f.field("Set-Cookie: "));
    try testing.expectEqualStrings("no-store", f.field("Cache-Control: ").?);
    // A cookie Valkey holds no session for, or a garbled one, is cleared on the way.
    for ([_][]const u8{ admin_get, "GET /admin/ HTTP/1.1\r\nHost: a\r\nCookie: __Host-session=bad\r\n\r\n" }) |text| {
        try testing.expectEqual(http_response.Status.see_other, try f.ask(1, text));
        try testing.expectEqualStrings(login_type.login_path, f.field("Location: ").?);
        try testing.expectEqualStrings(session.clear_cookie, f.field("Set-Cookie: ").?);
    }
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(2, "POST /admin/ HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
    try testing.expectEqual(login_type.Route.admin, f.login.match("/admin/?x=1").?);
    try testing.expectEqual(@as(?login_type.Route, null), f.login.match("/admin"));
    try testing.expectEqual(@as(u64, 4), f.login.counts.admins);
}

test "login: a member who is no first admin gets 403, and the home page doesn't link the admin space" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    // With no first admins named, nobody is one, and no job runs: the refusal planted for
    // the next list is still there after both.
    f.world.users.refuse_list = true;
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, admin_get));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, home_get));
    try testing.expect(std.mem.find(u8, body(&f), admin_link) == null);
    try testing.expect(f.world.users.refuse_list);
    f.world.users.refuse_list = false;
    // Named, but none of them is this user's.
    f.login.settings.first_admins = try admin.FirstAdmins.parse("90000002");
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(1, admin_get));
    try testing.expectEqualStrings(html.layout.forbidden, body(&f));
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, home_get));
    try testing.expect(std.mem.find(u8, body(&f), admin_link) == null);
    try testing.expect(std.mem.find(u8, body(&f), account_line) != null);
    try testing.expect(listsFree(&f));
}

test "login: a first admin gets the menu and the home page's link, until the character is theirs no more" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantAdmin(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, admin_get));
    try testing.expectEqualStrings("text/html; charset=utf-8", f.field("Content-Type: ").?);
    try testing.expect(std.mem.find(u8, body(&f), "<h1>Admin</h1>\n") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<li><a href=\"/admin/leave\">Do-not-kick list</a></li>\n" ++
        "<li><a href=\"/admin/availability\">Availability overview</a></li>\n") != null);
    // The menu is no page view: it writes no audit entry.
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    try testing.expect(std.mem.endsWith(u8, body(&f), "</body>\n</html>\n"));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, "HEAD /admin/ HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expectEqual(@as(usize, 0), body(&f).len);
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, home_get));
    try testing.expect(std.mem.find(u8, body(&f), account_line ++ groups_line ++ admin_link) != null);
    const length = f.field("Content-Length: ").?.len;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, "HEAD / HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expectEqual(@as(usize, 0), body(&f).len);
    try testing.expectEqual(length, f.field("Content-Length: ").?.len);
    // The character goes to another person (sold): the next request finds no admin.
    const other = f.world.users.newUser(90000003).?;
    try testing.expect(other != user);
    f.world.users.characterRow(90000002).?.user = other;
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(2, admin_get));
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, home_get));
    try testing.expect(std.mem.find(u8, body(&f), admin_link) == null);
    try testing.expect(listsFree(&f));
}

test "login: with Postgres refusing or stopping, the admin space is 503 and the home page drops its link" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantAdmin(&f);
    f.world.users.refuse_list = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, admin_get));
    try testing.expect(listsFree(&f));
    f.world.users.refuse_list = true;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, home_get));
    try testing.expect(std.mem.find(u8, body(&f), logged_in_line_ann) != null);
    try testing.expect(std.mem.find(u8, body(&f), admin_link) == null);
    try testing.expect(listsFree(&f));
    f.storage.stop(f.now);
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(1, admin_get));
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, home_get));
    try testing.expect(std.mem.find(u8, body(&f), admin_link) == null);
    try testing.expect(listsFree(&f));
}

const logged_in_line_ann = "<p>Logged in as <strong>Ann Bee</strong>.</p>\n";

test "login: a first admin whose character is removed loses access on the next request" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantAdmin(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, admin_get));
    var buffer: [512]u8 = undefined;
    const form = "confirm=yes&character=90000002";
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try removeText(&buffer, site_origin, planted_cookie, form)));
    try testing.expect(f.world.users.characterRow(90000002) == null);
    // The session is the same one, unchanged: only Postgres says the access is gone.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(2, admin_get));
    try testing.expect(listsFree(&f));
}

test "login: every list in use answers the admin space 503, and the home page goes without its link" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantAdmin(&f);
    for (f.login.lists) |*listing| listing.owned = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, admin_get));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, home_get));
    try testing.expect(std.mem.find(u8, body(&f), admin_link) == null);
    try testing.expectEqual(@as(u64, 1), f.login.counts.admin_links_dropped);
    for (f.login.lists) |*listing| listing.owned = false;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, home_get));
    try testing.expect(std.mem.find(u8, body(&f), admin_link) != null);
    try testing.expectEqual(@as(u64, 1), f.login.counts.admin_links_dropped);
}

// ---- The admin pages ------------------------------------------------------------------------

const leave_get = "GET /admin/leave HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n";
const day: i64 = 24 * 60 * 60;

pub fn viewsFree(f: *const Fixture) bool {
    for (f.login.views) |*held| if (!held.free()) return false;
    return true;
}

fn availabilityGet(comptime query: []const u8) []const u8 {
    return "GET /admin/availability" ++ query ++ " HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n";
}

/// Plants another user whose main is `name` (character `id`), with a leave from `start` to
/// `end` days after the login's clock started, or none.
fn plantAway(f: *Fixture, id: i64, comptime name: []const u8, start: i64, end: i64) !i64 {
    const user = f.world.users.newUser(id).?;
    try testing.expect(f.world.users.link(id, user, "hashZ", name));
    const row = f.world.users.userRow(user).?;
    row.leave_start = vectors.now + start * day;
    row.leave_end = vectors.now + end * day;
    return user;
}

test "login: the do-not-kick list writes its audit entry, then lists who is away, soonest back first" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    // Planted latest back first, so only the statement's order puts them right; Dee and
    // Bea come back at the same moment and go by name.
    _ = try plantAway(&f, 90000005, "Dee Eff", 13, 16);
    _ = try plantAway(&f, 90000007, "Bea Fox", 12, 16);
    _ = try plantAway(&f, 90000004, "Cee Dee", 20, 30); // Starts too late for the list.
    _ = try plantAway(&f, 90000006, "Eve Gee", -9, 0); // Over the moment the page is read.
    const user = try plantAdmin(&f);
    const ann = f.world.users.userRow(user).?;
    ann.leave_start = vectors.now - day;
    ann.leave_end = vectors.now + 3 * day;
    @memcpy(ann.leave_note[0..12], "Moving house");
    ann.leave_note_len = 12;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, leave_get));
    try testing.expectEqualStrings("text/html; charset=utf-8", f.field("Content-Type: ").?);
    const page = body(&f);
    const ann_row = "<tr><td>Ann Bee</td><td>2</td><td>Fri 2025-12-05 05:46</td><td>Tue 2025-12-09 05:46</td><td>Moving house</td></tr>\n";
    const dee_row = "<tr><td>Dee Eff</td><td>1</td><td>Fri 2025-12-19 05:46</td><td>Mon 2025-12-22 05:46</td><td></td></tr>\n";
    const bea_row = "<tr><td>Bea Fox</td><td>1</td><td>Thu 2025-12-18 05:46</td><td>Mon 2025-12-22 05:46</td><td></td></tr>\n";
    try testing.expect(std.mem.find(u8, page, ann_row ++ bea_row ++ dee_row ++ "</table>\n") != null);
    try testing.expect(std.mem.find(u8, page, "Cee Dee") == null);
    try testing.expect(std.mem.find(u8, page, "Eve Gee") == null);
    try testing.expectEqual(@as(u32, 1), f.world.users.audits);
    try testing.expectEqual(user, f.world.users.audit_actor);
    try testing.expectEqualStrings("admin.leave_list.viewed", f.world.users.audit_action[0..f.world.users.audit_action_len]);
    // A HEAD is a view too.
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, "HEAD /admin/leave HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expectEqual(@as(usize, 0), body(&f).len);
    try testing.expectEqual(@as(u32, 2), f.world.users.audits);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: each admin page refuses anyone without its permission, and writes no entry" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, leave_get));
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, availabilityGet("")));
    // Named, but none of them is this user's.
    f.login.settings.first_admins = try admin.FirstAdmins.parse("90000002");
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(1, leave_get));
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(1, availabilityGet("?cell=3")));
    try testing.expectEqualStrings(html.layout.forbidden, body(&f));
    // With no session, the browser goes to log in.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(2, "GET /admin/leave HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings(login_type.login_path, f.field("Location: ").?);
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: an admin page answers 503 when its audit entry can't be written, and reads nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantAdmin(&f);
    f.world.users.refuse_audit = true;
    f.world.users.refuse_view = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, leave_get));
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    // The page's read never ran: the refusal planted for it is still there.
    try testing.expect(f.world.users.refuse_view);
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, availabilityGet("")));
    try testing.expectEqual(@as(u32, 1), f.world.users.audits);
    try testing.expect(!f.world.users.refuse_view);
    // Every view slot in use: 503 at once, and no entry.
    for (f.login.views) |*held| held.owned = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(1, leave_get));
    try testing.expectEqual(@as(u32, 1), f.world.users.audits);
    for (f.login.views) |*held| held.owned = false;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, leave_get));
    try testing.expectEqual(@as(u32, 2), f.world.users.audits);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: the availability overview counts each hour, in EVE time or the viewer's timezone" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantAdmin(&f);
    const ann = f.world.users.userRow(user).?;
    @memcpy(ann.timezone[0..13], "Europe/Berlin");
    ann.timezone_len = 13;
    @memcpy(ann.availability[0..11], "d 2000-2200");
    ann.availability_len = 11;
    _ = try plantAway(&f, 90000004, "Cee Dee", 30, 31); // No times saved: unknown.
    // Saturday 2025-12-06 in EVE time; Ann plays 19:00 to 21:00 UTC, cell 19 and 20.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, availabilityGet("?cell=19")));
    var page = body(&f);
    try testing.expect(std.mem.find(u8, page, "<th>Sat 12-06</th>") != null);
    try testing.expect(std.mem.find(u8, page, "<p>Saved no timezone or times, so not counted: 1.</p>") != null);
    try testing.expect(std.mem.find(u8, page, "?cell=18\">0</a>") != null);
    try testing.expect(std.mem.find(u8, page, "?cell=19\">1</a>") != null);
    try testing.expect(std.mem.find(u8, page, "?cell=20\">1</a>") != null);
    try testing.expect(std.mem.find(u8, page, "<h2>Sat 2025-12-06 19:00</h2>\n<ul>\n<li>Ann Bee</li>\n</ul>\n") != null);
    try testing.expectEqualStrings("admin.availability.viewed", f.world.users.audit_action[0..f.world.users.audit_action_len]);
    // In Ann's own timezone, the same evening is 20:00 to 22:00.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, availabilityGet("?in=local&cell=20")));
    page = body(&f);
    try testing.expect(std.mem.find(u8, page, "Times are in your timezone, Europe/Berlin.") != null);
    try testing.expect(std.mem.find(u8, page, "?cell=20&amp;in=local\">1</a>") != null);
    try testing.expect(std.mem.find(u8, page, "?cell=22&amp;in=local\">0</a>") != null);
    try testing.expect(std.mem.find(u8, page, "<li>Ann Bee</li>") != null);
    try testing.expectEqual(@as(u32, 2), f.world.users.audits);
    // A viewer with no timezone gets EVE time, and says so.
    ann.timezone_len = null;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, availabilityGet("?in=local")));
    try testing.expect(std.mem.find(u8, body(&f), "so times are EVE time (UTC).") != null);
    try testing.expectEqual(@as(u32, 3), f.world.users.audits);
    // A query it can't take is the request's fault, before anything is read or written.
    for ([_][]const u8{ availabilityGet("?cell=168"), availabilityGet("?in=utc"), availabilityGet("?cell=1&cell=2"), availabilityGet("?cell=%31") }) |text| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(2, text));
    }
    try testing.expectEqual(@as(u32, 3), f.world.users.audits);
    // The session and the permission come first: a bad query from someone who may not see
    // the page, or isn't logged in, gets that answer instead.
    f.login.settings.first_admins = try admin.FirstAdmins.parse("90000009");
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(2, availabilityGet("?cell=168")));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(3, "GET /admin/availability?cell=168 HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings(login_type.login_path, f.field("Location: ").?);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: the users pages refuse anyone without the users permission, and write no entry" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantUser(&f);
    try testing.expectEqual(@as(i64, 1), user);
    f.login.settings.first_admins = try admin.FirstAdmins.parse("90000002");
    try testing.expectEqual(login_type.Route.admin, f.login.match("/admin/users?name=a").?);
    try testing.expectEqual(login_type.Route.admin, f.login.match("/admin/user?id=1").?);
    // Refused for the permission before the query: one it couldn't read is 403 too.
    for ([_][]const u8{ groupGet("/admin/users"), groupGet("/admin/user?id=1"), groupGet("/admin/user"), groupGet("/admin/users?after=x") }) |text| {
        try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, text));
    }
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    // With no session: to the login. Neither page takes a POST.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, "GET /admin/user?id=1 HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("/login", f.field("Location: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(2, "POST /admin/users HTTP/1.1\r\nHost: a\r\n" ++
        "Origin: https://auth.example.org\r\n" ++ planted_cookie ++ "Content-Length: 0\r\n\r\n"));
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: the people list finds each person once by the start of any character's name, ignoring case" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantAdmin(&f); // Ann Bee, with Bob Cee: user 1.
    const dee = try plantPerson(&f, 90000004, "Dee Eff");
    try testing.expect(f.world.users.link(90000005, dee, "hashP", "bobby Two"));
    _ = try plantPerson(&f, 90000006, "Abe Gee");
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/users")));
    var page = body(&f);
    const abe_row = "name=\"id\" value=\"3\">Abe Gee</button></form></td><td>1</td></tr>\n";
    const ann_row = "name=\"id\" value=\"1\">Ann Bee</button></form></td><td>2</td></tr>\n";
    const dee_row = "name=\"id\" value=\"2\">Dee Eff</button></form></td><td>2</td></tr>\n";
    try testing.expect(std.mem.find(u8, page, abe_row ++ "<tr><td><form method=\"get\" action=\"/admin/user\"><button type=\"submit\" " ++
        ann_row ++ "<tr><td><form method=\"get\" action=\"/admin/user\"><button type=\"submit\" " ++ dee_row ++ "</table>\n") != null);
    try testing.expect(std.mem.find(u8, page, "3 in all.") != null);
    try testing.expect(std.mem.find(u8, page, "Previous") == null and std.mem.find(u8, page, "Next") == null);
    // The list writes no entry: only a person's page does.
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    // "BOB" starts Bob Cee (Ann's) and bobby Two (Dee's): two people, each once.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/users?name=+BOB")));
    page = body(&f);
    try testing.expect(std.mem.find(u8, page, ann_row) != null and std.mem.find(u8, page, dee_row) != null);
    try testing.expect(std.mem.find(u8, page, "Abe Gee") == null);
    try testing.expect(std.mem.find(u8, page, "2 found.") != null);
    try testing.expect(std.mem.find(u8, page, "<input name=\"name\" value=\"BOB\">") != null);
    // Nothing typed acts as a pattern.
    for ([_][]const u8{ groupGet("/admin/users?name=%25"), groupGet("/admin/users?name=_ob"), groupGet("/admin/users?name=ob") }) |text| {
        try testing.expectEqual(http_response.Status.ok, try f.ask(0, text));
        try testing.expect(std.mem.find(u8, body(&f), "No one has a character whose name starts with that.") != null);
    }
    // The page after a person starts after them, by their main's name then ID; the page
    // before them ends before them. A page with no one past its person is not found; a
    // query it can't take is the request's fault.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/users?after=3&main=Abe+Gee")));
    page = body(&f);
    try testing.expect(std.mem.find(u8, page, "Abe Gee") == null and std.mem.find(u8, page, ann_row ++ "<tr>") != null);
    try testing.expect(std.mem.find(u8, page, "<button type=\"submit\" name=\"before\" value=\"1\">Previous</button>") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/users?before=2&main=Dee+Eff")));
    page = body(&f);
    try testing.expect(std.mem.find(u8, page, abe_row) != null and std.mem.find(u8, page, ann_row) != null);
    try testing.expect(std.mem.find(u8, page, "Dee Eff") == null);
    try testing.expectEqual(http_response.Status.not_found, try f.ask(0, groupGet("/admin/users?after=2&main=Dee+Eff")));
    try testing.expectEqual(http_response.Status.not_found, try f.ask(0, groupGet("/admin/users?before=3&main=Abe+Gee")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupGet("/admin/users?after=1&before=2")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupGet("/admin/users?main=Abe+Gee")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupGet("/admin/users?name=%0A")));
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: a person's page writes its entry naming them, then shows their characters, groups and leave" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantAdmin(&f);
    try testing.expectEqual(@as(i64, 1), user);
    f.world.users.setLabel(90000002, "Alt <account>");
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/groups/create", "name=Caps&description=&kind=open")));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/member", "group=1&action=add&name=Bob+Cee")));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/member", "group=1&action=lead&user=1")));
    const ann = f.world.users.userRow(user).?;
    ann.leave_start = vectors.now - day;
    ann.leave_end = vectors.now + 3 * day;
    @memcpy(ann.leave_note[0..12], "Moving house");
    ann.leave_note_len = 12;
    const audits = f.world.users.audits;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/user?id=1")));
    const page = body(&f);
    try testing.expectEqual(audits + 1, f.world.users.audits);
    try testing.expectEqualStrings("admin.user.viewed", lastAudit(&f));
    try testing.expectEqual(user, f.world.users.audit_actor);
    try testing.expectEqual(user, f.world.users.audit_subject);
    try testing.expect(std.mem.find(u8, page, "<h1>User: Ann Bee</h1>") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Ann Bee</td><td>yes</td><td></td></tr>\n" ++
        "<tr><td>Bob Cee</td><td>no</td><td>Alt &lt;account&gt;</td></tr>\n</table>\n") != null);
    // The viewer holds the groups permission too: the group's name opens its page.
    try testing.expect(std.mem.find(u8, page, "name=\"id\" value=\"1\">Caps</button></form></td><td>yes</td></tr>") != null);
    try testing.expect(std.mem.find(u8, page, "<p>Away from Fri 2025-12-05 05:46 until Tue 2025-12-09 05:46, EVE time (UTC).</p>\n<p>Note: Moving house</p>") != null);
    // Never an owner hash or a token; the one form that changes anything is the fleet
    // commander permission's, whose statement lets only a first admin change it.
    try testing.expect(std.mem.find(u8, page, "hash") == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, page, "method=\"post\""));
    try testing.expect(std.mem.find(u8, page, "<form method=\"post\" action=\"/fleets/do\"><input type=\"hidden\" name=\"do\" value=\"commander\">") != null);
    // Someone who isn't there: the entry is still written first, then the page isn't found.
    try testing.expectEqual(http_response.Status.not_found, try f.ask(0, groupGet("/admin/user?id=77")));
    try testing.expectEqual(audits + 2, f.world.users.audits);
    try testing.expectEqual(@as(i64, 77), f.world.users.audit_subject);
    // A query it can't take is the request's fault, before any entry.
    for ([_][]const u8{ groupGet("/admin/user"), groupGet("/admin/user?id=0"), groupGet("/admin/user?id=01") }) |text| {
        try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, text));
    }
    try testing.expectEqual(audits + 2, f.world.users.audits);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: a person's page answers 503 when its entry can't be written, and reads nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantAdmin(&f);
    f.world.users.refuse_audit = true;
    f.world.groups.refuse_read = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, groupGet("/admin/user?id=1")));
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    // The person's read never ran: the refusal planted for it is still there.
    try testing.expect(f.world.groups.refuse_read);
    // Written, then the read refused: 503 too.
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, groupGet("/admin/user?id=1")));
    try testing.expectEqual(@as(u32, 1), f.world.users.audits);
    try testing.expect(!f.world.groups.refuse_read);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/user?id=1")));
    try testing.expectEqual(@as(u32, 2), f.world.users.audits);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

// ---- The contact email and the privacy page ----------------------------------------------

fn inactiveGet(comptime query: []const u8) []const u8 {
    return "GET /admin/inactive" ++ query ++ " HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n";
}

test "login: who hasn't been seen writes its entry with the filter, then lists the longest unseen first" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const admin_user = try plantAdmin(&f);
    f.world.users.userRow(admin_user).?.last_login = vectors.now;
    const cee = try plantPerson(&f, 90000005, "Cee Dee");
    f.world.users.userRow(cee).?.last_login = vectors.now - 45 * day;
    const dee = try plantAway(&f, 90000006, "Dee Eff", -1, 3);
    f.world.users.userRow(dee).?.last_login = vectors.now - 31 * day;
    f.world.users.userRow(dee).?.features = 4;
    // Never logged in since the time was recorded: first.
    _ = try plantPerson(&f, 90000007, "Eve Gee");
    const fay = try plantPerson(&f, 90000008, "Fay Hu");
    f.world.users.userRow(fay).?.last_login = vectors.now - 29 * day;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, inactiveGet("")));
    const page = body(&f);
    const eve = "<tr><td>Eve Gee</td><td></td><td>not since this was recorded</td><td>not shared</td><td>not shared</td><td>not shared</td><td>not since this was recorded</td><td>0</td><td>0</td><td></td><td>none</td></tr>\n";
    const cee_row = "<tr><td>Cee Dee</td><td></td><td>Wed 2025-10-22 05:46</td><td>not shared</td><td>not shared</td><td>not shared</td><td>not since this was recorded</td><td>0</td><td>0</td><td></td><td>none</td></tr>\n";
    const dee_row = "<tr><td>Dee Eff</td><td></td><td>Wed 2025-11-05 05:46</td><td>not since this was recorded</td><td>not since this was recorded</td><td>not since this was recorded</td><td>not since this was recorded</td><td>0</td><td>0</td><td>Fri 2025-12-05 05:46 to Tue 2025-12-09 05:46</td><td>none</td></tr>\n";
    try testing.expect(std.mem.find(u8, page, eve ++ cee_row ++ dee_row ++ "</table>\n") != null);
    try testing.expect(std.mem.find(u8, page, "Fay Hu") == null);
    try testing.expect(std.mem.find(u8, page, "Ann Bee") == null);
    try testing.expectEqualStrings("admin.inactive.viewed", lastAudit(&f));
    try testing.expectEqualStrings("days=30 page=0", f.world.users.audit_detail[0..f.world.users.audit_detail_len]);
    try testing.expectEqual(@as(u32, 1), f.world.users.audits);
    // A shorter filter takes Fay in; a later page has nobody.
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, inactiveGet("?days=14")));
    try testing.expect(std.mem.find(u8, body(&f), "Fay Hu") != null);
    try testing.expectEqualStrings("days=14 page=0", f.world.users.audit_detail[0..f.world.users.audit_detail_len]);
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, inactiveGet("?days=90&page=1")));
    try testing.expect(std.mem.find(u8, body(&f), "<p>Nobody on this page.</p>") != null);
    try testing.expectEqualStrings("days=90 page=1", f.world.users.audit_detail[0..f.world.users.audit_detail_len]);
    // A filter that isn't one of the four is refused, once the permission is checked.
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, inactiveGet("?days=7")));
    try testing.expectEqual(@as(u32, 3), f.world.users.audits);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: who hasn't been seen needs its permission, and reads nothing without its entry" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    // No admin permission: refused before anything is written or read.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, inactiveGet("")));
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, inactiveGet("?days=7")));
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    try testing.expect(f.world.users.link(90000002, 1, "hashB", "Bob Cee"));
    f.login.settings.first_admins = try admin.FirstAdmins.parse("90000002");
    f.world.users.refuse_audit = true;
    f.world.users.refuse_view = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, inactiveGet("")));
    try testing.expect(f.world.users.refuse_view);
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, inactiveGet("")));
    try testing.expect(!f.world.users.refuse_view);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

// ---- Check-ins -----------------------------------------------------------------------------

const tokens = @import("../tokens/root.zig");
const mail_message = @import("../mail/message.zig");

/// Gives user `user` a confirmed address that opens with the fixture's keys, and their
/// choice for messages from leadership.
fn plantAddress(f: *Fixture, user: i64, text: []const u8, leadership: bool) !void {
    var random: mail_message.TestRandom = .{};
    var sealed: tokens.Sealed = undefined;
    try tokens.seal.seal(mail_message.TestRandom, &random, &f.token_keys, .contact_address, @intCast(user), text, &sealed);
    const row = for (&f.world.users.contacts) |*free| {
        if (free.user == 0) break free;
    } else return error.TestUnexpectedResult;
    row.* = .{ .user = user, .leadership = leadership };
    row.confirmed = .{ .version = sealed.version, .key_id = sealed.key_id, .nonce = sealed.nonce, .tag = sealed.tag, .len = sealed.len };
    @memcpy(row.confirmed.?.ciphertext[0..sealed.len], sealed.ciphertextSlice());
}

fn checkinPost(comptime form_body: []const u8) []const u8 {
    return groupPost(admin.inactivity.checkin_path, form_body);
}

test "login: a check-in goes to whoever can get one, once, and the page says how it went" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const leader = try plantAdmin(&f);
    f.world.users.userRow(leader).?.last_login = vectors.now;
    f.world.users.clock = vectors.now;
    f.login.settings.mail_daily_max = 300;
    const cee = try plantPerson(&f, 90000005, "Cee Dee");
    f.world.users.userRow(cee).?.last_login = vectors.now - 45 * day;
    try plantAddress(&f, cee, "cee@example.org", true);
    // An address, but messages from leadership not ticked.
    const dee = try plantPerson(&f, 90000006, "Dee Eff");
    f.world.users.userRow(dee).?.last_login = vectors.now - 40 * day;
    try plantAddress(&f, dee, "dee@example.org", false);
    // On leave.
    const eve = try plantAway(&f, 90000007, "Eve Gee", -1, 3);
    try plantAddress(&f, eve, "eve@example.org", true);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, inactiveGet("")));
    const list = body(&f);
    var digits: [64]u8 = undefined;
    try testing.expect(std.mem.find(u8, list, try std.fmt.bufPrint(&digits, "name=\"user\" value=\"{d}\"", .{cee})) != null);
    try testing.expect(std.mem.find(u8, list, try std.fmt.bufPrint(&digits, "name=\"user\" value=\"{d}\"", .{dee})) == null);
    try testing.expect(std.mem.find(u8, list, "<td>can&#39;t be emailed</td>") != null);
    try testing.expect(std.mem.find(u8, list, "Send a check-in to everyone on this page who can get one") != null);
    try testing.expect(std.mem.find(u8, list, "dee@example.org") == null and std.mem.find(u8, list, "cee@example.org") == null);
    const audits = f.world.users.audits;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, checkinPost("days=30&page=0")));
    try testing.expect(std.mem.find(u8, body(&f), "<p>Sent: 1.</p>\n") != null);
    try testing.expectEqual(audits + 1, f.world.users.audits);
    try testing.expectEqualStrings("admin.inactive.checkin", lastAudit(&f));
    try testing.expectEqual(cee, f.world.users.audit_subject);
    try testing.expectEqual(leader, f.world.users.audit_actor);
    try testing.expectEqual(@as(?i64, vectors.now), f.world.users.userRow(cee).?.last_checkin);
    try testing.expectEqual(@as(?i64, null), f.world.users.userRow(dee).?.last_checkin);
    // The email went to Cee's own address, sealed as a check-in for Cee.
    const mail = &f.world.users.last_mail;
    try testing.expectEqual(@as(i16, 2), mail.kind);
    const stored: tokens.seal.Stored = .{ .version = tokens.seal.version, .key_id = @intCast(mail.key_id), .nonce = &mail.nonce, .tag = &mail.tag, .ciphertext = mail.ciphertext[0..mail.len] };
    var plain: [mail_message.size_max]u8 = undefined;
    const opened = try mail_message.openMessage(&f.token_keys, stored, .checkin, @intCast(cee), &plain);
    try testing.expectEqualStrings("cee@example.org", opened.recipient);
    try testing.expect(std.mem.find(u8, opened.text, "checking in on Cee Dee, last seen there or in the game 45 days ago.") != null);
    // Again for Cee alone: too soon, so nobody can get one, and nothing more is written.
    var request: [512]u8 = undefined;
    const one = try std.fmt.bufPrint(&digits, "days=30&page=0&user={d}", .{cee});
    const text = try std.fmt.bufPrint(&request, "POST /admin/inactive/checkin HTTP/1.1\r\nHost: a\r\nOrigin: https://auth.example.org\r\n" ++
        planted_cookie ++ "Content-Length: {d}\r\n\r\n{s}", .{ one.len, one });
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, text));
    try testing.expect(std.mem.find(u8, body(&f), "<p>Nobody there can get a check-in now.</p>\n<p>Sent: 0.</p>\n") != null);
    try testing.expectEqual(audits + 1, f.world.users.audits);
    // A later page has nobody on it, so nobody there gets one.
    f.world.users.userRow(cee).?.last_checkin = vectors.now - 15 * day;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, checkinPost("days=30&page=1")));
    try testing.expect(std.mem.find(u8, body(&f), "<p>Sent: 0.</p>\n") != null);
    try testing.expectEqual(audits + 1, f.world.users.audits);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: the leader's daily check-ins stop the rest, and with email off there are none" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const leader = try plantAdmin(&f);
    f.world.users.userRow(leader).?.last_login = vectors.now;
    f.world.users.clock = vectors.now;
    f.login.settings.mail_daily_max = 300;
    const cee = try plantPerson(&f, 90000005, "Cee Dee");
    try plantAddress(&f, cee, "cee@example.org", true);
    const dee = try plantPerson(&f, 90000006, "Dee Eff");
    try plantAddress(&f, dee, "dee@example.org", true);
    const row = f.world.users.userRow(leader).?;
    row.checkins = 100;
    row.checkins_day = @divFloor(vectors.now, day);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, checkinPost("days=14&page=0")));
    try testing.expect(std.mem.find(u8, body(&f), "<p>Sent: 0.</p>\n<p>Stopped: you sent 100 check-ins today, the most a day.</p>\n<p>Not sent: 2.</p>\n") != null);
    try testing.expectEqual(@as(?i64, null), f.world.users.userRow(cee).?.last_checkin);
    // A new day.
    row.checkins_day -= 1;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, checkinPost("days=14&page=0")));
    try testing.expect(std.mem.find(u8, body(&f), "<p>Sent: 2.</p>\n") != null);
    try testing.expectEqual(@as(u8, 2), row.checkins);
    // A form this page never wrote is refused.
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, checkinPost("days=7&page=0")));
    // Email off: no buttons, and the form isn't there.
    f.login.settings.mail_daily_max = 0;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, inactiveGet("?days=14")));
    try testing.expect(std.mem.find(u8, body(&f), "checkin") == null);
    try testing.expectEqual(http_response.Status.not_found, try f.ask(2, checkinPost("days=14&page=0")));
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: a check-in needs the inactivity permission and the site's own origin" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    f.login.settings.mail_daily_max = 300;
    const audits = f.world.users.audits;
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, checkinPost("days=30&page=0")));
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(1, "POST /admin/inactive/checkin HTTP/1.1\r\nHost: a\r\nOrigin: https://evil.example\r\n" ++
        planted_cookie ++ "Content-Length: 14\r\n\r\ndays=30&page=0"));
    try testing.expectEqual(audits, f.world.users.audits);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}
