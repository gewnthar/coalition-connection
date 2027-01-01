//! The contracts and corporation projects pages (roadmap core 90), written from one job
//! (src/users/contracts.zig) over what the alerts' reads already store.
//!
//!   `/contracts` takes a filter by character, by type and by open or finished, and where
//!   each part's page starts. Above the rows: when the oldest whole read shown was, and a
//!   line for each character whose contracts aren't shown with the reason in My
//!   characters' words. Then the pilot's own contracts across all their characters, open
//!   and in progress first and then the finished, each by when it ends, soonest first; then
//!   their corporations' in a part of their own, shown only through a member who may see
//!   them (src/users/corp_sight.zig). Each part has pages of rows, as the inventory's.
//!
//!   `/projects` shows the projects of those corporations: name, the goal's progress with
//!   a meter, the pay for the whole and what is left, the state and the end.
//!
//!   Titles and names come from players: everything from EVE is escaped as any other text.

const std = @import("std");
const assert = std.debug.assert;
const fits = @import("../fits.zig");
const html = @import("../html/root.zig");
const contracts = @import("../esi/contracts.zig");
const contracts_store = @import("../esi/contracts_store.zig");
const projects_store = @import("../esi/projects_store.zig");
const ct = @import("../users/contracts.zig");
const mine_page = @import("my_characters_page.zig");
const colonies_page = @import("colonies_page.zig");

const Job = ct.Job;
const Who = ct.Who;
const Row = ct.Row;
const Ask = ct.Ask;
const Status = mine_page.Status;

pub const path = "/contracts";
pub const projects_path = "/projects";
/// Bytes kept free after the rows for the rest of the page.
const tail_reserve: u32 = 4 * 1024;
/// Bytes one row may take at most: a title and four names of the longest, every byte
/// escaped six times over, with the row's markup. A row is begun only with this much room
/// besides the tail, so a page of names full of quotes is cut, never lost.
const row_reserve: u32 = 5 * (200 * 6) + 1024;
const rows_cut = html.markup("<p>Some rows were left out: they don't fit one page. Narrow the filter to see them.</p>\n");

/// The character's status for the page, in the order My characters checks its reasons: a
/// list another member's read keeps shows nothing through a character that may not see it.
pub fn status(who: *const Who, kind: ct.Kind, now: i64) Status {
    assert(who.id > 0);
    assert(who.name_len > 0);
    if (!who.ticked) return .not_ticked;
    const scope = switch (kind) {
        .contracts => contracts_store.character_scope,
        .projects => projects_store.scope,
    };
    const granted = who.scopes orelse return .needs_grant;
    if (granted & scope != scope) return .needs_grant;
    if (who.stored.refused) return .refused;
    if (who.shown_at) |at| return .{ .age = @max(now - at, 0) };
    return .not_read_yet;
}

/// The query string's question. Anything unknown or malformed is the default.
pub fn parseQuery(query: []const u8, ask: *Ask) void {
    assert(query.len <= @import("../constants.zig").http_request_size_max);
    ask.* = .{};
    var fields = std.mem.splitScalar(u8, query, '&');
    var count: u32 = 0;
    while (fields.next()) |field| : (count += 1) {
        assert(count <= query.len);
        if (std.mem.startsWith(u8, field, "character=")) {
            ask.character = numberOf(field["character=".len..], ct.id_max) orelse 0;
        } else if (std.mem.startsWith(u8, field, "type=")) {
            ask.type = std.meta.stringToEnum(contracts.Type, field["type=".len..]);
        } else if (std.mem.startsWith(u8, field, "state=")) {
            ask.state = std.meta.stringToEnum(ct.State, field["state=".len..]) orelse .all;
        } else if (std.mem.startsWith(u8, field, "start=")) {
            ask.start = numberOf(field["start=".len..], ct.start_max) orelse 0;
        } else if (std.mem.startsWith(u8, field, "corp_start=")) {
            ask.corp_start = numberOf(field["corp_start=".len..], ct.start_max) orelse 0;
        }
    }
    assert(ask.start <= ct.start_max and ask.corp_start <= ct.start_max);
}

