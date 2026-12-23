//! Tests of the groups pages and their forms (login_groups.zig and login_admin.zig).

const std = @import("std");
const testing = std.testing;
const http_response = @import("http_response.zig");
const login_type = @import("login.zig");
const session = @import("../sessions/session.zig");
const stand_in = @import("../pg/stand_in.zig");
const admin = @import("../admin/root.zig");
const login_admin_test = @import("login_admin_test.zig");
const login_test = @import("login_test.zig");

const Fixture = login_test.Fixture;
const body = login_test.body;
const listsFree = login_test.listsFree;
const plantUser = login_test.plantUser;
const planted_cookie = login_test.planted_cookie;
const planted_id = login_test.planted_id;
const plantAdmin = login_admin_test.plantAdmin;
const viewsFree = login_admin_test.viewsFree;

pub const account_line = "<p><a href=\"/account\">Your account: timezone and when you play</a></p>\n";
pub const groups_line = "<p><a href=\"/groups\">Your groups</a></p>\n";

// ---- The groups admin pages -------------------------------------------------------------

/// A groups form posted from the site with the planted session.
pub fn groupPost(comptime path: []const u8, comptime form_body: []const u8) []const u8 {
    return comptime "POST " ++ path ++ " HTTP/1.1\r\nHost: a\r\nOrigin: https://auth.example.org\r\n" ++ planted_cookie ++
        std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n", .{form_body.len}) ++ form_body;
}

pub fn groupGet(comptime target: []const u8) []const u8 {
    return comptime "GET " ++ target ++ " HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n";
}

pub fn lastAudit(f: *const Fixture) []const u8 {
    return f.world.users.audit_action[0..f.world.users.audit_action_len];
}

/// Plants another person whose one character, `id`, is `name`.
pub fn plantPerson(f: *Fixture, id: i64, comptime name: []const u8) !i64 {
    const user = f.world.users.newUser(id).?;
    try testing.expect(f.world.users.link(id, user, "hashP", name));
    return user;
}

