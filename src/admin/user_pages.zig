//! The users admin pages (roadmap core 57): the people list with its search, and one
//! person's page. They only show: neither has a form that changes anything.
//!
//! Job:
//!   Write each page from its read (user_reads.zig). `/admin/users` has the search form,
//!   then one row per person (their main, which opens their page, and how many characters
//!   they have) and older and newer buttons that keep the search. `/admin/user?id=N` shows
//!   the person's main, every character with its main mark and account label, the groups
//!   they are in with their leader mark, and their leave in EVE time. A group's name opens
//!   its page only for a viewer who holds the groups permission.
//!
//!   Every value read back is written escaped. Links whose address carries a value are GET
//!   forms, as the writer takes no address written at run time.
//!
//! Inputs:
//!   A read that ended well, and the page of it shown.
//! Outputs:
//!   The page's HTML in the caller's buffer.
//!
//! Limits: `users_page_size_max` and `user_page_size_max`, the longest pages, from the
//! reads' limits.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const users = @import("../users/root.zig");
const label = @import("../users/label.zig");
const leave = @import("../users/leave.zig");
const rules = @import("../access/groups.zig");
const html = @import("../html/root.zig");
const reads = @import("user_reads.zig");
const leave_list = @import("leave_list.zig");

const rows_max = reads.rows_max;
const escape = html.render.escape_expansion_max;
/// Digits of an int8 above zero.
const id_digits_max: u32 = fits.decimalMax(i64);
const value_attribute = " value=\"\"".len;

fn head(comptime title: []const u8) []const u8 {
    return "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n" ++
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" ++ html.layout.style_link ++ "<title>" ++ title ++
        " - Coalition Connection</title>\n</head>\n<body>\n" ++ html.layout.admin_nav;
}

const page_end = html.markup(
    \\<p><a href="/admin/users">Users</a> | <a href="/admin/">Admin</a></p>
    \\</body>
    \\</html>
    \\
);
const no_main = html.markup("(no main)");
const cell_next = html.markup("</td><td>");
const row_end = html.markup("</td></tr>\n");
const table_end = html.markup("</table>\n");

// ---- The people list ---------------------------------------------------------------------

const users_start = html.markup(head("Users") ++ "<h1>Users</h1>\n" ++
    "<form method=\"get\" action=\"/admin/users\"><p><label>A character's name starts with <input name=\"name\"");
const search_end = html.markup("></label> <button type=\"submit\">Search</button></p></form>\n");
const users_none = html.markup("<p>No users yet.</p>\n");
const users_unmatched = html.markup("<p>No one has a character whose name starts with that.</p>\n");
const users_table_start = html.markup("<table>\n<tr><th>Main</th><th>Characters</th></tr>\n");
// A main opens the person's page: a form that asks for it, as the groups list does.
const user_row_start = html.markup("<tr><td><form method=\"get\" action=\"/admin/user\"><button type=\"submit\" name=\"id\"");
const user_row_name = html.markup(">");
const user_row_count = html.markup("</button></form></td><td>");

const user_row_size_max: u32 = user_row_start.trusted_bytes.len + value_attribute + id_digits_max +
    user_row_name.trusted_bytes.len + users.name_size_max * escape + user_row_count.trusted_bytes.len + 5 +
    row_end.trusted_bytes.len;

const pager_start = html.markup("<p>");
const pager_end = html.markup("</p>\n");
const pager_form = html.markup(" <form method=\"get\" action=\"/admin/users\"><input type=\"hidden\" name=\"name\"");
const pager_main = html.markup("><input type=\"hidden\" name=\"main\"");
const pager_before = html.markup("><button type=\"submit\" name=\"before\"");
const pager_after = html.markup("><button type=\"submit\" name=\"after\"");
const pager_previous = html.markup(">Previous</button></form>");
const pager_next = html.markup(">Next</button></form>");
const pager_text_size_max: u32 = 64;
const pager_size_max: u32 = pager_start.trusted_bytes.len + pager_text_size_max + pager_end.trusted_bytes.len +
    2 * (pager_form.trusted_bytes.len + value_attribute + reads.search_size_max * escape + pager_main.trusted_bytes.len +
        value_attribute + users.name_size_max * escape + pager_before.trusted_bytes.len + value_attribute + id_digits_max +
        pager_previous.trusted_bytes.len);

