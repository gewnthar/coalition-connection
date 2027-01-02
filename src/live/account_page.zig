//! The account page (roadmap core 62, the page): a pilot's timezone and when they usually
//! play, shown back as saved, as this week in EVE time, and in one form that saves both.
//!
//! Job:
//!   Read the form a browser posts (`parseForm`) into the settings users/account.zig
//!   stores, and write the page (`render`) from the stored settings and the time now. The
//!   timezone select lists every built-in zone, grouped by region, with UTC first and
//!   labelled as EVE time, the game's clock. Availability is not set, one window for every
//!   day, or a window per weekday with a "not playing" box. Times are local to the pilot's
//!   timezone; the week's table also gives each window in EVE time, for the days of the
//!   pilot's current week, Sunday first, so daylight-saving changes show where they fall.
//!
//!   The storage takes no window whose start and end are the same minute, so a whole day
//!   is 00:00 to 23:59, and the page says so. A day in the weekday table with no times and
//!   no tick counts as not playing; a day with only one of its two times is refused.
//!
//! Inputs:
//!   The form body, untrusted: every check is a named error. The stored settings, already
//!   checked by users/account.zig. The time now, in Unix seconds.
//!
//! Outputs:
//!   `Settings` from a form, or the page in the caller's buffer.
//!
//! Limits: `page_size_max`, checked at compile time against the response buffer.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const html = @import("../html/root.zig");
const tz = @import("../tz/root.zig");
const account = @import("../users/account.zig");
const form = @import("form.zig");
const leave_form = @import("leave_form.zig");
const leave = @import("../users/leave.zig");
const contact_page = @import("contact_page.zig");
const setup = @import("../users/setup.zig");
const features = @import("../users/features.zig");
const users = @import("../users/root.zig");
const setup_section = @import("setup_section.zig");
const inactivity = @import("../admin/inactivity.zig");
const leave_list = @import("../admin/leave_list.zig");

const Settings = account.Settings;
const Availability = account.Availability;
const Window = account.Window;
const days_per_week = account.days_per_week;
const seconds_per_day = tz.civil.seconds_per_day;

/// Where the page's form posts.
pub const save_path = "/account/save";

pub const FormError = error{
    /// A field the form always sends is missing, or a window has only one of its times.
    FieldMissing,
    /// A field named twice, with a bad escape, or not in the form's shape.
    FieldInvalid,
    /// A timezone the binary has no zone for.
    TimezoneUnknown,
    /// A window whose start and end are the same minute.
    WindowInvalid,
};

