//! The admin frame (roadmap core 56): the admin space at `/admin/`, its pages, the
//! permission each page needs, and the menu.
//!
//! Job:
//!   Decide which admin pages a person may open, deny by default. Every page in `pages`
//!   names the permission it needs, checked at compile time; `allows` refuses a page that
//!   names none, so a page added without one can never be opened. The router sends every
//!   path `find` names into the admin space and runs `opens` before its page: the menu at
//!   `/admin/` opens for anyone holding an admin permission, each page only for those
//!   holding its own. The menu (`renderMenu`) lists only the pages the viewer may open.
//!
//!   Until permissions come from states and groups (core 29), the first admins are
//!   characters the config names (`FirstAdmins`), and a person holds every admin
//!   permission while any of those characters is linked to them; anyone else holds none.
//!   The caller reads the person's characters from Postgres on every admin request and
//!   never keeps the answer in the session, so a first admin whose character is sold or
//!   unlinked loses access on their next request.
//!
//! Inputs:
//!   The config's `first_admins` text; the IDs of a person's characters, read back from
//!   Postgres.
//! Outputs:
//!   The permissions a person holds, whether a page is open to them, and the menu's HTML.
//!
//!   The pages so far are the do-not-kick list (leave_list.zig) and the availability
//!   overview (availability.zig) and who hasn't been seen (inactivity.zig), each viewed only
//!   after its audit entry is written, and
//!   the groups pages (group_pages.zig) with their forms (group_forms.zig), whose changes
//!   each write their own audit entry, and the users pages (user_pages.zig), which only
//!   show; a person's page is viewed only after its audit entry naming them is written.
//!   A form's address is in the same table as the pages, with its permission, so a form
//!   can't be posted by someone who can't open its page.
//!
//! Limits (src/constants.zig):
//!   admin_first_admins_max: characters the config may name.
//!   admin_pages_max: pages the menu may list.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const html = @import("../html/root.zig");

pub const first_admins_max: u32 = constants.admin_first_admins_max;
pub const pages_max: u32 = constants.admin_pages_max;

/// The admin space's path, and its menu's.
pub const path = "/admin/";

/// Something an admin page lets a person see or do.
pub const Permission = enum(u8) {
    users,
    groups,
    leave_list,
    availability,
    inactivity,
};

/// The permissions one person holds, as a set.
pub const Permissions = std.EnumSet(Permission);

/// One admin page or form address: where it is, the menu's text for it, and the
/// permission it needs. `permission` is optional only so that a page naming none can be
/// written down and refused: `allows` never opens it. A form's address (`form`) takes
/// only a POST from its page and is never in the menu; nor is a page that needs a query
/// to show anything (`menu` false). `view` names a groups page (group_pages.zig).
pub const Page = struct {
    path: []const u8,
    title: []const u8,
    permission: ?Permission,
    menu: bool = true,
    form: ?group_forms.FormKind = null,
    view: ?group_forms.ViewKind = null,
};

/// The do-not-kick list (leave_list.zig) and the availability overview (availability.zig).
pub const leave_list_path = "/admin/leave";
pub const availability_path = "/admin/availability";
/// Who hasn't been seen (inactivity.zig).
pub const inactive_path = "/admin/inactive";

/// Every admin page and form address, pages in menu order. Each must name its permission
/// and sit under `path`: a form's address is checked as its page is, so deny by default
/// covers what is posted as well as what is shown.
pub const pages: []const Page = &.{
    .{ .path = leave_list_path, .title = "Do-not-kick list", .permission = .leave_list },
    .{ .path = availability_path, .title = "Availability overview", .permission = .availability },
    .{ .path = inactive_path, .title = "Who has not been seen", .permission = .inactivity },
    .{ .path = "/admin/groups", .title = "Groups", .permission = .groups, .view = .groups },
    .{ .path = "/admin/requests", .title = "Waiting requests to join groups", .permission = .groups, .view = .requests },
    .{ .path = "/admin/users", .title = "Users", .permission = .users, .view = .users },
    .{ .path = "/admin/group", .title = "Group", .permission = .groups, .view = .group, .menu = false },
    .{ .path = "/admin/user", .title = "User", .permission = .users, .view = .user, .menu = false },
    .{ .path = "/admin/groups/create", .title = "Create a group", .permission = .groups, .form = .create, .menu = false },
    .{ .path = "/admin/group/edit", .title = "Edit a group", .permission = .groups, .form = .edit, .menu = false },
    .{ .path = "/admin/group/delete", .title = "Delete a group", .permission = .groups, .form = .delete, .menu = false },
    .{ .path = "/admin/group/member", .title = "Change the members of a group", .permission = .groups, .form = .member, .menu = false },
    .{ .path = "/admin/requests/decide", .title = "Decide a request to join", .permission = .groups, .form = .decide, .menu = false },
    .{ .path = inactivity.checkin_path, .title = "Send check-ins", .permission = .inactivity, .form = .checkin, .menu = false },
};

