//! The availability overview (roadmap core 64): how many members play in each hour of the
//! coming week, and who, for leadership.
//!
//! Job:
//!   Lay out the week from today as a grid of 7 days by 24 hours in the zone the page
//!   shows (EVE time, UTC, or the viewer's own timezone), each hour by its first UTC
//!   second, then read every member's timezone and availability and count, for each hour,
//!   the members who play at any moment of it. An hour the page's clocks skip has no cell;
//!   an hour they repeat is its first pass. A member's local time comes from their zone's
//!   offset at the hour's start, so their windows keep their local hours across their own
//!   clock changes. Members who saved no timezone or no times are counted apart as
//!   unknown. A member on leave isn't counted in the hours their leave touches. For one chosen hour the job also keeps the names of the mains who play
//!   then, at most `names_max` of them, and counts the rest. Members with no main
//!   (every character removed) aren't counted.
//!
//! Inputs:
//!   The page's zone, the moment of the request and the chosen hour; the backend's
//!   answers, one message at a time. Rows read back are untrusted: each column is parsed
//!   with a named error.
//!
//! Outputs:
//!   `counts`, `unknown` and the chosen hour's names once the job ends well; on any failure
//!   `failure` (and `sqlstate` for a refused statement) says why. `render` writes the page.
//!
//! Like the users jobs (src/users/list.zig), the job is a driver `Exchange` whose context
//! is this struct: it must stay where it is until the driver hands back its end.
//!
//! Limits (src/constants.zig): users_max, admin_availability_names_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("../users/root.zig");
const account = @import("../users/account.zig");
const leave = @import("../users/leave.zig");
const tz = @import("../tz/root.zig");
const html = @import("../html/root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");

pub const days: u8 = 7;
pub const hours: u8 = 24;
/// Cells in the grid, by day then hour: cell `day * hours + hour`.
pub const cells: u8 = days * hours;
pub const names_max: u32 = constants.admin_availability_names_max;
const seconds_per_hour: i64 = 3600;
const seconds_per_day = tz.civil.seconds_per_day;
const minutes_per_day: i64 = account.minutes_per_day;

comptime {
    assert(days == account.days_per_week);
    assert(names_max > 0 and names_max <= constants.users_max);
}

/// Every member with a main, ordered by timezone so that members of one zone come
/// together: their timezone, their availability and their main's name.
pub const ListAvailability = query.Statement(
    "SELECT u.timezone, u.availability, c.name, extract(epoch FROM u.leave_start)::int8, extract(epoch FROM u.leave_end)::int8 FROM users u " ++
        "JOIN characters c ON c.user_id = u.id AND c.character_id = u.main_character_id " ++
        "ORDER BY u.timezone NULLS LAST, u.id",
    &.{},
    &.{ .text, .text, .text, .int8, .int8 },
);

