//! A pilot's timezone and availability (roadmap core 62, storage): what the account page
//! shows and saves, kept on the user's row.
//!
//! Job:
//!   Say what a timezone and an availability may hold, write them in the one form the
//!   users table stores, read them back, and tell whether a pilot usually plays at a given
//!   moment. A timezone is the name of one of the zones built into the binary
//!   (src/tz/zones.zig). An availability is unset, one window for every day, or a window
//!   per weekday with days marked as not playing. A window is two local times to the
//!   minute, a start and an end that differ; an end before the start runs past midnight
//!   into the next day.
//!
//!   Stored, an availability is text: "d HHMM-HHMM" for every day, or "w " and seven items
//!   joined by commas, Sunday first, each "HHMM-HHMM" or "-" for not playing. Unset is
//!   NULL, as is no timezone. Migration 6 checks both shapes, so no statement stores a
//!   value the app would refuse to read back.
//!
//! Inputs:
//!   Values read back from Postgres are untrusted: every check is a named error. One
//!   exception: a well-formed timezone that is no longer built in (a later IANA release
//!   dropped it from zone.tab) reads back as none, so the pilot picks again rather than
//!   meeting an error on every visit.
//!
//! Outputs:
//!   `Settings` (a `Timezone` and an `Availability`), their stored text, the statements
//!   that read and save them, and the job that runs either.
//!
//! Limits: `availability_size_max`, and the zones' `name_size_max`.

const std = @import("std");
const assert = std.debug.assert;
const tz = @import("../tz/root.zig");
const users = @import("root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");

pub const minutes_per_day: u16 = 24 * 60;
pub const days_per_week: u8 = 7;
/// Bytes of a timezone's name: the longest the built-in zones allow. Migration 6 spells it
/// out, since a migration's SQL never changes once applied: a longer name needs a new step.
pub const timezone_size_max: u32 = 64;
/// Bytes of a stored availability: "w " and seven items of nine bytes, six commas between.
pub const availability_size_max: u32 = 2 + days_per_week * item_size + (days_per_week - 1);
/// Bytes of one stored window, "HHMM-HHMM".
const item_size: u32 = 9;

comptime {
    assert(timezone_size_max <= std.math.maxInt(u8));
    assert(timezone_size_max == tz.zones.name_size_max);
    assert(availability_size_max == 71);
}

pub const Error = error{
    /// A timezone read back that no zone name could be: empty, too long, or holding a byte
    /// other than a letter, a digit, '/', '_', '+' or '-'.
    TimezoneInvalid,
    /// A timezone the binary has no zone for.
    TimezoneUnknown,
    /// An availability read back that isn't in its stored form, or a window whose start
    /// and end are the same minute or not times of day.
    AvailabilityInvalid,
};

/// Local times to the minute: `start` until `end`, past midnight when `end < start`.
pub const Window = struct {
    start: u16,
    end: u16,

    pub fn init(start: u16, end: u16) Error!Window {
        if (start >= minutes_per_day or end >= minutes_per_day) return error.AvailabilityInvalid;
        if (start == end) return error.AvailabilityInvalid;
        const window: Window = .{ .start = start, .end = end };
        // The start is in the window and the end never is, on the day it starts.
        assert(window.coversSameDay(start));
        assert(!window.coversSameDay(end));
        return window;
    }

    /// Whether the window covers `minute` of the day it starts on.
    fn coversSameDay(window: Window, minute: u16) bool {
        assert(minute < minutes_per_day);
        assert(window.start != window.end);
        if (window.start < window.end) return window.start <= minute and minute < window.end;
        return minute >= window.start;
    }

    /// Whether the window, started the day before, still covers `minute`.
    fn coversNextDay(window: Window, minute: u16) bool {
        assert(minute < minutes_per_day);
        assert(window.start != window.end);
        return window.end < window.start and minute < window.end;
    }
};

pub const Availability = union(enum) {
    unset,
    every_day: Window,
    /// By `tz.civil.weekday`: 0 is Sunday. Null is a day of not playing.
    per_weekday: [days_per_week]?Window,

    /// The window that starts on `weekday` (0 for Sunday), or null.
    pub fn windowOn(availability: *const Availability, weekday: u8) ?Window {
        assert(weekday < days_per_week);
        const window: ?Window = switch (availability.*) {
            .unset => null,
            .every_day => |every| every,
            .per_weekday => |days| days[weekday],
        };
        assert(window == null or window.?.start != window.?.end);
        return window;
    }
};

/// A timezone's name; a length of 0 means none.
pub const Timezone = struct {
    bytes: [timezone_size_max]u8 = undefined,
    len: u8 = 0,

    /// The name; empty when there is none.
    pub fn slice(timezone: *const Timezone) []const u8 {
        assert(timezone.len <= timezone_size_max);
        assert(timezone.len == 0 or tz.zones.find(timezone.bytes[0..timezone.len]) != null);
        return timezone.bytes[0..timezone.len];
    }
};

pub const Settings = struct {
    timezone: Timezone = .{},
    availability: Availability = .unset,
    /// Read only: what leadership sees about the person. A save ignores it.
    seen: Seen = .{},
};

/// What leadership sees about a person (src/admin/inactivity.zig), shown to the person
/// too: their last time in game, last sign-in here and last check-in email, and the ends
/// of their latest stretches in game of an hour and of two (src/esi/time_in_game.zig)
/// with when recording them began. Times are Unix seconds; the time in game and the
/// stretches are null unless the person shares Last time in game.
pub const Seen = struct {
    shared: bool = false,
    in_game: ?i64 = null,
    last_login: ?i64 = null,
    checkin: ?i64 = null,
    since: ?i64 = null,
    hour_end: ?i64 = null,
    two_hours_end: ?i64 = null,
    /// The last counted fleet the person was in (src/users/fats.zig); null for none.
    fat_last: ?i64 = null,
    /// Fleets counted in each of the last 12 months in EVE time, the oldest first, ending
    /// with the current one.
    fat_months: [fat_months_max]FatMonth = @splat(.{}),
};