test "login: the groups pages and their forms refuse anyone without the groups permission" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    f.login.settings.first_admins = try admin.FirstAdmins.parse("90000002");
    const create = groupPost("/admin/groups/create", "name=Caps&description=&kind=open");
    try testing.expectEqual(login_type.Route.admin_form, f.login.match("/admin/groups/create").?);
    try testing.expectEqual(login_type.Route.admin, f.login.match("/admin/group?id=1").?);
    for ([_][]const u8{ groupGet("/admin/groups"), groupGet("/admin/group?id=1"), groupGet("/admin/requests"), create }) |text| {
        try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, text));
    }
    // Refused for the permission before its fields: a form that couldn't be read is 403 too.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, groupPost("/admin/group/delete", "group=1")));
    try testing.expectEqual(@as(u32, 0), f.world.groups.counts()[0]);
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    // From another site: refused before the session is read.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(1, "POST /admin/groups/create HTTP/1.1\r\nHost: a\r\n" ++
        "Origin: https://evil.example\r\n" ++ planted_cookie ++ "Content-Length: 0\r\n\r\n"));
    // With no session: to the login. A GET of a form's address is refused for its method.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, "POST /admin/group/edit HTTP/1.1\r\nHost: a\r\n" ++
        "Origin: https://auth.example.org\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("/login", f.field("Location: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(2, groupGet("/admin/groups/create")));
    try testing.expectEqualStrings("POST", f.field("Allow: ").?);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: an admin makes a group, sees it listed, edits it, and deletes it only with the box ticked" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantAdmin(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/groups")));
    try testing.expect(std.mem.find(u8, body(&f), "<p>No groups yet.</p>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "action=\"/admin/groups/create\"") != null);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/groups/create", "name=Cap+%3Cpilots%3E&description=Big+ships&kind=request")));
    try testing.expectEqualStrings("/admin/group?id=1", f.field("Location: ").?);
    try testing.expectEqualStrings("group.create", lastAudit(&f));
    try testing.expectEqual(user, f.world.users.audit_actor);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/groups")));
    try testing.expect(std.mem.find(u8, body(&f), "<button type=\"submit\" name=\"id\" value=\"1\">Cap &lt;pilots&gt;</button></form></td><td>request</td><td></td><td>0</td><td>0</td></tr>") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/group?id=1")));
    try testing.expect(std.mem.find(u8, body(&f), "<h1>Group: Cap &lt;pilots&gt;</h1>\n<p>Kind: request</p>\n<p>Big ships</p>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<p>No members.</p>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<option value=\"request\" selected>") != null);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/edit", "group=1&name=Capitals&description=&kind=hidden")));
    try testing.expectEqualStrings("/admin/group?id=1", f.field("Location: ").?);
    try testing.expectEqualStrings("group.edit", lastAudit(&f));
    try testing.expectEqualStrings("Capitals", f.world.groups.groupRow(1).?.nameSlice());
    // A delete with its box unticked is refused, and the group stays.
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupPost("/admin/group/delete", "group=1")));
    try testing.expect(f.world.groups.groupRow(1) != null);
    try testing.expectEqual(@as(u32, 2), f.world.users.audits);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/delete", "group=1&confirm=yes")));
    try testing.expectEqualStrings("/admin/groups", f.field("Location: ").?);
    try testing.expectEqualStrings("group.delete", lastAudit(&f));
    try testing.expect(f.world.groups.groupRow(1) == null);
    // Gone: its page isn't found, and a second delete says so.
    try testing.expectEqual(http_response.Status.not_found, try f.ask(0, groupGet("/admin/group?id=1")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/admin/group/delete", "group=1&confirm=yes")));
    try testing.expect(std.mem.find(u8, body(&f), "That group no longer exists, so nothing changed.") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<a href=\"/admin/groups\">Back to the groups</a>") != null);
    try testing.expectEqual(@as(u32, 3), f.world.users.audits);
    // A group's page needs its group; a page past the last is the query's fault.
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupGet("/admin/group")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupGet("/admin/groups?page=32")));
    // A page past the rows comes back with none, so nothing says how many there are.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/groups/create", "name=Caps&description=&kind=open")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/groups?page=0")));
    try testing.expectEqual(http_response.Status.not_found, try f.ask(0, groupGet("/admin/groups?page=1")));
    try testing.expectEqual(http_response.Status.not_found, try f.ask(0, groupGet("/admin/requests?page=1")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/requests")));
    try testing.expectEqual(http_response.Status.not_found, try f.ask(0, groupGet("/admin/group?id=3&page=0")));
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: a groups form from another site is refused before its session or permission is read" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantAdmin(&f);
    const body_text = "name=Caps&description=&kind=open";
    const head = "POST /admin/groups/create HTTP/1.1\r\nHost: a\r\nOrigin: https://evil.example\r\n";
    const length = std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n", .{body_text.len});
    // No session: 403 for the Origin, not 303 to the login.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, head ++ length ++ body_text));
    // An admin's session and a form the rules take: still 403, nothing made, no entry.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, head ++ planted_cookie ++ length ++ body_text));
    try testing.expectEqual(@as(u32, 0), f.world.groups.counts()[0]);
    try testing.expectEqual(@as(u32, 0), f.world.users.audits);
    // The same form from the site is made.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/groups/create", body_text)));
    try testing.expectEqual(@as(u32, 1), f.world.groups.counts()[0]);
}

test "login: an admin adds people by any character's exact name, gives and takes leadership, and removes them" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantAdmin(&f);
    const dee = try plantPerson(&f, 90000004, "Dee Eff");
    try testing.expectEqual(@as(i64, 2), dee); // The forms below name Dee by this ID.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/groups/create", "name=Caps&description=&kind=open")));
    // Bob Cee is the admin's alt: the admin is added, not a person of Bob's own.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/member", "group=1&action=add&name=Bob+Cee")));
    try testing.expectEqualStrings("/admin/group?id=1", f.field("Location: ").?);
    try testing.expectEqualStrings("group.add", lastAudit(&f));
    try testing.expect(f.world.groups.memberRow(1, user) != null);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/member", "group=1&action=add&name=Dee+Eff")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/admin/group/member", "group=1&action=add&name=Dee+Eff")));
    try testing.expect(std.mem.find(u8, body(&f), "They are already a member of that group, so nothing changed.") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<button type=\"submit\" name=\"id\" value=\"1\">Back to the group</button>") != null);
    // Not an exact name: nobody is added, and no entry is written.
    const audits = f.world.users.audits;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/admin/group/member", "group=1&action=add&name=dee+eff")));
    try testing.expect(std.mem.find(u8, body(&f), "No character has exactly that name, so nobody was added.") != null);
    try testing.expectEqual(audits, f.world.users.audits);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/member", "group=1&action=lead&user=2")));
    try testing.expectEqualStrings("group.leader_give", lastAudit(&f));
    try testing.expect(f.world.groups.memberRow(1, dee).?.leader);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/groups")));
    try testing.expect(std.mem.find(u8, body(&f), "<td>open</td><td>Dee Eff</td><td>2</td><td>0</td>") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/group?id=1")));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Ann Bee</td><td>no</td>") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Dee Eff</td><td>yes</td>") != null);
    try testing.expect(std.mem.find(u8, page, "value=\"unlead\">Take leadership</button>") != null);
    try testing.expect(std.mem.find(u8, page, "Ann Bee").? < std.mem.find(u8, page, "Dee Eff").?);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/member", "group=1&action=unlead&user=2")));
    try testing.expectEqualStrings("group.leader_take", lastAudit(&f));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/group/member", "group=1&action=remove&user=2")));
    try testing.expectEqualStrings("group.remove", lastAudit(&f));
    try testing.expect(f.world.groups.memberRow(1, dee) == null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/admin/group/member", "group=1&action=remove&user=2")));
    try testing.expect(std.mem.find(u8, body(&f), "They aren&#39;t a member of that group, so nothing changed.") != null);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: waiting requests are listed oldest first, approved or refused, and one answered meanwhile says so" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try plantAdmin(&f);
    const dee = try plantPerson(&f, 90000004, "Dee Eff");
    const eve = try plantPerson(&f, 90000005, "Eve Gee");
    try testing.expect(dee == 2 and eve == 3); // The forms below name them by these IDs.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/groups/create", "name=Caps&description=&kind=request")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/requests")));
    try testing.expect(std.mem.find(u8, body(&f), "<p>No requests wait.</p>") != null);
    // Eve asks first, then Dee.
    for ([_]i64{ eve, dee }, [_][]const u8{ "Let me in", "Please & thanks" }, 0..) |person, note, at| {
        f.world.groups.made += 1;
        f.world.groups.requests[at] = .{ .group = 1, .user = person, .note_len = @intCast(note.len), .order = f.world.groups.made };
        @memcpy(f.world.groups.requests[at].note[0..note.len], note);
    }
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/requests")));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "Eve Gee</td><td>") != null);
    try testing.expect(std.mem.find(u8, page, "Eve Gee").? < std.mem.find(u8, page, "Dee Eff").?);
    try testing.expect(std.mem.find(u8, page, "<td>Please &amp; thanks</td>") != null);
    try testing.expect(std.mem.find(u8, page, "value=\"approve\">Approve</button>") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/groups")));
    try testing.expect(std.mem.find(u8, body(&f), "<td>request</td><td></td><td>0</td><td>2</td>") != null);
    const audits = f.world.users.audits;
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/requests/decide", "decision=approve&group=1&user=3")));
    try testing.expectEqualStrings("/admin/requests", f.field("Location: ").?);
    try testing.expectEqualStrings("group.approve", lastAudit(&f));
    try testing.expectEqual(user, f.world.users.audit_actor);
    try testing.expect(f.world.groups.memberRow(1, eve) != null);
    // Approved already: a second approval changes nothing and says so, writing no entry.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/admin/requests/decide", "decision=approve&group=1&user=3")));
    try testing.expect(std.mem.find(u8, body(&f), "That request was already answered or cancelled, so nothing changed.") != null);
    try testing.expectEqual(audits + 1, f.world.users.audits);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/requests/decide", "decision=refuse&group=1&user=2")));
    try testing.expectEqualStrings("group.refuse", lastAudit(&f));
    try testing.expect(f.world.groups.memberRow(1, dee) == null and f.world.groups.requestRow(1, dee) == null);
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

test "login: a groups form the rules refuse is 400, a refused change says why or is 503, and so is a refused read" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantAdmin(&f);
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupPost("/admin/groups/create", "name=++&description=&kind=open")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupPost("/admin/groups/create", "name=A&description=&kind=secret")));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/admin/groups/create", "name=Caps&description=&kind=open")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/admin/groups/create", "name=CAPS&description=&kind=open")));
    try testing.expect(std.mem.find(u8, body(&f), "Another group already has that name, ignoring case, so nothing changed.") != null);
    f.world.groups.refuse_change = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, groupPost("/admin/group/edit", "group=1&name=B&description=&kind=open")));
    try testing.expectEqualStrings("Caps", f.world.groups.groupRow(1).?.nameSlice());
    f.world.groups.refuse_read = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, groupGet("/admin/groups")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/admin/groups")));
    try testing.expect(viewsFree(&f) and listsFree(&f));
}

