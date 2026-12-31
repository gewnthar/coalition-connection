//! Corporation project alerts (roadmap core 74, second part): migration 31's share for
//! them, and the statement by which their sweep judges and claims watched characters.
//!
//! Job:
//!   Migration 31 lets an alert say what became of a project (events 10 to 14), adds
//!   `project_alert_states` (what each watch has been told of each project, gone with its
//!   watch or its project) and `project_watch_lists` (the corporation each watch last
//!   noted), and replaces the watches' functions with ones that know every kind.
//!
//!   Kind 5 takes the two steps of src/alerts/watch.zig's, as kind 4 does, through the
//!   same claim (src/alerts/contracts_watch.zig `corpClaimedSql`): a claim takes every due
//!   watch of the corporations it reaches, and returns one character of each to read
//!   (src/esi/projects_walk.zig), one whose read was not refused first; then the same
//!   statement judges each watch against its corporation's projects, in one statement, so
//!   a restart can neither lose an alert nor tell it twice.
//!
//!   A watch is judged only when its corporation's list was read whole since it was
//!   claimed. What may be told of a project, each once: a new one; an active one half
//!   done; one completed; one closed or expired before it was done; and an active one
//!   that ends within a day, by details read since its end came that near. A watch's first
//!   judgment, one after its character changed corporation, and one on a quiet read (the
//!   list's first, or one after ESI refused its cursor) only note what is there. A person
//!   with two characters in one corporation is told once. A watch is read again 15 minutes
//!   on, and a day on when ESI refused its read. The judge also deletes projects
//!   `projects_kept_days` after they ended, through an index.
//!
//! Inputs:
//!   Claimed rows read back (untrusted, decoded by src/alerts/watch.zig).
//!
//! Outputs:
//!   Statement texts.
//!
//! Limits (src/constants.zig): alerts_judge_max, alerts_judge_wait_s, projects_kept_days,
//! contracts_read_gap_s, alerts_expire_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const kinds = @import("kinds.zig");
const watch = @import("watch.zig");
const mail = @import("mail.zig");
const hook = @import("hook.zig");
const contracts_watch = @import("contracts_watch.zig");
const projects = @import("../esi/projects.zig");
const store = @import("../esi/projects_store.zig");

const kind = kinds.projects_corp;
const day_s: u32 = 86_400;
const Event = kinds.Event;

comptime {
    assert(kinds.all[kind - 1].part == .corp_projects);
    assert(migration31_kinds.len == kind);
    assert(constants.alerts_judge_wait_s < constants.contracts_read_gap_s);
    // Every event's bit fits the int4 a state keeps.
    assert(@backingInt(Event.project_ending) < 31);
}

/// Migration 31's alerts part: run after src/esi/projects_store.zig's.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE alerts DROP CONSTRAINT alerts_event_check, ADD CONSTRAINT alerts_event_check CHECK (event BETWEEN 1 AND {[events]d});
    \\CREATE TABLE project_alert_states (
    \\    character_id int8 NOT NULL,
    \\    kind int2 NOT NULL CHECK (kind = {[kind]d}),
    \\    project_number int8 NOT NULL REFERENCES projects (number) ON DELETE CASCADE,
    \\    told int4 NOT NULL CHECK (told >= 0),
    \\    PRIMARY KEY (character_id, kind, project_number),
    \\    FOREIGN KEY (character_id, kind) REFERENCES alert_watches (character_id, kind) ON DELETE CASCADE
    \\);
    \\CREATE INDEX project_alert_states_by_project ON project_alert_states (project_number);
    \\CREATE TABLE project_watch_lists (
    \\    character_id int8 NOT NULL,
    \\    kind int2 NOT NULL CHECK (kind = {[kind]d}),
    \\    corporation_id int8 NOT NULL CHECK (corporation_id > 0),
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
    .events = @backingInt(Event.project_ending),
    .kind = kind,
    .sync = watch.syncSql(migration31_kinds),
    .person = watch.personSql(migration31_kinds),
});

