//! Fleet participation (roadmap core 93, in its simple form): who was in a counted fleet,
//! and when. Its tables and statements.
//!
//! Job:
//!   Own migration 38. A fleet commander is a person with a `fleet_commanders` row, given
//!   and taken on their admin page, or one of the configured first admins, whose
//!   character IDs every statement that needs the permission takes as text (`admins`).
//!
//!   A commander's Record is an ask (`Ask`): one row per character of theirs in
//!   `fleet_asks`, only for a character of theirs whose token holds the fleet scope. The
//!   character's read job (src/esi/character_reads.zig) reads the fleet and its members
//!   and ends the ask (`Store`): with a record, or with the way it failed. A record keeps
//!   its name, time and commander, each person once with how many of their characters
//!   were there, and how many characters the app doesn't know, whose IDs are never kept.
//!   A second record of the same fleet within `repeat_s` is refused as a repeat unless the
//!   ask was confirmed: `fleet_claims` holds each fleet's last record, and its upsert's row
//!   lock makes two records at once of one fleet take turns, so only one is counted.
//!
//!   When the fleet can't be read, the commander makes a record with a link (`MakeLink`)
//!   that works for `link_s`; only a hash of its key is kept. A signed-in pilot who opens
//!   it and presses the button is counted once (`Join`). The commander who made a record,
//!   or an admin, takes a person off it or removes it whole; both go in the audit log, as
//!   does giving or taking the permission. `Sweep` deletes records older than
//!   `kept_months`, and the asks, claims and links past their use.
//!
//! Inputs:
//!   Parameters checked by the callers; rows read back (untrusted, checked by name).
//!
//! Outputs:
//!   The statements; `Outcome`, how an ask ended.
//!
//! Limits (src/constants.zig): fleet_members_max, fleet_name_size_max, fleet_repeat_s,
//! fleet_link_s, fleet_ask_wait_s, fleet_kept_months.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const features = @import("features.zig");
const scopes = @import("../sso/scopes.zig");

pub const members_max = constants.fleet_members_max;
pub const name_size_max = constants.fleet_name_size_max;
pub const repeat_s = constants.fleet_repeat_s;
pub const link_s = constants.fleet_link_s;
pub const ask_wait_s = constants.fleet_ask_wait_s;
pub const kept_months = constants.fleet_kept_months;
/// Bytes of a link key's hash (SHA-256).
pub const key_hash_size: u32 = 32;
/// Records one sweep deletes, at most. Reason: a day's fleets are far fewer, and the
/// sweep runs again until none is left.
pub const sweep_batch_max: u32 = 1_000;

/// The fleet scope's bit, which a character's token must hold for an ask.
pub const scope_bit: scopes.Mask = scopes.bitOf("esi-fleets.read_fleet.v1").?;

comptime {
    assert(features.all[features.fleet_feature - 1].scopes == scope_bit);
    assert(name_size_max <= 255 and members_max <= std.math.maxInt(i16));
    assert(repeat_s > 0 and link_s > 0 and ask_wait_s > 0 and kept_months > 0);
}

/// How an ask ended, as `fleet_asks.outcome` stores it; an ask still waiting has none.
pub const Outcome = enum(u8) {
    recorded = 1,
    /// The same fleet was recorded within `repeat_s`: the page asks to confirm.
    repeat = 2,
    /// ESI said the character is in no fleet (a 404).
    not_in_fleet = 3,
    /// The character isn't the fleet's boss, or ESI refused its members.
    not_boss = 4,
    /// ESI didn't answer, or answered something that couldn't be read.
    no_answer = 5,
};