// ---- The pilot's groups page ------------------------------------------------------------

/// Plants group `id`, named `name`, of `kind`, described by `description`.
fn plantGroup(f: *Fixture, id: i64, comptime name: []const u8, kind: stand_in.Groups.Kind, comptime description: []const u8) void {
    const row = &f.world.groups.groups[@intCast(id - 1)];
    row.* = .{ .id = id, .kind = kind, .name_len = name.len, .description_len = description.len };
    @memcpy(row.name[0..name.len], name);
    @memcpy(row.description[0..description.len], description);
    f.world.groups.next_group = @max(f.world.groups.next_group, id + 1);
}

/// Plants `user` in group `group`, a leader when `leader`.
fn plantMember(f: *Fixture, group: i64, user: i64, leader: bool) void {
    for (&f.world.groups.members) |*row| if (row.group == 0) {
        f.world.groups.made += 1;
        row.* = .{ .group = group, .user = user, .leader = leader, .order = f.world.groups.made };
        return;
    };
    unreachable;
}

/// Plants `user`'s request to join `group`, with `note`.
fn plantRequest(f: *Fixture, group: i64, user: i64, comptime note: []const u8) void {
    for (&f.world.groups.requests) |*row| if (row.group == 0) {
        f.world.groups.made += 1;
        row.* = .{ .group = group, .user = user, .note_len = note.len, .order = f.world.groups.made };
        @memcpy(row.note[0..note.len], note);
        return;
    };
    unreachable;
}