/// Decimal digits up to `max`; null for anything else.
fn numberOf(digits: []const u8, max: u32) ?u32 {
    assert(max > 0);
    if (digits.len == 0 or digits.len > 10) return null;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
    const value = std.fmt.parseUnsigned(u64, digits, 10) catch return null;
    if (value > max) return null;
    assert(value <= std.math.maxInt(u32));
    return @intCast(value);
}

// ---- Words -------------------------------------------------------------------------------

fn head(comptime title: []const u8) html.Markup {
    return html.markup("<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n" ++
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" ++ html.layout.style_link ++
        "<title>" ++ title ++ " - Coalition Connection</title>\n</head>\n<body>\n" ++ html.layout.nav ++ "<h1>" ++ title ++ "</h1>\n");
}

const contracts_head = head("Contracts");
const projects_head = head("Corporation projects");
const too_long_contracts = html.markup(contracts_head.trusted_bytes ++ "<p>This page has more to show than it can hold.</p>\n</body>\n</html>\n");
const too_long_projects = html.markup(projects_head.trusted_bytes ++ "<p>This page has more to show than it can hold.</p>\n</body>\n</html>\n");
const none_yet = html.markup("<p>No characters yet.</p>\n");
const oldest_start = html.markup("<p>Read from EVE ");
const sentence_end = html.markup(".</p>\n");
const missing_start = html.markup("<p>");
const missing_middle = html.markup(": not shown, ");
const form_start = html.markup("<form method=\"get\" action=\"/contracts\">\n<p><label>Character <select name=\"character\"><option value=\"0\">All</option>");
const type_start = html.markup("</select></label>\n<label>Type <select name=\"type\"><option value=\"\">All</option>");
const state_start = html.markup("</select></label>\n<label>Show <select name=\"state\">");
const form_end = html.markup("</select></label>\n<button type=\"submit\">Show</button></p>\n</form>\n");
const option_start = html.markup("<option");
const option_selected = html.markup(" selected>");
const option_plain = html.markup(">");
const option_end = html.markup("</option>");
const own_heading = html.markup("<h2>Your contracts</h2>\n");
const corp_heading = html.markup("<h2>Corporation contracts</h2>\n");
const corp_note = html.markup("<p>Shown through a character of yours in the corporation now that may read its contracts.</p>\n");
const projects_note = html.markup("<p>Shown through a character of yours in the corporation now that may read its projects.</p>\n");
const no_rows = html.markup("<p>None to show.</p>\n");
const table_start = html.markup("<table>\n<tr><th>");
const table_columns = html.markup("</th><th>Type</th><th>Title</th><th>Issued by</th><th>For</th><th>Taken by</th>" ++
    "<th>Price</th><th>Reward</th><th>Collateral</th><th>Volume</th><th>Status</th><th>Ends</th></tr>\n");
const row_start = html.markup("<tr><td>");
const cell = html.markup("</td><td>");
const row_end = html.markup("</td></tr>\n");
const table_end = html.markup("</table>\n");
const shown_start = html.markup("<p>Rows ");
const shown_to = html.markup(" to ");
const shown_of = html.markup(" of ");
const keep_start = html.markup("<form method=\"get\" action=\"/contracts\"><p>");
const hidden_names = [_][]const u8{ "character", "type", "state", "start", "corp_start" };
const hidden_end = html.markup(">");
const keep_previous = html.markup("<button type=\"submit\">Earlier rows</button></p></form>\n");
const keep_next = html.markup("<button type=\"submit\">Later rows</button></p></form>\n");
const projects_table = html.markup("<table>\n<tr><th>Corporation</th><th>Project</th><th>Progress</th><th>Pay for the whole</th>" ++
    "<th>Left to pay</th><th>State</th><th>Ends</th></tr>\n");
const meter_start = html.markup("<meter");
const meter_end = html.markup("></meter> ");
const cut_note = html.markup("<p>Some projects were left out: there are more than this page holds.</p>\n");
const body_end = html.markup("</body>\n</html>\n");

const type_labels = [_][]const u8{ "Unknown", "Item exchange", "Auction", "Courier", "Loan" };
const state_options = [_][2][]const u8{ .{ "all", "Open and finished" }, .{ "open", "Open and in progress" }, .{ "finished", "Finished" } };
const status_labels = [_][]const u8{
    "Open",      "In progress", "Finished by the issuer", "Finished by the contractor", "Finished",
    "Cancelled", "Rejected",    "Failed",                 "Deleted",                    "Reversed",
};