pub const schema_sql = std.fmt.comptimePrint(
    \\CREATE TABLE fleet_commanders (
    \\    user_id int8 PRIMARY KEY REFERENCES users (id) ON DELETE CASCADE,
    \\    given_at timestamptz NOT NULL DEFAULT now()
    \\);
    \\CREATE TABLE fleet_records (
    \\    id int8 GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    \\    fleet_id int8 CHECK (fleet_id > 0),
    \\    name text NOT NULL CHECK (octet_length(name) BETWEEN 1 AND {[name]d} AND name !~ '[[:cntrl:]]'),
    \\    recorded_at timestamptz NOT NULL,
    \\    recorded_by int8 REFERENCES users (id) ON DELETE SET NULL,
    \\    unknown int4 NOT NULL CHECK (unknown BETWEEN 0 AND {[members]d})
    \\);
    \\CREATE INDEX fleet_records_at ON fleet_records (recorded_at);
    \\CREATE INDEX fleet_records_by ON fleet_records (recorded_by, recorded_at);
    \\CREATE TABLE fleet_members (
    \\    record_id int8 NOT NULL REFERENCES fleet_records (id) ON DELETE CASCADE,
    \\    user_id int8 NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    \\    recorded_at timestamptz NOT NULL,
    \\    characters int2 NOT NULL CHECK (characters BETWEEN 1 AND {[members]d}),
    \\    PRIMARY KEY (record_id, user_id)
    \\);
    \\CREATE INDEX fleet_members_user ON fleet_members (user_id, recorded_at);
    \\CREATE TABLE fleet_claims (
    \\    fleet_id int8 PRIMARY KEY CHECK (fleet_id > 0),
    \\    recorded_at timestamptz NOT NULL
    \\);
    \\CREATE INDEX fleet_claims_at ON fleet_claims (recorded_at);
    \\CREATE TABLE fleet_links (
    \\    record_id int8 PRIMARY KEY REFERENCES fleet_records (id) ON DELETE CASCADE,
    \\    key_hash bytea NOT NULL UNIQUE CHECK (octet_length(key_hash) = {[hash]d}),
    \\    expires_at timestamptz NOT NULL
    \\);
    \\CREATE INDEX fleet_links_expires ON fleet_links (expires_at);
    \\CREATE TABLE fleet_asks (
    \\    character_id int8 PRIMARY KEY REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    user_id int8 NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    \\    name text NOT NULL CHECK (octet_length(name) BETWEEN 1 AND {[name]d} AND name !~ '[[:cntrl:]]'),
    \\    confirm bool NOT NULL,
    \\    asked_at timestamptz NOT NULL,
    \\    outcome int2 CHECK (outcome BETWEEN 1 AND {[outcomes]d}),
    \\    fleet_id int8 CHECK (fleet_id > 0),
    \\    record_id int8 REFERENCES fleet_records (id) ON DELETE SET NULL
    \\);
    \\CREATE INDEX fleet_asks_user ON fleet_asks (user_id);
    \\CREATE INDEX fleet_asks_at ON fleet_asks (asked_at)
, .{
    .name = name_size_max,
    .members = members_max,
    .hash = key_hash_size,
    .outcomes = std.enums.values(Outcome).len,
});

/// Whether person $1 holds the fleet commander permission: a row of theirs, or one of
/// their characters among the first admins, $2 (character IDs joined by commas).
const commander_sql = "(EXISTS (SELECT 1 FROM fleet_commanders fc WHERE fc.user_id = $1) OR " ++ admin_sql ++ ")";
/// Whether person $1 is one of the first admins.
const admin_sql = "EXISTS (SELECT 1 FROM characters ac WHERE ac.user_id = $1 " ++
    "AND ac.character_id = ANY (string_to_array($2, ',')::int8[]))";

/// Person $1 (first admins $2) asks character $3 to record fleet $4 at Unix second $6,
/// confirmed ($5) or not. Answers one row: whether they hold the permission, whether the
/// character is theirs, whether its token holds the fleet scope, and whether the ask was
/// put (which needs all three). A new ask replaces the character's last one.
pub const Ask = query.Statement(std.fmt.comptimePrint(
    "WITH me AS (SELECT " ++ commander_sql ++ " AS commander), " ++
        "own AS (SELECT coalesce(t.scopes, 0) & {[bit]d} = {[bit]d} AS granted FROM characters c " ++
        "LEFT JOIN esi_tokens t ON t.character_id = c.character_id WHERE c.character_id = $3 AND c.user_id = $1), " ++
        "put AS (INSERT INTO fleet_asks (character_id, user_id, name, confirm, asked_at) " ++
        "SELECT $3, $1, $4, $5, to_timestamp($6) FROM own, me WHERE own.granted AND me.commander " ++
        "ON CONFLICT (character_id) DO UPDATE SET user_id = excluded.user_id, name = excluded.name, confirm = excluded.confirm, " ++
        "asked_at = excluded.asked_at, outcome = NULL, fleet_id = NULL, record_id = NULL RETURNING 1) " ++
        "SELECT me.commander, EXISTS (SELECT 1 FROM own), coalesce((SELECT granted FROM own), false), " ++
        "EXISTS (SELECT 1 FROM put) FROM me",
    .{ .bit = scope_bit },
), &.{ .int8, .text, .int8, .text, .bool, .int8 }, &.{ .bool, .bool, .bool, .bool });

