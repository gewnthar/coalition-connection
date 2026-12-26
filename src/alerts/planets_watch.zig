//! Planet extractors' alerts (roadmap core 75): migration 29's share for them, and the
//! statement by which their sweep judges and claims watched characters.
//!
//! Job:
//!   Migration 29 gives `alerts` the ID of what an alert is about (`about_id`: here the
//!   planet), adds `planet_alert_states` (each watched colony's last state, gone with its
//!   watch), and replaces migration 24's functions with ones that know every kind.
//!
//!   A watch of kind 2 takes the two steps of src/alerts/watch.zig's: `Claim` takes due
//!   rows at step read to step judge, so the sweep starts a background read of the
//!   character's planets (the list and each colony, src/esi/planets_walk.zig); then the
//!   same statement judges each colony of the shown read, in one statement, so a restart
//!   can neither lose an alert nor tell it twice.
//!
//!   A colony's state goes by its extractors' earliest end: stopped once it has passed,
//!   ending when it is within 4 hours, fine otherwise or with no extractor. One alert a
//!   colony, however many of its extractors stop together: fine to ending, or either to
//!   stopped, is an alert; a colony judged the first time tells only ending. An end that
//!   moved since the last judgment (an extractor restarted) counts as fine before, so its
//!   new end is told again. Only a read shown whole since the watch was claimed is judged,
//!   so an extractor the pilot restarted before then is never told about, and a read given
//!   up counts as none: the next read is three hours on. The next read is 4
//!   hours before the earliest end of a fine colony, at the end of an ending one, and a
//!   day on otherwise, always between an hour and a day away, so the list is read once a
//!   day at least and new colonies are found; a read not made lately is tried again 3
//!   hours on, and a refused one a day on. A colony gone from the list takes its state
//!   with it.
//!
//! Inputs:
//!   Claimed rows read back (untrusted, decoded by src/alerts/watch.zig).
//!
//! Outputs:
//!   Statement texts.
//!
//! Limits (src/constants.zig): alerts_judge_max, alerts_judge_wait_s, alerts_kept_days,
//! alerts_expire_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const kinds = @import("kinds.zig");
const watch = @import("watch.zig");
const mail = @import("mail.zig");
const hook = @import("hook.zig");
const planets_store = @import("../esi/planets_store.zig");

const kind: u8 = kinds.planet_extractors;
const hour_s: u32 = 3_600;
const day_s: u32 = 86_400;
/// How long before its end an extractor is told about.
pub const ending_s: u32 = 4 * hour_s;

comptime {
    assert(kinds.all[kind - 1].part == .planets);
    assert(ending_s < day_s and constants.alerts_judge_wait_s < hour_s);
}

/// Migration 29's alerts part: run after src/esi/planets_store.zig's.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE alerts ADD COLUMN about_id int8 CHECK (about_id > 0);
    \\CREATE TABLE planet_alert_states (
    \\    character_id int8 NOT NULL,
    \\    kind int2 NOT NULL DEFAULT {[kind]d} CHECK (kind = {[kind]d}),
    \\    planet_id int8 NOT NULL CHECK (planet_id > 0),
    \\    state int2 NOT NULL CHECK (state BETWEEN 0 AND 2),
    \\    ends_at timestamptz,
    \\    PRIMARY KEY (character_id, planet_id),
    \\    FOREIGN KEY (character_id, kind) REFERENCES alert_watches (character_id, kind) ON DELETE CASCADE
    \\);
    \\CREATE OR REPLACE FUNCTION alert_watches_sync(uid int8) RETURNS void LANGUAGE sql AS $sync$
    \\{[sync]s}
    \\$sync$;
    \\CREATE OR REPLACE FUNCTION alert_watches_person() RETURNS trigger LANGUAGE plpgsql AS $person$
    \\{[person]s}
    \\$person$
, .{ .kind = kind, .sync = watch.syncSql(migration29_kinds), .person = watch.personSql(migration29_kinds) });

/// The kinds there were when migration 29 ran: its text never changes, and migration 30
/// replaces its functions with ones that know every kind (src/alerts/contracts_watch.zig).
const migration29_kinds = kinds.all[0..2];

