//! The pilot's groups page (roadmap core 58): `/groups`, its forms, and the page that says
//! why a form changed nothing.
//!
//! Job:
//!   Write the page from its read (group_list.zig), in four parts, each left out when it has
//!   no rows: the requests waiting on groups the pilot leads, with the asker's main and note
//!   and buttons that approve or refuse each; the pilot's groups, each with a button that
//!   leaves it; the pilot's waiting requests, each with a button that cancels it; and one
//!   page of the open and request groups they aren't in, by name, with a button that joins
//!   an open group and a note box and button that ask to join a request group. The last
//!   part shows `rows_max` groups a page, with earlier and later buttons. The first part
//!   shows the oldest `rows_max` requests and says how many more wait.
//!
//!   Read the form a button posts to `change_path` into a `Form`, and turn it into the
//!   change src/storage/groups.zig makes for the pilot, who is always the session's user,
//!   passed in by the caller. A leader decides only as a leader of that group: the
//!   statement checks it as it acts, so someone who lost the role a moment ago is refused.
//!   A change that changes nothing gets a `Notice` that says why.
//!
//!   Every value read back is written escaped.
//!
//! Inputs:
//!   A read that ended well and the page of it shown; form bodies and query strings,
//!   untrusted: every check is a named error, never an assertion.
//! Outputs:
//!   The page's HTML in the caller's buffer; a `Form`, a `Change` or a `Notice`.
//!
//! Limits: `page_size_max` and `notice_page_size_max`, from the read's rows_max and
//! places_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("../users/root.zig");
const rules = @import("../access/groups.zig");
const storage = @import("../storage/groups.zig");
const html = @import("../html/root.zig");
const forms = @import("../admin/group_forms.zig");
const form = @import("form.zig");
const list = @import("group_list.zig");

/// The page, and where its forms post.
pub const path = "/groups";
pub const change_path = "/groups/change";

const rows_max = list.rows_max;
const escape = html.render.escape_expansion_max;
/// Digits of an int8 above zero.
const id_digits_max: u32 = 19;
const value_attribute = " value=\"\"".len;

// ---- Forms -------------------------------------------------------------------------------

/// What a form asks: join an open group, ask to join a request group with a note, cancel
/// one's request, leave a group, or, as a leader, approve or refuse someone's request.
pub const Action = enum(u8) { join, ask, cancel, leave, approve, refuse };

pub const Form = struct {
    action: Action,
    group: u64,
    /// The asker, for approve and refuse; 0 otherwise.
    user: u64 = 0,
    /// The note to the group's leaders, for ask.
    note: rules.Text = .{},
};

pub const FormError = forms.FormError;

/// The form that `body` holds: `action` and `group`, `user` for a decision, `note` for an
/// ask. Other fields are ignored.
pub fn parseForm(body: []const u8) FormError!Form {
    assert(body.len <= constants.http_request_size_max);
    const action = try forms.choiceField(Action, body, "action");
    var result: Form = .{ .action = action, .group = try forms.idField(body, "group") };
    switch (action) {
        .approve, .refuse => result.user = try forms.idField(body, "user"),
        .ask => {
            var buffer: [rules.text_size_max * 2]u8 = undefined;
            result.note = try rules.parseText(try forms.textField(body, "note", &buffer));
        },
        .join, .cancel, .leave => {},
    }
    assert(result.group > 0);
    assert((result.user > 0) == (action == .approve or action == .refuse));
    return result;
}

/// The change `submitted` asks for, made by `actor`, the session's user. A decision is made
/// only as a leader of the group, never by the groups permission: that is the admin pages'.
pub fn changeOf(submitted: *const Form, actor: u64) storage.Change {
    assert(actor > 0);
    assert(submitted.group > 0);
    const change: storage.Change = switch (submitted.action) {
        .join => .initOwn(.join, actor, submitted.group),
        .cancel => .initOwn(.cancel, actor, submitted.group),
        .leave => .initOwn(.leave, actor, submitted.group),
        .ask => .initAsk(actor, submitted.group, &submitted.note),
        .approve => .initPerson(.approve, actor, false, submitted.group, submitted.user),
        .refuse => .initPerson(.refuse, actor, false, submitted.group, submitted.user),
    };
    assert(change.actor == actor and !change.admin);
    assert(change.group == submitted.group);
    return change;
}

