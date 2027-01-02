//! Mercenary den alerts (roadmap core 77): migration 33's share for them, and the statement
//! by which their sweep judges and claims watched characters.
//!
//! Job:
//!   Migration 33 lets an alert say that a den is reinforced (event 16), disabled (17) or
//!   gone (18), or that an operation is available (19); adds `den_alert_dens` (each den a
//!   watch knows, with the reinforcement it was told of and whether it was told disabled),
//!   `den_alert_operations` (the operations it was told of) and `den_alert_marks` (that
//!   it has judged once), all gone with their watch; and replaces the watches' functions
//!   with ones that know every kind.
//!
//!   A watch of kind 7 takes the two steps of src/alerts/watch.zig's: `Claim` takes due
//!   rows at step read to step judge, so the sweep starts a background read of the
//!   character's dens; then the same statement judges each watch on what was stored, in one
//!   statement, so a restart can neither lose an alert nor tell it twice.
//!
//!   Only a read that ended whole since the watch was claimed is judged. Each thing is told
//!   once: a den reinforced, with when the reinforcement ends, once for each end; a den
//!   disabled, once until it runs again; a den gone, once, and only as the dens' table
//!   shows it, which only a whole, successful list changes; an operation available, once.
//!   A watch's first judgment only notes what is there. An operation no longer listed is
//!   forgotten.
//!
//!   The next read is a round on (`dens_read_gap_s`, less the judge's wait), and a day on
//!   when EVE refused the read.
//!
//! Inputs:
//!   Claimed rows read back (untrusted, decoded by src/alerts/watch.zig).
//!
//! Outputs:
//!   Statement texts.
//!
//! Limits (src/constants.zig): alerts_judge_max, alerts_judge_wait_s, alerts_kept_days,
//! alerts_expire_max, dens_read_gap_s.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const kinds = @import("kinds.zig");
const watch = @import("watch.zig");
const mail = @import("mail.zig");
const hook = @import("hook.zig");
const store = @import("../esi/dens_store.zig");
const dens = @import("../esi/dens.zig");

const kind = kinds.mercenary_dens;
const Event = kinds.Event;
const day_s: u32 = 86_400;
/// ESI keeps the operations for 5 minutes.
pub const cache_s: u32 = constants.character_read_slow_gap_s;
/// A judged watch is read again this long on: a round, less the judge's wait.
pub const next_s: u32 = constants.dens_read_gap_s - constants.alerts_judge_wait_s;

comptime {
    assert(kinds.all[kind - 1].part == .dens);
    assert(migration33_kinds.len == kind);
    assert(constants.alerts_judge_wait_s < constants.dens_read_gap_s);
    assert(cache_s < constants.dens_read_gap_s and next_s > 0);
    assert(@backingInt(Event.den_operation) == 19);
}

/// The kinds there were when migration 33 ran: its text never changes, and migration 40
/// replaces its functions with ones that know every kind (src/alerts/stockpiles_watch.zig).
const migration33_kinds = kinds.all[0..7];

const disabled = @backingInt(dens.State.disabled);
const available = @backingInt(dens.OperationState.available);

/// Migration 33's alerts part: run after src/esi/dens_store.zig's.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE alerts DROP CONSTRAINT alerts_event_check, ADD CONSTRAINT alerts_event_check CHECK (event BETWEEN 1 AND {[events]d});
    \\CREATE TABLE den_alert_dens (
    \\    character_id int8 NOT NULL,
    \\    kind int2 NOT NULL CHECK (kind = {[kind]d}),
    \\    den_id int8 NOT NULL CHECK (den_id > 0),
    \\    planet_id int8 NOT NULL CHECK (planet_id > 0),
    \\    reinforced_until timestamptz,
    \\    disabled bool NOT NULL,
    \\    PRIMARY KEY (character_id, kind, den_id),
    \\    FOREIGN KEY (character_id, kind) REFERENCES alert_watches (character_id, kind) ON DELETE CASCADE
    \\);
    \\CREATE TABLE den_alert_operations (
    \\    character_id int8 NOT NULL,
    \\    kind int2 NOT NULL CHECK (kind = {[kind]d}),
    \\    operation_id uuid NOT NULL,
    \\    PRIMARY KEY (character_id, kind, operation_id),
    \\    FOREIGN KEY (character_id, kind) REFERENCES alert_watches (character_id, kind) ON DELETE CASCADE
    \\);
    \\CREATE TABLE den_alert_marks (
    \\    character_id int8 NOT NULL,
    \\    kind int2 NOT NULL CHECK (kind = {[kind]d}),
    \\    PRIMARY KEY (character_id, kind),
    \\    FOREIGN KEY (character_id, kind) REFERENCES alert_watches (character_id, kind) ON DELETE CASCADE
    \\);
    \\CREATE OR REPLACE FUNCTION alert_watches_sync(uid int8) RETURNS void LANGUAGE sql AS $sync$
    \\{[sync]s}
    \\$sync$;
    \\CREATE OR REPLACE FUNCTION alert_watches_person() RETURNS trigger LANGUAGE plpgsql AS $person$
    \\{[person]s}
    \\$person$
