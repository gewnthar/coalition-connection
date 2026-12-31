//! The My characters pages (roadmap core 59, second part): what a pilot's own characters'
//! read jobs stored, written from one job's rows (src/users/my_characters.zig).
//!
//!   `/my-characters` has one row per character, grouped by account label (those with
//!   none last, under "No label"): name, corporation, alliance, skill points, the skill in
//!   training and when it ends, when the queue ends, place, ship, wallet and industry jobs
//!   (how many run, how many are done and wait to be delivered, and when the next one is
//!   done), then totals of
//!   characters, skill points and ISK. Every column heading is a link that sorts by it
//!   (`?sort=<column>`, again for Z to A with `&order=desc`); missing values sort last
//!   either way. `/my-characters/<id>` has that character's skills by name with their
//!   levels, and its queue.
//!
//!   Each part (skills, queue, place, ship, wallet) says how old it is, or why it is
//!   missing: not ticked, needs a grant, refused by EVE, not read yet (a read job waits or
//!   runs for it), or EVE isn't answering (no job holds it, and nothing was stored). A name
//!   EVE hasn't given yet shows the ID. Numbers carry separators; times are in the pilot's
//!   timezone when one is set, UTC otherwise, and the page says which. While a job of the
//!   pilot's waits or runs, the page reloads itself every 5 seconds. Everything from EVE is
//!   escaped as any other text.
//!
//!   A page longer than the buffer (only with names and labels far longer than EVE's) is
//!   answered with a short page that says so, never cut.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const html = @import("../html/root.zig");
const tz = @import("../tz/root.zig");
const scopes = @import("../sso/scopes.zig");
const mine_type = @import("../users/my_characters.zig");
const inventory_value = @import("../users/inventory_value.zig");
const training_page = @import("training_page.zig");
const parts = @import("../esi/character_parts.zig");

const Job = mine_type.Job;
const Mine = mine_type.Mine;
const Part = parts.Part;
const rows_max = mine_type.rows_max;
const label_bytes_max = @import("../users/label.zig").size_max;
const page_buffer_size = @import("../constants.zig").login_characters_page_size_max;

pub const path = "/my-characters";
/// Seconds between reloads while a read job of the pilot's waits or runs.
pub const reload_s: u32 = 5;

/// What a column sorts by; the first is the default.
pub const Sort = enum(u8) { name, corporation, alliance, sp, training, ends, queue, place, ship, wallet, industry };

const headings = [_][]const u8{ "Name", "Corporation", "Alliance", "Skill points", "Training", "Ends", "Queue ends", "Place", "Ship", "Wallet", "Industry jobs" };

comptime {
    assert(headings.len == std.enums.values(Sort).len);
    assert(rows_max <= std.math.maxInt(u16));
}

/// How the page is drawn besides its rows.
pub const View = struct {
    sort: Sort = .name,
    descending: bool = false,
    /// Unix seconds now.
    now: i64,
    /// A read job of the pilot's waits or runs: the page reloads itself.
    busy: bool,
    /// Per row: a read job holds the character (or could not be queued yet).
    held: *const [rows_max]bool,
};

/// Why a part shows nothing, or how old it is.
pub const Status = union(enum) {
    age: i64,
    not_ticked,
    needs_grant,
    refused,
    not_read_yet,
    not_answering,
};

/// The part's status for a character, in the order the reasons are checked.
pub fn status(mine: *const Mine, part: Part, ticked: bool, held: bool, now: i64) Status {
    assert(mine.id > 0);
    assert(@backingInt(part) < mine.stored.len);
    return statusOf(mine, part, mine.stored[@backingInt(part)], ticked, held, now);
}

/// The industry jobs' status for a character, as `status` for a part of My characters.
pub fn industryStatus(mine: *const Mine, held: bool, now: i64) Status {
    assert(mine.id > 0);
    assert(@as(u32, mine.industry.running) + mine.industry.done <= @import("../constants.zig").industry_jobs_max);
    return statusOf(mine, .industry_jobs, mine.industry.stored, mine.industry.ticked, held, now);
}

fn statusOf(mine: *const Mine, part: Part, stored: parts.Stored, ticked: bool, held: bool, now: i64) Status {
    assert(mine.id > 0);
    assert(stored.read_at == null or stored.read_at.? >= 0);
    if (!ticked) return .not_ticked;
    const granted = mine.scopes orelse return .needs_grant;
    if (!parts.wanted(part, true, granted & scopes.known)) return .needs_grant;
    if (stored.refused) return .refused;
    if (stored.read_at) |at| return .{ .age = @max(now - at, 0) };
    return if (held) .not_read_yet else .not_answering;
}

/// Whether a read job would ask for any part of the character now.
pub fn anyDue(mine: *const Mine, ticked: bool, now: i64) bool {
    assert(mine.id > 0);
    const granted = (mine.scopes orelse return false) & scopes.known;
    for (parts.mine) |part| {
        if (parts.wanted(part, ticked, granted) and parts.due(part, mine.stored[@backingInt(part)], now)) return true;
    }
    return parts.wanted(.industry_jobs, mine.industry.ticked, granted) and parts.due(.industry_jobs, mine.industry.stored, now);
}

/// The sort and order a query names; anything else is the default.
pub fn parseQuery(query: []const u8) struct { Sort, bool } {
    var sort: Sort = .name;
    var descending = false;
    var fields = std.mem.splitScalar(u8, query, '&');
    var count: u32 = 0;
    while (fields.next()) |field| : (count += 1) {
        assert(count <= query.len);
        if (std.mem.startsWith(u8, field, "sort=")) sort = std.meta.stringToEnum(Sort, field["sort=".len..]) orelse .name;
        if (std.mem.eql(u8, field, "order=desc")) descending = true;
    }
    return .{ sort, descending };
}

// ---- Words -------------------------------------------------------------------------------