/// The days' names, Sunday first, as `tz.civil.weekday` numbers them.
const weekday_names = [days_per_week][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
/// Bytes of a time as a browser's time input sends it, "HH:MM".
const time_size: u32 = 5;
/// Bytes of a date and time as the page writes it, "Sun 2026-12-20 23:00".
pub const moment_size: u32 = 20;

// ---- The form ------------------------------------------------------------------------

/// The settings the form in `body` asks for.
pub fn parseForm(body: []const u8) FormError!Settings {
    assert(body.len <= constants.http_request_size_max);
    const timezone = try parseTimezoneField(body);
    const mode = (try field(body, "mode")) orelse return error.FieldMissing;
    const availability: Availability = if (std.mem.eql(u8, mode, "none"))
        .unset
    else if (std.mem.eql(u8, mode, "every"))
        .{ .every_day = (try parseWindow(body, "every_start", "every_end")) orelse return error.FieldMissing }
    else if (std.mem.eql(u8, mode, "weekday"))
        .{ .per_weekday = try parseWeek(body) }
    else
        return error.FieldInvalid;
    const settings: Settings = .{ .timezone = timezone, .availability = availability };
    assert(settings.timezone.len <= account.timezone_size_max);
    assert((settings.availability == .unset) == std.mem.eql(u8, mode, "none"));
    return settings;
}

/// The raw value of `name`, or null; a value named twice is refused.
fn field(body: []const u8, comptime name: []const u8) FormError!?[]const u8 {
    assert(body.len <= constants.http_request_size_max);
    comptime assert(name.len > 0);
    return form.value(body, name) catch error.FieldInvalid;
}

/// The `timezone` field: a built-in zone's name, or empty for none.
fn parseTimezoneField(body: []const u8) FormError!account.Timezone {
    const encoded = (try field(body, "timezone")) orelse return error.FieldMissing;
    var buffer: [account.timezone_size_max]u8 = undefined;
    const name = form.decode(encoded, &buffer) catch return error.FieldInvalid;
    const timezone = account.parseTimezone(name) catch return error.TimezoneUnknown;
    assert(timezone.len == name.len);
    assert(timezone.len == 0 or tz.zones.find(timezone.slice()) != null);
    return timezone;
}

/// A time field's minute of the day, or null when it is missing or empty.
fn parseTime(encoded: ?[]const u8) FormError!?u16 {
    const value = encoded orelse return null;
    var buffer: [time_size]u8 = undefined;
    const text = form.decode(value, &buffer) catch return error.FieldInvalid;
    if (text.len == 0) return null;
    if (text.len != time_size or text[2] != ':') return error.FieldInvalid;
    for ([_]u8{ text[0], text[1], text[3], text[4] }) |digit| {
        if (!std.ascii.isDigit(digit)) return error.FieldInvalid;
    }
    const hours: u16 = (text[0] - '0') * 10 + (text[1] - '0');
    const minutes: u16 = (text[3] - '0') * 10 + (text[4] - '0');
    if (hours > 23 or minutes > 59) return error.FieldInvalid;
    const minute = hours * 60 + minutes;
    assert(minute < account.minutes_per_day);
    // Written back, the minute gives the text read: one form per time.
    var again: [time_size]u8 = undefined;
    assert(std.mem.eql(u8, formatTime(&again, minute), text));
    return minute;
}

/// The window named by two time fields; null when both are empty, refused when only one is.
fn parseWindow(body: []const u8, comptime start_name: []const u8, comptime end_name: []const u8) FormError!?Window {
    const start = try parseTime(try field(body, start_name));
    const end = try parseTime(try field(body, end_name));
    if (start == null and end == null) return null;
    if (start == null or end == null) return error.FieldMissing;
    assert(start.? < account.minutes_per_day and end.? < account.minutes_per_day);
    const window = Window.init(start.?, end.?) catch return error.WindowInvalid;
    assert(window.start == start.? and window.end == end.?);
    return window;
}

/// The weekday table: each day ticked "not playing" or left empty is off, whatever its
/// times; any other day is its window.
fn parseWeek(body: []const u8) FormError![days_per_week]?Window {
    assert(body.len <= constants.http_request_size_max);
    var days: [days_per_week]?Window = @splat(null);
    inline for (0..days_per_week) |day| {
        const suffix = std.fmt.comptimePrint("{d}", .{day});
        const off = try field(body, "off" ++ suffix);
        if (off) |text| {
            if (!std.mem.eql(u8, text, "yes")) return error.FieldInvalid;
        } else {
            days[day] = try parseWindow(body, "start" ++ suffix, "end" ++ suffix);
        }
        // A ticked day is off, whatever its times.
        assert(off == null or days[day] == null);
    }
    return days;
}

// ---- This week in EVE time -------------------------------------------------------------

/// One window in UTC seconds: from `start` until `end`.
pub const EveWindow = struct { start: i64, end: i64 };

/// The pilot's current week, Sunday first: `sunday` counts local days since 1970-01-01.
pub const Week = struct {
    sunday: i64,
    windows: [days_per_week]?EveWindow,
};

/// The windows of the pilot's current local week, each in UTC from its first start to its
/// last end. A start the clocks skip begins at the change; a start that happens twice
/// takes the earlier, and an end the later. So on the night clocks go back, a window with
/// one end in the repeated hour spans more than `account.playingAt` counts: it plays the
/// repeated part twice, with a gap between that this span covers.
pub fn weekInEve(zone: *const tz.Zone, availability: *const Availability, now: i64) tz.convert.Error!Week {
    assert(zone.type_count >= 1);
    assert(availability.* != .unset);
    const local_type = try tz.convert.localType(zone, now);
    const today = @divFloor(now + local_type.utoff, seconds_per_day);
    const sunday = today - tz.civil.weekday(today);
    var week: Week = .{ .sunday = sunday, .windows = @splat(null) };
    for (&week.windows, 0..) |*slot, day| {
        const window = availability.windowOn(@intCast(day)) orelse continue;
        const midnight = (sunday + @as(i64, @intCast(day))) * seconds_per_day;
        const end_day: i64 = if (window.end < window.start) seconds_per_day else 0;
        const start = try utcOf(zone, midnight + @as(i64, window.start) * 60, false);
        const end = try utcOf(zone, midnight + end_day + @as(i64, window.end) * 60, true);
        // Only a window wholly inside a skipped hour comes to nothing.
        assert(start <= end);
        // A start falls within a day and the largest offset of its local midnight.
        assert(@abs(start - midnight) < seconds_per_day + tz.tzif.utoff_max - tz.tzif.utoff_min);
        slot.* = .{ .start = start, .end = end };
    }
    // Today is in the week.
    assert(today >= week.sunday and today - week.sunday < days_per_week);
    return week;
}

/// The UTC second the zone's clocks read `local`: the earlier or `later` of two, or the
/// change when the clocks skip it.
fn utcOf(zone: *const tz.Zone, local: i64, later: bool) tz.convert.Error!i64 {
    assert(zone.type_count >= 1);
    const found = try tz.convert.toUtc(zone, local);
    const time = switch (found) {
        .unique => |unique| unique,
        .repeated => |repeated| if (later) repeated.later else repeated.earlier,
        .skipped => |skipped| skipped.change,
    };
    // A zone's offset is under a day and a few hours either way.
    assert(time - local <= -tz.tzif.utoff_min and local - time <= tz.tzif.utoff_max);
    return time;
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
    \\<title>Your account - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Your account</h1>
    \\
);
const saved_start = html.markup(
    \\<h2>Saved</h2>
    \\<p>Timezone: <strong>
);
const saved_none = html.markup("Not set");
/// What leadership sees about the person (account.Seen), with the words for what isn't
/// there that the inactivity list uses.
const seen_start = html.markup(
    \\<h2>What leadership sees</h2>
    \\<p>What admins with the inactivity list see about you. Time in game is time logged in, read every half hour while a character is online and every hour while it isn't, across all your characters: it is not activity, as EVE doesn't tell whether you are at the keyboard. Times are EVE time (UTC).</p>
    \\<ul>
    \\
);
const seen_item_start = html.markup("<li>");
const seen_item_middle = html.markup(": <strong>");
const seen_item_end = html.markup("</strong></li>\n");
const seen_end = html.markup("</ul>\n");
const fats_start = html.markup("<h3>Fleets</h3>\n<p>Your last counted fleet: ");
const fats_months = html.markup(".</p>\n<p>Fleets counted each month, in EVE time:</p>\n<ul>\n");
const fats_end = html.markup("</ul>\n");
const fats_item_start = html.markup("<li>");
const fats_item_end = html.markup("</li>\n");
/// The fleets part at its longest: its words, a moment, and 12 months of a date and a count.
const fats_size_max: u32 = fats_start.trusted_bytes.len + fats_months.trusted_bytes.len + fats_end.trusted_bytes.len +
    @as(u32, @max(inactivity.no_fats.len, leave_list.moment_size)) + account.fat_months_max * (fats_item_start.trusted_bytes.len + fats_item_end.trusted_bytes.len + 24);
const seen_labels = [_][]const u8{ "Last time in game", "Last sign-in here", "Last check-in email", "Last hour in game", "Last two hours in game" };
const seen_size_max: u32 = seen_start.trusted_bytes.len + seen_end.trusted_bytes.len + seen_labels.len *
    (seen_item_start.trusted_bytes.len + seen_item_middle.trusted_bytes.len + seen_item_end.trusted_bytes.len + 22 +
        @as(u32, @max(inactivity.none_since.len + leave_list.moment_size, inactivity.never_login.len)));
const saved_utc = html.markup("UTC (EVE time)");
const saved_play = html.markup("</strong></p>\n<p>When you usually play, in your timezone: <strong>");
const saved_every = html.markup("every day, ");
const saved_weekday = html.markup("per weekday</strong></p>\n<ul>\n");
const saved_day_start = html.markup("<li>");
const saved_day_end = html.markup("</li>\n");
const saved_weekday_end = html.markup("</ul>\n");
const saved_end = html.markup("</strong></p>\n");
const saved_off = html.markup("not playing");
const saved_to = html.markup(" to ");
const saved_colon = html.markup(": ");
const week_start = html.markup("<h2>This week in EVE time</h2>\n");
const week_no_timezone = html.markup("<p>Pick your timezone to see your windows in EVE time.</p>\n");
const week_no_play = html.markup("<p>Say when you usually play to see your windows in EVE time.</p>\n");
const week_failed = html.markup("<p>Your windows can't be shown in EVE time for this week.</p>\n");
const week_table = html.markup("<table>\n<tr><th>Your day</th><th>Your time</th><th>EVE time</th></tr>\n");
const week_row_start = html.markup("<tr><th>");
const week_cell = html.markup("</th><td>");
const week_cell_next = html.markup("</td><td>");
const week_row_end = html.markup("</td></tr>\n");
const week_off = html.markup("Not playing");
const week_skipped = html.markup("Not this week: the clocks skip it");
const week_end = html.markup("</table>\n");
const form_start = html.markup("<h2>Change</h2>\n<form method=\"post\" action=\"" ++ save_path ++ "\">\n" ++
    \\<p><label for="timezone">Timezone</label>
    \\<select id="timezone" name="timezone">
    \\<option value=""
);
const option_none_end = html.markup(">Not set</option>\n<option value=\"UTC\"");
const option_utc_end = html.markup(">UTC (EVE time)</option>\n");
const option_start = html.markup("<option");
const option_middle = html.markup(">");
const option_end = html.markup("</option>\n");
const optgroup_end = html.markup("</optgroup>\n");
const selected = html.markup(" selected");
const checked = html.markup(" checked");
const play_start = html.markup(
    \\</select></p>
    \\<fieldset id="play">
    \\<legend>When you usually play</legend>
    \\<p>Times are in your timezone. A window that ends before it starts runs past midnight into the next day. For a whole day, enter 00:00 to 23:59, the longest window kept: it leaves out the last minute.</p>
    \\<p><label><input type="radio" name="mode" value="none"
);
const play_every = html.markup("> Not set</label></p>\n<p><label><input type=\"radio\" name=\"mode\" value=\"every\"");
const play_every_start = html.markup("> Every day</label> from <input type=\"time\" name=\"every_start\" aria-label=\"Every day from\"");
const play_every_end = html.markup("> to <input type=\"time\" name=\"every_end\" aria-label=\"Every day until\"");
const play_weekday = html.markup("></p>\n<p><label><input type=\"radio\" name=\"mode\" value=\"weekday\"");
const play_table = html.markup("> Per weekday</label></p>\n<table>\n<tr><th>Day</th><th>From</th><th>To</th><th>Not playing</th></tr>\n");
const form_end = html.markup(
    \\</table>
    \\<p>A day left empty counts as not playing.</p>
    \\</fieldset>
    \\<p><button type="submit">Save</button></p>
    \\</form>
    \\
);
/// The choice of theme: a form of its own, sent to the router (src/live/router.zig), which
/// keeps it in a cookie. It holds no field of the account, so it waits for no statement.
const theme_section = html.markup(
    \\<h2>How pages look</h2>
    \\<form method="get" action="/theme">
    \\<p>Pages are dark unless you choose otherwise. This browser keeps your choice.</p>
    \\<p><button type="submit" name="set" value="dark">Dark</button>
    \\<button type="submit" name="set" value="light">Light</button>
    \\<button type="submit" name="set" value="device">As this device asks</button></p>
    \\</form>
    \\
);
const page_end = html.markup(
    \\<p><a href="/privacy">Privacy: what this site keeps about you</a></p>
    \\<p><a href="/">Home</a></p>
    \\</body>
    \\</html>
    \\
);

/// One weekday's row of the form: its time inputs and its "not playing" box, in three parts
/// the values go between.
fn DayRow(comptime day: u8) type {
    assert(day < days_per_week);
    const name = weekday_names[day];
    const suffix = std.fmt.comptimePrint("{d}", .{day});
    return struct {
        const start = html.markup("<tr><th>" ++ name ++ "</th><td><input type=\"time\" name=\"start" ++ suffix ++
            "\" aria-label=\"" ++ name ++ " from\"");
        const middle = html.markup("></td><td><input type=\"time\" name=\"end" ++ suffix ++ "\" aria-label=\"" ++ name ++ " until\"");
        const box = html.markup("></td><td><input type=\"checkbox\" name=\"off" ++ suffix ++
            "\" value=\"yes\" aria-label=\"" ++ name ++ ": not playing\"");
        const end = html.markup("></td></tr>\n");
        const size = start.trusted_bytes.len + middle.trusted_bytes.len + box.trusted_bytes.len + end.trusted_bytes.len;
    };
}

/// A region of the zone list: the zones `first` up to `end`, all named "<name>/...".
const Region = struct { name: []const u8, first: u32, end: u32 };

/// Regions in a sorted zone list: every name but "UTC" has a region before its first '/'.
const regions: []const Region = buildRegions();

fn buildRegions() []const Region {
    @setEvalBranchQuota(200_000);
    var list: [tz.zones.count]Region = undefined;
    var count: u32 = 0;
    for (tz.zones.entries, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.name, "UTC")) continue;
        const slash = std.mem.findScalar(u8, entry.name, '/') orelse
            @compileError("zone with no region: " ++ entry.name);
        const name = entry.name[0..slash];
        if (count > 0 and std.mem.eql(u8, list[count - 1].name, name) and list[count - 1].end == index) {
            list[count - 1].end = index + 1;
            continue;
        }
        for (list[0..count]) |region| if (std.mem.eql(u8, region.name, name)) @compileError("region split: " ++ name);
        list[count] = .{ .name = name, .first = index, .end = index + 1 };
        count += 1;
    }
    const result = list[0..count].*;
    return &result;
}

