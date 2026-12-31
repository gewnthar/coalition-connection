//! The leave of absence on the account page (roadmap core 63, the form): what a pilot has
//! set, and the form that sets, ends or cancels it.
//!
//! Job:
//!   Read the form a browser posts (`parseForm`): either "end", which ends a running leave
//!   or cancels a coming one, or "save" with a first and last day and an optional note.
//!   Turn the days into the UTC instants users/leave.zig stores (`leaveIn`): the leave
//!   starts at local midnight of its first day and ends at local midnight after its last,
//!   in the pilot's saved timezone, or UTC (EVE time) when none is saved. A midnight the
//!   clocks skip becomes the first second after the gap, and one that happens twice takes
//!   the earlier. The first day is today or up to `start_days_ahead_max` days ahead, in
//!   that timezone, and a leave runs at most `leave.days_max` days, the last included.
//!   Write the page's section (`render`): the leave as set, with an "End now" button while
//!   it runs and "Cancel" while it is still to come, then the form. Saving replaces it.
//!
//! Inputs:
//!   The form body, untrusted: every check is a named error. The stored leave, already
//!   checked by users/leave.zig, and the stored timezone, checked by users/account.zig.
//!
//! Outputs:
//!   `Form` from a body, a `leave.Leave` from a saved form, or the section in a writer.
//!
//! Limits (src/constants.zig): leave_start_days_ahead_max; `section_size_max`, which the
//! account page counts in its own bound.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const html = @import("../html/root.zig");
const tz = @import("../tz/root.zig");
const leave = @import("../users/leave.zig");
const form = @import("form.zig");

const Leave = leave.Leave;
const seconds_per_day = tz.civil.seconds_per_day;

/// Where the section's forms post.
pub const save_path = "/account/leave";
pub const start_days_ahead_max: u32 = constants.leave_start_days_ahead_max;

/// Bytes of a date as a browser's date input sends it, "YYYY-MM-DD".
const date_size: u32 = 10;
/// Bytes of a day as the section writes it, "Mon 2026-12-21".
const day_size: u32 = 14;
/// Decoded bytes a note field may hold before its outer spaces are trimmed.
const note_field_size_max: u32 = 2 * leave.note_size_max;
/// The years a date may name: from 1970, and none whose next midnight `tz.convert.toUtc`
/// can't take (it refuses local times within a day or so of `tz.civil.time_max`).
const year_min: i32 = 1970;
const year_max: i32 = tz.civil.year_max - 1;
/// The zone of a pilot who has saved none: UTC, the game's clock.
const default_zone = "UTC";

comptime {
    assert(start_days_ahead_max > 0 and start_days_ahead_max < leave.days_max);
    assert(year_max > year_min and year_max <= 9999);
    assert(tz.zones.find(default_zone) != null);
}

pub const FormError = error{
    /// A field the form always sends is missing.
    FieldMissing,
    /// A field named twice, with a bad escape, or not in the form's shape.
    FieldInvalid,
    /// A date that isn't "YYYY-MM-DD", names no such day, or falls outside 1970 to 2199.
    DateInvalid,
    /// A last day before the first.
    EndBeforeStart,
    /// More than `leave.days_max` days, the last included.
    LeaveTooLong,
    /// A note that isn't valid UTF-8.
    NoteNotUtf8,
    /// More than `leave.note_size_max` bytes once trimmed.
    NoteTooLong,
    /// A control or bidirectional formatting character in the note.
    NoteCharacterRefused,
};

/// A saved form's days, counted from 1970-01-01, and its note.
pub const Save = struct {
    first_day: i64,
    last_day: i64,
    note: leave.Note = .{},
};

pub const Form = union(enum) {
    /// End the running leave, or cancel the coming one.
    end,
    save: Save,
};

// ---- The form ------------------------------------------------------------------------

/// What the form in `body` asks for.
pub fn parseForm(body: []const u8) FormError!Form {
    assert(body.len <= constants.http_request_size_max);
    const action = (try field(body, "action")) orelse return error.FieldMissing;
    if (std.mem.eql(u8, action, "end")) return .end;
    if (!std.mem.eql(u8, action, "save")) return error.FieldInvalid;
    const first_day = try parseDate((try field(body, "start")) orelse return error.FieldMissing);
    const last_day = try parseDate((try field(body, "end")) orelse return error.FieldMissing);
    if (last_day < first_day) return error.EndBeforeStart;
    if (last_day - first_day >= leave.days_max) return error.LeaveTooLong;
    const save: Save = .{ .first_day = first_day, .last_day = last_day, .note = try parseNoteField(body) };
    assert(save.last_day - save.first_day < leave.days_max);
    assert(save.note.len <= leave.note_size_max);
    return .{ .save = save };
}

