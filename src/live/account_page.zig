//! The account page (roadmap core 62): the pilot's timezone and when they usually play.
//!
//! Job:
//!   Write the page for a user's `Settings`, and read its form back into `Settings`. The
//!   page has one form, posted to `/account/save`: a list of every built-in zone, with
//!   "Not set" first; and the availability, as "Not set", "Every day" with one window, or
//!   "By weekday" with a window per day, Monday first, where a day left empty is one of
//!   not playing. Times are `<input type="time">`, which a browser sends as "HH:MM" (its
//!   colon escaped or not); a window that ends before it starts runs past midnight.
//!
//! Inputs:
//!   The settings to show, read from Postgres and already checked (users/account.zig); a
//!   form body from the browser, untrusted, so every check is a named error.
//!
//! Outputs:
//!   The page, at most `size_max` bytes, every value escaped; or the form's `Settings`.

const std = @import("std");
const assert = std.debug.assert;
const html = @import("../html/root.zig");
const tz = @import("../tz/root.zig");
const account = @import("../users/account.zig");
const constants = @import("../constants.zig");

pub const Settings = account.Settings;

pub const FormError = error{
    /// No timezone or mode field, a field the form's mode reads named twice, or a mode
    /// other than "none", "daily" or "weekly". A weekday's missing times are a day off.
    FormInvalid,
    /// A timezone the binary has no zone for, or one whose escapes don't decode.
    TimezoneUnknown,
    /// A time that isn't "HH:MM", a window with only one end, or with the same start and
    /// end.
    AvailabilityInvalid,
};

/// The weekdays as the page lists them, Monday first, each with its `tz.civil.weekday`
/// number (0 for Sunday) and its fields' names.
const Day = struct { name: []const u8, weekday: u8, start: []const u8, end: []const u8 };
const days = [_]Day{
    .{ .name = "Monday", .weekday = 1, .start = "d1_start", .end = "d1_end" },
    .{ .name = "Tuesday", .weekday = 2, .start = "d2_start", .end = "d2_end" },
    .{ .name = "Wednesday", .weekday = 3, .start = "d3_start", .end = "d3_end" },
    .{ .name = "Thursday", .weekday = 4, .start = "d4_start", .end = "d4_end" },
    .{ .name = "Friday", .weekday = 5, .start = "d5_start", .end = "d5_end" },
    .{ .name = "Saturday", .weekday = 6, .start = "d6_start", .end = "d6_end" },
    .{ .name = "Sunday", .weekday = 0, .start = "d0_start", .end = "d0_end" },
};

comptime {
    // Each weekday once.
    var seen: u8 = 0;
    for (days) |day| seen |= @as(u8, 1) << @intCast(day.weekday);
    assert(seen == 0x7f and days.len == account.days_per_week);
}

const page_start = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\<title>Your account - Coalition Connection</title>
    \\</head>
    \\<body>
    \\<h1>Your account</h1>
    \\<form method="post" action="/account/save">
    \\<p><label for="timezone">Timezone</label> <select id="timezone" name="timezone">
    \\<option value=""
);
const option_start = html.markup("<option");
const selected = html.markup(" selected");
const checked = html.markup(" checked");
const tag_end = html.markup(">");
const option_end = html.markup("</option>\n");
const none_end = html.markup(">Not set</option>\n");
const zones_end = html.markup(
    \\</select></p>
    \\<fieldset><legend>When you usually play, in your timezone</legend>
    \\<p><label><input type="radio" name="mode" value="none"
);
const mode_daily = html.markup("> Not set</label></p>\n<p><label><input type=\"radio\" name=\"mode\" value=\"daily\"");
const daily_times = html.markup("> Every day</label> from <input type=\"time\" name=\"daily_start\" aria-label=\"Every day from\"");
const daily_to = html.markup("> to <input type=\"time\" name=\"daily_end\" aria-label=\"Every day to\"");
const mode_weekly = html.markup("></p>\n<p><label><input type=\"radio\" name=\"mode\" value=\"weekly\"");
const weekly_list = html.markup("> By weekday (leave a day empty when you don't play)</label></p>\n<ul>\n");
const day_end = html.markup("></li>\n");
const page_end = html.markup(
    \\</ul>
    \\</fieldset>
    \\<p>A time that ends before it starts runs past midnight.</p>
    \\<p><button type="submit">Save</button></p>
    \\</form>
    \\<p><a href="/">Home</a></p>
    \\</body>
    \\</html>
    \\
);