const page_start = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\
);
const reload = html.markup(std.fmt.comptimePrint("<meta http-equiv=\"refresh\" content=\"{d}\">\n", .{reload_s}));
const list_title = html.markup(
    \\<title>My characters - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>My characters</h1>
    \\
);
const times_in = html.markup("<p>Times are in ");
const times_end = html.markup(".</p>\n");
const times_utc = html.markup("<p>Times are in UTC. Set a timezone on <a href=\"/account\">your account page</a> to see your own.</p>\n");
const none = html.markup("<p>No characters yet.</p>\n</body>\n</html>\n");
const table_start = html.markup("<table>\n<thead><tr>");
/// Each column's heading: linking to A to Z, and to Z to A for the column sorted A to Z.
const heading_links: [2][headings.len]html.Markup = links: {
    var links: [2][headings.len]html.Markup = undefined;
    for (std.enums.values(Sort), headings, 0..) |sort, heading, index| {
        const href = path ++ "?sort=" ++ @tagName(sort);
        links[0][index] = html.markup("<th><a href=\"" ++ href ++ "\">" ++ heading ++ "</a></th>");
        links[1][index] = html.markup("<th><a href=\"" ++ href ++ "&amp;order=desc\">" ++ heading ++ "</a></th>");
    }
    break :links links;
};
const table_head_end = html.markup("</tr></thead>\n<tbody>\n");
const group_start = html.markup("<tr><th colspan=\"11\">");
const group_end = html.markup("</th></tr>\n");
const group_none = html.markup("<tr><th colspan=\"11\">No label</th></tr>\n");
const row_start = html.markup("<tr><td>");
const row_name_end = html.markup("</a></td>");
const cell_start = html.markup("<td>");
const cell_end = html.markup("</td>");
const age_start = html.markup(" <small>");
const age_end = html.markup("</small>");
const row_end = html.markup("</tr>\n");
const totals_start = html.markup("</tbody>\n</table>\n<p>Characters: ");
const totals_sp = html.markup(". Skill points: ");
const totals_unallocated = html.markup(", and unallocated: ");
const detail_sp_start = html.markup("<p>Skill points: ");
const detail_sp_end = html.markup(".</p>\n");
const totals_isk = html.markup(". Wallets: ");
const totals_items = html.markup(". Items at average prices: ");
const totals_both = html.markup(". Wallets and items: ");
const items_start = html.markup("<br><small>Items: ");
const items_end = html.markup("</small>");
const page_end = html.markup(".</p>\n</body>\n</html>\n");
const too_long = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>My characters - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>My characters</h1>
    \\<p>This page has more to show than it can hold. Shorter account labels may help.</p>
    \\</body>
    \\</html>
    \\
);

pub fn reasonText(value: Status) []const u8 {
    return switch (value) {
        .age => unreachable,
        .not_ticked => "not ticked",
        .needs_grant => "needs a grant",
        .refused => "refused by EVE",
        .not_read_yet => "not read yet",
        .not_answering => "EVE isn't answering",
    };
}

// ---- Numbers and times -------------------------------------------------------------------

/// `value` in decimal with a comma between each group of three digits.
pub fn grouped(out: *[40]u8, value: u128) []const u8 {
    // 30 digits and their 9 commas fit; more than any count or sum here comes to.
    assert(value < std.math.pow(u128, 10, 30));
    var digits: [40]u8 = undefined;
    const plain = fits.print(&digits, "{d}", .{value});
    var at: u32 = 0;
    for (plain, 0..) |digit, index| {
        if (index > 0 and (plain.len - index) % 3 == 0) {
            out[at] = ',';
            at += 1;
        }
        out[at] = digit;
        at += 1;
    }
    assert(at == plain.len + (plain.len - 1) / 3);
    return out[0..at];
}

/// Hundredths of ISK as "1,234.56 ISK", a minus first when below zero.
pub fn isk(out: *[64]u8, cents: i128) []const u8 {
    const magnitude: u128 = @abs(cents);
    var whole: [40]u8 = undefined;
    const text = grouped(&whole, magnitude / 100);
    const sign: []const u8 = if (cents < 0) "-" else "";
    // A sign, the grouped whole at its longest and the cents.
    comptime assert(1 + whole.len + fits.longest(".{d:0>2} ISK", struct { u8 }) <= out.len);
    const written = std.fmt.bufPrint(out, "{s}{s}.{d:0>2} ISK", .{ sign, text, @as(u8, @intCast(magnitude % 100)) }) catch unreachable;
    assert(written.len >= "0.00 ISK".len);
    return written;
}

/// "YYYY-MM-DD HH:MM" at Unix second `time` in `zone`, or UTC without one.
pub fn timeText(out: *[32]u8, zone: ?*const tz.Zone, time: i64) []const u8 {
    const written = tz.minuteText(out, zone, time);
    assert(written.len > 0 and written.len <= out.len);
    return written;
}

/// How long ago, roughly: "just now", "4 min ago", "3 h ago", "2 days ago".
pub fn ageText(out: *[32]u8, seconds: i64) []const u8 {
    assert(seconds >= 0);
    comptime assert(fits.longest("{d} days ago", struct { i64 }) <= out.len);
    const written = if (seconds < 60)
        std.fmt.bufPrint(out, "just now", .{})
    else if (seconds < 3600)
        std.fmt.bufPrint(out, "{d} min ago", .{@divFloor(seconds, 60)})
    else if (seconds < 86_400)
        std.fmt.bufPrint(out, "{d} h ago", .{@divFloor(seconds, 3600)})
    else
        std.fmt.bufPrint(out, "{d} days ago", .{@divFloor(seconds, 86_400)});
    return written catch unreachable;
}

// ---- The list ----------------------------------------------------------------------------

const Order = struct {
    job: *const Job,
    sort: Sort,
    descending: bool,
};