fn field(body: []const u8, comptime name: []const u8) FormError!?[]const u8 {
    assert(body.len <= constants.http_request_size_max);
    comptime assert(name.len > 0);
    return form.value(body, name) catch error.FieldInvalid;
}

/// A date input's "YYYY-MM-DD" as days since 1970-01-01. It holds no byte a form escapes.
fn parseDate(encoded: []const u8) FormError!i64 {
    if (encoded.len != date_size or encoded[4] != '-' or encoded[7] != '-') return error.DateInvalid;
    const year = std.fmt.parseUnsigned(u16, encoded[0..4], 10) catch return error.DateInvalid;
    const month = std.fmt.parseUnsigned(u8, encoded[5..7], 10) catch return error.DateInvalid;
    const day = std.fmt.parseUnsigned(u8, encoded[8..10], 10) catch return error.DateInvalid;
    if (year < year_min or year > year_max) return error.DateInvalid;
    if (month < 1 or month > 12) return error.DateInvalid;
    if (day < 1 or day > tz.civil.monthLength(year, month)) return error.DateInvalid;
    const days = tz.civil.daysFromCivil(.{ .year = year, .month = month, .day = day });
    assert(days >= 0);
    assert(std.meta.eql(tz.civil.civilFromDays(days), tz.civil.Date{ .year = year, .month = month, .day = day }));
    return days;
}

/// The `note` field, decoded and checked by the note's rules; empty is none.
fn parseNoteField(body: []const u8) FormError!leave.Note {
    const encoded = (try field(body, "note")) orelse return error.FieldMissing;
    var buffer: [note_field_size_max]u8 = undefined;
    const text = form.decode(encoded, &buffer) catch |err| switch (err) {
        error.EscapeInvalid => return error.FieldInvalid,
        error.ValueTooLong => return error.NoteTooLong,
    };
    const note = leave.parseNote(text) catch |err| switch (err) {
        error.NoteNotUtf8 => return error.NoteNotUtf8,
        error.NoteTooLong => return error.NoteTooLong,
        error.NoteCharacterRefused => return error.NoteCharacterRefused,
        // `parseNote` checks only the note.
        error.LeaveTimeInvalid, error.LeaveEndsBeforeStart, error.LeaveTooLong, error.LeaveOver => unreachable,
    };
    assert(note.len <= text.len);
    assert(note.len <= leave.note_size_max);
    return note;
}

pub const LeaveError = error{
    /// A first day before today in the pilot's timezone.
    StartPast,
    /// A first day more than `start_days_ahead_max` days after today.
    StartTooLate,
} || leave.Error || tz.LoadError || tz.convert.Error;

/// The leave `save` asks for, in `timezone` (UTC when empty), at UTC second `now`.
pub fn leaveIn(save: *const Save, timezone: []const u8, now: i64) LeaveError!Leave {
    assert(save.first_day <= save.last_day);
    assert(timezone.len <= tz.zones.name_size_max);
    var zone: tz.Zone = undefined;
    try tz.load(if (timezone.len == 0) default_zone else timezone, &zone);
    return leaveInZone(save, &zone, now);
}

/// The leave `save` asks for, in `zone`, at UTC second `now`.
pub fn leaveInZone(save: *const Save, zone: *const tz.Zone, now: i64) LeaveError!Leave {
    assert(zone.type_count >= 1);
    assert(save.last_day - save.first_day < leave.days_max);
    const today = try localDay(zone, now);
    if (save.first_day < today) return error.StartPast;
    if (save.first_day - today > start_days_ahead_max) return error.StartTooLate;
    const start = try midnight(zone, save.first_day);
    // A leave of the longest days that gains an hour as the clocks go back would run past
    // what storage keeps: it ends that hour early, late on its last day.
    const end = @min(try midnight(zone, save.last_day + 1), start + leave.seconds_max);
    const set = try Leave.init(start, end, &save.note, now);
    // The leave starts on its first day and ends as its last day does, or within it.
    assert(try localDay(zone, set.start) == save.first_day);
    assert(try localDay(zone, set.end - 1) == save.last_day);
    return set;
}

