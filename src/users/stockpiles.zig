//! Stockpiles (roadmap core 96): what a pilot wants to keep on hand, and how much of it
//! they hold. Their tables and statements.
//!
//! Job:
//!   Own migration 40. A person keeps at most `stockpiles_max` stockpiles, each wanting at
//!   most `things_max` things in an amount, with an optional lower level for alerts. A
//!   stockpile is in one place (a station or structure ID) or anywhere, and counts every
//!   character of its person or only those ticked. Every statement names the person, and
//!   a stockpile that isn't theirs reads as none.
//!
//!   The limits hold when two forms land at once, as the shopping lists' do: making a
//!   stockpile locks the person's row, adding locks the stockpile's row, and the count is
//!   taken by a volatile function once the lock is held. An add is whole or nothing; the
//!   same thing added twice adds up.
//!
//!   Held is what the inventory's shown reads hold, from the rows the inventory page shows
//!   (character_item_rows): items inside containers and ships count, each in the place its
//!   outermost holder is in; a blueprint counts only where the stockpile wants that
//!   blueprint, and not while a job uses it. Running jobs (manufacturing and reactions, active or ready to
//!   deliver) add their runs times what a run makes, shown apart from held, wherever they
//!   deliver: EVE's job list keeps no output place that these tables store.
//!
//!   A thing's `told` and a stockpile's `judged_at` belong to its alerts.
//!
//! Inputs:
//!   Parameters checked by the callers (names are untrusted text, checked again by the
//!   tables); rows read back (untrusted, checked by the page's job).
//!
//! Outputs:
//!   The statements.
//!
//! Limits (src/constants.zig): stockpiles_max, stockpile_things_max,
//! shopping_name_size_max, shopping_quantity_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const shopping = @import("shopping.zig");
const jobs_store = @import("../esi/industry_jobs_store.zig");
const kinds = @import("../alerts/kinds.zig");

pub const stockpiles_max = constants.stockpiles_max;
pub const things_max = constants.stockpile_things_max;
pub const name_size_max = shopping.name_size_max;

/// Whether `text`, valid UTF-8, holds a control character: C0, DEL, or C1 (U+0080 to
/// U+009F, 0xC2 then 0x80 to 0x9F), each of which a name's CHECK refuses as [[:cntrl:]].
pub fn hasControl(text: []const u8) bool {
    assert(std.unicode.utf8ValidateSlice(text));
    for (text, 0..) |byte, index| {
        if (byte < 0x20 or byte == 0x7f) return true;
        if (byte != 0xc2) continue;
        // Valid UTF-8: a lead byte has its continuation.
        assert(index + 1 < text.len);
        if (text[index + 1] <= 0x9f) return true;
    }
    return false;
}
pub const quantity_max = shopping.quantity_max;

comptime {
    assert(stockpiles_max <= std.math.maxInt(i16) and things_max <= std.math.maxInt(i16));
    assert(things_max <= shopping.adds_max and quantity_max * things_max < std.math.maxInt(i64));
    assert(jobs_store.status_active != jobs_store.status_ready);
}

/// What an add answered, past the rows it put, as the shopping lists' adds answer.
pub const Refusal = shopping.Refusal;