pub const fat_months_max: u32 = 12;

pub const FatMonth = struct { year: u16 = 0, month: u8 = 0, count: u32 = 0 };

/// The timezone named `name`, which must be built in; empty is none.
pub fn parseTimezone(name: []const u8) error{TimezoneUnknown}!Timezone {
    var timezone: Timezone = .{};
    if (name.len == 0) return timezone;
    if (tz.zones.find(name) == null) return error.TimezoneUnknown;
    assert(name.len <= timezone_size_max);
    @memcpy(timezone.bytes[0..name.len], name);
    timezone.len = @intCast(name.len);
    assert(std.mem.eql(u8, timezone.slice(), name));
    return timezone;
}

/// Whether `byte` may stand in a zone's name, as migration 6 checks it.
fn isNameByte(byte: u8) bool {
    const allowed = std.ascii.isAlphanumeric(byte) or byte == '/' or byte == '_' or
        byte == '+' or byte == '-';
    // Only ASCII, so a name's bytes and characters agree, and never a space or quote.
    assert(!allowed or byte < 0x80);
    assert(!allowed or (byte != ' ' and byte != '\''));
    return allowed;
}

/// A timezone read back: NULL is none, and so is a well-formed name no longer built in.
pub fn decodeTimezone(field: ?[]const u8) Error!Timezone {
    const name = field orelse return .{};
    if (name.len == 0 or name.len > timezone_size_max) return error.TimezoneInvalid;
    for (name) |byte| if (!isNameByte(byte)) return error.TimezoneInvalid;
    const timezone = parseTimezone(name) catch return .{};
    assert(timezone.len == name.len);
    assert(std.mem.eql(u8, timezone.slice(), name));
    return timezone;
}

/// Writes "HHMM" for `minute`.
fn writeTime(out: *[4]u8, minute: u16) void {
    assert(minute < minutes_per_day);
    const hours = minute / 60;
    const minutes = minute % 60;
    out.* = .{ '0' + @as(u8, @intCast(hours / 10)), '0' + @as(u8, @intCast(hours % 10)), '0' + @as(u8, @intCast(minutes / 10)), '0' + @as(u8, @intCast(minutes % 10)) };
    assert(std.ascii.isDigit(out[0]) and std.ascii.isDigit(out[3]));
}

/// Reads "HHMM" as a minute of the day.
fn readTime(text: *const [4]u8) Error!u16 {
    for (text) |digit| if (!std.ascii.isDigit(digit)) return error.AvailabilityInvalid;
    const hours: u16 = (text[0] - '0') * 10 + (text[1] - '0');
    const minutes: u16 = (text[2] - '0') * 10 + (text[3] - '0');
    if (hours > 23 or minutes > 59) return error.AvailabilityInvalid;
    const minute = hours * 60 + minutes;
    // Written back, the minute gives the same text: one form per time.
    var again: [4]u8 = undefined;
    writeTime(&again, minute);
    assert(std.mem.eql(u8, &again, text));
    assert(minute < minutes_per_day);
    return minute;
}

/// Writes one item, "HHMM-HHMM" or "-", at the start of `out`; returns its length.
fn writeItem(out: []u8, window: ?Window) u32 {
    assert(out.len >= item_size);
    const every = window orelse {
        out[0] = '-';
        return 1;
    };
    assert(every.start != every.end);
    writeTime(out[0..4], every.start);
    out[4] = '-';
    writeTime(out[5..9], every.end);
    return item_size;
}

/// Reads one item, "HHMM-HHMM" or "-" (when `off_allowed`).
fn readItem(text: []const u8, off_allowed: bool) Error!?Window {
    if (off_allowed and std.mem.eql(u8, text, "-")) return null;
    if (text.len != item_size or text[4] != '-') return error.AvailabilityInvalid;
    const window = try Window.init(try readTime(text[0..4]), try readTime(text[5..9]));
    // Written back, the window gives the same text.
    var again: [item_size]u8 = undefined;
    assert(writeItem(&again, window) == item_size);
    assert(std.mem.eql(u8, &again, text));
    return window;
}

/// The stored text of a set availability, written into `out`; unset has none (NULL).
pub fn encodeAvailability(availability: *const Availability, out: *[availability_size_max]u8) []const u8 {
    assert(availability.* != .unset);
    var length: u32 = 2;
    switch (availability.*) {
        .unset => unreachable,
        .every_day => |every| {
            out[0..2].* = "d ".*;
            length += writeItem(out[length..], every);
        },
        .per_weekday => |days| {
            out[0..2].* = "w ".*;
            for (days, 0..) |day, weekday| {
                if (weekday > 0) {
                    out[length] = ',';
                    length += 1;
                }
                length += writeItem(out[length..], day);
            }
        },
    }
    assert(length <= availability_size_max);
    assert(length >= 2 + days_per_week * 2 - 1 or availability.* == .every_day);
    return out[0..length];
}

/// An availability read back: NULL is unset; anything else must be in its stored form.
pub fn decodeAvailability(field: ?[]const u8) Error!Availability {
    const text = field orelse return .unset;
    if (text.len < 2 or text.len > availability_size_max) return error.AvailabilityInvalid;
    const items = text[2..];
    if (std.mem.eql(u8, text[0..2], "d ")) {
        const every = (try readItem(items, false)).?;
        assert(text.len == 2 + item_size);
        assert(every.start != every.end);
        return .{ .every_day = every };
    }
    if (!std.mem.eql(u8, text[0..2], "w ")) return error.AvailabilityInvalid;
    var days: [days_per_week]?Window = @splat(null);
    var parts = std.mem.splitScalar(u8, items, ',');
    for (&days) |*day| {
        day.* = try readItem(parts.next() orelse return error.AvailabilityInvalid, true);
    }
    if (parts.next() != null) return error.AvailabilityInvalid;
    // Seven items: at least one byte each and the six commas between.
    assert(text.len >= 2 + 2 * days_per_week - 1);
    assert(std.mem.count(u8, items, ",") == days_per_week - 1);
    return .{ .per_weekday = days };
}