/// Labels in byte order, the empty one last.
fn labelOrder(a: *const Mine, b: *const Mine) std.math.Order {
    assert(a.label.len <= label_bytes_max and b.label.len <= label_bytes_max);
    assert(a.id > 0 and b.id > 0);
    const left = a.label.slice();
    const right = b.label.slice();
    if (left.len == 0 or right.len == 0) return std.math.order(@intFromBool(left.len == 0), @intFromBool(right.len == 0));
    return std.mem.order(u8, left, right);
}

/// A column's value as text to compare, or null when missing.
fn textKey(mine: *const Mine, sort: Sort) ?[]const u8 {
    const value = switch (sort) {
        .name => mine.nameSlice(),
        .corporation => mine.corporation.slice(),
        .alliance => mine.alliance.slice(),
        .training => mine.training.slice(),
        .place => if (mine.station.len > 0) mine.station.slice() else mine.system.slice(),
        .ship => mine.ship_type.slice(),
        else => unreachable,
    };
    return if (value.len == 0) null else value;
}

fn numberKey(mine: *const Mine, sort: Sort) ?i64 {
    return switch (sort) {
        .sp => mine.total_sp,
        .ends => mine.training_ends,
        .queue => mine.queue_ends,
        .wallet => mine.wallet_cents,
        .industry => mine.industry.next,
        else => unreachable,
    };
}

/// The column's order of two rows, missing values last whatever the direction.
fn columnOrder(order: *const Order, a: *const Mine, b: *const Mine) std.math.Order {
    assert(order.job.count <= rows_max);
    assert(a.id != b.id or a == b);
    const numeric = order.sort == .sp or order.sort == .ends or order.sort == .queue or order.sort == .wallet or order.sort == .industry;
    if (numeric) {
        const left = numberKey(a, order.sort);
        const right = numberKey(b, order.sort);
        if (left == null or right == null) return std.math.order(@intFromBool(left == null), @intFromBool(right == null));
        const result = std.math.order(left.?, right.?);
        return if (order.descending) result.invert() else result;
    }
    const left = textKey(a, order.sort);
    const right = textKey(b, order.sort);
    if (left == null or right == null) return std.math.order(@intFromBool(left == null), @intFromBool(right == null));
    const result = std.mem.order(u8, left.?, right.?);
    return if (order.descending) result.invert() else result;
}

fn lessThan(order: *const Order, a: u16, b: u16) bool {
    assert(a < order.job.count and b < order.job.count);
    assert(order.job.done);
    const left = &order.job.rows[a];
    const right = &order.job.rows[b];
    const by_label = labelOrder(left, right);
    if (by_label != .eq) return by_label == .lt;
    const by_column = columnOrder(order, left, right);
    if (by_column != .eq) return by_column == .lt;
    const by_name = std.mem.order(u8, left.nameSlice(), right.nameSlice());
    if (by_name != .eq) return by_name == .lt;
    return left.id < right.id;
}

/// The rows' indexes in the page's order.
pub fn ordered(job: *const Job, sort: Sort, descending: bool, out: *[rows_max]u16) []const u16 {
    assert(job.count <= rows_max);
    for (out[0..job.count], 0..) |*slot, index| slot.* = @intCast(index);
    const order: Order = .{ .job = job, .sort = sort, .descending = descending };
    std.sort.heap(u16, out[0..job.count], &order, lessThan);
    return out[0..job.count];
}

/// Writes the list page into `buffer`, or a short page when it doesn't fit.
pub fn renderList(buffer: []u8, job: *const Job, view: *const View) []const u8 {
    assert(buffer.len >= too_long.trusted_bytes.len);
    assert(job.count <= rows_max);
    var zone: tz.Zone = undefined;
    const zoned = job.timezone.len > 0 and (if (tz.load(job.timezone.slice(), &zone)) |_| true else |_| false);
    const written = writeList(buffer, job, view, if (zoned) &zone else null) catch {
        @memcpy(buffer[0..too_long.trusted_bytes.len], too_long.trusted_bytes);
        return buffer[0..too_long.trusted_bytes.len];
    };
    assert(written.len > 0);
    return written;
}

fn writeHead(writer: *html.Writer, busy: bool, comptime title: html.Markup) html.render.Error!void {
    assert(writer.context == .text);
    assert(writer.written().len == 0);
    try writer.raw(page_start);
    if (busy) try writer.raw(reload);
    try writer.raw(title);
}

fn writeTimes(writer: *html.Writer, job: *const Job, zoned: bool) html.render.Error!void {
    if (!zoned) return writer.raw(times_utc);
    try writer.raw(times_in);
    try writer.text(job.timezone.slice());
    try writer.raw(times_end);
}

fn writeList(buffer: []u8, job: *const Job, view: *const View, zone: ?*const tz.Zone) html.render.Error![]const u8 {
    assert(job.count <= job.rows.len);
    var writer: html.Writer = .init(buffer);
    try writeHead(&writer, view.busy, list_title);
    try writeTimes(&writer, job, zone != null);
    if (job.count == 0) {
        try writer.raw(none);
        return writer.written();
    }
    try writeHeadings(&writer, view);
    var indexes: [rows_max]u16 = undefined;
    var previous: ?*const Mine = null;
    var sp_total: u128 = 0;
    var unallocated_total: u128 = 0;
    var isk_total: i128 = 0;
    var items_total: ?u128 = null;
    for (ordered(job, view.sort, view.descending, &indexes)) |index| {
        const mine = &job.rows[index];
        if (previous == null or labelOrder(previous.?, mine) != .eq) {
            if (mine.label.len == 0) try writer.raw(group_none) else {
                try writer.raw(group_start);
                try writer.text(mine.label.slice());
                try writer.raw(group_end);
            }
        }
        previous = mine;
        try writeRow(&writer, job, mine, view, view.held[index], zone);
        if (status(mine, .skills, job.ticked, false, view.now) == .age) {
            sp_total += @intCast(mine.total_sp orelse 0);
            unallocated_total += @intCast(mine.unallocated_sp orelse 0);
        }
        if (status(mine, .wallet, job.ticked, false, view.now) == .age) isk_total += mine.wallet_cents orelse 0;
        // Each is at most worth_max over all the person's rows, so the sum stays below it.
        if (mine.inventory_cents) |cents| items_total = (items_total orelse 0) + cents;
    }
    try writeTotals(&writer, job.count, .{ sp_total, unallocated_total }, isk_total, items_total);
    return writer.written();
}