/// The kinds there were when migration 31 ran: its text never changes, and migration 32
/// replaces its functions with ones that know every kind (src/alerts/industry_watch.zig).
const migration31_kinds = kinds.all[0..5];

/// The SQL of one event's test for project `p`.
fn eventSql(comptime event: Event) []const u8 {
    comptime assert(@backingInt(event) >= @backingInt(Event.project_new));
    comptime assert(store.ending_s == day_s);
    const active = @backingInt(projects.State.active);
    return switch (event) {
        .project_new => std.fmt.comptimePrint("p.state = {d}", .{active}),
        .project_half => std.fmt.comptimePrint("p.state = {d} AND p.desired > 0 AND p.current < p.desired AND p.current >= (p.desired + 1) / 2", .{active}),
        .project_completed => std.fmt.comptimePrint("p.state = {d}", .{@backingInt(projects.State.completed)}),
        .project_closed => std.fmt.comptimePrint("p.state IN ({d}, {d}) AND p.current < p.desired", .{ @backingInt(projects.State.closed), @backingInt(projects.State.expired) }),
        // Told only on details read since its end came within a day and a round: the
        // walk reads them again then, as the creator may have moved the end.
        .project_ending => std.fmt.comptimePrint("p.state = {[active]d} AND p.ends_at > now() AND p.ends_at <= now() + interval '{[day]d} seconds' " ++
            "AND p.detail_at >= p.ends_at - interval '{[soon]d} seconds'", .{ .active = active, .day = day_s, .soon = store.ending_s + store.round_s }),
        else => unreachable,
    };
}

/// Each project event's bit: (1 << event) when it holds.
fn maskSql() []const u8 {
    comptime {
        assert(@backingInt(Event.project_new) < @backingInt(Event.project_ending));
        var text: []const u8 = "(";
        for (@backingInt(Event.project_new)..@backingInt(Event.project_ending) + 1) |number| {
            const event: Event = @fromBackingInt(@intCast(number));
            if (number > @backingInt(Event.project_new)) text = text ++ " | ";
            text = text ++ std.fmt.comptimePrint("CASE WHEN {s} THEN {d} ELSE 0 END", .{ eventSql(event), @as(u32, 1) << @intCast(number) });
        }
        assert(text.len > 1);
        return text ++ ")";
    }
}