/// Ends character $1's waiting ask at Unix second $5 with outcome $3: a read of fleet $2
/// (0 for none) whose members are $4, character IDs joined by commas. A `recorded`
/// outcome stores the record unless the fleet was recorded within `repeat_s` and the ask
/// wasn't confirmed, which ends it as a repeat. Each member is looked up through the
/// characters' key; those the app doesn't know are counted, never kept. Answers how many
/// asks it ended: 0 when none waited (it was older than `ask_wait_s`, or gone).
pub const Store = query.Statement(std.fmt.comptimePrint(
    "WITH ask AS (SELECT character_id, user_id, name, confirm FROM fleet_asks WHERE character_id = $1 AND outcome IS NULL " ++
        "AND asked_at > to_timestamp($5 - {[wait]d}) FOR UPDATE), " ++
        "ids AS (SELECT DISTINCT m::int8 AS id FROM unnest(string_to_array($4, ',')) m), " ++
        "claim AS (INSERT INTO fleet_claims (fleet_id, recorded_at) SELECT $2, to_timestamp($5) FROM ask WHERE $3 = {[recorded]d} " ++
        "ON CONFLICT (fleet_id) DO UPDATE SET recorded_at = excluded.recorded_at " ++
        "WHERE fleet_claims.recorded_at <= excluded.recorded_at - interval '{[repeat]d} seconds' OR (SELECT confirm FROM ask) " ++
        "RETURNING 1), " ++
        "verdict AS (SELECT a.character_id, a.user_id, a.name, CASE WHEN $3 <> {[recorded]d} THEN $3 " ++
        "WHEN EXISTS (SELECT 1 FROM claim) THEN {[recorded]d}::int2 ELSE {[repeat_outcome]d}::int2 END AS outcome FROM ask a), " ++
        "found AS (SELECT c.user_id, count(*) AS n FROM ids JOIN characters c ON c.character_id = ids.id GROUP BY c.user_id), " ++
        "record AS (INSERT INTO fleet_records (fleet_id, name, recorded_at, recorded_by, unknown) " ++
        "SELECT $2, v.name, to_timestamp($5), v.user_id, (SELECT count(*) FROM ids) - coalesce((SELECT sum(n) FROM found), 0) " ++
        "FROM verdict v WHERE v.outcome = {[recorded]d} RETURNING id, recorded_at), " ++
        "members AS (INSERT INTO fleet_members (record_id, user_id, recorded_at, characters) " ++
        "SELECT r.id, f.user_id, r.recorded_at, f.n::int2 FROM record r CROSS JOIN found f), " ++
        "done AS (UPDATE fleet_asks a SET outcome = (SELECT outcome FROM verdict), fleet_id = nullif($2, 0), " ++
        "record_id = (SELECT id FROM record) WHERE a.character_id = $1 AND EXISTS (SELECT 1 FROM verdict) RETURNING 1) " ++
        "SELECT count(*) FROM done",
    .{
        .wait = ask_wait_s,
        .recorded = @backingInt(Outcome.recorded),
        .repeat = repeat_s,
        .repeat_outcome = @backingInt(Outcome.repeat),
    },
), &.{ .int8, .int8, .int2, .text, .int8 }, &.{.int8});

/// Bytes of `Store`'s members' text at most: each ID's ten digits and a comma.
pub const members_text_size_max: u32 = members_max * 11;

pub const StoreError = error{
    /// A member's ID of 0, which no character has.
    MemberInvalid,
};

