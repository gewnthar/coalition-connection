//! The notifications page's job (roadmap core 72): one person's newest alerts, their
//! choices of alert kinds, and the page's two forms.
//!
//! Job:
//!   `Read` reads, for the session's user only, a head row (their timezone, the newest
//!   alert they marked as read, the kinds they chose and the features they ticked) and
//!   their newest `alerts_shown_max` alerts, newest first, each with its character's name.
//!   The forms' statements are src/alerts/watch.zig's `SetChoices` and `MarkSeen`; one job
//!   runs any of the three. Opening the page changes nothing.
//!
//! Inputs:
//!   Rows read back (untrusted, decoded with named errors).
//!
//! Outputs:
//!   The head and the alerts, for src/live/notifications_page.zig.
//!
//! Limits (src/constants.zig): alerts_shown_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("root.zig");
const account = @import("account.zig");
const features = @import("features.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const route = @import("../esi/route.zig");
const kinds = @import("../alerts/kinds.zig");
const contracts_store = @import("../esi/contracts_store.zig");
const watch = @import("../alerts/watch.zig");
const hook = @import("../alerts/hook.zig");

pub const shown_max = constants.alerts_shown_max;
const name_size_max = users.name_size_max;

pub const Error = users.Error || account.Error || query.Error || kinds.Error || error{
    /// More alerts than the page shows, or a second head row, or none.
    RowsTooMany,
    /// An ID, kind, event or time outside its range, or a value of the wrong type.
    ValueInvalid,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

/// How many contracts and projects lists the person's watches read whose last read was
/// given up for too many pages (src/esi/contracts_store.zig, src/esi/projects_store.zig):
/// their own characters' contracts, and each corporation's once, through the keys.
const stopped_lists_sql = std.fmt.comptimePrint("((SELECT count(*) FROM characters c JOIN alert_watches w ON w.character_id = c.character_id AND w.kind = {[own]d} " ++
    "JOIN contract_lists l ON NOT l.corporation AND l.owner_id = c.character_id WHERE c.user_id = u.id AND l.failure = {[too_many]d}) + " ++
    "(SELECT count(DISTINCT l.owner_id) FROM characters c JOIN alert_watches w ON w.character_id = c.character_id AND w.kind = {[corp]d} " ++
    "JOIN contract_lists l ON l.corporation AND l.owner_id = c.corporation_id WHERE c.user_id = u.id AND l.failure = {[too_many]d}) + " ++
    "(SELECT count(DISTINCT l.corporation_id) FROM characters c JOIN alert_watches w ON w.character_id = c.character_id AND w.kind = {[projects]d} " ++
    "JOIN project_lists l ON l.corporation_id = c.corporation_id WHERE c.user_id = u.id AND l.failure = {[too_many]d}))::int8", .{
    .own = kinds.contracts_own,
    .corp = kinds.contracts_corp,
    .projects = kinds.projects_corp,
    .too_many = @backingInt(contracts_store.Failure.too_many),
});

/// The head row, then the alerts, newest first.
pub const Read = query.Statement(std.fmt.comptimePrint(
    "SELECT 0::int2, u.timezone, u.alerts_seen_id, " ++
        "(SELECT coalesce(bit_or(1::int8 << a.kind), 0) FROM alert_choices a WHERE a.user_id = u.id), " ++
        "(SELECT coalesce(bit_or(1::int8 << f.feature), 0) FROM user_features f WHERE f.user_id = u.id), " ++
        "(SELECT coalesce(bit_or(1::int8 << a.kind), 0) FROM alert_choices a WHERE a.user_id = u.id AND a.email), NULL::text, " ++
        "coalesce((SELECT CASE WHEN c.confirmed_version IS NULL THEN 0 WHEN NOT c.alerts THEN 1 ELSE 2 END::int2 " ++
        "FROM contact_addresses c WHERE c.user_id = u.id), 0::int2), " ++
        "(CASE WHEN EXISTS (SELECT 1 FROM alert_hooks h WHERE h.user_id = u.id) THEN 1 WHEN u.alert_hook_lost_at IS NOT NULL THEN 2 ELSE 0 END)::int2, " ++
        "(SELECT coalesce(bit_or(1::int8 << a.kind), 0) FROM alert_choices a WHERE a.user_id = u.id AND a.discord), " ++ stopped_lists_sql ++ " FROM users u WHERE u.id = $1 " ++
        "UNION ALL (SELECT 1::int2, " ++ kinds.wordsSql("a") ++ ", a.id, NULL, NULL, a.character_id, c.name, a.kind, a.event, " ++
        "extract(epoch FROM a.about_at)::int8, extract(epoch FROM a.made_at)::int8 " ++
        "FROM alerts a JOIN characters c ON c.character_id = a.character_id WHERE a.user_id = $1 ORDER BY a.id DESC LIMIT {d}) " ++
        "ORDER BY 1, 3 DESC",
    .{shown_max},
), &.{.int8}, &.{ .int2, .text, .int8, .int8, .int8, .int8, .text, .int2, .int2, .int8, .int8 });

pub const Event = kinds.Event;

pub const Alert = struct {
    id: i64,
    character_id: u32,
    name_len: u8,
    name: [name_size_max]u8,
    kind: u6,
    event: Event,
    /// Unix seconds: the queue's or extractor's end; null for a queue with none.
    about: ?i64,
    made: i64,
    /// A planet's or a contract's alert: its words (src/alerts/kinds.zig); empty for another
    /// kind.
    planet_len: u16 = 0,
    planet: [kinds.about_words_size_max]u8 = undefined,

    pub fn nameSlice(alert: *const Alert) []const u8 {
        assert(alert.name_len > 0 and alert.name_len <= name_size_max);
        assert(alert.id > 0);
        return alert.name[0..alert.name_len];
    }

    pub fn planetSlice(alert: *const Alert) []const u8 {
        assert(alert.planet_len <= kinds.about_words_size_max);
        assert((alert.planet_len > 0) == kinds.hasWords(alert.kind));
        return alert.planet[0..alert.planet_len];
    }
};

pub const Action = enum(u8) { read, choose, seen, hook };

/// Whether alert emails can reach the person: no confirmed address, one with the Alerts
/// choice on the account page off, or one they can.
pub const Reach = enum(u8) { no_address = 0, alerts_off = 1, reachable = 2 };

/// The person's Discord webhook: none, one set, or none since Discord said the last one
/// is gone.
pub const Hook = enum(u8) { none = 0, set = 1, lost = 2 };

pub const Job = struct {
    user: users.UserId,
    action: Action,
    /// The kinds to choose and those also by email, or the newest alert to mark as read.
    set: kinds.Set = 0,
    /// Null keeps each kind's email choice as stored.
    emailed_set: ?kinds.Set = 0,
    /// The kinds to choose also to Discord.
    discord_set: kinds.Set = 0,
    /// A webhook form's change, and the webhook a set seals.
    hook_change: hook.Change = .test_post,
    sealed_hook: hook.SealedHook = .{},
    up_to: i64 = 0,
    query: query.Query = undefined,
    headed: bool = false,
    timezone: account.Timezone = .{},
    seen_id: i64 = 0,
    chosen: kinds.Set = 0,
    /// The kinds chosen also by email, and whether an email can reach the person.
    emailed: kinds.Set = 0,
    reach: Reach = .no_address,
    /// The kinds chosen also to Discord, and the webhook's state.
    discord: kinds.Set = 0,
    hook: Hook = .none,
    ticked: features.Set = 0,
    /// Contracts lists whose last read was given up for more pages than a read takes.
    lists_stopped: u16 = 0,
    alerts: [shown_max]Alert = undefined,
    count: u32 = 0,
    /// A form's statement returned its row: the choice was saved, or the mark moved.
    changed: bool = false,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    /// Sets up the job in place: it is too large to copy.
    pub fn init(job: *Job, user: users.UserId, action: Action, set: kinds.Set, emailed_set: ?kinds.Set, discord_set: kinds.Set, up_to: i64) void {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(set & ~kinds.known == 0 and up_to >= 0);
        assert((emailed_set orelse 0) & ~set == 0 and discord_set & ~set == 0);
        job.* = .{ .user = user, .action = action, .set = set, .emailed_set = emailed_set, .discord_set = discord_set, .up_to = up_to };
        assert(job.count == 0 and job.failure == null);
    }

    /// The job to submit. `job` must stay put until the driver ends it.
    pub fn exchange(job: *Job) driver.Exchange {
        assert(!job.done and job.count == 0);
        assert(job.failure == null);
        return .{ .context = job, .start = start, .receive = receive };
    }

    pub fn shown(job: *const Job) []const Alert {
        assert(job.done and job.failure == null and job.action == .read);
        assert(job.count <= shown_max);
        return job.alerts[0..job.count];
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.count == 0);
        const user: i64 = @intCast(job.user);
        assert(user > 0);
        const choices = if (job.action == .choose)
            watch.choicesParameters(job.user, job.set, job.emailed_set, job.discord_set) catch |err| return job.fail(err)
        else
            undefined;
        job.query = switch (job.action) {
            .read => query.startExtended(writer, Read, &.{.{ .int8 = user }}),
            .choose => query.startExtended(writer, watch.SetChoices, &choices),
            .seen => query.startExtended(writer, watch.MarkSeen, &.{ .{ .int8 = user }, .{ .int8 = job.up_to } }),
            .hook => query.startExtended(writer, hook.ChangeHook, &hook.changeParameters(job.user, job.hook_change, if (job.hook_change == .set) &job.sealed_hook else null)),
        } catch |err| return job.fail(err);
        assert(writer.written().len > 0);
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.failure == null);
        assert(job.query.state != .done);
        _ = writer; // One statement: nothing more is written after `start`.
        const step = job.query.receive(frame) catch |err| return job.fail(err);
        switch (step) {
            .pending => return .pending,
            .row => |row| {
                var fields = row;
                const taken = if (job.action == .read) job.takeRow(&fields) else job.takeChange();
                taken catch |err| return job.fail(err);
                return .pending;
            },
            .done => |outcome| {
                job.done = true;
                if (outcome.sqlstate) |sqlstate| {
                    job.sqlstate = sqlstate;
                    job.failure = error.QueryRefused;
                } else if (job.action == .read and !job.headed) {
                    // No head row: the person is gone.
                    job.failure = error.RowsTooMany;
                }
                return .{ .done = outcome.status };
            },
        }
    }

    fn takeChange(job: *Job) Error!void {
        assert(job.action != .read);
        if (job.changed) return error.RowsTooMany;
        job.changed = true;
        assert(!job.done);
    }

    /// Takes one row of `Read`: the head once, or an alert.
    pub fn takeRow(job: *Job, row: *query.Row) Error!void {
        assert(job.action == .read);
        assert(job.count <= shown_max);
        const kind = try intOf(i16, try row.field());
        const timezone = try row.field();
        const id = try intOf(i64, try row.field());
        switch (kind) {
            0 => {
                if (job.headed) return error.RowsTooMany;
                job.timezone = try account.decodeTimezone(timezone);
                if (id < 0) return error.ValueInvalid;
                job.seen_id = id;
                job.chosen = try kinds.setOf(try intOf(i64, try row.field()));
                job.ticked = features.setOf(try intOf(i64, try row.field())) catch return error.ValueInvalid;
                job.emailed = try kinds.setOf(try intOf(i64, try row.field()));
                // Only a kind chosen is chosen by email.
                if (job.emailed & ~job.chosen != 0) return error.ValueInvalid;
                _ = try row.field();
                const reach = try intOf(i16, try row.field());
                if (reach < 0 or reach > 2) return error.ValueInvalid;
                job.reach = @fromBackingInt(@intCast(reach));
                const webhook = try intOf(i16, try row.field());
                if (webhook < 0 or webhook > 2) return error.ValueInvalid;
                job.hook = @fromBackingInt(@intCast(webhook));
                job.discord = try kinds.setOf(try intOf(i64, try row.field()));
                if (job.discord & ~job.chosen != 0) return error.ValueInvalid;
                const stopped = try intOf(i64, try row.field());
                job.lists_stopped = std.math.cast(u16, stopped) orelse return error.ValueInvalid;
                job.headed = true;
            },
            1 => {
                // An alert's row has no timezone: that column holds a planet's words.
                if (id < 1) return error.ValueInvalid;
                if (job.count == shown_max) return error.RowsTooMany;
                _ = try row.field();
                _ = try row.field();
                try decodeAlert(&job.alerts[job.count], id, row, timezone);
                job.count += 1;
            },
            else => return error.ValueInvalid,
        }
        assert(job.count <= shown_max);
    }

    fn fail(job: *Job, err: Error) error{ExchangeFailed} {
        assert(job.failure == null);
        assert(!job.done);
        job.failure = err;
        return error.ExchangeFailed;
    }
};