/// Whether each due watch's planets were read whole and shown since it was claimed (its due
/// time less the wait): a read given up shows nothing new, so it never counts. And whether
/// EVE refused them since the last grant (columns character_id, fresh, refused).
const seen_sql = std.fmt.comptimePrint(
    "seen AS (SELECT d.character_id, coalesce((SELECT p.shown_at >= d.due_at - interval '{[wait]d} seconds' FROM character_planets p " ++
        "WHERE p.character_id = d.character_id), false) AS fresh, " ++
        "EXISTS (SELECT 1 FROM esi_reads r WHERE r.route = {[route]d} AND r.subject = d.character_id AND r.page = 0 " ++
        "AND r.refused_at IS NOT NULL) AS refused FROM due d), ",
    .{ .wait = constants.alerts_judge_wait_s, .route = planets_store.route_number },
);

/// Each colony of each freshly read due watch's shown read: its extractors' earliest end,
/// its state now and its state before, through the keys.
const colonies_sql = std.fmt.comptimePrint(
    "col AS (SELECT s.character_id, pc.planet_id, (SELECT min(x.expiry_at) FROM planet_pins x WHERE x.character_id = pc.character_id " ++
        "AND x.read = pc.read AND x.planet_id = pc.planet_id AND x.product_type_id IS NOT NULL) AS ends, " ++
        "(SELECT st.state FROM planet_alert_states st WHERE st.character_id = s.character_id AND st.planet_id = pc.planet_id) AS held, " ++
        "(SELECT st.ends_at FROM planet_alert_states st WHERE st.character_id = s.character_id AND st.planet_id = pc.planet_id) AS held_ends " ++
        "FROM seen s JOIN character_planets cp ON cp.character_id = s.character_id AND cp.shown > 0 " ++
        "JOIN planet_colonies pc ON pc.character_id = cp.character_id AND pc.read = cp.shown WHERE s.fresh), " ++
        "judging AS (SELECT c.*, CASE WHEN c.held IS NOT NULL AND c.held_ends IS DISTINCT FROM c.ends THEN 0 ELSE c.held END AS was, " ++
        "CASE WHEN c.ends IS NULL THEN 0 WHEN c.ends <= now() THEN 2 " ++
        "WHEN c.ends <= now() + interval '{[ending]d} seconds' THEN 1 ELSE 0 END AS state FROM col c), ",
    .{ .ending = ending_s },
);

/// When a judged watch is next read: a day on when EVE refused its planets, three hours on
/// when they weren't read lately, else by its colonies, between an hour and a day away.
const next_sql = std.fmt.comptimePrint(
    "CASE WHEN s.refused THEN now() + interval '{[day]d} seconds' WHEN NOT s.fresh THEN now() + interval '{[late]d} seconds' " ++
        "ELSE now() + least(greatest(coalesce((SELECT min(CASE j.state WHEN 0 THEN j.ends - interval '{[ending]d} seconds' " ++
        "WHEN 1 THEN j.ends END) - now() FROM judging j WHERE j.character_id = s.character_id), interval '{[day]d} seconds'), " ++
        "interval '{[hour]d} seconds'), interval '{[day]d} seconds') END",
    .{ .day = day_s, .late = 3 * hour_s, .ending = ending_s, .hour = hour_s },
);