/// The local day, counted from 1970-01-01, holding UTC second `time` in `zone`.
pub fn localDay(zone: *const tz.Zone, time: i64) tz.convert.Error!i64 {
    assert(zone.type_count >= 1);
    const local_type = try tz.convert.localType(zone, time);
    const day = @divFloor(time + local_type.utoff, seconds_per_day);
    assert(day * seconds_per_day <= time + local_type.utoff);
    assert((day + 1) * seconds_per_day > time + local_type.utoff);
    return day;
}

/// The UTC second the local day `day` starts in `zone`: its midnight, the earlier of two,
/// or the first second after a gap that skips it.
fn midnight(zone: *const tz.Zone, day: i64) tz.convert.Error!i64 {
    assert(zone.type_count >= 1);
    const local = day * seconds_per_day;
    const time = switch (try tz.convert.toUtc(zone, local)) {
        .unique => |unique| unique,
        .repeated => |repeated| repeated.earlier,
        .skipped => |skipped| skipped.change,
    };
    // A zone's offset is under a day and a few hours either way.
    assert(time - local <= -tz.tzif.utoff_min and local - time <= tz.tzif.utoff_max);
    return time;
}

// ---- The section -----------------------------------------------------------------------

const section_start = html.markup("<h2>Leave of absence</h2>\n");
const set_none = html.markup("<p>You have no leave set.</p>\n");
const set_running = html.markup("<p>On leave from <strong>");
const set_coming = html.markup("<p>Leave to come, from <strong>");
const set_ended = html.markup("<p>Your last leave, from <strong>");
const set_to = html.markup("</strong> to <strong>");
const set_end = html.markup("</strong>, the last day included.</p>\n");
const set_ended_end = html.markup("</strong>, has ended.</p>\n");
const set_unshown = html.markup("<p>You have a leave set, but its dates can't be shown in your timezone.</p>\n");
const note_start = html.markup("<p>Your note to leadership: ");
const note_end = html.markup("</p>\n");
const end_start = html.markup("<form method=\"post\" action=\"" ++ save_path ++ "\">\n" ++
    "<input type=\"hidden\" name=\"action\" value=\"end\">\n<p><button type=\"submit\">");
const end_running = html.markup("End now");
const end_coming = html.markup("Cancel");
const end_end = html.markup("</button></p>\n</form>\n");
const form_part = html.markup("<form method=\"post\" action=\"" ++ save_path ++ "\">\n" ++
    \\<input type="hidden" name="action" value="save">
    \\<p><label for="leave_start">First day</label> <input type="date" id="leave_start" name="start" required></p>
    \\<p><label for="leave_end">Last day</label> <input type="date" id="leave_end" name="end" required></p>
    \\<p><label for="leave_note">Note to leadership, optional, one line of up to 240 bytes; leadership can read it</label><br>
    \\<input type="text" id="leave_note" name="note" size="60" maxlength="240"></p>
    \\<p>Days are in your timezone, or UTC (EVE time) if you have none. The first day is today
    \\or up to 90 days ahead, and a leave lasts at most 365 days. Saving replaces your leave.</p>
    \\<p><button type="submit">Save leave</button></p>
    \\</form>
    \\
);

/// The longest section: its heading, the longest of what is set, the note at its longest
/// escaped, the end button and the form.
pub const section_size_max: u32 = section_start.trusted_bytes.len + set_unshown.trusted_bytes.len +
    set_ended.trusted_bytes.len + 2 * day_size + set_to.trusted_bytes.len + set_end.trusted_bytes.len +
    note_start.trusted_bytes.len + leave.note_size_max * html.render.escape_expansion_max +
    note_end.trusted_bytes.len + end_start.trusted_bytes.len + end_running.trusted_bytes.len +
    end_end.trusted_bytes.len + form_part.trusted_bytes.len;

comptime {
    // The form's text names the limits as they are.
    assert(start_days_ahead_max == 90 and leave.days_max == 365 and leave.note_size_max == 240);
    // The parts the bound counts are the longest of each choice.
    for ([_]html.Markup{ set_none, set_running, set_coming }) |part| {
        assert(part.trusted_bytes.len <= set_ended.trusted_bytes.len);
    }
    assert(set_ended_end.trusted_bytes.len <= set_end.trusted_bytes.len);
    assert(set_none.trusted_bytes.len <= set_unshown.trusted_bytes.len);
    assert(end_coming.trusted_bytes.len <= end_running.trusted_bytes.len);
}

