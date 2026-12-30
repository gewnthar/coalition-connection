//! Contract alerts (roadmap core 74, first part): migration 30's share for them, and the
//! statements by which their two sweeps judge and claim watched characters.
//!
//! Job:
//!   Migration 30 lets an alert say what became of a contract (events 3 to 9), adds
//!   `contract_alert_states` (what each watch has been told of each contract) and
//!   `contract_watch_lists` (the list each watch last noted), both gone with their watch,
//!   and replaces the watches' functions with ones that know every kind.
//!
//!   Kind 3 watches a character's own contracts, kind 4 its corporation's. Each takes the
//!   two steps of src/alerts/watch.zig's: `Claim` takes due watches at step read to step
//!   judge and returns the characters whose lists to read (src/esi/contracts_walk.zig);
//!   then the same statement judges each watch against its list, in one statement, so a
//!   restart can neither lose an alert nor tell it twice. Kind 4 reads a corporation's list
//!   once, however many watch it: a claim takes every due watch of the corporations it
//!   reaches, and returns one character of each, one whose read was not refused first.
//!
//!   A watch is judged only against a list read whole since it was claimed, on the
//!   contracts that read saw (a contract a later read stored again before it failed
//!   counts as seen; one gone from the list is never judged again). What may be
//!   told of a contract, each once: a new one made out to the character (or corporation);
//!   one it issued that was accepted, finished, rejected or failed; one still open that
//!   expires within a day; and a courier contract it took that is due within a day.
//!   Nothing is told about what one of the same person's characters did. The first
//!   judgment of a watch, or one after its character changed corporation, only notes what
//!   is there. A watch is read again 15 minutes on, and a day on when ESI refused its read.
//!   The judge also deletes contracts not seen for `contracts_kept_days`, through an index.
//!
//! Inputs:
//!   Claimed rows read back (untrusted, decoded by src/alerts/watch.zig).
//!
//! Outputs:
//!   Statement texts.
//!
//! Limits (src/constants.zig): alerts_judge_max, alerts_judge_wait_s, contracts_kept_days,
//! contracts_read_gap_s, alerts_expire_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const kinds = @import("kinds.zig");
const watch = @import("watch.zig");
const mail = @import("mail.zig");
const hook = @import("hook.zig");
const contracts = @import("../esi/contracts.zig");
const contracts_store = @import("../esi/contracts_store.zig");

const day_s: u32 = 86_400;
/// How long before its end a contract or courier delivery is told about.
pub const ending_s: u32 = day_s;
const Event = kinds.Event;

comptime {
    assert(kinds.all[kinds.contracts_own - 1].part == .contracts);
    assert(kinds.all[kinds.contracts_corp - 1].part == .corp_contracts);
    assert(constants.alerts_judge_wait_s < constants.contracts_read_gap_s);
}

/// Migration 30's alerts part: run after src/esi/contracts_store.zig's.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE alerts DROP CONSTRAINT alerts_event_check, ADD CONSTRAINT alerts_event_check CHECK (event BETWEEN 1 AND {[events]d});
    \\CREATE TABLE contract_alert_states (
    \\    character_id int8 NOT NULL,
    \\    kind int2 NOT NULL CHECK (kind IN ({[own]d}, {[corp]d})),
    \\    contract_id int8 NOT NULL CHECK (contract_id > 0),
    \\    told int2 NOT NULL CHECK (told >= 0),
    \\    PRIMARY KEY (character_id, kind, contract_id),
    \\    FOREIGN KEY (character_id, kind) REFERENCES alert_watches (character_id, kind) ON DELETE CASCADE
    \\);
    \\CREATE TABLE contract_watch_lists (
    \\    character_id int8 NOT NULL,
    \\    kind int2 NOT NULL CHECK (kind IN ({[own]d}, {[corp]d})),
    \\    owner_id int8 NOT NULL CHECK (owner_id > 0),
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
    .events = @backingInt(Event.courier_due),
    .own = kinds.contracts_own,
    .corp = kinds.contracts_corp,
    .sync = watch.syncSql(migration30_kinds),
    .person = watch.personSql(migration30_kinds),
});