fn groupingsFree(f: *const Fixture) bool {
    for (f.login.groupings) |*held| if (!held.free()) return false;
    return true;
}

test "login: the groups page shows each part that has rows, never a hidden group to an outsider" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const ann = try plantUser(&f);
    const dee = try plantPerson(&f, 90000004, "Dee Eff");
    try testing.expectEqual(login_type.Route.groups, f.login.match("/groups?page=1").?);
    try testing.expectEqual(login_type.Route.group_change, f.login.match("/groups/change").?);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/groups")));
    try testing.expect(std.mem.find(u8, body(&f), "<p>No groups to show yet.</p>") != null);
    plantGroup(&f, 1, "Caps", .request, "Big ships");
    plantGroup(&f, 2, "Miners", .open, "Rocks & ore");
    plantGroup(&f, 3, "Spies", .hidden, "");
    plantGroup(&f, 4, "Haulers", .request, "");
    plantGroup(&f, 5, "Scouts", .hidden, "");
    plantMember(&f, 1, ann, true);
    plantMember(&f, 3, ann, false);
    plantRequest(&f, 4, ann, "Me too");
    plantRequest(&f, 1, dee, "Let <me> in");
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/groups")));
    const page = body(&f);
    try testing.expect(std.mem.find(u8, page, "<h2>Requests waiting on groups you lead</h2>") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Caps</td><td>Dee Eff</td><td>Let &lt;me&gt; in</td>") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"user\" value=\"2\"><button type=\"submit\" name=\"action\" value=\"approve\">") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Caps</td><td>request</td><td>leader</td>") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Spies</td><td>hidden</td><td>member</td>") != null);
    try testing.expect(std.mem.find(u8, page, "<h2>Your waiting requests</h2>\n<table>\n<tr><th>Group</th><th></th></tr>\n<tr><td>Haulers</td>") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Miners</td><td>open</td><td>Rocks &amp; ore</td>") != null);
    try testing.expect(std.mem.find(u8, page, "value=\"join\">Join</button>") != null);
    // Scouts is hidden and Ann isn't in it: it shows nowhere.
    try testing.expect(std.mem.find(u8, page, "Scouts") == null);
    try testing.expect(std.mem.find(u8, page, "Showing 1 to 1 of 1.") != null);
    // Dee leads nothing and is in nothing: only the joinable groups, Spies and Scouts not among them.
    var value: [32]u8 = undefined;
    f.world.put(&session.keyFor(&planted_id), try std.fmt.bufPrint(&value, "{d} Dee Eff", .{dee}));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/groups")));
    const theirs = body(&f);
    try testing.expect(std.mem.find(u8, theirs, "<h2>Requests waiting") == null);
    try testing.expect(std.mem.find(u8, theirs, "<h2>Your groups</h2>") == null);
    try testing.expect(std.mem.find(u8, theirs, "<h2>Your waiting requests</h2>\n<table>\n<tr><th>Group</th><th></th></tr>\n<tr><td>Caps</td>") != null);
    try testing.expect(std.mem.find(u8, theirs, "Spies") == null and std.mem.find(u8, theirs, "Scouts") == null);
    try testing.expect(std.mem.find(u8, theirs, "<tr><td>Haulers</td><td>request</td><td></td><td><form") != null);
    try testing.expect(std.mem.find(u8, theirs, "Haulers").? > std.mem.find(u8, theirs, "Groups you can join").?);
    try testing.expect(std.mem.find(u8, theirs, "Miners").? > std.mem.find(u8, theirs, "Haulers").?);
    // A page past the joinable groups isn't found; one past the last page is the query's fault.
    try testing.expectEqual(http_response.Status.not_found, try f.ask(0, groupGet("/groups?page=1")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupGet("/groups?page=32")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, "HEAD /groups HTTP/1.1\r\nHost: a\r\n" ++ planted_cookie ++ "\r\n"));
    try testing.expect(groupingsFree(&f) and viewsFree(&f));
}