/// One weekday's line, up to its first time's value, and the markup between its two.
fn dayStart(comptime day: Day) html.Markup {
    comptime assert(day.weekday < account.days_per_week);
    comptime assert(std.mem.endsWith(u8, day.start, "_start"));
    return html.markup("<li>" ++ day.name ++ " from <input type=\"time\" name=\"" ++ day.start ++
        "\" aria-label=\"" ++ day.name ++ " from\"");
}
fn dayTo(comptime day: Day) html.Markup {
    comptime assert(day.weekday < account.days_per_week);
    comptime assert(std.mem.endsWith(u8, day.end, "_end"));
    return html.markup("> to <input type=\"time\" name=\"" ++ day.end ++ "\" aria-label=\"" ++ day.name ++ " to\"");
}

/// A time's value attribute, ` value="HH:MM"`.
const time_value_size: u32 = " value=\"HH:MM\"".len;

/// The fixed markup, every part at most once.
const fixed_size: u32 = fixed: {
    var size: u32 = page_start.trusted_bytes.len + none_end.trusted_bytes.len + zones_end.trusted_bytes.len +
        mode_daily.trusted_bytes.len + daily_times.trusted_bytes.len + daily_to.trusted_bytes.len +
        mode_weekly.trusted_bytes.len + weekly_list.trusted_bytes.len + page_end.trusted_bytes.len +
        4 * checked.trusted_bytes.len + selected.trusted_bytes.len + 2 * time_value_size;
    for (days) |day| size += dayStart(day).trusted_bytes.len + dayTo(day).trusted_bytes.len +
        day_end.trusted_bytes.len + 2 * time_value_size;
    break :fixed size;
};

/// The longest page: the fixed parts, and an option per zone, its name twice, escaped.
pub const size_max: u32 = fixed_size + tz.zones.count * (option_start.trusted_bytes.len +
    " value=\"\"".len + selected.trusted_bytes.len + tag_end.trusted_bytes.len +
    option_end.trusted_bytes.len + 2 * account.timezone_size_max * html.render.escape_expansion_max);

comptime {
    assert(size_max + constants.http_response_head_room <= constants.http_response_size_max);
}

