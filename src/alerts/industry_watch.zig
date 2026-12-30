//! Industry job alerts (roadmap core 78, second half): migration 32's share for them, and
//! the statement by which their sweep judges and claims watched characters.
//!
//! Job:
//!   Migration 32 lets an alert say that jobs are done (event 15), adds
//!   `industry_alert_words` (what each such alert says: how many jobs, the first one's
//!   type, activity and runs, kept with the alert, as the jobs go once delivered),
//!   `industry_alert_jobs` (the jobs each watch has told of, gone with its watch) and
//!   `industry_alert_marks` (when each watch last told, and that it has judged once), and
//!   replaces the watches' functions with ones that know every kind.
//!
//!   A watch of kind 6 takes the two steps of src/alerts/watch.zig's: `Claim` takes due
//!   rows at step read to step judge, so the sweep starts a background read of the
//!   character's jobs; then the same statement judges each watch on the jobs stored, in
//!   one statement, so a restart can neither lose an alert nor tell it twice.
//!
//!   A job is done when its end has passed and ESI still lists it as active or ready, at a
//!   read made after its end; a paused one never is. Only a read made since the watch was
//!   claimed (less ESI's 5 minutes of cache) is judged, so a job the pilot delivered before
//!   then is never told.
//!   One alert a character for every job done and not yet told, however many end
//!   together, naming the one that ended first; the next comes `industry_alert_gap_s`
//!   later at the soonest, and the jobs that end meanwhile wait for it. A watch's first
//!   judgment only notes what is done already. A job gone from the list is forgotten.
//!
//!   The next read is at the next end of a running job, or when the gap lets waiting jobs
//!   be told, and `industry_read_gap_max_s` on at the latest, so new jobs are found; never
//!   sooner than ESI's cache allows. A read not made lately is tried again
//!   `industry_read_gap_max_s` on, and a refused one a day on.
//!
//! Inputs:
//!   Claimed rows read back (untrusted, decoded by src/alerts/watch.zig).
//!
//! Outputs:
//!   Statement texts.
//!
//! Limits (src/constants.zig): alerts_judge_max, alerts_judge_wait_s, alerts_kept_days,
//! alerts_expire_max, industry_alert_gap_s, industry_read_gap_max_s, industry_jobs_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const kinds = @import("kinds.zig");
const watch = @import("watch.zig");
const mail = @import("mail.zig");
const hook = @import("hook.zig");
const store = @import("../esi/industry_jobs_store.zig");
const industry_jobs = @import("../esi/industry_jobs.zig");

const kind = kinds.industry_jobs_done;
const Event = kinds.Event;
const day_s: u32 = 86_400;
/// ESI keeps the list for 5 minutes, and a read is due no sooner (the part's gap).
pub const cache_s: u32 = constants.character_read_slow_gap_s;
pub const gap_s: u32 = constants.industry_alert_gap_s;
pub const read_gap_max_s: u32 = constants.industry_read_gap_max_s;

comptime {
    assert(kinds.all[kind - 1].part == .industry_jobs);
    assert(migration32_kinds.len == kind);
    assert(cache_s < gap_s and gap_s <= read_gap_max_s and read_gap_max_s < day_s);
    assert(constants.alerts_judge_wait_s < read_gap_max_s);
    assert(@backingInt(Event.jobs_done) == 15);
}

/// Migration 32's alerts part: run after src/esi/industry_jobs_store.zig's.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE alerts DROP CONSTRAINT alerts_event_check, ADD CONSTRAINT alerts_event_check CHECK (event BETWEEN 1 AND {[events]d});
    \\CREATE TABLE industry_alert_words (
    \\    alert_id int8 PRIMARY KEY REFERENCES alerts (id) ON DELETE CASCADE,
    \\    jobs int2 NOT NULL CHECK (jobs BETWEEN 1 AND {[jobs]d}),
    \\    type_id int8 NOT NULL CHECK (type_id > 0),
    \\    activity int2 NOT NULL CHECK (activity >= 0),
    \\    runs int4 NOT NULL CHECK (runs >= 1)
    \\);
    \\CREATE TABLE industry_alert_jobs (
    \\    character_id int8 NOT NULL,
    \\    kind int2 NOT NULL CHECK (kind = {[kind]d}),
    \\    job_id int8 NOT NULL CHECK (job_id > 0),
    \\    PRIMARY KEY (character_id, kind, job_id),
    \\    FOREIGN KEY (character_id, kind) REFERENCES alert_watches (character_id, kind) ON DELETE CASCADE
    \\);
    \\CREATE TABLE industry_alert_marks (
    \\    character_id int8 NOT NULL,
    \\    kind int2 NOT NULL CHECK (kind = {[kind]d}),
    \\    told_at timestamptz,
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
    .events = @backingInt(Event.jobs_done),
    .jobs = industry_jobs.jobs_max,
    .kind = kind,
    .sync = watch.syncSql(migration32_kinds),
    .person = watch.personSql(migration32_kinds),
});