/// The page of joinable groups a query asks for (`page=N`, 0 the first); other fields are
/// ignored.
pub fn parsePage(query: []const u8) error{QueryInvalid}!u32 {
    assert(query.len <= constants.http_request_size_max);
    const text = (form.value(query, "page") catch return error.QueryInvalid) orelse return 0;
    const page = forms.pageOf(text) catch return error.QueryInvalid;
    if (page > list.page_max) return error.QueryInvalid;
    assert(page == 0 or text[0] != '0');
    return page;
}

/// Why a form changed nothing, said on a page of its own.
pub const Notice = enum(u8) {
    group_missing,
    already_member,
    not_open,
    already_asked,
    not_asking,
    request_answered,
    not_member,
    not_leader,
    places_full,
    their_places_full,
    gone,

    /// Bytes of the longest text.
    pub const text_size_max: u32 = 128;

    pub fn text(notice: Notice) []const u8 {
        const result: []const u8 = switch (notice) {
            .group_missing => "That group no longer exists, or you can no longer see it, so nothing changed.",
            .already_member => "You are already in that group, so nothing changed.",
            .not_open => "That group no longer lets pilots join at once, so nothing changed.",
            .already_asked => "You have already asked to join that group, so nothing changed.",
            .not_asking => "That group no longer takes requests, or you are already in it, so nothing changed.",
            .request_answered => "That request was already answered or cancelled, so nothing changed.",
            .not_member => "You aren't in that group, so nothing changed.",
            .not_leader => "You don't lead that group, or it no longer takes requests, so nothing changed.",
            .places_full => "You are in, or have asked to join, as many groups as the app allows, so nothing changed.",
            .their_places_full => "That pilot is in, or has asked to join, as many groups as the app allows, so nothing changed.",
            .gone => "The group or the pilot left while the change was made, so nothing changed.",
        };
        assert(result.len > 0 and result.len <= text_size_max);
        assert(std.mem.endsWith(u8, result, "."));
        return result;
    }
};

/// What to say when `submitted` came to `outcome`, or null when it changed what it asked.
pub fn noticeOf(submitted: *const Form, outcome: storage.Outcome) ?Notice {
    assert(submitted.group > 0);
    const result: ?Notice = switch (outcome) {
        .done => null,
        .missing => .group_missing,
        .refused => switch (submitted.action) {
            .join => .not_open,
            .ask => .not_asking,
            .approve, .refuse => .not_leader,
            // Withdrawing is always allowed: a refusal is a statement this page doesn't know,
            // so it says nothing and the caller answers a retry.
            .cancel, .leave => null,
        },
        .unchanged => switch (submitted.action) {
            .join => .already_member,
            .ask => .already_asked,
            .cancel, .approve, .refuse => .request_answered,
            .leave => .not_member,
        },
    };
    assert(outcome != .done or result == null);
    assert(result != null or outcome == .done or outcome == .refused);
    return result;
}

/// What to say when Postgres refused `submitted` for `refusal`, or null when the form can't
/// name why (a retry may work).
pub fn noticeOfRefusal(submitted: *const Form, refusal: storage.Refusal) ?Notice {
    assert(submitted.group > 0);
    const result: ?Notice = switch (refusal) {
        .places_full => if (submitted.action == .approve) .their_places_full else .places_full,
        .gone => .gone,
        // No form here names a group, and so none can take a name or make one.
        .name_taken, .groups_full, .other => null,
    };
    assert(result != .their_places_full or submitted.action == .approve);
    return result;
}

// ---- The page ----------------------------------------------------------------------------