/// Judges up to `judge_max` due watches of kind 2 at step judge, adding an alert for each
/// colony that got worse and keeping each colony's state, deletes up to
/// `alerts_expire_max` alerts older than `alerts_kept_days`, and takes up to $1 due watches
/// at step read to step judge, `alerts_judge_wait_s` on. Rows as src/alerts/watch.zig's
/// `Claim`: each claimed (character, person, null), then one (null, null, number judged).
pub const Claim = query.Statement(std.fmt.comptimePrint(
    "WITH due AS (SELECT character_id, due_at FROM alert_watches WHERE kind = {[kind]d} AND character_id = ANY (ARRAY(" ++
        "SELECT character_id FROM alert_watches WHERE kind = {[kind]d} AND step = 1 AND due_at <= now() " ++
        "ORDER BY due_at, character_id LIMIT {[judge]d} FOR UPDATE SKIP LOCKED))), " ++ seen_sql ++ colonies_sql ++
        "judged AS (UPDATE alert_watches w SET state = CASE WHEN s.fresh THEN coalesce((SELECT max(j.state) FROM judging j " ++
        "WHERE j.character_id = s.character_id), 0) ELSE w.state END, step = 0, due_at = " ++ next_sql ++ " FROM seen s " ++
        "WHERE w.character_id = s.character_id AND w.kind = {[kind]d} RETURNING 1), " ++
        "kept AS (INSERT INTO planet_alert_states (character_id, planet_id, state, ends_at) SELECT character_id, planet_id, state, ends FROM judging " ++
        "ON CONFLICT (character_id, planet_id) DO UPDATE SET state = EXCLUDED.state, ends_at = EXCLUDED.ends_at), " ++
        "forgot AS (DELETE FROM planet_alert_states st USING seen s WHERE st.character_id = s.character_id AND s.fresh " ++
        "AND NOT EXISTS (SELECT 1 FROM judging j WHERE j.character_id = st.character_id AND j.planet_id = st.planet_id)), " ++
        "told AS (INSERT INTO alerts (user_id, character_id, kind, event, about_at, about_id, mailing, posting) " ++
        "SELECT c.user_id, j.character_id, {[kind]d}, j.state, j.ends, j.planet_id, " ++ mail.emailedSql("c.user_id", std.fmt.comptimePrint("{d}", .{kind})) ++
        ", " ++ hook.postedSql("c.user_id", std.fmt.comptimePrint("{d}", .{kind})) ++ " FROM judging j JOIN characters c ON c.character_id = j.character_id " ++
        "WHERE (j.was = 0 AND j.state > 0) OR (j.was = 1 AND j.state = 2) OR (j.was IS NULL AND j.state = 1) " ++
        "RETURNING user_id, mailing, posting), " ++ mail.mark_due_sql ++ ", " ++ hook.mark_due_sql ++ ", " ++
        "expired AS (DELETE FROM alerts WHERE id = ANY (ARRAY(SELECT id FROM alerts " ++
        "WHERE made_at < now() - interval '{[kept]d} days' ORDER BY made_at LIMIT {[expire]d}))), " ++
        "claimed AS (UPDATE alert_watches w SET step = 1, due_at = now() + interval '{[wait]d} seconds' FROM characters c " ++
        "WHERE c.character_id = w.character_id AND w.kind = {[kind]d} AND w.character_id = ANY (ARRAY(" ++
        "SELECT character_id FROM alert_watches WHERE kind = {[kind]d} AND step = 0 AND due_at <= now() " ++
        "ORDER BY due_at, character_id LIMIT $1 FOR UPDATE SKIP LOCKED)) RETURNING w.character_id, c.user_id) " ++
        "SELECT character_id, user_id, NULL::int8 FROM claimed UNION ALL SELECT NULL, NULL, count(*) FROM judged",
    .{ .kind = kind, .judge = watch.judge_max, .kept = constants.alerts_kept_days, .expire = constants.alerts_expire_max, .wait = constants.alerts_judge_wait_s },
), &.{.int8}, &.{ .int8, .int8, .int8 });

comptime {
    assert(Claim.column_types.len == watch.Claim.column_types.len);
    assert(Claim.parameter_types.len == watch.Claim.parameter_types.len);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "planet alerts: the judge tells each colony once, by the read of the last hour" {
    const text = Claim.text;
    try testing.expect(std.mem.find(u8, text, "WHERE kind = 2 AND step = 1 AND due_at <= now()") != null);
    try testing.expect(std.mem.find(u8, text, "r.route = 15") != null);
    try testing.expect(std.mem.find(u8, text, "p.shown_at >= d.due_at - interval '600 seconds'") != null);
    try testing.expect(std.mem.find(u8, text, "c.held_ends IS DISTINCT FROM c.ends THEN 0") != null);
    try testing.expect(std.mem.find(u8, text, "WHERE s.fresh), judging AS") != null);
    try testing.expect(std.mem.find(u8, text, "(j.was = 0 AND j.state > 0) OR (j.was = 1 AND j.state = 2) OR (j.was IS NULL AND j.state = 1)") != null);
    try testing.expect(std.mem.find(u8, text, "interval '14400 seconds'") != null);
    try testing.expect(std.mem.find(u8, text, "about_id") != null);
    try testing.expect(std.mem.find(u8, text, "ORDER BY due_at, character_id LIMIT $1 FOR UPDATE SKIP LOCKED") != null);
}

test "planet alerts: migration 29 knows every kind, and the planet's words come from the shown read" {
    try testing.expect(std.mem.find(u8, schema_sql, "(VALUES (1, 1, 2::int8), (2, 4, 512::int8))") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "IN (1, 4)") != null);
    const words = kinds.wordsSql("a");
    try testing.expect(std.mem.find(u8, words, "CASE WHEN a.kind = 2 THEN") != null);
    try testing.expect(std.mem.find(u8, words, "WHEN 5 THEN 'Plasma'") != null);
    try testing.expect(std.mem.find(u8, words, "pc.read = cp.shown AND pc.planet_id = a.about_id") != null);
    try testing.expect(std.mem.find(u8, words, "'Planet ' || a.about_id) WHEN a.kind IN (3, 4)") != null);
}
