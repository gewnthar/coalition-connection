//! The do-not-kick list (roadmap core 64): who is on leave now or soon, for leadership.
//!
//! Job:
//!   Read every member whose leave of absence runs now or starts within `days_ahead` days,
//!   soonest back first, and write the page that lists them: each one's main, how many
//!   characters they have, when the leave starts and ends in EVE time, and its note. A
//!   leave runs until, but not at, its end (users/leave.zig), so one that ended a second
//!   ago is gone. Members with no main (every character removed) have nobody to name and
//!   aren't listed. The page shows at most `rows_max` of them and says how many more
//!   there are.
//!
//! Inputs:
//!   The moment of the request, UTC seconds; the backend's answers, one message at a time.
//!   Rows read back are untrusted: each column is parsed with a named error, and a leave
//!   the app would refuse fails the job rather than show something it can't vouch for.
//!
//! Outputs:
//!   `rows[0..count]` and `total` once the job ends well; on any failure `failure` (and
//!   `sqlstate` for a refused statement) says why. `render` writes the page.
//!
//! Like the users jobs (src/users/list.zig), the job is a driver `Exchange` whose context
//! is this struct: it must stay where it is until the driver hands back its end.
//!
//! Limits (src/constants.zig): admin_leave_days_ahead, admin_leave_rows_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("../users/root.zig");
const leave = @import("../users/leave.zig");
const tz = @import("../tz/root.zig");
const html = @import("../html/root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");

pub const days_ahead: u32 = constants.admin_leave_days_ahead;
pub const rows_max: u32 = constants.admin_leave_rows_max;
const seconds_per_day = tz.civil.seconds_per_day;

comptime {
    assert(days_ahead > 0 and days_ahead <= leave.days_max);
    // The count and every index fit their types.
    assert(rows_max > 0 and rows_max <= std.math.maxInt(u16));
}

/// Migration 20's second half: `ListLeaves` reads only the people with a leave, through an
/// index on its end, not every person.
pub const leave_index_sql = "CREATE INDEX users_leave_end ON users (leave_end) WHERE leave_end IS NOT NULL";

/// The members on leave at `$1` (UTC seconds) or starting within `days_ahead` days of it,
/// soonest back first, then by name byte for byte and by user: the main's name, the member's characters,
/// the leave's start and end as int8 seconds, its note, and how many match in all. The
/// window function counts before the LIMIT cuts the rows. The window is in seconds, not
/// calendar days, so the session's timezone can't stretch it across a clock change.
pub const ListLeaves = query.Statement(std.fmt.comptimePrint(
    "SELECT c.name, (SELECT count(*) FROM characters a WHERE a.user_id = u.id), " ++
        "extract(epoch FROM u.leave_start)::int8, extract(epoch FROM u.leave_end)::int8, " ++
        "u.leave_note, count(*) OVER () FROM users u " ++
        "JOIN characters c ON c.user_id = u.id AND c.character_id = u.main_character_id " ++
        "WHERE u.leave_end > to_timestamp($1) AND u.leave_start <= to_timestamp($1 + {d}) " ++
        "ORDER BY u.leave_end, c.name COLLATE \"C\", u.id LIMIT {d}",
    .{ days_ahead * seconds_per_day, rows_max },
), &.{.int8}, &.{ .text, .int8, .int8, .int8, .text, .int8 });

