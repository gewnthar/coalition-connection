//! Alerts' storage and their scheduled reads (roadmap core 72): migration 24, the
//! statement by which the alerts sweep judges and claims watched characters, and the
//! statements of the notifications page.
//!
//! Job:
//!   Migration 24 makes `alert_choices` (a row for each person and kind they turned on),
//!   `alerts` (a row for each alert: the person, the character, the kind, what happened,
//!   the time it is about and when it was made, never words) and `alert_watches` (a row
//!   for each character to look at: its kind, state, step and when it is due). Watches come
//!   and go by triggers, as character_online's do: a character has one for a kind while its
//!   person chose the kind, ticked the kind's feature and holds a token with the kind's
//!   scope. A character's alerts of a kind go with its watch. `users.alerts_seen_id` is the
//!   newest alert the person marked as read.
//!
//!   A watch takes two steps in turn. Read: `Claim` takes due rows at step read, makes each
//!   due again in `alerts_judge_wait_s` at step judge, and returns them, so the sweep
//!   starts a background read of each one's skill queue alone. Judge: the same statement
//!   takes due rows at step judge, looks at the stored queue, writes the new state, adds an
//!   alert if it got worse and sets the next read. That is one statement, so a restart can
//!   neither lose an alert nor tell it twice. It also deletes alerts older than
//!   `alerts_kept_days`, through an index.
//!
//!   States: fine, ending (the queue ends within a day) and stopped (empty, ended or
//!   paused). Fine to ending, or either to stopped, is an alert; a first judgment tells
//!   only ending. The next read is a day before the queue's end when fine, at its end
//!   when ending and a day on when stopped, always between an hour and a day away. A queue
//!   not read in the last hour isn't judged: the next read is three hours on.
//!
//! Inputs:
//!   Claimed rows read back (untrusted, decoded with named errors).
//!
//! Outputs:
//!   Statement texts; claimed (character, person) pairs and the number judged.
//!
//! Limits (src/constants.zig): alerts_judge_max, alerts_judge_wait_s, alerts_kept_days,
//! alerts_expire_max, alerts_shown_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const route = @import("../esi/route.zig");
const kinds = @import("kinds.zig");
const features = @import("../users/features.zig");
const mail = @import("mail.zig");
const hook = @import("hook.zig");

pub const judge_max: u8 = constants.alerts_judge_max;
pub const State = enum(u8) { fine = 0, ending = 1, stopped = 2 };
pub const Step = enum(u8) { read = 0, judge = 1 };
/// The audit actions a change of choices logs, one entry per kind.
pub const chosen_action = "alert.chosen";
pub const dropped_action = "alert.dropped";
pub const email_on_action = "alert.email.on";
pub const email_off_action = "alert.email.off";
pub const discord_on_action = "alert.discord.on";
pub const discord_off_action = "alert.discord.off";

const day_s: u32 = 86_400;
const hour_s: u32 = 3_600;
const skill_queues: u8 = kinds.skill_queues;
const queue_route: u8 = @backingInt(kinds.all[skill_queues - 1].part.routeOf());

comptime {
    assert(judge_max > 0 and constants.alerts_judge_wait_s < hour_s);
    assert(constants.alerts_kept_days > 0 and constants.alerts_expire_max > 0);
    assert(@backingInt(State.stopped) == 2 and @backingInt(Step.judge) == 1);
}

/// SQL rows (kind, feature, scope) of the kinds `list`, for the watches' triggers.
pub fn kindsValues(comptime list: []const kinds.Kind) []const u8 {
    comptime {
        assert(list.len > 0);
        var text: []const u8 = "(VALUES ";
        for (list, 0..) |kind, index| {
            if (index > 0) text = text ++ ", ";
            text = text ++ std.fmt.comptimePrint("({d}, {d}, {d}::int8)", .{ kind.id, kind.feature, kind.scope });
        }
        assert(text.len > "(VALUES ".len);
        return text ++ ") AS k(kind, feature, scope)";
    }
}