/// The pages' places in `pages`, as `find` names them.
pub const leave_list_page: u8 = 0;
pub const availability_page: u8 = 1;
pub const inactive_page: u8 = 2;

pub const leave_list = @import("leave_list.zig");
pub const availability = @import("availability.zig");
pub const inactivity = @import("inactivity.zig");
pub const checkin = @import("checkin.zig");
pub const group_reads = @import("group_reads.zig");
pub const group_forms = @import("group_forms.zig");
pub const group_pages = @import("group_pages.zig");
pub const user_reads = @import("user_reads.zig");
pub const user_pages = @import("user_pages.zig");

comptime {
    assert(std.mem.eql(u8, pages[leave_list_page].path, leave_list_path));
    assert(std.mem.eql(u8, pages[availability_page].path, availability_path));
    assert(std.mem.eql(u8, pages[inactive_page].path, inactive_path));
    assert(std.mem.eql(u8, inactivity.list_path, inactive_path));
    // Each form and each groups page has exactly one address, and none is in the menu but
    // the lists.
    for (std.enums.values(group_forms.FormKind)) |kind| {
        var count: u32 = 0;
        for (pages) |page| count += @intFromBool(page.form == kind);
        assert(count == 1);
    }
    for (std.enums.values(group_forms.ViewKind)) |kind| {
        var count: u32 = 0;
        for (pages) |page| count += @intFromBool(page.view == kind);
        assert(count == 1);
    }
    for (pages) |page| assert(page.form == null or (!page.menu and page.view == null));
}

/// Whether target `at` of `pages` is a form's address: posted, never shown.
pub fn isForm(at: u8) bool {
    assert(at < pages.len);
    const page = &pages[at];
    assert(page.form == null or !page.menu);
    return page.form != null;
}

comptime {
    assert(first_admins_max > 0 and first_admins_max <= std.math.maxInt(u8));
    // Deny by default: a page in the table that names no permission is a build error.
    for (pages) |page| assert(page.permission != null);
}

/// Where a request into the admin space goes: the menu (`null`), or the page at that index
/// of the table.
pub const Target = ?u8;

/// The target `request_path` names in `table`, or `error.NotAdmin` for a path outside
/// the admin space or naming no page in it (the router answers 404).
pub fn find(comptime table: []const Page, request_path: []const u8) error{NotAdmin}!Target {
    comptime checkTable(table);
    assert(request_path.len > 0);
    assert(request_path.len <= constants.http_request_size_max);
    if (std.mem.eql(u8, request_path, path)) return null;
    inline for (table, 0..) |page, at| {
        if (std.mem.eql(u8, request_path, page.path)) return @intCast(at);
    }
    return error.NotAdmin;
}

/// The check the router runs before a target's page, deny by default: the menu opens for
/// anyone holding an admin permission, a page for anyone holding the one it names, and a
/// page that names none for nobody.
pub fn opens(comptime table: []const Page, target: Target, held: Permissions) bool {
    comptime checkTable(table);
    const at = target orelse return held.count() > 0;
    assert(at < table.len);
    // `find` names no page in an empty table.
    if (comptime table.len == 0) unreachable;
    return allows(&table[at], held);
}

/// Whether a person holding `held` may open `page`. A page that names no permission is
/// refused whatever is held.
pub fn allows(page: *const Page, held: Permissions) bool {
    assert(std.mem.startsWith(u8, page.path, path) and page.path.len > path.len);
    assert(page.title.len > 0);
    const needed = page.permission orelse return false;
    return held.contains(needed);
}

/// Whether a person holding `held` may open the admin space; the home page links
/// `/admin/` only for them.
pub fn mayEnter(held: Permissions) bool {
    return opens(pages, null, held);
}