/// The statement: judges up to `judge_max` due watches at step judge, adding an alert for
/// each event newly true of a project of a list read whole since the watch was claimed
/// (none when it only notes), and keeping what each watch was told; deletes projects long
/// ended; and takes due watches at step read to step judge. Rows as src/alerts/watch.zig's
/// `Claim`: each (character, person, null) to read, then one (null, null, number judged).
fn claimSql() []const u8 {
    comptime assert(watch.judge_max >= 1);
    comptime assert(constants.projects_kept_days >= 1);
    return std.fmt.comptimePrint(
        "WITH due AS (SELECT w.character_id, w.due_at, c.user_id, c.corporation_id AS owner, {[mailing]s} AS mailing, {[posting]s} AS posting " ++
            "FROM alert_watches w JOIN characters c " ++
            "ON c.character_id = w.character_id WHERE w.kind = {[kind]d} AND w.character_id = ANY (ARRAY(SELECT character_id FROM alert_watches " ++
            "WHERE kind = {[kind]d} AND step = 1 AND due_at <= now() ORDER BY due_at, character_id LIMIT {[judge]d} FOR UPDATE SKIP LOCKED))), " ++
            "seen AS (SELECT d.*, coalesce(l.shown_at >= d.due_at - interval '{[wait]d} seconds', false) AS fresh, " ++
            "EXISTS (SELECT 1 FROM esi_reads r WHERE r.route = {[route]d} AND r.subject = d.character_id AND r.page = 0 AND r.refused_at IS NOT NULL) AS refused, " ++
            "(SELECT pw.corporation_id FROM project_watch_lists pw WHERE pw.character_id = d.character_id AND pw.kind = {[kind]d}) IS DISTINCT FROM d.owner " ++
            "OR coalesce(l.shown_quiet, true) AS noting FROM due d LEFT JOIN project_lists l ON l.corporation_id = d.owner), " ++
            "ev AS (SELECT s.character_id, s.user_id, s.owner, s.noting, s.mailing, s.posting, p.number, p.ends_at, " ++
            "{[mask]s} AS mask, coalesce((SELECT st.told FROM project_alert_states st WHERE st.character_id = s.character_id AND st.kind = {[kind]d} " ++
            "AND st.project_number = p.number), 0) AS told FROM seen s JOIN projects p ON p.corporation_id = s.owner " ++
            "AND (p.ended_at IS NULL OR p.ended_at >= now() - interval '{[kept]d} days') WHERE s.fresh), " ++
            "judged AS (UPDATE alert_watches w SET state = CASE WHEN s.fresh THEN 0 ELSE w.state END, step = 0, due_at = now() + " ++
            "CASE WHEN s.refused THEN interval '{[day]d} seconds' ELSE interval '{[gap]d} seconds' END FROM seen s " ++
            "WHERE w.character_id = s.character_id AND w.kind = {[kind]d} RETURNING 1), " ++
            "noted AS (INSERT INTO project_watch_lists (character_id, kind, corporation_id) SELECT character_id, {[kind]d}, owner FROM seen WHERE fresh " ++
            "ON CONFLICT (character_id, kind) DO UPDATE SET corporation_id = EXCLUDED.corporation_id), " ++
            // A watch whose character is in another corporation now, whose list wasn't read
            // whole, forgets the one it noted: back there, its first look only notes again.
            "unnoted AS (DELETE FROM project_watch_lists pw USING seen s WHERE NOT s.fresh AND pw.character_id = s.character_id " ++
            "AND pw.kind = {[kind]d} AND pw.corporation_id IS DISTINCT FROM s.owner), " ++
            "kept AS (INSERT INTO project_alert_states (character_id, kind, project_number, told) SELECT character_id, {[kind]d}, number, told | mask FROM ev " ++
            "WHERE mask & ~told <> 0 ON CONFLICT (character_id, kind, project_number) DO UPDATE SET told = EXCLUDED.told), " ++
            "told AS (INSERT INTO alerts (user_id, character_id, kind, event, about_at, about_id, mailing, posting) SELECT e.user_id, e.character_id, {[kind]d}, " ++
            "x.event, CASE x.event WHEN {[ending]d} THEN e.ends_at END, e.number, e.mailing, e.posting" ++
            " FROM ev e CROSS JOIN generate_series({[first]d}, {[last]d}) AS x(event) WHERE NOT e.noting AND e.mask & ~e.told & (1 << x.event) <> 0 " ++
            // A person with two characters in one corporation is told once, by the first of
            // them that has noted this list before, as with corporation contracts.
            "AND NOT EXISTS (SELECT 1 FROM characters o JOIN project_watch_lists ow ON ow.character_id = o.character_id AND ow.kind = {[kind]d} " ++
            "AND ow.corporation_id = e.owner WHERE o.user_id = e.user_id AND o.corporation_id = e.owner AND o.character_id < e.character_id) " ++
            "RETURNING user_id, mailing, posting), " ++ mail.mark_due_keyed_sql ++ ", " ++ hook.mark_due_keyed_sql ++ ", " ++
            // Each aged project by its key, as the alerts below: a join of the numbers would
            // be judged cheaper by reading every project.
            "aged AS (DELETE FROM projects WHERE number = ANY (ARRAY(SELECT number FROM projects WHERE ended_at < now() - interval '{[kept]d} days' " ++
            "ORDER BY ended_at LIMIT {[expire]d}))), " ++
            "expired AS (DELETE FROM alerts WHERE id = ANY (ARRAY(SELECT id FROM alerts " ++
            "WHERE made_at < now() - interval '{[kept_alerts]d} days' ORDER BY made_at LIMIT {[expire]d}))), " ++ "{[claimed]s}" ++
            "SELECT character_id, user_id, NULL::int8 FROM picked UNION ALL SELECT NULL, NULL, count(*) FROM judged",
        .{
            .mailing = mail.emailedSql("c.user_id", std.fmt.comptimePrint("{d}", .{kind})),
            .posting = hook.postedSql("c.user_id", std.fmt.comptimePrint("{d}", .{kind})),
            .kind = kind,
            .judge = watch.judge_max,
            .wait = constants.alerts_judge_wait_s,
            .route = store.route_number,
            .mask = maskSql(),
            .kept = constants.projects_kept_days,
            .day = day_s,
            .gap = constants.contracts_read_gap_s - constants.alerts_judge_wait_s,
            .ending = @backingInt(Event.project_ending),
            .first = @backingInt(Event.project_new),
            .last = @backingInt(Event.project_ending),
            .kept_alerts = constants.alerts_kept_days,
            .expire = constants.alerts_expire_max,
            .claimed = contracts_watch.corpClaimedSql(kind, store.route_number),
        },
    );
}