/// The kinds there were when migration 30 ran: its text never changes, and migration 31
/// replaces its functions with ones that know every kind (src/alerts/projects_watch.zig).
const migration30_kinds = kinds.all[0..4];

/// The SQL of one event's test for contract `ct` and watch `s` (columns character_id,
/// user_id, owner), whose own characters `mine(x)` finds.
fn eventSql(comptime kind: u8, comptime event: Event) []const u8 {
    comptime assert(kinds.isContracts(kind));
    comptime assert(@backingInt(event) >= @backingInt(Event.new));
    const corp = kind == kinds.contracts_corp;
    const issued = if (corp) "ct.issuer_corporation_id = s.owner AND ct.for_corporation" else "ct.issuer_id = s.character_id AND NOT ct.for_corporation";
    // Through the character's key: the planner can't make it a scan of every character.
    const not_mine = "(SELECT o.user_id FROM characters o WHERE o.character_id = ct.{s}) IS DISTINCT FROM s.user_id";
    const st = struct {
        fn s(status: contracts.Status) u8 {
            return @backingInt(status);
        }
    }.s;
    const open = std.fmt.comptimePrint("ct.status = {d}", .{st(.outstanding)});
    return switch (event) {
        .new => std.fmt.comptimePrint("ct.assignee_id = s.owner AND {s} AND " ++ not_mine, .{ open, "issuer_id" }),
        .accepted => std.fmt.comptimePrint("{s} AND ct.status = {d} AND " ++ not_mine, .{ issued, st(.in_progress), "acceptor_id" }),
        .finished => std.fmt.comptimePrint("{s} AND ct.status IN ({d}, {d}, {d}) AND " ++ not_mine, .{ issued, st(.finished_issuer), st(.finished_contractor), st(.finished), "acceptor_id" }),
        .rejected => std.fmt.comptimePrint("{s} AND ct.status = {d} AND " ++ not_mine, .{ issued, st(.rejected), "acceptor_id" }),
        .failed => std.fmt.comptimePrint("{s} AND ct.status = {d} AND " ++ not_mine, .{ issued, st(.failed), "acceptor_id" }),
        .expiring => std.fmt.comptimePrint("(({s}) OR ct.assignee_id = s.owner) AND {s} AND {s}", .{ issued, open, soonSql("ct.expires_at") }),
        .courier_due => std.fmt.comptimePrint("ct.type = {d} AND ct.status = {d} AND ct.acceptor_id = s.owner AND {s}", .{
            @backingInt(contracts.Type.courier), st(.in_progress), soonSql("ct.accepted_at + ct.days_to_complete * interval '1 day'"),
        }),
        else => unreachable,
    };
}

/// Whether the time `at` is still ahead, and within `ending_s`.
fn soonSql(comptime at: []const u8) []const u8 {
    comptime assert(at.len > 0);
    comptime assert(ending_s > 0);
    return std.fmt.comptimePrint("{s} > now() AND {s} <= now() + interval '{d} seconds'", .{ at, at, ending_s });
}

/// Each contract event's bit, for kind `kind`: (1 << event) when it holds.
fn maskSql(comptime kind: u8) []const u8 {
    comptime assert(kinds.isContracts(kind));
    comptime assert(@backingInt(Event.courier_due) < 16);
    comptime {
        var text: []const u8 = "(";
        for (@backingInt(Event.new)..@backingInt(Event.courier_due) + 1) |number| {
            const event: Event = @fromBackingInt(@intCast(number));
            if (number > @backingInt(Event.new)) text = text ++ " | ";
            text = text ++ std.fmt.comptimePrint("CASE WHEN {s} THEN {d} ELSE 0 END", .{ eventSql(kind, event), @as(u16, 1) << @intCast(number) });
        }
        return text ++ ")";
    }
}