fn writeHeadings(writer: *html.Writer, view: *const View) html.render.Error!void {
    assert(writer.context == .text);
    try writer.raw(table_start);
    inline for (std.enums.values(Sort), 0..) |sort, index| {
        // The column sorted A to Z links to Z to A; every other one to A to Z.
        const flip = sort == view.sort and !view.descending;
        if (flip) try writer.raw(heading_links[1][index]) else try writer.raw(heading_links[0][index]);
    }
    try writer.raw(table_head_end);
}

/// The totals line: characters, skill points with the unallocated among them, and ISK.
fn writeTotals(writer: *html.Writer, count: u32, sp: [2]u128, isk_total: i128, items: ?u128) html.render.Error!void {
    assert(writer.context == .text);
    // Only a list with rows has totals.
    assert(count > 0);
    var number: [40]u8 = undefined;
    var money: [64]u8 = undefined;
    try writer.raw(totals_start);
    try writer.text(grouped(&number, count));
    try writer.raw(totals_sp);
    try writer.text(grouped(&number, sp[0]));
    if (sp[1] > 0) {
        try writer.raw(totals_unallocated);
        try writer.text(grouped(&number, sp[1]));
    }
    try writer.raw(totals_isk);
    try writer.text(isk(&money, isk_total));
    if (items) |cents| {
        assert(cents <= inventory_value.worth_max);
        try writer.raw(totals_items);
        try writer.text(isk(&money, @intCast(cents)));
        try writer.raw(totals_both);
        try writer.text(isk(&money, isk_total + @as(i128, @intCast(cents))));
    }
    try writer.raw(page_end);
}

/// A name EVE gave, or "ID <n>" until it does.
fn writeEveName(writer: *html.Writer, name: *const mine_type.EveName, id: u32) html.render.Error!void {
    if (name.len > 0) return writer.text(name.slice());
    var text: [24]u8 = undefined;
    try writer.text(fits.print(&text, "ID {d}", .{id}));
}

/// A part's cell: its value and age, or why it is missing.
fn writePartCell(writer: *html.Writer, value: Status, comptime writeValue: anytype, args: anytype) html.render.Error!void {
    assert(writer.context == .text);
    try writer.raw(cell_start);
    switch (value) {
        .age => |seconds| {
            try @call(.auto, writeValue, .{writer} ++ args);
            var age: [32]u8 = undefined;
            try writer.raw(age_start);
            try writer.text(ageText(&age, seconds));
            try writer.raw(age_end);
        },
        else => try writer.text(reasonText(value)),
    }
    try writer.raw(cell_end);
}

/// The wallet's cell as any part's, and beside it what the items of the shown inventory
/// read are worth, whatever became of the wallet.
fn writeWalletCell(writer: *html.Writer, value: Status, mine: *const Mine) html.render.Error!void {
    assert(writer.context == .text);
    assert(mine.id > 0);
    try writePartCell(writer, value, writeWallet, .{mine});
    const cents = mine.inventory_cents orelse return;
    var money: [64]u8 = undefined;
    // Back over the cell's end, so the worth stands in the wallet's cell.
    assert(std.mem.endsWith(u8, writer.written(), cell_end.trusted_bytes));
    writer.len -= cell_end.trusted_bytes.len;
    try writer.raw(items_start);
    try writer.text(isk(&money, @intCast(cents)));
    try writer.raw(items_end);
    try writer.raw(cell_end);
}

fn writeRow(writer: *html.Writer, job: *const Job, mine: *const Mine, view: *const View, held: bool, zone: ?*const tz.Zone) html.render.Error!void {
    assert(writer.context == .text);
    assert(job.count > 0 and mine.id > 0);
    try writer.raw(row_start);
    try writer.numberedLink(path ++ "/", mine.id);
    try writer.text(mine.nameSlice());
    try writer.raw(row_name_end);
    try writer.raw(cell_start);
    if (mine.corporation_id != 0) try writeEveName(writer, &mine.corporation, mine.corporation_id);
    try writer.raw(cell_end);
    try writer.raw(cell_start);
    if (mine.alliance_id != 0) try writeEveName(writer, &mine.alliance, mine.alliance_id);
    try writer.raw(cell_end);
    try writePartCell(writer, status(mine, .skills, job.ticked, held, view.now), writeSp, .{mine});
    const queue = status(mine, .skillqueue, job.ticked, held, view.now);
    try writePartCell(writer, queue, writeTraining, .{mine});
    try writePartCell(writer, queue, writeEnds, .{ mine.training_ends, mine.training_id != 0, zone });
    try writePartCell(writer, queue, writeEnds, .{ mine.queue_ends, mine.training_id != 0, zone });
    try writePartCell(writer, status(mine, .location, job.ticked, held, view.now), writePlace, .{mine});
    try writePartCell(writer, status(mine, .ship, job.ticked, held, view.now), writeShip, .{mine});
    try writeWalletCell(writer, status(mine, .wallet, job.ticked, held, view.now), mine);
    try writePartCell(writer, industryStatus(mine, held, view.now), writeIndustry, .{ mine, zone });
    try writer.raw(row_end);
}