pub const schema_sql = std.fmt.comptimePrint(
    \\CREATE TABLE stockpiles (
    \\    id int8 GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    \\    user_id int8 NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    \\    name text NOT NULL CHECK (octet_length(name) BETWEEN 1 AND {[name]d} AND name !~ '[[:cntrl:]]'),
    \\    place_id int8 CHECK (place_id > 0),
    \\    every bool NOT NULL DEFAULT true,
    \\    alerts bool NOT NULL DEFAULT false,
    \\    judged_at timestamptz
    \\);
    \\CREATE INDEX stockpiles_user ON stockpiles (user_id, id);
    \\CREATE TABLE stockpile_characters (
    \\    stockpile_id int8 NOT NULL REFERENCES stockpiles (id) ON DELETE CASCADE,
    \\    character_id int8 NOT NULL REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    PRIMARY KEY (stockpile_id, character_id)
    \\);
    \\CREATE INDEX stockpile_characters_character ON stockpile_characters (character_id);
    \\CREATE TABLE stockpile_things (
    \\    stockpile_id int8 NOT NULL REFERENCES stockpiles (id) ON DELETE CASCADE,
    \\    type_id int4 NOT NULL CHECK (type_id > 0),
    \\    wanted int8 NOT NULL CHECK (wanted BETWEEN 1 AND {[quantity]d}),
    \\    low int8 CHECK (low >= 1 AND low < wanted),
    \\    told bool NOT NULL DEFAULT false,
    \\    PRIMARY KEY (stockpile_id, type_id)
    \\);
    \\CREATE INDEX character_item_rows_type ON character_item_rows (character_id, read, type_id);
    \\CREATE FUNCTION stockpiles_of(u int8) RETURNS int8 LANGUAGE sql VOLATILE AS $piles$
    \\    SELECT count(*) FROM stockpiles WHERE user_id = u
    \\$piles$;
    \\CREATE FUNCTION stockpile_room(s int8, ids int4[], amounts int8[]) RETURNS int8 LANGUAGE sql VOLATILE AS $room$
    \\    WITH w AS (SELECT x.id, sum(x.a) AS a FROM unnest(ids, amounts) AS x (id, a) GROUP BY x.id)
    \\    , j AS (SELECT coalesce(bool_or(coalesce(t.wanted, 0) + w.a > {[quantity]d}), false) AS over,
    \\        (SELECT count(*) FROM stockpile_things p WHERE p.stockpile_id = s) + count(*) FILTER (WHERE t.type_id IS NULL) AS after
    \\        FROM w LEFT JOIN stockpile_things t ON t.stockpile_id = s AND t.type_id = w.id)
    \\    SELECT CASE WHEN over OR after > {[things]d} THEN -1 ELSE after END FROM j
    \\$room$
, .{ .name = name_size_max, .quantity = quantity_max, .things = things_max });

/// The person's row, locked before their stockpiles are counted.
const lock_user = "me AS (SELECT id FROM users WHERE id = $1 FOR NO KEY UPDATE)";
/// Person $1's stockpile $2, locked, or no row when it isn't theirs.
const own_locked = "own AS (SELECT id FROM stockpiles WHERE id = $2 AND user_id = $1 FOR UPDATE)";

/// Person $1 makes a stockpile named $2, anywhere and counting every character. Answers
/// its ID, or -1 when they have `stockpiles_max`.
pub const Make = query.Statement(std.fmt.comptimePrint(
    "WITH " ++ lock_user ++ ", room AS (SELECT stockpiles_of(me.id) < {d} AS fits FROM me), " ++
        "made AS (INSERT INTO stockpiles (user_id, name) SELECT me.id, $2 FROM me, room WHERE room.fits RETURNING id) " ++
        "SELECT coalesce((SELECT id FROM made), -1)",
    .{stockpiles_max},
), &.{ .int8, .text }, &.{.int8});

/// Person $1 renames their stockpile $2 to $3. Answers how many changed: 0 or 1.
pub const Rename = query.Statement(
    "WITH done AS (UPDATE stockpiles SET name = $3 WHERE id = $2 AND user_id = $1 RETURNING 1) SELECT count(*) FROM done",
    &.{ .int8, .int8, .text },
    &.{.int8},
);

/// Person $1 deletes their stockpile $2 with its things. Answers how many: 0 or 1.
pub const Delete = query.Statement(
    "WITH done AS (DELETE FROM stockpiles WHERE id = $2 AND user_id = $1 RETURNING 1) SELECT count(*) FROM done",
    &.{ .int8, .int8 },
    &.{.int8},
);

/// Person $1 puts their stockpile $2 in place $3 (a station or structure ID), or
/// anywhere (NULL). Answers how many changed: 0 or 1.
pub const SetPlace = query.Statement(
    "WITH done AS (UPDATE stockpiles SET place_id = $3 WHERE id = $2 AND user_id = $1 RETURNING 1) SELECT count(*) FROM done",
    &.{ .int8, .int8, .int8 },
    &.{.int8},
);

