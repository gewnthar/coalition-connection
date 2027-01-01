//! What a pilot's own characters' reads keep in Postgres (roadmap core 59): migration 16,
//! the statement that plans a read job, and the statements that store each part.
//!
//! Job:
//!   `Plan` reads, in one row, a character's sealed token and its scopes, whether its
//!   person ticked the feature, and the esi_reads row of each part. Each part's store
//!   writes its rows and the esi_reads row that vouches for them in one statement, and only
//!   while the character still has its token and its feature's tick: the statement locks
//!   both rows first, so a delete either waits for it or makes it write nothing. Skills and
//!   the queue are stored as upsert what came, delete what didn't, which never touch the
//!   same key twice. A 304 moves only the times; a 401 or 403 marks the part refused.
//!
//!   esi_reads has no link to characters, so triggers delete what was read for a character
//!   and its esi_reads rows whenever the character, its token or its person's tick goes,
//!   cascades included; a new grant (a login storing the token's scopes) clears refused
//!   marks.
//!
//! Inputs:
//!   Rows read back (untrusted, decoded with named errors); parsed parts.
//!
//! Outputs:
//!   Statement texts and their parameters; `Plan`s.
//!
//! Limits (src/constants.zig):
//!   character_skills_max, character_queue_max, character_ship_name_size_max.

const std = @import("std");
const assert = std.debug.assert;
const query = @import("../pg/query.zig");
const seal = @import("../tokens/seal.zig");
const token_store = @import("../tokens/store.zig");
const scopes = @import("../sso/scopes.zig");
const features = @import("../users/features.zig");
const fats = @import("../users/fats.zig");
const route = @import("route.zig");
const parts = @import("character_parts.zig");
const names = @import("names.zig");
const time_in_game = @import("time_in_game.zig");

const Part = parts.Part;
const id_max = route.id_max;
const etag_size_max = route.etag_size_max;

/// The feature whose tick lets My characters' five parts be read.
pub const feature_id: u8 = 1;

/// The routes of My characters' five parts, as numbers, lowest and highest. Last time in
/// game has a route of its own, outside them, and its rows go by src/esi/online_store.zig.
const route_low: u8 = @backingInt(Part.skills.routeOf());
const route_high: u8 = @backingInt(Part.wallet.routeOf());

comptime {
    var mine_scopes: scopes.Mask = 0;
    for (parts.mine) |part| {
        const number = @backingInt(part.routeOf());
        assert(number >= route_low and number <= route_high);
        assert(number - route_low == @backingInt(part));
        mine_scopes |= part.scope();
    }
    assert(route_high - route_low + 1 == parts.mine.len);
    assert((features.byId(feature_id) catch unreachable).scopes == mine_scopes);
    for (parts.all) |part| {
        assert((features.byId(part.feature()) catch unreachable).scopes & part.scope() != 0);
    }
    assert(@backingInt(Part.online.routeOf()) > route_high);
}

/// Whether `number` is the route of one of the parts.
fn partRoute(number: i16) bool {
    for (parts.all) |part| {
        if (@backingInt(part.routeOf()) == number) return true;
    }
    return false;
}

/// Migration 16.
pub const schema_sql = std.fmt.comptimePrint(
    \\CREATE TABLE character_state (
    \\    character_id int8 PRIMARY KEY REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    total_sp int8 CHECK (total_sp >= 0),
    \\    unallocated_sp int8 CHECK (unallocated_sp >= 0),
    \\    system_id int8 CHECK (system_id BETWEEN 1 AND {[id]d}),
    \\    station_id int8 CHECK (station_id BETWEEN 1 AND {[id]d}),
    \\    structure_id int8 CHECK (structure_id > 0),
    \\    ship_type_id int8 CHECK (ship_type_id BETWEEN 1 AND {[id]d}),
    \\    ship_name text CHECK (octet_length(ship_name) <= {[name]d}),
    \\    wallet_cents int8
    \\);
    \\CREATE TABLE character_skills (
    \\    character_id int8 NOT NULL REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    skill_id int8 NOT NULL CHECK (skill_id BETWEEN 1 AND {[id]d}),
    \\    trained_level int2 NOT NULL CHECK (trained_level BETWEEN 0 AND 5),
    \\    active_level int2 NOT NULL CHECK (active_level BETWEEN 0 AND 5),
    \\    skill_points int8 NOT NULL CHECK (skill_points >= 0),
    \\    PRIMARY KEY (character_id, skill_id)
    \\);
    \\CREATE TABLE character_queue (
    \\    character_id int8 NOT NULL REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    position int2 NOT NULL CHECK (position BETWEEN 0 AND {[position]d}),
    \\    skill_id int8 NOT NULL CHECK (skill_id BETWEEN 1 AND {[id]d}),
    \\    level int2 NOT NULL CHECK (level BETWEEN 0 AND 5),
    \\    starts_at timestamptz,
    \\    finishes_at timestamptz,
    \\    PRIMARY KEY (character_id, position)
    \\);
    \\ALTER TABLE esi_reads ADD COLUMN refused_at timestamptz;
    \\CREATE FUNCTION character_reads_forget(ids int8[]) RETURNS void LANGUAGE sql AS $forget$
    \\    DELETE FROM character_state WHERE character_id = ANY (ids);
    \\    DELETE FROM character_skills WHERE character_id = ANY (ids);
    \\    DELETE FROM character_queue WHERE character_id = ANY (ids);
    \\    DELETE FROM esi_reads WHERE route BETWEEN {[low]d} AND {[high]d} AND subject = ANY (ids);
    \\$forget$;
    \\CREATE FUNCTION character_reads_gone() RETURNS trigger LANGUAGE plpgsql AS $gone$
    \\BEGIN
    \\    PERFORM character_reads_forget(ARRAY[OLD.character_id]);
    \\    RETURN NULL;
    \\END
    \\$gone$;
    \\CREATE TRIGGER character_reads_token_gone AFTER DELETE ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION character_reads_gone();
    \\CREATE TRIGGER character_reads_character_gone AFTER DELETE ON characters
    \\    FOR EACH ROW EXECUTE FUNCTION character_reads_gone();
    \\CREATE FUNCTION character_reads_unticked() RETURNS trigger LANGUAGE plpgsql AS $unticked$
    \\BEGIN
    \\    IF OLD.feature = {[feature]d} THEN
    \\        PERFORM character_reads_forget(ARRAY(SELECT character_id FROM characters WHERE user_id = OLD.user_id));
    \\    END IF;
    \\    RETURN NULL;
    \\END
    \\$unticked$;
    \\CREATE TRIGGER character_reads_tick_gone AFTER DELETE ON user_features
    \\    FOR EACH ROW EXECUTE FUNCTION character_reads_unticked();
    \\CREATE FUNCTION character_reads_granted() RETURNS trigger LANGUAGE plpgsql AS $granted$
    \\BEGIN
    \\    UPDATE esi_reads SET refused_at = NULL WHERE route BETWEEN {[low]d} AND {[high]d}
    \\        AND subject = NEW.character_id AND refused_at IS NOT NULL;
    \\    RETURN NULL;
    \\END
    \\$granted$;
    \\CREATE TRIGGER character_reads_regranted AFTER UPDATE OF scopes ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION character_reads_granted()
, .{
    .id = id_max,
    .name = parts.ship_name_size_max,
    .position = parts.queue_max - 1,
    .low = route_low,
    .high = route_high,
    .feature = feature_id,
});