comptime {
    assert(type_labels.len == std.enums.values(contracts.Type).len);
    assert(status_labels.len == std.enums.values(contracts.Status).len);
    assert(state_options.len == std.enums.values(ct.State).len);
}

pub fn typeLabel(value: contracts.Type) []const u8 {
    const result = type_labels[@backingInt(value)];
    assert(result.len > 0);
    return result;
}

pub fn statusLabel(value: contracts.Status) []const u8 {
    const result = status_labels[@backingInt(value)];
    assert(result.len > 0);
    return result;
}

// ---- Writing -----------------------------------------------------------------------------

pub fn render(buffer: []u8, job: *const Job, now: i64) []const u8 {
    assert(buffer.len >= too_long_contracts.trusted_bytes.len + tail_reserve);
    assert(job.done and job.failure == null);
    const fallback = if (job.ask.kind == .contracts) too_long_contracts else too_long_projects;
    const written = write(buffer, job, now) catch {
        @memcpy(buffer[0..fallback.trusted_bytes.len], fallback.trusted_bytes);
        return buffer[0..fallback.trusted_bytes.len];
    };
    assert(written.len > 0);
    return written;
}

fn write(buffer: []u8, job: *const Job, now: i64) html.render.Error![]const u8 {
    assert(job.who_count <= ct.who_max);
    assert(buffer.len > tail_reserve);
    var writer: html.Writer = .init(buffer);
    switch (job.ask.kind) {
        .contracts => try writer.raw(contracts_head),
        .projects => try writer.raw(projects_head),
    }
    if (job.who_count == 0) {
        try writer.raw(none_yet);
        try writer.raw(body_end);
        return writer.written();
    }
    try writeReads(&writer, job, now);
    switch (job.ask.kind) {
        .contracts => {
            try writeForm(&writer, job);
            try writer.raw(own_heading);
            try writePart(&writer, job, job.own[0..job.own_count], job.own_total, false, now);
            try writer.raw(corp_heading);
            try writer.raw(corp_note);
            try writePart(&writer, job, job.corp[0..job.corp_count], job.corp_total, true, now);
        },
        .projects => try writeProjects(&writer, job, now),
    }
    try writer.raw(body_end);
    return writer.written();
}

/// When the oldest whole read shown was, and each character not shown and why.
fn writeReads(writer: *html.Writer, job: *const Job, now: i64) html.render.Error!void {
    assert(job.who_count > 0);
    assert(writer.context == .text);
    var oldest: ?i64 = null;
    var age: [32]u8 = undefined;
    for (job.who[0..job.who_count]) |*who| {
        const value = status(who, job.ask.kind, now);
        switch (value) {
            .age => |seconds| oldest = @max(oldest orelse 0, seconds),
            else => {
                try writer.raw(missing_start);
                try writer.text(who.nameSlice());
                try writer.raw(missing_middle);
                try writer.text(mine_page.reasonText(value));
                if (who.failure) |failure| {
                    try writer.text(if (failure == .too_many) "; the last read stopped, the list has too many pages" else "; the last read stopped, an answer failed");
                }
                try writer.raw(sentence_end);
            },
        }
    }
    if (oldest) |seconds| {
        try writer.raw(oldest_start);
        try writer.text(mine_page.ageText(&age, seconds));
        try writer.raw(sentence_end);
    }
}

fn writeOption(writer: *html.Writer, value: []const u8, label: []const u8, selected: bool) html.render.Error!void {
    assert(writer.context == .text);
    assert(label.len > 0);
    try writer.raw(option_start);
    try writer.attribute("value", value);
    if (selected) try writer.raw(option_selected) else try writer.raw(option_plain);
    try writer.text(label);
    try writer.raw(option_end);
}

fn writeForm(writer: *html.Writer, job: *const Job) html.render.Error!void {
    const ask = &job.ask;
    assert(ask.kind == .contracts);
    assert(writer.context == .text);
    try writer.raw(form_start);
    var digits: [12]u8 = undefined;
    for (job.who[0..job.who_count]) |*who| {
        try writeOption(writer, fits.print(&digits, "{d}", .{who.id}), who.nameSlice(), who.id == ask.character);
    }
    try writer.raw(type_start);
    for (std.enums.values(contracts.Type)) |value| {
        try writeOption(writer, @tagName(value), typeLabel(value), ask.type == value);
    }
    try writer.raw(state_start);
    for (state_options, 0..) |option, index| try writeOption(writer, option[0], option[1], index == @backingInt(ask.state));
    try writer.raw(form_end);
}

