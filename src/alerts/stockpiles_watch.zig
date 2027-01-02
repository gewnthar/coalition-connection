//! Stockpile alerts (roadmap core 96): migration 40's share for them, and the statement by
//! which their sweep judges a person's stockpiles.
//!
//! Job:
//!   Migration 40 lets an alert say that a stockpile is short (event 20), adds
//!   `stockpile_alert_words` (what each such alert says: the stockpile's name, how many
//!   things, the first one's type with its held and wanted amounts, kept with the alert, as
//!   the stockpile may change or go), and replaces the watches' functions with ones that
//!   know every kind.
//!
//!   A character has a watch of kind 8 while its person chose the kind and it may be read
//!   for the Inventory. The watch never asks for a read of its own: the inventory's
//!   scheduled reads are enough, so the statement only judges. Each due watch looks at its
//!   person's stockpiles that have alerts on and count its character. One is judged only
//!   when every character it counts has a whole read shown that is newer than its last
//!   judgment, no newer read of theirs was given up, and EVE refused none of theirs; so a
//!   failed, refused or partial read never tells of a shortage, nor a stale one.
//!
//!   A judged thing held below its lower level (or below what is wanted, without one) and
//!   not yet told is told; a thing held in full is told again only after it falls anew.
//!   The things told at once are one alert for their stockpile, naming the first by type.
//!   A watch is due again `stockpile_judge_gap_s` on, judged or not.
//!
//! Inputs:
//!   Rows read back (untrusted, decoded by src/esi/online_sweep.zig).
//!
//! Outputs:
//!   Statement texts.
//!
//! Limits (src/constants.zig): alerts_judge_max, stockpile_judge_gap_s, stockpiles_max,
//! stockpile_things_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const kinds = @import("kinds.zig");
const watch = @import("watch.zig");
const mail = @import("mail.zig");
const hook = @import("hook.zig");
const stockpiles = @import("../users/stockpiles.zig");
const inventory_store = @import("../esi/inventory_store.zig");

const kind = kinds.stockpiles_short;
const Event = kinds.Event;
pub const gap_s: u32 = constants.stockpile_judge_gap_s;

comptime {
    assert(kinds.all[kind - 1].part == .inventory);
    assert(kinds.all.len == kind);
    assert(gap_s > 0 and gap_s < constants.inventory_read_gap_s);
    assert(@backingInt(Event.stockpile_short) == 20);
    assert(stockpiles.things_max <= std.math.maxInt(i16));
}

/// Migration 40's alerts part: run after src/users/stockpiles.zig's.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE alerts DROP CONSTRAINT alerts_event_check, ADD CONSTRAINT alerts_event_check CHECK (event BETWEEN 1 AND {[events]d});
    \\CREATE TABLE stockpile_alert_words (
    \\    alert_id int8 PRIMARY KEY REFERENCES alerts (id) ON DELETE CASCADE,
    \\    name text NOT NULL CHECK (octet_length(name) BETWEEN 1 AND {[name]d}),
    \\    things int2 NOT NULL CHECK (things BETWEEN 1 AND {[things]d}),
    \\    type_id int8 NOT NULL CHECK (type_id > 0),
    \\    held int8 NOT NULL CHECK (held >= 0),
    \\    wanted int8 NOT NULL CHECK (wanted >= 1)
    \\);
    \\CREATE OR REPLACE FUNCTION alert_watches_sync(uid int8) RETURNS void LANGUAGE sql AS $sync$
    \\{[sync]s}
    \\$sync$;
    \\CREATE OR REPLACE FUNCTION alert_watches_person() RETURNS trigger LANGUAGE plpgsql AS $person$
    \\{[person]s}
    \\$person$
, .{
    .events = @backingInt(Event.stockpile_short),
    .name = stockpiles.name_size_max,
    .things = stockpiles.things_max,
    .sync = watch.syncSqlWhole(migration40_kinds),
    .person = watch.personSql(migration40_kinds),
});

/// The kinds there were when migration 40 ran: its text never changes.
const migration40_kinds = kinds.all[0..8];