fn partColumns(comptime part: Part) []const u8 {
    const r = std.fmt.comptimePrint("r{d}", .{@backingInt(part)});
    return ", extract(epoch FROM " ++ r ++ ".read_at)::int8, extract(epoch FROM " ++ r ++ ".expires_at)::int8, " ++
        r ++ ".refused_at IS NOT NULL, " ++ r ++ ".etag";
}

fn partJoin(comptime part: Part) []const u8 {
    const r = std.fmt.comptimePrint("r{d}", .{@backingInt(part)});
    return std.fmt.comptimePrint(" LEFT JOIN esi_reads {s} ON {s}.route = {d} AND {s}.subject = c.character_id AND {s}.page = 0", .{
        r, r, @backingInt(part.routeOf()), r, r,
    });
}

/// Fleet participation's bit is the ask's, not the person's tick: set only while an ask of
/// the character waits (no outcome yet, asked within `fats.ask_wait_s`), through the asks'
/// key, and only the character's present owner's. The ask itself needed the commander's
/// permission and the scope.
const fleet_mask = std.fmt.comptimePrint("~(1::int8 << {[bit]d}) | CASE WHEN EXISTS (SELECT 1 FROM fleet_asks fa WHERE fa.character_id = c.character_id " ++
    "AND fa.user_id = c.user_id AND fa.outcome IS NULL AND fa.asked_at > now() - interval '{[wait]d} seconds') THEN 1::int8 << {[bit]d} ELSE 0 END)", .{
    .wait = fats.ask_wait_s,
    .bit = @as(u8, Part.fleet.feature()),
});

/// Columns of `Plan`'s row before the parts', and per part.
const plan_head_columns: u16 = 8;
const plan_part_columns: u16 = 4;

/// A read job's plan: the token of character $1 when it belongs to person $2, its scopes,
/// the features the person ticked (bit `n` for feature `n`), and each part's esi_reads row (read time and
/// Expires in Unix seconds, refused, ETag). No row when the character isn't the person's
/// or has no token. Fleet participation's bit is set only while a commander's ask of this
/// character waits (src/users/fats.zig), so the fleet is read on a Record and never else.
pub const Plan = query.Statement(
    blk: {
        var columns: []const u8 = "SELECT t.version, t.key_id, t.nonce, t.tag, t.ciphertext, " ++
            "(extract(epoch FROM t.stored_at) * 1000000)::int8, t.scopes, ((SELECT coalesce(bit_or(1::int8 << f.feature), 0) " ++
            "FROM user_features f WHERE f.user_id = c.user_id) & " ++ fleet_mask;
        var joins: []const u8 = " FROM characters c JOIN esi_tokens t ON t.character_id = c.character_id";
        for (parts.all) |part| {
            columns = columns ++ partColumns(part);
            joins = joins ++ partJoin(part);
        }
        break :blk columns ++ joins ++ " WHERE c.character_id = $1 AND c.user_id = $2";
    },
    &.{ .int8, .int8 },
    &planTypes(),
);

fn planTypes() [plan_head_columns + plan_part_columns * parts.all.len]query.Type {
    var types: [plan_head_columns + plan_part_columns * parts.all.len]query.Type = undefined;
    types[0..plan_head_columns].* = .{ .int2, .int2, .bytea, .bytea, .bytea, .int8, .int8, .int8 };
    for (0..parts.all.len) |index| {
        types[plan_head_columns + index * plan_part_columns ..][0..plan_part_columns].* = .{ .int8, .int8, .bool, .text };
    }
    return types;
}

comptime {
    assert(Plan.column_types.len == plan_head_columns + plan_part_columns * parts.all.len);
}