/// Person $1 turns their stockpile $2's alerts on or off ($3). Turning them on also
/// chooses the Stockpiles kind of alert (src/alerts/kinds.zig), whose watches judge them;
/// email and Discord stay as the person chose them on the notifications page. Answers how
/// many changed.
pub const SetAlerts = query.Statement(std.fmt.comptimePrint(
    "WITH done AS (UPDATE stockpiles SET alerts = $3 WHERE id = $2 AND user_id = $1 RETURNING user_id), " ++
        "chose AS (INSERT INTO alert_choices (user_id, kind) SELECT user_id, {d} FROM done WHERE $3 ON CONFLICT DO NOTHING) " ++
        "SELECT count(*) FROM done",
    .{kinds.stockpiles_short},
), &.{ .int8, .int8, .bool }, &.{.int8});

/// Person $1's stockpile $2 counts every character of theirs ($3), or only those of
/// theirs among the IDs $4 (comma list). Rows are deleted only where no longer counted,
/// so a character kept is never deleted and put in the same statement. Answers how many
/// stockpiles changed: 0 or 1.
pub const SetCharacters = query.Statement(
    "WITH " ++ own_locked ++ ", ids AS (SELECT string_to_array($4, ',')::int8[] AS a), " ++
        "up AS (UPDATE stockpiles s SET every = $3 FROM own WHERE s.id = own.id RETURNING s.id), " ++
        "gone AS (DELETE FROM stockpile_characters k USING own, ids WHERE k.stockpile_id = own.id " ++
        "AND ($3 OR k.character_id <> ALL (ids.a))), " ++
        "put AS (INSERT INTO stockpile_characters (stockpile_id, character_id) SELECT own.id, c.character_id " ++
        "FROM own, ids JOIN characters c ON c.character_id = ANY (ids.a) WHERE NOT $3 AND c.user_id = $1 " ++
        "ON CONFLICT DO NOTHING) SELECT count(*) FROM up",
    &.{ .int8, .int8, .bool, .text },
    &.{.int8},
);

/// Person $1's stockpile $2 wants $4 of thing $3, alerting below $5 (NULL: below what is
/// wanted; else from 1 to one less than $4). Answers how many things changed: 0 or 1.
pub const SetThing = query.Statement(
    "WITH " ++ own_locked ++ ", done AS (UPDATE stockpile_things t SET wanted = $4, low = $5 FROM own " ++
        "WHERE t.stockpile_id = own.id AND t.type_id = $3 RETURNING 1) SELECT count(*) FROM done",
    &.{ .int8, .int8, .int4, .int8, .int8 },
    &.{.int8},
);

/// Person $1 takes thing $3 off their stockpile $2. Answers how many: 0 or 1.
pub const Remove = query.Statement(
    "WITH done AS (DELETE FROM stockpile_things t USING stockpiles s " ++
        "WHERE s.id = $2 AND s.user_id = $1 AND t.stockpile_id = s.id AND t.type_id = $3 RETURNING 1) SELECT count(*) FROM done",
    &.{ .int8, .int8, .int4 },
    &.{.int8},
);