/// Whether a pilot with `availability` in `zone` usually plays at UTC second `time`: the
/// window that starts on the local day covers the local minute, or the day before's
/// window runs past midnight over it. Unset never plays. Local time comes from the zone's
/// offset at that second, so a window keeps its local hours across daylight-saving
/// changes, and the hour clocks skip is never played.
pub fn playingAt(zone: *const tz.Zone, availability: *const Availability, time: i64) tz.convert.Error!bool {
    assert(zone.type_count >= 1);
    if (availability.* == .unset) return false;
    const local_type = try tz.convert.localType(zone, time);
    const local = time + local_type.utoff;
    const days = @divFloor(local, tz.civil.seconds_per_day);
    const minute: u16 = @intCast(@divFloor(local - days * tz.civil.seconds_per_day, 60));
    assert(local >= days * tz.civil.seconds_per_day);
    const today = tz.civil.weekday(days);
    const yesterday = (today + days_per_week - 1) % days_per_week;
    assert(yesterday != today and yesterday < days_per_week);
    if (availability.windowOn(today)) |window| {
        if (window.coversSameDay(minute)) return true;
    }
    const before = availability.windowOn(yesterday) orelse return false;
    return before.coversNextDay(minute);
}

/// One local time, "([01][0-9]|2[0-3])[0-5][0-9]", and one window or a day off, as
/// migration 6's checks spell them.
const time_pattern = "([01][0-9]|2[0-3])[0-5][0-9]";
const window_pattern = time_pattern ++ "-" ++ time_pattern;
const day_pattern = "(-|" ++ window_pattern ++ ")";

/// A window whose start and end are the same time, after the space or comma before it.
const same_pattern = "[ ,]([0-9]{4})-\\1(,|$)";

/// Migration 6: each user's timezone and availability, NULL until the pilot sets them.
/// The checks repeat the app's shapes (above), a window's differing start and end
/// included, so no statement stores a value the app would refuse to read back.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE users
    \\    ADD COLUMN timezone text
    \\        CHECK (timezone IS NULL OR (octet_length(timezone) BETWEEN 1 AND 64
    \\            AND timezone ~ '^[A-Za-z0-9/_+-]+$')),
    \\    ADD COLUMN availability text
    \\        CHECK (availability IS NULL OR (availability ~ '^(d {s}|w {s}(,{s}){{6}})$'
    \\            AND availability !~ '{s}'))
, .{ window_pattern, day_pattern, day_pattern, same_pattern });

/// The timezone and availability of user `$1`; no row when Postgres holds no such user.
pub const ReadAccount = query.Statement(std.fmt.comptimePrint(
    "SELECT u.timezone, u.availability, extract(epoch FROM u.last_login_at)::int8, extract(epoch FROM u.last_checkin_at)::int8, " ++
        "s.shared, CASE WHEN s.shared THEN (SELECT extract(epoch FROM max(o.seen_at))::int8 FROM characters c " ++
        "JOIN character_online o ON o.character_id = c.character_id WHERE c.user_id = u.id) END, " ++
        "CASE WHEN s.shared THEN extract(epoch FROM ti.since_at)::int8 END, CASE WHEN s.shared THEN extract(epoch FROM ti.hour_end)::int8 END, " ++
        "CASE WHEN s.shared THEN extract(epoch FROM ti.two_hours_end)::int8 END, " ++
        "(SELECT extract(epoch FROM max(m.recorded_at))::int8 FROM fleet_members m WHERE m.user_id = u.id), " ++
        "(SELECT string_agg(to_char(g.start, 'YYYY-MM') || ':' || (SELECT count(*) FROM fleet_members m WHERE m.user_id = u.id " ++
        "AND m.recorded_at >= g.start AT TIME ZONE 'UTC' AND m.recorded_at < (g.start + interval '1 month') AT TIME ZONE 'UTC'), ',' ORDER BY g.start) " ++
        "FROM generate_series(date_trunc('month', now() AT TIME ZONE 'UTC') - interval '11 months', date_trunc('month', now() AT TIME ZONE 'UTC'), " ++
        "interval '1 month') g(start)) FROM users u " ++
        "CROSS JOIN LATERAL (SELECT EXISTS (SELECT 1 FROM user_features f WHERE f.user_id = u.id AND f.feature = {d}) AS shared) s " ++
        "LEFT JOIN user_time_in_game ti ON ti.user_id = u.id WHERE u.id = $1",
    .{@import("../esi/online.zig").feature_id},
), &.{.int8}, &.{ .text, .text, .int8, .int8, .bool, .int8, .int8, .int8, .int8, .int8, .text });

/// Saves user `$1`'s timezone (`$2`) and availability (`$3`), NULL for none; returns the
/// user's ID, or no row when Postgres holds no such user.
pub const SaveAccount = query.Statement(
    "UPDATE users SET timezone = $2, availability = $3 WHERE id = $1 RETURNING id",
    &.{ .int8, .text, .text },
    &.{.int8},
);

/// `SaveAccount`'s parameters, pointing into `settings` and `availability_text`.
pub fn saveParameters(
    user: users.UserId,
    settings: *const Settings,
    availability_text: *[availability_size_max]u8,
) users.Error!SaveAccount.Parameters {
    assert(user > 0);
    assert(settings.timezone.len <= timezone_size_max);
    const id = (try users.listParameters(user))[0];
    const timezone = settings.timezone.slice();
    const parameters: SaveAccount.Parameters = .{
        id,
        if (timezone.len == 0) null else .{ .text = timezone },
        if (settings.availability == .unset) null else .{ .text = encodeAvailability(&settings.availability, availability_text) },
    };
    assert((parameters[1] == null) == (settings.timezone.len == 0));
    assert((parameters[2] == null) == (settings.availability == .unset));
    return parameters;
}