/// Writes the section: `set` as of UTC second `now`, its days in `timezone` (UTC when
/// empty), then the form. At most `section_size_max` bytes.
pub fn render(writer: *html.Writer, set: ?*const Leave, timezone: []const u8, now: i64) html.render.Error!void {
    assert(writer.context == .text);
    assert(timezone.len <= tz.zones.name_size_max);
    const start = writer.len;
    try writer.raw(section_start);
    if (set) |current| try renderSet(writer, current, timezone, now) else try writer.raw(set_none);
    try writer.raw(form_part);
    assert(writer.len - start <= section_size_max);
}

/// The leave as set: its days, its note and its button, or a line saying its days can't
/// be shown when its zone or its times are out of the converter's range.
fn renderSet(writer: *html.Writer, current: *const Leave, timezone: []const u8, now: i64) html.render.Error!void {
    assert(current.start < current.end);
    assert(writer.context == .text);
    var zone: tz.Zone = undefined;
    tz.load(if (timezone.len == 0) default_zone else timezone, &zone) catch return writer.raw(set_unshown);
    const first = localDay(&zone, current.start) catch return writer.raw(set_unshown);
    const after = localDay(&zone, current.end) catch return writer.raw(set_unshown);
    // A leave that ends at its local midnight ends after its last day; one that doesn't
    // (saved in another zone) ends during its last day.
    const last = if ((midnight(&zone, after) catch null) == current.end) after - 1 else after;
    if (last < first or !dayShown(first) or !dayShown(last)) return writer.raw(set_unshown);
    const running = current.runningAt(now);
    const ended = current.end <= now;
    if (running) try writer.raw(set_running) else if (ended) try writer.raw(set_ended) else try writer.raw(set_coming);
    var text: [day_size]u8 = undefined;
    try writer.text(formatDay(&text, first));
    try writer.raw(set_to);
    try writer.text(formatDay(&text, last));
    if (ended) try writer.raw(set_ended_end) else try writer.raw(set_end);
    const note = current.note.slice();
    if (note.len > 0) {
        try writer.raw(note_start);
        try writer.text(note);
        try writer.raw(note_end);
    }
    if (ended) return;
    try writer.raw(end_start);
    if (running) try writer.raw(end_running) else try writer.raw(end_coming);
    try writer.raw(end_end);
}

/// Whether `formatDay` writes `day` in its four-digit years.
fn dayShown(day: i64) bool {
    const low = @divFloor(tz.civil.time_min, seconds_per_day);
    const high = @divFloor(tz.civil.time_max, seconds_per_day);
    const shown = day >= low and day <= high;
    // A day shown has a year of four digits.
    assert(!shown or tz.civil.civilFromDays(day).year >= 1000);
    assert(!shown or tz.civil.civilFromDays(day).year <= 9999);
    return shown;
}

/// "Mon 2026-12-21" for local day `day`.
fn formatDay(out: *[day_size]u8, day: i64) []const u8 {
    assert(dayShown(day));
    const names = [7]*const [3:0]u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    const date = tz.civil.civilFromDays(day);
    comptime assert(day_size == 3 + 1 + 10);
    @memcpy(out[0..3], names[tz.civil.weekday(day)]);
    out[3] = ' ';
    tz.civil.writeDate(out[4..14], date);
    assert(out[8] == '-' and out[11] == '-');
    return out;
}

const testing = std.testing;

/// 2026-12-22 12:00 UTC, a Tuesday.
const test_now: i64 = 1_797_940_800;
/// The day `test_now` falls on in UTC.
const test_today: i64 = 20_809;

/// Loads the built-in zone `name` into the caller's `zone`, rather than copying one out.
fn testZone(zone: *tz.Zone, name: []const u8) !void {
    try tz.load(name, zone);
    try testing.expect(zone.type_count >= 1);
}

fn testSave(first_day: i64, last_day: i64) Save {
    return .{ .first_day = first_day, .last_day = last_day };
}

