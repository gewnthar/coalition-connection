//! Time in game (roadmap core 89): the last date each person was in game for an hour or
//! more, and for two hours or more, across all their characters.
//!
//! Job:
//!   ESI's online route gives only a character's latest login and logout. Each read turns
//!   into one session (`sessionOf`): from the login to now while online, or to the logout
//!   once offline. A session joins the person's running stretch (`merge`) when the two
//!   overlap or lie at most `join_gap_s` apart, so two characters online at once for 40
//!   minutes are 40 minutes, not 80. A session wholly after the stretch starts a new one;
//!   one wholly before it is judged alone. Whenever a stretch (or a session judged alone)
//!   reaches an hour or two, its end becomes that date, unless the date kept is later.
//!
//!   Nothing is guessed: when a new login appears between two reads, the earlier session
//!   is already in the stretch up to the last read that saw it online, and no further. A
//!   kept date is a lower bound, never later than the truth.
//!
//!   The sweep reads a character every `offline_due_s` while it was offline, and every
//!   `online_due_s` while online, so a session of an hour is seen at least once, and every
//!   session of 90 minutes or more is credited with an hour at least.
//!
//!   Migration 37 makes `user_time_in_game`: one row a person who ticked Last time in game,
//!   added with the tick, or with a character after the last one went (`since_at`, when
//!   recording began), and deleted when the tick goes or the person's last character does. It keeps the running stretch and the two dates,
//!   and no log of sessions.
//!
//! Inputs:
//!   A parsed online answer (untrusted times) and the time now.
//!
//! Outputs:
//!   A session or a named error; the person's new state; SQL text.

const std = @import("std");
const assert = std.debug.assert;
const parts = @import("character_parts.zig");
const online = @import("online.zig");

/// Seconds ESI may serve an online answer from its cache: a character seen online counts
/// only up to this long before the read, never to a moment it may have left in.
pub const online_cache_s: i64 = 60;
/// Seconds between two sessions that still join one stretch.
pub const join_gap_s: i64 = 300;
/// The two lengths whose latest end is kept.
pub const hour_s: i64 = 3600;
pub const two_hours_s: i64 = 7200;
/// Seconds to the next read of a character seen offline, and of one seen online.
pub const offline_due_s: u32 = 3600;
pub const online_due_s: u32 = 1800;

comptime {
    // An offline read each hour sees any session of an hour at least once; one each half
    // hour while online credits a session of 90 minutes with an hour at least.
    assert(offline_due_s <= hour_s);
    assert(online_due_s + hour_s <= 90 * 60);
    assert(join_gap_s > 0 and join_gap_s < online_due_s);
    assert(two_hours_s == 2 * hour_s);
    assert(online.due_s == offline_due_s);
}

/// One character's session, in Unix seconds; `end` is now while it is online.
pub const Session = struct { start: i64, end: i64 };

pub const SessionError = error{
    /// ESI names no login: nothing is known.
    LoginMissing,
    /// A login later than now.
    LoginAhead,
    /// Offline, with no logout.
    LogoutMissing,
    /// Offline, with a logout older than the login: the session's end is unknown.
    LogoutBeforeLogin,
};

/// The character's latest session as one read shows it: while online, up to ESI's cache
/// time before now (or the login, if later). A logout later than now is cut to now.
pub fn sessionOf(answer: parts.Online, now: i64) SessionError!Session {
    assert(now >= 0);
    assert(answer.last_login == null or answer.last_login.? >= 0);
    const login = answer.last_login orelse return error.LoginMissing;
    if (login > now) return error.LoginAhead;
    if (answer.online) return .{ .start = login, .end = @max(login, now - online_cache_s) };
    const logout = answer.last_logout orelse return error.LogoutMissing;
    if (logout < login) return error.LogoutBeforeLogin;
    const session: Session = .{ .start = login, .end = @min(logout, now) };
    assert(session.start <= session.end and session.end <= now);
    return session;
}

/// A person's kept state: the running stretch (null before the first session) and the
/// end of the latest stretch of an hour or more and of two hours or more.
pub const State = struct {
    stretch: ?Session = null,
    hour_end: ?i64 = null,
    two_hours_end: ?i64 = null,
};

fn later(a: ?i64, b: ?i64) ?i64 {
    const first = a orelse return b;
    const second = b orelse return first;
    return @max(first, second);
}

