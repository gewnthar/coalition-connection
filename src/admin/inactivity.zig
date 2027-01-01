//! Who hasn't been seen (roadmap core 69): the inactivity list, for leadership.
//!
//! Job:
//!   Read one page of the people unseen for at least `days` days, longest unseen first,
//!   and write the page that lists them: each one's main and its corporation, their last
//!   login here, their last time in game (the latest of all their characters, or "not
//!   shared" when they didn't tick Last time in game), a leave that hasn't ended, and
//!   their last check-in. Unseen counts from the later of the two times; someone with
//!   neither (no login since the last login was recorded, nothing shared) comes first.
//!   People on leave stay in the list, marked. Members with no main aren't listed.
//!
//! Inputs:
//!   The query (`days=14|30|60|90`, 30 when missing; `page=N`, from 0); the moment of the
//!   request, UTC seconds; the backend's answers. Rows read back are untrusted: each column
//!   is parsed with a named error.
//!
//! Outputs:
//!   `rows[0..count]` and `total` once the job ends well; on any failure `failure` (and
//!   `sqlstate` for a refused statement) says why. `render` writes the page.
//!
//! Like the do-not-kick list (leave_list.zig), the job is a driver `Exchange` whose context
//! is this struct: it must stay where it is until the driver hands back its end.
//!
//! Limits (src/constants.zig): admin_inactive_rows_max.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("../users/root.zig");
const leave = @import("../users/leave.zig");
const names = @import("../esi/names.zig");
const online = @import("../esi/online.zig");
const tz = @import("../tz/root.zig");
const html = @import("../html/root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const form = @import("../live/form.zig");
const group_forms = @import("group_forms.zig");
const leave_list = @import("leave_list.zig");

pub const rows_max: u32 = constants.admin_inactive_rows_max;
/// The filter's choices, in days, and the one shown first.
pub const days_choices = [_]u16{ 14, 30, 60, 90 };
pub const days_default: u16 = 30;
/// The last page any filter can have.
pub const page_max: u32 = constants.users_max / rows_max;
const seconds_per_day = tz.civil.seconds_per_day;
/// Days between two check-ins to the same person.
pub const checkin_days: u32 = constants.admin_checkin_days;
/// The list's own address, and where its check-in buttons post (checkin.zig).
pub const list_path = "/admin/inactive";
pub const checkin_path = "/admin/inactive/checkin";

comptime {
    assert(rows_max > 0 and rows_max <= std.math.maxInt(u16));
    assert(std.mem.findScalar(u16, &days_choices, days_default) != null);
    assert(page_max * rows_max <= constants.users_max);
}

/// What counts as seen: any login (here, or in game), or the end of a stretch in game of an
/// hour or more, or of two hours or more (src/esi/time_in_game.zig), or the last fleet a
/// commander counted them in (src/users/fats.zig). The value is the statements' parameter.
pub const Seen = enum(u8) {
    login = 0,
    hour = 1,
    two_hours = 2,
    fat = 3,

    pub fn word(seen: Seen) []const u8 {
        const result: []const u8 = switch (seen) {
            .login => "login",
            .hour => "hour",
            .two_hours => "two",
            .fat => "fat",
        };
        assert(result.len > 0 and result.len <= seen_value_max);
        // A query's value, so a plain word.
        assert(std.mem.findScalar(u8, result, ' ') == null);
        return result;
    }

    pub fn label(seen: Seen) []const u8 {
        const result: []const u8 = switch (seen) {
            .login => "any login",
            .hour => "an hour in game",
            .two_hours => "two hours in game",
            .fat => "a FAT",
        };
        assert(result.len > 0 and result.len <= seen_label_max);
        // It follows "Seen means:" mid-sentence.
        assert(std.ascii.isLower(result[0]));
        return result;
    }
};

/// What the viewer asked for: the filter, what counts as seen, and the page.
pub const View = struct {
    days: u16 = days_default,
    seen: Seen = .login,
    page: u32 = 0,
};

pub const ViewError = error{QueryInvalid};

/// Reads `days=`, `seen=` and `page=`, each at most once; anything else in them is the
/// request's fault. Other fields are left alone.
pub fn parseView(text: []const u8) ViewError!View {
    assert(text.len <= constants.http_request_size_max);
    var view: View = .{};
    if (form.value(text, "days") catch return error.QueryInvalid) |value| {
        const days = std.fmt.parseUnsigned(u16, value, 10) catch return error.QueryInvalid;
        if (std.mem.findScalar(u16, &days_choices, days) == null) return error.QueryInvalid;
        if (value[0] == '0') return error.QueryInvalid;
        view.days = days;
    }
    if (form.value(text, "seen") catch return error.QueryInvalid) |value| {
        view.seen = for (std.enums.values(Seen)) |seen| {
            if (std.mem.eql(u8, value, seen.word())) break seen;
        } else return error.QueryInvalid;
    }
    if (form.value(text, "page") catch return error.QueryInvalid) |value| {
        view.page = try group_forms.pageOf(value);
        if (view.page > page_max) return error.QueryInvalid;
    }
    assert(view.page <= page_max);
    return view;
}

/// The people with a main, as of `$1` (UTC seconds), and when each was last seen: the
/// common table expressions both this list and the check-ins (checkin.zig) read. `seen`
/// has each person's ID, main, corporation, last login, last check-in, a leave not ended
/// at `$1`, whether they share their time in game and its latest, the ends of their latest
/// stretches of an hour and two and when recording them began, whether they can be emailed
/// by leadership (a confirmed address and messages from leadership ticked), their last
/// fleet, when recording fleets began, their fleets this month and last month (EVE time),
/// and `last`, by `$mode` (`Seen`): the later of the last login and the last time in game;
/// or the end of the latest stretch of an hour (or two), or when recording began while
/// there is none; or their last fleet, or when recording fleets began while there is none.
/// Someone who doesn't share has no `last` by a stretch. Each fleet read goes through the
/// index on (user_id, recorded_at).
pub fn seenSql(comptime mode: u8) []const u8 {
    comptime assert(mode >= 2);
    comptime assert(mode <= 5);
    return std.fmt.comptimePrint(
        "people AS (SELECT u.id, m.name AS main, n.name AS corporation, u.last_login_at, u.last_checkin_at, " ++
            "CASE WHEN u.leave_end > to_timestamp($1) THEN u.leave_start END AS leave_start, " ++
            "CASE WHEN u.leave_end > to_timestamp($1) THEN u.leave_end END AS leave_end, " ++
            "EXISTS (SELECT 1 FROM user_features f WHERE f.user_id = u.id AND f.feature = {[feature]d}) AS shared, " ++
            "EXISTS (SELECT 1 FROM contact_addresses c WHERE c.user_id = u.id AND c.leadership " ++
            "AND c.confirmed_version IS NOT NULL) AS emailable, " ++
            "(SELECT max(o.seen_at) FROM character_online o JOIN characters a ON a.character_id = o.character_id " ++
            "WHERE a.user_id = u.id) AS game, (SELECT ti.since_at FROM user_time_in_game ti WHERE ti.user_id = u.id) AS since_at, " ++
            "(SELECT ti.hour_end FROM user_time_in_game ti WHERE ti.user_id = u.id) AS hour_end, " ++
            "(SELECT ti.two_hours_end FROM user_time_in_game ti WHERE ti.user_id = u.id) AS two_hours_end, " ++
            "(SELECT max(fm.recorded_at) FROM fleet_members fm WHERE fm.user_id = u.id) AS fat, " ++
            "(SELECT min(fr.recorded_at) FROM fleet_records fr) AS fats_since, " ++
            "(SELECT count(*) FROM fleet_members fm WHERE fm.user_id = u.id AND fm.recorded_at >= {[month]s}) AS fats_month, " ++
            "(SELECT count(*) FROM fleet_members fm WHERE fm.user_id = u.id AND fm.recorded_at >= {[last_month]s} " ++
            "AND fm.recorded_at < {[month]s}) AS fats_last_month FROM users u " ++
            "JOIN characters m ON m.user_id = u.id AND m.character_id = u.main_character_id " ++
            "LEFT JOIN eve_names n ON n.id = m.corporation_id), " ++
            "seen AS (SELECT *, CASE WHEN shared THEN game END AS shown, " ++
            "CASE WHEN shared THEN since_at END AS since, CASE WHEN shared THEN hour_end END AS hour, " ++
            "CASE WHEN shared THEN two_hours_end END AS two, " ++
            "CASE ${[mode]d}::int2 WHEN 1 THEN CASE WHEN shared THEN coalesce(hour_end, since_at) END " ++
            "WHEN 2 THEN CASE WHEN shared THEN coalesce(two_hours_end, since_at) END " ++
            "WHEN 3 THEN coalesce(fat, fats_since) " ++
            "ELSE greatest(last_login_at, CASE WHEN shared THEN game END) END AS last FROM people)",
        .{ .feature = online.feature_id, .mode = mode, .month = month_sql, .last_month = last_month_sql },
    );
}

/// The start of `$1`'s month, and of the month before, in EVE time (UTC) whatever the
/// session's time zone.
const month_sql = "(date_trunc('month', to_timestamp($1) AT TIME ZONE 'UTC') AT TIME ZONE 'UTC')";
const last_month_sql = "((date_trunc('month', to_timestamp($1) AT TIME ZONE 'UTC') - interval '1 month') AT TIME ZONE 'UTC')";
/// Who of `seen` is unseen since before `$1 - $2`, or has no time to go by.
pub const unseen_sql = "WHERE last IS NULL OR last <= to_timestamp($1 - $2)";

/// The list's order, by what `$mode` counts as seen. With any login, someone never seen
/// comes first. With an hour or two in game, only someone who doesn't share has no time:
/// they come last, marked, so that not sharing hides nobody, and get no check-in.
pub fn orderSql(comptime mode: u8) []const u8 {
    comptime assert(mode >= 2);
    comptime assert(mode <= 5);
    return std.fmt.comptimePrint("ORDER BY (last IS NULL AND ${d}::int2 <> 0), last NULLS FIRST, main COLLATE \"C\", id", .{mode});
}

/// One page of the people unseen since before `$1 - $2` (UTC seconds), from row `$3`, by
/// what `$4` counts as seen: main, corporation, last login, whether they share their time
/// in game, its latest, a leave not ended at `$1`, last check-in, how many match in all,
/// the person, whether leadership can email them, when recording their stretches began,
/// and the ends of the latest of an hour and of two; their last fleet, when recording
/// fleets began, and their fleets this month and last. The window function counts before
/// the LIMIT cuts the rows.
pub const ListInactive = query.Statement(std.fmt.comptimePrint(
    "WITH {[seen]s} " ++
        "SELECT main, corporation, extract(epoch FROM last_login_at)::int8, shared, extract(epoch FROM shown)::int8, " ++
        "extract(epoch FROM leave_start)::int8, extract(epoch FROM leave_end)::int8, extract(epoch FROM last_checkin_at)::int8, " ++
        "count(*) OVER (), id, emailable, extract(epoch FROM since)::int8, extract(epoch FROM hour)::int8, " ++
        "extract(epoch FROM two)::int8, extract(epoch FROM fat)::int8, extract(epoch FROM fats_since)::int8, fats_month, fats_last_month " ++
        "FROM seen {[unseen]s} {[order]s} LIMIT {[rows]d} OFFSET $3",
    .{ .seen = seenSql(4), .unseen = unseen_sql, .order = orderSql(4), .rows = rows_max },
), &.{ .int8, .int8, .int8, .int2 }, &.{ .text, .text, .int8, .bool, .int8, .int8, .int8, .int8, .int8, .int8, .bool, .int8, .int8, .int8, .int8, .int8, .int8, .int8 });

pub const Error = users.Error || query.Error || error{
    /// A corporation's name read back that is empty or too long.
    CorporationInvalid,
    /// A time read back that isn't an int8 in the years a leave allows, or a game time
    /// with nothing shared.
    TimeInvalid,
    /// A leave with only one end, or ending before it starts.
    LeaveInvalid,
    /// A row seen within the filter's days, by the times it carries.
    SeenInvalid,
    /// A total read back that is null, not an int8, below the rows sent or above the users
    /// the app allows.
    TotalInvalid,
    /// A person that isn't a positive int8.
    UserInvalid,
    /// Whether they can be emailed, read back as anything but a bool.
    EmailableInvalid,
    /// A count of fleets read back that is null, below zero or above what a month can hold,
    /// or counted with no last fleet.
    FatsInvalid,
    /// More rows than the statement's LIMIT.
    RowsTooMany,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

/// One person on the list. Times are UTC seconds; null when there is none.
pub const Row = struct {
    user: u64,
    name: [users.name_size_max]u8,
    name_len: u8,
    corporation: [names.name_size_max]u8,
    corporation_len: u8,
    last_login: ?i64,
    shared: bool,
    in_game: ?i64,
    leave_start: ?i64,
    leave_end: ?i64,
    checkin: ?i64,
    /// Whether leadership can email them: a confirmed address and messages from leadership.
    emailable: bool,
    /// When recording their stretches in game began, and the ends of the latest of an hour
    /// or more and of two hours or more; all null when they don't share.
    since: ?i64 = null,
    hour_end: ?i64 = null,
    two_hours_end: ?i64 = null,
    /// Their last fleet, and when recording fleets began (null before the first record);
    /// their fleets this month and last month, in EVE time.
    fat: ?i64 = null,
    fats_since: ?i64 = null,
    fats_month: u32 = 0,
    fats_last_month: u32 = 0,

    pub fn nameSlice(row: *const Row) []const u8 {
        assert(row.name_len > 0 and row.name_len <= users.name_size_max);
        assert(row.user > 0);
        return row.name[0..row.name_len];
    }

    pub fn corporationSlice(row: *const Row) []const u8 {
        assert(row.corporation_len <= names.name_size_max);
        assert(row.user > 0);
        return row.corporation[0..row.corporation_len];
    }

    /// When the person was last seen, by what counts as seen: the later of their two
    /// times, or the end of their latest stretch of an hour (or two), or when recording
    /// began while there is none.
    pub fn seen(row: *const Row, mode: Seen) ?i64 {
        assert(row.in_game == null or row.shared);
        assert(row.since != null or (row.hour_end == null and row.two_hours_end == null));
        switch (mode) {
            .login => {},
            .hour => return row.hour_end orelse row.since,
            .two_hours => return row.two_hours_end orelse row.since,
            .fat => return row.fat orelse row.fats_since,
        }
        const login = row.last_login orelse -1;
        const game = row.in_game orelse -1;
        const later = @max(login, game);
        return if (later < 0) null else later;
    }

    /// Whether a check-in can go to them at `now`, as `checkin_admit` judges it (checkin.zig):
    /// they can be emailed, have no leave that hasn't ended, and had no check-in in the
    /// last `checkin_days` days. By time in game, nobody who doesn't share it gets one.
    pub fn canCheckIn(row: *const Row, now: i64, mode: Seen) bool {
        assert(now > 0);
        switch (mode) {
            .login => {},
            .hour, .two_hours => if (!row.shared) return false,
            // With nothing recorded yet there is no time to write to them about.
            .fat => if (row.seen(.fat) == null) return false,
        }
        assert((row.leave_start == null) == (row.leave_end == null));
        if (!row.emailable or row.leave_end != null) return false;
        const last = row.checkin orelse return true;
        return last <= now - @as(i64, checkin_days) * seconds_per_day;
    }
};

comptime {
    assert(names.name_size_max <= std.math.maxInt(u8));
}

pub const Job = struct {
    now: i64,
    view: View,
    query: query.Query = undefined,
    rows: [rows_max]Row = undefined,
    count: u32 = 0,
    /// People on the list in all, `count` of them read.
    total: u32 = 0,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    pub fn init(now: i64, view: View) Job {
        assert(now > 0 and now <= leave.time_max);
        assert(view.page <= page_max);
        return .{ .now = now, .view = view };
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
        assert(self.count <= rows_max);
        return self.rows[0..self.count];
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(!self.done and self.count == 0);
        const parameters: ListInactive.Parameters = .{
            .{ .int8 = self.now },
            .{ .int8 = @as(i64, self.view.days) * seconds_per_day },
            .{ .int8 = @as(i64, self.view.page) * rows_max },
            .{ .int2 = @backingInt(self.view.seen) },
        };
        self.query = query.startExtended(writer, ListInactive, &parameters) catch |err| return self.fail(err);
        assert(self.query.state == .awaiting_parse);
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(!self.done and self.failure == null);
        assert(self.query.state != .done);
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
                    self.sqlstate = sqlstate;
                    self.failure = error.QueryRefused;
                }
                return .{ .done = outcome.status };
            },
        }
    }

    /// A row's fleets: a last fleet needs a start of recording no later than it, and the
    /// counts fit the members a person can be in.
    fn takeFats(row: *Row, fields: *query.Row) Error!void {
        assert(row.user > 0);
        row.fat = try decodeTime(try fields.field());
        row.fats_since = try decodeTime(try fields.field());
        if (row.fat) |fat| if (row.fats_since == null or row.fats_since.? > fat) return error.TimeInvalid;
        row.fats_month = try decodeCount(try fields.field());
        row.fats_last_month = try decodeCount(try fields.field());
        if (row.fat == null and (row.fats_month > 0 or row.fats_last_month > 0)) return error.FatsInvalid;
        assert(row.fats_since != null or row.fat == null);
    }

    fn takeRow(self: *Job, fields: *query.Row) Error!void {
        assert(!self.done);
        assert(self.count <= rows_max);
        if (self.count == rows_max) return error.RowsTooMany;
        const row = &self.rows[self.count];
        const name = try users.decodeName(try fields.field());
        const corporation = try decodeCorporation(try fields.field());
        row.last_login = try decodeTime(try fields.field());
        row.shared = query.decodeBool((try fields.field()) orelse return error.TimeInvalid) catch return error.TimeInvalid;
        row.in_game = try decodeTime(try fields.field());
        if (row.in_game != null and !row.shared) return error.TimeInvalid;
        row.leave_start = try decodeTime(try fields.field());
        row.leave_end = try decodeTime(try fields.field());
        if ((row.leave_start == null) != (row.leave_end == null)) return error.LeaveInvalid;
        if (row.leave_end) |end| if (end <= row.leave_start.? or end <= self.now) return error.LeaveInvalid;
        row.checkin = try decodeTime(try fields.field());
        const total = try decodeTotal(try fields.field());
        row.user = try decodeUser(try fields.field());
        row.emailable = query.decodeBool((try fields.field()) orelse return error.EmailableInvalid) catch return error.EmailableInvalid;
        row.since = try decodeTime(try fields.field());
        row.hour_end = try decodeTime(try fields.field());
        row.two_hours_end = try decodeTime(try fields.field());
        if (row.since == null and (row.hour_end != null or row.two_hours_end != null)) return error.TimeInvalid;
        if (row.since != null and !row.shared) return error.TimeInvalid;
        try takeFats(row, fields);
        // The statement's own condition, checked again: a row seen since isn't ours.
        if (row.seen(self.view.seen)) |time| if (time > self.now - @as(i64, self.view.days) * seconds_per_day) return error.SeenInvalid;
        const before = self.view.page * rows_max + self.count;
        if (total <= before or (self.count > 0 and total != self.total)) return error.TotalInvalid;
        @memcpy(row.name[0..name.len], name);
        row.name_len = @intCast(name.len);
        @memcpy(row.corporation[0..corporation.len], corporation);
        row.corporation_len = @intCast(corporation.len);
        self.total = total;
        self.count += 1;
        assert(self.count <= rows_max);
    }

    fn fail(self: *Job, err: Error) error{ExchangeFailed} {
        assert(self.failure == null);
        assert(!self.done);
        self.failure = err;
        return error.ExchangeFailed;
    }
};