pub const JobError = users.Error || query.Error || Error || error{
    /// A time read back that isn't a non-negative int8, a flag that isn't a bool, or a
    /// time in game or a stretch with nothing shared.
    SeenInvalid,
    /// The statement returned more than its one row.
    RowsTooMany,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

/// What the job does: read the user's settings for the page, or save the page's.
pub const Action = enum(u8) { read, save };

fn decodeSeenTime(field: ?[]const u8) JobError!?i64 {
    const bytes = field orelse return null;
    const time = query.decodeInt(i64, bytes) catch return error.SeenInvalid;
    if (time < 0 or time > constants_time_max) return error.SeenInvalid;
    return time;
}

/// The latest Unix second a time read back may name: the year 9999.
const constants_time_max: i64 = 253_402_300_799;

/// `ReadAccount`'s columns after the availability: what leadership sees.
fn decodeSeen(row: *query.Row) JobError!Seen {
    var seen: Seen = .{};
    seen.last_login = try decodeSeenTime(try row.field());
    seen.checkin = try decodeSeenTime(try row.field());
    seen.shared = query.decodeBool((try row.field()) orelse return error.SeenInvalid) catch return error.SeenInvalid;
    seen.in_game = try decodeSeenTime(try row.field());
    seen.since = try decodeSeenTime(try row.field());
    seen.hour_end = try decodeSeenTime(try row.field());
    seen.two_hours_end = try decodeSeenTime(try row.field());
    const stretches = seen.hour_end != null or seen.two_hours_end != null;
    if (!seen.shared and (seen.in_game != null or seen.since != null)) return error.SeenInvalid;
    if (stretches and seen.since == null) return error.SeenInvalid;
    seen.fat_last = try decodeSeenTime(try row.field());
    if (try row.field()) |months| try decodeFatMonths(months, &seen.fat_months);
    // Every column of the statement was read.
    assert(row.taken == row.columns);
    assert(row.columns == ReadAccount.column_types.len);
    return seen;
}

/// `ReadAccount`'s months of fleets: "YYYY-MM:count" 12 times, joined by commas, oldest
/// first. A read without it (the stand-in) leaves every month at none.
fn decodeFatMonths(text: []const u8, out: *[fat_months_max]FatMonth) JobError!void {
    assert(out.len == fat_months_max);
    var entries = std.mem.splitScalar(u8, text, ',');
    var count: u32 = 0;
    while (entries.next()) |entry| : (count += 1) {
        if (count == fat_months_max) return error.SeenInvalid;
        if (entry.len < 9 or entry.len > 18 or entry[4] != '-' or entry[7] != ':') return error.SeenInvalid;
        const year = std.fmt.parseUnsigned(u16, entry[0..4], 10) catch return error.SeenInvalid;
        const month = std.fmt.parseUnsigned(u8, entry[5..7], 10) catch return error.SeenInvalid;
        const fleets = std.fmt.parseUnsigned(u32, entry[8..], 10) catch return error.SeenInvalid;
        if (month < 1 or month > 12 or year < 2000) return error.SeenInvalid;
        out[count] = .{ .year = year, .month = month, .count = fleets };
    }
    if (count != fat_months_max) return error.SeenInvalid;
    assert(out[fat_months_max - 1].month >= 1);
}

/// One Postgres job that runs `ReadAccount` or `SaveAccount` for one user. Like the
/// choice job (choose.zig), it is a driver `Exchange` whose context is this struct: it
/// must stay where it is until the driver hands back its end. A user Postgres doesn't hold
/// returns no row, and the job ends with `found` false, not an error.
pub const Job = struct {
    action: Action,
    user: users.UserId,
    /// For `read`, what came back once found; for `save`, what it saves.
    settings: Settings = .{},
    availability_text: [availability_size_max]u8 = undefined,
    query: query.Query = undefined,
    rows: u8 = 0,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?JobError = null,

    pub fn initRead(user: users.UserId) Job {
        assert(user > 0 and user <= std.math.maxInt(i64));
        const job: Job = .{ .action = .read, .user = user };
        assert(job.settings.availability == .unset and job.settings.timezone.len == 0);
        return job;
    }

    pub fn initSave(user: users.UserId, settings: *const Settings) Job {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(settings.timezone.len <= timezone_size_max);
        return .{ .action = .save, .user = user, .settings = settings.* };
    }

    /// The job to submit. `self` must stay put until the driver ends it.
    pub fn exchange(self: *Job) driver.Exchange {
        assert(!self.done and self.rows == 0);
        assert(self.failure == null);
        return .{ .context = self, .start = start, .receive = receive };
    }

    /// Whether Postgres held the user, once the job ended well: the settings were read or
    /// saved.
    pub fn found(self: *const Job) bool {
        assert(self.done and self.failure == null);
        assert(self.rows <= 1);
        return self.rows == 1;
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(!self.done and self.rows == 0);
        self.query = self.startQuery(writer) catch |err| return self.fail(err);
        assert(self.query.state == .awaiting_parse);
        assert(writer.written().len > 0);
    }

    /// Writes the action's statement; the save's parameters point into `self`, which stays
    /// put while the writer holds them.
    fn startQuery(self: *Job, writer: *wire.Writer) JobError!query.Query {
        assert(!self.done and self.rows == 0);
        assert(self.action == .save or self.settings.availability == .unset);
        switch (self.action) {
            .read => {
                const parameters: ReadAccount.Parameters = try users.listParameters(self.user);
                return query.startExtended(writer, ReadAccount, &parameters);
            },
            .save => {
                const parameters = try saveParameters(self.user, &self.settings, &self.availability_text);
                return query.startExtended(writer, SaveAccount, &parameters);
            },
        }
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

    /// The one row: the settings read, or the saved user's ID, which must be the job's.
    fn takeRow(self: *Job, row: *query.Row) JobError!void {
        assert(!self.done);
        assert(self.rows <= 1);
        if (self.rows > 0) return error.RowsTooMany;
        switch (self.action) {
            .read => {
                const timezone = try decodeTimezone(try row.field());
                const availability = try decodeAvailability(try row.field());
                self.settings = .{ .timezone = timezone, .availability = availability, .seen = try decodeSeen(row) };
            },
            .save => {
                const bytes = (try row.field()) orelse return error.UserIdInvalid;
                const id = query.decodeInt(i64, bytes) catch return error.UserIdInvalid;
                if (id <= 0 or @as(u64, @intCast(id)) != self.user) return error.UserIdInvalid;
            },
        }
        // A read's settings are whole: a timezone, if any, is built in.
        assert(self.action == .save or self.settings.timezone.len == 0 or
            tz.zones.find(self.settings.timezone.slice()) != null);
        self.rows = 1;
    }

    fn fail(self: *Job, err: JobError) error{ExchangeFailed} {
        assert(self.failure == null);
        assert(!self.done);
        self.failure = err;
        return error.ExchangeFailed;
    }
};

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const stand_in = @import("../pg/stand_in.zig");

fn testWindow(start: u16, end: u16) Window {
    return Window.init(start, end) catch unreachable;
}

test "account: an availability's stored text is one form, and it reads back as it was" {
    var buffer: [availability_size_max]u8 = undefined;
    const evening: Availability = .{ .every_day = testWindow(18 * 60, 23 * 60) };
    try testing.expectEqualStrings("d 1800-2300", encodeAvailability(&evening, &buffer));
    try testing.expectEqual(evening, try decodeAvailability("d 1800-2300"));
    // Past midnight, to the minute.
    const late: Availability = .{ .every_day = testWindow(22 * 60 + 15, 1 * 60 + 5) };
    try testing.expectEqualStrings("d 2215-0105", encodeAvailability(&late, &buffer));
    try testing.expectEqual(late, try decodeAvailability("d 2215-0105"));
    var days: [days_per_week]?Window = @splat(null);
    days[0] = testWindow(0, minutes_per_day - 1);
    days[5] = testWindow(20 * 60, 2 * 60);
    days[6] = testWindow(23 * 60 + 59, 0);
    const week: Availability = .{ .per_weekday = days };
    const text = "w 0000-2359,-,-,-,-,2000-0200,2359-0000";
    try testing.expectEqualStrings(text, encodeAvailability(&week, &buffer));
    try testing.expectEqual(week, try decodeAvailability(text));
    // Every day off, and every day at its longest.
    const never: Availability = .{ .per_weekday = @splat(null) };
    try testing.expectEqualStrings("w -,-,-,-,-,-,-", encodeAvailability(&never, &buffer));
    try testing.expectEqual(never, try decodeAvailability("w -,-,-,-,-,-,-"));
    const busy: Availability = .{ .per_weekday = @splat(testWindow(1, 0)) };
    try testing.expectEqual(@as(usize, availability_size_max), encodeAvailability(&busy, &buffer).len);
    try testing.expectEqual(busy, try decodeAvailability(encodeAvailability(&busy, &buffer)));
    try testing.expectEqual(Availability.unset, try decodeAvailability(null));
}

test "account: an availability read back in any other form fails with its named error" {
    const bad = [_][]const u8{
        "",                                                                         "d",                "d ",
        "d 1800-1800",                                                              "d 2400-0100",      "d 1860-2300",
        "d 1800-2300 ",                                                             " d 1800-2300",     "d 1800_2300",
        "d 18:0-2300",                                                              "d -",              "x 1800-2300",
        "D 1800-2300",                                                              "w 1800-2300",      "w -,-,-,-,-,-",
        "w -,-,-,-,-,-,-,-",                                                        "w -,-,-,-,-,-,-,", "w ,-,-,-,-,-,-",
        "w -,-,-,-,-,-,0000-0000",                                                  "w -,-,-,-,-,-,--", "d 1800-2300,-",
        "w 0001-0000,0001-0000,0001-0000,0001-0000,0001-0000,0001-0000,0001-0000,", "d +800-2300",
    };
    for (bad) |text| try testing.expectError(error.AvailabilityInvalid, decodeAvailability(text));
    try testing.expectError(error.AvailabilityInvalid, Window.init(0, minutes_per_day));
    try testing.expectError(error.AvailabilityInvalid, Window.init(minutes_per_day, 0));
    try testing.expectError(error.AvailabilityInvalid, Window.init(600, 600));
}

test "account: a timezone is a built-in zone, and one read back is checked" {
    try testing.expectEqualStrings("Europe/London", (try parseTimezone("Europe/London")).slice());
    try testing.expectEqual(@as(u8, 0), (try parseTimezone("")).len);
    try testing.expectError(error.TimezoneUnknown, parseTimezone("Mars/Olympus_Mons"));
    try testing.expectError(error.TimezoneUnknown, parseTimezone("europe/london"));
    try testing.expectEqualStrings("America/Argentina/Buenos_Aires", (try decodeTimezone("America/Argentina/Buenos_Aires")).slice());
    try testing.expectEqual(@as(u8, 0), (try decodeTimezone(null)).len);
    // Well formed but not built in: none, so the pilot picks again.
    try testing.expectEqual(@as(u8, 0), (try decodeTimezone("Mars/Olympus_Mons")).len);
    const too_long: [timezone_size_max + 1]u8 = @splat('A');
    for ([_][]const u8{ "", "Europe/London ", "Europe\\London", "Europe/Lon\x00don", "Zürich", &too_long }) |name| {
        try testing.expectError(error.TimezoneInvalid, decodeTimezone(name));
    }
    // Every built-in name passes the checks migration 6 repeats.
    for (tz.zones.entries) |entry| {
        try testing.expectEqualStrings(entry.name, (try decodeTimezone(entry.name)).slice());
    }
}

test "account: migration 6 checks both columns' shapes" {
    try testing.expect(std.mem.startsWith(u8, schema_sql, "ALTER TABLE users\n    ADD COLUMN timezone text"));
    try testing.expect(std.mem.find(u8, schema_sql, "octet_length(timezone) BETWEEN 1 AND 64\n") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "AND availability !~ '[ ,]([0-9]{4})-\\1(,|$)'") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "timezone ~ '^[A-Za-z0-9/_+-]+$'") != null);
    const time = "([01][0-9]|2[0-3])[0-5][0-9]";
    const shape = "availability ~ '^(d " ++ time ++ "-" ++ time ++ "|w (-|" ++ time ++ "-" ++ time ++
        ")(,(-|" ++ time ++ "-" ++ time ++ ")){6})$'";
    try testing.expect(std.mem.find(u8, schema_sql, shape) != null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, schema_sql, "IS NULL OR"));
}