/// `Store`'s parameters: character `character_id`'s ask ends at Unix second `wall` with
/// `outcome`, a read of fleet `fleet_id` (0 for none) whose members are `members`, joined
/// by commas into `text`. Only a recorded outcome keeps members.
pub fn storeParameters(
    character_id: u32,
    fleet_id: u64,
    outcome: Outcome,
    members: []const u32,
    wall: i64,
    text: *[members_text_size_max]u8,
) StoreError![Store.parameter_types.len]?query.Value {
    assert(character_id >= 1 and wall >= 0);
    assert(members.len <= members_max and fleet_id <= std.math.maxInt(i64));
    assert(outcome == .recorded or members.len == 0);
    var len: u32 = 0;
    for (members, 0..) |member, index| {
        if (member == 0) return error.MemberInvalid;
        if (index > 0) {
            text[len] = ',';
            len += 1;
        }
        // Each ID with its comma fits its share of the buffer.
        comptime assert(members_max * (std.fmt.count("{d}", .{std.math.maxInt(u32)}) + 1) <= members_text_size_max);
        const printed = std.fmt.bufPrint(text[len..], "{d}", .{member}) catch unreachable;
        len += @intCast(printed.len);
    }
    assert(len <= members_text_size_max);
    return .{
        .{ .int8 = character_id },
        .{ .int8 = @intCast(fleet_id) },
        .{ .int2 = @backingInt(outcome) },
        .{ .text = text[0..len] },
        .{ .int8 = wall },
    };
}

/// The record $3 as person $1 (first admins $2) may change it: theirs, or any for an admin.
const allowed_sql = "allowed AS (SELECT r.id, r.name FROM fleet_records r WHERE r.id = $3 AND (r.recorded_by = $1 OR " ++ admin_sql ++ "))";

/// Person $1 (first admins $2) takes the person whose character is named $4 off record $3,
/// with an audit entry naming the record; the name is looked up through its index. Answers
/// how many were taken off: 0 or 1.
pub const RemovePerson = query.Statement(
    "WITH " ++ allowed_sql ++ ", " ++
        "who AS (SELECT user_id FROM characters WHERE name = $4 LIMIT 1), " ++
        "gone AS (DELETE FROM fleet_members m USING allowed a, who w WHERE m.record_id = a.id AND m.user_id = w.user_id RETURNING m.record_id, m.user_id), " ++
        "logged AS (INSERT INTO audit_log (actor_user_id, action, subject_user_id, detail) " ++
        "SELECT $1, 'fat.person_removed', g.user_id, 'fleet ' || a.id || ': ' || a.name FROM allowed a JOIN gone g ON g.record_id = a.id) " ++
        "SELECT count(*) FROM gone",
    &.{ .int8, .text, .int8, .text },
    &.{.int8},
);

/// Person $1 (first admins $2) removes record $3 whole, with an audit entry naming it.
/// Answers how many were removed: 0 or 1.
pub const RemoveRecord = query.Statement(
    "WITH " ++ allowed_sql ++ ", " ++
        "gone AS (DELETE FROM fleet_records r USING allowed a WHERE r.id = a.id RETURNING r.id, r.name), " ++
        "logged AS (INSERT INTO audit_log (actor_user_id, action, subject_user_id, detail) " ++
        "SELECT $1, 'fat.record_removed', NULL, 'fleet ' || g.id || ': ' || g.name FROM gone g) " ++
        "SELECT count(*) FROM gone",
    &.{ .int8, .text, .int8 },
    &.{.int8},
);

/// Person $1 (first admins $2), who must be a first admin, gives ($4 true) or takes the
/// fleet commander permission of person $3, with an audit entry. Answers how many rows
/// changed, 0 when it was already so, or -1 when $1 isn't a first admin.
pub const SetCommander = query.Statement(
    "WITH ok AS (SELECT " ++ admin_sql ++ " AS admin), " ++
        "added AS (INSERT INTO fleet_commanders (user_id) SELECT u.id FROM users u, ok WHERE u.id = $3 AND $4 AND ok.admin " ++
        "ON CONFLICT (user_id) DO NOTHING RETURNING user_id), " ++
        "removed AS (DELETE FROM fleet_commanders fc USING ok WHERE fc.user_id = $3 AND NOT $4 AND ok.admin RETURNING fc.user_id), " ++
        "logged AS (INSERT INTO audit_log (actor_user_id, action, subject_user_id, detail) " ++
        "SELECT $1, CASE WHEN $4 THEN 'fleet_commander.given' ELSE 'fleet_commander.taken' END, x.user_id, '' " ++
        "FROM (SELECT user_id FROM added UNION ALL SELECT user_id FROM removed) x) " ++
        "SELECT CASE WHEN ok.admin THEN (SELECT count(*) FROM added) + (SELECT count(*) FROM removed) ELSE -1 END FROM ok",
    &.{ .int8, .text, .int8, .bool },
    &.{.int8},
);