/// A corporation's name, or "" while it isn't known.
fn decodeCorporation(field: ?[]const u8) Error![]const u8 {
    const bytes = field orelse return "";
    if (bytes.len == 0 or bytes.len > names.name_size_max) return error.CorporationInvalid;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.CorporationInvalid;
    assert(bytes.len <= names.name_size_max);
    return bytes;
}

/// A time as int8 seconds, or null; inside the years a leave allows, as the page shows them.
fn decodeTime(field: ?[]const u8) Error!?i64 {
    const bytes = field orelse return null;
    const time = query.decodeInt(i64, bytes) catch return error.TimeInvalid;
    if (time < 0 or time > leave.time_max) return error.TimeInvalid;
    assert(time >= 0);
    return time;
}

/// The most fleets a count may read back: one a minute for a whole month is 44,640.
const fats_count_max: u32 = 100_000;

fn decodeCount(field: ?[]const u8) Error!u32 {
    const bytes = field orelse return error.FatsInvalid;
    const count = query.decodeInt(i64, bytes) catch return error.FatsInvalid;
    if (count < 0 or count > fats_count_max) return error.FatsInvalid;
    assert(count >= 0);
    return @intCast(count);
}

fn decodeTotal(field: ?[]const u8) Error!u32 {
    const bytes = field orelse return error.TotalInvalid;
    const total = query.decodeInt(i64, bytes) catch return error.TotalInvalid;
    if (total < 1 or total > constants.users_max) return error.TotalInvalid;
    comptime assert(constants.users_max <= std.math.maxInt(u32));
    assert(total >= 1);
    return @intCast(total);
}