const Moment = struct { time: i64, playing: bool };

fn expectMoments(zone_name: []const u8, availability: *const Availability, moments: []const Moment) !void {
    var zone: tz.Zone = undefined;
    try tz.load(zone_name, &zone);
    for (moments) |moment| {
        try testing.expectEqual(moment.playing, try playingAt(&zone, availability, moment.time));
    }
}

test "account: a window keeps its local hours across a daylight-saving change" {
    // 18:00 to 23:00 every day in New York, which moved to EDT on 2026-03-08.
    const evening: Availability = .{ .every_day = testWindow(18 * 60, 23 * 60) };
    try expectMoments("America/New_York", &evening, &.{
        .{ .time = 1_772_926_200, .playing = true }, // Sat 03-07 18:30 EST, 23:30 UTC.
        .{ .time = 1_772_922_600, .playing = false }, // Sat 03-07 17:30 EST, 22:30 UTC.
        .{ .time = 1_773_095_400, .playing = true }, // Mon 03-09 18:30 EDT, 22:30 UTC.
        .{ .time = 1_773_093_600, .playing = true }, // Mon 03-09 18:00 EDT: the start counts.
        .{ .time = 1_773_093_540, .playing = false }, // 17:59 EDT.
        .{ .time = 1_773_111_540, .playing = true }, // 22:59 EDT.
        .{ .time = 1_773_111_600, .playing = false }, // 23:00 EDT: the end doesn't.
    });
    const unset: Availability = .unset;
    try expectMoments("America/New_York", &unset, &.{.{ .time = 1_772_926_200, .playing = false }});
}