/// Writes the account page for `settings` into `buffer`.
pub fn render(buffer: []u8, settings: *const Settings) html.render.Error![]const u8 {
    assert(buffer.len >= size_max);
    assert(settings.timezone.len <= account.timezone_size_max);
    var writer: html.Writer = .init(buffer[0..size_max]);
    try writer.raw(page_start);
    if (settings.timezone.len == 0) try writer.raw(selected);
    try writer.raw(none_end);
    try renderZones(&writer, settings.timezone.slice());
    try writer.raw(zones_end);
    try renderModes(&writer, &settings.availability);
    inline for (days) |day| {
        const window = switch (settings.availability) {
            .per_weekday => |each| each[day.weekday],
            else => null,
        };
        try writer.raw(comptime dayStart(day));
        if (window) |w| try timeValue(&writer, w.start);
        try writer.raw(comptime dayTo(day));
        if (window) |w| try timeValue(&writer, w.end);
        try writer.raw(day_end);
    }
    try writer.raw(page_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    return written;
}

/// Writes an option per built-in zone, the one named `chosen` selected.
fn renderZones(writer: *html.Writer, chosen: []const u8) html.render.Error!void {
    assert(chosen.len <= account.timezone_size_max);
    var selected_count: u32 = 0;
    for (tz.zones.entries) |entry| {
        try writer.raw(option_start);
        try writer.attribute("value", entry.name);
        if (std.mem.eql(u8, entry.name, chosen)) {
            try writer.raw(selected);
            selected_count += 1;
        }
        try writer.raw(tag_end);
        try writer.text(entry.name);
        try writer.raw(option_end);
    }
    // A timezone is set only to a built-in zone, and the names are distinct.
    assert(selected_count == @intFromBool(chosen.len > 0));
}

/// Writes the three modes, the availability's checked, and the every-day window's times.
fn renderModes(writer: *html.Writer, availability: *const account.Availability) html.render.Error!void {
    assert(writer.context == .tag);
    if (availability.* == .unset) try writer.raw(checked);
    try writer.raw(mode_daily);
    if (availability.* == .every_day) try writer.raw(checked);
    try writer.raw(daily_times);
    if (availability.* == .every_day) try timeValue(writer, availability.every_day.start);
    try writer.raw(daily_to);
    if (availability.* == .every_day) try timeValue(writer, availability.every_day.end);
    try writer.raw(mode_weekly);
    if (availability.* == .per_weekday) try writer.raw(checked);
    try writer.raw(weekly_list);
    assert(writer.context == .text);
}

/// Writes ` value="HH:MM"` for `minute`.
fn timeValue(writer: *html.Writer, minute: u16) html.render.Error!void {
    assert(minute < account.minutes_per_day);
    const hours: u8 = @intCast(minute / 60);
    const minutes: u8 = @intCast(minute % 60);
    const text = [5]u8{ '0' + hours / 10, '0' + hours % 10, ':', '0' + minutes / 10, '0' + minutes % 10 };
    assert(std.ascii.isDigit(text[0]) and std.ascii.isDigit(text[4]));
    try writer.attribute("value", &text);
}

/// The raw value of `name` in a form body ("a=1&b=2"), or null when it isn't there; a
/// value named twice is refused.
fn field(body: []const u8, comptime name: []const u8) FormError!?[]const u8 {
    assert(body.len <= constants.http_request_size_max);
    comptime assert(std.mem.findScalar(u8, name, '=') == null and std.mem.findScalar(u8, name, '&') == null);
    var found: ?[]const u8 = null;
    var pairs = std.mem.splitScalar(u8, body, '&');
    var count: u32 = 0;
    while (pairs.next()) |pair| : (count += 1) {
        assert(count <= body.len);
        if (!std.mem.startsWith(u8, pair, name ++ "=")) continue;
        if (found != null) return error.FormInvalid;
        found = pair[name.len + 1 ..];
    }
    return found;
}

/// A time as a browser sends it, "HH:MM" with the colon as it is or escaped; null when
/// empty.
fn parseTime(raw: []const u8) FormError!?u16 {
    if (raw.len == 0) return null;
    const colon: u32 = if (raw.len == 5 and raw[2] == ':') 1 else if (raw.len == 7 and
        std.ascii.eqlIgnoreCase(raw[2..5], "%3A")) 3 else return error.AvailabilityInvalid;
    const digits = [4]u8{ raw[0], raw[1], raw[2 + colon], raw[3 + colon] };
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return error.AvailabilityInvalid;
    const hours: u16 = (digits[0] - '0') * 10 + (digits[1] - '0');
    const minutes: u16 = (digits[2] - '0') * 10 + (digits[3] - '0');
    if (hours > 23 or minutes > 59) return error.AvailabilityInvalid;
    const minute = hours * 60 + minutes;
    // Shown back on the page, the minute is the same time: "HH" and "MM" as sent.
    assert(minute / 60 == (digits[0] - '0') * 10 + (digits[1] - '0'));
    assert(minute % 60 == (digits[2] - '0') * 10 + (digits[3] - '0'));
    return minute;
}

/// A window from two raw times: null when both are empty; one empty is refused.
fn parseWindow(start_raw: ?[]const u8, end_raw: ?[]const u8) FormError!?account.Window {
    const start = try parseTime(start_raw orelse "");
    const end = try parseTime(end_raw orelse "");
    if (start == null and end == null) return null;
    if (start == null or end == null) return error.AvailabilityInvalid;
    const window = account.Window.init(start.?, end.?) catch return error.AvailabilityInvalid;
    // The window covers its start and never its end, on the day it starts.
    assert(window.start == start.?);
    assert((window.end < window.start) or (window.start < window.end));
    return window;
}

/// The timezone field, its escapes decoded ('/' comes as %2F): a built-in zone, or none.
fn parseTimezoneField(raw: []const u8) FormError!account.Timezone {
    var decoded: [account.timezone_size_max]u8 = undefined;
    var len: u32 = 0;
    var at: u32 = 0;
    while (at < raw.len) : (len += 1) {
        if (len == decoded.len) return error.TimezoneUnknown;
        if (raw[at] != '%') {
            // A '+' is a space in a form; no zone's name holds one, so it stays unknown.
            decoded[len] = if (raw[at] == '+') ' ' else raw[at];
            at += 1;
            continue;
        }
        if (at + 3 > raw.len) return error.TimezoneUnknown;
        const high = std.fmt.charToDigit(raw[at + 1], 16) catch return error.TimezoneUnknown;
        const low = std.fmt.charToDigit(raw[at + 2], 16) catch return error.TimezoneUnknown;
        decoded[len] = high * 16 + low;
        at += 3;
    }
    // Each decoded byte took one to three raw ones.
    assert(len <= raw.len and raw.len <= 3 * len);
    assert(at == raw.len);
    return account.parseTimezone(decoded[0..len]) catch error.TimezoneUnknown;
}

/// The availability the form's mode and times name.
fn parseAvailability(body: []const u8) FormError!account.Availability {
    assert(body.len <= constants.http_request_size_max);
    const mode = (try field(body, "mode")) orelse return error.FormInvalid;
    if (std.mem.eql(u8, mode, "none")) return .unset;
    if (std.mem.eql(u8, mode, "daily")) {
        const window = try parseWindow(try field(body, "daily_start"), try field(body, "daily_end"));
        return .{ .every_day = window orelse return error.AvailabilityInvalid };
    }
    if (!std.mem.eql(u8, mode, "weekly")) return error.FormInvalid;
    var each: [account.days_per_week]?account.Window = @splat(null);
    inline for (days) |day| {
        each[day.weekday] = try parseWindow(try field(body, day.start), try field(body, day.end));
    }
    for (each) |day| assert(day == null or day.?.start != day.?.end);
    assert(body.len >= "mode=weekly".len);
    return .{ .per_weekday = each };
}

/// The settings a form body names: its timezone (empty is none) and its availability.
pub fn parseForm(body: []const u8) FormError!Settings {
    assert(body.len <= constants.http_request_size_max);
    const raw_timezone = (try field(body, "timezone")) orelse return error.FormInvalid;
    const settings: Settings = .{
        .timezone = try parseTimezoneField(raw_timezone),
        .availability = try parseAvailability(body),
    };
    assert(settings.timezone.len <= account.timezone_size_max);
    assert(settings.timezone.len > 0 or raw_timezone.len == 0);
    return settings;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn testWindow(start: u16, end: u16) account.Window {
    return account.Window.init(start, end) catch unreachable;
}

var test_buffer: [size_max]u8 = undefined;

test "account page: an unset account shows Not set selected and no times" {
    const page = try render(&test_buffer, &.{});
    try testing.expect(std.mem.find(u8, page, "<option value=\"\" selected>Not set</option>") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"mode\" value=\"none\" checked>") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, page, " checked"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, page, " selected"));
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, page, "type=\"time\" name=\"daily_start\" aria-label=\"Every day from\" value="));
    try testing.expectEqual(@as(usize, tz.zones.count + 1), std.mem.count(u8, page, "<option"));
    try testing.expect(std.mem.find(u8, page, "<option value=\"Europe/London\">Europe/London</option>") != null);
    try testing.expect(std.mem.find(u8, page, "action=\"/account/save\"") != null);
}