/// The lock every store takes first: the character's token and its person's tick of
/// `feature`, so neither goes while the statement writes, and nothing is written once
/// either has gone. The character must still be person $`user`'s, and its token must hold
/// every scope in `scope`: a token granted again meanwhile with less, or a character linked to someone
/// else, stores nothing.
fn guard(comptime user: u8, comptime scope: []const u8, comptime feature: []const u8) []const u8 {
    return std.fmt.comptimePrint("WITH ok AS (SELECT t.character_id FROM esi_tokens t JOIN characters c ON c.character_id = t.character_id " ++
        "JOIN user_features f ON f.user_id = c.user_id AND f.feature = {s} WHERE t.character_id = $1 AND c.user_id = ${d} " ++
        "AND t.scopes & {s} = {s} FOR SHARE OF t, f), ", .{ feature, user, scope, scope });
}

fn featureOf(comptime part: Part) []const u8 {
    return std.fmt.comptimePrint("{d}", .{part.feature()});
}

fn scopeOf(comptime part: Part) []const u8 {
    return std.fmt.comptimePrint("{d}", .{part.scope()});
}

/// The esi_reads row for route `number`: ETag $2 and Expires $3 (Unix seconds).
fn vouch(comptime number: u8) []const u8 {
    return std.fmt.comptimePrint("vouched AS (INSERT INTO esi_reads (route, subject, page, etag, expires_at, read_at, refused_at) " ++
        "SELECT {d}, character_id, 0, $2, to_timestamp($3), now(), NULL FROM ok ON CONFLICT (route, subject, page) DO UPDATE SET " ++
        "etag = EXCLUDED.etag, expires_at = EXCLUDED.expires_at, read_at = now(), refused_at = NULL RETURNING subject)", .{number});
}

fn stateUpsert(comptime columns: []const u8, comptime values: []const u8, comptime sets: []const u8) []const u8 {
    return "state AS (INSERT INTO character_state (character_id, " ++ columns ++ ") SELECT character_id, " ++ values ++
        " FROM ok ON CONFLICT (character_id) DO UPDATE SET " ++ sets ++ "), ";
}

const vouched_count = " SELECT subject FROM vouched";

/// Each ID `ids` selects for the guarded character goes into eve_names, due at once, when
/// it isn't there; nothing when the guard found no character. Only stations go there from
/// here: skills, ship types and systems are named by EVE's static data (src/sde/).
fn named(comptime ids: []const u8) []const u8 {
    comptime assert(std.mem.endsWith(u8, ids, " FROM ok"));
    return "named AS (" ++ names.addDue(ids) ++ "), ";
}

/// Skills: total $4, unallocated $5; lists of IDs $6, trained levels $7, active levels
/// $8, points $9.
pub const StoreSkills = query.Statement(
    guard(10, scopeOf(.skills), featureOf(.skills)) ++ stateUpsert("total_sp, unallocated_sp", "$4, $5", "total_sp = EXCLUDED.total_sp, unallocated_sp = EXCLUDED.unallocated_sp") ++
        "kept AS (INSERT INTO character_skills (character_id, skill_id, trained_level, active_level, skill_points) " ++
        "SELECT ok.character_id, s.id, s.trained, s.active, s.points FROM ok, unnest(string_to_array($6, ',')::int8[], " ++
        "string_to_array($7, ',')::int2[], string_to_array($8, ',')::int2[], string_to_array($9, ',')::int8[]) " ++
        "AS s(id, trained, active, points) ON CONFLICT (character_id, skill_id) DO UPDATE SET " ++
        "trained_level = EXCLUDED.trained_level, active_level = EXCLUDED.active_level, skill_points = EXCLUDED.skill_points), " ++
        "dropped AS (DELETE FROM character_skills WHERE character_id IN (SELECT character_id FROM ok) " ++
        "AND skill_id <> ALL (string_to_array($6, ',')::int8[])), " ++
        vouch(@backingInt(Part.skills.routeOf())) ++ vouched_count,
    &.{ .int8, .text, .int8, .int8, .int8, .text, .text, .text, .text, .int8 },
    &.{.int8},
);

/// The queue: lists of positions $4, skill IDs $5, levels $6, start and finish times $7
/// and $8 (Unix seconds, an empty field for none).
pub const StoreQueue = query.Statement(
    guard(9, scopeOf(.skillqueue), featureOf(.skillqueue)) ++ "kept AS (INSERT INTO character_queue (character_id, position, skill_id, level, starts_at, finishes_at) " ++
        "SELECT ok.character_id, q.position, q.id, q.level, to_timestamp(q.starts), to_timestamp(q.finishes) FROM ok, " ++
        "unnest(string_to_array($4, ',')::int2[], string_to_array($5, ',')::int8[], string_to_array($6, ',')::int2[], " ++
        "string_to_array($7, ',', '')::int8[], string_to_array($8, ',', '')::int8[]) AS q(position, id, level, starts, finishes) " ++
        "ON CONFLICT (character_id, position) DO UPDATE SET skill_id = EXCLUDED.skill_id, level = EXCLUDED.level, " ++
        "starts_at = EXCLUDED.starts_at, finishes_at = EXCLUDED.finishes_at), " ++
        "dropped AS (DELETE FROM character_queue WHERE character_id IN (SELECT character_id FROM ok) " ++
        "AND position <> ALL (string_to_array($4, ',')::int2[])), " ++
        vouch(@backingInt(Part.skillqueue.routeOf())) ++ vouched_count,
    &.{ .int8, .text, .int8, .text, .text, .text, .text, .text, .int8 },
    &.{.int8},
);