/// The rest of an add, after `want (o, id, a)`, as src/users/shopping.zig's `addSql`
/// for a shopping list: the stockpile locked, the room counted once the lock is held,
/// every known line put or none. Answers the things the stockpile then wants, or a
/// `Refusal`; how many rows were put; and the numbers of the lines that matched nothing.
fn addSql(comptime want: []const u8) []const u8 {
    comptime assert(std.mem.startsWith(u8, want, "want AS (SELECT "));
    comptime assert(std.mem.endsWith(u8, want, ")"));
    return std.fmt.comptimePrint(
        "WITH " ++ want ++ ", " ++ own_locked ++ ", " ++
            "known AS (SELECT coalesce(array_agg(id ORDER BY o), '{{}}') AS ids, coalesce(array_agg(a ORDER BY o), '{{}}') AS amounts " ++
            "FROM want WHERE id IS NOT NULL), " ++
            "room AS (SELECT stockpile_room(own.id, k.ids, k.amounts) AS after FROM own, known k), " ++
            "put AS (INSERT INTO stockpile_things (stockpile_id, type_id, wanted) " ++
            "SELECT own.id, w.id, sum(w.a)::int8 FROM own, room, want w WHERE w.id IS NOT NULL AND room.after BETWEEN 0 AND {[things]d} " ++
            "GROUP BY own.id, w.id ON CONFLICT (stockpile_id, type_id) DO UPDATE SET wanted = stockpile_things.wanted + excluded.wanted " ++
            "RETURNING 1) " ++
            "SELECT coalesce((SELECT after FROM room), {[not_owner]d}), (SELECT count(*) FROM put), " ++
            "coalesce((SELECT string_agg(o::text, ',' ORDER BY o) FROM want WHERE id IS NULL), '')",
        .{ .things = things_max, .not_owner = @backingInt(Refusal.not_owner) },
    );
}

/// Person $1 adds to their stockpile $2 the types $3 (comma list) in the amounts $4
/// (comma list, in the same order), from a search or a part of the build tree. Takes the
/// parameters `shopping.addTypesParameters` writes. Answers as `addSql` says.
pub const AddTypes = query.Statement(addSql(
    "want AS (SELECT x.o, t.id, x.a FROM unnest(string_to_array($3, ',')::int4[], string_to_array($4, ',')::int8[]) " ++
        "WITH ORDINALITY AS x (id, a, o) LEFT JOIN sde_types t ON t.id = x.id AND t.published)",
), &.{ .int8, .int8, .text, .text }, &.{ .int8, .int8, .text });

/// Person $1 adds to their stockpile $2 the things named $3 (one name a line) in the
/// amounts $4, matched as a shopping list's paste is. Takes the parameters
/// `shopping.addNamedParameters` writes. Answers as `addSql` says.
pub const AddNamed = query.Statement(addSql(
    "want AS (SELECT x.o, m.id, x.a FROM unnest(string_to_array($3, E'\\n'), string_to_array($4, ',')::int8[]) " ++
        "WITH ORDINALITY AS x (n, a, o) LEFT JOIN LATERAL (SELECT t.id FROM sde_types t " ++
        "WHERE lower(t.name) = lower(x.n) AND t.published ORDER BY t.id LIMIT 1) m ON true)",
), &.{ .int8, .int8, .text, .text }, &.{ .int8, .int8, .text });

/// Person $1 adds to their stockpile $2 every thing of their shopping list $3, in its
/// amounts. A list that isn't theirs adds nothing. Answers as `addSql` says.
pub const AddList = query.Statement(addSql(
    "want AS (SELECT row_number() OVER (ORDER BY t.type_id) AS o, t.type_id AS id, t.quantity AS a " ++
        "FROM shopping_lists l JOIN shopping_things t ON t.list_id = l.id WHERE l.id = $3 AND l.user_id = $1)",
), &.{ .int8, .int8, .int8 }, &.{ .int8, .int8, .text });

/// After `piles`: `wanted`, their things, looked up stockpile by stockpile through the
/// key, which the LIMIT makes Postgres do, never a scan of every stockpile's things. One
/// past the limit is kept, in the key's order, so the readers' guards can see a stockpile
/// over it rather than one cut short.
pub const wanted_sql = std.fmt.comptimePrint(
    "wanted AS (SELECT t.stockpile_id, t.type_id, t.wanted, t.low, t.told FROM piles p CROSS JOIN LATERAL " ++
        "(SELECT x.* FROM stockpile_things x WHERE x.stockpile_id = p.id ORDER BY x.type_id LIMIT {d}) t), ",
    .{things_max + 1},
);