/// The due watches, locked, and the stockpiles to judge (`piles`): those of the watches'
/// persons with alerts on that count a due character, locked against the forms, each
/// with the least due character it counts, and only where every character it counts has
/// a whole read newer than its last judgment that nothing later undid.
const piles_sql = std.fmt.comptimePrint(
    "WITH due AS (SELECT w.character_id, c.user_id FROM alert_watches w JOIN characters c ON c.character_id = w.character_id " ++
        "WHERE w.kind = {[kind]d} AND w.step = 0 AND w.character_id = ANY (ARRAY(SELECT character_id FROM alert_watches " ++
        "WHERE kind = {[kind]d} AND step = 0 AND due_at <= now() ORDER BY due_at, character_id LIMIT {[judge]d} FOR UPDATE SKIP LOCKED))), " ++
        // Each due watch looks up its person's stockpiles through their key, never a join
        // the planner may make a scan of.
        "asked AS (SELECT s.id, min(d.character_id) AS character_id FROM due d CROSS JOIN LATERAL (SELECT x.id FROM stockpiles x " ++
        "LEFT JOIN stockpile_characters k ON k.stockpile_id = x.id AND k.character_id = d.character_id " ++
        "WHERE x.user_id = d.user_id AND x.alerts AND (x.every OR k.stockpile_id IS NOT NULL) ORDER BY x.id LIMIT {[piles]d}) s " ++
        "GROUP BY s.id), " ++
        "locked AS (SELECT s.id, s.user_id, s.place_id, s.every, s.judged_at FROM stockpiles s " ++
        // A judgment that committed while this waited for the lock changed judged_at: the
        // row is then skipped, as what this statement saw of its things is older than that.
        "WHERE s.id = ANY (ARRAY(SELECT id FROM asked)) AND s.alerts AND s.judged_at IS NOT DISTINCT FROM " ++
        "(SELECT x.judged_at FROM stockpiles x WHERE x.id = s.id) FOR UPDATE), " ++
        "piles AS (SELECT p.id, p.user_id, p.place_id, p.every, a.character_id FROM locked p JOIN asked a ON a.id = p.id " ++
        "WHERE NOT EXISTS (SELECT 1 FROM characters c LEFT JOIN character_inventory i ON i.character_id = c.character_id " ++
        "WHERE " ++ stockpiles.countsOf("p.user_id") ++ " AND (i.shown_at IS NULL OR i.failure IS NOT NULL " ++
        "OR i.shown_at <= coalesce(p.judged_at, '-infinity') OR EXISTS (SELECT 1 FROM esi_reads r WHERE r.route = {[route]d} " ++
        "AND r.subject = c.character_id AND r.page = 0 AND r.refused_at IS NOT NULL)))), ",
    .{ .kind = kind, .judge = watch.judge_max, .route = inventory_store.route_number, .piles = stockpiles.stockpiles_max },
);

/// Each judged thing, whether it is told now, and whether it is full again.
const judged_sql = "judged_things AS (SELECT w.stockpile_id, w.type_id, w.wanted, h.n, " ++
    "h.n < coalesce(w.low, w.wanted) AND NOT w.told AS tell, h.n >= w.wanted AS full, w.told " ++
    "FROM wanted w JOIN held h ON h.stockpile_id = w.stockpile_id AND h.type_id = w.type_id), ";

/// Judges up to `judge_max` due watches of kind 8, adding an alert for each stockpile
/// with things to tell and noting what was told, and makes each due again `gap_s` on.
/// It claims none to read: rows as src/alerts/watch.zig's `Claim` with none claimed, one
/// (null, null, number judged); $1, the most to claim, asks for nothing here.
pub const Claim = query.Statement(std.fmt.comptimePrint(
    piles_sql ++ stockpiles.wanted_sql ++ stockpiles.heldSql("p.user_id") ++ ", " ++ judged_sql ++
        "marked AS (UPDATE stockpile_things t SET told = j.tell FROM judged_things j WHERE t.stockpile_id = j.stockpile_id " ++
        "AND t.type_id = j.type_id AND (j.tell OR (j.full AND j.told))), " ++
        "stamped AS (UPDATE stockpiles s SET judged_at = now() FROM piles p WHERE s.id = p.id), " ++
        "telling AS (SELECT p.id, p.user_id, p.character_id, (SELECT count(*) FROM judged_things x WHERE x.stockpile_id = p.id AND x.tell) AS things, " ++
        "f.type_id, " ++ stockpiles.capped("f.n") ++ " AS held, f.wanted FROM piles p JOIN LATERAL (SELECT x.* FROM judged_things x " ++
        "WHERE x.stockpile_id = p.id AND x.tell ORDER BY x.type_id LIMIT 1) f ON true), " ++
        "told AS (INSERT INTO alerts (user_id, character_id, kind, event, about_id, mailing, posting) " ++
        "SELECT g.user_id, g.character_id, {[kind]d}, {[event]d}, g.id, " ++ mail.emailedSql("g.user_id", std.fmt.comptimePrint("{d}", .{kind})) ++
        ", " ++ hook.postedSql("g.user_id", std.fmt.comptimePrint("{d}", .{kind})) ++ " FROM telling g " ++
        "RETURNING id, about_id, user_id, mailing, posting), " ++
        "worded AS (INSERT INTO stockpile_alert_words (alert_id, name, things, type_id, held, wanted) " ++
        "SELECT t.id, s.name, g.things, g.type_id, g.held, g.wanted FROM told t JOIN telling g ON g.id = t.about_id " ++
        "JOIN stockpiles s ON s.id = g.id), " ++
        mail.mark_due_keyed_sql ++ ", " ++ hook.mark_due_keyed_sql ++ ", " ++
        "judged AS (UPDATE alert_watches w SET due_at = now() + interval '{[gap]d} seconds' FROM due d " ++
        "WHERE w.character_id = d.character_id AND w.kind = {[kind]d} RETURNING 1) " ++
        "SELECT NULL::int8, NULL::int8, count(*) + least($1, 0) FROM judged",
    .{ .kind = kind, .event = @backingInt(Event.stockpile_short), .gap = gap_s },
), &.{.int8}, &.{ .int8, .int8, .int8 });