/// One part's rows, how many of how many, and the buttons to the pages either side.
fn writePart(writer: *html.Writer, job: *const Job, rows: []const Row, total: u64, corp: bool, now: i64) html.render.Error!void {
    assert(rows.len <= ct.rows_max);
    assert(rows.len == 0 or total >= rows.len);
    const start: u64 = if (corp) job.ask.corp_start else job.ask.start;
    if (rows.len == 0) try writer.raw(no_rows) else {
        try writer.raw(table_start);
        try writer.text(if (corp) "Corporation" else "Character");
        try writer.raw(table_columns);
        var cut = false;
        for (rows) |*row| {
            if (writer.len + row_reserve + tail_reserve >= writer.buffer.len) {
                cut = true;
                break;
            }
            try writeRow(writer, row, now);
        }
        try writer.raw(table_end);
        if (cut) try writer.raw(rows_cut);
        var number: [40]u8 = undefined;
        try writer.raw(shown_start);
        try writer.text(mine_page.grouped(&number, start + 1));
        try writer.raw(shown_to);
        try writer.text(mine_page.grouped(&number, start + rows.len));
        try writer.raw(shown_of);
        try writer.text(mine_page.grouped(&number, total));
        try writer.raw(sentence_end);
    }
    if (start > 0) try writeKeep(writer, &job.ask, corp, @intCast(start -| ct.rows_max), keep_previous);
    const next = start + rows.len;
    if (rows.len > 0 and next < total and next <= ct.start_max) try writeKeep(writer, &job.ask, corp, @intCast(next), keep_next);
}

fn writeRow(writer: *html.Writer, row: *const Row, now: i64) html.render.Error!void {
    assert(row.contract_id > 0);
    assert(writer.context == .text);
    var money: [64]u8 = undefined;
    var when: [48]u8 = undefined;
    try writer.raw(row_start);
    try writer.text(if (row.owner.len > 0) row.owner.slice() else "Unnamed");
    try writer.raw(cell);
    try writer.text(typeLabel(row.type));
    try writer.raw(cell);
    try writer.text(row.titleSlice());
    for ([_]*const ct.Party{ &row.issuer, &row.assignee, &row.acceptor }) |party| {
        try writer.raw(cell);
        try writeParty(writer, party);
    }
    for ([_]i64{ row.price_cents, row.reward_cents, row.collateral_cents }) |cents| {
        try writer.raw(cell);
        try writer.text(mine_page.isk(&money, cents));
    }
    try writer.raw(cell);
    try writeVolume(writer, row.volume);
    try writer.raw(cell);
    try writer.text(statusLabel(row.status));
    try writer.raw(cell);
    try writer.text(colonies_page.whenText(&when, row.expires, now));
    try writer.raw(row_end);
}

fn writeParty(writer: *html.Writer, party: *const ct.Party) html.render.Error!void {
    assert(writer.context == .text);
    assert(party.id <= ct.id_max);
    if (party.id == 0) return writer.text("-");
    if (party.name.len > 0) return writer.text(party.name.slice());
    var digits: [24]u8 = undefined;
    try writer.text(fits.print(&digits, "ID {d}", .{party.id}));
}

/// Hundredths of a cubic metre as "1,234.56 m³".
fn writeVolume(writer: *html.Writer, volume: i64) html.render.Error!void {
    assert(volume >= 0 and volume <= ct.volume_max);
    assert(writer.context == .text);
    var number: [40]u8 = undefined;
    var fraction: [8]u8 = undefined;
    try writer.text(mine_page.grouped(&number, @intCast(@divTrunc(volume, 100))));
    try writer.text(fits.print(&fraction, ".{d:0>2} m³", .{@as(u8, @intCast(@mod(volume, 100)))}));
}