test "account: a window past midnight covers the next day, across the week's end and a clock change" {
    // Saturdays only, 22:00 to 03:00, in London, which moved to BST at 01:00 UTC on Sunday
    // 2026-03-29; Sunday's own day is off, so only Saturday's window can cover it.
    var days: [days_per_week]?Window = @splat(null);
    days[6] = testWindow(22 * 60, 3 * 60);
    const saturday: Availability = .{ .per_weekday = days };
    try expectMoments("Europe/London", &saturday, &.{
        .{ .time = 1_774_735_140, .playing = false }, // Sat 21:59 GMT.
        .{ .time = 1_774_735_200, .playing = true }, // Sat 22:00 GMT.
        .{ .time = 1_774_744_200, .playing = true }, // Sun 00:30 GMT.
        .{ .time = 1_774_747_800, .playing = true }, // Sun 02:30 BST, 01:30 UTC.
        .{ .time = 1_774_749_600, .playing = false }, // Sun 03:00 BST: the end.
        .{ .time = 1_774_735_200 - 7 * 86_400 + 3600 * 5, .playing = false }, // Sun 03-22 03:00 GMT.
        .{ .time = 1_774_735_200 + 86_400, .playing = false }, // Sun 23:00 BST: Sunday is off.
    });
    try testing.expectEqual(@as(?Window, null), saturday.windowOn(0));
    try testing.expectEqual(days[6], saturday.windowOn(6));
}

test "account: the hour clocks set back plays twice, and the hour they skip never plays" {
    // London: BST ends at 01:00 UTC on 2026-10-25 and starts at 01:00 UTC on 2026-03-29.
    const one_to_two: Availability = .{ .every_day = testWindow(1 * 60, 2 * 60) };
    try expectMoments("Europe/London", &one_to_two, &.{
        .{ .time = 1_792_888_200, .playing = true }, // 01:30 BST, 00:30 UTC.
        .{ .time = 1_792_891_800, .playing = true }, // 01:30 GMT, 01:30 UTC: again.
        .{ .time = 1_792_893_600, .playing = false }, // 02:00 GMT.
    });
    const half_past: Availability = .{ .every_day = testWindow(30, 90) };
    try expectMoments("Europe/London", &half_past, &.{
        .{ .time = 1_774_745_999, .playing = true }, // 00:59:59 GMT.
        .{ .time = 1_774_746_000, .playing = false }, // 02:00 BST: 01:00 to 01:30 never comes.
    });
}

const options: stand_in.Options = .{ .user = "app", .database = "coalition", .password = "pencil" };

/// Runs `job` against a logged-in stand-in holding `store`.
fn runJob(store: *stand_in.Users, job: *Job) error{ExchangeFailed}!void {
    var schema: u32 = 0;
    var server = stand_in.StandIn.init(options, &schema);
    server.state = .ready;
    server.users = store;
    var sent: [2048]u8 = undefined;
    var writer: wire.Writer = .init(&sent);
    const exchange = job.exchange();
    try exchange.start(exchange.context, &writer);
    var answer: [1024]u8 = undefined;
    var output: stand_in.Output = .{ .buffer = &answer };
    const taken = server.feed(writer.written(), &output) catch unreachable;
    assert(taken == writer.written().len);
    var position: u32 = 0;
    while (position < output.length) {
        const frame = wire.decodeFrame(answer[position..output.length]) catch unreachable;
        position += @intCast(frame.consumed);
        const step = try exchange.receive(exchange.context, frame, &writer);
        if (step == .done) return assert(position == output.length);
    }
    unreachable; // The stand-in answers every statement to its ReadyForQuery.
}