/// The permissions of a person whose characters are `rows` (each with an `id`): every
/// admin permission when any of them is a first admin, and none otherwise.
pub fn permissionsOf(first_admins: *const FirstAdmins, comptime Row: type, rows: []const Row) Permissions {
    assert(first_admins.count <= first_admins_max);
    assert(rows.len <= constants.characters_per_user_max);
    for (rows) |*row| {
        if (first_admins.contains(row.id)) return .full;
    }
    return .empty;
}

pub const FirstAdminsError = error{
    /// Longer text than `first_admins_max` IDs could take.
    FirstAdminsTooLong,
    /// More than `first_admins_max` characters.
    FirstAdminsTooMany,
    /// An entry that isn't a character ID: empty, not decimal digits, with a leading zero,
    /// zero, or above int8's range, which Postgres holds IDs in.
    FirstAdminInvalid,
    /// A character named twice.
    FirstAdminDuplicate,
};

/// The characters the config names as the first admins.
pub const FirstAdmins = struct {
    ids: [first_admins_max]u64 = @splat(0),
    count: u8 = 0,

    /// The longest text: every ID at its longest, each with a comma and a space.
    pub const text_size_max: u32 = first_admins_max * (id_digits_max + 2);
    const id_digits_max: u32 = 19;

    /// Parses `text`: character IDs in decimal, separated by commas, each with optional
    /// spaces around it ("2112625428, 95465499"). Empty text, or only spaces, names none.
    pub fn parse(text: []const u8) FirstAdminsError!FirstAdmins {
        if (text.len > text_size_max) return error.FirstAdminsTooLong;
        var result: FirstAdmins = .{};
        if (std.mem.trim(u8, text, " ").len == 0) return result;
        var parts = std.mem.splitScalar(u8, text, ',');
        var seen: u32 = 0;
        while (parts.next()) |part| : (seen += 1) {
            assert(seen <= text_size_max);
            if (result.count == first_admins_max) return error.FirstAdminsTooMany;
            const id = try idOf(std.mem.trim(u8, part, " "));
            if (result.contains(id)) return error.FirstAdminDuplicate;
            result.ids[result.count] = id;
            result.count += 1;
        }
        // One ID per part: as many as the commas allow.
        assert(result.count == std.mem.count(u8, text, ",") + 1);
        assert(result.ids[result.count - 1] > 0);
        return result;
    }

    /// Whether `character` is one of the first admins.
    pub fn contains(self: *const FirstAdmins, character: u64) bool {
        assert(self.count <= first_admins_max);
        assert(character > 0);
        for (self.ids[0..self.count]) |id| {
            if (id == character) return true;
        }
        return false;
    }

    /// One entry as a character ID.
    fn idOf(digits: []const u8) FirstAdminsError!u64 {
        if (digits.len == 0 or digits.len > id_digits_max) return error.FirstAdminInvalid;
        if (digits[0] == '0') return error.FirstAdminInvalid;
        for (digits) |byte| if (!std.ascii.isDigit(byte)) return error.FirstAdminInvalid;
        // At most 19 digits, so it fits u64; int8's range is the limit that matters.
        const id = std.fmt.parseUnsigned(u64, digits, 10) catch return error.FirstAdminInvalid;
        if (id > std.math.maxInt(i64)) return error.FirstAdminInvalid;
        // The parse kept every digit: no leading zero, so as many as the ID has.
        assert(std.math.log10_int(id) + 1 == digits.len);
        assert(id % 10 == digits[digits.len - 1] - '0');
        return id;
    }
};

// ---- The menu ----------------------------------------------------------------------------

const menu_start = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Admin - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.admin_nav ++
    \\<h1>Admin</h1>
    \\
);
const menu_list_start = html.markup("<ul>\n");
const menu_list_end = html.markup("</ul>\n");
const menu_empty = html.markup("<p>No admin pages yet.</p>\n");
const menu_end = html.markup(
    \\<p><a href="/">Home</a></p>
    \\</body>
    \\</html>
    \\
);
const menu_item_fixed = "<li><a href=\"\"></a></li>\n";

/// Bytes of the longest page title and path. Both are the code's own, written into the
/// menu as they are, so they hold nothing that HTML would read as markup.
pub const title_size_max: u32 = 64;
pub const page_path_size_max: u32 = 64;

/// The longest menu: its fixed parts, and every page at its longest.
pub const menu_size_max: u32 = menu_start.trusted_bytes.len + menu_list_start.trusted_bytes.len +
    pages_max * (menu_item_fixed.len + page_path_size_max + title_size_max) +
    menu_list_end.trusted_bytes.len + menu_empty.trusted_bytes.len + menu_end.trusted_bytes.len;