/// A button to another page of one part, keeping the filter and the other part's page.
fn writeKeep(writer: *html.Writer, ask: *const Ask, corp: bool, start: u32, comptime button: html.Markup) html.render.Error!void {
    assert(start <= ct.start_max);
    assert(writer.context == .text);
    var digits: [3][12]u8 = undefined;
    const values = [hidden_names.len][]const u8{
        fits.print(&digits[0], "{d}", .{ask.character}),
        if (ask.type) |value| @tagName(value) else "",
        @tagName(ask.state),
        fits.print(&digits[1], "{d}", .{if (corp) ask.start else start}),
        fits.print(&digits[2], "{d}", .{if (corp) start else ask.corp_start}),
    };
    try writer.raw(keep_start);
    inline for (hidden_names, values) |name, value| {
        try writer.raw(html.markup("<input type=\"hidden\" name=\"" ++ name ++ "\""));
        try writer.attribute("value", value);
        try writer.raw(hidden_end);
    }
    try writer.raw(button);
}

fn writeProjects(writer: *html.Writer, job: *const Job, now: i64) html.render.Error!void {
    assert(job.ask.kind == .projects);
    assert(job.project_count <= ct.projects_max);
    if (job.project_count == 0) return writer.raw(no_rows);
    try writer.raw(projects_note);
    try writer.raw(projects_table);
    var number: [2][40]u8 = undefined;
    var money: [64]u8 = undefined;
    var when: [48]u8 = undefined;
    for (job.projects[0..job.project_count]) |*project| {
        try writer.raw(row_start);
        try writeParty(writer, &project.corporation);
        try writer.raw(cell);
        try writer.text(project.nameSlice());
        try writer.raw(cell);
        try writer.raw(meter_start);
        var bound: [2][24]u8 = undefined;
        try writer.attribute("max", fits.print(&bound[0], "{d}", .{@max(project.desired, 1)}));
        try writer.attribute("value", fits.print(&bound[1], "{d}", .{@min(project.current, @max(project.desired, 1))}));
        try writer.raw(meter_end);
        try writer.text(mine_page.grouped(&number[0], @intCast(project.current)));
        try writer.text(" of ");
        try writer.text(mine_page.grouped(&number[1], @intCast(project.desired)));
        try writer.raw(cell);
        try writer.text(mine_page.isk(&money, project.reward_cents));
        try writer.raw(cell);
        try writer.text(mine_page.isk(&money, project.remaining_cents));
        try writer.raw(cell);
        try writer.text(project.state.label());
        try writer.raw(cell);
        try writer.text(if (project.ends) |at| colonies_page.whenText(&when, at, now) else "No end");
        try writer.raw(row_end);
    }
    try writer.raw(table_end);
    if (job.cut) try writer.raw(cut_note);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const now_s: i64 = 1_800_000_000;

fn testWho(who: *Who, id: u32, name: []const u8, shown_at: ?i64) void {
    who.* = std.mem.zeroes(Who);
    who.id = id;
    @memcpy(who.name[0..name.len], name);
    who.name_len = @intCast(name.len);
    who.scopes = contracts_store.character_scope | contracts_store.corporation_scope | projects_store.scope;
    who.ticked = true;
    who.shown_at = shown_at;
}

fn testName(name: *ct.EveName, text: []const u8) void {
    @memcpy(name.bytes[0..text.len], text);
    name.len = @intCast(text.len);
}

fn testRow(row: *Row, id: u32, title: []const u8, status_value: contracts.Status) void {
    row.* = std.mem.zeroes(Row);
    row.contract_id = id;
    testName(&row.owner, "Ann");
    row.type = .courier;
    @memcpy(row.title[0..title.len], title);
    row.title_len = @intCast(title.len);
    row.issuer.id = 90;
    testName(&row.issuer.name, "Issuer <b>");
    row.acceptor.id = 91;
    row.reward_cents = 150_000;
    row.volume = 1_234_567;
    row.status = status_value;
    row.expires = now_s + 3_600;
}

const Static = struct {
    var job: Job = undefined;
    var buffer: [@import("../constants.zig").login_characters_page_size_max]u8 = undefined;
};

test "contracts page: the query names the character, type, state and both starts" {
    var ask: Ask = undefined;
    parseQuery("character=90000001&type=item_exchange&state=finished&start=100&corp_start=200", &ask);
    try testing.expectEqual(@as(u32, 90000001), ask.character);
    try testing.expectEqual(contracts.Type.item_exchange, ask.type.?);
    try testing.expectEqual(ct.State.finished, ask.state);
    try testing.expectEqual(@as(u32, 100), ask.start);
    try testing.expectEqual(@as(u32, 200), ask.corp_start);
    // Anything unknown or malformed is the default.
    parseQuery("character=-1&type=&state=x&start=999999999999&corp_start=1e3&other=1", &ask);
    try testing.expectEqual(@as(u32, 0), ask.character);
    try testing.expect(ask.type == null);
    try testing.expectEqual(ct.State.all, ask.state);
    try testing.expectEqual(@as(u32, 0), ask.start);
    try testing.expectEqual(@as(u32, 0), ask.corp_start);
}

test "contracts page: each reason is told in My characters' order, and a whole read shows its age" {
    var who: Who = undefined;
    testWho(&who, 1, "A", null);
    who.ticked = false;
    who.shown_at = now_s - 60;
    // The tick comes first, even before a read shown.
    try testing.expectEqual(Status.not_ticked, status(&who, .contracts, now_s));
    who.ticked = true;
    try testing.expectEqual(Status{ .age = 60 }, status(&who, .contracts, now_s));
    // A list another member keeps still says why this character can't see it.
    who.scopes = contracts_store.character_scope;
    try testing.expectEqual(Status.needs_grant, status(&who, .projects, now_s));
    who.stored.refused = true;
    try testing.expectEqual(Status.refused, status(&who, .contracts, now_s));
    who.shown_at = null;
    // A token without the projects scope needs a grant before a refusal counts.
    try testing.expectEqual(Status.needs_grant, status(&who, .projects, now_s));
    try testing.expectEqual(Status.refused, status(&who, .contracts, now_s));
    who.stored.refused = false;
    try testing.expectEqual(Status.not_read_yet, status(&who, .contracts, now_s));
    who.scopes = null;
    try testing.expectEqual(Status.needs_grant, status(&who, .contracts, now_s));
}

test "contracts page: rows escape players' text, and the parts page with the filter kept" {
    const job = &Static.job;
    job.init(7, &.{ .type = .courier, .start = 100 });
    job.done = true;
    testWho(&job.who[0], 90000001, "Ann", now_s - 120);
    testWho(&job.who[1], 90000002, "Bo <i>", null);
    job.who[1].ticked = false;
    job.who_count = 2;
    testRow(&job.own[0], 5, "Haul <script>alert(1)</script>", .outstanding);
    testRow(&job.own[1], 6, "", .finished);
    job.own_count = 2;
    job.own_total = 250;
    const page = render(&Static.buffer, job, now_s);
    try testing.expect(std.mem.find(u8, page, "<script>") == null);
    try testing.expect(std.mem.find(u8, page, "Haul &lt;script&gt;alert(1)&lt;/script&gt;") != null);
    try testing.expect(std.mem.find(u8, page, "Bo &lt;i&gt;: not shown, not ticked.") != null);
    try testing.expect(std.mem.find(u8, page, "<td>Issuer &lt;b&gt;</td><td>-</td><td>ID 91</td>") != null);
    try testing.expect(std.mem.find(u8, page, "12,345.67 m³") != null);
    try testing.expect(std.mem.find(u8, page, "<p>Rows 101 to 102 of 250.</p>") != null);
    try testing.expect(std.mem.find(u8, page, "<input type=\"hidden\" name=\"type\" value=\"courier\">") != null);
    // Earlier rows of the own part, and later ones; the corporations' part has none.
    try testing.expect(std.mem.find(u8, page, "name=\"start\" value=\"0\"><input type=\"hidden\" name=\"corp_start\" value=\"0\"><button type=\"submit\">Earlier rows") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"start\" value=\"102\"><input type=\"hidden\" name=\"corp_start\" value=\"0\"><button type=\"submit\">Later rows") != null);
    try testing.expect(std.mem.find(u8, page, "<h2>Corporation contracts</h2>\n<p>Shown through") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, page, "<p>None to show.</p>"));
    try testing.expect(!html.layout.formsNest(page));
    try testing.expect(std.mem.endsWith(u8, page, "</body>\n</html>\n"));
}