/// `span`'s end when it lasts `length` or more.
fn endIfAtLeast(span: Session, length: i64) ?i64 {
    assert(span.start <= span.end);
    assert(length > 0);
    return if (span.end - span.start >= length) span.end else null;
}

/// The state after `session`, as `MergeSql` computes it in Postgres.
pub fn merge(state: State, session: Session) State {
    assert(session.start <= session.end);
    assert(state.stretch == null or state.stretch.?.start <= state.stretch.?.end);
    var stretch = session;
    if (state.stretch) |old| {
        const overlaps = session.start <= old.end + join_gap_s and session.end >= old.start - join_gap_s;
        if (overlaps) {
            stretch = .{ .start = @min(old.start, session.start), .end = @max(old.end, session.end) };
        } else if (session.start <= old.end + join_gap_s) {
            stretch = old; // Wholly before the stretch: judged alone below.
        }
    }
    const result: State = .{
        .stretch = stretch,
        .hour_end = later(later(state.hour_end, endIfAtLeast(stretch, hour_s)), endIfAtLeast(session, hour_s)),
        .two_hours_end = later(later(state.two_hours_end, endIfAtLeast(stretch, two_hours_s)), endIfAtLeast(session, two_hours_s)),
    };
    assert(result.stretch.?.start <= result.stretch.?.end);
    assert((result.hour_end orelse 0) >= (state.hour_end orelse 0));
    return result;
}

/// Migration 37.
pub const schema_sql = std.fmt.comptimePrint(
    \\CREATE TABLE user_time_in_game (
    \\    user_id int8 PRIMARY KEY REFERENCES users (id) ON DELETE CASCADE,
    \\    since_at timestamptz NOT NULL DEFAULT now(),
    \\    stretch_start timestamptz,
    \\    stretch_end timestamptz,
    \\    hour_end timestamptz,
    \\    two_hours_end timestamptz,
    \\    CHECK ((stretch_start IS NULL) = (stretch_end IS NULL) AND stretch_start <= stretch_end)
    \\);
    \\INSERT INTO user_time_in_game (user_id) SELECT user_id FROM user_features WHERE feature = {[feature]d};
    \\CREATE FUNCTION user_time_in_game_ticked() RETURNS trigger LANGUAGE plpgsql AS $ticked$
    \\BEGIN
    \\    IF NEW.feature = {[feature]d} THEN
    \\        INSERT INTO user_time_in_game (user_id) VALUES (NEW.user_id) ON CONFLICT (user_id) DO NOTHING;
    \\    END IF;
    \\    RETURN NULL;
    \\END
    \\$ticked$;
    \\CREATE TRIGGER user_time_in_game_tick_added AFTER INSERT ON user_features
    \\    FOR EACH ROW EXECUTE FUNCTION user_time_in_game_ticked();
    \\CREATE FUNCTION user_time_in_game_unticked() RETURNS trigger LANGUAGE plpgsql AS $unticked$
    \\BEGIN
    \\    IF OLD.feature = {[feature]d} THEN
    \\        DELETE FROM user_time_in_game WHERE user_id = OLD.user_id;
    \\    END IF;
    \\    RETURN NULL;
    \\END
    \\$unticked$;
    \\CREATE TRIGGER user_time_in_game_tick_gone AFTER DELETE ON user_features
    \\    FOR EACH ROW EXECUTE FUNCTION user_time_in_game_unticked();
    \\CREATE FUNCTION user_time_in_game_character_gone() RETURNS trigger LANGUAGE plpgsql AS $gone$
    \\BEGIN
    \\    DELETE FROM user_time_in_game WHERE user_id = OLD.user_id
    \\        AND NOT EXISTS (SELECT 1 FROM characters WHERE user_id = OLD.user_id);
    \\    RETURN NULL;
    \\END
    \\$gone$;
    \\CREATE TRIGGER user_time_in_game_character_gone AFTER DELETE ON characters
    \\    FOR EACH ROW EXECUTE FUNCTION user_time_in_game_character_gone();
    \\CREATE FUNCTION user_time_in_game_character_added() RETURNS trigger LANGUAGE plpgsql AS $added$
    \\BEGIN
    \\    INSERT INTO user_time_in_game (user_id) SELECT NEW.user_id FROM user_features
    \\        WHERE user_id = NEW.user_id AND feature = {[feature]d} ON CONFLICT (user_id) DO NOTHING;
    \\    RETURN NULL;
    \\END
    \\$added$;
    \\CREATE TRIGGER user_time_in_game_character_added AFTER INSERT ON characters
    \\    FOR EACH ROW EXECUTE FUNCTION user_time_in_game_character_added()
, .{ .feature = online.feature_id });