/// SQL list of the features some kind of `list` needs.
pub fn kindsFeatures(comptime list: []const kinds.Kind) []const u8 {
    comptime {
        assert(list.len > 0);
        var text: []const u8 = "";
        var seen: features.Set = 0;
        for (list) |kind| {
            if ((seen & (@as(features.Set, 1) << kind.feature)) != 0) continue;
            seen |= @as(features.Set, 1) << kind.feature;
            text = text ++ (if (text.len == 0) "" else ", ") ++ std.fmt.comptimePrint("{d}", .{kind.feature});
        }
        assert(text.len > 0);
        return text;
    }
}

/// The kinds there were when migration 24 ran: its text never changes, and migration 29
/// replaces its functions with ones that know every kind (src/alerts/planets_watch.zig).
const migration24_kinds = kinds.all[0..1];

/// The body of the function that makes person `uid`'s watches what they should be, for
/// the kinds `list`.
pub fn syncSql(comptime list: []const kinds.Kind) []const u8 {
    return syncSqlHeld(list, "<> 0");
}

/// As `syncSql`, but a watch needs every scope of its kind: a kind may take more than
/// one (Mercenary dens). Migrations from 33 on use it; the older ones' texts stay as they
/// ran.
pub fn syncSqlWhole(comptime list: []const kinds.Kind) []const u8 {
    return syncSqlHeld(list, "= k.scope");
}

fn syncSqlHeld(comptime list: []const kinds.Kind, comptime held: []const u8) []const u8 {
    comptime assert(list.len > 0 and list.len <= kinds.all.len);
    comptime assert(list[0].id == kinds.skill_queues);
    return std.fmt.comptimePrint(
        \\    WITH wanted AS (
        \\        SELECT c.character_id, k.kind FROM characters c
        \\        JOIN esi_tokens t ON t.character_id = c.character_id
        \\        JOIN alert_choices a ON a.user_id = c.user_id
        \\        JOIN {[values]s} ON k.kind = a.kind
        \\        JOIN user_features f ON f.user_id = c.user_id AND f.feature = k.feature
        \\        WHERE c.user_id = uid AND t.scopes & k.scope {[held]s}
        \\    ), gone AS (
        \\        DELETE FROM alert_watches w USING characters c WHERE c.character_id = w.character_id AND c.user_id = uid
        \\            AND NOT EXISTS (SELECT 1 FROM wanted x WHERE x.character_id = w.character_id AND x.kind = w.kind)
        \\    )
        \\    INSERT INTO alert_watches (character_id, kind) SELECT character_id, kind FROM wanted
        \\        ON CONFLICT (character_id, kind) DO NOTHING;
    , .{ .values = kindsValues(list), .held = held });
}

/// The body of the trigger function on a tick or an untick: a feature some kind of `list`
/// needs syncs its person's watches.
pub fn personSql(comptime list: []const kinds.Kind) []const u8 {
    comptime assert(list.len > 0 and list.len <= kinds.all.len);
    comptime assert(list[0].id == kinds.skill_queues);
    return std.fmt.comptimePrint(
        \\BEGIN
        \\    IF TG_OP = 'DELETE' THEN
        \\        IF OLD.feature IN ({[features]s}) THEN
        \\            PERFORM alert_watches_sync(OLD.user_id);
        \\        END IF;
        \\    ELSIF NEW.feature IN ({[features]s}) THEN
        \\        PERFORM alert_watches_sync(NEW.user_id);
        \\    END IF;
        \\    RETURN NULL;
        \\END
    , .{ .features = kindsFeatures(list) });
}