test "contracts page: a page that starts one row in leads back to the first" {
    const job = &Static.job;
    job.init(7, &.{ .start = 1 });
    job.done = true;
    testWho(&job.who[0], 90000001, "Ann", now_s);
    job.who_count = 1;
    testRow(&job.own[0], 5, "a", .outstanding);
    job.own_count = 1;
    job.own_total = 2;
    const page = render(&Static.buffer, job, now_s);
    try testing.expect(std.mem.find(u8, page, "<p>Rows 2 to 2 of 2.</p>") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"start\" value=\"0\"><input type=\"hidden\" name=\"corp_start\" value=\"0\"><button type=\"submit\">Earlier rows") != null);
    try testing.expect(std.mem.find(u8, page, "Later rows") == null);
}

test "contracts page: both parts full of the longest names fit, and the projects page shows its meter" {
    const job = &Static.job;
    job.init(7, &.{});
    job.done = true;
    job.who_count = ct.who_max;
    const w37: [37]u8 = @splat('W');
    const owner_name: [200]u8 = @splat('o');
    const issuer_name: [200]u8 = @splat('i');
    const long_title: [ct.title_size_max]u8 = @splat('x');
    const long: []const u8 = &long_title;
    for (job.who[0..ct.who_max], 0..) |*who, index| testWho(who, @intCast(90_000_000 + index), &w37, null);
    for ([_]*[ct.rows_max]Row{ &job.own, &job.corp }) |rows| {
        for (rows) |*row| {
            testRow(row, 7, long, .in_progress);
            testName(&row.owner, &owner_name);
            testName(&row.issuer.name, &issuer_name);
        }
    }
    job.own_count = ct.rows_max;
    job.corp_count = ct.rows_max;
    job.own_total = ct.rows_max;
    job.corp_total = ct.rows_max;
    const page = render(&Static.buffer, job, now_s);
    try testing.expectEqual(@as(usize, 2 * ct.rows_max), std.mem.count(u8, page, long));
    try testing.expect(std.mem.endsWith(u8, page, "</body>\n</html>\n"));
    try testing.expect(std.mem.find(u8, page, "Some rows were left out") == null);
    // Names of quotes, each escaped six times over: the rows that don't fit are cut.
    const quotes: [200]u8 = @splat('"');
    for ([_]*[ct.rows_max]Row{ &job.own, &job.corp }) |rows| {
        for (rows) |*row| {
            @memcpy(row.title[0..quotes.len], &quotes);
            testName(&row.owner, &quotes);
            testName(&row.issuer.name, &quotes);
            row.assignee.id = 92;
            testName(&row.assignee.name, &quotes);
            testName(&row.acceptor.name, &quotes);
        }
    }
    const cut = render(&Static.buffer, job, now_s);
    try testing.expect(std.mem.find(u8, cut, "Some rows were left out") != null);
    try testing.expect(std.mem.find(u8, cut, "<h2>Corporation contracts</h2>") != null);
    try testing.expect(std.mem.endsWith(u8, cut, "</body>\n</html>\n"));
    job.init(7, &.{ .kind = .projects });
    job.done = true;
    testWho(&job.who[0], 90000001, "Ann", now_s);
    job.who_count = 1;
    const project = &job.projects[0];
    project.* = std.mem.zeroes(ct.Project);
    project.corporation.id = 98000001;
    @memcpy(project.name[0..6], "Ore <>");
    project.name_len = 6;
    project.state = .active;
    project.current = 2_500;
    project.desired = 10_000;
    project.reward_cents = 1_000_000_00;
    project.remaining_cents = 750_000_00;
    job.project_count = 1;
    job.cut = true;
    const projects_page = render(&Static.buffer, job, now_s);
    try testing.expect(std.mem.find(u8, projects_page, "<td>ID 98000001</td><td>Ore &lt;&gt;</td><td><meter max=\"10000\" value=\"2500\"></meter> 2,500 of 10,000") != null);
    try testing.expect(std.mem.find(u8, projects_page, "1,000,000.00 ISK</td><td>750,000.00 ISK</td><td>") != null);
    try testing.expect(std.mem.find(u8, projects_page, "No end") != null);
    try testing.expect(std.mem.find(u8, projects_page, "Some projects were left out") != null);
}