const joins = "(t.stretch_end IS NOT NULL AND EXCLUDED.stretch_start <= t.stretch_end + interval '300 seconds' " ++
    "AND EXCLUDED.stretch_end >= t.stretch_start - interval '300 seconds')";
const after = "(t.stretch_end IS NULL OR EXCLUDED.stretch_start > t.stretch_end + interval '300 seconds')";
const new_start = "(CASE WHEN " ++ joins ++ " THEN least(t.stretch_start, EXCLUDED.stretch_start) WHEN " ++ after ++
    " THEN EXCLUDED.stretch_start ELSE t.stretch_start END)";
const new_end = "(CASE WHEN " ++ joins ++ " THEN greatest(t.stretch_end, EXCLUDED.stretch_end) WHEN " ++ after ++
    " THEN EXCLUDED.stretch_end ELSE t.stretch_end END)";

fn keptEnd(comptime column: []const u8, comptime seconds: i64) []const u8 {
    comptime assert(seconds == hour_s or seconds == two_hours_s);
    comptime assert(std.mem.endsWith(u8, column, "_end"));
    return std.fmt.comptimePrint("{[c]s} = greatest(t.{[c]s}, EXCLUDED.{[c]s}, CASE WHEN {[e]s} - {[s]s} >= interval '{[n]d} seconds' THEN {[e]s} END)", .{
        .c = column,
        .e = new_end,
        .s = new_start,
        .n = seconds,
    });
}