/// Location: system $4, station $5 and structure $6, each null when not docked there.
pub const StoreLocation = query.Statement(
    guard(7, scopeOf(.location), featureOf(.location)) ++ stateUpsert("system_id, station_id, structure_id", "$4, $5, $6", "system_id = EXCLUDED.system_id, " ++
        "station_id = EXCLUDED.station_id, structure_id = EXCLUDED.structure_id") ++
        named("SELECT $5::int8 FROM ok") ++ vouch(@backingInt(Part.location.routeOf())) ++ vouched_count,
    &.{ .int8, .text, .int8, .int8, .int8, .int8, .int8 },
    &.{.int8},
);

/// Ship: type $4, name $5.
pub const StoreShip = query.Statement(
    guard(6, scopeOf(.ship), featureOf(.ship)) ++ stateUpsert("ship_type_id, ship_name", "$4, $5", "ship_type_id = EXCLUDED.ship_type_id, ship_name = EXCLUDED.ship_name") ++
        vouch(@backingInt(Part.ship.routeOf())) ++ vouched_count,
    &.{ .int8, .text, .int8, .int8, .text, .int8 },
    &.{.int8},
);

/// Wallet: hundredths of ISK $4.
pub const StoreWallet = query.Statement(
    guard(5, scopeOf(.wallet), featureOf(.wallet)) ++ stateUpsert("wallet_cents", "$4", "wallet_cents = EXCLUDED.wallet_cents") ++
        vouch(@backingInt(Part.wallet.routeOf())) ++ vouched_count,
    &.{ .int8, .text, .int8, .int8, .int8 },
    &.{.int8},
);

/// A 304: the part's Expires becomes $3 and its read time now; the rows stay. Character
/// $1, route $2.
pub const Unchanged = query.Statement(
    "UPDATE esi_reads SET expires_at = to_timestamp($3), read_at = now() WHERE route = $2 AND subject = $1 " ++
        "AND page = 0 AND refused_at IS NULL RETURNING subject",
    &.{ .int8, .int2, .int8 },
    &.{.int8},
);

/// Last time in game: the one time kept, $4 (Unix seconds, null when ESI knows none), and
/// the character's next read due in $8 seconds (src/esi/time_in_game.zig: sooner while it
/// is online). Its row is there already (src/esi/online.zig's triggers add it). Session $6
/// to $7 (null when unknown) joins the person's time in game. No ETag is kept, so a read
/// of a character still online gets a whole answer, whose time is now.
pub const StoreOnline = query.Statement(
    guard(5, scopeOf(.online), featureOf(.online)) ++ "seen AS (INSERT INTO character_online (character_id, seen_at, due_at) " ++
        "SELECT character_id, to_timestamp($4), now() + make_interval(secs => $8) FROM ok " ++
        "ON CONFLICT (character_id) DO UPDATE SET seen_at = EXCLUDED.seen_at, due_at = EXCLUDED.due_at), " ++
        time_in_game.mergeSql(5, 6, 7) ++ vouch(@backingInt(Part.online.routeOf())) ++ vouched_count,
    &.{ .int8, .text, .int8, .int8, .int8, .int8, .int8, .int4 },
    &.{.int8},
);

/// A 401 or 403: route $2 of character $1 of person $3, whose scope is $4 and feature $5,
/// is refused from now, until a new grant. What was stored stays.
pub const Refused = query.Statement(
    guard(3, "$4", "$5") ++ "vouched AS (INSERT INTO esi_reads (route, subject, page, etag, expires_at, read_at, refused_at) " ++
        "SELECT $2, character_id, 0, NULL, now(), now(), now() FROM ok ON CONFLICT (route, subject, page) DO UPDATE SET " ++
        "refused_at = now() RETURNING subject)" ++ vouched_count,
    &.{ .int8, .int2, .int8, .int8, .int8 },
    &.{.int8},
);

pub const RowError = token_store.RowError || error{
    /// A plan's row with a field null that can't be, or of the wrong size.
    PlanInvalid,
    /// Scopes outside the ones the app knows.
    ScopesInvalid,
    /// Ticked features outside the ones the app knows.
    FeaturesInvalid,
    /// A stored ETag longer than the client takes.
    EtagInvalid,
};

/// One part's esi_reads row, as planned.
pub const PartRow = struct {
    stored: parts.Stored = .{},
    etag_len: u8 = 0,
    etag: [etag_size_max]u8 = undefined,

    pub fn etagSlice(row: *const PartRow) ?[]const u8 {
        assert(row.etag_len <= etag_size_max);
        assert(row.etag_len == 0 or row.stored.read_at != null);
        return if (row.etag_len == 0) null else row.etag[0..row.etag_len];
    }
};