comptime {
    assert(std.fmt.count("More than {d} in all.", .{reads.users_total_max}) <= pager_text_size_max);
    assert(pager_before.trusted_bytes.len >= pager_after.trusted_bytes.len);
    assert(pager_previous.trusted_bytes.len >= pager_next.trusted_bytes.len);
}

pub const users_page_size_max: u32 = users_start.trusted_bytes.len + value_attribute + reads.search_size_max * escape +
    search_end.trusted_bytes.len + @max(users_none.trusted_bytes.len, users_unmatched.trusted_bytes.len) +
    users_table_start.trusted_bytes.len + rows_max * user_row_size_max + table_end.trusted_bytes.len + pager_size_max +
    page_end.trusted_bytes.len;

/// Writes the people list, the page `query` asks for, from its read.
pub fn renderUsers(buffer: []u8, job: *const reads.UsersJob, query: *const reads.UsersQuery) html.render.Error![]const u8 {
    assert(buffer.len > 0);
    assert(query == &job.input or query.cursor.first() == job.input.cursor.first());
    var writer: html.Writer = .init(buffer);
    try writer.raw(users_start);
    try writer.attribute("value", query.search.slice());
    try writer.raw(search_end);
    const page = reads.shown(job);
    const rows = page.rows;
    if (rows.len == 0) {
        if (query.search.len == 0) try writer.raw(users_none) else try writer.raw(users_unmatched);
    } else {
        try writer.raw(users_table_start);
        for (rows) |*row| try userRow(&writer, row);
        try writer.raw(table_end);
    }
    try pager(&writer, query, &page, job.total);
    try writer.raw(page_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    assert(written.len <= users_page_size_max);
    return written;
}

fn userRow(writer: *html.Writer, row: *const reads.UserRow) html.render.Error!void {
    assert(row.user > 0);
    assert(row.characters <= reads.characters_max);
    var digits: [id_digits_max]u8 = undefined;
    try writer.raw(user_row_start);
    try writer.attribute("value", fits.print(&digits, "{d}", .{row.user}));
    try writer.raw(user_row_name);
    if (row.main.slice()) |name| try writer.text(name) else try writer.raw(no_main);
    try writer.raw(user_row_count);
    try writer.text(fits.print(&digits, "{d}", .{row.characters}));
    try writer.raw(row_end);
}

/// Writes how many people there are and the buttons to the pages before and after, each
/// keeping the search, when there are any.
fn pager(writer: *html.Writer, query: *const reads.UsersQuery, page: *const reads.Shown, total: u64) html.render.Error!void {
    assert(page.rows.len <= rows_max and page.rows.len <= total);
    assert(writer.context == .text);
    if (page.rows.len == 0) return;
    var text: [pager_text_size_max]u8 = undefined;
    try writer.raw(pager_start);
    comptime assert(fits.longest("More than {d} in all.", struct { @TypeOf(total) }) <= text.len);
    const counted = if (query.search.len > 0)
        std.fmt.bufPrint(&text, "{d} found.", .{total})
    else if (total > reads.users_counted_max)
        std.fmt.bufPrint(&text, "More than {d} in all.", .{reads.users_counted_max})
    else
        std.fmt.bufPrint(&text, "{d} in all.", .{total});
    try writer.text(counted catch unreachable);
    if (page.previous) {
        try pagerButton(writer, query, &page.rows[0], true);
        try writer.raw(pager_previous);
    }
    if (page.next) {
        try pagerButton(writer, query, &page.rows[page.rows.len - 1], false);
        try writer.raw(pager_next);
    }
    try writer.raw(pager_end);
}

/// Writes the start of a button that opens the page before or after `row` of the same
/// search, up to its label.
fn pagerButton(writer: *html.Writer, query: *const reads.UsersQuery, row: *const reads.UserRow, before: bool) html.render.Error!void {
    assert(row.user > 0 and row.user <= std.math.maxInt(i64));
    assert(writer.context == .text);
    var digits: [id_digits_max]u8 = undefined;
    try writer.raw(pager_form);
    try writer.attribute("value", query.search.slice());
    if (row.main.slice()) |name| {
        try writer.raw(pager_main);
        try writer.attribute("value", name);
    }
    if (before) try writer.raw(pager_before) else try writer.raw(pager_after);
    try writer.attribute("value", fits.print(&digits, "{d}", .{row.user}));
}

// ---- One person --------------------------------------------------------------------------

const user_start = html.markup(head("User") ++ "<h1>User: ");
const user_title_end = html.markup("</h1>\n<h2>Characters</h2>\n");
const characters_none = html.markup("<p>No characters.</p>\n");
const characters_table_start = html.markup("<table>\n<tr><th>Character</th><th>Main</th><th>Account label</th></tr>\n");
const character_row_start = html.markup("<tr><td>");
const character_main = html.markup("</td><td>yes</td><td>");
const character_alt = html.markup("</td><td>no</td><td>");
const groups_title = html.markup("<h2>Groups</h2>\n");
const groups_none = html.markup("<p>In no groups.</p>\n");
const groups_table_start = html.markup("<table>\n<tr><th>Group</th><th>Leader</th></tr>\n");
const group_row_start = html.markup("<tr><td>");
// A group's name opens its page for a viewer who may open it.
const group_link_start = html.markup("<form method=\"get\" action=\"/admin/group\"><button type=\"submit\" name=\"id\"");
const group_link_name = html.markup(">");
const group_link_end = html.markup("</button></form>");
const group_leader = html.markup("</td><td>yes</td></tr>\n");
const group_member = html.markup("</td><td>no</td></tr>\n");
const leave_title = html.markup("<h2>Leave of absence</h2>\n");
const leave_none = html.markup("<p>No leave saved.</p>\n");
const leave_start = html.markup("<p>Away from ");
const leave_until = html.markup(" until ");
const leave_times_end = html.markup(", EVE time (UTC).</p>\n");
const leave_note = html.markup("<p>Note: ");
const leave_note_end = html.markup("</p>\n");
// The fleet commander permission (src/users/fats.zig), given and taken here; its form posts
// to the fleets page's address, whose statement lets only a first admin change it.
const commander_title = html.markup("<h2>Fleet commander</h2>\n");
const commander_yes = html.markup("<p>May record fleets. Admins always may.</p>\n");
const commander_no = html.markup("<p>May not record fleets, unless an admin. Admins always may.</p>\n");
const commander_form = html.markup("<form method=\"post\" action=\"/fleets/do\"><input type=\"hidden\" name=\"do\" value=\"commander\">" ++
    "<input type=\"hidden\" name=\"user\"");
const commander_take = html.markup("><input type=\"hidden\" name=\"change\" value=\"take\"><button type=\"submit\">Take the permission</button></form>\n");
const commander_give = html.markup("><input type=\"hidden\" name=\"change\" value=\"give\"><button type=\"submit\">Give the permission</button></form>\n");
const commander_size_max: u32 = commander_title.trusted_bytes.len + @max(commander_yes.trusted_bytes.len, commander_no.trusted_bytes.len) +
    commander_form.trusted_bytes.len + value_attribute + fits.decimalMax(u64) + @max(commander_take.trusted_bytes.len, commander_give.trusted_bytes.len);

const character_row_size_max: u32 = character_row_start.trusted_bytes.len + users.name_size_max * escape +
    character_main.trusted_bytes.len + label.size_max * escape + row_end.trusted_bytes.len;
const group_row_size_max: u32 = group_row_start.trusted_bytes.len + group_link_start.trusted_bytes.len + value_attribute +
    id_digits_max + group_link_name.trusted_bytes.len + rules.name_size_max * escape + group_link_end.trusted_bytes.len +
    @max(group_leader.trusted_bytes.len, group_member.trusted_bytes.len);
const leave_size_max: u32 = leave_start.trusted_bytes.len + 2 * leave_list.moment_size + leave_until.trusted_bytes.len +
    leave_times_end.trusted_bytes.len + leave_note.trusted_bytes.len + leave.note_size_max * escape + leave_note_end.trusted_bytes.len;

pub const user_page_size_max: u32 = user_start.trusted_bytes.len + users.name_size_max * escape +
    user_title_end.trusted_bytes.len + characters_none.trusted_bytes.len + characters_table_start.trusted_bytes.len +
    reads.characters_max * character_row_size_max + table_end.trusted_bytes.len + groups_title.trusted_bytes.len +
    groups_none.trusted_bytes.len + groups_table_start.trusted_bytes.len + reads.groups_max * group_row_size_max +
    table_end.trusted_bytes.len + leave_title.trusted_bytes.len + @max(leave_none.trusted_bytes.len, leave_size_max) +
    commander_size_max + page_end.trusted_bytes.len;

/// Writes one person's page from its read, which found them. A group's name opens its page
/// only when the viewer holds the groups permission (`link_groups`).
pub fn renderUser(buffer: []u8, job: *const reads.UserJob, link_groups: bool) html.render.Error![]const u8 {
    assert(buffer.len > 0);
    assert(job.found);
    var writer: html.Writer = .init(buffer);
    const characters = job.listed();
    try writer.raw(user_start);
    // The main comes first when there is one.
    if (characters.len > 0 and characters[0].main) try writer.text(characters[0].nameSlice()) else try writer.raw(no_main);
    try writer.raw(user_title_end);
    if (characters.len == 0) try writer.raw(characters_none) else try writer.raw(characters_table_start);
    for (characters) |*character| {
        try writer.raw(character_row_start);
        try writer.text(character.nameSlice());
        if (character.main) try writer.raw(character_main) else try writer.raw(character_alt);
        try writer.text(character.label.slice());
        try writer.raw(row_end);
    }
    if (characters.len > 0) try writer.raw(table_end);
    try writer.raw(groups_title);
    const groups = job.memberships();
    if (groups.len == 0) try writer.raw(groups_none) else try writer.raw(groups_table_start);
    for (groups) |*group| try groupRow(&writer, group, link_groups);
    if (groups.len > 0) try writer.raw(table_end);
    try leaveOf(&writer, job.leave);
    try commanderOf(&writer, job.user, job.commander);
    try writer.raw(page_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    assert(written.len <= user_page_size_max);
    return written;
}

/// Whether they may record fleets, and the one button that changes it.
fn commanderOf(writer: *html.Writer, user: u64, commander: bool) html.render.Error!void {
    assert(user > 0);
    const before = writer.len;
    var digits: [fits.decimalMax(u64)]u8 = undefined;
    comptime assert(fits.decimalMax(u64) <= digits.len);
    const id = std.fmt.bufPrint(&digits, "{d}", .{user}) catch unreachable;
    try writer.raw(commander_title);
    if (commander) try writer.raw(commander_yes) else try writer.raw(commander_no);
    try writer.raw(commander_form);
    try writer.attribute("value", id);
    if (commander) try writer.raw(commander_take) else try writer.raw(commander_give);
    assert(writer.len - before <= commander_size_max);
}

fn groupRow(writer: *html.Writer, group: *const reads.GroupRow, link: bool) html.render.Error!void {
    assert(group.group > 0);
    assert(group.name.len > 0);
    var digits: [id_digits_max]u8 = undefined;
    try writer.raw(group_row_start);
    if (link) {
        try writer.raw(group_link_start);
        try writer.attribute("value", fits.print(&digits, "{d}", .{group.group}));
        try writer.raw(group_link_name);
        try writer.text(group.name.slice());
        try writer.raw(group_link_end);
    } else {
        try writer.text(group.name.slice());
    }
    if (group.leader) try writer.raw(group_leader) else try writer.raw(group_member);
}

fn leaveOf(writer: *html.Writer, saved: ?leave.Leave) html.render.Error!void {
    assert(writer.context == .text);
    try writer.raw(leave_title);
    const away = saved orelse return writer.raw(leave_none);
    assert(away.start < away.end);
    var moment: [leave_list.moment_size]u8 = undefined;
    try writer.raw(leave_start);
    try writer.text(leave_list.formatMoment(&moment, away.start));
    try writer.raw(leave_until);
    try writer.text(leave_list.formatMoment(&moment, away.end));
    try writer.raw(leave_times_end);
    if (away.note.len > 0) {
        try writer.raw(leave_note);
        try writer.text(away.note.slice());
        try writer.raw(leave_note_end);
    }
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn quotes(comptime T: type, comptime size: u32) T {
    var result: T = .{ .len = size };
    @memset(&result.bytes, '"');
    return result;
}

fn longestMain() reads.MainName {
    var main: reads.MainName = .{ .len = users.name_size_max };
    @memset(&main.bytes, '"');
    return main;
}

test "user pages: every page at its longest fits its bound" {
    const big = std.math.maxInt(i64);
    const buffer = try testing.allocator.alloc(u8, @max(users_page_size_max, user_page_size_max));
    defer testing.allocator.free(buffer);
    const list = try testing.allocator.create(reads.UsersJob);
    defer testing.allocator.destroy(list);
    var query: reads.UsersQuery = .{ .cursor = .{ .id = big, .main = longestMain() } };
    query.search.len = reads.search_size_max;
    @memset(&query.search.bytes, '"');
    list.* = .init(.of(query.search, query.cursor));
    list.done = true;
    list.count = reads.take_max;
    list.total = reads.users_total_max;
    for (&list.rows) |*row| row.* = .{ .user = big, .main = longestMain(), .characters = reads.characters_max };
    const users_page = try renderUsers(buffer, list, &list.input);
    try testing.expect(users_page.len <= users_page_size_max);
    try testing.expect(std.mem.find(u8, users_page, ">Previous</button>") != null);
    try testing.expect(std.mem.find(u8, users_page, ">Next</button>") != null);
    const person = try testing.allocator.create(reads.UserJob);
    defer testing.allocator.destroy(person);
    person.* = .init(big);
    person.done = true;
    person.found = true;
    var note: leave.Note = .{ .len = leave.note_size_max };
    @memset(&note.bytes, '"');
    person.leave = .{ .start = 4_102_441_199, .end = 4_102_444_799, .note = note };
    person.counts = .{ 1, reads.characters_max, reads.groups_max };
    for (&person.characters, 0..) |*character, at| {
        character.* = .{ .id = big, .name = @splat('"'), .name_len = users.name_size_max, .main = at == 0, .label = quotes(label.Label, label.size_max) };
    }
    for (&person.groups) |*group| group.* = .{ .group = big, .name = quotes(rules.Name, rules.name_size_max), .leader = true };
    const user_page = try renderUser(buffer, person, true);
    try testing.expect(user_page.len <= user_page_size_max);
}

test "user pages: the list keeps its search, and a person's groups link only for the groups permission" {
    var buffer: [16 * 1024]u8 = undefined;
    var list: reads.UsersJob = .init(.of(try reads.parseSearch("a%22b"), .{}));
    list.done = true;
    list.total = 0;
    const empty = try renderUsers(&buffer, &list, &list.input);
    try testing.expect(std.mem.find(u8, empty, "<input name=\"name\" value=\"a&quot;b\">") != null);
    try testing.expect(std.mem.find(u8, empty, "No one has a character whose name starts with that.") != null);
    try testing.expect(std.mem.find(u8, empty, " found.") == null);
    // A first page with a row past it: a button to the next page, after its last person,
    // who has no main; the count is capped without a search.
    list.input = .of(.{}, .{});
    list.count = reads.take_max;
    list.total = reads.users_counted_max + 1;
    for (list.rows[0..reads.take_max], 1..) |*row, id| row.* = .{ .user = id, .main = try reads.MainName.read("Ann"), .characters = 1 };
    list.rows[rows_max - 1] = .{ .user = 9, .main = .{}, .characters = 0 };
    const page = try renderUsers(&buffer, &list, &list.input);
    try testing.expect(std.mem.find(u8, page, "name=\"id\" value=\"9\">(no main)</button></form></td><td>0</td></tr>") != null);
    try testing.expect(std.mem.find(u8, page, "value=\"65\"") == null);
    try testing.expect(std.mem.find(u8, page, "More than 1000 in all.") != null);
    try testing.expect(std.mem.find(u8, page, "Previous") == null);
    try testing.expect(std.mem.find(u8, page, "name=\"name\" value=\"\"><button type=\"submit\" name=\"after\" value=\"9\">Next</button>") != null);
    // The page before a person: the row past it is the first, and a button to the page
    // before keeps the first shown person's main; the page after is there.
    list.input = .of(try reads.parseSearch("an"), .{ .id = 70, .main = try reads.MainName.read("Zed"), .before = true });
    list.total = 80;
    const before = try renderUsers(&buffer, &list, &list.input);
    try testing.expect(std.mem.find(u8, before, "value=\"1\"") == null);
    try testing.expect(std.mem.find(u8, before, "80 found.") != null);
    try testing.expect(std.mem.find(u8, before, "name=\"name\" value=\"an\"><input type=\"hidden\" name=\"main\" value=\"Ann\">" ++
        "<button type=\"submit\" name=\"before\" value=\"2\">Previous</button>") != null);
    try testing.expect(std.mem.find(u8, before, "name=\"after\" value=\"65\">Next</button>") != null);
    // At the start: no row past the page, so no button before it.
    list.count = 3;
    const start = try renderUsers(&buffer, &list, &list.input);
    try testing.expect(std.mem.find(u8, start, "Previous") == null);
    try testing.expect(std.mem.find(u8, start, "name=\"after\" value=\"3\">Next</button>") != null);
    var person: reads.UserJob = .init(9);
    person.done = true;
    person.found = true;
    person.counts = .{ 1, 0, 1 };
    person.groups[0] = .{ .group = 4, .name = try rules.parseName("Caps <1>"), .leader = true };
    const linked = try renderUser(&buffer, &person, true);
    try testing.expect(std.mem.find(u8, linked, "<h1>User: (no main)</h1>") != null);
    try testing.expect(std.mem.find(u8, linked, "<p>No characters.</p>") != null);
    try testing.expect(std.mem.find(u8, linked, "action=\"/admin/group\"><button type=\"submit\" name=\"id\" value=\"4\">Caps &lt;1&gt;</button></form></td><td>yes</td></tr>") != null);
    try testing.expect(std.mem.find(u8, linked, "<p>No leave saved.</p>") != null);
    const plain = try renderUser(&buffer, &person, false);
    try testing.expect(std.mem.find(u8, plain, "<tr><td>Caps &lt;1&gt;</td><td>yes</td></tr>") != null);
    try testing.expect(std.mem.find(u8, plain, "/admin/group\"") == null);
    // The commander form is the only one left without the groups permission.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, "<form"));
    try testing.expect(std.mem.find(u8, plain, "<p>May not record fleets, unless an admin.") != null);
    try testing.expect(std.mem.find(u8, plain, "name=\"user\" value=\"9\"><input type=\"hidden\" name=\"change\" value=\"give\">") != null);
    try testing.expect(!html.layout.formsNest(plain));
    person.commander = true;
    const given = try renderUser(&buffer, &person, false);
    try testing.expect(std.mem.find(u8, given, "<p>May record fleets.") != null);
    try testing.expect(std.mem.find(u8, given, "value=\"take\"><button type=\"submit\">Take the permission</button>") != null);
    try testing.expect(std.mem.find(u8, given, "value=\"give\"") == null);
}