/// Whether character `c` counts for stockpile `p`: it is the person $1's, and the
/// stockpile counts every character or ticked this one.
const counts = countsOf("$1");

/// As `counts`, for the person `user` names.
pub fn countsOf(comptime user: []const u8) []const u8 {
    comptime assert(user.len > 0 and user.len <= 16);
    comptime assert(std.mem.findScalar(u8, user, ' ') == null);
    return "c.user_id = " ++ user ++ " AND (p.every OR EXISTS (SELECT 1 FROM stockpile_characters k " ++
        "WHERE k.stockpile_id = p.id AND k.character_id = c.character_id))";
}

/// After `piles (id, place_id, every)`, the person $1's stockpiles to look at, and
/// `wanted (stockpile_id, type_id, wanted, low, told)`, their things: `held`, each
/// thing's sum over the shown reads of its stockpile's counting characters, in its place.
/// Each thing looks up each character's rows of its type through the index migration 40
/// adds, never a join of the rows with the things: the planner expects about one row of
/// either and may compare every row with every thing (seconds for 30 stockpiles and
/// 100,000 items on tables without statistics).
const held_sql = heldSql("$1");

/// As `held_sql`, for the person `user` names (a column of `piles`, in the judge).
pub fn heldSql(comptime user: []const u8) []const u8 {
    comptime assert(user.len > 0);
    comptime assert(countsOf(user).len > user.len);
    return "held AS (SELECT w.stockpile_id, w.type_id, coalesce((SELECT sum(r.quantity) FROM characters c " ++
        "JOIN character_inventory i ON i.character_id = c.character_id JOIN character_item_rows r ON r.character_id = c.character_id " ++
        "AND r.read = i.shown AND r.type_id = w.type_id WHERE " ++ countsOf(user) ++ " AND NOT r.in_job " ++
        "AND (p.place_id IS NULL OR r.place_id = p.place_id)), 0) AS n FROM wanted w JOIN piles p ON p.id = w.stockpile_id)";
}

/// After `held_sql`: `jobs`, what the running jobs of each thing's counting characters
/// will add of it, and the soonest end, each thing looking up each character's jobs.
const jobs_sql = std.fmt.comptimePrint(
    "jobs AS (SELECT w.stockpile_id, w.type_id, x.n, x.ends_at FROM wanted w JOIN piles p ON p.id = w.stockpile_id " ++
        "CROSS JOIN LATERAL (SELECT sum(j.runs::int8 * r.per_run) AS n, min(j.ends_at) AS ends_at FROM characters c " ++
        "JOIN character_industry_jobs j ON j.character_id = c.character_id AND j.product_type_id = w.type_id " ++
        "AND j.status IN ({[active]d}, {[ready]d}) AND j.activity IN (1, 9, 11) " ++
        "JOIN LATERAL (SELECT (e->>'quantity')::int8 AS per_run FROM sde_blueprints b CROSS JOIN LATERAL " ++
        "jsonb_array_elements(coalesce(b.activities->(CASE WHEN j.activity = 1 THEN 'manufacturing' ELSE 'reaction' END)->'products', '[]')) e " ++
        "WHERE b.id = j.blueprint_type_id AND (e->>'type_id')::int8 = j.product_type_id LIMIT 1) r ON r.per_run > 0 " ++
        "WHERE " ++ counts ++ ") x)",
    .{ .active = jobs_store.status_active, .ready = jobs_store.status_ready },
);

/// A held or coming amount as an int8, capped at `quantity_max` and one more.
pub fn capped(comptime column: []const u8) []const u8 {
    comptime assert(column.len > 0 and column.len <= 32);
    comptime assert(quantity_max < std.math.maxInt(i64));
    return std.fmt.comptimePrint("least({s}, {d})::int8", .{ column, quantity_max + 1 });
}