fn decodeUser(field: ?[]const u8) Error!u64 {
    const bytes = field orelse return error.UserInvalid;
    const user = query.decodeInt(i64, bytes) catch return error.UserInvalid;
    if (user < 1) return error.UserInvalid;
    assert(user >= 1);
    return @intCast(user);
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
    \\<title>Who hasn't been seen - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.admin_nav ++
    \\<h1>Who hasn't been seen</h1>
    \\<p>With any login, unseen counts from the later of the last login here and the last time in game. With an hour or two in game, it counts from the end of the latest stretch that long, across all of someone's characters, or from when recording began while there is none. People who don't share Last time in game come last in those two, marked not shared, and get no check-in from them. With a FAT, it counts from the last fleet a commander counted someone in, or from when recording fleets began while there is none; FATs are counted by month in EVE time. That is time logged in, read every half hour to every hour, not activity: EVE doesn't tell whether someone is at the keyboard. Times are EVE time (UTC).</p>
    \\<p>Unseen for at least:
);
const seen_start = html.markup("<p>Seen means:");
/// The hidden field that carries what counts as seen in every form of the page.
const seen_field = html.markup("><input type=\"hidden\" name=\"seen\"");
/// A filter's or a page's button: a GET form back to this page with its days, and its page.
const go_start = html.markup(" <form method=\"get\" action=\"/admin/inactive\"><input type=\"hidden\" name=\"days\"");
const go_page = html.markup("><input type=\"hidden\" name=\"page\"");
const go_button = html.markup("><button type=\"submit\">");
const go_end = html.markup("</button></form>");
const filter_end = html.markup(" days");
const filter_current_start = html.markup(" <strong>");
const filter_current_end = html.markup(" days</strong>");
const filter_close = html.markup("</p>\n");
const page_empty = html.markup("<p>Nobody on this page.</p>\n");
const table_start = html.markup(
    \\<table>
    \\<tr><th>Main</th><th>Corporation</th><th>Last login here</th><th>Last time in game</th><th>Last hour in game</th><th>Last two hours in game</th><th>Last FAT</th><th>FATs this month</th><th>FATs last month</th><th>Leave</th><th>Last check-in</th>
);
const header_checkin = html.markup("<th>Check-in</th>");
const header_end = html.markup("</tr>\n");
/// A check-in button: a POST form with the filter, the page and, for one person, the person.
const checkin_start = html.markup(" <form method=\"post\" action=\"" ++ checkin_path ++ "\"><input type=\"hidden\" name=\"days\"");
const checkin_user = html.markup("><input type=\"hidden\" name=\"user\"");
const checkin_one = "Send a check-in";
const checkin_all = "Send a check-in to everyone on this page who can get one";
pub const never_email = "can't be emailed";
const row_start = html.markup("<tr><td>");
const cell_next = html.markup("</td><td>");
const row_end = html.markup("</td></tr>\n");
const table_end = html.markup("</table>\n");
const text_start = html.markup("<p>");
const text_end = html.markup("</p>\n");
const link_newer = "Earlier page";
const link_older = "Next page";
const page_end = html.markup(
    \\<p><a href="/admin/">Admin</a></p>
    \\</body>
    \\</html>
    \\
);