const page_start = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Your groups - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Your groups</h1>
    \\
);
const page_empty = html.markup("<p>No groups to show yet.</p>\n");
const page_end = html.markup(
    \\<p><a href="/">Home</a></p>
    \\</body>
    \\</html>
    \\
);

const lead_start = html.markup("<h2>Requests waiting on groups you lead</h2>\n<table>\n" ++
    "<tr><th>Group</th><th>Main</th><th>Note</th><th>Decide</th></tr>\n");
const lead_more_start = html.markup("<p>");
const lead_more_end = html.markup("</p>\n");
const lead_more_size_max: u32 = 96;
const member_start = html.markup("<h2>Your groups</h2>\n<table>\n<tr><th>Group</th><th>Kind</th><th>Role</th><th></th></tr>\n");
const asking_start = html.markup("<h2>Your waiting requests</h2>\n<table>\n<tr><th>Group</th><th></th></tr>\n");
const open_start = html.markup("<h2>Groups you can join</h2>\n<table>\n<tr><th>Group</th><th>Kind</th><th>Description</th><th></th></tr>\n");
const table_end = html.markup("</table>\n");

const row_start = html.markup("<tr><td>");
const cell_next = html.markup("</td><td>");
const row_end = html.markup("</td></tr>\n");
const no_main = html.markup("(no main)");
const form_start = html.markup("<form method=\"post\" action=\"" ++ change_path ++ "\"><input type=\"hidden\" name=\"group\"");
const form_user = html.markup("><input type=\"hidden\" name=\"user\"");
const decide_end = html.markup("><button type=\"submit\" name=\"action\" value=\"approve\">Approve</button> " ++
    "<button type=\"submit\" name=\"action\" value=\"refuse\">Refuse</button></form>");
const role_leader = html.markup("leader");
const role_member = html.markup("member");
const leave_end = html.markup("><button type=\"submit\" name=\"action\" value=\"leave\">Leave</button></form>");
const cancel_end = html.markup("><button type=\"submit\" name=\"action\" value=\"cancel\">Cancel request</button></form>");
const join_end = html.markup("><button type=\"submit\" name=\"action\" value=\"join\">Join</button></form>");
const ask_end = html.markup(std.fmt.comptimePrint("><label>Note <input name=\"note\" maxlength=\"{d}\"></label> ", .{rules.text_size_max}) ++
    "<button type=\"submit\" name=\"action\" value=\"ask\">Ask to join</button></form>");

const pager_start = html.markup("<p>");
const pager_end = html.markup("</p>\n");
const pager_button = html.markup(" <form method=\"get\" action=\"" ++ path ++ "\"><button type=\"submit\" name=\"page\"");
const pager_earlier = html.markup(">Earlier groups</button></form>");
const pager_later = html.markup(">Later groups</button></form>");
const pager_text_size_max: u32 = 64;
const pager_size_max: u32 = pager_start.trusted_bytes.len + pager_text_size_max + pager_end.trusted_bytes.len +
    2 * (pager_button.trusted_bytes.len + value_attribute + 10 + pager_earlier.trusted_bytes.len);

comptime {
    assert(pager_earlier.trusted_bytes.len >= pager_later.trusted_bytes.len);
    assert(role_leader.trusted_bytes.len == role_member.trusted_bytes.len);
    assert(join_end.trusted_bytes.len < ask_end.trusted_bytes.len);
    assert(std.fmt.count("Showing {d} to {d} of {d}.", .{ list.open_total_max, list.open_total_max, list.open_total_max }) <= pager_text_size_max);
    assert(std.fmt.count("{d} more wait; the oldest are shown.", .{list.lead_total_max}) <= lead_more_size_max);
}

const lead_row_size_max: u32 = row_start.trusted_bytes.len + rules.name_size_max * escape + 2 * cell_next.trusted_bytes.len +
    users.name_size_max * escape + rules.text_size_max * escape + cell_next.trusted_bytes.len + form_start.trusted_bytes.len +
    2 * (value_attribute + id_digits_max) + form_user.trusted_bytes.len + decide_end.trusted_bytes.len + row_end.trusted_bytes.len;