, .{
    .events = @backingInt(Event.den_operation),
    .kind = kind,
    .sync = watch.syncSqlWhole(migration33_kinds),
    .person = watch.personSql(migration33_kinds),
});

/// Each due watch: whether a whole read ended since it was claimed (its due time less the
/// wait, less ESI's cache), whether EVE refused the read since the last grant, and whether
/// it has judged before (columns character_id, fresh, refused, judged).
const seen_sql = std.fmt.comptimePrint(
    "raw AS (SELECT d.character_id, coalesce((SELECT r.read_at >= d.due_at - interval '{[back]d} seconds' FROM character_den_reads r " ++
        "WHERE r.character_id = d.character_id), false) AND NOT EXISTS (SELECT 1 FROM esi_reads e WHERE e.route = {[route]d} " ++
        "AND e.subject = d.character_id AND e.page = 0 AND e.refused_at IS NOT NULL) AS fresh, EXISTS (SELECT 1 FROM esi_reads e " ++
        "WHERE e.route = {[route]d} AND e.subject = d.character_id AND e.page = 0 AND e.refused_at IS NOT NULL) AS refused, " ++
        "m.character_id IS NOT NULL AS judged FROM due d LEFT JOIN den_alert_marks m ON m.character_id = d.character_id AND m.kind = {[kind]d}), " ++
        // A first judgment waits for every den's and operation's detail, so it notes them
        // all: one noted before its detail was read would be told later as new.
        "seen AS (SELECT s.character_id, s.fresh AND (s.judged OR (NOT EXISTS (SELECT 1 FROM character_dens x WHERE x.character_id = s.character_id " ++
        "AND x.detail_at IS NULL) AND NOT EXISTS (SELECT 1 FROM character_den_operations o WHERE o.character_id = s.character_id " ++
        "AND o.detail_at IS NULL))) AS fresh, s.refused, s.judged FROM raw s), ",
    .{ .back = constants.alerts_judge_wait_s + cache_s, .route = store.route_number, .kind = kind },
);

/// What each freshly read watch would tell, through the keys: a den reinforced with an end
/// not told yet, one disabled not told yet, one the dens' table no longer has, and an
/// operation available not told yet (columns character_id, event, about_at, about_id).
const events_sql = std.fmt.comptimePrint(
    "events AS (SELECT s.character_id, {[reinforced]d} AS event, x.reinforced_until AS about_at, x.planet_id AS about_id FROM seen s " ++
        "JOIN character_dens x ON x.character_id = s.character_id LEFT JOIN den_alert_dens k ON k.character_id = x.character_id " ++
        "AND k.kind = {[kind]d} AND k.den_id = x.den_id WHERE s.fresh AND x.reinforced_until > now() " ++
        "AND k.reinforced_until IS DISTINCT FROM x.reinforced_until " ++
        "UNION ALL SELECT s.character_id, {[disabled_event]d}, NULL, x.planet_id FROM seen s JOIN character_dens x ON x.character_id = s.character_id " ++
        "LEFT JOIN den_alert_dens k ON k.character_id = x.character_id AND k.kind = {[kind]d} AND k.den_id = x.den_id " ++
        "WHERE s.fresh AND x.state = {[disabled]d} AND NOT coalesce(k.disabled, false) " ++
        "UNION ALL SELECT s.character_id, {[gone]d}, NULL, k.planet_id FROM seen s JOIN den_alert_dens k ON k.character_id = s.character_id " ++
        "AND k.kind = {[kind]d} WHERE s.fresh AND NOT EXISTS (SELECT 1 FROM character_dens x WHERE x.character_id = k.character_id AND x.den_id = k.den_id) " ++
        "UNION ALL SELECT s.character_id, {[operation]d}, o.expires_at, (SELECT x.planet_id FROM character_dens x " ++
        "WHERE x.character_id = o.character_id AND x.den_id = o.den_id) FROM seen s JOIN character_den_operations o ON o.character_id = s.character_id " ++
        "WHERE s.fresh AND o.state = {[available]d} AND NOT EXISTS (SELECT 1 FROM den_alert_operations t WHERE t.character_id = o.character_id " ++
        "AND t.kind = {[kind]d} AND t.operation_id = o.operation_id)), " ++
        // Told only by a watch that has judged before; the first judgment only notes.
        "telling AS (SELECT e.* FROM events e JOIN seen s ON s.character_id = e.character_id WHERE s.judged), ",
    .{
        .reinforced = @backingInt(Event.den_reinforced),
        .disabled_event = @backingInt(Event.den_disabled),
        .gone = @backingInt(Event.den_gone),
        .operation = @backingInt(Event.den_operation),
        .kind = kind,
        .disabled = disabled,
        .available = available,
    },
);