/// Person $1 (first admins $2), a commander, makes a record named $3 at Unix second $5
/// that pilots join through a link whose key hashes to $4, working for `link_s`. Answers
/// the record's ID, or no row without the permission.
pub const MakeLink = query.Statement(std.fmt.comptimePrint(
    "WITH record AS (INSERT INTO fleet_records (name, recorded_at, recorded_by, unknown) " ++
        "SELECT $3, to_timestamp($5), $1, 0 WHERE " ++ commander_sql ++ " RETURNING id), " ++
        "link AS (INSERT INTO fleet_links (record_id, key_hash, expires_at) SELECT id, $4, to_timestamp($5 + {[link]d}) FROM record) " ++
        "SELECT id FROM record",
    .{ .link = link_s },
), &.{ .int8, .text, .text, .bytea, .int8 }, &.{.int8});

/// Person $1 joins, at Unix second $3, the record whose link key hashes to $2, if the link
/// still works: counted once, with one character. Answers the record's name and whether
/// this counted them (false when they were already on it), or no row for a link that
/// doesn't work.
pub const Join = query.Statement(
    "WITH link AS (SELECT r.id, r.name, r.recorded_at FROM fleet_links l JOIN fleet_records r ON r.id = l.record_id " ++
        "WHERE l.key_hash = $2 AND l.expires_at > to_timestamp($3)), " ++
        "put AS (INSERT INTO fleet_members (record_id, user_id, recorded_at, characters) " ++
        "SELECT id, $1, recorded_at, 1 FROM link ON CONFLICT (record_id, user_id) DO NOTHING RETURNING 1) " ++
        "SELECT name, EXISTS (SELECT 1 FROM put) FROM link",
    &.{ .int8, .bytea, .int8 },
    &.{ .text, .bool },
);

/// At Unix second $1: deletes up to `sweep_batch_max` records older than `kept_months`,
/// the oldest first, with their members and links; asks older than a day; claims older
/// than `repeat_s`; links past their end. Each through its time's index. Answers how many
/// records it deleted.
pub const Sweep = query.Statement(std.fmt.comptimePrint(
    "WITH old AS (SELECT id FROM fleet_records WHERE recorded_at < to_timestamp($1) - interval '{[months]d} months' " ++
        "ORDER BY recorded_at LIMIT {[batch]d}), " ++
        "gone AS (DELETE FROM fleet_records r USING old WHERE r.id = old.id RETURNING 1), " ++
        "asks AS (DELETE FROM fleet_asks WHERE asked_at < to_timestamp($1) - interval '1 day'), " ++
        "claims AS (DELETE FROM fleet_claims WHERE recorded_at < to_timestamp($1) - interval '{[repeat]d} seconds'), " ++
        "links AS (DELETE FROM fleet_links WHERE expires_at < to_timestamp($1)) " ++
        "SELECT count(*) FROM gone",
    .{ .months = kept_months, .batch = sweep_batch_max, .repeat = repeat_s },
), &.{.int8}, &.{.int8});