const own_row_size_max: u32 = row_start.trusted_bytes.len + rules.name_size_max * escape + 2 * cell_next.trusted_bytes.len +
    "request".len + role_leader.trusted_bytes.len + cell_next.trusted_bytes.len + form_start.trusted_bytes.len +
    value_attribute + id_digits_max + @max(leave_end.trusted_bytes.len, cancel_end.trusted_bytes.len) + row_end.trusted_bytes.len;
const open_row_size_max: u32 = row_start.trusted_bytes.len + rules.name_size_max * escape + 2 * cell_next.trusted_bytes.len +
    "request".len + rules.text_size_max * escape + cell_next.trusted_bytes.len + form_start.trusted_bytes.len +
    value_attribute + id_digits_max + ask_end.trusted_bytes.len + row_end.trusted_bytes.len;

/// The longest page: every part at its most rows, each value at its longest escaped. The
/// pilot's groups and requests share `places_max` rows, and both headings may show.
pub const page_size_max: u32 = page_start.trusted_bytes.len + page_empty.trusted_bytes.len +
    lead_start.trusted_bytes.len + rows_max * lead_row_size_max + table_end.trusted_bytes.len +
    lead_more_start.trusted_bytes.len + lead_more_size_max + lead_more_end.trusted_bytes.len +
    member_start.trusted_bytes.len + asking_start.trusted_bytes.len + list.places_max * own_row_size_max +
    2 * table_end.trusted_bytes.len + open_start.trusted_bytes.len + rows_max * open_row_size_max +
    table_end.trusted_bytes.len + pager_size_max + page_end.trusted_bytes.len;

comptime {
    // The page and its head fit one response buffer.
    assert(page_size_max + constants.http_response_head_room <= constants.http_response_size_max);
}