/// The statement for kind `kind`: judges up to `judge_max` due watches at step judge,
/// adding an alert for each event newly true of a contract in a list read whole since the
/// watch was claimed (none on a watch's first look at a list), and keeping what each watch
/// was told; deletes contracts not seen lately; and takes due watches at step read to step
/// judge. Rows as src/alerts/watch.zig's `Claim`: each (character, person, null) to read,
/// then one (null, null, number judged).
fn claimSql(comptime kind: u8) []const u8 {
    comptime assert(kinds.isContracts(kind));
    comptime assert(watch.judge_max >= 1);
    const corp = kind == kinds.contracts_corp;
    const owner = if (corp) "c.corporation_id" else "c.character_id";
    return std.fmt.comptimePrint(
        "WITH due AS (SELECT w.character_id, w.due_at, c.user_id, {[owner]s} AS owner, {[mailing]s} AS mailing, {[posting]s} AS posting " ++
            "FROM alert_watches w JOIN characters c " ++
            "ON c.character_id = w.character_id WHERE w.kind = {[kind]d} AND w.character_id = ANY (ARRAY(SELECT character_id FROM alert_watches " ++
            "WHERE kind = {[kind]d} AND step = 1 AND due_at <= now() ORDER BY due_at, character_id LIMIT {[judge]d} FOR UPDATE SKIP LOCKED))), " ++
            "seen AS (SELECT d.*, l.shown, coalesce(l.shown_at >= d.due_at - interval '{[wait]d} seconds', false) AS fresh, " ++
            "EXISTS (SELECT 1 FROM esi_reads r WHERE r.route = {[route]d} AND r.subject = d.character_id AND r.page = 0 AND r.refused_at IS NOT NULL) AS refused, " ++
            "(SELECT cw.owner_id FROM contract_watch_lists cw WHERE cw.character_id = d.character_id AND cw.kind = {[kind]d}) IS DISTINCT FROM d.owner AS noting " ++
            "FROM due d LEFT JOIN contract_lists l ON l.corporation = {[corp]s} AND l.owner_id = d.owner), " ++
            "ev AS (SELECT s.character_id, s.user_id, s.owner, s.noting, s.mailing, s.posting, ct.contract_id, ct.expires_at, ct.accepted_at + ct.days_to_complete * interval '1 day' AS due_by, " ++
            "{[mask]s} AS mask, coalesce((SELECT st.told FROM contract_alert_states st WHERE st.character_id = s.character_id AND st.kind = {[kind]d} " ++
            "AND st.contract_id = ct.contract_id), 0) AS told FROM seen s JOIN contracts ct ON ct.corporation = {[corp]s} AND ct.owner_id = s.owner " ++
            "AND ct.read >= s.shown WHERE s.fresh), " ++
            "judged AS (UPDATE alert_watches w SET state = CASE WHEN s.fresh THEN 0 ELSE w.state END, step = 0, due_at = now() + " ++
            "CASE WHEN s.refused THEN interval '{[day]d} seconds' ELSE interval '{[gap]d} seconds' END FROM seen s " ++
            "WHERE w.character_id = s.character_id AND w.kind = {[kind]d} RETURNING 1), " ++
            "noted AS (INSERT INTO contract_watch_lists (character_id, kind, owner_id) SELECT character_id, {[kind]d}, owner FROM seen WHERE fresh " ++
            "ON CONFLICT (character_id, kind) DO UPDATE SET owner_id = EXCLUDED.owner_id), " ++
            "kept AS (INSERT INTO contract_alert_states (character_id, kind, contract_id, told) SELECT character_id, {[kind]d}, contract_id, told | mask FROM ev " ++
            "WHERE mask & ~told <> 0 ON CONFLICT (character_id, kind, contract_id) DO UPDATE SET told = EXCLUDED.told), " ++
            "forgot AS (DELETE FROM contract_alert_states st USING seen s WHERE st.character_id = s.character_id AND st.kind = {[kind]d} AND s.fresh " ++
            "AND NOT EXISTS (SELECT 1 FROM contracts ct WHERE ct.corporation = {[corp]s} AND ct.owner_id = s.owner AND ct.contract_id = st.contract_id)), " ++
            "told AS (INSERT INTO alerts (user_id, character_id, kind, event, about_at, about_id, mailing, posting) SELECT e.user_id, e.character_id, {[kind]d}, " ++
            "x.event, CASE x.event WHEN {[expiring]d} THEN e.expires_at WHEN {[courier]d} THEN e.due_by END, e.contract_id, e.mailing, e.posting" ++
            " FROM ev e CROSS JOIN generate_series({[first]d}, {[last]d}) AS x(event) WHERE NOT e.noting AND e.mask & ~e.told & (1 << x.event) <> 0 {[once]s}" ++
            "RETURNING user_id, mailing, posting), " ++ mail.mark_due_keyed_sql ++ ", " ++ hook.mark_due_keyed_sql ++ ", " ++ "{[tidy]s}" ++
            "expired AS (DELETE FROM alerts WHERE id = ANY (ARRAY(SELECT id FROM alerts " ++
            "WHERE made_at < now() - interval '{[kept_alerts]d} days' ORDER BY made_at LIMIT {[expire]d}))), " ++ "{[claimed]s}" ++
            "SELECT character_id, user_id, NULL::int8 FROM picked UNION ALL SELECT NULL, NULL, count(*) FROM judged",
        .{
            .owner = owner,
            // Whether alerts made now go by email and to Discord: worked out once a watch.
            .mailing = mail.emailedSql("c.user_id", std.fmt.comptimePrint("{d}", .{kind})),
            .posting = hook.postedSql("c.user_id", std.fmt.comptimePrint("{d}", .{kind})),
            .kind = kind,
            .judge = watch.judge_max,
            .wait = constants.alerts_judge_wait_s,
            .route = if (corp) contracts_store.corporation_route else contracts_store.character_route,
            .corp = if (corp) "true" else "false",
            .mask = maskSql(kind),
            .day = day_s,
            .gap = constants.contracts_read_gap_s - constants.alerts_judge_wait_s,
            .expiring = @backingInt(Event.expiring),
            .courier = @backingInt(Event.courier_due),
            .first = @backingInt(Event.new),
            .last = @backingInt(Event.courier_due),
            .tidy = tidySql(corp),
            // A person with two characters in one corporation is told once, by the first of
            // them that has noted this list before: one noting it now tells nothing, so it
            // must keep no other from telling.
            .once = if (corp) "AND NOT EXISTS (SELECT 1 FROM characters o JOIN contract_watch_lists ow ON ow.character_id = o.character_id " ++
                std.fmt.comptimePrint("AND ow.kind = {d} AND ow.owner_id = e.owner WHERE o.user_id = e.user_id AND o.corporation_id = e.owner AND o.character_id < e.character_id) ", .{kind}) else "",
            .kept_alerts = constants.alerts_kept_days,
            .expire = constants.alerts_expire_max,
            .claimed = claimedSql(kind),
        },
    );
}