/// Migration 24.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE users ADD COLUMN alerts_seen_id int8 NOT NULL DEFAULT 0;
    \\CREATE TABLE alert_choices (
    \\    user_id int8 NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    \\    kind int2 NOT NULL CHECK (kind BETWEEN 1 AND 62),
    \\    chosen_at timestamptz NOT NULL DEFAULT now(),
    \\    PRIMARY KEY (user_id, kind)
    \\);
    \\CREATE TABLE alert_watches (
    \\    character_id int8 NOT NULL REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    kind int2 NOT NULL CHECK (kind BETWEEN 1 AND 62),
    \\    state int2 CHECK (state BETWEEN 0 AND 2),
    \\    step int2 NOT NULL DEFAULT 0 CHECK (step BETWEEN 0 AND 1),
    \\    due_at timestamptz NOT NULL DEFAULT now(),
    \\    PRIMARY KEY (character_id, kind)
    \\);
    \\CREATE INDEX alert_watches_due ON alert_watches (kind, step, due_at, character_id);
    \\CREATE TABLE alerts (
    \\    id int8 GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    \\    user_id int8 NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    \\    character_id int8 NOT NULL,
    \\    kind int2 NOT NULL,
    \\    event int2 NOT NULL CHECK (event BETWEEN 1 AND 2),
    \\    about_at timestamptz,
    \\    made_at timestamptz NOT NULL DEFAULT now(),
    \\    FOREIGN KEY (character_id, kind) REFERENCES alert_watches (character_id, kind) ON DELETE CASCADE
    \\);
    \\CREATE INDEX alerts_by_user ON alerts (user_id, id);
    \\CREATE INDEX alerts_by_watch ON alerts (character_id, kind);
    \\CREATE INDEX alerts_by_age ON alerts (made_at);
    \\CREATE FUNCTION alert_watches_sync(uid int8) RETURNS void LANGUAGE sql AS $sync$
    \\{[sync]s}
    \\$sync$;
    \\CREATE FUNCTION alert_watches_person() RETURNS trigger LANGUAGE plpgsql AS $person$
    \\{[person]s}
    \\$person$;
    \\CREATE FUNCTION alert_watches_choice() RETURNS trigger LANGUAGE plpgsql AS $choice$
    \\BEGIN
    \\    PERFORM alert_watches_sync(CASE TG_OP WHEN 'DELETE' THEN OLD.user_id ELSE NEW.user_id END);
    \\    RETURN NULL;
    \\END
    \\$choice$;
    \\CREATE TRIGGER alert_watches_choice AFTER INSERT OR DELETE ON alert_choices
    \\    FOR EACH ROW EXECUTE FUNCTION alert_watches_choice();
    \\CREATE TRIGGER alert_watches_tick AFTER INSERT OR DELETE ON user_features
    \\    FOR EACH ROW EXECUTE FUNCTION alert_watches_person();
    \\CREATE FUNCTION alert_watches_token() RETURNS trigger LANGUAGE plpgsql AS $token$
    \\BEGIN
    \\    PERFORM alert_watches_sync(c.user_id) FROM characters c
    \\        WHERE c.character_id = CASE TG_OP WHEN 'DELETE' THEN OLD.character_id ELSE NEW.character_id END;
    \\    RETURN NULL;
    \\END
    \\$token$;
    \\CREATE TRIGGER alert_watches_token AFTER INSERT OR DELETE OR UPDATE OF scopes ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION alert_watches_token()
, .{ .sync = syncSql(migration24_kinds), .person = personSql(migration24_kinds) });