/// What each freshly read watch notes: every den with the reinforcement seen (an old one
/// kept when none is), and whether it is disabled; the dens gone; the operations
/// available, and those no longer listed forgotten; and that it has judged.
const noted_sql = std.fmt.comptimePrint(
    "known AS (INSERT INTO den_alert_dens (character_id, kind, den_id, planet_id, reinforced_until, disabled) " ++
        "SELECT x.character_id, {[kind]d}, x.den_id, x.planet_id, CASE WHEN x.reinforced_until > now() THEN x.reinforced_until END, " ++
        "coalesce(x.state = {[disabled]d}, false) FROM seen s JOIN character_dens x ON x.character_id = s.character_id WHERE s.fresh " ++
        "ON CONFLICT (character_id, kind, den_id) DO UPDATE SET planet_id = EXCLUDED.planet_id, " ++
        "reinforced_until = coalesce(EXCLUDED.reinforced_until, den_alert_dens.reinforced_until), disabled = EXCLUDED.disabled), " ++
        "forgot AS (DELETE FROM den_alert_dens k USING seen s WHERE k.character_id = s.character_id AND k.kind = {[kind]d} AND s.fresh " ++
        "AND NOT EXISTS (SELECT 1 FROM character_dens x WHERE x.character_id = k.character_id AND x.den_id = k.den_id)), " ++
        "offered AS (INSERT INTO den_alert_operations (character_id, kind, operation_id) SELECT o.character_id, {[kind]d}, o.operation_id " ++
        "FROM seen s JOIN character_den_operations o ON o.character_id = s.character_id WHERE s.fresh AND o.state = {[available]d} " ++
        "ON CONFLICT DO NOTHING), " ++
        "unlisted AS (DELETE FROM den_alert_operations t USING seen s WHERE t.character_id = s.character_id AND t.kind = {[kind]d} AND s.fresh " ++
        "AND NOT EXISTS (SELECT 1 FROM character_den_operations o WHERE o.character_id = t.character_id AND o.operation_id = t.operation_id)), " ++
        "marked AS (INSERT INTO den_alert_marks (character_id, kind) SELECT character_id, {[kind]d} FROM seen WHERE fresh ON CONFLICT DO NOTHING), ",
    .{ .kind = kind, .disabled = disabled, .available = available },
);