/// Person $1's stockpiles, the oldest first: ID, name, place (NULL: anywhere), alerts on,
/// how many things, how many are short (held below wanted). One row past the limit is
/// asked for, so a stockpile too many shows as a fault, never silently.
pub const Stockpiles = query.Statement(std.fmt.comptimePrint(
    "WITH piles AS (SELECT id, place_id, every FROM stockpiles WHERE user_id = $1 ORDER BY id LIMIT {[rows]d}), " ++
        wanted_sql ++
        held_sql ++
        ", tally AS (SELECT w.stockpile_id, count(*) AS things, count(*) FILTER (WHERE h.n < w.wanted) AS short " ++
        "FROM wanted w JOIN held h ON h.stockpile_id = w.stockpile_id AND h.type_id = w.type_id GROUP BY 1) " ++
        "SELECT s.id, s.name, s.place_id, s.alerts, coalesce(t.things, 0), coalesce(t.short, 0) " ++
        "FROM piles p JOIN stockpiles s ON s.id = p.id LEFT JOIN tally t ON t.stockpile_id = s.id ORDER BY s.id",
    .{ .rows = stockpiles_max + 1 },
), &.{.int8}, &.{ .int8, .text, .int8, .bool, .int8, .int8 });

/// How many of person $1's stockpiles are short (a thing held below what is wanted), as
/// `Stockpiles` counts them: a scalar subquery for the front page (src/users/today.zig),
/// which Postgres runs once however many rows the statement has.
pub const short_sql = std.fmt.comptimePrint(
    "(WITH piles AS (SELECT id, place_id, every FROM stockpiles WHERE user_id = $1 ORDER BY id LIMIT {d}), ",
    .{stockpiles_max},
) ++ wanted_sql ++ held_sql ++ " SELECT count(DISTINCT w.stockpile_id) FROM wanted w JOIN held h " ++
    "ON h.stockpile_id = w.stockpile_id AND h.type_id = w.type_id WHERE h.n < w.wanted)";

/// Person $1's stockpile $2: name, place (NULL: anywhere), whether every character
/// counts, alerts on; no row when it isn't theirs.
pub const Head = query.Statement(
    "SELECT name, place_id, every, alerts FROM stockpiles WHERE id = $2 AND user_id = $1",
    &.{ .int8, .int8 },
    &.{ .text, .int8, .bool, .bool },
);

/// Person $1's characters, by name, and whether each counts for their stockpile $2;
/// none when it isn't theirs.
pub const Characters = query.Statement(std.fmt.comptimePrint(
    "SELECT c.character_id, c.name, s.every OR EXISTS (SELECT 1 FROM stockpile_characters k " ++
        "WHERE k.stockpile_id = s.id AND k.character_id = c.character_id) FROM stockpiles s " ++
        "JOIN characters c ON c.user_id = s.user_id WHERE s.id = $2 AND s.user_id = $1 " ++
        "ORDER BY c.name COLLATE \"C\", c.character_id LIMIT {d}",
    .{constants.characters_per_user_max + 1},
), &.{ .int8, .int8 }, &.{ .int8, .text, .bool });

/// Person $1's stockpile $2, a row per thing by name: type, name (empty when the static
/// data lost it), wanted, the alert's lower level (NULL: none), held, what running jobs
/// will add (0: none), the soonest such job's end in Unix seconds (NULL: none), and
/// whether a shortage was told and it hasn't been full since. Amounts are capped at one
/// past `quantity_max`.
pub const Things = query.Statement(std.fmt.comptimePrint(
    "WITH piles AS (SELECT id, place_id, every FROM stockpiles WHERE id = $2 AND user_id = $1), " ++
        wanted_sql ++
        held_sql ++ ", " ++ jobs_sql ++ " " ++
        "SELECT w.type_id::int8, coalesce(d.name, ''), w.wanted, w.low, " ++ capped("h.n") ++ ", " ++
        capped("coalesce(j.n, 0)") ++ ", extract(epoch FROM j.ends_at)::int8, w.told " ++
        "FROM wanted w JOIN held h ON h.stockpile_id = w.stockpile_id AND h.type_id = w.type_id " ++
        "LEFT JOIN jobs j ON j.stockpile_id = w.stockpile_id AND j.type_id = w.type_id " ++
        "LEFT JOIN sde_types d ON d.id = w.type_id ORDER BY d.name COLLATE \"C\", w.type_id LIMIT {[rows]d}",
    .{ .rows = things_max + 1 },
), &.{ .int8, .int8 }, &.{ .int8, .text, .int8, .int8, .int8, .int8, .int8, .bool });