/// The words for a time that isn't there.
pub const never_login = "not since this was recorded";
pub const never_game = "not shared";
pub const never_checkin = "none";
/// Before the date recording began, for someone who shares with no such stretch yet.
pub const none_since = "none since ";
/// A person with no counted fleet, since fleets are recorded at all.
pub const no_fats = "none since recording began";
const leave_until = " to ";

const moment_size = leave_list.moment_size;
/// Bytes of the longest "Showing N to M of T." and of a number in a button's value.
const more_size_max: u32 = @max(64, fits.longest("Showing {d} to {d} of {d}.", struct { u64, u64, u64 }));
const digits_max: u32 = 10;

/// One check-in button's form, with all three values at their longest, and its words.
const checkin_size_max: u32 = checkin_start.trusted_bytes.len + go_page.trusted_bytes.len + checkin_user.trusted_bytes.len +
    seen_field.trusted_bytes.len + seen_value_max + 4 * (" value=\"\"".len + 19) + go_button.trusted_bytes.len + checkin_all.len + go_end.trusted_bytes.len;

const row_size_max: u32 = row_start.trusted_bytes.len + 11 * cell_next.trusted_bytes.len + row_end.trusted_bytes.len +
    3 * @as(u32, @max(none_since.len + moment_size, @max(never_game.len, no_fats.len))) + 2 * digits_max +
    @max(checkin_size_max, never_email.len) +
    (users.name_size_max + names.name_size_max) * html.render.escape_expansion_max +
    @max(moment_size, never_login.len) + @max(moment_size, never_game.len) + 2 * moment_size + leave_until.len +
    @max(moment_size, never_checkin.len);

/// The longest page: its fixed parts and every row at its longest, escaped.
pub const page_size_max: u32 = page_start.trusted_bytes.len +
    days_choices.len * (go_size_max + digits_max + filter_end.trusted_bytes.len) + seen_start.trusted_bytes.len +
    std.enums.values(Seen).len * (go_size_max + filter_current_start.trusted_bytes.len + seen_label_max + filter_close.trusted_bytes.len) +
    filter_close.trusted_bytes.len + page_empty.trusted_bytes.len + table_start.trusted_bytes.len +
    header_checkin.trusted_bytes.len + header_end.trusted_bytes.len + rows_max * row_size_max +
    text_start.trusted_bytes.len + checkin_size_max + text_end.trusted_bytes.len +
    table_end.trusted_bytes.len + text_start.trusted_bytes.len + more_size_max + text_end.trusted_bytes.len +
    2 * go_size_max + link_newer.len + link_older.len + text_end.trusted_bytes.len + page_end.trusted_bytes.len;
/// One button's form, with both values at their longest, but not its words.
const go_size_max: u32 = go_start.trusted_bytes.len + go_page.trusted_bytes.len + 3 * (" value=\"\"".len + digits_max) +
    seen_field.trusted_bytes.len + go_button.trusted_bytes.len + go_end.trusted_bytes.len;
const seen_value_max: u32 = 5;
const seen_label_max: u32 = 17;

comptime {
    assert(std.fmt.count("Showing {d} to {d} of {d}.", .{ constants.users_max, constants.users_max, constants.users_max }) <= more_size_max);
    assert(std.fmt.count("{d}", .{page_max}) <= digits_max);
    for (std.enums.values(Seen)) |seen| assert(seen.word().len <= @min(seen_value_max, digits_max) and seen.label().len <= seen_label_max);
}