/// A read job's plan, decoded from `Plan`'s row into fixed buffers.
pub const Planned = struct {
    version: u8 = 0,
    key_id: u8 = 0,
    nonce_len: u8 = 0,
    tag_len: u8 = 0,
    ciphertext_len: u16 = 0,
    nonce: [seal.nonce_length]u8 = undefined,
    tag: [seal.tag_length]u8 = undefined,
    ciphertext: [seal.token_size_max]u8 = undefined,
    stored_at_us: i64 = 0,
    scopes: scopes.Mask = 0,
    /// The features the person ticked.
    ticked: features.Set = 0,
    parts: [parts.all.len]PartRow = @splat(.{}),

    /// The sealed token as `seal.open` takes it.
    pub fn stored(planned: *const Planned) seal.Stored {
        assert(planned.nonce_len <= planned.nonce.len and planned.tag_len <= planned.tag.len);
        assert(planned.ciphertext_len <= planned.ciphertext.len);
        return .{
            .version = planned.version,
            .key_id = planned.key_id,
            .nonce = planned.nonce[0..planned.nonce_len],
            .tag = planned.tag[0..planned.tag_len],
            .ciphertext = planned.ciphertext[0..planned.ciphertext_len],
        };
    }

    /// Wipes the sealed token; nothing else in a plan is secret.
    pub fn wipe(planned: *Planned) void {
        assert(planned.ciphertext_len <= planned.ciphertext.len);
        assert(planned.nonce_len <= planned.nonce.len);
        std.crypto.secureZero(u8, &planned.ciphertext);
        std.crypto.secureZero(u8, &planned.nonce);
        planned.ciphertext_len = 0;
    }
};

/// Decodes `Plan`'s row from its fields into `out`.
pub fn decodePlan(fields: *const [Plan.column_types.len]?[]const u8, out: *Planned) RowError!void {
    const sealed = try token_store.decodeSealed(fields[0..5].*);
    if (sealed.nonce.len > out.nonce.len or sealed.tag.len > out.tag.len) return error.PlanInvalid;
    if (sealed.ciphertext.len > out.ciphertext.len) return error.PlanInvalid;
    out.version = sealed.version;
    out.key_id = sealed.key_id;
    out.nonce_len = @intCast(sealed.nonce.len);
    out.tag_len = @intCast(sealed.tag.len);
    out.ciphertext_len = @intCast(sealed.ciphertext.len);
    @memcpy(out.nonce[0..sealed.nonce.len], sealed.nonce);
    @memcpy(out.tag[0..sealed.tag.len], sealed.tag);
    @memcpy(out.ciphertext[0..sealed.ciphertext.len], sealed.ciphertext);
    out.stored_at_us = try decodeInt(fields[5]);
    const held = try decodeInt(fields[6]);
    if (held <= 0 or @as(u64, @intCast(held)) & ~scopes.known != 0) return error.ScopesInvalid;
    out.scopes = @intCast(held);
    out.ticked = features.setOf(try decodeInt(fields[7])) catch return error.FeaturesInvalid;
    for (&out.parts, 0..) |*row, index| {
        const at = plan_head_columns + plan_part_columns * index;
        try decodePart(fields[at..][0..plan_part_columns], row);
    }
    assert(out.scopes != 0);
    assert(out.ciphertext_len == sealed.ciphertext.len);
}

fn decodeInt(field: ?[]const u8) RowError!i64 {
    const bytes = field orelse return error.PlanInvalid;
    assert(bytes.len <= std.math.maxInt(u32));
    const value = query.decodeInt(i64, bytes) catch return error.PlanInvalid;
    return value;
}

fn decodePart(fields: *const [plan_part_columns]?[]const u8, row: *PartRow) RowError!void {
    row.* = .{};
    // No esi_reads row: every column is null, and the part was never read.
    if (fields[0] == null) {
        if (fields[1] != null or fields[3] != null) return error.PlanInvalid;
        return;
    }
    row.stored.read_at = try decodeInt(fields[0]);
    row.stored.expires_at = try decodeInt(fields[1]);
    row.stored.refused = query.decodeBool(fields[2] orelse return error.PlanInvalid) catch return error.PlanInvalid;
    if (fields[3]) |etag| {
        if (etag.len == 0 or etag.len > etag_size_max) return error.EtagInvalid;
        route.check(.{ .route = .ship, .subject = 1, .token = "t", .etag = etag }) catch return error.EtagInvalid;
        @memcpy(row.etag[0..etag.len], etag);
        row.etag_len = @intCast(etag.len);
    }
    assert(row.stored.read_at != null);
    assert(row.etag_len <= etag_size_max);
}

/// Most bytes of one list parameter: every entry as its longest decimal and a comma.
pub const list_size_max: u32 = parts.skills_max * ("2147483647".len + 1);

comptime {
    // Queue times are the longest entries: up to 7,289,654,399, ten digits too.
    assert(parts.queue_max * ("7289654399".len + 1) <= list_size_max);
}

/// A comma-separated list of decimals, a null as an empty field.
pub const List = struct {
    len: u32 = 0,
    bytes: [list_size_max]u8 = undefined,

    pub fn reset(list: *List) void {
        assert(list.len <= list_size_max);
        list.len = 0;
    }

    pub fn add(list: *List, index: u32, value: ?i64) void {
        assert(list.len <= list_size_max);
        assert(value == null or (value.? >= 0 and value.? <= 9_999_999_999));
        // One entry, a comma and the longest value, takes no more than each skill's room,
        // and the list has that room left: it holds at most `skills_max` entries.
        comptime assert(1 + std.fmt.count("{d}", .{9_999_999_999}) <= list_size_max / parts.skills_max);
        assert(list_size_max - list.len >= list_size_max / parts.skills_max);
        var writer: std.Io.Writer = .fixed(list.bytes[list.len..]);
        if (index > 0) writer.writeByte(',') catch unreachable;
        if (value) |number| writer.print("{d}", .{number}) catch unreachable;
        list.len += @intCast(writer.end);
        assert(list.len <= list_size_max);
    }

    pub fn slice(list: *const List) []const u8 {
        assert(list.len <= list_size_max);
        return list.bytes[0..list.len];
    }
};

pub const Lists = [4]List;

