//! The groups admin pages (roadmap core 57): the groups list, one group's page and the
//! waiting requests, each with its forms, and the page that says why a form changed
//! nothing.
//!
//! Job:
//!   Write each page from its read (group_reads.zig). `/admin/groups` lists every group
//!   with its kind, leaders, member count and waiting count, and has the form that makes
//!   one. `/admin/group?id=N` shows a group with the forms that edit or delete it (delete
//!   needs its confirm box ticked), lists its members with buttons that remove them or
//!   give or take leadership, and has the form that adds a person by any of their
//!   characters' exact names. `/admin/requests` lists every waiting request, oldest
//!   first, with buttons that approve or refuse it. Each list shows one page of rows
//!   with older and newer links.
//!
//!   Every value read back is written escaped; the forms post to the addresses in the
//!   admin page table (admin/root.zig), which need the same permission as these pages.
//!
//! Inputs:
//!   A read that ended well, and the page of it shown.
//! Outputs:
//!   The page's HTML in the caller's buffer.
//!
//! Limits: `page_size_max`, the longest page, from the reads' rows_max.

const std = @import("std");
const assert = std.debug.assert;
const users = @import("../users/root.zig");
const rules = @import("../access/groups.zig");
const html = @import("../html/root.zig");
const reads = @import("group_reads.zig");
const forms = @import("group_forms.zig");
const leave_list = @import("leave_list.zig");

const rows_max = reads.rows_max;
const escape = html.render.escape_expansion_max;
/// Digits of an int8 above zero.
const id_digits_max: u32 = 19;
/// Bytes of the longest pager: "Showing N to M of T." and an older and a newer button,
/// each at its longest, a group's with its hidden ID.
const pager_size_max: u32 = pager_start.trusted_bytes.len + pager_text_size_max + pager_end.trusted_bytes.len +
    2 * (pager_group.trusted_bytes.len + value_attribute + id_digits_max + pager_group_page.trusted_bytes.len +
        value_attribute + 10 + pager_older.trusted_bytes.len);
const pager_text_size_max: u32 = 64;

comptime {
    assert(std.fmt.count("Showing {d} to {d} of {d}.", .{ reads.requests_total_max, reads.requests_total_max, reads.requests_total_max }) <= pager_text_size_max);
    assert(pager_older.trusted_bytes.len == pager_newer.trusted_bytes.len);
}

fn head(comptime title: []const u8) []const u8 {
    return "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n" ++
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" ++ html.layout.style_link ++ "<title>" ++ title ++
        " - Coalition Connection</title>\n</head>\n<body>\n" ++ html.layout.admin_nav;
}

const page_end = html.markup(
    \\<p><a href="/admin/groups">Groups</a> | <a href="/admin/requests">Waiting requests</a> | <a href="/admin/">Admin</a></p>
    \\</body>
    \\</html>
    \\
);
const kind_select_start = "<select name=\"kind\">";
const kind_select_end = "</select></label></p>\n";

// ---- The groups list ---------------------------------------------------------------------

const groups_start = html.markup(head("Groups") ++ "<h1>Groups</h1>\n");
const groups_empty = html.markup("<p>No groups yet.</p>\n");
const groups_table_start = html.markup("<table>\n<tr><th>Group</th><th>Kind</th><th>Leaders</th><th>Members</th><th>Waiting</th></tr>\n");
// A group's name opens its page: a form that asks for it, as the writer takes no links
// whose address is written at run time.
const groups_row_start = html.markup("<tr><td><form method=\"get\" action=\"/admin/group\"><button type=\"submit\" name=\"id\"");
const groups_row_name = html.markup(">");
const groups_row_kind = html.markup("</button></form></td><td>");
const cell_next = html.markup("</td><td>");
const leaders_next = html.markup(", ");
const row_end = html.markup("</td></tr>\n");
const table_end = html.markup("</table>\n");
const groups_create = html.markup(
    \\<h2>New group</h2>
    \\<form method="post" action="/admin/groups/create">
    \\<p><label>Name <input name="name" required></label></p>
    \\<p><label>Description <input name="description"></label></p>
    \\<p><label>Kind <select name="kind"><option value="open">open: anyone joins at once</option><option value="request">request: a leader approves</option><option value="hidden">hidden: only admins add people</option></select></label></p>
    \\<p><button type="submit">Create</button></p>
    \\</form>
    \\
);