/// Writes the page into `buffer` from the job's rows, with the check-in buttons when the
/// site sends email (`mail_on`).
pub fn render(buffer: []u8, job: *const Job, mail_on: bool) html.render.Error![]const u8 {
    assert(buffer.len > 0);
    assert(job.done and job.failure == null);
    var writer: html.Writer = .init(buffer);
    var digits: [more_size_max]u8 = undefined;
    try writer.raw(page_start);
    for (days_choices) |days| {
        const text = fits.print(&digits, "{d}", .{days});
        if (days == job.view.days) {
            try writer.raw(filter_current_start);
            try writer.text(text);
            try writer.raw(filter_current_end);
            continue;
        }
        try renderGo(&writer, .{ .days = days, .seen = job.view.seen }, .days, text);
    }
    try writer.raw(filter_close);
    try writer.raw(seen_start);
    for (std.enums.values(Seen)) |seen| {
        if (seen == job.view.seen) {
            try writer.raw(filter_current_start);
            try writer.text(seen.label());
            try writer.raw(html.markup("</strong>"));
            continue;
        }
        try renderGo(&writer, .{ .days = job.view.days, .seen = seen }, .seen, seen.label());
    }
    try writer.raw(filter_close);
    const rows = job.listed();
    if (rows.len == 0) try writer.raw(page_empty) else {
        try writer.raw(table_start);
        if (mail_on) try writer.raw(header_checkin);
        try writer.raw(header_end);
    }
    var can: u32 = 0;
    for (rows) |*row| {
        try renderRow(&writer, row, if (mail_on) job else null);
        can += @intFromBool(mail_on and row.canCheckIn(job.now, job.view.seen));
    }
    if (rows.len > 0) try writer.raw(table_end);
    if (can > 0) {
        try writer.raw(text_start);
        try renderCheckin(&writer, job.view, null);
        try writer.raw(text_end);
    }
    try renderPager(&writer, job);
    try writer.raw(page_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    assert(written.len <= page_size_max);
    return written;
}

/// One person's row; with `job` (the site sends email), their check-in button, or why
/// there is none when they can't be emailed.
fn renderRow(writer: *html.Writer, row: *const Row, job: ?*const Job) html.render.Error!void {
    assert(writer.context == .text);
    assert(row.user > 0);
    var text: [moment_size]u8 = undefined;
    try writer.raw(row_start);
    try writer.text(row.nameSlice());
    try writer.raw(cell_next);
    try writer.text(row.corporationSlice());
    try writer.raw(cell_next);
    try writer.text(if (row.last_login) |time| leave_list.formatMoment(&text, time) else never_login);
    try writer.raw(cell_next);
    try writer.text(if (row.in_game) |time| leave_list.formatMoment(&text, time) else if (row.shared) never_login else never_game);
    try writer.raw(cell_next);
    try renderStretch(writer, row.shared, row.hour_end, row.since);
    try writer.raw(cell_next);
    try renderStretch(writer, row.shared, row.two_hours_end, row.since);
    try writer.raw(cell_next);
    // A fleet is shown whatever someone shares: a commander counted them in it.
    if (row.fats_since == null) try writer.text(no_fats) else try renderStretch(writer, true, row.fat, row.fats_since);
    try writer.raw(cell_next);
    try writer.text(fits.print(&text, "{d}", .{row.fats_month}));
    try writer.raw(cell_next);
    try writer.text(fits.print(&text, "{d}", .{row.fats_last_month}));
    try writer.raw(cell_next);
    if (row.leave_start) |start_time| {
        try writer.text(leave_list.formatMoment(&text, start_time));
        try writer.text(leave_until);
        try writer.text(leave_list.formatMoment(&text, row.leave_end.?));
    }
    try writer.raw(cell_next);
    try writer.text(if (row.checkin) |time| leave_list.formatMoment(&text, time) else never_checkin);
    if (job) |listing| {
        try writer.raw(cell_next);
        if (row.canCheckIn(listing.now, listing.view.seen)) {
            try renderCheckin(writer, listing.view, row.user);
        } else if (!row.emailable) try writer.text(never_email);
    }
    try writer.raw(row_end);
}

/// A stretch's end; or, with none, "none since" the date recording began; "not shared"
/// when the person doesn't share; "not since this was recorded" with no date of recording.
pub fn renderStretch(writer: *html.Writer, shared: bool, end: ?i64, since: ?i64) html.render.Error!void {
    assert(writer.context == .text);
    assert(end == null or since != null);
    var text: [moment_size]u8 = undefined;
    if (!shared) return writer.text(never_game);
    if (end) |time| return writer.text(leave_list.formatMoment(&text, time));
    const began = since orelse return writer.text(never_login);
    try writer.text(none_since);
    try writer.text(leave_list.formatMoment(&text, began));
}

/// A check-in button for `user`, or for everyone on the page `view` shows.
fn renderCheckin(writer: *html.Writer, view: View, user: ?u64) html.render.Error!void {
    assert(view.page <= page_max);
    assert(user == null or user.? > 0);
    var text: [20]u8 = undefined;
    try writer.raw(checkin_start);
    try writer.attribute("value", fits.print(&text, "{d}", .{view.days}));
    try writer.raw(seen_field);
    try writer.attribute("value", view.seen.word());
    try writer.raw(go_page);
    try writer.attribute("value", fits.print(&text, "{d}", .{view.page}));
    if (user) |id| {
        try writer.raw(checkin_user);
        try writer.attribute("value", fits.print(&text, "{d}", .{id}));
    }
    try writer.raw(go_button);
    try writer.text(if (user == null) checkin_all else checkin_one);
    try writer.raw(go_end);
}

/// Which rows of how many, and links to the pages either side.
fn renderPager(writer: *html.Writer, job: *const Job) html.render.Error!void {
    assert(job.done);
    assert(job.count <= rows_max);
    var text: [more_size_max]u8 = undefined;
    if (job.count > 0) {
        const first = job.view.page * rows_max + 1;
        try writer.raw(text_start);
        try writer.text(fits.print(&text, "Showing {d} to {d} of {d}.", .{ first, first + job.count - 1, job.total }));
        try writer.raw(text_end);
    }
    const older = job.count == rows_max and job.view.page * rows_max + job.count < job.total and job.view.page < page_max;
    if (job.view.page == 0 and !older) return;
    try writer.raw(text_start);
    if (job.view.page > 0) try renderGo(writer, .{ .days = job.view.days, .seen = job.view.seen, .page = job.view.page - 1 }, .page, link_newer);
    if (older) try renderGo(writer, .{ .days = job.view.days, .seen = job.view.seen, .page = job.view.page + 1 }, .page, link_older);
    try writer.raw(text_end);
}

/// What a button changes: the days (its label gets " days" after it), what counts as
/// seen, or the page.
const Go = enum { days, seen, page };

/// A button that shows `view`: its days, what counts as seen and, for a page's, its page;
/// `words` are its label.
fn renderGo(writer: *html.Writer, view: View, go: Go, words: []const u8) html.render.Error!void {
    const paged = go == .page;
    assert(view.page <= page_max and (paged or view.page == 0));
    assert(view.days > 0 and words.len > 0);
    var text: [digits_max]u8 = undefined;
    try writer.raw(go_start);
    try writer.attribute("value", fits.print(&text, "{d}", .{view.days}));
    try writer.raw(seen_field);
    try writer.attribute("value", view.seen.word());
    if (paged) {
        try writer.raw(go_page);
        try writer.attribute("value", fits.print(&text, "{d}", .{view.page}));
    }
    try writer.raw(go_button);
    try writer.text(words);
    if (go == .days) try writer.raw(filter_end);
    try writer.raw(go_end);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// 2026-12-22 12:00:00 UTC.
const test_now: i64 = 1_797_940_800;
const day = seconds_per_day;

fn testRow(name: []const u8, corporation: []const u8, last_login: ?i64, in_game: ?i64) Row {
    var row: Row = .{
        .user = 7,
        .name = undefined,
        .name_len = @intCast(name.len),
        .corporation = undefined,
        .corporation_len = @intCast(corporation.len),
        .last_login = last_login,
        .shared = in_game != null,
        .in_game = in_game,
        .leave_start = null,
        .leave_end = null,
        .checkin = null,
        .emailable = false,
    };
    @memcpy(row.name[0..name.len], name);
    @memcpy(row.corporation[0..corporation.len], corporation);
    return row;
}

test "inactivity: the query takes a filter of the four choices and a page" {
    try testing.expectEqual(View{}, try parseView(""));
    try testing.expectEqual(View{ .days = 90, .page = 2 }, try parseView("days=90&page=2"));
    try testing.expectEqual(View{ .days = 14 }, try parseView("page=0&days=14"));
    try testing.expectEqual(View{ .page = page_max }, try parseView(std.fmt.comptimePrint("page={d}", .{page_max})));
    const refused = [_][]const u8{ "days=7", "days=030", "days=", "days=30&days=30", "days=x", "page=01", "page=-1", std.fmt.comptimePrint("page={d}", .{page_max + 1}) };
    for (refused) |text| try testing.expectError(error.QueryInvalid, parseView(text));
}

test "inactivity: the statement counts from the later time, longest unseen first" {
    const text = ListInactive.text;
    try testing.expect(std.mem.find(u8, text, "ELSE greatest(last_login_at, CASE WHEN shared THEN game END) END AS last") != null);
    try testing.expect(std.mem.find(u8, text, "WHERE last IS NULL OR last <= to_timestamp($1 - $2)") != null);
    try testing.expect(std.mem.endsWith(u8, text, "ORDER BY (last IS NULL AND $4::int2 <> 0), last NULLS FIRST, main COLLATE \"C\", id LIMIT 100 OFFSET $3"));
    try testing.expect(std.mem.find(u8, text, "f.feature = 2) AS shared") != null);
    var job: Job = .init(test_now, .{ .days = 60, .page = 3 });
    var buffer: [4096]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    try startJob(&job, &writer);
    // The cutoff in seconds and the first row of page 3.
    try testing.expect(std.mem.find(u8, writer.written(), &std.mem.toBytes(std.mem.nativeToBig(i64, 60 * day))) != null);
    try testing.expect(std.mem.find(u8, writer.written(), &std.mem.toBytes(std.mem.nativeToBig(i64, 300))) != null);
}

fn startJob(job: *Job, writer: *wire.Writer) !void {
    const exchange = job.exchange();
    try exchange.start(exchange.context, writer);
}

test "inactivity: the page shows each row, escaped, with words for what isn't there" {
    var job: Job = .init(test_now, .{});
    job.rows[0] = testRow("Ann <Bee>", "Corp & Co", null, null);
    job.rows[0].shared = false;
    job.rows[1] = testRow("Cee", "", test_now - 40 * day, test_now - 35 * day);
    job.rows[1].leave_start = test_now - day;
    job.rows[1].leave_end = test_now + day;
    job.rows[1].checkin = test_now - 2 * day;
    job.rows[2] = testRow("Dee", "D", test_now - 31 * day, null);
    job.rows[2].shared = true;
    job.count = 3;
    job.total = 3;
    job.done = true;
    var buffer: [page_size_max]u8 = undefined;
    const page = try render(&buffer, &job, false);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Ann &lt;Bee&gt;</td><td>Corp &amp; Co</td><td>not since this was recorded</td><td>not shared</td><td>not shared</td><td>not shared</td><td>none since recording began</td><td>0</td><td>0</td><td></td><td>none</td></tr>\n") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Cee</td><td></td><td>Thu 2026-11-12 12:00</td><td>Tue 2026-11-17 12:00</td><td>not since this was recorded</td><td>not since this was recorded</td><td>none since recording began</td><td>0</td><td>0</td><td>Mon 2026-12-21 12:00 to Wed 2026-12-23 12:00</td><td>Sun 2026-12-20 12:00</td></tr>\n") != null);
    // Shared, but no time read yet.
    try testing.expect(std.mem.find(u8, page, "<td>Dee</td><td>D</td><td>Sat 2026-11-21 12:00</td><td>not since this was recorded</td>") != null);
    try testing.expect(std.mem.find(u8, page, " <strong>30 days</strong> <form method=\"get\" action=\"/admin/inactive\"><input type=\"hidden\" name=\"days\" value=\"60\"><input type=\"hidden\" name=\"seen\" value=\"login\"><button type=\"submit\">60 days</button></form>") != null);
    try testing.expect(std.mem.find(u8, page, "<p>Showing 1 to 3 of 3.</p>\n") != null);
    try testing.expect(std.mem.find(u8, page, "Next page") == null and std.mem.find(u8, page, "Earlier page") == null);
    job.count = 0;
    job.total = 0;
    try testing.expect(std.mem.find(u8, try render(&buffer, &job, false), "<p>Nobody on this page.</p>\n") != null);
}