comptime {
    checkTable(pages);
}

/// Checks a page table at compile time: each title and path short, and plain text.
fn checkTable(comptime table: []const Page) void {
    @setEvalBranchQuota(20_000);
    assert(table.len <= pages_max);
    for (table) |page| {
        assert(page.title.len > 0 and page.title.len <= title_size_max);
        assert(page.path.len > path.len and page.path.len <= page_path_size_max);
        assert(std.mem.startsWith(u8, page.path, path));
        for (page.path) |byte| assert(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or
            byte == '/' or byte == '-' or byte == '_');
        assert(std.mem.findAny(u8, page.title, "<>&\"'") == null);
    }
}

/// One page's menu item.
fn menuItem(comptime page: Page) html.Markup {
    assert(page.path.len > 1 and page.path.len <= page_path_size_max);
    assert(page.title.len > 0 and page.title.len <= title_size_max);
    return html.markup("<li><a href=\"" ++ page.path ++ "\">" ++ page.title ++ "</a></li>\n");
}

/// Writes the menu for a person holding `permissions` into `buffer`: a link to each page
/// of `table` they may open, in order, and none of the rest.
pub fn renderMenu(buffer: []u8, comptime table: []const Page, permissions: Permissions) html.render.Error![]const u8 {
    comptime checkTable(table);
    assert(buffer.len > 0);
    var writer: html.Writer = .init(buffer);
    try writer.raw(menu_start);
    var listed: u32 = 0;
    inline for (table) |page| {
        if (page.menu and allows(&page, permissions)) {
            if (listed == 0) try writer.raw(menu_list_start);
            try writer.raw(comptime menuItem(page));
            listed += 1;
        }
    }
    if (listed == 0) try writer.raw(menu_empty) else try writer.raw(menu_list_end);
    try writer.raw(menu_end);
    const written = writer.written();
    assert(listed <= table.len);
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    return written;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test {
    _ = leave_list;
    _ = availability;
    _ = inactivity;
    _ = checkin;
    _ = group_reads;
    _ = group_forms;
    _ = group_pages;
    _ = user_reads;
    _ = user_pages;
}

/// A table as later slices will fill it, with a page that names no permission.
const test_pages = [_]Page{
    .{ .path = "/admin/users", .title = "Users", .permission = .users },
    .{ .path = "/admin/groups", .title = "Groups and requests", .permission = .groups },
    .{ .path = "/admin/unnamed", .title = "Unnamed", .permission = null },
};

test "admin: a page that names no permission is refused whatever is held" {
    const all: Permissions = .full;
    try testing.expect(!allows(&test_pages[2], all));
    try testing.expect(!allows(&test_pages[2], .empty));
    try testing.expect(allows(&test_pages[0], all));
}

test "admin: a request without the page's permission is refused" {
    var only_groups: Permissions = .empty;
    only_groups.insert(.groups);
    try testing.expect(!allows(&test_pages[0], only_groups));
    try testing.expect(allows(&test_pages[1], only_groups));
    try testing.expect(!allows(&test_pages[0], .empty));
    try testing.expect(!mayEnter(.empty));
    try testing.expect(mayEnter(only_groups));
}

const TestRow = struct { id: u64 };

fn rowsOf(comptime ids: []const u64) [ids.len]TestRow {
    var rows: [ids.len]TestRow = undefined;
    for (&rows, ids) |*row, id| row.* = .{ .id = id };
    return rows;
}

test "admin: a first admin holds every permission, anyone else none" {
    const admins = try FirstAdmins.parse("2112625428, 95465499");
    const characters = rowsOf(&.{ 90000001, 95465499 });
    const all = permissionsOf(&admins, TestRow, &characters);
    try testing.expectEqual(Permissions.len, all.count());
    try testing.expect(mayEnter(all));
    // A person none of whose characters is named holds nothing, even beside an admin's ID.
    const others = rowsOf(&.{ 90000001, 95465498, 2112625429 });
    try testing.expectEqual(@as(usize, 0), permissionsOf(&admins, TestRow, &others).count());
    try testing.expectEqual(@as(usize, 0), permissionsOf(&admins, TestRow, &.{}).count());
    // With none named, nobody is an admin.
    const none = try FirstAdmins.parse("");
    try testing.expectEqual(@as(usize, 0), permissionsOf(&none, TestRow, &characters).count());
}

test "admin: the router's check finds each target and opens it only with its permission" {
    var only_users: Permissions = .empty;
    only_users.insert(.users);
    try testing.expectEqual(@as(Target, null), try find(&test_pages, "/admin/"));
    try testing.expectEqual(@as(Target, 1), try find(&test_pages, "/admin/groups"));
    for ([_][]const u8{ "/admin", "/admin/group", "/admin/groups/", "/", "/characters", "*" }) |other| {
        try testing.expectError(error.NotAdmin, find(&test_pages, other));
    }
    // The menu opens with any admin permission; each page only with its own.
    try testing.expect(opens(&test_pages, null, only_users));
    try testing.expect(!opens(&test_pages, null, .empty));
    try testing.expect(opens(&test_pages, 0, only_users));
    try testing.expect(!opens(&test_pages, 1, only_users));
    // A page that names no permission opens for nobody, a full set included.
    try testing.expect(!opens(&test_pages, try find(&test_pages, "/admin/unnamed"), .full));
    // The real table: every page in it names its permission (checked when it compiles).
    for (pages, 0..) |page, at| try testing.expect(opens(pages, @intCast(at), .full) == (page.permission != null));
}

test "admin: each real page opens only with its own permission" {
    var only_leave: Permissions = .empty;
    only_leave.insert(.leave_list);
    var only_availability: Permissions = .empty;
    only_availability.insert(.availability);
    try testing.expect(opens(pages, leave_list_page, only_leave));
    try testing.expect(!opens(pages, availability_page, only_leave));
    try testing.expect(opens(pages, availability_page, only_availability));
    try testing.expect(!opens(pages, leave_list_page, only_availability));
    // Who hasn't been seen needs its own permission, and no other opens it.
    var only_inactivity: Permissions = .empty;
    only_inactivity.insert(.inactivity);
    try testing.expect(opens(pages, inactive_page, only_inactivity));
    try testing.expect(!opens(pages, inactive_page, only_leave));
    try testing.expect(!opens(pages, leave_list_page, only_inactivity));
    try testing.expect(opens(pages, inactive_page, .full));
    // Its check-in form too: a form, never in the menu, and no other permission posts it.
    const checkin_at = (try find(pages, inactivity.checkin_path)).?;
    try testing.expect(isForm(checkin_at));
    try testing.expect(opens(pages, checkin_at, only_inactivity));
    try testing.expect(!opens(pages, checkin_at, only_leave));
    var others: Permissions = .full;
    others.remove(.inactivity);
    try testing.expect(!opens(pages, checkin_at, others));
    try testing.expectEqual(@as(Target, availability_page), try find(pages, availability_path));
}

test "admin: the menu lists only the pages the viewer may open" {
    var buffer: [menu_size_max]u8 = undefined;
    var only_groups: Permissions = .empty;
    only_groups.insert(.groups);
    const page = try renderMenu(&buffer, &test_pages, only_groups);
    try testing.expect(std.mem.indexOf(u8, page, "href=\"/admin/groups\">Groups and requests</a>") != null);
    try testing.expect(std.mem.indexOf(u8, page, "/admin/users") == null);
    try testing.expect(std.mem.indexOf(u8, page, "/admin/unnamed") == null);
    const all = try renderMenu(&buffer, &test_pages, .full);
    try testing.expect(std.mem.indexOf(u8, all, "/admin/users") != null);
    try testing.expect(std.mem.indexOf(u8, all, "/admin/unnamed") == null);
    try testing.expect(std.mem.indexOf(u8, all, "No admin pages yet.") == null);
    const empty = try renderMenu(&buffer, &test_pages, .empty);
    try testing.expect(std.mem.indexOf(u8, empty, "No admin pages yet.") != null);
    try testing.expect(std.mem.indexOf(u8, empty, "<ul>") == null);
}

test "admin: the longest menu fits its bound" {
    const long_pages = comptime long: {
        @setEvalBranchQuota(200_000);
        var table: [pages_max]Page = undefined;
        for (&table, 0..) |*page, at| {
            const digits = std.fmt.comptimePrint("{d}", .{at});
            page.* = .{
                .path = "/admin/" ++ &@as([page_path_size_max - "/admin/".len - digits.len]u8, @splat('x')) ++ digits,
                .title = &@as([title_size_max]u8, @splat('T')),
                .permission = .users,
            };
        }
        break :long table;
    };
    var buffer: [menu_size_max]u8 = undefined;
    const page = try renderMenu(&buffer, &long_pages, .full);
    try testing.expectEqual(menu_size_max - menu_empty.trusted_bytes.len, page.len);
    try testing.expectEqual(@as(usize, pages_max), std.mem.count(u8, page, "<li>"));
}

test "admin: the first admins parse with their named errors" {
    const parsed = try FirstAdmins.parse(" 1,2 ,  9223372036854775807 ");
    try testing.expectEqual(@as(u8, 3), parsed.count);
    try testing.expectEqual(@as(u64, std.math.maxInt(i64)), parsed.ids[2]);
    try testing.expectEqual(@as(u8, 0), (try FirstAdmins.parse("   ")).count);
    const invalid = [_][]const u8{ "0", "01", "00", "-1", "+1", "1,,2", "1,", "9223372036854775808", "12a", "1 2", "\t1" };
    for (invalid) |text| try testing.expectError(error.FirstAdminInvalid, FirstAdmins.parse(text));
    try testing.expectError(error.FirstAdminDuplicate, FirstAdmins.parse("5, 6, 5"));
    var many: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&many);
    for (1..first_admins_max + 2) |id| try writer.print("{d},", .{id});
    const seventeen = writer.buffered()[0 .. writer.buffered().len - 1];
    try testing.expectError(error.FirstAdminsTooMany, FirstAdmins.parse(seventeen));
    try testing.expectEqual(@as(u8, first_admins_max), (try FirstAdmins.parse(seventeen[0 .. seventeen.len - 3])).count);
    const long: [FirstAdmins.text_size_max + 1]u8 = @splat(' ');
    try testing.expectError(error.FirstAdminsTooLong, FirstAdmins.parse(&long));
}