/// Migration 35: a new grant wakes the character's watches when EVE had refused one of its
/// reads. A refused watch waits a day, which nobody who just granted again expects. Only a
/// login writes a token's scopes, never a refresh. Triggers on one event run in the order
/// of their names, so this one, `alert_watches_token`, still sees the refusal that
/// `character_reads_regranted` and the others then clear. Every route is named so the read
/// goes through the table's key, not the whole table.
pub const regrant_sql =
    \\CREATE OR REPLACE FUNCTION alert_watches_token() RETURNS trigger LANGUAGE plpgsql AS $token$
    \\BEGIN
    \\    PERFORM alert_watches_sync(c.user_id) FROM characters c
    \\        WHERE c.character_id = CASE TG_OP WHEN 'DELETE' THEN OLD.character_id ELSE NEW.character_id END;
    \\    IF TG_OP = 'UPDATE' THEN
    \\        UPDATE alert_watches SET due_at = now() WHERE character_id = NEW.character_id AND step = 0 AND due_at > now()
    \\            AND EXISTS (SELECT 1 FROM esi_reads r WHERE r.route = ANY (ARRAY(SELECT generate_series(1, 62)::int2))
    \\                AND r.subject = NEW.character_id AND r.page = 0 AND r.refused_at IS NOT NULL);
    \\    END IF;
    \\    RETURN NULL;
    \\END
    \\$token$
;

/// The skill queue's state, its end and whether it was read in the last hour, for each
/// watch in `due` (columns character_id, kind, state).
const seen_sql = std.fmt.comptimePrint(
    "seen AS (SELECT d.character_id, d.kind, d.state AS was, " ++
        "coalesce((SELECT r.read_at >= now() - interval '{[hour]d} seconds' FROM esi_reads r " ++
        "WHERE r.route = {[route]d} AND r.subject = d.character_id AND r.page = 0 AND r.refused_at IS NULL), false) AS fresh, " ++
        "EXISTS (SELECT 1 FROM esi_reads r WHERE r.route = {[route]d} AND r.subject = d.character_id AND r.page = 0 " ++
        "AND r.refused_at IS NOT NULL) AS refused, " ++
        "(SELECT max(q.finishes_at) FROM character_queue q WHERE q.character_id = d.character_id) AS ends, " ++
        "EXISTS (SELECT 1 FROM character_queue q WHERE q.character_id = d.character_id AND q.finishes_at IS NULL) AS paused " ++
        "FROM due d), " ++
        "judging AS (SELECT s.*, CASE WHEN s.paused OR s.ends IS NULL OR s.ends <= now() THEN 2 " ++
        "WHEN s.ends <= now() + interval '{[day]d} seconds' THEN 1 ELSE 0 END AS state FROM seen s), ",
    .{ .hour = hour_s, .day = day_s, .route = queue_route },
);

/// When a judged watch is next read: a day on when EVE refused its queue (no read is tried
/// until a new grant), three hours on when it wasn't read lately, else by its state,
/// between an hour and a day away.
const next_sql = std.fmt.comptimePrint(
    "CASE WHEN j.refused THEN now() + interval '{[day]d} seconds' " ++
        "WHEN NOT j.fresh THEN now() + interval '{[late]d} seconds' ELSE now() + least(greatest(" ++
        "CASE j.state WHEN 0 THEN j.ends - interval '{[day]d} seconds' - now() WHEN 1 THEN j.ends - now() " ++
        "ELSE interval '{[day]d} seconds' END, interval '{[hour]d} seconds'), interval '{[day]d} seconds') END",
    .{ .late = 3 * hour_s, .day = day_s, .hour = hour_s },
);