/// Kind 5's statement.
pub const Claim = query.Statement(claimSql(), &.{.int8}, &.{ .int8, .int8, .int8 });

comptime {
    assert(Claim.column_types.len == watch.Claim.column_types.len);
    assert(Claim.parameter_types.len == watch.Claim.parameter_types.len);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "project alerts: each event's test, quiet reads only note, and a person is told once" {
    const text = Claim.text;
    try testing.expect(std.mem.find(u8, text, "CASE WHEN p.state = 1 THEN 1024 ELSE 0 END") != null);
    try testing.expect(std.mem.find(u8, text, "p.current < p.desired AND p.current >= (p.desired + 1) / 2 THEN 2048") != null);
    try testing.expect(std.mem.find(u8, text, "CASE WHEN p.state = 3 THEN 4096") != null);
    try testing.expect(std.mem.find(u8, text, "p.state IN (2, 4) AND p.current < p.desired THEN 8192") != null);
    try testing.expect(std.mem.find(u8, text, "p.detail_at >= p.ends_at - interval '87300 seconds' THEN 16384") != null);
    try testing.expect(std.mem.find(u8, text, "OR coalesce(l.shown_quiet, true) AS noting") != null);
    try testing.expect(std.mem.find(u8, text, "WHERE NOT e.noting AND e.mask & ~e.told & (1 << x.event) <> 0") != null);
    try testing.expect(std.mem.find(u8, text, "o.character_id < e.character_id") != null);
    try testing.expect(std.mem.find(u8, text, "r.route = 19") != null);
    try testing.expect(std.mem.find(u8, text, "SELECT DISTINCT ON (corporation_id) character_id, user_id FROM claimed") != null);
    try testing.expect(std.mem.find(u8, text, "WHERE w2.kind = 5 AND w2.step = 0 AND c2.corporation_id IN") != null);
    try testing.expect(std.mem.find(u8, text, "aged AS (DELETE FROM projects WHERE number = ANY (ARRAY(SELECT number FROM projects") != null);
    try testing.expect(std.mem.find(u8, text, "WHERE NOT s.fresh AND pw.character_id = s.character_id AND pw.kind = 5") != null);
}

test "project alerts: migration 31 knows every kind and every event" {
    try testing.expect(std.mem.find(u8, schema_sql, "CHECK (event BETWEEN 1 AND 14)") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "(5, 6, 4096::int8))") != null);
    const words = kinds.wordsSql("a");
    try testing.expect(std.mem.find(u8, words, "WHEN a.kind = 5 THEN") != null);
    try testing.expect(std.mem.find(u8, words, "'a project no longer kept'") != null);
    try testing.expect(std.mem.find(u8, words, "WHERE p.number = a.about_id AND p.corporation_id = (SELECT oc.corporation_id") != null);
}