fn writeSp(writer: *html.Writer, mine: *const Mine) html.render.Error!void {
    assert(writer.context == .text);
    var number: [40]u8 = undefined;
    try writer.text(grouped(&number, @intCast(mine.total_sp orelse 0)));
    const unallocated = mine.unallocated_sp orelse 0;
    assert(unallocated >= 0);
    if (unallocated == 0) return;
    try writer.text(" (");
    try writer.text(grouped(&number, @intCast(unallocated)));
    try writer.text(" unallocated)");
}

fn writeTraining(writer: *html.Writer, mine: *const Mine) html.render.Error!void {
    if (mine.training_id == 0) return writer.text("not training");
    try writeEveName(writer, &mine.training, mine.training_id);
    var level: [4]u8 = undefined;
    try writer.text(fits.print(&level, " {d}", .{mine.training_level}));
}

/// A time, "paused" for a skill in training with none, or nothing.
fn writeEnds(writer: *html.Writer, time: ?i64, paused_when_missing: bool, zone: ?*const tz.Zone) html.render.Error!void {
    const at = time orelse return if (paused_when_missing) writer.text("paused") else {};
    var text: [32]u8 = undefined;
    try writer.text(timeText(&text, zone, at));
}

fn writePlace(writer: *html.Writer, mine: *const Mine) html.render.Error!void {
    assert(writer.context == .text);
    if (mine.system_id == 0) return;
    if (mine.station_id != 0) {
        try writeEveName(writer, &mine.station, mine.station_id);
        return;
    }
    // A player's structure has no public name: it shows one only a character of the
    // person was given.
    if (mine.in_structure) {
        if (mine.station.len > 0) {
            try writer.text(mine.station.slice());
            try writer.text(" in ");
        } else try writer.text("a player structure in ");
    }
    try writeEveName(writer, &mine.system, mine.system_id);
}

fn writeShip(writer: *html.Writer, mine: *const Mine) html.render.Error!void {
    if (mine.ship_type_id == 0) return;
    try writeEveName(writer, &mine.ship_type, mine.ship_type_id);
    if (mine.ship_name_len == 0) return;
    try writer.text(": ");
    try writer.text(mine.shipNameSlice());
}

/// "2 running, 1 done, next at <time>", leaving out what is none; "no jobs" for none at all.
fn writeIndustry(writer: *html.Writer, mine: *const Mine, zone: ?*const tz.Zone) html.render.Error!void {
    const industry = &mine.industry;
    assert((industry.next == null) == (industry.running == 0));
    assert(writer.context == .text);
    if (industry.running == 0 and industry.done == 0) return writer.text("no jobs");
    var text: [64]u8 = undefined;
    if (industry.running > 0) try writer.text(fits.print(&text, "{d} running", .{industry.running}));
    if (industry.running > 0 and industry.done > 0) try writer.text(", ");
    if (industry.done > 0) try writer.text(fits.print(&text, "{d} done", .{industry.done}));
    const next = industry.next orelse return;
    var time: [32]u8 = undefined;
    try writer.text(", next at ");
    try writer.text(timeText(&time, zone, next));
}

fn writeWallet(writer: *html.Writer, mine: *const Mine) html.render.Error!void {
    var money: [64]u8 = undefined;
    try writer.text(isk(&money, mine.wallet_cents orelse 0));
}

// ---- One character -----------------------------------------------------------------------

const detail_title = html.markup(
    \\<title>A character - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>
);
const detail_title_end = html.markup("</h1>\n");
const skills_start = html.markup("<h2>Skills</h2>\n<p>");
const skills_table = html.markup("</p>\n<table>\n<thead><tr><th>Skill</th><th>Level</th><th>Active level</th><th>Skill points</th></tr></thead>\n<tbody>\n");
const queue_start = html.markup("</tbody>\n</table>\n<h2>Queue</h2>\n<p>");
const queue_table = html.markup("</p>\n<table>\n<thead><tr><th>Skill</th><th>Level</th><th>Starts</th><th>Finishes</th></tr></thead>\n<tbody>\n");
const detail_end = html.markup("</tbody>\n</table>\n</body>\n</html>\n");
const line_start = html.markup("<tr>");

fn skillLess(job: *const Job, a: u16, b: u16) bool {
    assert(a < job.skills_len and b < job.skills_len);
    const left = &job.skills[a];
    const right = &job.skills[b];
    // Named skills by name, then those not named yet by ID.
    if ((left.name.len == 0) != (right.name.len == 0)) return right.name.len == 0;
    const by_name = std.mem.order(u8, left.name.slice(), right.name.slice());
    if (by_name != .eq) return by_name == .lt;
    return left.id < right.id;
}

/// Writes one character's page into `buffer`, or a short page when it doesn't fit.
pub fn renderDetail(buffer: []u8, job: *const Job, now: i64, busy: bool, held: bool) []const u8 {
    assert(job.count == 1 and job.character == job.rows[0].id);
    assert(buffer.len >= too_long.trusted_bytes.len);
    var zone: tz.Zone = undefined;
    const zoned = job.timezone.len > 0 and (if (tz.load(job.timezone.slice(), &zone)) |_| true else |_| false);
    const written = writeDetail(buffer, job, now, busy, held, if (zoned) &zone else null) catch {
        @memcpy(buffer[0..too_long.trusted_bytes.len], too_long.trusted_bytes);
        return buffer[0..too_long.trusted_bytes.len];
    };
    assert(written.len > 0);
    return written;
}

fn writeStatusLine(writer: *html.Writer, value: Status) html.render.Error!void {
    assert(writer.context == .text);
    var age: [32]u8 = undefined;
    switch (value) {
        .age => |seconds| {
            try writer.text("Read ");
            try writer.text(ageText(&age, seconds));
        },
        else => try writer.text(reasonText(value)),
    }
}