/// Writes the page from its read, `page` the page of joinable groups it shows.
pub fn render(buffer: []u8, job: *const list.Job, page: u32) html.render.Error![]const u8 {
    assert(buffer.len > 0);
    assert(page == job.page and page <= list.page_max);
    var writer: html.Writer = .init(buffer);
    try writer.raw(page_start);
    const lead = job.leading();
    if (lead.len > 0) try writer.raw(lead_start);
    for (lead) |*row| try leadRow(&writer, row);
    if (lead.len > 0) try leadEnd(&writer, lead.len, job.total(.lead));
    const groups = job.memberships();
    if (groups.len > 0) try writer.raw(member_start);
    for (groups) |*row| try ownRow(&writer, row, .member);
    if (groups.len > 0) try writer.raw(table_end);
    const waiting = job.asking();
    if (waiting.len > 0) try writer.raw(asking_start);
    for (waiting) |*row| try ownRow(&writer, row, .asking);
    if (waiting.len > 0) try writer.raw(table_end);
    const open = job.joinable();
    if (open.len > 0) try writer.raw(open_start);
    for (open) |*row| try openRow(&writer, row);
    if (open.len > 0) {
        try writer.raw(table_end);
        try pager(&writer, page, @intCast(open.len), job.total(.open));
    }
    if (lead.len + groups.len + waiting.len + open.len == 0) try writer.raw(page_empty);
    try writer.raw(page_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    assert(written.len <= page_size_max);
    return written;
}

fn leadRow(writer: *html.Writer, row: *const list.LeadRow) html.render.Error!void {
    assert(row.group > 0 and row.user > 0);
    assert(writer.context == .text);
    var digits: [id_digits_max]u8 = undefined;
    try writer.raw(row_start);
    try writer.text(row.group_name.slice());
    try writer.raw(cell_next);
    if (row.main.slice()) |name| try writer.text(name) else try writer.raw(no_main);
    try writer.raw(cell_next);
    try writer.text(row.note.slice());
    try writer.raw(cell_next);
    try writer.raw(form_start);
    try writer.attribute("value", std.fmt.bufPrint(&digits, "{d}", .{row.group}) catch unreachable);
    try writer.raw(form_user);
    try writer.attribute("value", std.fmt.bufPrint(&digits, "{d}", .{row.user}) catch unreachable);
    try writer.raw(decide_end);
    try writer.raw(row_end);
}

/// Ends the first part's table, saying how many more requests wait than it shows.
fn leadEnd(writer: *html.Writer, shown: usize, total: u64) html.render.Error!void {
    assert(shown > 0 and shown <= rows_max);
    assert(shown <= total);
    try writer.raw(table_end);
    if (shown == total) return;
    var text: [lead_more_size_max]u8 = undefined;
    try writer.raw(lead_more_start);
    try writer.text(std.fmt.bufPrint(&text, "{d} more wait; the oldest are shown.", .{total - shown}) catch unreachable);
    try writer.raw(lead_more_end);
}

fn ownRow(writer: *html.Writer, row: *const list.OwnRow, part: list.Part) html.render.Error!void {
    assert(part == .member or part == .asking);
    assert(row.group > 0 and (part == .member or !row.leader));
    var digits: [id_digits_max]u8 = undefined;
    try writer.raw(row_start);
    try writer.text(row.name.slice());
    try writer.raw(cell_next);
    if (part == .member) {
        try writer.text(@tagName(row.kind));
        try writer.raw(cell_next);
        if (row.leader) try writer.raw(role_leader) else try writer.raw(role_member);
        try writer.raw(cell_next);
    }
    try writer.raw(form_start);
    try writer.attribute("value", std.fmt.bufPrint(&digits, "{d}", .{row.group}) catch unreachable);
    if (part == .member) try writer.raw(leave_end) else try writer.raw(cancel_end);
    try writer.raw(row_end);
}

fn openRow(writer: *html.Writer, row: *const list.OpenRow) html.render.Error!void {
    assert(row.group > 0);
    assert(row.kind != .hidden);
    var digits: [id_digits_max]u8 = undefined;
    try writer.raw(row_start);
    try writer.text(row.name.slice());
    try writer.raw(cell_next);
    try writer.text(@tagName(row.kind));
    try writer.raw(cell_next);
    try writer.text(row.description.slice());
    try writer.raw(cell_next);
    try writer.raw(form_start);
    try writer.attribute("value", std.fmt.bufPrint(&digits, "{d}", .{row.group}) catch unreachable);
    if (row.kind == .open) try writer.raw(join_end) else try writer.raw(ask_end);
    try writer.raw(row_end);
}

/// Writes which joinable groups the page shows and the buttons to the pages before and
/// after it, when there are any.
fn pager(writer: *html.Writer, page: u32, count: u32, total: u64) html.render.Error!void {
    assert(count > 0 and count <= rows_max);
    assert(writer.context == .text);
    const first: u64 = @as(u64, page) * rows_max;
    assert(first + count <= total);
    var text: [pager_text_size_max]u8 = undefined;
    try writer.raw(pager_start);
    try writer.text(std.fmt.bufPrint(&text, "Showing {d} to {d} of {d}.", .{ first + 1, first + count, total }) catch unreachable);
    if (page > 0) {
        try writer.raw(pager_button);
        try writer.attribute("value", std.fmt.bufPrint(&text, "{d}", .{page - 1}) catch unreachable);
        try writer.raw(pager_earlier);
    }
    if (first + count < total) {
        try writer.raw(pager_button);
        try writer.attribute("value", std.fmt.bufPrint(&text, "{d}", .{page + 1}) catch unreachable);
        try writer.raw(pager_later);
    }
    try writer.raw(pager_end);
}

const notice_start = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Nothing changed - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Nothing changed</h1>
    \\<p>
);
const notice_end = html.markup(
    \\</p>
    \\<p><a href="/groups">Back to your groups</a></p>
    \\</body>
    \\</html>
    \\
);