pub const Error = users.Error || query.Error || error{
    /// A character count read back that is null, not an int8, or outside 1 to the most one
    /// member may have.
    CountInvalid,
    /// A total read back that is null, not an int8, below the rows sent or above the users
    /// the app allows.
    TotalInvalid,
    /// A leave read back that the app refuses, or one that doesn't belong on the list.
    LeaveInvalid,
    /// More rows than the statement's LIMIT.
    RowsTooMany,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

/// One member on the list.
pub const Row = struct {
    name: [users.name_size_max]u8,
    name_len: u8,
    characters: u16,
    leave: leave.Leave,

    pub fn nameSlice(row: *const Row) []const u8 {
        assert(row.name_len > 0 and row.name_len <= users.name_size_max);
        assert(row.characters > 0);
        return row.name[0..row.name_len];
    }
};

pub const Job = struct {
    now: i64,
    query: query.Query = undefined,
    rows: [rows_max]Row = undefined,
    count: u32 = 0,
    /// Members on the list in all, `count` of them read.
    total: u32 = 0,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    pub fn init(now: i64) Job {
        assert(now > 0);
        assert(now <= leave.time_max);
        return .{ .now = now };
    }

    /// The job to submit. `self` must stay put until the driver ends it.
    pub fn exchange(self: *Job) driver.Exchange {
        assert(!self.done and self.count == 0);
        assert(self.failure == null);
        return .{ .context = self, .start = start, .receive = receive };
    }

    /// The rows read, once the job ended well.
    pub fn listed(self: *const Job) []const Row {
        assert(self.done and self.failure == null);
        assert(self.count <= rows_max and self.count <= self.total);
        return self.rows[0..self.count];
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(!self.done and self.count == 0);
        const parameters: ListLeaves.Parameters = .{.{ .int8 = self.now }};
        self.query = query.startExtended(writer, ListLeaves, &parameters) catch |err| return self.fail(err);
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

    fn takeRow(self: *Job, fields: *query.Row) Error!void {
        assert(!self.done);
        assert(self.count <= rows_max);
        if (self.count == rows_max) return error.RowsTooMany;
        const name = try users.decodeName(try fields.field());
        const characters = try decodeCount(try fields.field());
        const start_field = try fields.field();
        const end_field = try fields.field();
        const read = leave.decodeStored(start_field, end_field, try fields.field()) catch return error.LeaveInvalid;
        const found = read orelse return error.LeaveInvalid;
        // The statement's own condition, checked again: a row that doesn't meet it isn't ours.
        if (found.end <= self.now or found.start > self.now + days_ahead * seconds_per_day) return error.LeaveInvalid;
        const total = try decodeTotal(try fields.field());
        if (total <= self.count or (self.count > 0 and total != self.total)) return error.TotalInvalid;
        const row = &self.rows[self.count];
        @memcpy(row.name[0..name.len], name);
        row.name_len = @intCast(name.len);
        row.characters = characters;
        row.leave = found;
        self.total = total;
        self.count += 1;
        assert(self.count <= self.total);
    }

    fn fail(self: *Job, err: Error) error{ExchangeFailed} {
        assert(self.failure == null);
        assert(!self.done);
        self.failure = err;
        return error.ExchangeFailed;
    }
};

/// A member's character count, as the subquery's int8 gives it.
fn decodeCount(field: ?[]const u8) Error!u16 {
    const bytes = field orelse return error.CountInvalid;
    const count = query.decodeInt(i64, bytes) catch return error.CountInvalid;
    if (count < 1 or count > users.characters_per_user_max) return error.CountInvalid;
    comptime assert(users.characters_per_user_max <= std.math.maxInt(u16));
    assert(count >= 1);
    return @intCast(count);
}

/// The window function's count of matching members.
fn decodeTotal(field: ?[]const u8) Error!u32 {
    const bytes = field orelse return error.TotalInvalid;
    const total = query.decodeInt(i64, bytes) catch return error.TotalInvalid;
    if (total < 1 or total > constants.users_max) return error.TotalInvalid;
    comptime assert(constants.users_max <= std.math.maxInt(u32));
    assert(total >= 1);
    return @intCast(total);
}

// ---- The page ----------------------------------------------------------------------------

const page_start = html.markup(std.fmt.comptimePrint(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Do-not-kick list - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.admin_nav ++
    \\<h1>Do-not-kick list</h1>
    \\<p>Members on leave now or starting within {d} days, soonest back first. Times are EVE time (UTC).</p>
    \\
, .{days_ahead}));
const page_empty = html.markup(std.fmt.comptimePrint(
    \\<p>Nobody is on leave now or within the next {d} days.</p>
    \\
, .{days_ahead}));
const table_start = html.markup(
    \\<table>
    \\<tr><th>Main</th><th>Characters</th><th>Leaves</th><th>Back</th><th>Note</th></tr>
    \\
);
const row_start = html.markup("<tr><td>");
const cell_next = html.markup("</td><td>");
const row_end = html.markup("</td></tr>\n");
const table_end = html.markup("</table>\n");
const more_start = html.markup("<p>");
const more_end = html.markup("</p>\n");
const page_end = html.markup(
    \\<p><a href="/admin/">Admin</a></p>
    \\</body>
    \\</html>
    \\
);

/// Bytes of "Sun 2026-12-20 23:00".
pub const moment_size: u32 = 20;
/// Bytes of the longest "Showing the first N of M.".
const more_size_max: u32 = 64;
/// Bytes of a character count, at most five digits.
const count_digits_max: u32 = 5;

/// The longest page: its fixed parts and every row at its longest, escaped.
pub const page_size_max: u32 = page_start.trusted_bytes.len + page_empty.trusted_bytes.len +
    table_start.trusted_bytes.len + rows_max * row_size_max + table_end.trusted_bytes.len +
    more_start.trusted_bytes.len + more_size_max + more_end.trusted_bytes.len + page_end.trusted_bytes.len;
const row_size_max: u32 = row_start.trusted_bytes.len + 4 * cell_next.trusted_bytes.len + row_end.trusted_bytes.len +
    users.name_size_max * html.render.escape_expansion_max + count_digits_max + 2 * moment_size +
    leave.note_size_max * html.render.escape_expansion_max;

comptime {
    assert(std.fmt.count("{d}", .{users.characters_per_user_max}) <= count_digits_max);
    assert(std.fmt.count("<p>Showing the first {d} of {d}.</p>", .{ rows_max, constants.users_max }) <= more_size_max);
}

/// Writes the page into `buffer` from the job's rows.
pub fn render(buffer: []u8, job: *const Job) html.render.Error![]const u8 {
    assert(buffer.len > 0);
    assert(job.done and job.failure == null);
    var writer: html.Writer = .init(buffer);
    try writer.raw(page_start);
    const rows = job.listed();
    if (rows.len == 0) try writer.raw(page_empty) else try writer.raw(table_start);
    for (rows) |*row| try renderRow(&writer, row);
    if (rows.len > 0) try writer.raw(table_end);
    if (job.total > rows.len) {
        var text: [more_size_max]u8 = undefined;
        try writer.raw(more_start);
        try writer.text(std.fmt.bufPrint(&text, "Showing the first {d} of {d}.", .{ rows.len, job.total }) catch unreachable);
        try writer.raw(more_end);
    }
    try writer.raw(page_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    assert(written.len <= page_size_max);
    return written;
}

fn renderRow(writer: *html.Writer, row: *const Row) html.render.Error!void {
    assert(writer.context == .text);
    assert(row.leave.start < row.leave.end);
    var text: [moment_size]u8 = undefined;
    try writer.raw(row_start);
    try writer.text(row.nameSlice());
    try writer.raw(cell_next);
    try writer.text(std.fmt.bufPrint(&text, "{d}", .{row.characters}) catch unreachable);
    try writer.raw(cell_next);
    try writer.text(formatMoment(&text, row.leave.start));
    try writer.raw(cell_next);
    try writer.text(formatMoment(&text, row.leave.end));
    try writer.raw(cell_next);
    try writer.text(row.leave.note.slice());
    try writer.raw(row_end);
}

const weekday_names = [7][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };

/// "Sun 2026-12-20 23:00" for UTC second `time`, which a leave keeps within four-digit years.
pub fn formatMoment(out: *[moment_size]u8, time: i64) []const u8 {
    assert(time >= 0 and time <= leave.time_max);
    const days = @divFloor(time, seconds_per_day);
    const date = tz.civil.civilFromDays(days);
    const minute: u16 = @intCast(@divFloor(time - days * seconds_per_day, 60));
    const written = std.fmt.bufPrint(out, "{s} {d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        weekday_names[tz.civil.weekday(days)], @as(u32, @intCast(date.year)), date.month, date.day,
        minute / 60,                           minute % 60,
    }) catch unreachable;
    assert(written.len == moment_size);
    return written;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// 2026-12-22 12:00:00 UTC.
const test_now: i64 = 1_797_940_800;

fn testRow(name: []const u8, characters: u16, start_time: i64, end_time: i64, note: []const u8) Row {
    var row: Row = .{ .name = undefined, .name_len = @intCast(name.len), .characters = characters, .leave = undefined };
    @memcpy(row.name[0..name.len], name);
    row.leave = leave.Leave.init(start_time, end_time, &(leave.parseNote(note) catch unreachable), test_now) catch unreachable;
    return row;
}

test "leave list: the statement names its window and its limit" {
    try testing.expect(std.mem.find(u8, ListLeaves.text, "to_timestamp($1 + 1209600)") != null);
    try testing.expect(std.mem.endsWith(u8, ListLeaves.text, "ORDER BY u.leave_end, c.name COLLATE \"C\", u.id LIMIT 128"));
    var text: [moment_size]u8 = undefined;
    try testing.expectEqualStrings("Tue 2026-12-22 12:00", formatMoment(&text, test_now));
}

test "leave list: the page lists each row, escaped, and says when some are left out" {
    var job: Job = .init(test_now);
    job.rows[0] = testRow("Ann <Bee>", 3, test_now - seconds_per_day, test_now + seconds_per_day, "Moving & back soon");
    job.rows[1] = testRow("Cee", 1, test_now + 2 * seconds_per_day, test_now + 9 * seconds_per_day, "");
    job.count = 2;
    job.total = 2;
    job.done = true;
    var buffer: [page_size_max]u8 = undefined;
    const page = try render(&buffer, &job);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Ann &lt;Bee&gt;</td><td>3</td><td>Mon 2026-12-21 12:00</td><td>Wed 2026-12-23 12:00</td><td>Moving &amp; back soon</td></tr>\n") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Cee</td><td>1</td><td>Thu 2026-12-24 12:00</td><td>Thu 2026-12-31 12:00</td><td></td></tr>\n") != null);
    try testing.expect(std.mem.find(u8, page, "Showing the first") == null);
    job.total = 300;
    try testing.expect(std.mem.find(u8, try render(&buffer, &job), "<p>Showing the first 2 of 300.</p>\n") != null);
    job.count = 0;
    job.total = 0;
    const empty = try render(&buffer, &job);
    try testing.expect(std.mem.find(u8, empty, "<p>Nobody is on leave now or within the next 14 days.</p>\n") != null);
    try testing.expect(std.mem.find(u8, empty, "<table>") == null);
}

test "leave list: the longest page fits its bound" {
    var job: Job = .init(test_now);
    const name: [users.name_size_max]u8 = @splat('"');
    const note: [leave.note_size_max]u8 = @splat('"');
    for (&job.rows) |*row| row.* = testRow(&name, std.math.maxInt(u16), test_now, test_now + seconds_per_day, &note);
    job.count = rows_max;
    job.total = constants.users_max;
    job.done = true;
    var buffer: [page_size_max]u8 = undefined;
    const page = try render(&buffer, &job);
    try testing.expect(page.len <= page_size_max);
    // Only the empty line and the slack in the count of rows left out are unused.
    try testing.expect(page.len > page_size_max - page_empty.trusted_bytes.len - more_size_max);
}

/// Feeds one row to `job` as Postgres would send it: int8 fields as 8 bytes.
fn feed(job: *Job, name: []const u8, count: ?i64, start_time: ?i64, end_time: ?i64, note: ?[]const u8, total: ?i64) Error!void {
    var bytes: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    writer.writeInt(i16, 6, .big) catch unreachable;
    writer.writeInt(i32, @intCast(name.len), .big) catch unreachable;
    writer.writeAll(name) catch unreachable;
    for ([_]?i64{ count, start_time, end_time }) |field| {
        if (field) |value| {
            writer.writeInt(i32, 8, .big) catch unreachable;
            writer.writeInt(i64, value, .big) catch unreachable;
        } else writer.writeInt(i32, -1, .big) catch unreachable;
    }
    if (note) |text| {
        writer.writeInt(i32, @intCast(text.len), .big) catch unreachable;
        writer.writeAll(text) catch unreachable;
    } else writer.writeInt(i32, -1, .big) catch unreachable;
    if (total) |value| {
        writer.writeInt(i32, 8, .big) catch unreachable;
        writer.writeInt(i64, value, .big) catch unreachable;
    } else writer.writeInt(i32, -1, .big) catch unreachable;
    var row: query.Row = .{ .reader = .init(writer.buffered()), .columns = 6 };
    _ = try row.reader.int16();
    return job.takeRow(&row);
}

test "leave list: each row read back is checked, with a named error" {
    const hour = 3600;
    var job: Job = .init(test_now);
    try feed(&job, "Ann Bee", 2, test_now - hour, test_now + hour, "Back soon", 2);
    // The last second of the window still starts in it.
    try feed(&job, "Cee", 1, test_now + days_ahead * seconds_per_day, test_now + days_ahead * seconds_per_day + hour, null, 2);
    try testing.expectEqual(@as(u32, 2), job.count);
    try testing.expectEqualStrings("Back soon", job.rows[0].leave.note.slice());
    var bad: Job = .init(test_now);
    try testing.expectError(error.CountInvalid, feed(&bad, "Ann", 0, test_now, test_now + hour, null, 1));
    try testing.expectError(error.CountInvalid, feed(&bad, "Ann", users.characters_per_user_max + 1, test_now, test_now + hour, null, 1));
    try testing.expectError(error.CountInvalid, feed(&bad, "Ann", null, test_now, test_now + hour, null, 1));
    try testing.expectError(error.NameInvalid, feed(&bad, "", 1, test_now, test_now + hour, null, 1));
    try testing.expectError(error.LeaveInvalid, feed(&bad, "Ann", 1, null, null, null, 1));
    try testing.expectError(error.LeaveInvalid, feed(&bad, "Ann", 1, test_now + hour, test_now, null, 1));
    // Rows outside the window: over at the moment of reading, or starting a second too late.
    try testing.expectError(error.LeaveInvalid, feed(&bad, "Ann", 1, test_now - hour, test_now, null, 1));
    try testing.expectError(error.LeaveInvalid, feed(&bad, "Ann", 1, test_now + days_ahead * seconds_per_day + 1, test_now + 20 * seconds_per_day, null, 1));
    try testing.expectError(error.TotalInvalid, feed(&bad, "Ann", 1, test_now, test_now + hour, null, 0));
    try testing.expectError(error.TotalInvalid, feed(&bad, "Ann", 1, test_now, test_now + hour, null, constants.users_max + 1));
    try testing.expectEqual(@as(u32, 0), bad.count);
    // A total that changes between rows, or is fewer than the rows sent.
    try feed(&bad, "Ann", 1, test_now, test_now + hour, null, 3);
    try testing.expectError(error.TotalInvalid, feed(&bad, "Bee", 1, test_now, test_now + hour, null, 4));
    try testing.expectError(error.TotalInvalid, feed(&bad, "Bee", 1, test_now, test_now + hour, null, 1));
    var full: Job = .init(test_now);
    full.count = rows_max;
    try testing.expectError(error.RowsTooMany, feed(&full, "Ann", 1, test_now, test_now + hour, null, rows_max + 1));
}