/// The kinds there were when migration 32 ran: its text never changes, and migration 33
/// replaces its functions with ones that know every kind (src/alerts/dens_watch.zig).
const migration32_kinds = kinds.all[0..6];

/// Each due watch: whether its jobs were read since it was claimed (its due time less the
/// wait, less ESI's cache), whether EVE refused them since the last grant, whether it has
/// judged before, and whether the gap since its last alert has passed (columns
/// character_id, fresh, refused, judged, open, told_at).
const seen_sql = std.fmt.comptimePrint(
    "seen AS (SELECT d.character_id, coalesce((SELECT r.read_at >= d.due_at - interval '{[back]d} seconds' AND r.refused_at IS NULL " ++
        "FROM esi_reads r WHERE r.route = {[route]d} AND r.subject = d.character_id AND r.page = 0), false) AS fresh, " ++
        "EXISTS (SELECT 1 FROM esi_reads r WHERE r.route = {[route]d} AND r.subject = d.character_id AND r.page = 0 " ++
        "AND r.refused_at IS NOT NULL) AS refused, (SELECT r.read_at FROM esi_reads r WHERE r.route = {[route]d} AND r.subject = d.character_id " ++
        "AND r.page = 0) AS read_at, m.character_id IS NOT NULL AS judged, " ++
        "(m.told_at IS NULL OR m.told_at <= now() - interval '{[gap]d} seconds') AS open, m.told_at " ++
        "FROM due d LEFT JOIN industry_alert_marks m ON m.character_id = d.character_id AND m.kind = {[kind]d}), ",
    .{ .back = constants.alerts_judge_wait_s + cache_s, .route = store.route_number, .gap = gap_s, .kind = kind },
);

/// Each job of a freshly read due watch that was done at the read and not yet told,
/// through the keys: one whose end passed only after the read waits for the next.
const done_sql = std.fmt.comptimePrint(
    "done AS (SELECT s.character_id, j.job_id, j.activity, coalesce(j.product_type_id, j.blueprint_type_id) AS type_id, j.runs, j.ends_at " ++
        "FROM seen s JOIN character_industry_jobs j ON j.character_id = s.character_id WHERE s.fresh " ++
        "AND j.status IN ({[active]d}, {[ready]d}) AND j.ends_at <= s.read_at AND NOT EXISTS (SELECT 1 FROM industry_alert_jobs t " ++
        "WHERE t.character_id = j.character_id AND t.kind = {[kind]d} AND t.job_id = j.job_id)), " ++
        // What a watch tells now: all its done jobs, when it has judged before and its gap
        // has passed; noted quietly on its first judgment.
        "telling AS (SELECT s.character_id, (SELECT count(*) FROM done x WHERE x.character_id = s.character_id) AS jobs, " ++
        "f.job_id, f.activity, f.type_id, f.runs, f.ends_at FROM seen s JOIN LATERAL (SELECT x.* FROM done x " ++
        "WHERE x.character_id = s.character_id ORDER BY x.ends_at, x.job_id LIMIT 1) f ON true WHERE s.judged AND s.open), ",
    .{ .active = store.status_active, .ready = store.status_ready, .kind = kind },
);

/// When a judged watch is next read: a day on when EVE refused its jobs, the longest gap
/// on when they weren't read lately, else at the next end of a running job or when the gap
/// lets waiting jobs be told, between ESI's cache and the longest gap away. A job that
/// ended after the read counts as the next end, so it is read again soon. The longest gap
/// is `read_gap_max_s` less the judge's wait, which comes after each read.
const next_sql = std.fmt.comptimePrint(
    "CASE WHEN s.refused THEN now() + interval '{[day]d} seconds' WHEN NOT s.fresh THEN now() + interval '{[most]d} seconds' " ++
        "ELSE now() + least(greatest(least(coalesce((SELECT min(j.ends_at) FROM character_industry_jobs j WHERE j.character_id = s.character_id " ++
        "AND j.status = {[active]d} AND j.ends_at > s.read_at) - now(), interval '{[most]d} seconds'), " ++
        "CASE WHEN s.judged AND NOT s.open AND EXISTS (SELECT 1 FROM done x WHERE x.character_id = s.character_id) " ++
        "THEN s.told_at + interval '{[gap]d} seconds' - now() ELSE interval '{[most]d} seconds' END), " ++
        "interval '{[cache]d} seconds'), interval '{[most]d} seconds') END",
    .{ .day = day_s, .most = read_gap_max_s - constants.alerts_judge_wait_s, .active = store.status_active, .gap = gap_s, .cache = cache_s },
);