const group_row_size_max: u32 = groups_row_start.trusted_bytes.len + value_attribute + id_digits_max +
    groups_row_name.trusted_bytes.len + rules.name_size_max * escape + groups_row_kind.trusted_bytes.len +
    "request".len + 3 * cell_next.trusted_bytes.len + reads.leader_names_size_max * escape + (reads.leader_names_max - 1) * leaders_next.trusted_bytes.len + "32768 with no main".len +
    2 * 5 + row_end.trusted_bytes.len;

pub const groups_page_size_max: u32 = groups_start.trusted_bytes.len + groups_empty.trusted_bytes.len +
    groups_table_start.trusted_bytes.len + rows_max * group_row_size_max + table_end.trusted_bytes.len +
    pager_size_max + groups_create.trusted_bytes.len + page_end.trusted_bytes.len;

/// Writes the groups list, page `page`, from its read.
pub fn renderGroups(buffer: []u8, job: *const reads.GroupsJob, page: u32) html.render.Error![]const u8 {
    assert(buffer.len > 0);
    assert(page <= reads.groups_page_max);
    var writer: html.Writer = .init(buffer);
    try writer.raw(groups_start);
    const rows = job.listed();
    if (rows.len == 0) try writer.raw(groups_empty) else try writer.raw(groups_table_start);
    for (rows) |*row| try groupRow(&writer, row);
    if (rows.len > 0) try writer.raw(table_end);
    try pager(&writer, .groups, page, @intCast(rows.len), job.total);
    try writer.raw(groups_create);
    try writer.raw(page_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    assert(written.len <= groups_page_size_max);
    return written;
}

fn groupRow(writer: *html.Writer, row: *const reads.GroupRow) html.render.Error!void {
    assert(row.id > 0 and row.leaders <= row.members);
    assert(row.name.len > 0);
    var text: [64]u8 = undefined;
    try writer.raw(groups_row_start);
    try writer.attribute("value", std.fmt.bufPrint(&text, "{d}", .{row.id}) catch unreachable);
    try writer.raw(groups_row_name);
    try writer.text(row.name.slice());
    try writer.raw(groups_row_kind);
    try writer.text(@tagName(row.kind));
    try writer.raw(cell_next);
    var names = std.mem.splitScalar(u8, row.leaderNames(), '\n');
    var named: u32 = 0;
    // The read keeps at most `leader_names_max` names, one a line.
    while (names.next()) |name| : (named += 1) {
        if (name.len == 0) break;
        assert(named < reads.leader_names_max);
        if (named > 0) try writer.raw(leaders_next);
        try writer.text(name);
    }
    // Leaders past the names read, or with no main to name them by, are counted.
    if (row.leaders > named) {
        const more = row.leaders - named;
        const counted = if (named == 0)
            std.fmt.bufPrint(&text, "{d} with no main", .{more})
        else
            std.fmt.bufPrint(&text, " and {d} more", .{more});
        try writer.text(counted catch unreachable);
    }
    try writer.raw(cell_next);
    try writer.text(std.fmt.bufPrint(&text, "{d}", .{row.members}) catch unreachable);
    try writer.raw(cell_next);
    try writer.text(std.fmt.bufPrint(&text, "{d}", .{row.waiting}) catch unreachable);
    try writer.raw(row_end);
}

// ---- One group ---------------------------------------------------------------------------

const group_start = html.markup(head("Group") ++ "<h1>Group: ");
const group_title_end = html.markup("</h1>\n<p>Kind: ");
const group_kind_end = html.markup("</p>\n<p>");
const group_description_end = html.markup("</p>\n<h2>Members</h2>\n");
const members_empty = html.markup("<p>No members.</p>\n");
const members_table_start = html.markup("<table>\n<tr><th>Main</th><th>Leader</th><th>Change</th></tr>\n");
const member_row_start = html.markup("<tr><td>");
const member_no_main = html.markup("(no main)");
const member_leader = html.markup("</td><td>yes</td><td>");
const member_plain = html.markup("</td><td>no</td><td>");
const member_form_start = html.markup("<form method=\"post\" action=\"/admin/group/member\"><input type=\"hidden\" name=\"group\"");
const member_form_user = html.markup("><input type=\"hidden\" name=\"user\"");
const member_unlead = html.markup("><button type=\"submit\" name=\"action\" value=\"unlead\">Take leadership</button>");
const member_lead = html.markup("><button type=\"submit\" name=\"action\" value=\"lead\">Make leader</button>");
const member_form_end = html.markup(" <button type=\"submit\" name=\"action\" value=\"remove\">Remove</button></form>");
const hidden_group = html.markup("<input type=\"hidden\" name=\"group\"");
const add_start = html.markup("<h2>Add a person</h2>\n<form method=\"post\" action=\"/admin/group/member\">");
const add_end = html.markup("><input type=\"hidden\" name=\"action\" value=\"add\">\n" ++
    "<p><label>Any of their characters' exact name <input name=\"name\" required></label></p>\n" ++
    "<p><button type=\"submit\">Add</button></p>\n</form>\n");
const edit_start = html.markup("<h2>Edit</h2>\n<form method=\"post\" action=\"/admin/group/edit\">");
const edit_name = html.markup(">\n<p><label>Name <input name=\"name\" required");
const edit_description = html.markup("></label></p>\n<p><label>Description <input name=\"description\"");
const edit_kind = html.markup("></label></p>\n<p><label>Kind " ++ kind_select_start);
const option_open = html.markup("<option value=\"open\">open</option>");
const option_open_selected = html.markup("<option value=\"open\" selected>open</option>");
const option_request = html.markup("<option value=\"request\">request</option>");
const option_request_selected = html.markup("<option value=\"request\" selected>request</option>");
const option_hidden = html.markup("<option value=\"hidden\">hidden</option>");
const option_hidden_selected = html.markup("<option value=\"hidden\" selected>hidden</option>");
const edit_end = html.markup(kind_select_end ++ "<p><button type=\"submit\">Save</button></p>\n</form>\n");
const delete_start = html.markup("<h2>Delete</h2>\n<form method=\"post\" action=\"/admin/group/delete\">");
const delete_end = html.markup("><p><label><input type=\"checkbox\" name=\"confirm\" value=\"yes\" required> " ++
    "Delete this group, its members and its requests</label> <button type=\"submit\">Delete</button></p>\n</form>\n");

const value_attribute = " value=\"\"".len;
const member_row_size_max: u32 = member_row_start.trusted_bytes.len + users.name_size_max * escape +
    member_leader.trusted_bytes.len + member_form_start.trusted_bytes.len + 2 * (value_attribute + id_digits_max) +
    member_form_user.trusted_bytes.len + member_unlead.trusted_bytes.len + member_form_end.trusted_bytes.len +
    row_end.trusted_bytes.len;

pub const group_page_size_max: u32 = group_start.trusted_bytes.len + rules.name_size_max * escape +
    group_title_end.trusted_bytes.len + "request".len + group_kind_end.trusted_bytes.len + rules.text_size_max * escape +
    group_description_end.trusted_bytes.len + members_empty.trusted_bytes.len + members_table_start.trusted_bytes.len +
    rows_max * member_row_size_max + table_end.trusted_bytes.len + pager_size_max +
    add_start.trusted_bytes.len + 3 * (hidden_group.trusted_bytes.len + value_attribute + id_digits_max) + add_end.trusted_bytes.len +
    edit_start.trusted_bytes.len + edit_name.trusted_bytes.len + value_attribute + rules.name_size_max * escape +
    edit_description.trusted_bytes.len + value_attribute + rules.text_size_max * escape + edit_kind.trusted_bytes.len +
    option_open_selected.trusted_bytes.len + option_request_selected.trusted_bytes.len + option_hidden_selected.trusted_bytes.len +
    edit_end.trusted_bytes.len + delete_start.trusted_bytes.len + delete_end.trusted_bytes.len + page_end.trusted_bytes.len;

/// Writes group `view.group`'s page, page `view.page` of its members, from its read.
pub fn renderGroup(buffer: []u8, job: *const reads.GroupJob, view: forms.View) html.render.Error![]const u8 {
    assert(buffer.len > 0);
    assert(view.group > 0 and view.page <= reads.members_page_max);
    var writer: html.Writer = .init(buffer);
    var digits: [id_digits_max]u8 = undefined;
    const group = std.fmt.bufPrint(&digits, "{d}", .{view.group}) catch unreachable;
    try writer.raw(group_start);
    try writer.text(job.head.name.slice());
    try writer.raw(group_title_end);
    try writer.text(@tagName(job.head.kind));
    try writer.raw(group_kind_end);
    try writer.text(job.head.description.slice());
    try writer.raw(group_description_end);
    const rows = job.listed();
    if (rows.len == 0) try writer.raw(members_empty) else try writer.raw(members_table_start);
    for (rows) |*row| try memberRow(&writer, row, group);
    if (rows.len > 0) try writer.raw(table_end);
    try pager(&writer, .{ .group = view.group }, view.page, @intCast(rows.len), job.total);
    try writer.raw(add_start);
    try writer.raw(hidden_group);
    try writer.attribute("value", group);
    try writer.raw(add_end);
    try editForm(&writer, &job.head, group);
    try writer.raw(delete_start);
    try writer.raw(hidden_group);
    try writer.attribute("value", group);
    try writer.raw(delete_end);
    try writer.raw(page_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    assert(written.len <= group_page_size_max);
    return written;
}

fn memberRow(writer: *html.Writer, row: *const reads.MemberRow, group: []const u8) html.render.Error!void {
    assert(row.user > 0);
    assert(group.len > 0 and group.len <= id_digits_max);
    var digits: [id_digits_max]u8 = undefined;
    try writer.raw(member_row_start);
    if (row.main.slice()) |name| try writer.text(name) else try writer.raw(member_no_main);
    if (row.leader) try writer.raw(member_leader) else try writer.raw(member_plain);
    try writer.raw(member_form_start);
    try writer.attribute("value", group);
    try writer.raw(member_form_user);
    try writer.attribute("value", std.fmt.bufPrint(&digits, "{d}", .{row.user}) catch unreachable);
    if (row.leader) try writer.raw(member_unlead) else try writer.raw(member_lead);
    try writer.raw(member_form_end);
    try writer.raw(row_end);
}

fn editForm(writer: *html.Writer, group_head: *const reads.GroupHead, group: []const u8) html.render.Error!void {
    assert(group_head.name.len > 0);
    assert(group.len > 0);
    try writer.raw(edit_start);
    try writer.raw(hidden_group);
    try writer.attribute("value", group);
    try writer.raw(edit_name);
    try writer.attribute("value", group_head.name.slice());
    try writer.raw(edit_description);
    try writer.attribute("value", group_head.description.slice());
    try writer.raw(edit_kind);
    if (group_head.kind == .open) try writer.raw(option_open_selected) else try writer.raw(option_open);
    if (group_head.kind == .request) try writer.raw(option_request_selected) else try writer.raw(option_request);
    if (group_head.kind == .hidden) try writer.raw(option_hidden_selected) else try writer.raw(option_hidden);
    try writer.raw(edit_end);
}

// ---- The waiting requests ----------------------------------------------------------------

const requests_start = html.markup(head("Waiting requests") ++ "<h1>Waiting requests</h1>\n" ++
    "<p>Oldest first. Times are EVE time (UTC).</p>\n");
const requests_empty = html.markup("<p>No requests wait.</p>\n");
const requests_table_start = html.markup("<table>\n<tr><th>Group</th><th>Main</th><th>Asked</th><th>Note</th><th>Decide</th></tr>\n");
const request_form_start = html.markup("</td><td><form method=\"post\" action=\"/admin/requests/decide\"><input type=\"hidden\" name=\"group\"");
const request_form_end = html.markup("><button type=\"submit\" name=\"decision\" value=\"approve\">Approve</button> " ++
    "<button type=\"submit\" name=\"decision\" value=\"refuse\">Refuse</button></form>");

const request_row_size_max: u32 = groups_row_start.trusted_bytes.len + value_attribute + id_digits_max +
    groups_row_name.trusted_bytes.len + rules.name_size_max * escape + groups_row_kind.trusted_bytes.len +
    users.name_size_max * escape + 2 * cell_next.trusted_bytes.len + "Sun 2026-12-20 23:00".len +
    rules.text_size_max * escape + request_form_start.trusted_bytes.len + 2 * (value_attribute + id_digits_max) +
    member_form_user.trusted_bytes.len + request_form_end.trusted_bytes.len + row_end.trusted_bytes.len;

pub const requests_page_size_max: u32 = requests_start.trusted_bytes.len + requests_empty.trusted_bytes.len +
    requests_table_start.trusted_bytes.len + rows_max * request_row_size_max + table_end.trusted_bytes.len +
    pager_size_max + page_end.trusted_bytes.len;

/// Writes the waiting requests, page `page`, from their read.
pub fn renderRequests(buffer: []u8, job: *const reads.RequestsJob, page: u32) html.render.Error![]const u8 {
    assert(buffer.len > 0);
    assert(page <= reads.requests_page_max);
    var writer: html.Writer = .init(buffer);
    try writer.raw(requests_start);
    const rows = job.listed();
    if (rows.len == 0) try writer.raw(requests_empty) else try writer.raw(requests_table_start);
    for (rows) |*row| try requestRow(&writer, row);
    if (rows.len > 0) try writer.raw(table_end);
    try pager(&writer, .requests, page, @intCast(rows.len), job.total);
    try writer.raw(page_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    assert(written.len <= requests_page_size_max);
    return written;
}

fn requestRow(writer: *html.Writer, row: *const reads.RequestRow) html.render.Error!void {
    assert(row.group > 0 and row.user > 0);
    assert(row.asked > 0);
    var text: [64]u8 = undefined;
    var moment: [20]u8 = undefined;
    try writer.raw(groups_row_start);
    try writer.attribute("value", std.fmt.bufPrint(&text, "{d}", .{row.group}) catch unreachable);
    try writer.raw(groups_row_name);
    try writer.text(row.group_name.slice());
    try writer.raw(groups_row_kind);
    if (row.main.slice()) |name| try writer.text(name) else try writer.raw(member_no_main);
    try writer.raw(cell_next);
    try writer.text(leave_list.formatMoment(&moment, row.asked));
    try writer.raw(cell_next);
    try writer.text(row.note.slice());
    try writer.raw(request_form_start);
    try writer.attribute("value", std.fmt.bufPrint(&text, "{d}", .{row.group}) catch unreachable);
    try writer.raw(member_form_user);
    try writer.attribute("value", std.fmt.bufPrint(&text, "{d}", .{row.user}) catch unreachable);
    try writer.raw(request_form_end);
    try writer.raw(row_end);
}

// ---- Paging and the notice ---------------------------------------------------------------

const pager_start = html.markup("<p>");
const pager_end = html.markup("</p>\n");
const pager_groups = html.markup(" <form method=\"get\" action=\"/admin/groups\"><button type=\"submit\" name=\"page\"");
const pager_requests = html.markup(" <form method=\"get\" action=\"/admin/requests\"><button type=\"submit\" name=\"page\"");
const pager_group = html.markup(" <form method=\"get\" action=\"/admin/group\"><input type=\"hidden\" name=\"id\"");
const pager_group_page = html.markup("><button type=\"submit\" name=\"page\"");
const pager_older = html.markup(">Older</button></form>");
const pager_newer = html.markup(">Newer</button></form>");

/// Which list a page of rows belongs to, for its links.
const List = union(enum) {
    groups,
    group: u64,
    requests,
};

/// Writes which rows the page shows and the buttons to the older and newer pages, when
/// there are any.
fn pager(writer: *html.Writer, list: List, page: u32, count: u32, total: u64) html.render.Error!void {
    assert(count <= rows_max and count <= total);
    assert(writer.context == .text);
    const first: u64 = @as(u64, page) * rows_max;
    // Only a first page may be empty: a page past the rows is answered as not found.
    assert(count > 0 or page == 0);
    if (count == 0) return;
    var text: [pager_text_size_max]u8 = undefined;
    try writer.raw(pager_start);
    try writer.text(std.fmt.bufPrint(&text, "Showing {d} to {d} of {d}.", .{ first + 1, first + count, total }) catch unreachable);
    if (page > 0) {
        try pagerButton(writer, list, page - 1);
        try writer.raw(pager_older);
    }
    if (first + count < total) {
        try pagerButton(writer, list, page + 1);
        try writer.raw(pager_newer);
    }
    try writer.raw(pager_end);
}

/// Writes the start of a button that opens page `page` of `list`, up to its label.
fn pagerButton(writer: *html.Writer, list: List, page: u32) html.render.Error!void {
    assert(page <= reads.requests_page_max);
    assert(writer.context == .text);
    var text: [id_digits_max]u8 = undefined;
    switch (list) {
        .groups => try writer.raw(pager_groups),
        .requests => try writer.raw(pager_requests),
        .group => |id| {
            try writer.raw(pager_group);
            try writer.attribute("value", std.fmt.bufPrint(&text, "{d}", .{id}) catch unreachable);
            try writer.raw(pager_group_page);
        },
    }
    try writer.attribute("value", std.fmt.bufPrint(&text, "{d}", .{page}) catch unreachable);
}

const notice_start = html.markup(head("Nothing changed") ++ "<h1>Nothing changed</h1>\n<p>");
const notice_text_end = html.markup("</p>\n");
const notice_back_groups = html.markup("<p><a href=\"/admin/groups\">Back to the groups</a></p>\n");
const notice_back_requests = html.markup("<p><a href=\"/admin/requests\">Back to the waiting requests</a></p>\n");
const notice_back_group = html.markup("<form method=\"get\" action=\"/admin/group\"><button type=\"submit\" name=\"id\"");
const notice_back_group_end = html.markup(">Back to the group</button></form>\n");

pub const notice_page_size_max: u32 = notice_start.trusted_bytes.len + forms.Notice.text_size_max +
    notice_text_end.trusted_bytes.len + notice_back_group.trusted_bytes.len + value_attribute + id_digits_max +
    notice_back_group_end.trusted_bytes.len + notice_back_requests.trusted_bytes.len + page_end.trusted_bytes.len;

/// Writes the page that says why a form changed nothing, with a way back to `back`.
pub fn renderNotice(buffer: []u8, notice: forms.Notice, back: forms.Location) html.render.Error![]const u8 {
    assert(buffer.len > 0);
    assert(notice.text().len <= forms.Notice.text_size_max);
    var writer: html.Writer = .init(buffer);
    var digits: [id_digits_max]u8 = undefined;
    try writer.raw(notice_start);
    try writer.text(notice.text());
    try writer.raw(notice_text_end);
    switch (back) {
        .groups => try writer.raw(notice_back_groups),
        .requests => try writer.raw(notice_back_requests),
        .group => |id| {
            try writer.raw(notice_back_group);
            try writer.attribute("value", std.fmt.bufPrint(&digits, "{d}", .{id}) catch unreachable);
            try writer.raw(notice_back_group_end);
        },
    }
    try writer.raw(page_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    assert(written.len <= notice_page_size_max);
    return written;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// `bytes` copies of `byte`, the longest a field takes, as the given bounded type.
fn filled(comptime T: type, byte: u8) T {
    var result: T = .{ .len = T.bytes_max };
    @memset(&result.bytes, byte);
    return result;
}

fn longestMain() reads.MainName {
    var main: reads.MainName = .{ .len = users.name_size_max };
    @memset(&main.bytes, '"');
    return main;
}

test "group pages: every page at its longest fits its bound" {
    var buffer: [@max(groups_page_size_max, group_page_size_max, requests_page_size_max)]u8 = undefined;
    const big = std.math.maxInt(i64);
    var groups: reads.GroupsJob = .init(.{ .page = reads.groups_page_max });
    groups.done = true;
    groups.count = rows_max;
    groups.total = reads.groups_total_max;
    for (&groups.rows) |*row| {
        row.* = .{ .id = big, .name = filled(rules.Name, '"'), .kind = .request, .members = 32768, .waiting = 32768, .leaders = 32768, .leader_names = undefined, .leader_names_len = reads.leader_names_size_max };
        @memset(&row.leader_names, '"');
        row.leader_names[users.name_size_max] = '\n';
        row.leader_names[2 * users.name_size_max + 1] = '\n';
    }
    const groups_page = try renderGroups(&buffer, &groups, reads.groups_page_max - 1);
    try testing.expect(groups_page.len <= groups_page_size_max);
    try testing.expect(std.mem.find(u8, groups_page, ">Older</button>") != null);
    try testing.expect(std.mem.find(u8, groups_page, ">Newer</button>") != null);
    var group: reads.GroupJob = .init(.{ .group = big, .page = 1 });
    group.done = true;
    group.count = rows_max;
    group.total = reads.members_total_max;
    group.head = .{ .name = filled(rules.Name, '"'), .description = filled(rules.Text, '"'), .kind = .request };
    for (&group.rows) |*row| row.* = .{ .user = big, .main = longestMain(), .leader = true };
    const group_page = try renderGroup(&buffer, &group, .{ .group = big, .page = reads.members_page_max - 1 });
    try testing.expect(group_page.len <= group_page_size_max);
    var requests: reads.RequestsJob = .init(.{ .page = 0 });
    requests.done = true;
    requests.count = rows_max;
    requests.total = reads.requests_total_max;
    for (&requests.rows) |*row| row.* = .{ .group = big, .group_name = filled(rules.Name, '"'), .user = big, .main = longestMain(), .note = filled(rules.Text, '"'), .asked = 4_102_444_799 };
    const requests_page = try renderRequests(&buffer, &requests, reads.requests_page_max - 1);
    try testing.expect(requests_page.len <= requests_page_size_max);
    for (std.enums.values(forms.Notice)) |notice| {
        const page = try renderNotice(&buffer, notice, .{ .group = big });
        try testing.expect(page.len <= notice_page_size_max);
    }
}

test "group pages: an empty first page shows no pager, and a later page links to both sides" {
    var buffer: [16 * 1024]u8 = undefined;
    var groups: reads.GroupsJob = .init(.{ .page = 0 });
    groups.done = true;
    groups.total = 0;
    const empty = try renderGroups(&buffer, &groups, 0);
    try testing.expect(std.mem.find(u8, empty, "<p>No groups yet.</p>") != null);
    try testing.expect(std.mem.find(u8, empty, "Showing") == null);
    var group: reads.GroupJob = .init(.{ .group = 7, .page = 0 });
    group.done = true;
    group.count = 1;
    group.total = 65;
    group.head = .{ .name = try rules.parseName("Caps"), .description = .{}, .kind = .open };
    group.rows[0] = .{ .user = 9, .main = .{}, .leader = false };
    const page = try renderGroup(&buffer, &group, .{ .group = 7, .page = 0 });
    try testing.expect(std.mem.find(u8, page, "<tr><td>(no main)</td><td>no</td>") != null);
    try testing.expect(std.mem.find(u8, page, "Showing 1 to 1 of 65.") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"id\" value=\"7\"><button type=\"submit\" name=\"page\" value=\"1\">Newer</button>") != null);
    try testing.expect(std.mem.find(u8, page, "value=\"lead\">Make leader</button>") != null);
    group.total = 200;
    const middle = try renderGroup(&buffer, &group, .{ .group = 7, .page = 1 });
    try testing.expect(std.mem.find(u8, middle, "Showing 65 to 65 of 200.") != null);
    try testing.expect(std.mem.find(u8, middle, "name=\"page\" value=\"0\">Older</button>") != null);
    try testing.expect(std.mem.find(u8, middle, "name=\"page\" value=\"2\">Newer</button>") != null);
}