/// Person $1's fleets at Unix second $2: the last one's time (NULL for none), then one row
/// per month of the last 12 in EVE time (UTC) that has any, as 'YYYY-MM' and a count.
/// Through the members' index on the person and time.
pub const Mine = query.Statement(
    "SELECT NULL::text, extract(epoch FROM max(recorded_at))::int8 FROM fleet_members WHERE user_id = $1 " ++
        "UNION ALL (SELECT to_char(recorded_at AT TIME ZONE 'UTC', 'YYYY-MM'), count(*) FROM fleet_members " ++
        "WHERE user_id = $1 AND recorded_at >= (date_trunc('month', to_timestamp($2) AT TIME ZONE 'UTC') - interval '11 months') " ++
        "AT TIME ZONE 'UTC' GROUP BY 1 ORDER BY 1)",
    &.{ .int8, .int8 },
    &.{ .text, .int8 },
);

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "fats: every statement that needs the permission checks it in SQL, with the first admins" {
    try testing.expect(std.mem.find(u8, Ask.text, "FROM fleet_commanders fc WHERE fc.user_id = $1") != null);
    try testing.expect(std.mem.find(u8, Ask.text, "string_to_array($2, ',')::int8[]") != null);
    try testing.expect(std.mem.find(u8, Ask.text, "& 65536 = 65536") != null);
    try testing.expect(std.mem.find(u8, MakeLink.text, "FROM fleet_commanders fc WHERE fc.user_id = $1") != null);
    for ([_][]const u8{ RemovePerson.text, RemoveRecord.text }) |text| {
        try testing.expect(std.mem.find(u8, text, "r.recorded_by = $1 OR EXISTS (SELECT 1 FROM characters ac WHERE ac.user_id = $1") != null);
        try testing.expect(std.mem.find(u8, text, "INSERT INTO audit_log") != null);
        // Taking someone off or removing a record is the record's commander's or an
        // admin's: a commander alone isn't enough.
        try testing.expect(std.mem.find(u8, text, "fleet_commanders") == null);
    }
    try testing.expect(std.mem.find(u8, SetCommander.text, "'fleet_commander.given'") != null);
    // Giving the permission is a first admin's alone, checked by the statement itself.
    try testing.expect(std.mem.startsWith(u8, SetCommander.text, "WITH ok AS (SELECT " ++ admin_sql ++ " AS admin)"));
    try testing.expect(std.mem.find(u8, SetCommander.text, "ELSE -1 END FROM ok") != null);
}

test "fats: the members go as one text of IDs, and a member of 0 is refused by name" {
    var text: [members_text_size_max]u8 = undefined;
    const got = try storeParameters(7, 1234567890123, .recorded, &.{ 90000001, 4294967295, 3 }, 1_767_225_600, &text);
    try testing.expectEqualStrings("90000001,4294967295,3", got[3].?.text);
    try testing.expectEqual(@as(i64, 1234567890123), got[1].?.int8);
    try testing.expectEqual(@as(i16, 1), got[2].?.int2);
    try testing.expectEqual(@as(i64, 1_767_225_600), got[4].?.int8);
    const none = try storeParameters(7, 0, .not_in_fleet, &.{}, 5, &text);
    try testing.expectEqualStrings("", none[3].?.text);
    try testing.expectEqual(@as(i16, 3), none[2].?.int2);
    try testing.expectError(error.MemberInvalid, storeParameters(7, 9, .recorded, &.{ 5, 0 }, 5, &text));
    // The longest text fits: every member at the largest ID.
    const most: [members_max]u32 = @splat(std.math.maxInt(u32));
    const full = try storeParameters(7, 9, .recorded, &most, 5, &text);
    try testing.expectEqual(@as(usize, members_text_size_max - 1), full[3].?.text.len);
}

test "fats: a record keeps no unknown character's ID, and a repeat takes turns on the claim" {
    try testing.expect(std.mem.find(u8, Store.text, "JOIN characters c ON c.character_id = ids.id") != null);
    try testing.expect(std.mem.find(u8, Store.text, "ON CONFLICT (fleet_id) DO UPDATE") != null);
    try testing.expect(std.mem.find(u8, Store.text, "interval '1800 seconds'") != null);
    try testing.expect(std.mem.find(u8, Store.text, "asked_at > to_timestamp($5 - 120)") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "fleet_members_user ON fleet_members (user_id, recorded_at)") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "outcome int2 CHECK (outcome BETWEEN 1 AND 5)") != null);
    try testing.expect(std.mem.find(u8, Sweep.text, "interval '24 months' ORDER BY recorded_at LIMIT 1000") != null);
    try testing.expectEqual(@as(u8, 2), @backingInt(Outcome.repeat));
}