test "login: the home page links the groups page, which with no session goes home" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/")));
    try testing.expect(std.mem.find(u8, body(&f), account_line ++ groups_line) != null);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /groups HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    // Without a session even a query the page refuses goes home: the session comes first.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "GET /groups?page=x HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(0, groupPost("/groups", "")));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(0, groupGet("/groups/change")));
    try testing.expectEqualStrings("POST", f.field("Allow: ").?);
}

test "login: a pilot joins, asks with a note, cancels and leaves, each as themselves" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const ann = try plantUser(&f);
    const dee = try plantPerson(&f, 90000004, "Dee Eff");
    plantGroup(&f, 1, "Caps", .request, "");
    plantGroup(&f, 2, "Miners", .open, "");
    // A form that names another user acts for the session's user all the same.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/groups/change", "action=join&group=2&user=2")));
    try testing.expectEqualStrings("/groups", f.field("Location: ").?);
    try testing.expectEqualStrings("group.join", lastAudit(&f));
    try testing.expectEqual(ann, f.world.users.audit_actor);
    try testing.expect(f.world.groups.memberRow(2, ann) != null and f.world.groups.memberRow(2, dee) == null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=join&group=2")));
    try testing.expect(std.mem.find(u8, body(&f), "You are already in that group, so nothing changed.") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<a href=\"/groups\">Back to your groups</a>") != null);
    // A request group can't be joined at once, only asked; asking writes no audit entry.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=join&group=1")));
    try testing.expect(std.mem.find(u8, body(&f), "That group no longer lets pilots join at once, so nothing changed.") != null);
    const audits = f.world.users.audits;
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/groups/change", "action=ask&group=1&note=Big+ships+please")));
    try testing.expectEqualStrings("Big ships please", f.world.groups.requestRow(1, ann).?.noteSlice());
    try testing.expectEqual(audits, f.world.users.audits);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=ask&group=1&note=")));
    try testing.expect(std.mem.find(u8, body(&f), "You have already asked to join that group, so nothing changed.") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=ask&group=2&note=")));
    try testing.expect(std.mem.find(u8, body(&f), "That group no longer takes requests, or you are already in it, so nothing changed.") != null);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/groups/change", "action=cancel&group=1")));
    try testing.expect(f.world.groups.requestRow(1, ann) == null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=cancel&group=1")));
    try testing.expect(std.mem.find(u8, body(&f), "That request was already answered or cancelled, so nothing changed.") != null);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/groups/change", "action=leave&group=2")));
    try testing.expectEqualStrings("group.leave", lastAudit(&f));
    try testing.expect(f.world.groups.memberRow(2, ann) == null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=leave&group=2")));
    try testing.expect(std.mem.find(u8, body(&f), "You aren&#39;t in that group, so nothing changed.") != null);
    try testing.expect(groupingsFree(&f));
}

test "login: a leader approves or refuses, and a non-leader, a lost role or a decided request change nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const ann = try plantUser(&f);
    const dee = try plantPerson(&f, 90000004, "Dee Eff");
    const eve = try plantPerson(&f, 90000005, "Eve Gee");
    try testing.expect(dee == 2 and eve == 3); // The forms below name them by these IDs.
    plantGroup(&f, 1, "Caps", .request, "");
    plantRequest(&f, 1, dee, "Hi");
    plantRequest(&f, 1, eve, "Hello");
    // Not a leader, nor even a member: refused, and nothing changes.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=approve&group=1&user=2")));
    try testing.expect(std.mem.find(u8, body(&f), "You don&#39;t lead that group, or it no longer takes requests, so nothing changed.") != null);
    plantMember(&f, 1, ann, false);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=refuse&group=1&user=2")));
    try testing.expect(std.mem.find(u8, body(&f), "You don&#39;t lead that group, or it no longer takes requests, so nothing changed.") != null);
    try testing.expect(f.world.groups.requestRow(1, dee) != null);
    // Even an admin decides here only as a leader: the groups permission is the admin pages'.
    f.login.settings.first_admins = try admin.FirstAdmins.parse("90000001");
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=approve&group=1&user=2")));
    try testing.expect(f.world.groups.memberRow(1, dee) == null);
    f.world.groups.memberRow(1, ann).?.leader = true;
    const audits = f.world.users.audits;
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/groups/change", "action=approve&group=1&user=2")));
    try testing.expectEqualStrings("/groups", f.field("Location: ").?);
    try testing.expectEqualStrings("group.approve", lastAudit(&f));
    try testing.expectEqual(ann, f.world.users.audit_actor);
    try testing.expect(f.world.groups.memberRow(1, dee) != null);
    // Decided already, by this leader or another: nothing changes and no entry is written.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=refuse&group=1&user=2")));
    try testing.expect(std.mem.find(u8, body(&f), "That request was already answered or cancelled, so nothing changed.") != null);
    try testing.expectEqual(audits + 1, f.world.users.audits);
    // The role taken away while the page was open: the statement sees it, and refuses.
    f.world.groups.memberRow(1, ann).?.leader = false;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=refuse&group=1&user=3")));
    try testing.expect(std.mem.find(u8, body(&f), "You don&#39;t lead that group, or it no longer takes requests, so nothing changed.") != null);
    try testing.expect(f.world.groups.requestRow(1, eve) != null);
    f.world.groups.memberRow(1, ann).?.leader = true;
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/groups/change", "action=refuse&group=1&user=3")));
    try testing.expectEqualStrings("group.refuse", lastAudit(&f));
    try testing.expect(f.world.groups.requestRow(1, eve) == null and f.world.groups.memberRow(1, eve) == null);
    // Another leader decides first: this leader's decision then changes nothing.
    const fay = try plantPerson(&f, 90000006, "Fay Hay");
    try testing.expectEqual(@as(i64, 4), fay);
    plantRequest(&f, 1, fay, "");
    f.world.groups.memberRow(1, dee).?.leader = true;
    var value: [32]u8 = undefined;
    f.world.put(&session.keyFor(&planted_id), try std.fmt.bufPrint(&value, "{d} Dee Eff", .{dee}));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/groups/change", "action=approve&group=1&user=4")));
    try testing.expectEqual(dee, f.world.users.audit_actor);
    f.world.put(&session.keyFor(&planted_id), try std.fmt.bufPrint(&value, "{d} Ann Bee", .{ann}));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=refuse&group=1&user=4")));
    try testing.expect(std.mem.find(u8, body(&f), "That request was already answered or cancelled, so nothing changed.") != null);
    try testing.expect(f.world.groups.memberRow(1, fay) != null);
    // A group turned hidden under its leader takes no decision: hiding it deleted its requests.
    plantRequest(&f, 1, fay, "");
    f.world.groups.groupRow(1).?.kind = .hidden;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=refuse&group=1&user=4")));
    try testing.expect(std.mem.find(u8, body(&f), "or it no longer takes requests, so nothing changed.") != null);
    try testing.expect(groupingsFree(&f));
}

test "login: a group turned hidden or deleted while the page was open says so" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    plantGroup(&f, 1, "Caps", .request, "");
    plantGroup(&f, 2, "Miners", .open, "");
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/groups")));
    try testing.expect(std.mem.find(u8, body(&f), "Caps") != null);
    f.world.groups.groupRow(1).?.kind = .hidden;
    f.world.groups.groupRow(2).?.* = .{};
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=ask&group=1&note=")));
    try testing.expect(std.mem.find(u8, body(&f), "That group no longer exists, or you can no longer see it, so nothing changed.") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupPost("/groups/change", "action=join&group=2")));
    try testing.expect(std.mem.find(u8, body(&f), "That group no longer exists, or you can no longer see it, so nothing changed.") != null);
    try testing.expectEqual(@as(u32, 0), f.world.groups.counts()[1] + f.world.groups.counts()[2]);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, groupGet("/groups")));
    try testing.expect(std.mem.find(u8, body(&f), "<p>No groups to show yet.</p>") != null);
}