/// Things found by name for a stockpile's search: published types whose name holds $1 in
/// any case, those starting with it first, then by name. One row past `found_max` is
/// asked for, so the page can say more matched. The static data doesn't grow with people,
/// so reading all of its types is bounded.
pub const Find = query.Statement(std.fmt.comptimePrint(
    "SELECT t.id::int8, t.name FROM sde_types t WHERE t.published AND strpos(lower(t.name), lower($1)) > 0 " ++
        "ORDER BY strpos(lower(t.name), lower($1)) > 1, t.name COLLATE \"C\", t.id LIMIT {d}",
    .{found_max + 1},
), &.{.text}, &.{ .int8, .text });

/// Most things a search shows.
pub const found_max: u32 = constants.industry_found_max;
/// Bytes a search takes: at least two, at most a name's search in the industry pages.
pub const find_size_min: u32 = 2;
pub const find_size_max: u32 = 64;

/// Person $1 puts on their shopping list $2 what their stockpile $3 is short of: wanted
/// less held, for each thing held below what is wanted. Answers as a shopping list's add
/// (src/users/shopping.zig's `addSql`); a stockpile that isn't theirs adds nothing.
pub const ToList = query.Statement(shopping.addSql(
    "want AS (SELECT x.o, x.id, x.a FROM (WITH piles AS (SELECT id, place_id, every FROM stockpiles WHERE id = $3 AND user_id = $1), " ++
        wanted_sql ++
        held_sql ++ " SELECT row_number() OVER (ORDER BY w.type_id) AS o, w.type_id AS id, (w.wanted - h.n)::int8 AS a " ++
        "FROM wanted w JOIN held h ON h.stockpile_id = w.stockpile_id AND h.type_id = w.type_id WHERE h.n < w.wanted) x)",
), &.{ .int8, .int8, .int8 }, &.{ .int8, .int8, .text });

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "stockpiles: control characters are C0, DEL and C1, and nothing else" {
    try testing.expect(!hasControl("Home fuel \u{a0}\u{e9}\u{20ac}"));
    try testing.expect(hasControl("a\x01b"));
    try testing.expect(hasControl("a\x7f"));
    try testing.expect(hasControl("a\u{80}"));
    try testing.expect(hasControl("\u{9f}z"));
    try testing.expect(!hasControl("\u{a0}"));
    try testing.expect(!hasControl(""));
}

test "stockpiles: every statement is limited to the person's own stockpiles" {
    for ([_][]const u8{ Rename.text, Delete.text, Head.text, SetPlace.text, SetAlerts.text }) |text| {
        try testing.expect(std.mem.find(u8, text, "WHERE id = $2 AND user_id = $1") != null);
    }
    for ([_][]const u8{ SetCharacters.text, SetThing.text, AddTypes.text, AddNamed.text, AddList.text }) |text| {
        try testing.expect(std.mem.find(u8, text, "FROM stockpiles WHERE id = $2 AND user_id = $1 FOR UPDATE") != null);
    }
    try testing.expect(std.mem.find(u8, Remove.text, "s.id = $2 AND s.user_id = $1 AND t.stockpile_id = s.id") != null);
    try testing.expect(std.mem.find(u8, Things.text, "FROM stockpiles WHERE id = $2 AND user_id = $1") != null);
    try testing.expect(std.mem.find(u8, ToList.text, "FROM stockpiles WHERE id = $3 AND user_id = $1") != null);
    try testing.expect(std.mem.find(u8, AddList.text, "WHERE l.id = $3 AND l.user_id = $1") != null);
    try testing.expect(std.mem.find(u8, Characters.text, "WHERE s.id = $2 AND s.user_id = $1") != null);
    // Only the person's own characters count, or are ticked.
    try testing.expect(std.mem.count(u8, Things.text, "WHERE c.user_id = $1 AND (p.every OR EXISTS") == 2);
    try testing.expect(std.mem.count(u8, Stockpiles.text, "WHERE c.user_id = $1 AND (p.every OR EXISTS") == 1);
    try testing.expect(std.mem.find(u8, SetCharacters.text, "WHERE NOT $3 AND c.user_id = $1") != null);
    try testing.expect(std.mem.find(u8, Stockpiles.text, "WHERE user_id = $1 ORDER BY id LIMIT 31") != null);
    try testing.expect(std.mem.find(u8, Things.text, "LIMIT 201") != null);
    // Ticking a stockpile's alerts chooses their kind, and only ticking does.
    try testing.expect(std.mem.find(u8, SetAlerts.text, "SELECT user_id, 8 FROM done WHERE $3 ON CONFLICT DO NOTHING") != null);
}