test "account page: the zone, the mode and the times saved are shown" {
    const every: Settings = .{ .timezone = try account.parseTimezone("Asia/Tokyo"), .availability = .{ .every_day = testWindow(22 * 60 + 5, 60) } };
    const page = try render(&test_buffer, &every);
    try testing.expect(std.mem.find(u8, page, "<option value=\"Asia/Tokyo\" selected>") != null);
    try testing.expect(std.mem.find(u8, page, "<option value=\"\">Not set") != null);
    try testing.expect(std.mem.find(u8, page, "value=\"daily\" checked>") != null);
    try testing.expect(std.mem.find(u8, page, "aria-label=\"Every day from\" value=\"22:05\">") != null);
    try testing.expect(std.mem.find(u8, page, "aria-label=\"Every day to\" value=\"01:00\">") != null);
    var each: [account.days_per_week]?account.Window = @splat(null);
    each[0] = testWindow(9 * 60, 12 * 60);
    each[5] = testWindow(20 * 60, 2 * 60);
    const week: Settings = .{ .availability = .{ .per_weekday = each } };
    const weekly = try render(&test_buffer, &week);
    try testing.expect(std.mem.find(u8, weekly, "value=\"weekly\" checked>") != null);
    try testing.expect(std.mem.find(u8, weekly, "<li>Sunday from <input type=\"time\" name=\"d0_start\" aria-label=\"Sunday from\" value=\"09:00\">") != null);
    try testing.expect(std.mem.find(u8, weekly, "name=\"d5_end\" aria-label=\"Friday to\" value=\"02:00\">") != null);
    try testing.expect(std.mem.find(u8, weekly, "aria-label=\"Monday from\">") != null);
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, weekly, "value=\"") - tz.zones.count - 1 - 3);
    // Monday comes first, Sunday last.
    try testing.expect(std.mem.find(u8, weekly, "<li>Monday").? < std.mem.find(u8, weekly, "<li>Sunday").?);
}