comptime {
    assert(Claim.column_types.len == watch.Claim.column_types.len);
    assert(Claim.parameter_types.len == watch.Claim.parameter_types.len);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn contains(text: []const u8, part: []const u8) bool {
    assert(part.len > 0);
    assert(text.len > part.len);
    return std.mem.find(u8, text, part) != null;
}

test "stockpile alerts: only a whole, fresh, unrefused read of every counted character is judged" {
    const text = Claim.text;
    try testing.expect(contains(text, "WHERE kind = 8 AND step = 0 AND due_at <= now() ORDER BY due_at, character_id LIMIT 32 FOR UPDATE SKIP LOCKED"));
    try testing.expect(contains(text, "WHERE x.user_id = d.user_id AND x.alerts AND (x.every OR k.stockpile_id IS NOT NULL) ORDER BY x.id LIMIT 30) s"));
    try testing.expect(contains(text, "WHERE c.user_id = p.user_id AND (p.every OR EXISTS"));
    try testing.expect(contains(text, "(i.shown_at IS NULL OR i.failure IS NOT NULL OR i.shown_at <= coalesce(p.judged_at, '-infinity')"));
    try testing.expect(contains(text, "r.route = 9 AND r.subject = c.character_id AND r.page = 0 AND r.refused_at IS NOT NULL"));
    try testing.expect(contains(text, "AND s.alerts AND s.judged_at IS NOT DISTINCT FROM (SELECT x.judged_at FROM stockpiles x WHERE x.id = s.id) FOR UPDATE)"));
    // Nothing is claimed to read, and every due watch waits the gap.
    try testing.expect(!contains(text, "SET step = 1"));
    try testing.expect(contains(text, "SET due_at = now() + interval '600 seconds' FROM due d"));
}

test "stockpile alerts: a thing is told once, and again only after it was full" {
    const text = Claim.text;
    try testing.expect(contains(text, "h.n < coalesce(w.low, w.wanted) AND NOT w.told AS tell, h.n >= w.wanted AS full"));
    try testing.expect(contains(text, "SET told = j.tell FROM judged_things j"));
    try testing.expect(contains(text, "AND (j.tell OR (j.full AND j.told))"));
    try testing.expect(contains(text, "WHERE x.stockpile_id = p.id AND x.tell ORDER BY x.type_id LIMIT 1) f ON true"));
    try testing.expect(contains(text, "SELECT g.user_id, g.character_id, 8, 20, g.id,"));
    try testing.expect(contains(schema_sql, "CHECK (event BETWEEN 1 AND 20)"));
    const stockpile_kind = kinds.all[kind - 1];
    try testing.expect(contains(schema_sql, std.fmt.comptimePrint("({d}, {d}, {d}::int8))", .{ kind, stockpile_kind.feature, stockpile_kind.scope })));
    try testing.expect(contains(schema_sql, "AND t.scopes & k.scope = k.scope"));
    try testing.expectEqual(@as(usize, 8), migration40_kinds.len);
}