test "inactivity: a check-in button for whoever can get one, and none with email off" {
    var job: Job = .init(test_now, .{ .days = 60, .page = 1 });
    job.rows[0] = testRow("Ann", "A", null, null);
    job.rows[0].emailable = true;
    job.rows[0].user = 41;
    // Can't be emailed: says so, without saying why.
    job.rows[1] = testRow("Bee", "B", null, null);
    // On leave, and checked in 13 days ago: no button, and nothing said.
    job.rows[2] = testRow("Cee", "C", null, null);
    job.rows[2].emailable = true;
    job.rows[2].leave_start = test_now - day;
    job.rows[2].leave_end = test_now + day;
    job.rows[3] = testRow("Dee", "D", null, null);
    job.rows[3].emailable = true;
    job.rows[3].checkin = test_now - 13 * day;
    // Checked in exactly 14 days ago: can get another.
    job.rows[4] = testRow("Eve", "E", null, null);
    job.rows[4].emailable = true;
    job.rows[4].checkin = test_now - 14 * day;
    job.rows[4].user = 45;
    job.count = 5;
    job.total = 105;
    job.done = true;
    var buffer: [page_size_max]u8 = undefined;
    const page = try render(&buffer, &job, true);
    const form_start = "<form method=\"post\" action=\"/admin/inactive/checkin\"><input type=\"hidden\" name=\"days\" value=\"60\"><input type=\"hidden\" name=\"seen\" value=\"login\"><input type=\"hidden\" name=\"page\" value=\"1\">";
    try testing.expect(std.mem.find(u8, page, "<th>Last check-in</th><th>Check-in</th></tr>\n") != null);
    try testing.expect(std.mem.find(u8, page, "<td>none</td><td> " ++ form_start ++ "<input type=\"hidden\" name=\"user\" value=\"41\"><button type=\"submit\">Send a check-in</button></form></td></tr>\n") != null);
    try testing.expect(std.mem.find(u8, page, "<td>Bee</td><td>B</td><td>not since this was recorded</td><td>not shared</td><td>not shared</td><td>not shared</td><td>none since recording began</td><td>0</td><td>0</td><td></td><td>none</td><td>can&#39;t be emailed</td></tr>\n") != null);
    try testing.expect(std.mem.find(u8, page, "Wed 2026-12-23 12:00</td><td>none</td><td></td></tr>\n") != null);
    try testing.expect(std.mem.find(u8, page, "<td>Wed 2026-12-09 12:00</td><td></td></tr>\n") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"user\" value=\"45\"") != null);
    try testing.expect(std.mem.find(u8, page, "<p> " ++ form_start ++ "<button type=\"submit\">Send a check-in to everyone on this page who can get one</button></form></p>\n") != null);
    // By an hour in game, someone who doesn't share gets none; one who shares does.
    job.rows[4].shared = true;
    try testing.expect(!job.rows[0].canCheckIn(test_now, .hour) and !job.rows[0].canCheckIn(test_now, .two_hours));
    try testing.expect(job.rows[0].canCheckIn(test_now, .login) and job.rows[4].canCheckIn(test_now, .hour));
    job.rows[4].shared = false;
    const off = try render(&buffer, &job, false);
    try testing.expect(std.mem.find(u8, off, "checkin") == null and std.mem.find(u8, off, "Check-in<") == null);
    try testing.expect(std.mem.find(u8, off, "emailed") == null);
    // Nobody who can get one: no button for the page.
    job.count = 4;
    job.rows[0].checkin = test_now;
    const none = try render(&buffer, &job, true);
    try testing.expect(std.mem.find(u8, none, "everyone on this page") == null);
}

test "inactivity: pages link either side, and the longest page fits its bound" {
    var job: Job = .init(test_now, .{ .days = 14, .page = 1 });
    const name: [users.name_size_max]u8 = @splat('"');
    const corporation: [names.name_size_max]u8 = @splat('"');
    for (&job.rows) |*row| {
        row.* = testRow(&name, &corporation, null, null);
        row.leave_start = test_now;
        row.leave_end = test_now + day;
    }
    job.count = rows_max;
    job.total = 250;
    job.done = true;
    var buffer: [page_size_max]u8 = undefined;
    // The longest: every row with a button at its longest, and the page's button.
    for (&job.rows, 0..) |*row, at| {
        row.leave_start = null;
        row.leave_end = null;
        row.emailable = true;
        row.user = std.math.maxInt(i64) - at;
    }
    try testing.expect((try render(&buffer, &job, true)).len <= page_size_max);
    for (&job.rows) |*row| {
        row.leave_start = test_now;
        row.leave_end = test_now + day;
    }
    const page = try render(&buffer, &job, false);
    try testing.expect(std.mem.find(u8, page, "<p>Showing 101 to 200 of 250.</p>\n") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"days\" value=\"14\"><input type=\"hidden\" name=\"seen\" value=\"login\"><input type=\"hidden\" name=\"page\" value=\"0\"><button type=\"submit\">Earlier page</button></form>") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"days\" value=\"14\"><input type=\"hidden\" name=\"seen\" value=\"login\"><input type=\"hidden\" name=\"page\" value=\"2\"><button type=\"submit\">Next page</button></form>") != null);
    try testing.expect(page.len <= page_size_max);
    // The last page links back only.
    job.total = 200;
    const last = try render(&buffer, &job, false);
    try testing.expect(std.mem.find(u8, last, "Next page") == null);
    try testing.expect(std.mem.find(u8, last, "Earlier page") != null);
}