pub const notice_page_size_max: u32 = notice_start.trusted_bytes.len + Notice.text_size_max * escape +
    notice_end.trusted_bytes.len;

/// Writes the page that says why a form changed nothing, with a link back to the groups.
pub fn renderNotice(buffer: []u8, notice: Notice) html.render.Error![]const u8 {
    assert(buffer.len > 0);
    assert(notice.text().len <= Notice.text_size_max);
    var writer: html.Writer = .init(buffer);
    try writer.raw(notice_start);
    try writer.text(notice.text());
    try writer.raw(notice_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    assert(written.len <= notice_page_size_max);
    return written;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "groups page: a form names its action and group, a decision its asker, and an ask its note" {
    const join = try parseForm("action=join&group=4");
    try testing.expect(join.action == .join and join.group == 4 and join.user == 0);
    const ask = try parseForm("group=4&action=ask&note=+Let+me+in%21+");
    try testing.expectEqualStrings("Let me in!", ask.note.slice());
    const approve = try parseForm("action=approve&group=4&user=9");
    try testing.expectEqual(@as(u64, 9), approve.user);
    try testing.expectError(error.FieldInvalid, parseForm("action=approve&group=4"));
    try testing.expectError(error.FieldInvalid, parseForm("action=ask&group=4"));
    try testing.expectError(error.ChoiceInvalid, parseForm("action=add&group=4"));
    try testing.expectError(error.IdInvalid, parseForm("action=leave&group=0"));
    try testing.expectError(error.IdInvalid, parseForm("action=leave&group=04"));
    try testing.expectError(error.FieldInvalid, parseForm("action=leave&group=4&group=5"));
    try testing.expectError(error.TextCharacterRefused, parseForm("action=ask&group=4&note=a%07b"));
    const long = "action=ask&group=4&note=" ++ @as([rules.text_size_max + 1]u8, @splat('x'));
    try testing.expectError(error.TextTooLong, parseForm(long));
}

test "groups page: the change is the session's user's, and a decision never uses the groups permission" {
    const approve = try parseForm("action=approve&group=4&user=9");
    const change = changeOf(&approve, 2);
    try testing.expect(change.action == .approve and change.actor == 2 and change.subject == 9 and !change.admin);
    const ask = try parseForm("action=ask&group=4&note=hi");
    const asked = changeOf(&ask, 2);
    try testing.expect(asked.action == .ask and asked.actor == 2 and asked.subject == 0);
    try testing.expectEqualStrings("hi", asked.note.slice());
    for ([_][]const u8{ "join", "cancel", "leave" }, [_]storage.Action{ .join, .cancel, .leave }) |name, action| {
        var body: [32]u8 = undefined;
        const own = try parseForm(try std.fmt.bufPrint(&body, "action={s}&group=4", .{name}));
        try testing.expectEqual(action, changeOf(&own, 2).action);
    }
}

test "groups page: a page query is plain decimal up to the last page" {
    try testing.expectEqual(@as(u32, 0), try parsePage(""));
    try testing.expectEqual(@as(u32, 0), try parsePage("page=0"));
    try testing.expectEqual(@as(u32, 31), try parsePage("x=1&page=31"));
    try testing.expectError(error.QueryInvalid, parsePage("page=32"));
    try testing.expectError(error.QueryInvalid, parsePage("page=01"));
    try testing.expectError(error.QueryInvalid, parsePage("page=-1"));
    try testing.expectError(error.QueryInvalid, parsePage("page=1&page=2"));
}

test "groups page: each outcome that changed nothing has its notice" {
    const decide = try parseForm("action=refuse&group=4&user=9");
    try testing.expectEqual(Notice.not_leader, noticeOf(&decide, .refused).?);
    try testing.expectEqual(Notice.request_answered, noticeOf(&decide, .unchanged).?);
    try testing.expectEqual(Notice.group_missing, noticeOf(&decide, .missing).?);
    try testing.expectEqual(@as(?Notice, null), noticeOf(&decide, .done));
    const join = try parseForm("action=join&group=4");
    try testing.expectEqual(Notice.not_open, noticeOf(&join, .refused).?);
    try testing.expectEqual(Notice.already_member, noticeOf(&join, .unchanged).?);
    try testing.expectEqual(Notice.places_full, noticeOfRefusal(&join, .places_full).?);
    try testing.expectEqual(Notice.gone, noticeOfRefusal(&join, .gone).?);
    try testing.expectEqual(@as(?Notice, null), noticeOfRefusal(&join, .other));
    const approve = try parseForm("action=approve&group=4&user=9");
    try testing.expectEqual(Notice.their_places_full, noticeOfRefusal(&approve, .places_full).?);
    for (std.enums.values(Notice)) |notice| try testing.expect(notice.text().len <= Notice.text_size_max);
}

fn filled(comptime T: type, byte: u8) T {
    var result: T = .{ .len = T.bytes_max };
    @memset(&result.bytes, byte);
    return result;
}

test "groups page: the longest page and notice fit their bounds, every value escaped" {
    const buffer = try testing.allocator.alloc(u8, page_size_max);
    defer testing.allocator.free(buffer);
    var job: list.Job = .init(1, list.page_max);
    var main: @import("../admin/group_reads.zig").MainName = .{ .len = users.name_size_max };
    @memset(&main.bytes, '"');
    const big: u64 = std.math.maxInt(i64);
    for (&job.lead) |*row| row.* = .{ .group = big, .group_name = filled(rules.Name, '"'), .user = big, .main = main, .note = filled(rules.Text, '"') };
    for (&job.own, 0..) |*row, at| row.* = .{ .group = big, .name = filled(rules.Name, '"'), .kind = .request, .leader = at < 128 };
    for (&job.open) |*row| row.* = .{ .group = big, .name = filled(rules.Name, '"'), .kind = .request, .description = filled(rules.Text, '"') };
    job.counts = .{ rows_max, 128, 128, rows_max };
    job.totals = .{ list.lead_total_max, 128, 128, list.open_total_max };
    job.done = true;
    const page = try render(buffer, &job, list.page_max);
    try testing.expect(page.len <= page_size_max);
    try testing.expect(std.mem.find(u8, page, "Earlier groups") != null);
    try testing.expect(std.mem.find(u8, page, "Later groups") == null);
    try testing.expect(std.mem.find(u8, page, "more wait; the oldest are shown.") != null);
    for (std.enums.values(Notice)) |notice| {
        const written = try renderNotice(buffer, notice);
        try testing.expect(written.len <= notice_page_size_max);
    }
}

test "groups page: an empty read says so, and each part shows only with rows" {
    var buffer: [4096]u8 = undefined;
    var job: list.Job = .init(1, 0);
    job.done = true;
    const empty = try render(&buffer, &job, 0);
    try testing.expect(std.mem.find(u8, empty, "<p>No groups to show yet.</p>") != null);
    try testing.expect(std.mem.find(u8, empty, "<h2>") == null);
    job.own[0] = .{ .group = 3, .name = try rules.parseName("Miners & co"), .kind = .hidden, .leader = false };
    job.counts[2] = 1;
    job.totals[2] = 1;
    const asking = try render(&buffer, &job, 0);
    try testing.expect(std.mem.find(u8, asking, "<h2>Your waiting requests</h2>") != null);
    try testing.expect(std.mem.find(u8, asking, "<h2>Your groups</h2>") == null);
    try testing.expect(std.mem.find(u8, asking, "Miners &amp; co</td><td><form method=\"post\" action=\"/groups/change\"><input type=\"hidden\" name=\"group\" value=\"3\"><button type=\"submit\" name=\"action\" value=\"cancel\">") != null);
    try testing.expect(std.mem.find(u8, asking, "No groups to show yet.") == null);
}