test "leave form: a saved form round-trips its days and note, and end is its own action" {
    try testing.expectEqual(test_today, @divFloor(test_now, seconds_per_day));
    const parsed = try parseForm("action=save&start=2026-12-22&end=2026-12-31&note=++Moving+house%2C+back+in+January+");
    try testing.expectEqual(test_today, parsed.save.first_day);
    try testing.expectEqual(test_today + 9, parsed.save.last_day);
    try testing.expectEqualStrings("Moving house, back in January", parsed.save.note.slice());
    const empty = try parseForm("action=save&start=2026-12-22&end=2026-12-22&note=");
    try testing.expectEqual(@as(u8, 0), empty.save.note.len);
    try testing.expectEqual(Form.end, try parseForm("action=end"));
    // The longest leave: the last day 364 days after the first.
    const longest = try parseForm("action=save&start=2026-12-22&end=2027-12-21&note=");
    try testing.expectEqual(@as(i64, leave.days_max - 1), longest.save.last_day - longest.save.first_day);
    // Leap days are days.
    try testing.expectEqual(@as(i64, 1), (try parseForm("action=save&start=2028-02-28&end=2028-02-29&note=")).save.last_day -
        (try parseForm("action=save&start=2028-02-28&end=2028-02-28&note=")).save.last_day);
}

test "leave form: each form the rules refuse names its error" {
    const cases = [_]struct { body: []const u8, err: FormError }{
        .{ .body = "", .err = error.FieldMissing },
        .{ .body = "action=save&end=2026-12-23&note=", .err = error.FieldMissing },
        .{ .body = "action=save&start=2026-12-22&note=", .err = error.FieldMissing },
        .{ .body = "action=save&start=2026-12-22&end=2026-12-23", .err = error.FieldMissing },
        .{ .body = "action=stop", .err = error.FieldInvalid },
        .{ .body = "action=end&action=save", .err = error.FieldInvalid },
        .{ .body = "action=save&start=2026-12-22&end=2026-12-23&note=%ZZ", .err = error.FieldInvalid },
        .{ .body = "action=save&start=2026-02-29&end=2026-03-01&note=", .err = error.DateInvalid },
        .{ .body = "action=save&start=2026-13-01&end=2026-12-23&note=", .err = error.DateInvalid },
        .{ .body = "action=save&start=2026-00-10&end=2026-12-23&note=", .err = error.DateInvalid },
        .{ .body = "action=save&start=2026-12-00&end=2026-12-23&note=", .err = error.DateInvalid },
        .{ .body = "action=save&start=1969-12-31&end=2026-12-23&note=", .err = error.DateInvalid },
        .{ .body = "action=save&start=2026-12-22&end=2200-01-01&note=", .err = error.DateInvalid },
        .{ .body = "action=save&start=2026%2F12%2F22&end=2026-12-23&note=", .err = error.DateInvalid },
        .{ .body = "action=save&start=26-12-22&end=2026-12-23&note=", .err = error.DateInvalid },
        .{ .body = "action=save&start=2026-12-+2&end=2026-12-23&note=", .err = error.DateInvalid },
        .{ .body = "action=save&start=2026-12-22&end=2026-12-21&note=", .err = error.EndBeforeStart },
        .{ .body = "action=save&start=2026-12-22&end=2027-12-22&note=", .err = error.LeaveTooLong },
        .{ .body = "action=save&start=2026-12-22&end=2026-12-23&note=%FF", .err = error.NoteNotUtf8 },
        .{ .body = "action=save&start=2026-12-22&end=2026-12-23&note=a%0Ab", .err = error.NoteCharacterRefused },
        .{ .body = "action=save&start=2026-12-22&end=2026-12-23&note=%E2%80%AE", .err = error.NoteCharacterRefused },
    };
    for (cases) |case| try testing.expectError(case.err, parseForm(case.body));
    // Where two faults meet, the parser names the first it reaches: the action, then the
    // first day, the last day, their span, and the note last.
    const pairs = [_]struct { body: []const u8, err: FormError }{
        .{ .body = "action=stop&start=2026-02-30&note=%FF", .err = error.FieldInvalid },
        .{ .body = "action=save&start=2026-02-30&note=%FF", .err = error.DateInvalid },
        .{ .body = "action=save&start=2026-12-22&end=2026-13-01&note=%FF", .err = error.DateInvalid },
        .{ .body = "action=save&start=2026-12-22&end=2026-12-21&note=%FF", .err = error.EndBeforeStart },
        .{ .body = "action=save&start=2026-12-22&end=2027-12-22", .err = error.LeaveTooLong },
    };
    for (pairs) |pair| try testing.expectError(pair.err, parseForm(pair.body));
    // A note of 240 bytes is taken, 241 refused, and so is one past the decode buffer.
    var body: [128 + 2 * note_field_size_max]u8 = undefined;
    const prefix = "action=save&start=2026-12-22&end=2026-12-23&note=";
    @memcpy(body[0..prefix.len], prefix);
    @memset(body[prefix.len..], 'a');
    const fits = try parseForm(body[0 .. prefix.len + leave.note_size_max]);
    try testing.expectEqual(@as(u8, leave.note_size_max), fits.save.note.len);
    try testing.expectError(error.NoteTooLong, parseForm(body[0 .. prefix.len + leave.note_size_max + 1]));
    try testing.expectError(error.NoteTooLong, parseForm(body[0 .. prefix.len + note_field_size_max + 1]));
}