/// Judges up to `judge_max` due watches of kind 7 at step judge, adding an alert for each
/// thing to tell and noting what was seen, deletes up to `alerts_expire_max` alerts older
/// than `alerts_kept_days`, and takes up to $1 due watches at step read to step judge,
/// `alerts_judge_wait_s` on. Rows as src/alerts/watch.zig's `Claim`: each claimed
/// (character, person, null), then one (null, null, number judged).
pub const Claim = query.Statement(std.fmt.comptimePrint(
    "WITH due AS (SELECT character_id, due_at FROM alert_watches WHERE kind = {[kind]d} AND character_id = ANY (ARRAY(" ++
        "SELECT character_id FROM alert_watches WHERE kind = {[kind]d} AND step = 1 AND due_at <= now() " ++
        "ORDER BY due_at, character_id LIMIT {[judge]d} FOR UPDATE SKIP LOCKED))), " ++ seen_sql ++ events_sql ++
        "judged AS (UPDATE alert_watches w SET step = 0, due_at = CASE WHEN s.refused THEN now() + interval '{[day]d} seconds' " ++
        "ELSE now() + interval '{[next]d} seconds' END FROM seen s WHERE w.character_id = s.character_id AND w.kind = {[kind]d} RETURNING 1), " ++
        noted_sql ++
        "told AS (INSERT INTO alerts (user_id, character_id, kind, event, about_at, about_id, mailing, posting) " ++
        "SELECT c.user_id, g.character_id, {[kind]d}, g.event, g.about_at, g.about_id, " ++ mail.emailedSql("c.user_id", std.fmt.comptimePrint("{d}", .{kind})) ++
        ", " ++ hook.postedSql("c.user_id", std.fmt.comptimePrint("{d}", .{kind})) ++ " FROM telling g JOIN characters c ON c.character_id = g.character_id " ++
        "RETURNING id, character_id, user_id, mailing, posting), " ++
        mail.mark_due_sql ++ ", " ++ hook.mark_due_sql ++ ", " ++
        "expired AS (DELETE FROM alerts WHERE id = ANY (ARRAY(SELECT id FROM alerts " ++
        "WHERE made_at < now() - interval '{[kept]d} days' ORDER BY made_at LIMIT {[expire]d}))), " ++
        "claimed AS (UPDATE alert_watches w SET step = 1, due_at = now() + interval '{[wait]d} seconds' FROM characters c " ++
        "WHERE c.character_id = w.character_id AND w.kind = {[kind]d} AND w.character_id = ANY (ARRAY(" ++
        "SELECT character_id FROM alert_watches WHERE kind = {[kind]d} AND step = 0 AND due_at <= now() " ++
        "ORDER BY due_at, character_id LIMIT $1 FOR UPDATE SKIP LOCKED)) RETURNING w.character_id, c.user_id) " ++
        "SELECT character_id, user_id, NULL::int8 FROM claimed UNION ALL SELECT NULL, NULL, count(*) FROM judged",
    .{
        .kind = kind,
        .judge = watch.judge_max,
        .day = day_s,
        .next = next_s,
        .kept = constants.alerts_kept_days,
        .expire = constants.alerts_expire_max,
        .wait = constants.alerts_judge_wait_s,
    },
), &.{.int8}, &.{ .int8, .int8, .int8 });

comptime {
    assert(Claim.column_types.len == watch.Claim.column_types.len);
    assert(Claim.parameter_types.len == watch.Claim.parameter_types.len);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn contains(text: []const u8, piece: []const u8) bool {
    return std.mem.find(u8, text, piece) != null;
}

test "den alerts: the judge tells each thing once, by a whole fresh read, and the first judgment only notes" {
    try testing.expect(contains(Claim.text, "AND x.reinforced_until > now() AND k.reinforced_until IS DISTINCT FROM x.reinforced_until"));
    try testing.expect(contains(Claim.text, "WHERE s.fresh AND x.state = 3 AND NOT coalesce(k.disabled, false)"));
    try testing.expect(contains(Claim.text, "WHERE s.fresh AND o.state = 1 AND NOT EXISTS (SELECT 1 FROM den_alert_operations t"));
    try testing.expect(contains(Claim.text, "telling AS (SELECT e.* FROM events e JOIN seen s ON s.character_id = e.character_id WHERE s.judged)"));
    try testing.expect(contains(Claim.text, "SELECT r.read_at >= d.due_at - interval '900 seconds' FROM character_den_reads r"));
    try testing.expect(contains(Claim.text, "ELSE now() + interval '300 seconds' END"));
    try testing.expect(contains(Claim.text, "WHERE kind = 7 AND step = 1"));
}

test "den alerts: migration 33 knows every kind, and the events go up to 19" {
    try testing.expect(contains(schema_sql, "CHECK (event BETWEEN 1 AND 19)"));
    try testing.expect(contains(schema_sql, "CREATE OR REPLACE FUNCTION alert_watches_sync"));
    // A den watch needs both its scopes, as its reads do; the older kinds need their one.
    try testing.expect(contains(schema_sql, "AND t.scopes & k.scope = k.scope"));
    try testing.expect(contains(schema_sql, "(7, 8, 49152::int8)"));
    // The last kind migration 33 knew is its own.
    try testing.expect(migration33_kinds[migration33_kinds.len - 1].part == .dens);
}