pub const Error = users.Error || account.Error || query.Error || tz.LoadError || tz.convert.Error || error{
    /// More rows than the users the app allows.
    RowsTooMany,
    /// A leave with one end, or that ends before it starts.
    LeaveInvalid,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

/// The grid's hours: the local day of its first column, today in the page's zone, and
/// each cell's first UTC second, or null for an hour the clocks skip.
pub const Week = struct {
    first_day: i64,
    starts: [cells]?i64,
};

/// The week from today in `zone` at UTC second `now`.
pub fn weekFrom(zone: *const tz.Zone, now: i64) tz.convert.Error!Week {
    assert(zone.type_count >= 1);
    assert(now >= 0);
    const local_type = try tz.convert.localType(zone, now);
    const today = @divFloor(now + local_type.utoff, seconds_per_day);
    var week: Week = .{ .first_day = today, .starts = @splat(null) };
    var previous: i64 = std.math.minInt(i64);
    for (&week.starts, 0..) |*slot, cell| {
        const day: i64 = @intCast(cell / hours);
        const hour: i64 = @intCast(cell % hours);
        const local = (today + day) * seconds_per_day + hour * seconds_per_hour;
        slot.* = switch (try tz.convert.toUtc(zone, local)) {
            .unique => |time| time,
            .repeated => |both| both.earlier,
            .skipped => null,
        };
        if (slot.*) |time| {
            // Hours run forward, each at least the shortest clock change after the last.
            assert(time > previous);
            previous = time;
        }
    }
    assert(week.starts[0] == null or week.starts[0].? <= now + seconds_per_day);
    return week;
}

/// Whether a pilot with `availability` in `zone` plays at any moment of the hour from UTC
/// second `start`, reading their local time from the zone's offset at `start`.
pub fn playsDuring(zone: *const tz.Zone, availability: *const account.Availability, start: i64) tz.convert.Error!bool {
    assert(zone.type_count >= 1);
    assert(availability.* != .unset);
    return playsFrom(availability, try localMinuteAt(zone, start));
}

/// The local minute (minutes since 1970 on the zone's clocks) at UTC second `time`.
fn localMinuteAt(zone: *const tz.Zone, time: i64) tz.convert.Error!i64 {
    assert(zone.type_count >= 1);
    const local_type = try tz.convert.localType(zone, time);
    const minute = @divFloor(time + local_type.utoff, 60);
    assert(@abs(minute * 60 - time) < seconds_per_day);
    return minute;
}

/// Whether a pilot with `availability` plays at any moment of the hour from local minute
/// `from`.
fn playsFrom(availability: *const account.Availability, from: i64) bool {
    assert(availability.* != .unset);
    const to = from + 60;
    const today = @divFloor(from, minutes_per_day);
    // A window can reach the hour from the day before (past midnight), today, or the next
    // day when the hour itself runs past midnight.
    var on = today - 1;
    while (on <= today + 1) : (on += 1) {
        const window = availability.windowOn(tz.civil.weekday(on)) orelse continue;
        const begin = on * minutes_per_day + window.start;
        const length: i64 = if (window.end > window.start)
            window.end - window.start
        else
            minutes_per_day - window.start + window.end;
        assert(length > 0 and length < minutes_per_day);
        if (begin < to and from < begin + length) return true;
    }
    assert(on == today + 2);
    return false;
}

/// A member's leave in Unix seconds, from `start` up to `end`; both 0 for none.
const Away = struct {
    start: i64 = 0,
    end: i64 = 0,

    /// Whether the leave takes any part of the hour from UTC second `hour_start`.
    fn touches(away: Away, hour_start: i64) bool {
        assert(away.start <= away.end);
        assert(hour_start >= 0);
        return away.start < hour_start + seconds_per_hour and hour_start < away.end;
    }
};

/// One main's name, kept for the chosen hour.
pub const Name = struct {
    bytes: [users.name_size_max]u8,
    len: u8,

    pub fn slice(name: *const Name) []const u8 {
        assert(name.len > 0 and name.len <= users.name_size_max);
        assert(name.bytes[0] != ' ');
        return name.bytes[0..name.len];
    }
};

pub const Job = struct {
    week: Week,
    /// The cell whose players' names the job keeps, if any.
    chosen: ?u8,
    counts: [cells]u32 = @splat(0),
    /// Members with no timezone or no times saved.
    unknown: u32 = 0,
    rows: u32 = 0,
    names: [names_max]Name = undefined,
    names_count: u32 = 0,
    /// Members playing in the chosen hour past the names kept.
    names_more: u32 = 0,
    /// The zone of the rows being read, loaded once per run of rows that share it, and
    /// each cell's first minute on its clocks, worked out once per zone.
    zone: tz.Zone = undefined,
    zone_name: account.Timezone = .{},
    local_minutes: [cells]i64 = undefined,
    query: query.Query = undefined,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    pub fn init(week: *const Week, chosen: ?u8) Job {
        assert(chosen == null or chosen.? < cells);
        assert(week.first_day > 0);
        return .{ .week = week.*, .chosen = chosen };
    }

    /// The job to submit. `self` must stay put until the driver ends it.
    pub fn exchange(self: *Job) driver.Exchange {
        assert(!self.done and self.rows == 0);
        assert(self.failure == null);
        return .{ .context = self, .start = start, .receive = receive };
    }

    /// The names kept for the chosen hour, once the job ended well, in order byte for byte:
    /// the first `names_max` of all who play then.
    pub fn chosenNames(self: *const Job) []const Name {
        assert(self.done and self.failure == null);
        assert(self.names_count <= names_max);
        return self.names[0..self.names_count];
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(!self.done and self.rows == 0);
        const parameters: ListAvailability.Parameters = .{};
        self.query = query.startExtended(writer, ListAvailability, &parameters) catch |err| return self.fail(err);
        assert(self.query.state == .awaiting_parse);
        assert(writer.written().len > 0);
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(!self.done and self.failure == null);
        assert(self.query.state != .done); // The driver hands nothing on after the end.
        _ = writer; // One statement: nothing more to send.
        const step = self.query.receive(frame) catch |err| return self.fail(err);
        switch (step) {
            .pending => return .pending,
            .row => |row| {
                var fields = row;
                self.takeRow(&fields) catch |err| return self.fail(err);
                return .pending;
            },
            .done => |outcome| {
                self.done = true;
                if (outcome.sqlstate) |sqlstate| {
                    // The statement ended in the protocol: the connection stays usable.
                    self.sqlstate = sqlstate;
                    self.failure = error.QueryRefused;
                }
                return .{ .done = outcome.status };
            },
        }
    }

    /// One member: counted as unknown, or in every hour they play.
    fn takeRow(self: *Job, fields: *query.Row) Error!void {
        assert(!self.done);
        assert(self.rows <= constants.users_max);
        if (self.rows == constants.users_max) return error.RowsTooMany;
        self.rows += 1;
        const timezone = try account.decodeTimezone(try fields.field());
        const availability = try account.decodeAvailability(try fields.field());
        const name = try users.decodeName(try fields.field());
        const start_field = try fields.field();
        const read = leave.decodeStored(start_field, try fields.field(), null) catch return error.LeaveInvalid;
        const away: Away = if (read) |held| .{ .start = held.start, .end = held.end } else .{};
        if (timezone.len == 0 or availability == .unset) {
            self.unknown += 1;
            return;
        }
        try self.useZone(&timezone);
        for (self.week.starts, 0..) |slot, cell| {
            const hour_start = slot orelse continue;
            if (away.touches(hour_start)) continue;
            if (!playsFrom(&availability, self.local_minutes[cell])) continue;
            self.counts[cell] += 1;
            if (self.chosen != null and self.chosen.? == cell) self.keepName(name);
        }
        assert(self.unknown <= self.rows);
    }

    /// Loads `timezone` unless it is the zone already loaded.
    fn useZone(self: *Job, timezone: *const account.Timezone) (tz.LoadError || tz.convert.Error)!void {
        assert(timezone.len > 0);
        assert(self.zone_name.len <= account.timezone_size_max);
        if (std.mem.eql(u8, self.zone_name.slice(), timezone.slice())) return;
        self.zone_name = .{};
        try tz.load(timezone.slice(), &self.zone);
        for (self.week.starts, &self.local_minutes) |slot, *minute| {
            const hour_start = slot orelse continue;
            minute.* = try localMinuteAt(&self.zone, hour_start);
        }
        self.zone_name = timezone.*;
        assert(self.zone.type_count >= 1);
    }

    /// Keeps `name` among the first `names_max` names byte for byte, in order: past them,
    /// the last one kept or the new one is only counted.
    fn keepName(self: *Job, name: []const u8) void {
        assert(name.len > 0 and name.len <= users.name_size_max);
        assert(self.names_count <= names_max);
        var at = self.names_count;
        while (at > 0 and std.mem.order(u8, name, self.names[at - 1].slice()) == .lt) at -= 1;
        if (self.names_count == names_max) {
            self.names_more += 1;
            if (at == names_max) return;
        } else self.names_count += 1;
        // Shift the names after `at` up a place; when full, the last one falls off.
        var index = self.names_count - 1;
        while (index > at) : (index -= 1) self.names[index] = self.names[index - 1];
        @memcpy(self.names[at].bytes[0..name.len], name);
        self.names[at].len = @intCast(name.len);
        assert(at == 0 or std.mem.order(u8, self.names[at - 1].slice(), name) != .gt);
    }

    fn fail(self: *Job, err: Error) error{ExchangeFailed} {
        assert(self.failure == null);
        assert(!self.done);
        self.failure = err;
        return error.ExchangeFailed;
    }
};

/// The cell `text` names: decimal, 0 to `cells - 1`, with no sign or leading zero.
pub fn parseCell(text: []const u8) error{CellInvalid}!u8 {
    if (text.len == 0 or text.len > 3) return error.CellInvalid;
    if (text.len > 1 and text[0] == '0') return error.CellInvalid;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return error.CellInvalid;
    const cell = std.fmt.parseUnsigned(u16, text, 10) catch return error.CellInvalid;
    if (cell >= cells) return error.CellInvalid;
    // One form per cell: written back, it gives the same text.
    var again: [3]u8 = undefined;
    assert(std.mem.eql(u8, std.fmt.bufPrint(&again, "{d}", .{cell}) catch unreachable, text));
    return @intCast(cell);
}

// ---- The page ----------------------------------------------------------------------------

/// What the page shows beside the job's counts: whose zone, and the viewer's choice.
pub const Shown = struct {
    /// The viewer's timezone when the grid is in it; null for EVE time.
    zone_name: ?[]const u8,
    /// The viewer asked for their own timezone but has none saved.
    zone_missing: bool,
};

const page_start = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Availability overview - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.admin_nav ++
    \\<h1>Availability overview</h1>
    \\<p>How many members play in each hour of the coming week. Open an hour to see who.
    \\Members on leave then are left out.</p>
    \\
);
const shown_eve = html.markup(
    \\<p>Times are EVE time (UTC). <a href="/admin/availability?in=local">Show your timezone</a></p>
    \\
);
const shown_missing = html.markup(
    \\<p>You have no timezone saved on <a href="/account">your account page</a>, so times are EVE time (UTC).</p>
    \\
);
const shown_local_start = html.markup("<p>Times are in your timezone, ");
const shown_local_end = html.markup(
    \\. <a href="/admin/availability">Show EVE time</a></p>
    \\
);
const unknown_start = html.markup("<p>Saved no timezone or times, so not counted: ");
const paragraph_end = html.markup("</p>\n");
const grid_start = html.markup("<table>\n<tr><th>Hour</th>");
const head_start = html.markup("<th>");
const head_end = html.markup("</th>");
const grid_row_start = html.markup("</tr>\n<tr><th>");
const link_end = html.markup("</a>");
const cell_end = html.markup("</td>");
const cell_skipped = html.markup("<td>-</td>");
const grid_end = html.markup("</tr>\n</table>\n");
const names_start = html.markup("<h2>");
const names_title_end = html.markup("</h2>\n");
const names_none = html.markup("<p>Nobody plays in this hour.</p>\n");
const names_skipped = html.markup("<p>This hour doesn't happen: the clocks skip it.</p>\n");
const names_list_start = html.markup("<ul>\n");
const name_start = html.markup("<li>");
const name_end = html.markup("</li>\n");
const names_list_end = html.markup("</ul>\n");
const page_end = html.markup(
    \\<p><a href="/admin/">Admin</a></p>
    \\</body>
    \\</html>
    \\
);