fn readBack(store: *stand_in.Users, user: users.UserId) !Settings {
    var job: Job = .initRead(user);
    try runJob(store, &job);
    try testing.expect(job.found());
    return job.settings;
}

test "account job: a new user has neither, and what is saved reads back" {
    var store: stand_in.Users = .{};
    const user: users.UserId = @intCast(store.newUser(90000001).?);
    const fresh = try readBack(&store, user);
    try testing.expectEqual(@as(u8, 0), fresh.timezone.len);
    try testing.expectEqual(Availability.unset, fresh.availability);
    var days: [days_per_week]?Window = @splat(null);
    days[5] = testWindow(20 * 60, 2 * 60);
    const wanted: Settings = .{ .timezone = try parseTimezone("Europe/Berlin"), .availability = .{ .per_weekday = days } };
    var save: Job = .initSave(user, &wanted);
    try runJob(&store, &save);
    try testing.expect(save.found());
    try testing.expectEqualStrings("w -,-,-,-,-,2000-0200,-", store.userRow(@intCast(user)).?.availabilitySlice().?);
    const read = try readBack(&store, user);
    try testing.expectEqualStrings("Europe/Berlin", read.timezone.slice());
    try testing.expectEqual(wanted.availability, read.availability);
    // Saving none clears both columns to NULL.
    var clear: Job = .initSave(user, &.{});
    try runJob(&store, &clear);
    try testing.expect(clear.found());
    try testing.expect(store.userRow(@intCast(user)).?.timezoneSlice() == null);
    try testing.expect(store.userRow(@intCast(user)).?.availabilitySlice() == null);
}

test "account job: a user Postgres doesn't hold is not found, and a refusal keeps its SQLSTATE" {
    var store: stand_in.Users = .{};
    const user: users.UserId = @intCast(store.newUser(90000001).?);
    var read: Job = .initRead(user + 1);
    try runJob(&store, &read);
    try testing.expect(!read.found());
    const wanted: Settings = .{ .timezone = try parseTimezone("UTC"), .availability = .{ .every_day = testWindow(0, 60) } };
    var save: Job = .initSave(user + 1, &wanted);
    try runJob(&store, &save);
    try testing.expect(!save.found());
    try testing.expect(store.userRow(@intCast(user)).?.timezoneSlice() == null);
    store.refuse_account = true;
    var refused: Job = .initSave(user, &wanted);
    try runJob(&store, &refused);
    try testing.expectEqual(@as(?JobError, error.QueryRefused), refused.failure);
    try testing.expectEqualStrings("57014", &refused.sqlstate.?);
    try testing.expect(store.userRow(@intCast(user)).?.timezoneSlice() == null);
}

test "account job: a stored value the app refuses, another user's ID or a second row fails the job" {
    var store: stand_in.Users = .{};
    const user: users.UserId = @intCast(store.newUser(90000001).?);
    const row = store.userRow(@intCast(user)).?;
    const stored = "d 1800-1800";
    @memcpy(row.availability[0..stored.len], stored);
    row.availability_len = stored.len;
    var read: Job = .initRead(user);
    try testing.expectError(error.ExchangeFailed, runJob(&store, &read));
    try testing.expectEqual(@as(?JobError, error.AvailabilityInvalid), read.failure);
    var bytes: [32]u8 = undefined;
    var save: Job = .initSave(user, &.{});
    var other = idRow(&bytes, @intCast(user + 1));
    try testing.expectError(error.UserIdInvalid, save.takeRow(&other));
    var own = idRow(&bytes, @intCast(user));
    try save.takeRow(&own);
    var second = idRow(&bytes, @intCast(user));
    try testing.expectError(error.RowsTooMany, save.takeRow(&second));
}

/// A DataRow's body with the one int8 column, as `query.Row` reads it.
fn idRow(buffer: *[32]u8, id: i64) query.Row {
    std.mem.writeInt(i16, buffer[0..2], 1, .big);
    std.mem.writeInt(i32, buffer[2..6], 8, .big);
    std.mem.writeInt(i64, buffer[6..14], id, .big);
    return .{ .reader = .{ .body = buffer[0..14], .position = 2 }, .columns = 1 };
}

/// Sends `SaveAccount` with raw values to a stand-in holding `store`, as a statement that
/// skipped the app's checks would; whether migration 6's checks refused it (23514).
fn saveRefused(store: *stand_in.Users, user: i64, timezone: ?[]const u8, availability: ?[]const u8) !bool {
    var schema: u32 = 0;
    var server = stand_in.StandIn.init(options, &schema);
    server.state = .ready;
    server.users = store;
    var sent: [2048]u8 = undefined;
    var writer: wire.Writer = .init(&sent);
    const parameters: SaveAccount.Parameters = .{
        .{ .int8 = user },
        if (timezone) |text| .{ .text = text } else null,
        if (availability) |text| .{ .text = text } else null,
    };
    _ = try query.startExtended(&writer, SaveAccount, &parameters);
    var answer: [1024]u8 = undefined;
    var output: stand_in.Output = .{ .buffer = &answer };
    _ = try server.feed(writer.written(), &output);
    return std.mem.find(u8, answer[0..output.length], "C23514") != null;
}