fn writeDetail(buffer: []u8, job: *const Job, now: i64, busy: bool, held: bool, zone: ?*const tz.Zone) html.render.Error![]const u8 {
    assert(job.count == 1 and job.character == job.rows[0].id);
    var writer: html.Writer = .init(buffer);
    const mine = &job.rows[0];
    try writeHead(&writer, busy, detail_title);
    try writer.text(mine.nameSlice());
    try writer.raw(detail_title_end);
    try writeTimes(&writer, job, zone != null);
    const skills_status = status(mine, .skills, job.ticked, held, now);
    if (skills_status == .age) {
        try writer.raw(detail_sp_start);
        try writeSp(&writer, mine);
        try writer.raw(detail_sp_end);
    }
    try training_page.writePlan(&writer, job, .{ .skills = skills_status == .age });
    try writer.raw(skills_start);
    try writeStatusLine(&writer, skills_status);
    try writer.raw(skills_table);
    var indexes: [mine_type.skills_max]u16 = undefined;
    for (indexes[0..job.skills_len], 0..) |*slot, index| slot.* = @intCast(index);
    std.sort.heap(u16, indexes[0..job.skills_len], job, skillLess);
    if (skills_status == .age) for (indexes[0..job.skills_len]) |index| try writeSkill(&writer, &job.skills[index]);
    try writer.raw(queue_start);
    const queue_status = status(mine, .skillqueue, job.ticked, held, now);
    try writeStatusLine(&writer, queue_status);
    try writer.raw(queue_table);
    if (queue_status == .age) for (job.queue[0..job.queue_len]) |*entry| try writeQueued(&writer, entry, zone);
    try writer.raw(detail_end);
    return writer.written();
}

fn writeSkill(writer: *html.Writer, skill: *const mine_type.Skill) html.render.Error!void {
    assert(writer.context == .text);
    var number: [40]u8 = undefined;
    var level: [4]u8 = undefined;
    try writer.raw(line_start);
    try writer.raw(cell_start);
    try writeEveName(writer, &skill.name, skill.id);
    try writer.raw(cell_end);
    try writer.raw(cell_start);
    try writer.text(fits.print(&level, "{d}", .{skill.trained}));
    try writer.raw(cell_end);
    try writer.raw(cell_start);
    try writer.text(fits.print(&level, "{d}", .{skill.active}));
    try writer.raw(cell_end);
    try writer.raw(cell_start);
    try writer.text(grouped(&number, @intCast(skill.points)));
    try writer.raw(cell_end);
    try writer.raw(row_end);
}