test "account page: the longest page fits its bound" {
    // The longest zone selected and a window on every day.
    var longest: []const u8 = "";
    for (tz.zones.entries) |entry| if (entry.name.len > longest.len) {
        longest = entry.name;
    };
    const busy: Settings = .{ .timezone = try account.parseTimezone(longest), .availability = .{ .per_weekday = @splat(testWindow(1, 0)) } };
    const page = try render(&test_buffer, &busy);
    try testing.expect(std.mem.endsWith(u8, page, "</html>\n"));
    var small: [64]u8 = undefined;
    try testing.expectError(error.BufferFull, blk: {
        var writer: html.Writer = .init(&small);
        break :blk renderZones(&writer, "");
    });
}

test "account page: a form posted back reads as the settings it shows" {
    const daily = try parseForm("timezone=America%2FNew_York&mode=daily&daily_start=18%3A00&daily_end=23%3A30&d1_start=&d1_end=");
    try testing.expectEqualStrings("America/New_York", daily.timezone.slice());
    try testing.expectEqual(account.Availability{ .every_day = testWindow(18 * 60, 23 * 60 + 30) }, daily.availability);
    const none = try parseForm("timezone=&mode=none&daily_start=99&daily_end=");
    try testing.expectEqual(@as(u8, 0), none.timezone.len);
    try testing.expectEqual(account.Availability.unset, none.availability);
    const weekly = try parseForm("timezone=UTC&mode=weekly&daily_start=&daily_end=&d1_start=&d1_end=" ++
        "&d5_start=20:00&d5_end=02:00&d0_start=09%3a00&d0_end=12%3A00");
    var each: [account.days_per_week]?account.Window = @splat(null);
    each[5] = testWindow(20 * 60, 2 * 60);
    each[0] = testWindow(9 * 60, 12 * 60);
    try testing.expectEqual(account.Availability{ .per_weekday = each }, weekly.availability);
    // What the page shows posts back the same.
    var each_minute: [account.days_per_week]?account.Window = @splat(null);
    each_minute[3] = testWindow(23 * 60 + 59, 0);
    const shown: Settings = .{ .timezone = try account.parseTimezone("Europe/Kyiv"), .availability = .{ .per_weekday = each_minute } };
    for ([_]Settings{ shown, daily, none, weekly }) |settings| {
        const back = try parseForm(try postBack(try render(&test_buffer, &settings)));
        try testing.expectEqual(settings.availability, back.availability);
        try testing.expectEqualStrings(settings.timezone.slice(), back.timezone.slice());
    }
}

var post_buffer: [4096]u8 = undefined;