/// An alert's columns after its ID: character, name, kind, event, about, made; and the
/// planet's words read before them, present exactly for a planet's alert.
fn decodeAlert(alert: *Alert, id: i64, row: *query.Row, planet: ?[]const u8) Error!void {
    assert(id > 0);
    const character = try intOf(i64, try row.field());
    if (character < 1 or character > route.id_max) return error.ValueInvalid;
    const name = try users.decodeName(try row.field());
    const kind = try kinds.byId(std.math.cast(u64, try intOf(i16, try row.field())) orelse return error.ValueInvalid);
    const event = try intOf(i16, try row.field());
    if (!kinds.eventFits(kind.id, event)) return error.ValueInvalid;
    const about = try optionalInt(try row.field());
    const made = try intOf(i64, try row.field());
    alert.* = .{
        .id = id,
        .character_id = @intCast(character),
        .name_len = @intCast(name.len),
        .name = undefined,
        .kind = kind.id,
        .event = @fromBackingInt(@intCast(event)),
        .about = about,
        .made = made,
    };
    @memcpy(alert.name[0..name.len], name);
    if ((planet != null) != kinds.hasWords(kind.id)) return error.ValueInvalid;
    if (planet) |bytes| {
        if (bytes.len == 0 or bytes.len > 4 * kinds.contract_words_chars_max or !std.unicode.utf8ValidateSlice(bytes)) return error.ValueInvalid;
        // A contract's words may run longer than a line holds: cut at a character's edge.
        const words = kinds.cutWords(bytes);
        @memcpy(alert.planet[0..words.len], words);
        alert.planet_len = @intCast(words.len);
    }
    assert(alert.nameSlice().len == name.len);
}