test "stockpiles: the limits are counted after the lock, and an add is whole or nothing" {
    const lock = std.mem.find(u8, Make.text, "FOR NO KEY UPDATE").?;
    try testing.expect(lock < std.mem.find(u8, Make.text, "stockpiles_of(me.id) < 30").?);
    for ([_][]const u8{ AddTypes.text, AddNamed.text, AddList.text }) |text| {
        const own = std.mem.find(u8, text, "user_id = $1 FOR UPDATE").?;
        try testing.expect(own < std.mem.find(u8, text, "stockpile_room(own.id, k.ids, k.amounts)").?);
        try testing.expect(std.mem.find(u8, text, "room.after BETWEEN 0 AND 200") != null);
        try testing.expect(std.mem.find(u8, text, "SET wanted = stockpile_things.wanted + excluded.wanted") != null);
    }
    try testing.expect(std.mem.find(u8, schema_sql, "w.a > 1000000000000), false) AS over,") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "CASE WHEN over OR after > 200 THEN -1 ELSE after END") != null);
    try testing.expect(std.mem.find(u8, SetThing.text, "user_id = $1 FOR UPDATE), done AS (UPDATE") != null);
    // A shortage goes to a shopping list through that list's own lock and limits.
    try testing.expect(std.mem.find(u8, ToList.text, "shopping_room(own.id, k.ids, k.amounts)") != null);
    try testing.expect(std.mem.find(u8, ToList.text, "WHERE h.n < w.wanted) x)") != null);
}

test "stockpiles: held is the shown reads' rows, by their outermost place" {
    try testing.expect(std.mem.find(u8, Things.text, "r.character_id = c.character_id AND r.read = i.shown AND r.type_id = w.type_id") != null);
    try testing.expect(std.mem.find(u8, Things.text, "AND NOT r.in_job AND (p.place_id IS NULL OR r.place_id = p.place_id)") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "ON character_item_rows (character_id, read, type_id)") != null);
    // Jobs: manufacturing and reactions that are running or ready, at what a run makes.
    const status = std.fmt.comptimePrint("j.status IN ({d}, {d}) AND j.activity IN (1, 9, 11)", .{
        jobs_store.status_active, jobs_store.status_ready,
    });
    try testing.expect(std.mem.find(u8, Things.text, status) != null);
    try testing.expect(std.mem.find(u8, Things.text, "least(h.n, 1000000000001)::int8") != null);
    try testing.expect(std.mem.find(u8, Things.text, "ON r.per_run > 0") != null);
}

test "stockpiles: a search finds published names, those starting with it first, one past the limit" {
    try testing.expect(std.mem.find(u8, Find.text, "WHERE t.published AND strpos(lower(t.name), lower($1)) > 0") != null);
    try testing.expect(std.mem.find(u8, Find.text, "ORDER BY strpos(lower(t.name), lower($1)) > 1, t.name COLLATE \"C\"") != null);
    try testing.expect(std.mem.endsWith(u8, Find.text, "LIMIT 51"));
}