fn userValue(user_id: u64) ?query.Value {
    assert(user_id > 0 and user_id <= std.math.maxInt(i64));
    const value: query.Value = .{ .int8 = @intCast(user_id) };
    assert(value.int8 > 0);
    return value;
}

fn head(character_id: u32, etag: ?[]const u8, expires: i64) [3]?query.Value {
    assert(character_id >= 1 and character_id <= id_max);
    assert(etag == null or etag.?.len <= etag_size_max);
    return .{ .{ .int8 = character_id }, if (etag) |text| .{ .text = text } else null, .{ .int8 = expires } };
}

pub fn skillsParameters(character_id: u32, user_id: u64, etag: ?[]const u8, expires: i64, summary: parts.Skills, list: []const parts.Skill, lists: *Lists) StoreSkills.Parameters {
    assert(list.len == summary.count and list.len <= parts.skills_max);
    for (lists) |*each| each.reset();
    for (list, 0..) |skill, at| {
        const index: u32 = @intCast(at);
        lists[0].add(index, skill.skill_id);
        lists[1].add(index, skill.trained_level);
        lists[2].add(index, skill.active_level);
        lists[3].add(index, skill.points);
    }
    const h = head(character_id, etag, expires);
    return .{ h[0], h[1], h[2], .{ .int8 = summary.total_sp }, .{ .int8 = summary.unallocated_sp }, .{ .text = lists[0].slice() }, .{ .text = lists[1].slice() }, .{ .text = lists[2].slice() }, .{ .text = lists[3].slice() }, userValue(user_id) };
}

pub fn queueParameters(character_id: u32, user_id: u64, etag: ?[]const u8, expires: i64, list: []const parts.QueueEntry, lists: *Lists, times: *List) StoreQueue.Parameters {
    assert(list.len <= parts.queue_max);
    for (lists) |*each| each.reset();
    times.reset();
    for (list, 0..) |entry, at| {
        const index: u32 = @intCast(at);
        assert(entry.position < parts.queue_max);
        lists[0].add(index, entry.position);
        lists[1].add(index, entry.skill_id);
        lists[2].add(index, entry.level);
        lists[3].add(index, entry.start);
        times.add(index, entry.finish);
    }
    const h = head(character_id, etag, expires);
    return .{ h[0], h[1], h[2], .{ .text = lists[0].slice() }, .{ .text = lists[1].slice() }, .{ .text = lists[2].slice() }, .{ .text = lists[3].slice() }, .{ .text = times.slice() }, userValue(user_id) };
}

pub fn locationParameters(character_id: u32, user_id: u64, etag: ?[]const u8, expires: i64, location: parts.Location) StoreLocation.Parameters {
    assert(location.system_id >= 1);
    const h = head(character_id, etag, expires);
    return .{
        h[0],                            h[1],                                                                     h[2],
        .{ .int8 = location.system_id }, if (location.station_id == 0) null else .{ .int8 = location.station_id }, if (location.structure_id == 0) null else .{ .int8 = @intCast(location.structure_id) },
        userValue(user_id),
    };
}

pub fn shipParameters(character_id: u32, user_id: u64, etag: ?[]const u8, expires: i64, ship: *const parts.Ship) StoreShip.Parameters {
    assert(ship.type_id >= 1);
    const h = head(character_id, etag, expires);
    return .{ h[0], h[1], h[2], .{ .int8 = ship.type_id }, .{ .text = ship.nameSlice() }, userValue(user_id) };
}

pub fn walletParameters(character_id: u32, user_id: u64, etag: ?[]const u8, expires: i64, cents: i64) StoreWallet.Parameters {
    const h = head(character_id, etag, expires);
    assert((h[1] == null) == (etag == null));
    return .{ h[0], h[1], h[2], .{ .int8 = cents }, userValue(user_id) };
}

pub fn onlineParameters(character_id: u32, user_id: u64, expires: i64, seen: ?i64, session: ?time_in_game.Session, due_s: u32) StoreOnline.Parameters {
    assert(seen == null or seen.? >= 0);
    assert(due_s == time_in_game.online_due_s or due_s == time_in_game.offline_due_s);
    assert(session == null or session.?.start <= session.?.end);
    const h = head(character_id, null, expires);
    const start: ?query.Value = if (session) |span| .{ .int8 = span.start } else null;
    const end: ?query.Value = if (session) |span| .{ .int8 = span.end } else null;
    return .{ h[0], h[1], h[2], if (seen) |time| .{ .int8 = time } else null, userValue(user_id), start, end, .{ .int4 = @intCast(due_s) } };
}

pub fn unchangedParameters(character_id: u32, part: Part, expires: i64) Unchanged.Parameters {
    assert(character_id >= 1 and character_id <= id_max);
    const number: i16 = @backingInt(part.routeOf());
    assert(partRoute(number));
    return .{ .{ .int8 = character_id }, .{ .int2 = number }, .{ .int8 = expires } };
}

pub fn refusedParameters(character_id: u32, user_id: u64, part: Part) Refused.Parameters {
    assert(character_id >= 1 and character_id <= id_max);
    const number: i16 = @backingInt(part.routeOf());
    assert(partRoute(number));
    return .{ .{ .int8 = character_id }, .{ .int2 = number }, userValue(user_id), .{ .int8 = @intCast(part.scope()) }, .{ .int8 = part.feature() } };
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn contains(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

test "character store: the migration bounds each column and deletes on every way out" {
    try testing.expect(contains(schema_sql, "ship_name text CHECK (octet_length(ship_name) <= 256)"));
    try testing.expect(contains(schema_sql, "position int2 NOT NULL CHECK (position BETWEEN 0 AND 255)"));
    try testing.expect(contains(schema_sql, "route BETWEEN 1 AND 5 AND subject = ANY (ids)"));
    try testing.expect(contains(schema_sql, "AFTER DELETE ON esi_tokens"));
    try testing.expect(contains(schema_sql, "AFTER DELETE ON characters"));
    try testing.expect(contains(schema_sql, "AFTER DELETE ON user_features"));
    try testing.expect(contains(schema_sql, "IF OLD.feature = 1 THEN"));
    try testing.expect(contains(schema_sql, "AFTER UPDATE OF scopes ON esi_tokens"));
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, schema_sql, "ON DELETE CASCADE"));
}