/// Kind 3 deletes contracts not seen for `contracts_kept_days`, oldest first, through
/// their index; kind 4 leaves that to it.
fn tidySql(comptime corp: bool) []const u8 {
    if (corp) return "";
    return std.fmt.comptimePrint("aged AS (DELETE FROM contracts WHERE (corporation, owner_id, contract_id) IN (SELECT corporation, owner_id, contract_id " ++
        "FROM contracts WHERE seen_at < now() - interval '{d} days' ORDER BY seen_at LIMIT {d})), ", .{ constants.contracts_kept_days, constants.alerts_expire_max });
}

/// Takes up to $1 due watches at step read to step judge (`alerts_judge_wait_s` on) and
/// picks whose list to read: each character for kind 3; for kind 4 every due watch of the
/// corporations those reach, and one character of each, whose read was not refused first.
fn claimedSql(comptime kind: u8) []const u8 {
    comptime assert(kinds.isContracts(kind));
    comptime assert(constants.alerts_judge_wait_s > 0);
    const pick = std.fmt.comptimePrint("SELECT character_id FROM alert_watches WHERE kind = {d} AND step = 0 AND due_at <= now() " ++
        "ORDER BY due_at, character_id LIMIT $1 FOR UPDATE SKIP LOCKED", .{kind});
    const step = std.fmt.comptimePrint("UPDATE alert_watches w SET step = 1, due_at = now() + interval '{d} seconds' FROM characters c " ++
        "WHERE c.character_id = w.character_id AND w.kind = {d} AND w.character_id = ANY (ARRAY(", .{ constants.alerts_judge_wait_s, kind });
    if (kind == kinds.contracts_own) {
        return "claimed AS (" ++ step ++ pick ++ ")) RETURNING w.character_id, c.user_id), picked AS (SELECT character_id, user_id FROM claimed) ";
    }
    return corpClaimedSql(kind, contracts_store.corporation_route);
}