test "leave form: the first day is today or up to 90 days ahead, in the pilot's timezone" {
    var utc: tz.Zone = undefined;
    try testZone(&utc, "UTC");
    const today = try leaveInZone(&testSave(test_today, test_today), &utc, test_now);
    // A leave starting today began at its midnight, and ends at the next.
    try testing.expectEqual(test_today * seconds_per_day, today.start);
    try testing.expectEqual((test_today + 1) * seconds_per_day, today.end);
    try testing.expect(today.runningAt(test_now));
    try testing.expectError(error.StartPast, leaveInZone(&testSave(test_today - 1, test_today), &utc, test_now));
    _ = try leaveInZone(&testSave(test_today + start_days_ahead_max, test_today + start_days_ahead_max), &utc, test_now);
    try testing.expectError(error.StartTooLate, leaveInZone(&testSave(test_today + start_days_ahead_max + 1, test_today + start_days_ahead_max + 1), &utc, test_now));
    // At 12:00 UTC it is already tomorrow in Auckland (UTC+13), so today there is past.
    var auckland: tz.Zone = undefined;
    try testZone(&auckland, "Pacific/Auckland");
    try testing.expectEqual(test_today + 1, try localDay(&auckland, test_now));
    try testing.expectError(error.StartPast, leaveInZone(&testSave(test_today, test_today), &auckland, test_now));
    const local = try leaveIn(&testSave(test_today + 1, test_today + 1), "Pacific/Auckland", test_now);
    try testing.expectEqual(test_today * seconds_per_day + 11 * 3600, local.start);
    // No timezone saved is UTC; one the binary lacks is refused.
    try testing.expectEqual(today.start, (try leaveIn(&testSave(test_today, test_today), "", test_now)).start);
    try testing.expectError(error.ZoneUnknown, leaveIn(&testSave(test_today, test_today), "Mars/Base", test_now));
}

test "leave form: days across a clock change keep their local midnights" {
    // Berlin springs forward on 2026-03-29: a leave of the 28th and 29th runs 47 hours.
    var berlin: tz.Zone = undefined;
    try testZone(&berlin, "Europe/Berlin");
    const march_28: i64 = 20_540;
    const save = testSave(march_28, march_28 + 1);
    const spring = try leaveInZone(&save, &berlin, (march_28 - 1) * seconds_per_day);
    try testing.expectEqual(march_28 * seconds_per_day - 3600, spring.start);
    try testing.expectEqual((march_28 + 2) * seconds_per_day - 2 * 3600, spring.end);
    try testing.expectEqual(@as(i64, 47 * 3600), spring.end - spring.start);
    // Santiago skips its midnight on 2026-09-06: the leave starts as the clocks jump.
    var santiago: tz.Zone = undefined;
    try testZone(&santiago, "America/Santiago");
    const september_6: i64 = 20_702;
    const skipped = try tz.convert.toUtc(&santiago, september_6 * seconds_per_day);
    try testing.expect(skipped == .skipped);
    const jump = try leaveInZone(&testSave(september_6, september_6), &santiago, (september_6 - 1) * seconds_per_day);
    try testing.expectEqual(skipped.skipped.change, jump.start);
    try testing.expectEqual(september_6, try localDay(&santiago, jump.start));
    try testing.expectEqual(@as(i64, 23 * 3600), jump.end - jump.start);
    // The Azores set their clocks back from 01:00 to midnight on 2026-10-25, so that
    // midnight happens twice: the leave takes the earlier.
    var azores: tz.Zone = undefined;
    try testZone(&azores, "Atlantic/Azores");
    const october_25: i64 = 20_751;
    const twice = try tz.convert.toUtc(&azores, october_25 * seconds_per_day);
    try testing.expect(twice == .repeated);
    const back = try leaveInZone(&testSave(october_25, october_25), &azores, (october_25 - 1) * seconds_per_day);
    try testing.expectEqual(twice.repeated.earlier, back.start);
    try testing.expectEqual(october_25 * seconds_per_day, back.start);
    // A longest leave, from New York's summer time into its winter time, gains an hour
    // the storage won't keep: it ends that hour early.
    var new_york: tz.Zone = undefined;
    try testZone(&new_york, "America/New_York");
    // 2027-11-07 to 2028-11-05 crosses three changes, two of them back.
    const november_7: i64 = 21_129;
    const longest = try leaveInZone(&testSave(november_7, november_7 + leave.days_max - 1), &new_york, november_7 * seconds_per_day);
    try testing.expectEqual(november_7 * seconds_per_day + 4 * 3600, longest.start);
    try testing.expectEqual(leave.seconds_max, longest.end - longest.start);
    try testing.expectEqual(november_7 + leave.days_max - 1, try localDay(&new_york, longest.end));
    try testing.expectEqual(@as(i64, 25 * 3600), back.end - back.start);
}