/// The form body a browser posts from `page` as it stands: the selected zone, the checked
/// mode, and every time input with its value, colons escaped.
fn postBack(page: []const u8) ![]const u8 {
    var length: usize = 0;
    const select = std.mem.find(u8, page, "name=\"timezone\">").?;
    const chosen = std.mem.findPos(u8, page, select, " selected>").?;
    const option = std.mem.findLast(u8, page[0..chosen], "<option value=\"").? + "<option value=\"".len;
    const zone = page[option..std.mem.findScalarPos(u8, page, option, '"').?];
    length += (try std.fmt.bufPrint(post_buffer[length..], "timezone=", .{})).len;
    for (zone) |byte| {
        const piece: []const u8 = if (byte == '/') "%2F" else &.{byte};
        length += (try std.fmt.bufPrint(post_buffer[length..], "{s}", .{piece})).len;
    }
    const mode_at = std.mem.find(u8, page, "\" checked>").?;
    const mode_start = std.mem.findLast(u8, page[0..mode_at], "value=\"").? + "value=\"".len;
    length += (try std.fmt.bufPrint(post_buffer[length..], "&mode={s}", .{page[mode_start..mode_at]})).len;
    var at: usize = 0;
    var inputs: u32 = 0;
    while (std.mem.findPos(u8, page, at, "type=\"time\" name=\"")) |found| : (inputs += 1) {
        try testing.expect(inputs < 2 + 2 * account.days_per_week);
        const name_start = found + "type=\"time\" name=\"".len;
        const name_end = std.mem.findScalarPos(u8, page, name_start, '"').?;
        const tag_close = std.mem.findScalarPos(u8, page, name_end, '>').?;
        const value_at = std.mem.find(u8, page[name_end..tag_close], "value=\"");
        var value: []const u8 = "";
        if (value_at) |offset| value = page[name_end + offset + 7 ..][0..5];
        length += (try std.fmt.bufPrint(post_buffer[length..], "&{s}=", .{page[name_start..name_end]})).len;
        if (value.len == 5) length += (try std.fmt.bufPrint(post_buffer[length..], "{s}%3A{s}", .{ value[0..2], value[3..5] })).len;
        at = tag_close;
    }
    try testing.expectEqual(@as(u32, 2 + 2 * account.days_per_week), inputs);
    return post_buffer[0..length];
}

test "account page: a form the page can't send is refused with its named error" {
    const invalid = [_][]const u8{
        "mode=none",                           "timezone=UTC",                      "timezone=UTC&mode=sometimes",
        "timezone=UTC&timezone=UTC&mode=none", "timezone=UTC&mode=none&mode=daily", "timezone=UTC&mode=weekly&d1_start=10:00&d1_start=11:00",
    };
    for (invalid) |body| try testing.expectError(error.FormInvalid, parseForm(body));
    const unknown = [_][]const u8{ "timezone=Mars&mode=none", "timezone=Europe%2Flondon&mode=none", "timezone=Europe%2&mode=none", "timezone=Europe%ZZLondon&mode=none", "timezone=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&mode=none" };
    for (unknown) |body| try testing.expectError(error.TimezoneUnknown, parseForm(body));
    const bad_times = [_][]const u8{
        "timezone=&mode=daily&daily_start=18%3A00&daily_end=",             "timezone=&mode=daily",
        "timezone=&mode=daily&daily_start=18%3A00&daily_end=18%3A00",      "timezone=&mode=daily&daily_start=24%3A00&daily_end=01%3A00",
        "timezone=&mode=daily&daily_start=18%3A60&daily_end=01%3A00",      "timezone=&mode=daily&daily_start=1800&daily_end=0100",
        "timezone=&mode=daily&daily_start=18%3A00%3A00&daily_end=01%3A00", "timezone=&mode=weekly&d2_start=&d2_end=10%3A00",
        "timezone=&mode=daily&daily_start=1a%3A00&daily_end=01%3A00",      "timezone=&mode=daily&daily_start=18%2C00&daily_end=01%3A00",
    };
    for (bad_times) |body| try testing.expectError(error.AvailabilityInvalid, parseForm(body));
    // A sign or a stray byte in an escape is refused, not read as hex.
    try testing.expectError(error.TimezoneUnknown, parseForm("timezone=UTC%+F&mode=none"));
    try testing.expectError(error.TimezoneUnknown, parseForm("timezone=Europe%2+London&mode=none"));
    // The timezone is checked before the availability.
    try testing.expectError(error.TimezoneUnknown, parseForm("timezone=Mars&mode=daily"));
}