test "account job: the stand-in makes migration 6's checks, so a value the app refuses is never stored" {
    var store: stand_in.Users = .{};
    const user = store.newUser(90000001).?;
    const refused = [_][2]?[]const u8{
        .{ "", null },              .{ "Europe/Lon don", null },
        .{ "Zürich", null },
        .{ null, "" },              .{ null, "d 1800-1800" },
        .{ null, "d 2400-0100" },   .{ null, "w -,-,-,-,-,-,0000-0000" },
        .{ null, "w -,-,-,-,-,-" }, .{ null, "w -,-,-,-,-,-,-,-" },
        .{ null, "x 1800-2300" },   .{ null, "d 1800-2300 " },
    };
    for (refused) |pair| {
        try testing.expect(try saveRefused(&store, user, pair[0], pair[1]));
        try testing.expect(store.userRow(user).?.timezoneSlice() == null);
        try testing.expect(store.userRow(user).?.availabilitySlice() == null);
    }
    // What the app writes passes, and so do NULLs.
    try testing.expect(!try saveRefused(&store, user, "Europe/London", "w 0000-2359,-,-,-,-,2000-0200,2359-0000"));
    try testing.expectEqualStrings("Europe/London", store.userRow(user).?.timezoneSlice().?);
    try testing.expect(!try saveRefused(&store, user, null, null));
    try testing.expect(store.userRow(user).?.timezoneSlice() == null);
}

/// A row of `ReadAccount`'s seven columns after the availability: the sign-in and the
/// check-in, a flag byte, then the time in game, since, and the two stretches' ends.
fn seenRow(bytes: *[512]u8, times: [6]?i64, flag: u8) query.Row {
    return seenFatRow(bytes, times, flag, null, null);
}

/// A row of what leadership sees, with the last fleet and the months' text.
fn seenFatRow(bytes: *[512]u8, times: [6]?i64, flag: u8, fat_last: ?i64, months: ?[]const u8) query.Row {
    var writer: std.Io.Writer = .fixed(bytes);
    writer.writeInt(i16, 11, .big) catch unreachable;
    for (times ++ [_]?i64{fat_last}, 0..) |time, at| {
        if (at == 2) {
            writer.writeInt(i32, 1, .big) catch unreachable;
            writer.writeByte(flag) catch unreachable;
        }
        if (time) |value| {
            writer.writeInt(i32, 8, .big) catch unreachable;
            writer.writeInt(i64, value, .big) catch unreachable;
        } else writer.writeInt(i32, -1, .big) catch unreachable;
    }
    if (months) |text| {
        writer.writeInt(i32, @intCast(text.len), .big) catch unreachable;
        writer.writeAll(text) catch unreachable;
    } else writer.writeInt(i32, -1, .big) catch unreachable;
    // The timezone and availability count as taken already.
    var row: query.Row = .{ .reader = .init(writer.buffered()), .columns = 11, .taken = 2 };
    _ = row.reader.int16() catch unreachable;
    return row;
}

test "account: the last fleet and 12 months of fleets are read back, and a bad month is refused" {
    var bytes: [512]u8 = undefined;
    const year = "2026-02:0,2026-03:1,2026-04:0,2026-05:0,2026-06:0,2026-07:0,2026-08:0,2026-09:0,2026-10:0,2026-11:0,2026-12:4,2027-01:2";
    var row = seenFatRow(&bytes, .{ null, null, null, null, null, null }, 0, 1_767_225_600, year);
    const seen = try decodeSeen(&row);
    try testing.expectEqual(@as(?i64, 1_767_225_600), seen.fat_last);
    try testing.expectEqual(FatMonth{ .year = 2026, .month = 3, .count = 1 }, seen.fat_months[1]);
    try testing.expectEqual(FatMonth{ .year = 2027, .month = 1, .count = 2 }, seen.fat_months[11]);
    row = seenFatRow(&bytes, .{ null, null, null, null, null, null }, 0, null, "2026-02:0");
    try testing.expectError(error.SeenInvalid, decodeSeen(&row));
    row = seenFatRow(&bytes, .{ null, null, null, null, null, null }, 0, null, year ++ ",2027-02:0");
    try testing.expectError(error.SeenInvalid, decodeSeen(&row));
    row = seenFatRow(&bytes, .{ null, null, null, null, null, null }, 0, null, "2026-13:0" ++ year[9..]);
    try testing.expectError(error.SeenInvalid, decodeSeen(&row));
    try testing.expect(std.mem.find(u8, ReadAccount.text, "FROM fleet_members m WHERE m.user_id = u.id AND m.recorded_at >= g.start AT TIME ZONE 'UTC'") != null);
}

test "account: what leadership sees is read back with named errors" {
    try testing.expect(std.mem.find(u8, ReadAccount.text, "LEFT JOIN user_time_in_game ti ON ti.user_id = u.id WHERE u.id = $1") != null);
    try testing.expect(std.mem.find(u8, ReadAccount.text, "f.feature = 2) AS shared) s") != null);
    var bytes: [512]u8 = undefined;
    // Login, check-in, then (after the flag) in game, since, the hour's end.
    var row = seenRow(&bytes, .{ 10, null, 30, 20, 25, null }, 1);
    const seen = try decodeSeen(&row);
    try testing.expect(seen.shared);
    try testing.expectEqual(@as(?i64, 10), seen.last_login);
    try testing.expectEqual(@as(?i64, 30), seen.in_game);
    try testing.expectEqual(@as(?i64, 25), seen.hour_end);
    row = seenRow(&bytes, .{ 10, null, 30, null, null, null }, 0);
    try testing.expectError(error.SeenInvalid, decodeSeen(&row));
    row = seenRow(&bytes, .{ 10, null, null, null, 25, null }, 1);
    try testing.expectError(error.SeenInvalid, decodeSeen(&row));
    row = seenRow(&bytes, .{ -1, null, null, null, null, null }, 0);
    try testing.expectError(error.SeenInvalid, decodeSeen(&row));
    row = seenRow(&bytes, .{ null, null, null, null, null, null }, 2);
    try testing.expectError(error.SeenInvalid, decodeSeen(&row));
    row = seenRow(&bytes, .{ null, null, null, null, null, null }, 0);
    try testing.expectEqual(Seen{}, try decodeSeen(&row));
}