fn intOf(comptime T: type, field: ?[]const u8) Error!T {
    const bytes = field orelse return error.ValueInvalid;
    return query.decodeInt(T, bytes) catch return error.ValueInvalid;
}

fn optionalInt(field: ?[]const u8) Error!?i64 {
    const bytes = field orelse return null;
    return query.decodeInt(i64, bytes) catch return error.ValueInvalid;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "notifications: the read filters on the person and shows the newest first, bounded" {
    try testing.expect(std.mem.find(u8, Read.text, "FROM users u WHERE u.id = $1") != null);
    try testing.expect(std.mem.find(u8, Read.text, "WHERE a.user_id = $1 ORDER BY a.id DESC LIMIT 200) ORDER BY 1, 3 DESC") != null);
    try testing.expect(std.mem.find(u8, Read.text, "WHERE a.user_id = u.id") != null);
    try testing.expect(std.mem.find(u8, Read.text, "WHERE a.user_id = u.id AND a.email)") != null);
    // A bare 1 is int4 to Postgres, which would widen the UNION's first column past int2.
    try testing.expect(std.mem.find(u8, Read.text, "UNION ALL (SELECT 1::int2, CASE WHEN a.kind = 2 THEN") != null);
    try testing.expect(std.mem.find(u8, Read.text, "WHEN NOT c.alerts THEN 1 ELSE 2 END::int2") != null);
    try testing.expect(std.mem.find(u8, Read.text, "WHEN u.alert_hook_lost_at IS NOT NULL THEN 2 ELSE 0 END)::int2") != null);
    try testing.expect(std.mem.find(u8, Read.text, "WHERE a.user_id = u.id AND a.discord)") != null);
}

fn testField(buffer: []u8, at: *usize, value: ?[]const u8) void {
    const length: i32 = if (value) |bytes| @intCast(bytes.len) else -1;
    std.mem.writeInt(i32, buffer[at.*..][0..4], length, .big);
    at.* += 4;
    if (value) |bytes| {
        @memcpy(buffer[at.*..][0..bytes.len], bytes);
        at.* += bytes.len;
    }
}

fn int(comptime T: type, value: T) [@sizeOf(T)]u8 {
    return std.mem.toBytes(std.mem.nativeToBig(T, value));
}

fn testRow(buffer: []u8, fields: []const ?[]const u8) query.Row {
    var at: usize = 2;
    for (fields) |field| testField(buffer, &at, field);
    std.mem.writeInt(i16, buffer[0..2], @intCast(fields.len), .big);
    return .{ .reader = .{ .body = buffer[0..at], .position = 2 }, .columns = @intCast(fields.len) };
}

test "notifications: rows decode with named errors" {
    var job: Job = undefined;
    job.init(5, .read, 0, 0, 0, 0);
    var buffer: [512]u8 = undefined;
    var unchosen = testRow(&buffer, &.{ &int(i16, 0), null, &int(i64, 3), &int(i64, 0), &int(i64, 2), &int(i64, 2), null, &int(i16, 2), &int(i16, 0), &int(i64, 0), null });
    try testing.expectError(error.ValueInvalid, job.takeRow(&unchosen));
    var unposted = testRow(&buffer, &.{ &int(i16, 0), null, &int(i64, 3), &int(i64, 0), &int(i64, 2), &int(i64, 0), null, &int(i16, 2), &int(i16, 1), &int(i64, 2), null });
    try testing.expectError(error.ValueInvalid, job.takeRow(&unposted));
    var hookless = testRow(&buffer, &.{ &int(i16, 0), null, &int(i64, 3), &int(i64, 2), &int(i64, 2), &int(i64, 0), null, &int(i16, 2), &int(i16, 3), &int(i64, 0), null });
    try testing.expectError(error.ValueInvalid, job.takeRow(&hookless));
    var far = testRow(&buffer, &.{ &int(i16, 0), null, &int(i64, 3), &int(i64, 2), &int(i64, 2), &int(i64, 2), null, &int(i16, 3), &int(i16, 0), &int(i64, 0), null });
    try testing.expectError(error.ValueInvalid, job.takeRow(&far));
    var stopped = testRow(&buffer, &.{ &int(i16, 0), null, &int(i64, 3), &int(i64, 2), &int(i64, 2), &int(i64, 2), null, &int(i16, 1), &int(i16, 1), &int(i64, 2), &int(i64, -1) });
    try testing.expectError(error.ValueInvalid, job.takeRow(&stopped));
    var head = testRow(&buffer, &.{ &int(i16, 0), null, &int(i64, 3), &int(i64, 2), &int(i64, 2), &int(i64, 2), null, &int(i16, 1), &int(i16, 1), &int(i64, 2), &int(i64, 1) });
    try job.takeRow(&head);
    try testing.expect(job.headed);
    try testing.expectEqual(@as(u16, 1), job.lists_stopped);
    try testing.expectEqual(@as(kinds.Set, 2), job.chosen);
    try testing.expectEqual(@as(kinds.Set, 2), job.emailed);
    try testing.expectEqual(Reach.alerts_off, job.reach);
    try testing.expectEqual(Hook.set, job.hook);
    try testing.expectEqual(@as(kinds.Set, 2), job.discord);
    var again = testRow(&buffer, &.{ &int(i16, 0), null, &int(i64, 3), &int(i64, 2), &int(i64, 2), &int(i64, 0), null, &int(i16, 0), &int(i16, 0), &int(i64, 0), null });
    try testing.expectError(error.RowsTooMany, job.takeRow(&again));
    var alert = testRow(&buffer, &.{ &int(i16, 1), null, &int(i64, 9), null, null, &int(i64, 90000001), "Ann Bee", &int(i16, 1), &int(i16, 2), null, &int(i64, 1_800_000_000) });
    try job.takeRow(&alert);
    try testing.expectEqualStrings("Ann Bee", job.alerts[0].nameSlice());
    try testing.expectEqual(Event.stopped, job.alerts[0].event);
    try testing.expectEqual(@as(?i64, null), job.alerts[0].about);
    var bad_event = testRow(&buffer, &.{ &int(i16, 1), null, &int(i64, 9), null, null, &int(i64, 90000001), "Ann Bee", &int(i16, 1), &int(i16, 3), null, &int(i64, 1) });
    try testing.expectError(error.ValueInvalid, job.takeRow(&bad_event));
    var bad_kind = testRow(&buffer, &.{ &int(i16, 1), null, &int(i64, 9), null, null, &int(i64, 90000001), "Ann Bee", &int(i16, 9), &int(i16, 1), null, &int(i64, 1) });
    try testing.expectError(error.KindUnknown, job.takeRow(&bad_kind));
    var bad_character = testRow(&buffer, &.{ &int(i16, 1), null, &int(i64, 9), null, null, &int(i64, 0), "Ann Bee", &int(i16, 1), &int(i16, 1), null, &int(i64, 1) });
    try testing.expectError(error.ValueInvalid, job.takeRow(&bad_character));
    var bad_row = testRow(&buffer, &.{ &int(i16, 4), null, &int(i64, 9), null, null, null, null, null, null, null, null });
    try testing.expectError(error.ValueInvalid, job.takeRow(&bad_row));
    var other = testRow(&buffer, &.{ &int(i16, 0), null, &int(i64, 3), &int(i64, 256), &int(i64, 2), &int(i64, 0), null, &int(i16, 0), &int(i16, 0), &int(i64, 0), null });
    var fresh: Job = undefined;
    fresh.init(5, .read, 0, 0, 0, 0);
    try testing.expectError(error.KindUnknown, fresh.takeRow(&other));
}

test "notifications: the stand-in Postgres describes the read's columns as they are" {
    const stand_in_login = @import("../pg/stand_in_login.zig");
    try testing.expectEqual(Read.column_types.len, stand_in_login.notes_read_types.len);
    for (Read.column_types, stand_in_login.notes_read_types) |kind, letter| {
        const expected: u8 = switch (kind) {
            .int2 => '2',
            .int8 => '8',
            .text => 't',
            else => unreachable,
        };
        try testing.expectEqual(expected, letter);
    }
}