/// Feeds one row to `job` as Postgres would send it: int8 fields as 8 bytes.
fn feed(job: *Job, name: []const u8, corporation: ?[]const u8, times: [6]?i64, shared: bool, user: ?i64) Error!void {
    return feedEmailable(job, name, corporation, times, shared, user, 1);
}

/// `feed`, with when recording began and the ends of the latest stretches of an hour and two.
fn feedStretches(job: *Job, times: [6]?i64, stretches: [3]?i64) Error!void {
    return feedAll(job, "Ann", null, times, true, 5, 1, stretches);
}

/// `feed`, with the emailable column's byte (a bool is 0 or 1; anything else is refused).
fn feedEmailable(job: *Job, name: []const u8, corporation: ?[]const u8, times: [6]?i64, shared: bool, user: ?i64, emailable: u8) Error!void {
    return feedAll(job, name, corporation, times, shared, user, emailable, .{ null, null, null });
}

fn feedAll(job: *Job, name: []const u8, corporation: ?[]const u8, times: [6]?i64, shared: bool, user: ?i64, emailable: u8, stretches: [3]?i64) Error!void {
    return feedRow(job, name, corporation, times, shared, user, emailable, stretches, .{ null, null, 0, 0 });
}

/// `feed` with the fleets' columns: the last fleet, when recording began, and the counts
/// of this month and last (null for a NULL).
fn feedFats(job: *Job, times: [6]?i64, fats: [4]?i64) Error!void {
    return feedRow(job, "Ann", null, times, true, 5, 1, .{ null, null, null }, fats);
}

fn feedRow(job: *Job, name: []const u8, corporation: ?[]const u8, times: [6]?i64, shared: bool, user: ?i64, emailable: u8, stretches: [3]?i64, fats: [4]?i64) Error!void {
    var bytes: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    writer.writeInt(i16, 18, .big) catch unreachable;
    for ([_]?[]const u8{ name, corporation }) |field| {
        if (field) |text| {
            writer.writeInt(i32, @intCast(text.len), .big) catch unreachable;
            writer.writeAll(text) catch unreachable;
        } else writer.writeInt(i32, -1, .big) catch unreachable;
    }
    const ints = [_]?i64{ times[0], null, times[1], times[2], times[3], times[4], times[5], user };
    for (ints, 0..) |field, index| {
        if (index == 1) {
            writer.writeInt(i32, 1, .big) catch unreachable;
            writer.writeByte(@intFromBool(shared)) catch unreachable;
        } else if (field) |value| {
            writer.writeInt(i32, 8, .big) catch unreachable;
            writer.writeInt(i64, value, .big) catch unreachable;
        } else writer.writeInt(i32, -1, .big) catch unreachable;
    }
    writer.writeInt(i32, 1, .big) catch unreachable;
    writer.writeByte(emailable) catch unreachable;
    for (stretches ++ fats) |field| {
        if (field) |value| {
            writer.writeInt(i32, 8, .big) catch unreachable;
            writer.writeInt(i64, value, .big) catch unreachable;
        } else writer.writeInt(i32, -1, .big) catch unreachable;
    }
    var row: query.Row = .{ .reader = .init(writer.buffered()), .columns = 18 };
    _ = try row.reader.int16();
    return job.takeRow(&row);
}

test "inactivity: each row read back is checked, with a named error" {
    const old = test_now - 40 * day;
    var job: Job = .init(test_now, .{});
    // Login, game, leave start and end, check-in, total.
    try feed(&job, "Ann", "Corp", .{ null, null, null, null, null, 2 }, false, 5);
    try feed(&job, "Bee", null, .{ old, old - day, test_now - day, test_now + day, old, 2 }, true, 6);
    try testing.expectEqual(@as(u32, 2), job.count);
    try testing.expectEqual(@as(?i64, old), job.rows[1].seen(.login));
    try testing.expectEqualStrings("", job.rows[1].corporationSlice());
    var bad: Job = .init(test_now, .{});
    try testing.expectError(error.NameInvalid, feed(&bad, "", null, .{ null, null, null, null, null, 1 }, false, 5));
    try testing.expectError(error.CorporationInvalid, feed(&bad, "Ann", "", .{ null, null, null, null, null, 1 }, false, 5));
    try testing.expectError(error.TimeInvalid, feed(&bad, "Ann", null, .{ -1, null, null, null, null, 1 }, false, 5));
    // A time in game with nothing shared.
    try testing.expectError(error.TimeInvalid, feed(&bad, "Ann", null, .{ null, old, null, null, null, 1 }, false, 5));
    try testing.expectError(error.LeaveInvalid, feed(&bad, "Ann", null, .{ null, null, old, null, null, 1 }, false, 5));
    try testing.expectError(error.LeaveInvalid, feed(&bad, "Ann", null, .{ null, null, test_now + day, test_now, null, 1 }, false, 5));
    try testing.expectError(error.LeaveInvalid, feed(&bad, "Ann", null, .{ null, null, old, test_now, null, 1 }, false, 5));
    // Seen within the filter by either time: the later one counts.
    try testing.expectError(error.SeenInvalid, feed(&bad, "Ann", null, .{ test_now - day, null, null, null, null, 1 }, false, 5));
    try testing.expectError(error.SeenInvalid, feed(&bad, "Ann", null, .{ old, test_now - 29 * day, null, null, null, 1 }, true, 5));
    try testing.expectError(error.TotalInvalid, feed(&bad, "Ann", null, .{ null, null, null, null, null, 0 }, false, 5));
    try testing.expectError(error.TotalInvalid, feed(&bad, "Ann", null, .{ null, null, null, null, null, null }, false, 5));
    try testing.expectError(error.UserInvalid, feed(&bad, "Ann", null, .{ null, null, null, null, null, 1 }, false, 0));
    try testing.expectError(error.EmailableInvalid, feedEmailable(&bad, "Ann", null, .{ null, null, null, null, null, 1 }, false, 5, 2));
    try testing.expectEqual(@as(u32, 0), bad.count);
    try testing.expect(job.rows[0].emailable);
    // Stretches: a date with no start of recording, or with nothing shared, is refused.
    try testing.expectError(error.TimeInvalid, feedStretches(&bad, .{ null, null, null, null, null, 1 }, .{ null, old, null }));
    try testing.expectError(error.TimeInvalid, feedAll(&bad, "Ann", null, .{ null, null, null, null, null, 1 }, false, 5, 1, .{ old, null, null }));
    try testing.expectEqual(@as(u32, 0), bad.count);
    // A total below the rows before this page's.
    var later: Job = .init(test_now, .{ .page = 1 });
    try testing.expectError(error.TotalInvalid, feed(&later, "Ann", null, .{ null, null, null, null, null, rows_max }, false, 5));
    try feed(&later, "Ann", null, .{ null, null, null, null, null, rows_max + 1 }, false, 5);
    var full: Job = .init(test_now, .{});
    full.count = rows_max;
    try testing.expectError(error.RowsTooMany, feed(&full, "Ann", null, .{ null, null, null, null, null, rows_max + 1 }, false, 5));
}