/// Judges up to `judge_max` due watches of kind 6 at step judge, adding an alert for each
/// that has jobs to tell and noting what was told, deletes up to `alerts_expire_max` alerts
/// older than `alerts_kept_days`, and takes up to $1 due watches at step read to step
/// judge, `alerts_judge_wait_s` on. Rows as src/alerts/watch.zig's `Claim`: each claimed
/// (character, person, null), then one (null, null, number judged).
pub const Claim = query.Statement(std.fmt.comptimePrint(
    "WITH due AS (SELECT character_id, due_at FROM alert_watches WHERE kind = {[kind]d} AND character_id = ANY (ARRAY(" ++
        "SELECT character_id FROM alert_watches WHERE kind = {[kind]d} AND step = 1 AND due_at <= now() " ++
        "ORDER BY due_at, character_id LIMIT {[judge]d} FOR UPDATE SKIP LOCKED))), " ++ seen_sql ++ done_sql ++
        "judged AS (UPDATE alert_watches w SET step = 0, due_at = " ++ next_sql ++ " FROM seen s " ++
        "WHERE w.character_id = s.character_id AND w.kind = {[kind]d} RETURNING 1), " ++
        "noted AS (INSERT INTO industry_alert_jobs (character_id, kind, job_id) SELECT x.character_id, {[kind]d}, x.job_id FROM done x " ++
        "JOIN seen s ON s.character_id = x.character_id WHERE NOT s.judged OR s.open ON CONFLICT DO NOTHING), " ++
        "forgot AS (DELETE FROM industry_alert_jobs t USING seen s WHERE t.character_id = s.character_id AND t.kind = {[kind]d} AND s.fresh " ++
        "AND NOT EXISTS (SELECT 1 FROM character_industry_jobs j WHERE j.character_id = t.character_id AND j.job_id = t.job_id)), " ++
        "marked AS (INSERT INTO industry_alert_marks (character_id, kind, told_at) SELECT s.character_id, {[kind]d}, " ++
        "CASE WHEN EXISTS (SELECT 1 FROM telling g WHERE g.character_id = s.character_id) THEN now() END FROM seen s WHERE s.fresh " ++
        "ON CONFLICT (character_id, kind) DO UPDATE SET told_at = coalesce(EXCLUDED.told_at, industry_alert_marks.told_at)), " ++
        "told AS (INSERT INTO alerts (user_id, character_id, kind, event, about_at, mailing, posting) " ++
        "SELECT c.user_id, g.character_id, {[kind]d}, {[event]d}, g.ends_at, " ++ mail.emailedSql("c.user_id", std.fmt.comptimePrint("{d}", .{kind})) ++
        ", " ++ hook.postedSql("c.user_id", std.fmt.comptimePrint("{d}", .{kind})) ++ " FROM telling g JOIN characters c ON c.character_id = g.character_id " ++
        "RETURNING id, character_id, user_id, mailing, posting), " ++
        "worded AS (INSERT INTO industry_alert_words (alert_id, jobs, type_id, activity, runs) " ++
        "SELECT t.id, g.jobs, g.type_id, g.activity, g.runs FROM told t JOIN telling g ON g.character_id = t.character_id), " ++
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
        .event = @backingInt(Event.jobs_done),
        .judge = watch.judge_max,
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

test "industry alerts: the judge tells done jobs once, by a fresh read, and keeps the gap" {
    const text = Claim.text;
    try testing.expect(std.mem.find(u8, text, "WHERE kind = 6 AND step = 1 AND due_at <= now()") != null);
    try testing.expect(std.mem.find(u8, text, "r.route = 21") != null);
    try testing.expect(std.mem.find(u8, text, "r.read_at >= d.due_at - interval '900 seconds' AND r.refused_at IS NULL") != null);
    try testing.expect(std.mem.find(u8, text, "m.told_at <= now() - interval '1800 seconds'") != null);
    try testing.expect(std.mem.find(u8, text, "j.status IN (0, 4) AND j.ends_at <= s.read_at") != null);
    try testing.expect(std.mem.find(u8, text, "ORDER BY x.ends_at, x.job_id LIMIT 1) f ON true WHERE s.judged AND s.open") != null);
    try testing.expect(std.mem.find(u8, text, "WHERE NOT s.judged OR s.open ON CONFLICT DO NOTHING") != null);
    try testing.expect(std.mem.find(u8, text, "interval '300 seconds'), interval '1200 seconds') END") != null);
    try testing.expect(std.mem.find(u8, text, "ORDER BY due_at, character_id LIMIT $1 FOR UPDATE SKIP LOCKED") != null);
}

test "industry alerts: migration 32 knows every kind, and the words go with the alert" {
    try testing.expect(std.mem.find(u8, schema_sql, "CHECK (event BETWEEN 1 AND 15)") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "(5, 6, 4096::int8), (6, 7, 8192::int8))") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "alert_id int8 PRIMARY KEY REFERENCES alerts (id) ON DELETE CASCADE") != null);
}