/// The option markup of every zone in its region, at its longest: each name twice, the
/// second without its region, with no byte to escape.
const zones_size_max: u32 = sized: {
    @setEvalBranchQuota(400_000);
    var size: u32 = 0;
    for (regions) |region| {
        size += ("<optgroup label=\"\">\n".len + region.name.len) + optgroup_end.trusted_bytes.len;
        for (tz.zones.entries[region.first..region.end]) |entry| {
            if (html.render.escapedLength(entry.name) != entry.name.len) @compileError("zone name to escape: " ++ entry.name);
            size += option_start.trusted_bytes.len + " value=\"\"".len + entry.name.len +
                option_middle.trusted_bytes.len + (entry.name.len - region.name.len - 1) + option_end.trusted_bytes.len;
        }
    }
    break :sized size + selected.trusted_bytes.len;
};

/// A time input's value attribute, " value=\"HH:MM\"", at its longest.
const time_value_size: u32 = " value=\"\"".len + time_size;
/// The saved section's longest line for one day: its name, ": ", and a window or "not playing".
const saved_day_size_max: u32 = saved_day_start.trusted_bytes.len + "Wednesday".len + saved_colon.trusted_bytes.len +
    @max(saved_off.trusted_bytes.len, 2 * time_size + saved_to.trusted_bytes.len) + saved_day_end.trusted_bytes.len;
/// One row of the week's table at its longest: the day and date, the local window and the
/// window in EVE time.
const week_row_size_max: u32 = week_row_start.trusted_bytes.len + "Wednesday ".len + "YYYY-MM-DD".len +
    week_cell.trusted_bytes.len + 2 * time_size + saved_to.trusted_bytes.len + week_cell_next.trusted_bytes.len +
    2 * moment_size + saved_to.trusted_bytes.len + week_row_end.trusted_bytes.len;
/// The form's weekday rows at their longest: every day's markup, two times and a tick.
const day_rows_size_max: u32 = sized: {
    var size: u32 = 0;
    for (0..days_per_week) |day| size += DayRow(day).size + 2 * time_value_size + checked.trusted_bytes.len;
    break :sized size;
};

/// The longest page: every fixed part, the longest zone named in the saved section, the
/// longer availability, the week's table full, and the form with every value at its longest.
pub const page_size_max: u32 = page_start.trusted_bytes.len + setup_section.section_size_max +
    saved_start.trusted_bytes.len + account.timezone_size_max +
    saved_play.trusted_bytes.len + saved_weekday.trusted_bytes.len + days_per_week * saved_day_size_max +
    saved_weekday_end.trusted_bytes.len + week_start.trusted_bytes.len + week_table.trusted_bytes.len +
    days_per_week * week_row_size_max + week_end.trusted_bytes.len + form_start.trusted_bytes.len +
    selected.trusted_bytes.len + option_none_end.trusted_bytes.len + option_utc_end.trusted_bytes.len +
    zones_size_max + play_start.trusted_bytes.len + play_every.trusted_bytes.len +
    play_every_start.trusted_bytes.len + play_every_end.trusted_bytes.len + play_weekday.trusted_bytes.len +
    play_table.trusted_bytes.len + checked.trusted_bytes.len + 2 * time_value_size + day_rows_size_max +
    form_end.trusted_bytes.len + leave_form.section_size_max + contact_page.section_size_max +
    seen_size_max + fats_size_max + theme_section.trusted_bytes.len + page_end.trusted_bytes.len;