fn renderTest(buffer: []u8, set: ?*const Leave, timezone: []const u8, now: i64) ![]const u8 {
    var writer: html.Writer = .init(buffer);
    try render(&writer, set, timezone, now);
    const written = writer.written();
    try testing.expect(std.mem.startsWith(u8, written, "<h2>Leave of absence</h2>\n"));
    try testing.expect(std.mem.endsWith(u8, written, "</form>\n"));
    return written;
}

test "leave form: the section shows a running leave with End now, a coming one with Cancel, and an ended one" {
    var buffer: [section_size_max]u8 = undefined;
    const none = try renderTest(&buffer, null, "", test_now);
    try testing.expect(std.mem.find(u8, none, "<p>You have no leave set.</p>") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, none, "<form "));
    const note = try leave.parseNote("Back <soon> & well");
    var utc: tz.Zone = undefined;
    try testZone(&utc, "UTC");
    const running = try leaveInZone(&.{ .first_day = test_today, .last_day = test_today + 6, .note = note }, &utc, test_now);
    const shown = try renderTest(&buffer, &running, "", test_now);
    try testing.expect(std.mem.find(u8, shown, "<p>On leave from <strong>Tue 2026-12-22</strong> to <strong>Mon 2026-12-28</strong>, the last day included.</p>") != null);
    try testing.expect(std.mem.find(u8, shown, "Your note to leadership: Back &lt;soon&gt; &amp; well</p>") != null);
    try testing.expect(std.mem.find(u8, shown, "<input type=\"hidden\" name=\"action\" value=\"end\">\n<p><button type=\"submit\">End now</button>") != null);
    // Seen from the day before, it is still to come; seen after its end, it has ended.
    const coming = try renderTest(&buffer, &running, "", test_now - seconds_per_day);
    try testing.expect(std.mem.find(u8, coming, "<p>Leave to come, from <strong>Tue 2026-12-22</strong>") != null);
    try testing.expect(std.mem.find(u8, coming, ">Cancel</button>") != null);
    const ended = try renderTest(&buffer, &running, "", running.end);
    try testing.expect(std.mem.find(u8, ended, "<p>Your last leave, from <strong>Tue 2026-12-22</strong> to <strong>Mon 2026-12-28</strong>, has ended.</p>") != null);
    try testing.expect(std.mem.find(u8, ended, "value=\"end\"") == null);
    // In a zone it wasn't saved in, its days are the local days it covers.
    const tokyo = try renderTest(&buffer, &running, "Asia/Tokyo", test_now);
    try testing.expect(std.mem.find(u8, tokyo, "from <strong>Tue 2026-12-22</strong> to <strong>Tue 2026-12-29</strong>") != null);
    // A leave past the converter's years can't be shown, and says so.
    const far = try leave.Leave.init(leave.time_max - seconds_per_day, leave.time_max, &.{}, test_now);
    const unshown = try renderTest(&buffer, &far, "", test_now);
    try testing.expect(std.mem.find(u8, unshown, "its dates can't be shown") != null);
}

test "leave form: a day is written as before" {
    var text: [day_size]u8 = undefined;
    try testing.expectEqualStrings("Mon 2026-12-21", formatDay(&text, tz.civil.daysFromCivil(.{ .year = 2026, .month = 12, .day = 21 })));
}