test "login: a groups page form checks its Origin, then the session, then its fields" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const ann = try plantUser(&f);
    plantGroup(&f, 1, "Miners", .open, "");
    const form_body = "action=join&group=1";
    const length = std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n", .{form_body.len});
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, "POST /groups/change HTTP/1.1\r\nHost: a\r\nOrigin: https://evil.example\r\n" ++
        planted_cookie ++ length ++ form_body));
    // From another site with no session: 403 for the Origin, before the session sends it home.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, "POST /groups/change HTTP/1.1\r\nHost: a\r\nOrigin: https://evil.example\r\n" ++
        length ++ form_body));
    try testing.expect(f.world.groups.memberRow(1, ann) == null);
    // No session: home, even for a form the page's rules refuse.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, "POST /groups/change HTTP/1.1\r\nHost: a\r\nOrigin: https://auth.example.org\r\n" ++
        "Content-Length: 11\r\n\r\naction=nope"));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupPost("/groups/change", "action=nope&group=1")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupPost("/groups/change", "action=approve&group=1")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(0, groupGet("/groups?page=x")));
    try testing.expect(f.world.groups.memberRow(1, ann) == null);
    // A refused change or read is a retry.
    f.world.groups.refuse_change = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, groupPost("/groups/change", form_body)));
    f.world.groups.refuse_read = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, groupGet("/groups")));
    // Every slot held: 503 at once, and nothing changes; then a free slot serves it.
    for (f.login.groupings) |*held| held.owned = true;
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, groupPost("/groups/change", form_body)));
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(0, groupGet("/groups")));
    try testing.expect(f.world.groups.memberRow(1, ann) == null);
    for (f.login.groupings) |*held| held.owned = false;
    try testing.expectEqual(http_response.Status.see_other, try f.ask(0, groupPost("/groups/change", form_body)));
    try testing.expect(f.world.groups.memberRow(1, ann) != null);
    try testing.expect(groupingsFree(&f));
}

// ---- The users admin pages --------------------------------------------------------------