comptime {
    assert(page_size_max + constants.http_response_head_room <= constants.http_response_size_max);
    // The availability's other forms and the week's messages are no longer than the parts
    // the bound counts for them.
    assert(saved_every.trusted_bytes.len + 2 * time_size + saved_to.trusted_bytes.len + saved_end.trusted_bytes.len <=
        saved_weekday.trusted_bytes.len + days_per_week * saved_day_size_max + saved_weekday_end.trusted_bytes.len);
    assert(saved_none.trusted_bytes.len + saved_end.trusted_bytes.len <=
        saved_weekday.trusted_bytes.len + saved_weekday_end.trusted_bytes.len);
    for ([_]html.Markup{ week_no_timezone, week_no_play, week_failed }) |message| {
        assert(message.trusted_bytes.len <= week_table.trusted_bytes.len + week_end.trusted_bytes.len);
    }
    assert(saved_none.trusted_bytes.len <= account.timezone_size_max);
    assert(saved_utc.trusted_bytes.len <= account.timezone_size_max);
    assert(regions.len >= 1);
    assert(week_skipped.trusted_bytes.len <= 2 * moment_size + saved_to.trusted_bytes.len);
}

/// Writes the page into `buffer`, which holds `page_size_max` bytes: `settings` as saved,
/// this week in EVE time as of Unix second `now`, the form holding `settings`, and the
/// leave of absence, `set` or none, with its own form, and the contact email's section when
/// email is on (`contact` not null), all below the setup checklist, whose email line is
/// shown only when `email_on`.
pub fn render(
    buffer: []u8,
    checklist: *const setup.Checklist,
    email_on: bool,
    settings: *const Settings,
    set: ?*const leave.Leave,
    contact: ?*const contact_page.View,
    now: i64,
) html.render.Error![]const u8 {
    assert(buffer.len >= page_size_max);
    assert(settings.timezone.len <= account.timezone_size_max);
    // The checklist's email line goes with the email section.
    assert(contact == null or email_on);
    var writer: html.Writer = .init(buffer[0..page_size_max]);
    try writer.raw(page_start);
    try setup_section.render(&writer, checklist, email_on);
    try writer.raw(saved_start);
    try renderSaved(&writer, settings);
    try renderSeen(&writer, &settings.seen);
    try writer.raw(week_start);
    try renderWeek(&writer, settings, now);
    try renderZones(&writer, settings.timezone.slice());
    try renderPlay(&writer, &settings.availability);
    try leave_form.render(&writer, set, settings.timezone.slice(), now);
    if (contact) |view| try contact_page.renderSection(&writer, view);
    try writer.raw(theme_section);
    try writer.raw(page_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    return written;
}

/// What leadership sees about the person: the same dates and words as the inactivity list.
fn renderSeen(writer: *html.Writer, seen: *const account.Seen) html.render.Error!void {
    assert(seen.shared or seen.since == null);
    assert(writer.context == .text);
    var text: [leave_list.moment_size]u8 = undefined;
    try writer.raw(seen_start);
    for (seen_labels, 0..) |label, at| {
        try writer.raw(seen_item_start);
        try writer.text(label);
        try writer.raw(seen_item_middle);
        switch (at) {
            0 => try writer.text(if (seen.in_game) |time| leave_list.formatMoment(&text, time) else if (seen.shared) inactivity.never_login else inactivity.never_game),
            1 => try writer.text(if (seen.last_login) |time| leave_list.formatMoment(&text, time) else inactivity.never_login),
            2 => try writer.text(if (seen.checkin) |time| leave_list.formatMoment(&text, time) else inactivity.never_checkin),
            3 => try inactivity.renderStretch(writer, seen.shared, seen.hour_end, seen.since),
            else => try inactivity.renderStretch(writer, seen.shared, seen.two_hours_end, seen.since),
        }
        try writer.raw(seen_item_end);
    }
    try writer.raw(seen_end);
    try renderFats(writer, seen);
}

/// The person's fleets: the last one, and a count for each of the last 12 months.
fn renderFats(writer: *html.Writer, seen: *const account.Seen) html.render.Error!void {
    assert(writer.context == .text);
    assert(seen.fat_months.len == account.fat_months_max);
    var text: [leave_list.moment_size]u8 = undefined;
    try writer.raw(fats_start);
    try writer.text(if (seen.fat_last) |time| leave_list.formatMoment(&text, time) else inactivity.no_fats);
    try writer.raw(fats_months);
    for (&seen.fat_months) |*month| {
        if (month.month == 0) continue;
        var line: [24]u8 = undefined;
        // "YYYY-MM: " and a u32's ten digits fit the line.
        comptime assert("9999-12: ".len + 10 <= line.len);
        try writer.raw(fats_item_start);
        try writer.text(std.fmt.bufPrint(&line, "{d:0>4}-{d:0>2}: {d}", .{ month.year, month.month, month.count }) catch unreachable);
        try writer.raw(fats_item_end);
    }
    try writer.raw(fats_end);
}

/// The saved section after "Timezone: <strong>": the timezone, then the availability.
fn renderSaved(writer: *html.Writer, settings: *const Settings) html.render.Error!void {
    const name = settings.timezone.slice();
    assert(writer.context == .text);
    if (name.len == 0) {
        try writer.raw(saved_none);
    } else if (std.mem.eql(u8, name, "UTC")) {
        try writer.raw(saved_utc);
    } else {
        try writer.text(name);
    }
    try writer.raw(saved_play);
    switch (settings.availability) {
        .unset => {
            try writer.raw(saved_none);
            try writer.raw(saved_end);
        },
        .every_day => |every| {
            try writer.raw(saved_every);
            try writeWindow(writer, every);
            try writer.raw(saved_end);
        },
        .per_weekday => |days| {
            try writer.raw(saved_weekday);
            for (days, 0..) |day, weekday| {
                try writer.raw(saved_day_start);
                try writer.text(weekday_names[weekday]);
                try writer.raw(saved_colon);
                if (day) |window| try writeWindow(writer, window) else try writer.raw(saved_off);
                try writer.raw(saved_day_end);
            }
            try writer.raw(saved_weekday_end);
        },
    }
    assert(writer.context == .text);
}

/// "HH:MM to HH:MM".
fn writeWindow(writer: *html.Writer, window: Window) html.render.Error!void {
    assert(window.start != window.end);
    const before = writer.written().len;
    var text: [time_size]u8 = undefined;
    try writer.text(formatTime(&text, window.start));
    try writer.raw(saved_to);
    try writer.text(formatTime(&text, window.end));
    assert(writer.written().len == before + 2 * time_size + saved_to.trusted_bytes.len);
}

/// "HH:MM" for `minute` of the day.
fn formatTime(out: *[time_size]u8, minute: u16) []const u8 {
    assert(minute < account.minutes_per_day);
    comptime assert(time_size == 5);
    tz.civil.writeClock(out, minute);
    assert(out[0] <= '2' and out[3] <= '5');
    return out;
}

/// The week's table, or a line saying why there is none.
fn renderWeek(writer: *html.Writer, settings: *const Settings, now: i64) html.render.Error!void {
    assert(writer.context == .text);
    if (settings.timezone.len == 0) return writer.raw(week_no_timezone);
    if (settings.availability == .unset) return writer.raw(week_no_play);
    var zone: tz.Zone = undefined;
    tz.load(settings.timezone.slice(), &zone) catch return writer.raw(week_failed);
    const week = weekInEve(&zone, &settings.availability, now) catch return writer.raw(week_failed);
    try writer.raw(week_table);
    for (week.windows, 0..) |eve, day| {
        const local_day = week.sunday + @as(i64, @intCast(day));
        const date = tz.civil.civilFromDays(local_day);
        // `localType` took `now`, so the week's dates are in the civil range: four digits.
        assert(date.year >= tz.civil.year_min and date.year <= tz.civil.year_max);
        var text: [moment_size]u8 = undefined;
        try writer.raw(week_row_start);
        try writer.text(weekday_names[day]);
        var day_text: [11]u8 = undefined;
        day_text[0] = ' ';
        tz.civil.writeDate(day_text[1..11], date);
        try writer.text(&day_text);
        try writer.raw(week_cell);
        const window = settings.availability.windowOn(@intCast(day));
        if (window) |local| try writeWindow(writer, local) else try writer.raw(week_off);
        try writer.raw(week_cell_next);
        if (eve) |times| if (times.start == times.end) {
            try writer.raw(week_skipped);
        } else {
            try writer.text(formatMoment(&text, times.start));
            try writer.raw(saved_to);
            try writer.text(formatMoment(&text, times.end));
        } else {
            try writer.raw(week_off);
        }
        try writer.raw(week_row_end);
    }
    try writer.raw(week_end);
}

/// "Sun 2026-12-20 23:00" for UTC second `time`.
pub fn formatMoment(out: *[moment_size]u8, time: i64) []const u8 {
    assert(time >= tz.civil.time_min and time <= tz.civil.time_max);
    const days = @divFloor(time, seconds_per_day);
    const date = tz.civil.civilFromDays(days);
    const minute: u16 = @intCast(@divFloor(time - days * seconds_per_day, 60));
    comptime assert(moment_size == 3 + 1 + 10 + 1 + 5);
    @memcpy(out[0..3], weekday_names[tz.civil.weekday(days)][0..3]);
    out[3] = ' ';
    tz.civil.writeDate(out[4..14], date);
    out[14] = ' ';
    tz.civil.writeClock(out[15..20], minute);
    assert(out[8] == '-' and out[17] == ':');
    return out;
}

/// The form's start and the timezone select: not set, UTC as EVE time, then each region's
/// zones under its own heading, `name` selected.
fn renderZones(writer: *html.Writer, name: []const u8) html.render.Error!void {
    assert(name.len <= account.timezone_size_max);
    try writer.raw(form_start);
    if (name.len == 0) try writer.raw(selected);
    try writer.raw(option_none_end);
    if (std.mem.eql(u8, name, "UTC")) try writer.raw(selected);
    try writer.raw(option_utc_end);
    inline for (regions) |region| {
        try writer.raw(comptime html.markup("<optgroup label=\"" ++ region.name ++ "\">\n"));
        for (tz.zones.entries[region.first..region.end]) |entry| {
            assert(std.mem.startsWith(u8, entry.name, region.name) and entry.name[region.name.len] == '/');
            try writer.raw(option_start);
            try writer.attribute("value", entry.name);
            if (std.mem.eql(u8, entry.name, name)) try writer.raw(selected);
            try writer.raw(option_middle);
            try writer.text(entry.name[region.name.len + 1 ..]);
            try writer.raw(option_end);
        }
        try writer.raw(optgroup_end);
    }
    assert(writer.context == .text);
}

/// The availability part of the form, holding `availability`, and the page's end.
fn renderPlay(writer: *html.Writer, availability: *const Availability) html.render.Error!void {
    assert(writer.context == .text);
    try writer.raw(play_start);
    if (availability.* == .unset) try writer.raw(checked);
    try writer.raw(play_every);
    const every: ?Window = if (availability.* == .every_day) availability.every_day else null;
    if (every != null) try writer.raw(checked);
    try writer.raw(play_every_start);
    try writeTimeValue(writer, if (every) |window| window.start else null);
    try writer.raw(play_every_end);
    try writeTimeValue(writer, if (every) |window| window.end else null);
    try writer.raw(play_weekday);
    const by_day = availability.* == .per_weekday;
    if (by_day) try writer.raw(checked);
    try writer.raw(play_table);
    inline for (0..days_per_week) |day| {
        const Row = DayRow(day);
        const window: ?Window = if (by_day) availability.per_weekday[day] else null;
        try writer.raw(Row.start);
        try writeTimeValue(writer, if (window) |own| own.start else null);
        try writer.raw(Row.middle);
        try writeTimeValue(writer, if (window) |own| own.end else null);
        try writer.raw(Row.box);
        if (by_day and window == null) try writer.raw(checked);
        try writer.raw(Row.end);
    }
    try writer.raw(form_end);
    assert(writer.context == .text);
}

/// A time input's value: the time, or empty.
fn writeTimeValue(writer: *html.Writer, minute: ?u16) html.render.Error!void {
    assert(writer.context == .tag);
    var text: [time_size]u8 = undefined;
    const before = writer.written().len;
    try writer.attribute("value", if (minute) |value| formatTime(&text, value) else "");
    assert(writer.written().len == before + if (minute == null) " value=\"\"".len else time_value_size);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn testWindow(start: u16, end: u16) Window {
    return Window.init(start, end) catch unreachable;
}

const empty_week = "&start0=&end0=&start1=&end1=&start2=&end2=&start3=&end3=&start4=&end4=&start5=&end5=&start6=&end6=";

test "account page: the form reads a timezone and each kind of availability" {
    const none = try parseForm("timezone=&mode=none&every_start=&every_end=" ++ empty_week);
    try testing.expectEqual(@as(u8, 0), none.timezone.len);
    try testing.expectEqual(Availability.unset, none.availability);
    const every = try parseForm("timezone=Europe%2FLondon&mode=every&every_start=18%3A00&every_end=23%3A30" ++ empty_week);
    try testing.expectEqualStrings("Europe/London", every.timezone.slice());
    try testing.expectEqual(Availability{ .every_day = testWindow(18 * 60, 23 * 60 + 30) }, every.availability);
    // Past midnight, unescaped colons, the whole-day advice, and a name with '-'.
    const late = try parseForm("timezone=America%2FPort-au-Prince&mode=every&every_start=22:15&every_end=01:05");
    try testing.expectEqualStrings("America/Port-au-Prince", late.timezone.slice());
    try testing.expectEqual(Availability{ .every_day = testWindow(22 * 60 + 15, 65) }, late.availability);
    const whole = try parseForm("timezone=UTC&mode=every&every_start=00%3A00&every_end=23%3A59");
    try testing.expectEqual(Availability{ .every_day = testWindow(0, 23 * 60 + 59) }, whole.availability);
    // Ticked days are off whatever their times; empty days are off; the rest are windows.
    const week = try parseForm("timezone=Asia%2FTokyo&mode=weekday&every_start=18%3A00&every_end=" ++
        "&start0=20%3A00&end0=02%3A00&off1=yes&start1=10%3A00&end1=&start2=&end2=" ++
        "&start6=00%3A00&end6=23%3A59");
    var days: [days_per_week]?Window = @splat(null);
    days[0] = testWindow(20 * 60, 2 * 60);
    days[6] = testWindow(0, 23 * 60 + 59);
    try testing.expectEqual(Availability{ .per_weekday = days }, week.availability);
    try testing.expectEqualStrings("Asia/Tokyo", week.timezone.slice());
}

test "account page: a form in any other shape fails with its named error" {
    const cases = [_]struct { body: []const u8, err: FormError }{
        .{ .body = "mode=none", .err = error.FieldMissing },
        .{ .body = "timezone=", .err = error.FieldMissing },
        .{ .body = "timezone=&timezone=&mode=none", .err = error.FieldInvalid },
        .{ .body = "timezone=&mode=none&mode=every", .err = error.FieldInvalid },
        .{ .body = "timezone=&mode=sometimes", .err = error.FieldInvalid },
        .{ .body = "timezone=%G1&mode=none", .err = error.FieldInvalid },
        .{ .body = "timezone=Mars%2FOlympus&mode=none", .err = error.TimezoneUnknown },
        .{ .body = "timezone=europe%2Flondon&mode=none", .err = error.TimezoneUnknown },
        .{ .body = "timezone=" ++ &@as([65]u8, @splat('A')) ++ "&mode=none", .err = error.FieldInvalid },
        .{ .body = "timezone=&mode=every", .err = error.FieldMissing },
        .{ .body = "timezone=&mode=every&every_start=&every_end=", .err = error.FieldMissing },
        .{ .body = "timezone=&mode=every&every_start=18%3A00", .err = error.FieldMissing },
        .{ .body = "timezone=&mode=every&every_end=18%3A00", .err = error.FieldMissing },
        .{ .body = "timezone=&mode=every&every_start=18%3A00&every_end=18%3A00", .err = error.WindowInvalid },
        .{ .body = "timezone=&mode=every&every_start=24%3A00&every_end=01%3A00", .err = error.FieldInvalid },
        .{ .body = "timezone=&mode=every&every_start=18%3A60&every_end=01%3A00", .err = error.FieldInvalid },
        .{ .body = "timezone=&mode=every&every_start=1800&every_end=0100", .err = error.FieldInvalid },
        .{ .body = "timezone=&mode=every&every_start=18%3A00%3A00&every_end=01%3A00", .err = error.FieldInvalid },
        .{ .body = "timezone=&mode=every&every_start=8%3A00&every_end=01%3A00", .err = error.FieldInvalid },
        .{ .body = "timezone=&mode=every&every_start=+8%3A00&every_end=01%3A00", .err = error.FieldInvalid },
        .{ .body = "timezone=&mode=every&every_start=18%3A0a&every_end=01%3A00", .err = error.FieldInvalid },
        .{ .body = "timezone=&mode=weekday&start3=10%3A00", .err = error.FieldMissing },
        .{ .body = "timezone=&mode=weekday&start3=10%3A00&end3=10%3A00", .err = error.WindowInvalid },
        .{ .body = "timezone=&mode=weekday&off2=on", .err = error.FieldInvalid },
        .{ .body = "timezone=&mode=weekday&off2=yes&off2=yes", .err = error.FieldInvalid },
        .{ .body = "timezone=&mode=weekday&start6=10%3A00&start6=11%3A00&end6=12%3A00", .err = error.FieldInvalid },
    };
    for (cases) |case| try testing.expectError(case.err, parseForm(case.body));
    // A mode never reads the fields it doesn't use.
    try testing.expectEqual(Availability.unset, (try parseForm("timezone=&mode=none&every_start=99%3A99&start0=xx")).availability);
    _ = try parseForm("timezone=&mode=every&every_start=01%3A00&every_end=02%3A00&off0=yes&off0=yes");
}

test "account page: this week in EVE time follows the zone's offset on each day" {
    var zone: tz.Zone = undefined;
    try tz.load("America/New_York", &zone);
    // Wednesday 2026-03-11 12:00 UTC: New York moved to EDT on Sunday 03-08 at 07:00 UTC.
    const now: i64 = 1_773_230_400;
    var days: [days_per_week]?Window = @splat(null);
    days[0] = testWindow(1 * 60, 4 * 60); // Sunday 01:00 to 04:00 local: 02:00 to 03:00 never comes.
    days[1] = testWindow(18 * 60, 23 * 60);
    days[6] = testWindow(22 * 60, 2 * 60); // Saturday past midnight.
    const week = try weekInEve(&zone, &.{ .per_weekday = days }, now);
    try testing.expectEqual(tz.civil.daysFromCivil(.{ .year = 2026, .month = 3, .day = 8 }), week.sunday);
    // Sunday 01:00 EST is 06:00 UTC; 04:00 EDT is 08:00 UTC.
    try testing.expectEqual(EveWindow{ .start = 1_772_949_600, .end = 1_772_956_800 }, week.windows[0].?);
    // Monday 18:00 to 23:00 EDT: 22:00 to 03:00 UTC.
    try testing.expectEqual(EveWindow{ .start = 1_773_093_600, .end = 1_773_111_600 }, week.windows[1].?);
    try testing.expectEqual(@as(?EveWindow, null), week.windows[2]);
    // Saturday 03-14 22:00 EDT to Sunday 02:00 EDT: 02:00 to 06:00 UTC on 03-15.
    try testing.expectEqual(EveWindow{ .start = 1_773_540_000, .end = 1_773_554_400 }, week.windows[6].?);
    // Every day, the same: one window on each.
    const every = try weekInEve(&zone, &.{ .every_day = testWindow(18 * 60, 23 * 60) }, now);
    for (every.windows) |window| try testing.expect(window != null);
    try testing.expectEqual(week.windows[1].?, every.windows[1].?);
}

test "account page: a start the clocks skip begins at the change, and a repeated end takes the later" {
    var zone: tz.Zone = undefined;
    try tz.load("Europe/London", &zone);
    // A window wholly inside the hour London skips on Sunday 2026-03-29 comes to nothing.
    const now_spring: i64 = 1_774_785_600; // Sunday 03-29 12:00 UTC.
    const skipped = try weekInEve(&zone, &.{ .every_day = testWindow(60 + 10, 60 + 50) }, now_spring);
    try testing.expectEqual(EveWindow{ .start = 1_774_746_000, .end = 1_774_746_000 }, skipped.windows[0].?);
    // On Sunday 2026-10-25, 01:00 to 02:00 happens twice: the window runs over both.
    const now_autumn: i64 = 1_792_929_600; // Sunday 10-25 12:00 UTC.
    const repeated = try weekInEve(&zone, &.{ .every_day = testWindow(60, 60 + 30) }, now_autumn);
    try testing.expectEqual(EveWindow{ .start = 1_792_886_400, .end = 1_792_891_800 }, repeated.windows[0].?);
}

test "account page: the week is the pilot's local week, and a window past midnight crosses a clock change" {
    const Case = struct { zone: []const u8, now: i64, sunday: tz.civil.Date };
    const cases = [_]Case{
        // Saturday 03-07 22:00 EST in New York, already Sunday 03-08 in UTC.
        .{ .zone = "America/New_York", .now = 1_772_938_800, .sunday = .{ .year = 2026, .month = 3, .day = 1 } },
        // Saturday 03-07 20:00 UTC is Sunday 03-08 05:00 in Tokyo.
        .{ .zone = "Asia/Tokyo", .now = 1_772_913_600, .sunday = .{ .year = 2026, .month = 3, .day = 8 } },
        .{ .zone = "UTC", .now = 1_772_913_600, .sunday = .{ .year = 2026, .month = 3, .day = 1 } },
    };
    const every: Availability = .{ .every_day = testWindow(12 * 60, 13 * 60) };
    for (cases) |case| {
        var zone: tz.Zone = undefined;
        try tz.load(case.zone, &zone);
        const week = try weekInEve(&zone, &every, case.now);
        try testing.expectEqual(tz.civil.daysFromCivil(case.sunday), week.sunday);
    }
    // Saturday 03-07 22:00 EST to Sunday 03:00 EDT, over the 02:00 change: 03:00 to 07:00 UTC.
    var zone: tz.Zone = undefined;
    try tz.load("America/New_York", &zone);
    var days: [days_per_week]?Window = @splat(null);
    days[6] = testWindow(22 * 60, 3 * 60);
    const week = try weekInEve(&zone, &.{ .per_weekday = days }, 1_772_625_600);
    try testing.expectEqual(EveWindow{ .start = 1_772_938_800, .end = 1_772_953_200 }, week.windows[6].?);
    // Southern hemisphere: Sydney leaves daylight saving at 03:00 on Sunday 2026-04-05,
    // so Saturday's 22:00 to 03:00 runs 11:00 to 17:00 UTC, the repeated hour included.
    try tz.load("Australia/Sydney", &zone);
    const sydney = try weekInEve(&zone, &.{ .per_weekday = days }, 1_775_131_200);
    try testing.expectEqual(EveWindow{ .start = 1_775_300_400, .end = 1_775_322_000 }, sydney.windows[6].?);
}

test "account page: a window the clocks skip says so in the week's table" {
    var buffer: [page_size_max]u8 = undefined;
    const skipped: Settings = .{
        .timezone = try account.parseTimezone("Europe/London"),
        .availability = .{ .every_day = testWindow(60 + 10, 60 + 50) },
    };
    const page = try render(&buffer, &.{}, false, &skipped, null, null, 1_774_785_600);
    try testing.expect(std.mem.find(u8, page, "<tr><th>Sunday 2026-03-29</th><td>01:10 to 01:50</td><td>Not this week: the clocks skip it</td></tr>") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><th>Monday 2026-03-30</th><td>01:10 to 01:50</td><td>Mon 2026-03-30 00:10 to Mon 2026-03-30 00:50</td></tr>") != null);
}

/// A rendered page in a buffer of `page_size_max`.
fn renderTest(buffer: *[page_size_max]u8, settings: *const Settings, now: i64) ![]const u8 {
    const page = try render(buffer, &.{}, false, settings, null, null, now);
    try testing.expect(std.mem.startsWith(u8, page, "<!doctype html>"));
    try testing.expect(std.mem.find(u8, page, "<p>You have no leave set.</p>") != null);
    return page;
}

test "account page: a new pilot sees nothing set, UTC as EVE time, and why there is no week" {
    var buffer: [page_size_max]u8 = undefined;
    const page = try renderTest(&buffer, &.{}, 1_773_230_400);
    try testing.expect(std.mem.find(u8, page, "Timezone: <strong>Not set</strong>") != null);
    try testing.expect(std.mem.find(u8, page, "in your timezone: <strong>Not set</strong>") != null);
    try testing.expect(std.mem.find(u8, page, "Pick your timezone") != null);
    try testing.expect(std.mem.find(u8, page, "<option value=\"\" selected>Not set</option>") != null);
    try testing.expect(std.mem.find(u8, page, "<option value=\"UTC\">UTC (EVE time)</option>") != null);
    try testing.expect(std.mem.find(u8, page, "value=\"none\" checked>") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, page, " selected"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, page, " checked"));
    try testing.expect(std.mem.find(u8, page, "For a whole day, enter 00:00 to 23:59, the longest window kept") != null);
    // Every zone but UTC is in its region's group, and every region has one.
    try testing.expectEqual(@as(usize, tz.zones.count), std.mem.count(u8, page, "<option value=\"") - 1);
    try testing.expectEqual(regions.len, std.mem.count(u8, page, "<optgroup label="));
    try testing.expect(std.mem.find(u8, page, "<optgroup label=\"Europe\">\n<option value=\"Europe/Amsterdam\">Amsterdam</option>") != null);
    try testing.expect(std.mem.find(u8, page, "<option value=\"America/Argentina/Buenos_Aires\">Argentina/Buenos_Aires</option>") != null);
    const timezone = try account.parseTimezone("UTC");
    const utc = try renderTest(&buffer, &.{ .timezone = timezone }, 1_773_230_400);
    try testing.expect(std.mem.find(u8, utc, "Timezone: <strong>UTC (EVE time)</strong>") != null);
    try testing.expect(std.mem.find(u8, utc, "<option value=\"UTC\" selected>") != null);
    try testing.expect(std.mem.find(u8, utc, "Say when you usually play") != null);
}

test "account page: saved windows show back in the form and in EVE time" {
    var buffer: [page_size_max]u8 = undefined;
    const every: Settings = .{
        .timezone = try account.parseTimezone("America/New_York"),
        .availability = .{ .every_day = testWindow(18 * 60, 23 * 60) },
    };
    const page = try renderTest(&buffer, &every, 1_773_230_400);
    try testing.expect(std.mem.find(u8, page, "Timezone: <strong>America/New_York</strong>") != null);
    try testing.expect(std.mem.find(u8, page, "<strong>every day, 18:00 to 23:00</strong>") != null);
    try testing.expect(std.mem.find(u8, page, "<option value=\"America/New_York\" selected>New_York</option>") != null);
    try testing.expect(std.mem.find(u8, page, "value=\"every\" checked>") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"every_start\" aria-label=\"Every day from\" value=\"18:00\">") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"every_end\" aria-label=\"Every day until\" value=\"23:00\">") != null);
    // The week before the change is EST, the days after it EDT.
    try testing.expect(std.mem.find(u8, page, "<tr><th>Sunday 2026-03-08</th><td>18:00 to 23:00</td><td>Sun 2026-03-08 22:00 to Mon 2026-03-09 03:00</td></tr>") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><th>Saturday 2026-03-14</th>") != null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, page, " checked") + std.mem.count(u8, page, " selected"));
    var days: [days_per_week]?Window = @splat(null);
    days[2] = testWindow(20 * 60, 2 * 60);
    const by_day: Settings = .{ .timezone = every.timezone, .availability = .{ .per_weekday = days } };
    const week = try renderTest(&buffer, &by_day, 1_773_230_400);
    try testing.expect(std.mem.find(u8, week, "<strong>per weekday</strong></p>\n<ul>\n<li>Sunday: not playing</li>") != null);
    try testing.expect(std.mem.find(u8, week, "<li>Tuesday: 20:00 to 02:00</li>") != null);
    try testing.expect(std.mem.find(u8, week, "value=\"weekday\" checked>") != null);
    try testing.expect(std.mem.find(u8, week, "name=\"start2\" aria-label=\"Tuesday from\" value=\"20:00\">") != null);
    try testing.expect(std.mem.find(u8, week, "name=\"off2\" value=\"yes\" aria-label=\"Tuesday: not playing\">") != null);
    try testing.expect(std.mem.find(u8, week, "name=\"off3\" value=\"yes\" aria-label=\"Wednesday: not playing\" checked>") != null);
    try testing.expectEqual(@as(usize, 7), std.mem.count(u8, week, " checked"));
    try testing.expect(std.mem.find(u8, week, "<td>20:00 to 02:00</td><td>Wed 2026-03-11 00:00 to Wed 2026-03-11 06:00</td>") != null);
    try testing.expectEqual(@as(usize, 6), std.mem.count(u8, week, "<td>Not playing</td><td>Not playing</td>"));
}

test "account page: the longest page fits its bound" {
    var buffer: [page_size_max]u8 = undefined;
    var longest_name: []const u8 = "";
    for (tz.zones.entries) |entry| {
        if (entry.name.len > longest_name.len) longest_name = entry.name;
    }
    const days: [days_per_week]?Window = @splat(testWindow(23 * 60 + 59, 23 * 60 + 58));
    // What leadership sees, every date there: none stands in for a longer word.
    const longest: Settings = .{ .timezone = try account.parseTimezone(longest_name), .availability = .{ .per_weekday = days }, .seen = .{
        .shared = true,
        .in_game = 1_773_230_400,
        .last_login = 1_773_230_400,
        .checkin = 1_773_230_400,
        .since = 1_773_230_400,
    } };
    // A note of quotes, each escaped at the longest, on a leave still to come.
    const quotes: [leave.note_size_max]u8 = @splat('"');
    const note = try leave.parseNote(&quotes);
    const set = try leave.Leave.init(1_773_230_400 + 86_400, 1_773_230_400 + 2 * 86_400, &note, 1_773_230_400);
    // Both contact addresses at their longest, every byte escaped.
    const ampersands: [254]u8 = @splat('&');
    const contact: contact_page.View = .{ .confirmed = &ampersands, .pending = &ampersands, .pending_ends = 1_773_230_400, .removable = true, .choices = .{ .leadership = true, .alerts = true } };
    // Every feature ticked and lacked by 256 characters, ten named with every byte escaped.
    var checklist: setup.Checklist = .{ .ticked = features.known, .characters = 256 };
    for (&checklist.counts) |*count| {
        count.* = .{ .without = 256, .shown = setup.names_shown_max };
        for (&count.names) |*name| {
            @memset(&name.bytes, '\'');
            name.len = @intCast(name.bytes.len);
        }
    }
    const page = try render(&buffer, &checklist, true, &longest, &set, &contact, 1_773_230_400);
    try testing.expect(page.len <= page_size_max);
    try testing.expectEqual(@as(usize, features.all.len * setup.names_shown_max * users.name_size_max), std.mem.count(u8, page, "&#39;"));
    try testing.expect(std.mem.find(u8, page, " and 246 more.</li>") != null);
    try testing.expectEqual(@as(usize, leave.note_size_max), std.mem.count(u8, page, "&quot;"));
    try testing.expectEqual(@as(usize, 2 * 254), std.mem.count(u8, page, "&amp;"));
    try testing.expect(std.mem.find(u8, page, "<a href=\"/privacy\">") != null);
    try testing.expect(std.mem.find(u8, page, ">Cancel</button>") != null);
    // The zones' part of the bound is exact: every option as the bound counts it.
    try testing.expect(std.mem.find(u8, page, "<li>Wednesday: 23:59 to 23:58</li>") != null);
    const select_start = std.mem.find(u8, page, "<optgroup").?;
    const select_end = std.mem.find(u8, page, "</select>").?;
    try testing.expectEqual(@as(usize, zones_size_max), select_end - select_start);
}

test "account page: times and moments are written as before" {
    var time: [time_size]u8 = undefined;
    try testing.expectEqualStrings("23:59", formatTime(&time, 23 * 60 + 59));
    try testing.expectEqualStrings("00:00", formatTime(&time, 0));
    var moment: [moment_size]u8 = undefined;
    try testing.expectEqualStrings("Thu 2026-12-31 04:05", formatMoment(&moment, 1_798_689_900));
}

test "account page: the person sees what leadership sees about them" {
    var buffer: [page_size_max]u8 = undefined;
    const day: i64 = 86_400;
    const now: i64 = 1_797_940_800; // 2026-12-22 12:00 UTC.
    // Shared: a stretch of an hour, none of two yet since recording began.
    const shared: Settings = .{ .seen = .{ .shared = true, .in_game = now - day, .last_login = now - 2 * day, .since = now - 9 * day, .hour_end = now - 3 * day } };
    const page = try render(&buffer, &.{}, false, &shared, null, null, now);
    try testing.expect(std.mem.find(u8, page, "<h2>What leadership sees</h2>") != null);
    try testing.expect(!html.layout.formsNest(page));
    try testing.expect(std.mem.find(u8, page, "<form method=\"get\" action=\"/theme\">") != null);
    try testing.expect(std.mem.find(u8, page, "it is not activity") != null);
    try testing.expect(std.mem.find(u8, page, "<li>Last time in game: <strong>Mon 2026-12-21 12:00</strong></li>\n") != null);
    try testing.expect(std.mem.find(u8, page, "<li>Last sign-in here: <strong>Sun 2026-12-20 12:00</strong></li>\n") != null);
    try testing.expect(std.mem.find(u8, page, "<li>Last check-in email: <strong>none</strong></li>\n") != null);
    try testing.expect(std.mem.find(u8, page, "<li>Last hour in game: <strong>Sat 2026-12-19 12:00</strong></li>\n") != null);
    try testing.expect(std.mem.find(u8, page, "<li>Last two hours in game: <strong>none since Sun 2026-12-13 12:00</strong></li>\n") != null);
    // Not shared: neither the time in game nor the stretches.
    const private: Settings = .{};
    const other = try render(&buffer, &.{}, false, &private, null, null, now);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, other, "<strong>not shared</strong>"));
    try testing.expect(std.mem.find(u8, other, "<li>Last sign-in here: <strong>not since this was recorded</strong></li>") != null);
}