/// Judges up to `judge_max` due watches at step judge, adding an alert for each that got
/// worse, deletes up to `alerts_expire_max` alerts older than `alerts_kept_days`, and
/// takes up to $1 due watches at step read to step judge, `alerts_judge_wait_s` on. Rows:
/// each claimed (character, person, null), then one (null, null, number judged). A row
/// another statement holds is skipped. IDs are gathered into arrays first, so even the
/// generic plan finds each row by its key.
pub const Claim = query.Statement(std.fmt.comptimePrint(
    "WITH due AS (SELECT character_id, kind, state FROM alert_watches WHERE kind = {[kind]d} AND character_id = ANY (ARRAY(" ++
        "SELECT character_id FROM alert_watches WHERE kind = {[kind]d} AND step = 1 AND due_at <= now() " ++
        "ORDER BY due_at, character_id LIMIT {[judge]d} FOR UPDATE SKIP LOCKED))), " ++ seen_sql ++
        "judged AS (UPDATE alert_watches w SET state = CASE WHEN j.fresh THEN j.state ELSE w.state END, step = 0, " ++
        "due_at = " ++ next_sql ++ " FROM judging j WHERE w.character_id = j.character_id AND w.kind = j.kind RETURNING 1), " ++
        "told AS (INSERT INTO alerts (user_id, character_id, kind, event, about_at, mailing, posting) " ++
        "SELECT c.user_id, j.character_id, j.kind, j.state, j.ends, " ++ mail.emailedSql("c.user_id", "j.kind") ++
        ", " ++ hook.postedSql("c.user_id", "j.kind") ++ " FROM judging j JOIN characters c ON c.character_id = j.character_id " ++
        "WHERE j.fresh AND ((j.was = 0 AND j.state > 0) OR (j.was = 1 AND j.state = 2) OR (j.was IS NULL AND j.state = 1)) " ++
        "RETURNING user_id, mailing, posting), " ++ mail.mark_due_sql ++ ", " ++ hook.mark_due_sql ++ ", " ++
        "expired AS (DELETE FROM alerts WHERE id = ANY (ARRAY(SELECT id FROM alerts " ++
        "WHERE made_at < now() - interval '{[kept]d} days' ORDER BY made_at LIMIT {[expire]d}))), " ++
        "claimed AS (UPDATE alert_watches w SET step = 1, due_at = now() + interval '{[wait]d} seconds' FROM characters c " ++
        "WHERE c.character_id = w.character_id AND w.kind = {[kind]d} AND w.character_id = ANY (ARRAY(" ++
        "SELECT character_id FROM alert_watches WHERE kind = {[kind]d} AND step = 0 AND due_at <= now() " ++
        "ORDER BY due_at, character_id LIMIT $1 FOR UPDATE SKIP LOCKED)) RETURNING w.character_id, c.user_id) " ++
        "SELECT character_id, user_id, NULL::int8 FROM claimed UNION ALL SELECT NULL, NULL, count(*) FROM judged",
    .{ .kind = skill_queues, .judge = judge_max, .kept = constants.alerts_kept_days, .expire = constants.alerts_expire_max, .wait = constants.alerts_judge_wait_s },
), &.{.int8}, &.{ .int8, .int8, .int8 });

/// One claimed row: a character to read, or the number judged.
pub const ClaimRow = union(enum) {
    read: struct { character_id: u32, user_id: u64 },
    judged: u8,
};

pub const RowError = error{
    /// A claimed character outside 1 to 2^31 - 1, a person not a positive int8, a judged
    /// count outside 0 to `judge_max`, or a row that is neither.
    RowInvalid,
};

/// Decodes one row of `Claim`.
pub fn decodeClaimRow(character: ?[]const u8, user: ?[]const u8, judged: ?[]const u8) RowError!ClaimRow {
    if (judged) |count_bytes| {
        if (character != null or user != null) return error.RowInvalid;
        const count = query.decodeInt(i64, count_bytes) catch return error.RowInvalid;
        if (count < 0 or count > judge_max) return error.RowInvalid;
        const row: ClaimRow = .{ .judged = @intCast(count) };
        assert(character == null);
        return row;
    }
    const character_id = query.decodeInt(i64, character orelse return error.RowInvalid) catch return error.RowInvalid;
    const user_id = query.decodeInt(i64, user orelse return error.RowInvalid) catch return error.RowInvalid;
    if (character_id < 1 or character_id > route.id_max or user_id < 1) return error.RowInvalid;
    const row: ClaimRow = .{ .read = .{ .character_id = @intCast(character_id), .user_id = @intCast(user_id) } };
    assert(judged == null);
    return row;
}