test "character store: each store locks its guard and vouches in the same statement" {
    inline for (.{ StoreSkills, StoreQueue, StoreLocation, StoreShip, StoreWallet, StoreOnline, Refused }) |Statement| {
        try testing.expect(std.mem.startsWith(u8, Statement.text, "WITH ok AS (SELECT t.character_id FROM esi_tokens t"));
        try testing.expect(contains(Statement.text, "FOR SHARE OF t, f"));
        try testing.expect(contains(Statement.text, "AND c.user_id = $"));
        try testing.expect(contains(Statement.text, "INSERT INTO esi_reads"));
    }
    try testing.expect(contains(StoreSkills.text, "SELECT 1, character_id, 0, $2"));
    try testing.expect(contains(StoreSkills.text, "AND c.user_id = $10 AND t.scopes & 1 = 1"));
    try testing.expect(contains(StoreWallet.text, "AND c.user_id = $5 AND t.scopes & 16 = 16"));
    try testing.expect(contains(Refused.text, "f.feature = $5 WHERE t.character_id = $1 AND c.user_id = $3 AND t.scopes & $4 = $4"));
    try testing.expect(contains(StoreWallet.text, "f.feature = 1 WHERE"));
    try testing.expect(contains(StoreOnline.text, "f.feature = 2 WHERE t.character_id = $1 AND c.user_id = $5 AND t.scopes & 32 = 32"));
    try testing.expect(contains(StoreOnline.text, "SELECT 8, character_id, 0, $2"));
    try testing.expect(contains(StoreOnline.text, "ON CONFLICT (character_id) DO UPDATE SET seen_at = EXCLUDED.seen_at"));
    try testing.expect(contains(StoreWallet.text, "SELECT 5, character_id, 0, $2"));
    try testing.expect(contains(StoreSkills.text, "skill_id <> ALL (string_to_array($6, ',')::int8[])"));
    try testing.expect(contains(StoreQueue.text, "position <> ALL (string_to_array($4, ',')::int2[])"));
    try testing.expect(contains(Plan.text, "LEFT JOIN esi_reads r4 ON r4.route = 5 AND r4.subject = c.character_id"));
    try testing.expect(contains(Plan.text, "t.scopes, ((SELECT coalesce(bit_or(1::int8 << f.feature), 0) FROM user_features f WHERE f.user_id = c.user_id)"));
    try testing.expect(contains(Plan.text, "LEFT JOIN esi_reads r5 ON r5.route = 26 AND r5.subject = c.character_id"));
    try testing.expect(contains(Plan.text, "LEFT JOIN esi_reads r7 ON r7.route = 8 AND r7.subject = c.character_id"));
    // The fleet's bit stays only while an ask of the character waits, within its wait.
    try testing.expect(contains(Plan.text, "c.user_id) & ~(1::int8 << 9) | CASE WHEN EXISTS (SELECT 1 FROM fleet_asks fa WHERE fa.character_id = c.character_id " ++
        "AND fa.user_id = c.user_id AND fa.outcome IS NULL AND fa.asked_at > now() - interval '120 seconds') THEN 1::int8 << 9 ELSE 0 END)"));
    try testing.expect(contains(Unchanged.text, "refused_at IS NULL"));
}

test "character store: only a stored station goes into eve_names, and only the guarded character's" {
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, StoreLocation.text, "INSERT INTO eve_names (id, due_at)"));
    try testing.expect(contains(StoreLocation.text, "SELECT $5::int8 FROM ok) AS d(id)"));
    try testing.expect(!contains(StoreLocation.text, "$4::int8 FROM ok"));
    try testing.expect(!contains(StoreLocation.text, "$6::int8 FROM ok"));
    // Skills, ship types and systems are named by the static data.
    inline for (.{ StoreSkills, StoreQueue, StoreShip, StoreWallet, StoreOnline, Refused, Unchanged }) |Statement| {
        try testing.expect(!contains(Statement.text, "eve_names"));
    }
}

test "character store: last time in game stores its time, or null when ESI knows none" {
    const known = onlineParameters(9, 4, 30, 1_797_940_800, .{ .start = 1_797_930_000, .end = 1_797_940_800 }, 1800);
    try testing.expectEqual(@as(i64, 1_797_940_800), known[3].?.int8);
    try testing.expectEqual(@as(i64, 4), known[4].?.int8);
    try testing.expectEqual(@as(?query.Value, null), known[1]);
    try testing.expectEqual(@as(i64, 1_797_930_000), known[5].?.int8);
    try testing.expectEqual(@as(i64, 1_797_940_800), known[6].?.int8);
    try testing.expectEqual(@as(i32, 1800), known[7].?.int4);
    const unknown = onlineParameters(9, 4, 30, null, null, 3600);
    try testing.expectEqual(@as(?query.Value, null), unknown[3]);
    try testing.expectEqual(@as(?query.Value, null), unknown[5]);
    try testing.expectEqual(@as(i32, 3600), unknown[7].?.int4);
    try testing.expect(contains(StoreOnline.text, "played AS (INSERT INTO user_time_in_game"));
    try testing.expect(contains(StoreOnline.text, "due_at = EXCLUDED.due_at"));
    const refused = refusedParameters(9, 4, .online);
    try testing.expectEqual(@as(i16, 8), refused[1].?.int2);
    try testing.expectEqual(@as(i64, 32), refused[3].?.int8);
    try testing.expectEqual(@as(i64, 2), refused[4].?.int8);
    try testing.expectEqual(@as(i64, 1), refusedParameters(9, 4, .wallet)[4].?.int8);
}