/// The claim of a kind that reads a corporation's list once, however many watch it
/// (kinds 4 and 5): takes up to $1 due watches at step read to step judge, with every
/// other watch at step read of their corporations, and picks one character of each
/// corporation, one whose read of route `route_number` was not refused first.
pub fn corpClaimedSql(comptime kind: u8, comptime route_number: u8) []const u8 {
    comptime assert(kind == kinds.contracts_corp or kind == kinds.projects_corp);
    comptime assert(constants.alerts_judge_wait_s > 0);
    const pick = std.fmt.comptimePrint("SELECT character_id FROM alert_watches WHERE kind = {d} AND step = 0 AND due_at <= now() " ++
        "ORDER BY due_at, character_id LIMIT $1 FOR UPDATE SKIP LOCKED", .{kind});
    const step = std.fmt.comptimePrint("UPDATE alert_watches w SET step = 1, due_at = now() + interval '{d} seconds' FROM characters c " ++
        "WHERE c.character_id = w.character_id AND w.kind = {d} AND w.character_id = ANY (ARRAY(", .{ constants.alerts_judge_wait_s, kind });
    // The watches picked, with every other watch at step read of their corporations, due
    // or not, so a corporation's watchers come to share one round and one read. A watch
    // whose character has no corporation yet is claimed too, and judged as not read.
    return std.fmt.comptimePrint("pk AS MATERIALIZED ({[pick]s}), first AS (SELECT c.corporation_id FROM characters c " ++
        "WHERE c.character_id IN (SELECT character_id FROM pk) AND c.corporation_id IS NOT NULL), claimed AS ({[step]s}SELECT character_id FROM pk " ++
        "UNION SELECT w2.character_id FROM alert_watches w2 JOIN characters c2 ON c2.character_id = w2.character_id " ++
        "WHERE w2.kind = {[kind]d} AND w2.step = 0 AND c2.corporation_id IN (SELECT corporation_id FROM first))) " ++
        "RETURNING w.character_id, c.user_id, c.corporation_id), " ++
        "picked AS (SELECT DISTINCT ON (corporation_id) character_id, user_id FROM claimed WHERE corporation_id IS NOT NULL ORDER BY corporation_id, " ++
        "EXISTS (SELECT 1 FROM esi_reads r WHERE r.route = {[route]d} AND r.subject = claimed.character_id AND r.refused_at IS NOT NULL), character_id) ", .{
        .pick = pick,
        .step = step,
        .kind = kind,
        .route = route_number,
    });
}