/// A CTE for a store statement whose guard is `ok`: session $`start` to $`end` (Unix
/// seconds, both null when none is known) joins person $`user`'s state, as `merge` does.
pub fn mergeSql(comptime user: u8, comptime start: u8, comptime end: u8) []const u8 {
    comptime assert(join_gap_s == 300 and hour_s == 3600 and two_hours_s == 7200);
    comptime assert(user != start and start != end and user != end);
    return std.fmt.comptimePrint("played AS (INSERT INTO user_time_in_game AS t (user_id, stretch_start, stretch_end, hour_end, two_hours_end) " ++
        "SELECT ${[u]d}, to_timestamp(${[s]d}), to_timestamp(${[e]d}), " ++
        "CASE WHEN ${[e]d} - ${[s]d} >= 3600 THEN to_timestamp(${[e]d}) END, CASE WHEN ${[e]d} - ${[s]d} >= 7200 THEN to_timestamp(${[e]d}) END " ++
        "FROM ok WHERE ${[s]d}::int8 IS NOT NULL AND ${[e]d}::int8 IS NOT NULL ON CONFLICT (user_id) DO UPDATE SET " ++
        "stretch_start = {[ns]s}, stretch_end = {[ne]s}, {[h1]s}, {[h2]s}), ", .{
        .u = user,
        .s = start,
        .e = end,
        .ns = new_start,
        .ne = new_end,
        .h1 = keptEnd("hour_end", hour_s),
        .h2 = keptEnd("two_hours_end", two_hours_s),
    });
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "time in game: a read becomes a session, or a named error" {
    const now: i64 = 100_000;
    try testing.expectEqual(Session{ .start = 90_000, .end = now - 60 }, try sessionOf(.{ .online = true, .last_login = 90_000, .last_logout = 80_000 }, now));
    // A login within the cache time: the session is the login alone.
    try testing.expectEqual(Session{ .start = now - 30, .end = now - 30 }, try sessionOf(.{ .online = true, .last_login = now - 30 }, now));
    try testing.expectEqual(Session{ .start = 90_000, .end = 95_000 }, try sessionOf(.{ .online = false, .last_login = 90_000, .last_logout = 95_000 }, now));
    try testing.expectEqual(Session{ .start = 90_000, .end = now }, try sessionOf(.{ .online = false, .last_login = 90_000, .last_logout = now + 60 }, now));
    try testing.expectError(error.LoginMissing, sessionOf(.{ .online = true }, now));
    try testing.expectError(error.LoginAhead, sessionOf(.{ .online = true, .last_login = now + 1 }, now));
    try testing.expectError(error.LogoutMissing, sessionOf(.{ .online = false, .last_login = 90_000 }, now));
    try testing.expectError(error.LogoutBeforeLogin, sessionOf(.{ .online = false, .last_login = 90_000, .last_logout = 89_999 }, now));
    // A login later than now is told before a missing logout.
    try testing.expectError(error.LoginAhead, sessionOf(.{ .online = false, .last_login = now + 1 }, now));
}

fn s(start: i64, end: i64) Session {
    return .{ .start = start, .end = end };
}

test "time in game: overlapping characters count once" {
    var state: State = .{};
    state = merge(state, s(0, 2400));
    state = merge(state, s(0, 2400));
    try testing.expectEqual(s(0, 2400), state.stretch.?);
    try testing.expectEqual(@as(?i64, null), state.hour_end);
    state = merge(state, s(1200, 3600));
    try testing.expectEqual(@as(?i64, 3600), state.hour_end);
    try testing.expectEqual(@as(?i64, null), state.two_hours_end);
}

test "time in game: a gap of 5 minutes joins, a second more doesn't" {
    const joined = merge(merge(.{}, s(0, 1800)), s(1800 + 300, 3900));
    try testing.expectEqual(s(0, 3900), joined.stretch.?);
    try testing.expectEqual(@as(?i64, 3900), joined.hour_end);
    const apart = merge(merge(.{}, s(0, 1800)), s(1800 + 301, 3900));
    try testing.expectEqual(s(2101, 3900), apart.stretch.?);
    try testing.expectEqual(@as(?i64, null), apart.hour_end);
    // A gap before the stretch joins the same way.
    const before = merge(merge(.{}, s(2100, 3900)), s(0, 1800));
    try testing.expectEqual(s(0, 3900), before.stretch.?);
    const before_apart = merge(merge(.{}, s(2101, 3900)), s(0, 1800));
    try testing.expectEqual(s(2101, 3900), before_apart.stretch.?);
}

test "time in game: a login of a minute, and an older session judged alone" {
    var state = merge(.{}, s(10_000, 10_060));
    try testing.expectEqual(@as(?i64, null), state.hour_end);
    state = merge(state, s(0, 7200));
    try testing.expectEqual(s(10_000, 10_060), state.stretch.?);
    try testing.expectEqual(@as(?i64, 7200), state.hour_end);
    try testing.expectEqual(@as(?i64, 7200), state.two_hours_end);
    // A later short stretch never lowers a date.
    state = merge(state, s(20_000, 20_010));
    try testing.expectEqual(@as(?i64, 7200), state.two_hours_end);
}

test "time in game: a relog between reads counts up to the last read online" {
    const now0: i64 = 1_000_000;
    var state = merge(.{}, try sessionOf(.{ .online = true, .last_login = now0 - 1800 }, now0));
    // Half an hour on, a new login: the first session ended unseen after now0.
    const relog = try sessionOf(.{ .online = true, .last_login = now0 + 1200, .last_logout = now0 + 900 }, now0 + 1800);
    state = merge(state, relog);
    try testing.expectEqual(s(now0 + 1200, now0 + 1800 - 60), state.stretch.?);
    try testing.expectEqual(@as(?i64, null), state.hour_end);
}

test "time in game: a stretch over midnight keeps growing" {
    const midnight: i64 = 1_798_761_600; // 2027-01-01 00:00 UTC.
    var state = merge(.{}, s(midnight - 3000, midnight - 1200));
    state = merge(state, s(midnight - 3000, midnight + 600));
    try testing.expectEqual(@as(?i64, midnight + 600), state.hour_end);
    state = merge(state, s(midnight - 3000, midnight + 4200));
    try testing.expectEqual(@as(?i64, midnight + 4200), state.two_hours_end);
}

test "time in game: the SQL mirrors the merge" {
    const text = comptime mergeSql(5, 6, 7);
    try testing.expect(std.mem.find(u8, text, "EXCLUDED.stretch_start <= t.stretch_end + interval '300 seconds'") != null);
    try testing.expect(std.mem.find(u8, text, ">= interval '3600 seconds' THEN") != null);
    try testing.expect(std.mem.find(u8, text, ">= interval '7200 seconds' THEN") != null);
    try testing.expect(std.mem.find(u8, text, "FROM ok WHERE $6::int8 IS NOT NULL AND $7::int8 IS NOT NULL") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "IF NEW.feature = 2 THEN") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "AFTER DELETE ON characters") != null);
}