/// Makes user $1's chosen kinds the set $2, those also by email the set $3, and those also
/// to Discord the set $4, each within $2 (bit n for kind n, checked against the table), or,
/// when $3 is negative, keeps each kind's email choice as stored (a site that sends no
/// email shows no such boxes). Writes an audit entry for each kind chosen or dropped and
/// each email or Discord choice turned on or off, and returns how many entries. A choice
/// already as asked changes nothing and logs nothing. A marked alert is unmarked unless
/// its kind was by email (or to Discord) before and still is: none is sent once its choice
/// is off, and turning the choice on never sends older alerts, even one a judging
/// statement that read the choice before it went off marked meanwhile.
pub const SetChoices = query.Statement(
    "WITH before AS (SELECT kind, email, discord FROM alert_choices WHERE user_id = $1), " ++
        "wanted AS (SELECT g AS kind, CASE WHEN $3::int8 < 0 THEN coalesce((SELECT b.email FROM before b WHERE b.kind = g), false) " ++
        "ELSE ($3::int8 >> g) & 1 = 1 END AS email, ($4::int8 >> g) & 1 = 1 AS discord " ++
        "FROM generate_series(1, 62) g WHERE ($2::int8 >> g) & 1 = 1), " ++
        "dropped AS (DELETE FROM alert_choices WHERE user_id = $1 AND ($2::int8 >> kind) & 1 = 0 RETURNING kind), " ++
        "added AS (INSERT INTO alert_choices (user_id, kind, email, discord) SELECT $1, kind, email, discord FROM wanted " ++
        "ON CONFLICT (user_id, kind) DO UPDATE SET email = EXCLUDED.email, discord = EXCLUDED.discord " ++
        "WHERE (alert_choices.email, alert_choices.discord) IS DISTINCT FROM (EXCLUDED.email, EXCLUDED.discord) " ++
        "RETURNING kind, email, discord), " ++
        "unmarked AS (UPDATE alerts a SET mailing = false WHERE a.user_id = $1 AND a.mailing " ++
        "AND NOT (EXISTS (SELECT 1 FROM wanted w WHERE w.kind = a.kind AND w.email) " ++
        "AND EXISTS (SELECT 1 FROM before b WHERE b.kind = a.kind AND b.email))), " ++
        "unposted AS (UPDATE alerts a SET posting = false WHERE a.user_id = $1 AND a.posting " ++
        "AND NOT (EXISTS (SELECT 1 FROM wanted w WHERE w.kind = a.kind AND w.discord) " ++
        "AND EXISTS (SELECT 1 FROM before b WHERE b.kind = a.kind AND b.discord))), " ++
        "logged AS (INSERT INTO audit_log (actor_user_id, action, subject_user_id, detail) " ++
        "SELECT $1, '" ++ chosen_action ++ "', $1, " ++ kinds.nameCase("a.kind") ++ " FROM added a " ++
        "WHERE NOT EXISTS (SELECT 1 FROM before b WHERE b.kind = a.kind) UNION ALL " ++
        "SELECT $1, CASE WHEN a.email THEN '" ++ email_on_action ++ "' ELSE '" ++ email_off_action ++ "' END, $1, " ++
        kinds.nameCase("a.kind") ++ " FROM added a WHERE a.email IS DISTINCT FROM coalesce((SELECT b.email FROM before b WHERE b.kind = a.kind), false) UNION ALL " ++
        "SELECT $1, CASE WHEN a.discord THEN '" ++ discord_on_action ++ "' ELSE '" ++ discord_off_action ++ "' END, $1, " ++
        kinds.nameCase("a.kind") ++ " FROM added a WHERE a.discord IS DISTINCT FROM coalesce((SELECT b.discord FROM before b WHERE b.kind = a.kind), false) UNION ALL " ++
        "SELECT $1, '" ++ dropped_action ++ "', $1, " ++ kinds.nameCase("d.kind") ++ " FROM dropped d RETURNING id) " ++
        "SELECT count(*) FROM logged",
    &.{ .int8, .int8, .int8, .int8 },
    &.{.int8},
);