/// Bytes of "Tue 12-22".
const day_size: u32 = 9;
/// Bytes of a cell's start and link at their longest.
const cell_link_size_max: u32 = "<td><a href=\"/admin/availability?cell=167&amp;in=local\">".len;
/// Bytes of a count or a short line of numbers at their longest.
const number_size_max: u32 = 48;
/// Bytes of the chosen hour's title, "Tue 2026-12-22 14:00".
const title_size: u32 = 20;

const cell_size_max: u32 = cell_link_size_max + number_size_max + link_end.trusted_bytes.len +
    cell_end.trusted_bytes.len;

/// The longest page: its fixed parts, every cell at its longest, and every name escaped.
pub const page_size_max: u32 = page_start.trusted_bytes.len + shown_missing.trusted_bytes.len +
    shown_local_start.trusted_bytes.len + account.timezone_size_max + shown_local_end.trusted_bytes.len +
    shown_eve.trusted_bytes.len + unknown_start.trusted_bytes.len + number_size_max + paragraph_end.trusted_bytes.len +
    grid_start.trusted_bytes.len + days * (head_start.trusted_bytes.len + day_size + head_end.trusted_bytes.len) +
    hours * (grid_row_start.trusted_bytes.len + 5 + head_end.trusted_bytes.len) + @as(u32, cells) * cell_size_max +
    grid_end.trusted_bytes.len + names_start.trusted_bytes.len + title_size + names_title_end.trusted_bytes.len +
    names_skipped.trusted_bytes.len + names_list_start.trusted_bytes.len +
    names_max * (name_start.trusted_bytes.len + users.name_size_max * html.render.escape_expansion_max + name_end.trusted_bytes.len) +
    names_list_end.trusted_bytes.len + paragraph_end.trusted_bytes.len + number_size_max + paragraph_end.trusted_bytes.len +
    page_end.trusted_bytes.len;