test "admin: the groups pages are in the menu, their forms and the group's page are not, and all need the groups permission" {
    var buffer: [menu_size_max]u8 = undefined;
    var only_groups: Permissions = .empty;
    only_groups.insert(.groups);
    const menu = try renderMenu(&buffer, pages, only_groups);
    try testing.expect(std.mem.find(u8, menu, "<li><a href=\"/admin/groups\">Groups</a></li>\n" ++
        "<li><a href=\"/admin/requests\">Waiting requests to join groups</a></li>\n") != null);
    try testing.expect(std.mem.find(u8, menu, "/admin/group\"") == null);
    try testing.expect(std.mem.find(u8, menu, "create") == null);
    try testing.expect(std.mem.find(u8, menu, "/admin/leave") == null);
    var forms_found: u32 = 0;
    for (pages, 0..) |page, at| {
        if (page.form == null and page.view == null) continue;
        if (page.permission != .groups) continue;
        try testing.expect(opens(pages, @intCast(at), only_groups));
        var others: Permissions = .full;
        others.remove(.groups);
        try testing.expect(!opens(pages, @intCast(at), others));
        forms_found += @intFromBool(isForm(@intCast(at)));
    }
    // Every form but the check-in form, which needs the inactivity permission.
    try testing.expectEqual(@as(u32, std.enums.values(group_forms.FormKind).len - 1), forms_found);
    try testing.expectEqual(@as(Target, null), try find(pages, "/admin/"));
    try testing.expect(isForm((try find(pages, "/admin/requests/decide")).?));
    try testing.expect(!isForm((try find(pages, "/admin/group")).?));
}

test "admin: the users list is in the menu, a person's page is not, and both need the users permission" {
    var buffer: [menu_size_max]u8 = undefined;
    var only_users: Permissions = .empty;
    only_users.insert(.users);
    const menu = try renderMenu(&buffer, pages, only_users);
    try testing.expect(std.mem.find(u8, menu, "<ul>\n<li><a href=\"/admin/users\">Users</a></li>\n</ul>\n") != null);
    try testing.expect(std.mem.find(u8, menu, "/admin/user\"") == null);
    var others: Permissions = .full;
    others.remove(.users);
    for ([_][]const u8{ "/admin/users", "/admin/user" }) |page_path| {
        const at = try find(pages, page_path);
        try testing.expect(opens(pages, at, only_users));
        try testing.expect(!opens(pages, at, others));
        try testing.expect(!isForm(at.?));
    }
    // No users page takes a form: they only show.
    for (pages) |page| try testing.expect(page.permission != .users or page.form == null);
    const without = try renderMenu(&buffer, pages, others);
    try testing.expect(std.mem.find(u8, without, "/admin/users") == null);
}