test "inactivity: what counts as seen: any login, an hour or two in game" {
    try testing.expectEqual(View{ .seen = .hour }, try parseView("seen=hour"));
    try testing.expectEqual(View{ .days = 14, .seen = .two_hours, .page = 1 }, try parseView("days=14&seen=two&page=1"));
    try testing.expectEqual(View{}, try parseView("seen=login"));
    for ([_][]const u8{ "seen=", "seen=Hour", "seen=hours", "seen=hour&seen=two", "seen=3" }) |text| {
        try testing.expectError(error.QueryInvalid, parseView(text));
    }
    try testing.expect(std.mem.find(u8, ListInactive.text, "CASE $4::int2 WHEN 1 THEN CASE WHEN shared THEN coalesce(hour_end, since_at) END") != null);
    try testing.expect(std.mem.find(u8, ListInactive.text, "WHEN 2 THEN CASE WHEN shared THEN coalesce(two_hours_end, since_at) END") != null);
    try testing.expect(std.mem.find(u8, ListInactive.text, "(SELECT ti.hour_end FROM user_time_in_game ti WHERE ti.user_id = u.id) AS hour_end") != null);
    // By an hour: the stretch's end, or when recording began; never the login.
    const old = test_now - 40 * day;
    var job: Job = .init(test_now, .{ .seen = .hour });
    try feedStretches(&job, .{ test_now - day, test_now - day, null, null, null, 3 }, .{ old - day, old, null });
    try testing.expectEqual(@as(?i64, old), job.rows[0].seen(.hour));
    try testing.expectEqual(@as(?i64, old - day), job.rows[0].seen(.two_hours));
    try testing.expectEqual(@as(?i64, test_now - day), job.rows[0].seen(.login));
    try feedStretches(&job, .{ null, null, null, null, null, 3 }, .{ old, null, null });
    try testing.expectEqual(@as(?i64, old), job.rows[1].seen(.hour));
    // A stretch within the days is refused, as a login within them is by any login.
    var bad: Job = .init(test_now, .{ .seen = .two_hours });
    try testing.expectError(error.SeenInvalid, feedStretches(&bad, .{ null, null, null, null, null, 3 }, .{ old, old, test_now - day }));
    try testing.expectError(error.SeenInvalid, feedStretches(&bad, .{ null, null, null, null, null, 3 }, .{ test_now - day, null, null }));
    // The page: both dates, "none since" with no stretch, every form keeps what counts.
    var buffer: [page_size_max]u8 = undefined;
    job.done = true;
    const page = try render(&buffer, &job, true);
    try testing.expect(std.mem.find(u8, page, "<th>Last hour in game</th><th>Last two hours in game</th>") != null);
    try testing.expect(std.mem.find(u8, page, "<td>none since Wed 2026-11-11 12:00</td>") != null);
    try testing.expect(std.mem.find(u8, page, "<strong>an hour in game</strong>") != null);
    try testing.expect(std.mem.find(u8, page, "not activity: EVE doesn&#39;t tell") != null or std.mem.find(u8, page, "not activity: EVE doesn't tell") != null);
    const forms = std.mem.count(u8, page, "<form ");
    try testing.expectEqual(forms, std.mem.count(u8, page, "name=\"seen\" value=\""));
    // Only the buttons for any login, two hours and a FAT change it.
    try testing.expectEqual(forms - 3, std.mem.count(u8, page, "name=\"seen\" value=\"hour\""));
    try testing.expect(forms > 6);
    try testing.expect(!html.layout.formsNest(page));
}

test "inactivity: by a FAT, the last fleet or when recording began; counts by EVE month" {
    try testing.expectEqual(View{ .seen = .fat }, try parseView("seen=fat"));
    try testing.expect(std.mem.find(u8, ListInactive.text, "WHEN 3 THEN coalesce(fat, fats_since)") != null);
    try testing.expect(std.mem.find(u8, ListInactive.text, "(SELECT max(fm.recorded_at) FROM fleet_members fm WHERE fm.user_id = u.id) AS fat") != null);
    try testing.expect(std.mem.find(u8, ListInactive.text, "AND fm.recorded_at < " ++ month_sql ++ ") AS fats_last_month") != null);
    const old = test_now - 40 * day;
    var job: Job = .init(test_now, .{ .seen = .fat });
    // A login yesterday doesn't count by a FAT; the last fleet does.
    try feedFats(&job, .{ test_now - day, null, null, null, null, 3 }, .{ old, old - 300 * day, 0, 4 });
    try testing.expectEqual(@as(?i64, old), job.rows[0].seen(.fat));
    try testing.expectEqual(@as(?i64, test_now - day), job.rows[0].seen(.login));
    try testing.expectEqual(@as(u32, 4), job.rows[0].fats_last_month);
    // None: counted from when recording began, and still listed.
    try feedFats(&job, .{ null, null, null, null, null, 3 }, .{ null, old - day, 0, 0 });
    try testing.expectEqual(@as(?i64, old - day), job.rows[1].seen(.fat));
    // Nothing recorded at all: no time, and no check-in by a FAT, but on the list.
    try feedFats(&job, .{ null, null, null, null, null, 3 }, .{ null, null, 0, 0 });
    try testing.expectEqual(@as(?i64, null), job.rows[2].seen(.fat));
    try testing.expect(!job.rows[2].canCheckIn(test_now, .fat));
    try testing.expect(job.rows[1].canCheckIn(test_now, .fat));
    var bad: Job = .init(test_now, .{ .seen = .fat });
    try testing.expectError(error.SeenInvalid, feedFats(&bad, .{ null, null, null, null, null, 3 }, .{ test_now - day, old, 1, 0 }));
    try testing.expectError(error.TimeInvalid, feedFats(&bad, .{ null, null, null, null, null, 3 }, .{ old, null, 0, 0 }));
    try testing.expectError(error.TimeInvalid, feedFats(&bad, .{ null, null, null, null, null, 3 }, .{ old, old + 1, 0, 0 }));
    try testing.expectError(error.FatsInvalid, feedFats(&bad, .{ null, null, null, null, null, 3 }, .{ old, old, null, 0 }));
    try testing.expectError(error.FatsInvalid, feedFats(&bad, .{ null, null, null, null, null, 3 }, .{ old, old, 0, -1 }));
    try testing.expectError(error.FatsInvalid, feedFats(&bad, .{ null, null, null, null, null, 3 }, .{ null, old, 2, 0 }));
    try testing.expectEqual(@as(u32, 0), bad.count);
    var buffer: [page_size_max]u8 = undefined;
    job.done = true;
    const page = try render(&buffer, &job, true);
    try testing.expect(std.mem.find(u8, page, "<th>Last FAT</th><th>FATs this month</th><th>FATs last month</th>") != null);
    try testing.expect(std.mem.find(u8, page, "<td>Sat 2026-11-21 12:00</td><td>0</td><td>4</td>") != null or
        std.mem.find(u8, page, "</td><td>0</td><td>4</td>") != null);
    try testing.expect(std.mem.find(u8, page, "<td>none since ") != null);
    try testing.expect(std.mem.find(u8, page, "<strong>a FAT</strong>") != null);
    try testing.expect(!html.layout.formsNest(page));
}

test "inactivity: the stand-in's columns and rows a page are the statement's" {
    const stand_in = @import("../pg/stand_in.zig");
    const stand_in_login = @import("../pg/stand_in_login.zig");
    try testing.expectEqual(ListInactive.column_types.len, stand_in_login.inactive_types.len);
    for (ListInactive.column_types, stand_in_login.inactive_types) |kind, letter| {
        const want: u8 = switch (kind) {
            .bool => 'b',
            .int8 => '8',
            .text => 't',
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(want, letter);
    }
    try testing.expectEqual(rows_max, stand_in.inactive_rows_max);
}