/// Writes the page into `buffer` from the job's counts and names.
pub fn render(buffer: []u8, job: *Job, shown: Shown) html.render.Error![]const u8 {
    assert(buffer.len > 0);
    assert(job.done and job.failure == null);
    assert(!(shown.zone_missing and shown.zone_name != null));
    var writer: html.Writer = .init(buffer);
    try writer.raw(page_start);
    if (shown.zone_name) |name| {
        try writer.raw(shown_local_start);
        try writer.text(name);
        try writer.raw(shown_local_end);
    } else if (shown.zone_missing) try writer.raw(shown_missing) else try writer.raw(shown_eve);
    var text: [number_size_max]u8 = undefined;
    try writer.raw(unknown_start);
    try writer.text(std.fmt.bufPrint(&text, "{d}.", .{job.unknown}) catch unreachable);
    try writer.raw(paragraph_end);
    try renderGrid(&writer, job, shown.zone_name != null);
    if (job.chosen) |cell| try renderNames(&writer, job, cell);
    try writer.raw(page_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    assert(written.len <= page_size_max);
    return written;
}

/// The grid: a row per hour, a column per day, each hour's count linking to its names.
fn renderGrid(writer: *html.Writer, job: *const Job, local: bool) html.render.Error!void {
    assert(writer.context == .text);
    assert(job.week.first_day > 0);
    try writer.raw(grid_start);
    var text: [number_size_max]u8 = undefined;
    for (0..days) |day| {
        const local_day = job.week.first_day + @as(i64, @intCast(day));
        const date = tz.civil.civilFromDays(local_day);
        try writer.raw(head_start);
        try writer.text(std.fmt.bufPrint(&text, "{s} {d:0>2}-{d:0>2}", .{ weekday_names[tz.civil.weekday(local_day)], date.month, date.day }) catch unreachable);
        try writer.raw(head_end);
    }
    inline for (0..hours) |hour| {
        try writer.raw(grid_row_start);
        try writer.text(std.fmt.bufPrint(&text, "{d:0>2}:00", .{hour}) catch unreachable);
        try writer.raw(head_end);
        inline for (0..days) |day| try renderCell(writer, job, day * hours + hour, local);
    }
    try writer.raw(grid_end);
}

/// One hour's count, linking to its names. The links are the code's own, made when it
/// compiles, so they go out as trusted markup.
fn renderCell(writer: *html.Writer, job: *const Job, comptime cell: u8, local: bool) html.render.Error!void {
    comptime assert(cell < cells);
    assert(writer.context == .text);
    if (job.week.starts[cell] == null) return writer.raw(cell_skipped);
    const href = std.fmt.comptimePrint("<td><a href=\"/admin/availability?cell={d}", .{cell});
    if (local) try writer.raw(comptime html.markup(href ++ "&amp;in=local\">")) else try writer.raw(comptime html.markup(href ++ "\">"));
    var text: [number_size_max]u8 = undefined;
    try writer.text(std.fmt.bufPrint(&text, "{d}", .{job.counts[cell]}) catch unreachable);
    try writer.raw(link_end);
    try writer.raw(cell_end);
}

/// The chosen hour's title and the names of those who play in it.
fn renderNames(writer: *html.Writer, job: *Job, cell: u8) html.render.Error!void {
    assert(cell < cells);
    assert(writer.context == .text);
    var text: [number_size_max]u8 = undefined;
    const local_day = job.week.first_day + @as(i64, cell / hours);
    const date = tz.civil.civilFromDays(local_day);
    try writer.raw(names_start);
    try writer.text(std.fmt.bufPrint(&text, "{s} {d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:00", .{
        weekday_names[tz.civil.weekday(local_day)], @as(u32, @intCast(date.year)), date.month, date.day, cell % hours,
    }) catch unreachable);
    try writer.raw(names_title_end);
    if (job.week.starts[cell] == null) return writer.raw(names_skipped);
    const names = job.chosenNames();
    if (names.len == 0) return writer.raw(names_none);
    try writer.raw(names_list_start);
    for (names) |*name| {
        try writer.raw(name_start);
        try writer.text(name.slice());
        try writer.raw(name_end);
    }
    try writer.raw(names_list_end);
    if (job.names_more > 0) {
        try writer.raw(html.markup("<p>"));
        try writer.text(std.fmt.bufPrint(&text, "And {d} more.", .{job.names_more}) catch unreachable);
        try writer.raw(paragraph_end);
    }
}

const weekday_names = [7][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };

comptime {
    assert(std.fmt.count("{d}", .{constants.users_max}) + 8 <= number_size_max);
    assert(std.fmt.count("And {d} more.", .{constants.users_max}) <= number_size_max);
    assert(std.fmt.count("Tue {d:0>2}-{d:0>2}", .{ 12, 31 }) == day_size);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn testZone(name: []const u8) tz.Zone {
    var zone: tz.Zone = undefined;
    tz.load(name, &zone) catch unreachable;
    return zone;
}

fn everyDay(start_minute: u16, end_minute: u16) account.Availability {
    return .{ .every_day = account.Window.init(start_minute, end_minute) catch unreachable };
}

/// UTC second of a civil date and hour, for tests.
fn utc(year: i32, month: u8, day: u8, hour: i64) i64 {
    return tz.civil.daysFromCivil(.{ .year = year, .month = month, .day = day }) * seconds_per_day + hour * seconds_per_hour;
}

test "availability: in EVE time each cell is an hour from today's midnight UTC" {
    const zone = testZone("UTC");
    const now = utc(2026, 12, 22, 15) + 1234;
    const week = try weekFrom(&zone, now);
    try testing.expectEqual(utc(2026, 12, 22, 0), week.starts[0].?);
    try testing.expectEqual(utc(2026, 12, 28, 23), week.starts[cells - 1].?);
    for (week.starts) |slot| try testing.expect(slot != null);
}

test "availability: a day the page's clocks go forward has no cell for the skipped hour" {
    // London goes from 01:00 GMT to 02:00 BST on 2027-03-28.
    const zone = testZone("Europe/London");
    const week = try weekFrom(&zone, utc(2027, 3, 27, 12));
    try testing.expectEqual(utc(2027, 3, 27, 0), week.starts[0].?);
    try testing.expectEqual(@as(?i64, null), week.starts[hours + 1]);
    try testing.expectEqual(utc(2027, 3, 28, 0), week.starts[hours].?);
    try testing.expectEqual(utc(2027, 3, 28, 1), week.starts[hours + 2].?); // 02:00 BST
    try testing.expectEqual(utc(2027, 3, 28, 23), week.starts[2 * hours].?); // Monday 00:00 BST
    // The night the clocks go back, 01:00 happens twice: the cell is its first pass.
    const autumn = try weekFrom(&zone, utc(2027, 10, 31, 0) + 1);
    try testing.expectEqual(utc(2027, 10, 31, 0), autumn.starts[1].?);
    try testing.expectEqual(utc(2027, 10, 31, 2), autumn.starts[2].?);
}

test "availability: a pilot's evening keeps its local hours in EVE time across their clock change" {
    // New York leaves EST for EDT on 2027-03-14 at 02:00 local.
    const zone = testZone("America/New_York");
    const evening = everyDay(20 * 60, 22 * 60);
    // Before: 20:00 to 22:00 EST is 01:00 to 03:00 UTC the next day.
    try testing.expect(try playsDuring(&zone, &evening, utc(2027, 3, 13, 1)));
    try testing.expect(try playsDuring(&zone, &evening, utc(2027, 3, 13, 2)));
    try testing.expect(!try playsDuring(&zone, &evening, utc(2027, 3, 13, 3)));
    try testing.expect(!try playsDuring(&zone, &evening, utc(2027, 3, 13, 0)));
    // After: 20:00 to 22:00 EDT is 00:00 to 02:00 UTC.
    try testing.expect(try playsDuring(&zone, &evening, utc(2027, 3, 16, 0)));
    try testing.expect(try playsDuring(&zone, &evening, utc(2027, 3, 16, 1)));
    try testing.expect(!try playsDuring(&zone, &evening, utc(2027, 3, 16, 2)));
    try testing.expect(!try playsDuring(&zone, &evening, utc(2026, 3, 15, 23)));
}

test "availability: an hour counts a window that touches any part of it" {
    const zone = testZone("UTC");
    const hour = utc(2026, 12, 22, 20);
    // Starting or ending inside the hour, or running past midnight into it.
    for ([_][2]u16{ .{ 20 * 60 + 45, 21 * 60 }, .{ 19 * 60, 20 * 60 + 1 }, .{ 20 * 60 + 5, 20 * 60 + 10 } }) |window| {
        try testing.expect(try playsDuring(&zone, &everyDay(window[0], window[1]), hour));
    }
    // Ending as the hour starts, or starting as it ends: not in it.
    try testing.expect(!try playsDuring(&zone, &everyDay(19 * 60, 20 * 60), hour));
    try testing.expect(!try playsDuring(&zone, &everyDay(21 * 60, 23 * 60), hour));
    const overnight = everyDay(23 * 60, 2 * 60);
    try testing.expect(try playsDuring(&zone, &overnight, utc(2026, 12, 23, 1)));
    try testing.expect(!try playsDuring(&zone, &overnight, utc(2026, 12, 23, 2)));
    // A day off: Tuesday the 22nd has no window, so the window Monday night ends at 02:00.
    var days_off: [days]?account.Window = @splat(account.Window.init(23 * 60, 2 * 60) catch unreachable);
    days_off[2] = null;
    const week: account.Availability = .{ .per_weekday = days_off };
    try testing.expect(try playsDuring(&zone, &week, utc(2026, 12, 22, 1)));
    try testing.expect(!try playsDuring(&zone, &week, utc(2026, 12, 22, 23)));
}

test "availability: playing at an hour's start means playing in it" {
    var prng: std.Random.DefaultPrng = .init(0x64);
    const random = prng.random();
    const zone = testZone("Europe/Berlin");
    var trial: u32 = 0;
    while (trial < 2000) : (trial += 1) {
        const window_start = random.uintLessThan(u16, account.minutes_per_day);
        var window_end = random.uintLessThan(u16, account.minutes_per_day);
        if (window_end == window_start) window_end = (window_start + 1) % account.minutes_per_day;
        const availability = everyDay(window_start, window_end);
        const hour = utc(2026, 6, 1, 0) + @as(i64, random.uintLessThan(u16, 24 * 60)) * seconds_per_hour;
        if (try account.playingAt(&zone, &availability, hour)) try testing.expect(try playsDuring(&zone, &availability, hour));
    }
}

test "availability: a cell is parsed with a named error" {
    try testing.expectEqual(@as(u8, 0), try parseCell("0"));
    try testing.expectEqual(@as(u8, 167), try parseCell("167"));
    for ([_][]const u8{ "", "168", "07", "-1", "+1", "1a", "1000", " 1" }) |text| {
        try testing.expectError(error.CellInvalid, parseCell(text));
    }
}

fn testJob(zone_name: []const u8, now: i64, chosen: ?u8) Job {
    const zone = testZone(zone_name);
    const week = weekFrom(&zone, now) catch unreachable;
    return .init(&week, chosen);
}

/// Feeds one member's row to `job` as Postgres would send it.
fn feed(job: *Job, timezone: ?[]const u8, availability: ?[]const u8, name: []const u8) Error!void {
    return feedLeave(job, timezone, availability, name, .{ null, null });
}

/// The same for a member with a leave, its ends as Postgres sends them.
fn feedLeave(job: *Job, timezone: ?[]const u8, availability: ?[]const u8, name: []const u8, ends: [2]?[]const u8) Error!void {
    var bytes: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    writer.writeInt(i16, 5, .big) catch unreachable;
    for ([_]?[]const u8{ timezone, availability, name, ends[0], ends[1] }) |field| {
        if (field) |value| {
            writer.writeInt(i32, @intCast(value.len), .big) catch unreachable;
            writer.writeAll(value) catch unreachable;
        } else writer.writeInt(i32, -1, .big) catch unreachable;
    }
    var row: query.Row = .{ .reader = .init(writer.buffered()), .columns = 5 };
    _ = try row.reader.int16();
    return job.takeRow(&row);
}

test "availability: the job counts each hour's players, the unknown apart, and names the chosen hour" {
    // Tuesday 2026-12-22, EVE time; cell 20 is Tuesday 20:00.
    var job = testJob("UTC", utc(2026, 12, 22, 12), 20);
    try feed(&job, "UTC", "d 1930-2100", "Cee");
    try feed(&job, "Europe/Berlin", "d 2100-2300", "Ann");
    try feed(&job, "Europe/Berlin", null, "Bob");
    try feed(&job, null, "d 1000-1100", "Dee");
    try feed(&job, null, null, "Eve");
    try testing.expectEqual(@as(u32, 3), job.unknown);
    try testing.expectEqual(@as(u32, 1), job.counts[19]); // Cee from 19:30; Ann starts at 20:00 UTC.
    try testing.expectEqual(@as(u32, 2), job.counts[20]);
    try testing.expectEqual(@as(u32, 1), job.counts[21]);
    try testing.expectEqual(@as(u32, 0), job.counts[22]);
    job.done = true;
    const names = job.chosenNames();
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("Ann", names[0].slice());
    try testing.expectEqualStrings("Cee", names[1].slice());
    // Rows the app would refuse are named errors.
    var full = testJob("UTC", utc(2026, 12, 22, 12), null);
    full.rows = constants.users_max;
    try testing.expectError(error.RowsTooMany, feed(&full, "UTC", "d 2000-2100", "Ann"));
    var bad = testJob("UTC", utc(2026, 12, 22, 12), null);
    try testing.expectError(error.AvailabilityInvalid, feed(&bad, "UTC", "d 2100-2100", "Ann"));
    try testing.expectError(error.TimezoneInvalid, feed(&bad, "Bad Zone", "d 2000-2100", "Ann"));
    try testing.expectError(error.NameInvalid, feed(&bad, "UTC", "d 2000-2100", ""));
}

test "availability: a member on leave isn't counted in the hours it touches, and a broken leave is a named error" {
    const now = utc(2026, 12, 22, 12);
    var job = testJob("UTC", now, hours + 20);
    // Away Wednesday 2026-12-23 from 00:00 up to Thursday 00:00.
    const from: []const u8 = &std.mem.toBytes(std.mem.nativeToBig(i64, utc(2026, 12, 23, 0)));
    const to: []const u8 = &std.mem.toBytes(std.mem.nativeToBig(i64, utc(2026, 12, 24, 0)));
    try feedLeave(&job, "UTC", "d 2000-0100", "Ann", .{ from, to });
    try testing.expectEqual(@as(u32, 1), job.counts[23]); // Tuesday 23:00, the last hour before.
    for (job.counts[hours .. 2 * hours]) |count| try testing.expectEqual(@as(u32, 0), count);
    try testing.expectEqual(@as(u32, 1), job.counts[2 * hours]); // Thursday 00:00, back.
    try testing.expectEqual(@as(u32, 0), job.names_count);
    try testing.expectEqual(@as(u32, 0), job.unknown);
    for ([_][2]?[]const u8{ .{ from, null }, .{ null, to }, .{ to, from }, .{ "x", to } }) |ends| {
        var bad = testJob("UTC", now, null);
        try testing.expectError(error.LeaveInvalid, feedLeave(&bad, "UTC", "d 2000-2100", "Ann", ends));
    }
}

test "availability: the chosen hour keeps at most its names and counts the rest" {
    var job = testJob("UTC", utc(2026, 12, 22, 12), 0);
    var index: u32 = 0;
    while (index < names_max + 3) : (index += 1) {
        var name: [8]u8 = undefined;
        try feed(&job, "UTC", "d 0000-0100", std.fmt.bufPrint(&name, "P{d}", .{index}) catch unreachable);
    }
    try testing.expectEqual(names_max + 3, job.counts[0]);
    try testing.expectEqual(names_max, job.names_count);
    try testing.expectEqual(@as(u32, 3), job.names_more);
    // A name that sorts first still makes the list, whenever it comes; the last falls off.
    try feed(&job, "UTC", "d 0000-0100", "A");
    try feed(&job, "UTC", "d 0000-0100", "Zed");
    job.done = true;
    const names = job.chosenNames();
    try testing.expectEqualStrings("A", names[0].slice());
    try testing.expectEqualStrings("P0", names[1].slice());
    for (names[1..], names[0 .. names.len - 1]) |after, before| try testing.expect(std.mem.order(u8, before.slice(), after.slice()) == .lt);
    try testing.expectEqual(@as(u32, 5), job.names_more);
}

test "availability: the page shows the grid, its zone, and the chosen hour" {
    var job = testJob("Europe/London", utc(2027, 3, 27, 12), hours + 2);
    try feed(&job, "Europe/London", "d 0200-0300", "Ann <A>");
    job.done = true;
    var buffer: [page_size_max]u8 = undefined;
    const page = try render(&buffer, &job, .{ .zone_name = "Europe/London", .zone_missing = false });
    try testing.expect(std.mem.find(u8, page, "<th>Sat 03-27</th><th>Sun 03-28</th>") != null);
    try testing.expect(std.mem.find(u8, page, "Times are in your timezone, Europe/London.") != null);
    // Sunday's 01:00 is skipped; its 02:00 has Ann, and links keep the zone.
    try testing.expect(std.mem.find(u8, page, "<tr><th>01:00</th><td><a href=\"/admin/availability?cell=1&amp;in=local\">0</a></td><td>-</td>") != null);
    try testing.expect(std.mem.find(u8, page, "<a href=\"/admin/availability?cell=26&amp;in=local\">1</a>") != null);
    try testing.expect(std.mem.find(u8, page, "<h2>Sun 2027-03-28 02:00</h2>\n<ul>\n<li>Ann &lt;A&gt;</li>\n</ul>\n") != null);
    var eve = testJob("UTC", utc(2026, 12, 22, 12), 5);
    eve.done = true;
    const plain = try render(&buffer, &eve, .{ .zone_name = null, .zone_missing = true });
    try testing.expect(std.mem.find(u8, plain, "so times are EVE time (UTC).") != null);
    try testing.expect(std.mem.find(u8, plain, "?cell=5\">0</a>") != null);
    try testing.expect(std.mem.find(u8, plain, "<p>Nobody plays in this hour.</p>") != null);
    // An hour the clocks skip has no names to open.
    var spring = testJob("Europe/London", utc(2027, 3, 27, 12), hours + 1);
    spring.done = true;
    const skipped = try render(&buffer, &spring, .{ .zone_name = "Europe/London", .zone_missing = false });
    try testing.expect(std.mem.find(u8, skipped, "<h2>Sun 2027-03-28 01:00</h2>\n<p>This hour doesn't happen: the clocks skip it.</p>\n") != null);
}

test "availability: the longest page fits its bound" {
    var job = testJob("UTC", utc(2026, 12, 22, 12), 0);
    job.counts = @splat(constants.users_max);
    job.unknown = constants.users_max;
    const name: [users.name_size_max]u8 = @splat('"');
    for (&job.names) |*kept| {
        kept.bytes = name;
        kept.len = users.name_size_max;
    }
    job.names_count = names_max;
    job.names_more = constants.users_max;
    job.done = true;
    var buffer: [page_size_max]u8 = undefined;
    const page = try render(&buffer, &job, .{ .zone_name = "America/Argentina/ComodRivadavia", .zone_missing = false });
    try testing.expect(page.len <= page_size_max);
}