test "character store: lists write nulls as empty fields" {
    var list: List = .{};
    list.add(0, 5);
    list.add(1, null);
    list.add(2, 7_289_654_399);
    try testing.expectEqualStrings("5,,7289654399", list.slice());
    list.reset();
    try testing.expectEqualStrings("", list.slice());
    const static = struct {
        var lists: Lists = @splat(.{});
        var times: List = .{};
    };
    const queue = [_]parts.QueueEntry{
        .{ .position = 0, .skill_id = 3300, .level = 4, .start = 10, .finish = 20 },
        .{ .position = 1, .skill_id = 3301, .level = 1, .start = null, .finish = null },
    };
    const parameters = queueParameters(9, 4, null, 30, &queue, &static.lists, &static.times);
    try testing.expectEqual(@as(?query.Value, null), parameters[1]);
    try testing.expectEqualStrings("0,1", parameters[3].?.text);
    try testing.expectEqualStrings("10,", parameters[6].?.text);
    try testing.expectEqualStrings("20,", parameters[7].?.text);
}

fn planFields(storage: *[Plan.column_types.len][8]u8, fields: *[Plan.column_types.len]?[]const u8) void {
    for (fields) |*field| field.* = null;
    fields[0] = &[_]u8{ 0, 1 };
    fields[1] = &[_]u8{ 0, 3 };
    fields[2] = &@as([seal.nonce_length]u8, @splat(7));
    fields[3] = &@as([seal.tag_length]u8, @splat(8));
    fields[4] = "sealed";
    std.mem.writeInt(i64, &storage[5], 1234, .big);
    fields[5] = &storage[5];
    std.mem.writeInt(i64, &storage[6], @intCast(scopes.known), .big);
    fields[6] = &storage[6];
    std.mem.writeInt(i64, &storage[7], 0b110, .big);
    fields[7] = &storage[7];
}

test "character store: a plan decodes, and each bad field is named" {
    const static = struct {
        var storage: [Plan.column_types.len][8]u8 = undefined;
        var fields: [Plan.column_types.len]?[]const u8 = undefined;
        var planned: Planned = .{};
    };
    planFields(&static.storage, &static.fields);
    // The wallet's row: read, with an ETag.
    std.mem.writeInt(i64, &static.storage[24], 100, .big);
    std.mem.writeInt(i64, &static.storage[25], 160, .big);
    static.fields[24] = &static.storage[24];
    static.fields[25] = &static.storage[25];
    static.fields[26] = "\x00";
    static.fields[27] = "\"abc\"";
    try decodePlan(&static.fields, &static.planned);
    try testing.expectEqual(@as(i64, 1234), static.planned.stored_at_us);
    try testing.expectEqual(@as(features.Set, 0b110), static.planned.ticked);
    try testing.expectEqualStrings("sealed", static.planned.stored().ciphertext);
    try testing.expectEqual(@as(?i64, null), static.planned.parts[0].stored.read_at);
    try testing.expectEqual(@as(?[]const u8, null), static.planned.parts[0].etagSlice());
    try testing.expectEqual(@as(?i64, 100), static.planned.parts[4].stored.read_at);
    try testing.expectEqualStrings("\"abc\"", static.planned.parts[4].etagSlice().?);
    static.planned.wipe();
    try testing.expectEqual(@as(u16, 0), static.planned.ciphertext_len);

    static.fields[27] = "\"a b\"";
    try testing.expectError(error.EtagInvalid, decodePlan(&static.fields, &static.planned));
    static.fields[27] = null;
    static.fields[26] = null;
    try testing.expectError(error.PlanInvalid, decodePlan(&static.fields, &static.planned));
    static.fields[26] = "\x00";
    std.mem.writeInt(i64, &static.storage[6], 1 << 40, .big);
    try testing.expectError(error.ScopesInvalid, decodePlan(&static.fields, &static.planned));
    std.mem.writeInt(i64, &static.storage[6], 0, .big);
    try testing.expectError(error.ScopesInvalid, decodePlan(&static.fields, &static.planned));
    std.mem.writeInt(i64, &static.storage[6], 1, .big);
    static.fields[7] = null;
    try testing.expectError(error.PlanInvalid, decodePlan(&static.fields, &static.planned));
    // A feature the app doesn't know, or bit 0, which no feature uses.
    static.fields[7] = &static.storage[7];
    std.mem.writeInt(i64, &static.storage[7], 1 << 10, .big);
    try testing.expectError(error.FeaturesInvalid, decodePlan(&static.fields, &static.planned));
    std.mem.writeInt(i64, &static.storage[7], 1, .big);
    try testing.expectError(error.FeaturesInvalid, decodePlan(&static.fields, &static.planned));
    std.mem.writeInt(i64, &static.storage[7], 0b10, .big);
    static.fields[1] = null;
    try testing.expectError(error.RowInvalid, decodePlan(&static.fields, &static.planned));
}