fn writeQueued(writer: *html.Writer, entry: *const mine_type.Queued, zone: ?*const tz.Zone) html.render.Error!void {
    assert(writer.context == .text);
    var level: [4]u8 = undefined;
    try writer.raw(line_start);
    try writer.raw(cell_start);
    try writeEveName(writer, &entry.name, entry.id);
    try writer.raw(cell_end);
    try writer.raw(cell_start);
    try writer.text(fits.print(&level, "{d}", .{entry.level}));
    try writer.raw(cell_end);
    try writer.raw(cell_start);
    try writeEnds(writer, entry.starts, false, zone);
    try writer.raw(cell_end);
    try writer.raw(cell_start);
    try writeEnds(writer, entry.finishes, true, zone);
    try writer.raw(cell_end);
    try writer.raw(row_end);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// A character with every part read at `read_at`, its token holding every part's scope.
fn testMine(mine: *Mine, id: u32, name: []const u8, read_at: ?i64) void {
    mine.* = std.mem.zeroes(Mine);
    mine.id = id;
    @memcpy(mine.name[0..name.len], name);
    mine.name_len = @intCast(name.len);
    mine.label = .{};
    var held: scopes.Mask = 0;
    for (parts.mine) |part| held |= part.scope();
    mine.scopes = held;
    for (&mine.stored) |*stored| stored.* = .{ .read_at = read_at, .expires_at = (read_at orelse 0) + 300 };
}

const static = struct {
    var job: Job = undefined;
    var buffer: [1024 * 1024]u8 = undefined;
    var held: [rows_max]bool = @splat(false);
};

test "my characters page: each part says why it is missing, in order" {
    var mine: Mine = undefined;
    testMine(&mine, 1, "Ann", null);
    const now: i64 = 1_800_000_000;
    try testing.expectEqual(Status.not_ticked, status(&mine, .wallet, false, true, now));
    try testing.expectEqual(Status.not_answering, status(&mine, .wallet, true, false, now));
    try testing.expectEqual(Status.not_read_yet, status(&mine, .wallet, true, true, now));
    mine.stored[@backingInt(Part.wallet)].refused = true;
    try testing.expectEqual(Status.refused, status(&mine, .wallet, true, true, now));
    // A grant that lacks the part's scope needs a grant, before a refusal is told.
    mine.scopes = mine.scopes.? & ~Part.wallet.scope();
    try testing.expectEqual(Status.needs_grant, status(&mine, .wallet, true, true, now));
    mine.scopes = null;
    try testing.expectEqual(Status.needs_grant, status(&mine, .skills, true, true, now));
    try testing.expectEqual(Status.not_ticked, status(&mine, .skills, false, true, now));
    testMine(&mine, 1, "Ann", now - 600);
    try testing.expectEqual(Status{ .age = 600 }, status(&mine, .ship, true, false, now));
    // Refused after an earlier read: the refusal is told, not the old read's age.
    mine.stored[@backingInt(Part.ship)].refused = true;
    try testing.expectEqual(Status.refused, status(&mine, .ship, true, false, now));
    try testing.expect(anyDue(&mine, true, now));
    try testing.expect(!anyDue(&mine, false, now));
    testMine(&mine, 1, "Ann", now - 30);
    try testing.expect(!anyDue(&mine, true, now));
}

test "my characters page: numbers carry separators, ISK keeps hundredths, and times say their zone" {
    var number: [40]u8 = undefined;
    try testing.expectEqualStrings("0", grouped(&number, 0));
    try testing.expectEqualStrings("999", grouped(&number, 999));
    try testing.expectEqualStrings("1,000", grouped(&number, 1000));
    try testing.expectEqualStrings("12,345,678", grouped(&number, 12_345_678));
    var money: [64]u8 = undefined;
    try testing.expectEqualStrings("1,234,567.05 ISK", isk(&money, 123_456_705));
    try testing.expectEqualStrings("-0.50 ISK", isk(&money, -50));
    var text: [32]u8 = undefined;
    try testing.expectEqualStrings("2027-01-15 08:00", timeText(&text, null, 1_800_000_000 - 1_800_000_000 % 86_400 + 8 * 3600));
    var zone: tz.Zone = undefined;
    try tz.load("Europe/Berlin", &zone);
    try testing.expectEqualStrings("2027-01-15 09:00", timeText(&text, &zone, 1_800_000_000 - 1_800_000_000 % 86_400 + 8 * 3600));
    try testing.expectEqualStrings("4 min ago", ageText(&text, 250));
    try testing.expectEqualStrings("just now", ageText(&text, 59));
    try testing.expectEqualStrings("2 days ago", ageText(&text, 2 * 86_400 + 5));
}

test "my characters page: every column sorts both ways inside each label, missing values last" {
    const job = &static.job;
    job.init(7, 0);
    job.done = true;
    job.count = 3;
    testMine(&job.rows[0], 1, "Bob", 1);
    testMine(&job.rows[1], 2, "Ann", 1);
    testMine(&job.rows[2], 3, "Cid", 1);
    job.rows[0].wallet_cents = 500;
    job.rows[1].wallet_cents = null;
    job.rows[2].wallet_cents = 900;
    var out: [rows_max]u16 = undefined;
    try testing.expectEqualSlices(u16, &.{ 1, 0, 2 }, ordered(job, .name, false, &out));
    try testing.expectEqualSlices(u16, &.{ 2, 0, 1 }, ordered(job, .name, true, &out));
    try testing.expectEqualSlices(u16, &.{ 0, 2, 1 }, ordered(job, .wallet, false, &out));
    try testing.expectEqualSlices(u16, &.{ 2, 0, 1 }, ordered(job, .wallet, true, &out));
    // A label groups first, whatever the column.
    job.rows[1].label = try @import("../users/label.zig").parse("Main");
    try testing.expectEqualSlices(u16, &.{ 1, 2, 0 }, ordered(job, .wallet, true, &out));
    try testing.expectEqual(.{ Sort.wallet, true }, parseQuery("sort=wallet&order=desc"));
    try testing.expectEqual(.{ Sort.name, false }, parseQuery("sort=nope"));
    try testing.expectEqual(.{ Sort.ship, false }, parseQuery("sort=ship"));
}

/// A name as long as EVE's longest corporation and alliance names, with quotes to escape.
fn testName(name: *mine_type.EveName, id: *u32, value: u32) void {
    const text = "O'Neil's & Sons <Mining> Corporation, Ltd. Fifty!!";
    comptime assert(text.len == 50);
    @memcpy(name.bytes[0..text.len], text);
    name.len = text.len;
    id.* = value;
}

test "my characters page: 256 characters fit the page, with their totals" {
    const job = &static.job;
    job.init(7, 0);
    job.done = true;
    job.ticked = true;
    job.count = rows_max;
    for (job.rows[0..rows_max], 0..) |*mine, index| {
        var name: [37]u8 = undefined;
        testMine(mine, @intCast(90_000_000 + index), std.fmt.bufPrint(&name, "Pilot With A Long Name Number {d:0>3}", .{index}) catch unreachable, 1_800_000_000 - 60);
        mine.label = try @import("../users/label.zig").parse("Account <one> & 'two' ...");
        mine.total_sp = 100_000_000;
        mine.unallocated_sp = 1_000_000;
        mine.wallet_cents = 1_000_000_000_00;
        testName(&mine.corporation, &mine.corporation_id, 98_000_001);
        testName(&mine.alliance, &mine.alliance_id, 99_000_001);
        testName(&mine.training, &mine.training_id, 3300);
        testName(&mine.system, &mine.system_id, 30_000_142);
        testName(&mine.station, &mine.station_id, 60_003_760);
        testName(&mine.ship_type, &mine.ship_type_id, 587);
        mine.training_ends = 1_800_000_000;
        mine.queue_ends = 1_800_000_000;
        @memcpy(mine.ship_name[0..20], "A ship with a name!!");
        mine.ship_name_len = 20;
    }
    const view: View = .{ .now = 1_800_000_000, .busy = true, .held = &static.held };
    // The buffer the login writes the page into.
    const page = renderList(static.buffer[0..page_buffer_size], job, &view);
    try testing.expect(std.mem.endsWith(u8, page, "Characters: 256. Skill points: 25,600,000,000, and unallocated: 256,000,000. Wallets: 256,000,000,000.00 ISK.</p>\n</body>\n</html>\n"));
    try testing.expect(std.mem.find(u8, page, "http-equiv=\"refresh\" content=\"5\"") != null);
    try testing.expectEqual(@as(usize, rows_max), std.mem.count(u8, page, "<a href=\"/my-characters/9"));
    // Five per row: docked at a station, the place names the station alone.
    try testing.expectEqual(@as(usize, rows_max * 5), std.mem.count(u8, page, "O&#39;Neil&#39;s &amp; Sons &lt;Mining&gt;"));
    // A buffer too small for it gets the short page, never a cut one.
    const short = renderList(static.buffer[0..4096], job, &view);
    try testing.expect(std.mem.find(u8, short, "more to show than it can hold") != null);
}

test "my characters page: the detail page lists skills by name, then those not named yet" {
    const job = &static.job;
    job.init(7, 5);
    job.done = true;
    job.ticked = true;
    job.count = 1;
    testMine(&job.rows[0], 5, "Ann", 1_800_000_000 - 60);
    job.skills_len = 3;
    job.skills[0] = .{ .id = 9, .name = .{}, .trained = 1, .active = 1, .points = 10 };
    job.skills[1] = .{ .id = 8, .name = .{ .len = 7, .bytes = undefined }, .trained = 5, .active = 4, .points = 256_000 };
    @memcpy(job.skills[1].name.bytes[0..7], "Gunnery");
    job.skills[2] = .{ .id = 7, .name = .{ .len = 6, .bytes = undefined }, .trained = 3, .active = 3, .points = 8_000 };
    @memcpy(job.skills[2].name.bytes[0..6], "Archer");
    const page = renderDetail(&static.buffer, job, 1_800_000_000, false, false);
    const archer = std.mem.find(u8, page, "Archer").?;
    const gunnery = std.mem.find(u8, page, "Gunnery").?;
    const unnamed = std.mem.find(u8, page, "ID 9").?;
    try testing.expect(archer < gunnery and gunnery < unnamed);
    try testing.expect(std.mem.find(u8, page, "256,000") != null);
    try testing.expect(std.mem.find(u8, page, "Read 1 min ago") != null);
}

test "my characters page: a structure shows the name a character of the person was given, or none" {
    const place = struct {
        var mine: Mine = undefined;
        var buffer: [256]u8 = undefined;
    };
    const mine = &place.mine;
    mine.system_id = 30000142;
    mine.system = .{};
    @memcpy(mine.system.bytes[0..4], "Jita");
    mine.system.len = 4;
    mine.station_id = 0;
    mine.station = .{};
    mine.in_structure = true;
    var writer: html.Writer = .init(&place.buffer);
    try writePlace(&writer, mine);
    try testing.expectEqualStrings("a player structure in Jita", writer.written());
    @memcpy(mine.station.bytes[0..8], "Fort <1>");
    mine.station.len = 8;
    writer = .init(&place.buffer);
    try writePlace(&writer, mine);
    try testing.expectEqualStrings("Fort &lt;1&gt; in Jita", writer.written());
    mine.in_structure = false;
    mine.station_id = 60003760;
    writer = .init(&place.buffer);
    try writePlace(&writer, mine);
    try testing.expectEqualStrings("Fort &lt;1&gt;", writer.written());
}

test "my characters page: industry jobs say how many run and are done, the next end, or why they are missing" {
    const place = struct {
        var mine: Mine = undefined;
        var buffer: [256]u8 = undefined;
    };
    const mine = &place.mine;
    const now: i64 = 1_800_000_000;
    testMine(mine, 1, "Ann", now - 600);
    try testing.expectEqual(Status.not_ticked, industryStatus(mine, false, now));
    mine.industry.ticked = true;
    // The token holds My characters' scopes only: Industry jobs need a grant.
    try testing.expectEqual(Status.needs_grant, industryStatus(mine, false, now));
    mine.scopes = mine.scopes.? | Part.industry_jobs.scope();
    try testing.expectEqual(Status.not_answering, industryStatus(mine, false, now));
    try testing.expectEqual(Status.not_read_yet, industryStatus(mine, true, now));
    // Due, as never read: the page asks for a read though every other part is fresh.
    testMine(mine, 1, "Ann", now - 30);
    mine.scopes = mine.scopes.? | Part.industry_jobs.scope();
    mine.industry.ticked = true;
    try testing.expect(anyDue(mine, true, now));
    mine.industry.stored = .{ .read_at = now - 30, .expires_at = now + 270 };
    try testing.expect(!anyDue(mine, true, now));
    try testing.expectEqual(Status{ .age = 30 }, industryStatus(mine, false, now));
    mine.industry.stored.refused = true;
    try testing.expectEqual(Status.refused, industryStatus(mine, false, now));
    var writer: html.Writer = .init(&place.buffer);
    try writeIndustry(&writer, mine, null);
    try testing.expectEqualStrings("no jobs", writer.written());
    mine.industry.done = 1;
    writer = .init(&place.buffer);
    try writeIndustry(&writer, mine, null);
    try testing.expectEqualStrings("1 done", writer.written());
    mine.industry.running = 2;
    mine.industry.next = 1_800_003_600;
    writer = .init(&place.buffer);
    try writeIndustry(&writer, mine, null);
    try testing.expectEqualStrings("2 running, 1 done, next at 2027-01-15 09:00", writer.written());
    mine.industry.done = 0;
    writer = .init(&place.buffer);
    try writeIndustry(&writer, mine, null);
    try testing.expectEqualStrings("2 running, next at 2027-01-15 09:00", writer.written());
}

test "my characters: the longest ISK and age fit their buffers" {
    var out: [64]u8 = undefined;
    try testing.expectEqualStrings("-1,234.05 ISK", isk(&out, -123_405));
    // The most `grouped` takes: 30 digits of whole ISK.
    const most = isk(&out, -(std.math.pow(i128, 10, 32) - 1));
    try testing.expectEqual(@as(usize, 1 + 30 + 9 + ".99 ISK".len), most.len);
    var age: [32]u8 = undefined;
    try testing.expectEqualStrings("106751991167300 days ago", ageText(&age, std.math.maxInt(i64)));
}

test "my characters: unallocated skill points stand beside the total, and none says nothing" {
    var mine: Mine = undefined;
    testMine(&mine, 90000001, "Ann", 1_800_000_000);
    mine.total_sp = 5_000_000;
    var buffer: [256]u8 = undefined;
    var writer: html.Writer = .init(&buffer);
    try writeSp(&writer, &mine);
    try testing.expectEqualStrings("5,000,000", writer.written());
    mine.unallocated_sp = 250_000;
    writer = .init(&buffer);
    try writeSp(&writer, &mine);
    try testing.expectEqualStrings("5,000,000 (250,000 unallocated)", writer.written());
}