/// Kind 3's statement.
pub const ClaimOwn = query.Statement(claimSql(kinds.contracts_own), &.{.int8}, &.{ .int8, .int8, .int8 });
/// Kind 4's statement.
pub const ClaimCorp = query.Statement(claimSql(kinds.contracts_corp), &.{.int8}, &.{ .int8, .int8, .int8 });

comptime {
    for (.{ ClaimOwn, ClaimCorp }) |Claim| {
        assert(Claim.column_types.len == watch.Claim.column_types.len);
        assert(Claim.parameter_types.len == watch.Claim.parameter_types.len);
    }
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "contract alerts: each event's test names its side, and nobody is told what their own character did" {
    const own = ClaimOwn.text;
    try testing.expect(std.mem.find(u8, own, "ct.issuer_id = s.character_id AND NOT ct.for_corporation AND ct.status = 1") != null);
    try testing.expect(std.mem.find(u8, own, "ct.assignee_id = s.owner AND ct.status = 0 AND (SELECT o.user_id FROM characters o WHERE o.character_id = ct.issuer_id) IS DISTINCT FROM s.user_id") != null);
    try testing.expect(std.mem.find(u8, own, "ct.status IN (2, 3, 4) AND (SELECT o.user_id FROM characters o WHERE o.character_id = ct.acceptor_id) IS DISTINCT FROM s.user_id") != null);
    try testing.expect(std.mem.find(u8, own, "ct.type = 3 AND ct.status = 1 AND ct.acceptor_id = s.owner") != null);
    try testing.expect(std.mem.find(u8, own, "THEN 512 ELSE 0 END)") != null);
    try testing.expect(std.mem.find(u8, own, "WHERE NOT e.noting AND e.mask & ~e.told & (1 << x.event) <> 0") != null);
    try testing.expect(std.mem.find(u8, own, "aged AS (DELETE FROM contracts") != null);
    try testing.expect(std.mem.find(u8, own, "AND ct.read >= s.shown WHERE s.fresh") != null);
    try testing.expect(std.mem.find(u8, own, "ELSE interval '300 seconds' END") != null);
    const corp = ClaimCorp.text;
    try testing.expect(std.mem.find(u8, corp, "ct.issuer_corporation_id = s.owner AND ct.for_corporation") != null);
    try testing.expect(std.mem.find(u8, corp, "c.corporation_id AS owner") != null);
    try testing.expect(std.mem.find(u8, corp, "SELECT DISTINCT ON (corporation_id) character_id, user_id FROM claimed") != null);
    try testing.expect(std.mem.find(u8, corp, "r.route = 18") != null);
    try testing.expect(std.mem.find(u8, corp, "aged AS") == null);
    try testing.expect(std.mem.find(u8, corp, "JOIN contract_watch_lists ow ON ow.character_id = o.character_id AND ow.kind = 4 AND ow.owner_id = e.owner " ++
        "WHERE o.user_id = e.user_id AND o.corporation_id = e.owner AND o.character_id < e.character_id") != null);
    try testing.expect(std.mem.find(u8, corp, "WHERE w2.kind = 4 AND w2.step = 0 AND c2.corporation_id IN") != null);
    try testing.expect(std.mem.find(u8, own, "o.character_id < e.character_id") == null);
}

test "contract alerts: migration 30 knows every kind and every event" {
    try testing.expect(std.mem.find(u8, schema_sql, "CHECK (event BETWEEN 1 AND 9)") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "(VALUES (1, 1, 2::int8), (2, 4, 512::int8), (3, 5, 1024::int8), (4, 5, 2048::int8))") != null);
    const words = kinds.wordsSql("a");
    try testing.expect(std.mem.find(u8, words, "WHEN a.kind IN (3, 4) THEN") != null);
    try testing.expect(std.mem.find(u8, words, "'someone: ' ELSE '' END || 'contract ' || a.about_id)") != null);
}