/// Marks user $1's alerts up to $2 as read, when $2 is one of theirs; never lowers the mark.
/// No row: $2 isn't theirs (or is gone), and nothing changed.
pub const MarkSeen = query.Statement(
    "UPDATE users SET alerts_seen_id = greatest(alerts_seen_id, $2) WHERE id = $1 " ++
        "AND EXISTS (SELECT 1 FROM alerts WHERE id = $2 AND user_id = $1) RETURNING alerts_seen_id",
    &.{ .int8, .int8 },
    &.{.int8},
);

/// The parameters that make `user`'s chosen kinds `set`, and those by email `emailed`, or
/// each as stored when null.
pub fn choicesParameters(user: u64, set: kinds.Set, emailed: ?kinds.Set, discord: kinds.Set) error{UserIdInvalid}!SetChoices.Parameters {
    assert(set & ~kinds.known == 0);
    // A kind by email or to Discord is a kind chosen: the form ticks both.
    assert((emailed orelse 0) & ~set == 0);
    assert(discord & ~set == 0);
    if (user == 0 or user > std.math.maxInt(i64)) return error.UserIdInvalid;
    const by_email: i64 = if (emailed) |chosen| @intCast(chosen) else -1;
    const parameters: SetChoices.Parameters = .{ .{ .int8 = @intCast(user) }, .{ .int8 = @intCast(set) }, .{ .int8 = by_email }, .{ .int8 = @intCast(discord) } };
    assert(if (kinds.setOf(parameters[1].?.int8)) |written| written == set else |_| false);
    return parameters;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn contains(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

test "alert watches: the migration's tables, indexes and triggers" {
    try testing.expect(contains(schema_sql, "CREATE INDEX alert_watches_due ON alert_watches (kind, step, due_at, character_id);"));
    try testing.expect(contains(schema_sql, "CREATE INDEX alerts_by_age ON alerts (made_at);"));
    try testing.expect(contains(schema_sql, "JOIN (VALUES (1, 1, 2::int8)) AS k(kind, feature, scope) ON k.kind = a.kind"));
    try testing.expect(contains(schema_sql, "OLD.feature IN (1)"));
    try testing.expect(contains(schema_sql, "AFTER INSERT OR DELETE ON alert_choices"));
    try testing.expect(contains(schema_sql, "AFTER INSERT OR DELETE ON user_features"));
    try testing.expect(contains(schema_sql, "AFTER INSERT OR DELETE OR UPDATE OF scopes ON esi_tokens"));
    try testing.expect(contains(schema_sql, "REFERENCES alert_watches (character_id, kind) ON DELETE CASCADE"));
}

test "alert watches: the claim judges and claims only due rows through the index" {
    try testing.expect(contains(Claim.text, "WHERE kind = 1 AND step = 1 AND due_at <= now() ORDER BY due_at, character_id LIMIT 32 FOR UPDATE SKIP LOCKED"));
    try testing.expect(contains(Claim.text, "WHERE kind = 1 AND step = 0 AND due_at <= now() ORDER BY due_at, character_id LIMIT $1 FOR UPDATE SKIP LOCKED"));
    try testing.expect(contains(Claim.text, "SET step = 1, due_at = now() + interval '600 seconds'"));
    try testing.expect(contains(Claim.text, "r.route = 2 AND"));
    try testing.expect(contains(Claim.text, "WHERE made_at < now() - interval '30 days' ORDER BY made_at LIMIT 1000"));
    try testing.expect(contains(Claim.text, "WHEN NOT j.fresh THEN now() + interval '10800 seconds'"));
    try testing.expect(contains(Claim.text, "CASE WHEN j.refused THEN now() + interval '86400 seconds'"));
    // An alert is marked for email while its kind is chosen by email, and its person gets a turn.
    try testing.expect(contains(Claim.text, "j.ends, EXISTS (SELECT 1 FROM alert_choices ch WHERE ch.user_id = c.user_id AND ch.kind = j.kind AND ch.email), "));
    // And for Discord while its kind is chosen so and a webhook is set.
    try testing.expect(contains(Claim.text, "AND ch.discord) AND EXISTS (SELECT 1 FROM alert_hooks hk WHERE hk.user_id = c.user_id)) FROM"));
    try testing.expect(contains(Claim.text, "RETURNING user_id, mailing, posting), mail_due AS (UPDATE users u SET alert_marks"));
    try testing.expect(contains(Claim.text, "), hook_due AS (UPDATE alert_hooks h SET marks = h.marks + t.marked"));
}

test "alert watches: claimed rows decode with named errors" {
    const seven = std.mem.toBytes(std.mem.nativeToBig(i64, 7));
    const zero = std.mem.toBytes(std.mem.nativeToBig(i64, 0));
    const big = std.mem.toBytes(std.mem.nativeToBig(i64, @as(i64, route.id_max) + 1));
    const many = std.mem.toBytes(std.mem.nativeToBig(i64, judge_max + 1));
    const read = try decodeClaimRow(&seven, &seven, null);
    try testing.expectEqual(@as(u32, 7), read.read.character_id);
    try testing.expectEqual(@as(u8, 7), (try decodeClaimRow(null, null, &seven)).judged);
    try testing.expectEqual(@as(u8, 0), (try decodeClaimRow(null, null, &zero)).judged);
    try testing.expectError(error.RowInvalid, decodeClaimRow(null, null, &many));
    try testing.expectError(error.RowInvalid, decodeClaimRow(&seven, null, &seven));
    try testing.expectError(error.RowInvalid, decodeClaimRow(null, null, null));
    try testing.expectError(error.RowInvalid, decodeClaimRow(&big, &seven, null));
    try testing.expectError(error.RowInvalid, decodeClaimRow(&zero, &seven, null));
    try testing.expectError(error.RowInvalid, decodeClaimRow(&seven, &zero, null));
    try testing.expectError(error.RowInvalid, decodeClaimRow("\x01", &seven, null));
}

test "alert watches: choices log each change, and the read mark never moves to another's" {
    try testing.expect(contains(SetChoices.text, "'alert.chosen', $1, CASE a.kind WHEN 1 THEN 'Skill queues'"));
    try testing.expect(contains(SetChoices.text, "AND EXISTS (SELECT 1 FROM before b WHERE b.kind = a.kind AND b.email))"));
    try testing.expect(contains(SetChoices.text, "CASE WHEN $3::int8 < 0 THEN coalesce((SELECT b.email FROM before b"));
    try testing.expect(contains(SetChoices.text, "IS DISTINCT FROM (EXCLUDED.email, EXCLUDED.discord)"));
    try testing.expect(contains(SetChoices.text, "AND EXISTS (SELECT 1 FROM before b WHERE b.kind = a.kind AND b.discord))"));
    try testing.expect(contains(SetChoices.text, "WHERE a.discord IS DISTINCT FROM coalesce((SELECT b.discord FROM before b"));
    try testing.expect(contains(MarkSeen.text, "greatest(alerts_seen_id, $2)"));
    try testing.expect(contains(MarkSeen.text, "WHERE id = $2 AND user_id = $1"));
    try testing.expectError(error.UserIdInvalid, choicesParameters(0, 2, 0, 0));
    const parameters = try choicesParameters(5, 2, 2, 2);
    try testing.expectEqual(@as(i64, 2), parameters[3].?.int8);
    try testing.expectEqual(@as(i64, 2), parameters[1].?.int8);
    try testing.expectEqual(@as(i64, 2), parameters[2].?.int8);
    try testing.expectEqual(@as(i64, -1), (try choicesParameters(5, 2, null, 0))[2].?.int8);
}
