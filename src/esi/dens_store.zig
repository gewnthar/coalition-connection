//! What a character's mercenary dens keep in Postgres (roadmap core 77): migration 33's
//! tables, and the statements by which one read stores them, step by step.
//!
//! Job:
//!   `character_dens` holds each den as ESI last listed it (ID and planet) and, once read,
//!   its detail: type, state, skyhook, infomorphs, both evolution amounts and levels, and
//!   when a reinforcement ends. `character_den_operations` holds each operation the dens
//!   offer (UUID and den) and, once read, its dungeon, expiry and state.
//!   `character_den_reads` notes when the list was last read whole, when the last read
//!   ended whole, and how the last one that didn't failed.
//!
//!   Every statement first locks the character's token and its person's tick of
//!   Mercenary dens, and writes nothing once either is gone, as src/esi/industry_jobs_store.zig
//!   does; each returns a row only while both are there. A list stored upserts what came and
//!   deletes what didn't, so only a whole list read ever drops a den. `DueDens` names at most
//!   `dens_details_max` dens whose detail is unread or an hour old, oldest first; `DueOperations`
//!   every operation whose detail is unread, or whose state may still change and was read
//!   past ESI's cache. `Switch` marks the read whole and vouches for it in esi_reads; `Stop`
//!   notes a failure and still moves the read's time, so the part waits its gap.
//!
//!   esi_reads has no link to characters, so triggers forget all of it whenever the
//!   character, its token or its person's tick goes; a new grant clears the refused mark.
//!
//! Inputs:
//!   Parsed dens and operations (src/esi/dens.zig).
//!
//! Outputs:
//!   Statement texts and their parameters; decoded rows.
//!
//! Limits (src/constants.zig): dens_max, den_operations_max, dens_details_max,
//! dens_list_gap_s.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const scopes = @import("../sso/scopes.zig");
const features = @import("../users/features.zig");
const route = @import("route.zig");
const parts = @import("character_parts.zig");
const dens = @import("dens.zig");
const inventory_store = @import("inventory_store.zig");

pub const part: parts.Part = .dens;
pub const feature_id: u8 = part.feature();
/// The route whose esi_reads row vouches for a whole read: the operations' list.
pub const route_number: u8 = @backingInt(part.routeOf());
pub const scope_mask: scopes.Mask = part.scope();
pub const dens_max = dens.dens_max;
pub const operations_max = dens.operations_max;
pub const details_max = constants.dens_details_max;
pub const uuid_size = dens.uuid_size;
/// A den's detail is due again this long after it was read: ESI's hour, less a round, so
/// the round that comes at the hour finds it due.
pub const detail_gap_s: u32 = constants.dens_list_gap_s - constants.dens_read_gap_s / 2;
/// An operation's detail that may still change is due again after ESI's 5 minutes, less a
/// minute.
pub const operation_gap_s: u32 = 240;
pub const RowError = inventory_store.RowError;

comptime {
    assert((features.byId(feature_id) catch unreachable).scopes == scope_mask);
    // The routes esi_reads took before, and this one.
    assert(route_number == 24 and @backingInt(route.Route.industry_jobs) == 21);
    assert(details_max >= 1 and details_max <= dens_max);
    assert(detail_gap_s > constants.dens_read_gap_s and operation_gap_s < constants.dens_read_gap_s);
}

/// How a read that didn't end whole failed, as stored.
pub const Failure = enum(u8) {
    /// More dens or operations than the limits allow.
    too_many = 1,
    /// An answer failed or couldn't be read.
    failed = 2,
};

const terminal_states = std.fmt.comptimePrint("{d}, {d}, {d}", .{
    @backingInt(dens.OperationState.completed),
    @backingInt(dens.OperationState.expired),
    @backingInt(dens.OperationState.removed),
});

/// Migration 33's tables, with the triggers that forget them.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE esi_reads DROP CONSTRAINT esi_reads_route_check,
    \\    ADD CONSTRAINT esi_reads_route_check CHECK (route BETWEEN 0 AND 6 OR route IN (8, 9, 15, 17, 18, 19, 21, {[route]d}));
    \\CREATE TABLE character_den_reads (
    \\    character_id int8 PRIMARY KEY REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    listed_at timestamptz,
    \\    read_at timestamptz,
    \\    failure int2 CHECK (failure BETWEEN 1 AND 2),
    \\    failed_at timestamptz
    \\);
    \\CREATE TABLE character_dens (
    \\    character_id int8 NOT NULL REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    den_id int8 NOT NULL CHECK (den_id BETWEEN 1 AND {[item]d}),
    \\    planet_id int8 NOT NULL CHECK (planet_id BETWEEN 1 AND {[id]d}),
    \\    detail_at timestamptz,
    \\    type_id int8 CHECK (type_id BETWEEN 1 AND {[id]d}),
    \\    state int2 CHECK (state BETWEEN 0 AND {[state]d}),
    \\    skyhook_id int8 CHECK (skyhook_id BETWEEN 1 AND {[item]d}),
    \\    skyhook_corporation_id int8 CHECK (skyhook_corporation_id BETWEEN 1 AND {[id]d}),
    \\    skyhook_planet_id int8 CHECK (skyhook_planet_id BETWEEN 1 AND {[id]d}),
    \\    infomorphs int8 CHECK (infomorphs BETWEEN 0 AND {[amount]d}),
    \\    anarchy int8 CHECK (anarchy BETWEEN 0 AND {[amount]d}),
    \\    anarchy_level int2 CHECK (anarchy_level BETWEEN 0 AND {[level]d}),
    \\    development int8 CHECK (development BETWEEN 0 AND {[amount]d}),
    \\    development_level int2 CHECK (development_level BETWEEN 0 AND {[level]d}),
    \\    reinforced_until timestamptz,
    \\    PRIMARY KEY (character_id, den_id)
    \\);
    \\CREATE TABLE character_den_operations (
    \\    character_id int8 NOT NULL REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    operation_id uuid NOT NULL,
    \\    den_id int8 NOT NULL CHECK (den_id BETWEEN 1 AND {[item]d}),
    \\    detail_at timestamptz,
    \\    dungeon_type_id int8 CHECK (dungeon_type_id BETWEEN 1 AND {[id]d}),
    \\    expires_at timestamptz,
    \\    state int2 CHECK (state BETWEEN 0 AND {[operation]d}),
    \\    PRIMARY KEY (character_id, operation_id)
    \\);
    \\CREATE FUNCTION dens_forget(ids int8[]) RETURNS void LANGUAGE sql AS $forget$
    \\    DELETE FROM character_den_operations WHERE character_id = ANY (ids);
    \\    DELETE FROM character_dens WHERE character_id = ANY (ids);
    \\    DELETE FROM character_den_reads WHERE character_id = ANY (ids);
    \\    DELETE FROM esi_reads WHERE route = {[route]d} AND subject = ANY (ids);
    \\$forget$;
    \\CREATE FUNCTION dens_gone() RETURNS trigger LANGUAGE plpgsql AS $gone$
    \\BEGIN
    \\    PERFORM dens_forget(ARRAY[OLD.character_id]);
    \\    RETURN NULL;
    \\END
    \\$gone$;
    \\CREATE TRIGGER dens_token_gone AFTER DELETE ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION dens_gone();
    \\CREATE TRIGGER dens_character_gone AFTER DELETE ON characters
    \\    FOR EACH ROW EXECUTE FUNCTION dens_gone();
    \\CREATE FUNCTION dens_unticked() RETURNS trigger LANGUAGE plpgsql AS $unticked$
    \\BEGIN
    \\    IF OLD.feature = {[feature]d} THEN
    \\        PERFORM dens_forget(ARRAY(SELECT character_id FROM characters WHERE user_id = OLD.user_id));
    \\    END IF;
    \\    RETURN NULL;
    \\END
    \\$unticked$;
    \\CREATE TRIGGER dens_tick_gone AFTER DELETE ON user_features
    \\    FOR EACH ROW EXECUTE FUNCTION dens_unticked();
    \\CREATE FUNCTION dens_granted() RETURNS trigger LANGUAGE plpgsql AS $granted$
    \\BEGIN
    \\    UPDATE esi_reads SET refused_at = NULL WHERE route = {[route]d} AND subject = NEW.character_id
    \\        AND refused_at IS NOT NULL;
    \\    RETURN NULL;
    \\END
    \\$granted$;
    \\CREATE TRIGGER dens_regranted AFTER UPDATE OF scopes ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION dens_granted()
, .{
    .route = route_number,
    .item = route.item_id_max,
    .id = route.id_max,
    .state = std.enums.values(dens.State).len - 1,
    .level = std.enums.values(dens.Level).len - 1,
    .operation = std.enums.values(dens.OperationState).len - 1,
    .amount = dens.amount_max,
    .feature = feature_id,
});

/// The lock every statement takes first: the character's token and its person's tick,
/// while character $1 is person $2's and its token holds both scopes.
const guard = std.fmt.comptimePrint("WITH ok AS (SELECT t.character_id FROM esi_tokens t JOIN characters c ON c.character_id = t.character_id " ++
    "JOIN user_features f ON f.user_id = c.user_id AND f.feature = {d} WHERE t.character_id = $1 AND c.user_id = $2 " ++
    "AND t.scopes & {d} = {d} FOR SHARE OF t, f)", .{ feature_id, scope_mask, scope_mask });

/// Whether the dens' list is due: never read whole, or read whole an hour ago, less a round.
pub const Begin = query.Statement(
    guard ++ std.fmt.comptimePrint(" SELECT ok.character_id, coalesce((SELECT r.listed_at > now() - interval '{d} seconds' " ++
        "FROM character_den_reads r WHERE r.character_id = ok.character_id), false) = false FROM ok", .{detail_gap_s}),
    &.{ .int8, .int8 },
    &.{ .int8, .bool },
);

/// A whole list of dens: IDs $3 and planets $4, comma-separated. Dens not listed go.
pub const StoreList = query.Statement(
    guard ++ ", kept AS (INSERT INTO character_dens (character_id, den_id, planet_id) SELECT ok.character_id, d.id, d.planet " ++
        "FROM ok, unnest(string_to_array($3, ',')::int8[], string_to_array($4, ',')::int8[]) AS d(id, planet) " ++
        "ON CONFLICT (character_id, den_id) DO UPDATE SET planet_id = EXCLUDED.planet_id), " ++
        "dropped AS (DELETE FROM character_dens WHERE character_id IN (SELECT character_id FROM ok) " ++
        "AND den_id <> ALL (string_to_array($3, ',')::int8[])), " ++
        "noted AS (INSERT INTO character_den_reads (character_id, listed_at) SELECT character_id, now() FROM ok " ++
        "ON CONFLICT (character_id) DO UPDATE SET listed_at = now() RETURNING character_id) SELECT character_id FROM noted",
    &.{ .int8, .int8, .text, .text },
    &.{.int8},
);

/// The dens whose detail is due, oldest first, at most `details_max`, comma-separated.
pub const DueDens = query.Statement(
    guard ++ std.fmt.comptimePrint(" SELECT ok.character_id, array_to_string(ARRAY(SELECT d.den_id FROM character_dens d " ++
        "WHERE d.character_id = ok.character_id AND (d.detail_at IS NULL OR d.detail_at <= now() - interval '{[gap]d} seconds') " ++
        "ORDER BY d.detail_at NULLS FIRST, d.den_id LIMIT {[max]d}), ',') FROM ok", .{ .gap = detail_gap_s, .max = details_max }),
    &.{ .int8, .int8 },
    &.{ .int8, .text },
);

/// Den $3's detail: type $4, state $5, skyhook $6 of corporation $7 on planet $8,
/// infomorphs $9, anarchy $10 at level $11, development $12 at level $13, and the end of
/// its reinforcement $14 (Unix seconds, null for none).
pub const StoreDen = query.Statement(
    guard ++ ", kept AS (UPDATE character_dens d SET detail_at = now(), type_id = $4, state = $5, skyhook_id = $6, " ++
        "skyhook_corporation_id = $7, skyhook_planet_id = $8, infomorphs = $9, anarchy = $10, anarchy_level = $11, " ++
        "development = $12, development_level = $13, reinforced_until = to_timestamp($14) FROM ok " ++
        "WHERE d.character_id = ok.character_id AND d.den_id = $3) SELECT character_id FROM ok",
    &.{ .int8, .int8, .int8, .int8, .int2, .int8, .int8, .int8, .int8, .int8, .int2, .int8, .int2, .int8 },
    &.{.int8},
);

/// A whole list of operations: UUIDs $3 and dens $4, comma-separated. Operations not
/// listed go.
pub const StoreOperations = query.Statement(
    guard ++ ", kept AS (INSERT INTO character_den_operations (character_id, operation_id, den_id) SELECT ok.character_id, o.id, o.den " ++
        "FROM ok, unnest(string_to_array($3, ',')::uuid[], string_to_array($4, ',')::int8[]) AS o(id, den) " ++
        "ON CONFLICT (character_id, operation_id) DO UPDATE SET den_id = EXCLUDED.den_id), " ++
        "dropped AS (DELETE FROM character_den_operations WHERE character_id IN (SELECT character_id FROM ok) " ++
        "AND operation_id <> ALL (string_to_array($3, ',')::uuid[])) SELECT character_id FROM ok",
    &.{ .int8, .int8, .text, .text },
    &.{.int8},
);

/// The operations whose detail is due, comma-separated: unread, or read past ESI's cache
/// while their state may still change.
pub const DueOperations = query.Statement(
    guard ++ std.fmt.comptimePrint(" SELECT ok.character_id, array_to_string(ARRAY(SELECT o.operation_id::text FROM character_den_operations o " ++
        "WHERE o.character_id = ok.character_id AND (o.detail_at IS NULL OR (o.state NOT IN ({[terminal]s}) " ++
        "AND o.detail_at <= now() - interval '{[gap]d} seconds')) ORDER BY o.detail_at NULLS FIRST, o.operation_id LIMIT {[max]d}), ',') FROM ok", .{
        .terminal = terminal_states,
        .gap = operation_gap_s,
        .max = operations_max,
    }),
    &.{ .int8, .int8 },
    &.{ .int8, .text },
);

/// Operation $3's detail: dungeon $4, expiry $5 (Unix seconds) and state $6.
pub const StoreOperation = query.Statement(
    guard ++ ", kept AS (UPDATE character_den_operations o SET detail_at = now(), dungeon_type_id = $4, expires_at = to_timestamp($5), " ++
        "state = $6 FROM ok WHERE o.character_id = ok.character_id AND o.operation_id = $3::uuid) SELECT character_id FROM ok",
    &.{ .int8, .int8, .text, .int8, .int8, .int2 },
    &.{.int8},
);

/// The esi_reads row the part's plan reads, read now with Expires $3 (Unix seconds).
const vouch = std.fmt.comptimePrint("vouched AS (INSERT INTO esi_reads (route, subject, page, etag, expires_at, read_at, refused_at) " ++
    "SELECT {d}, character_id, 0, NULL, to_timestamp($3), now(), NULL FROM ok ON CONFLICT (route, subject, page) DO UPDATE SET " ++
    "etag = NULL, expires_at = EXCLUDED.expires_at, read_at = now(), refused_at = NULL RETURNING subject) SELECT subject FROM vouched", .{route_number});

/// The read ended whole, with Expires $3.
pub const Switch = query.Statement(
    guard ++ ", noted AS (INSERT INTO character_den_reads (character_id, read_at) SELECT character_id, now() FROM ok " ++
        "ON CONFLICT (character_id) DO UPDATE SET read_at = now(), failure = NULL, failed_at = NULL), " ++ vouch,
    &.{ .int8, .int8, .int8 },
    &.{.int8},
);

/// The read stopped with failure $4, with Expires $3: what it stored stays.
pub const Stop = query.Statement(
    guard ++ ", noted AS (INSERT INTO character_den_reads (character_id, failure, failed_at) SELECT character_id, $4, now() FROM ok " ++
        "ON CONFLICT (character_id) DO UPDATE SET failure = EXCLUDED.failure, failed_at = now()), " ++ vouch,
    &.{ .int8, .int8, .int8, .int2 },
    &.{.int8},
);

fn head(character_id: u32, user_id: u64) [2]?query.Value {
    assert(character_id >= 1 and character_id <= route.id_max);
    assert(user_id >= 1 and user_id <= std.math.maxInt(i64));
    return .{ .{ .int8 = character_id }, .{ .int8 = @intCast(user_id) } };
}

/// The parameters of a statement that takes only the character and its person.
pub fn headParameters(character_id: u32, user_id: u64) [2]?query.Value {
    return head(character_id, user_id);
}

/// Bytes of one list: every den as its longest decimal and a comma, or every operation
/// as its UUID and a comma.
const list_size_max: u32 = @max(@as(u32, dens_max) * (19 + 1), @as(u32, operations_max) * (uuid_size + 1));

/// The two lists one store writes.
pub const Texts = struct {
    lens: [2]u32 = @splat(0),
    bytes: [2][list_size_max]u8 = undefined,

    fn add(texts: *Texts, list: u8, index: u32, value: []const u8) void {
        assert(list < texts.lens.len and texts.lens[list] <= list_size_max);
        assert(value.len >= 1 and value.len <= uuid_size);
        var writer: std.Io.Writer = .fixed(texts.bytes[list][texts.lens[list]..]);
        if (index > 0) writer.writeByte(',') catch unreachable;
        writer.writeAll(value) catch unreachable;
        texts.lens[list] += @intCast(writer.end);
        assert(texts.lens[list] <= list_size_max);
    }

    fn number(texts: *Texts, list: u8, index: u32, value: u64) void {
        assert(value >= 1 and value <= route.item_id_max);
        var digits: [20]u8 = undefined;
        const text = std.fmt.bufPrint(&digits, "{d}", .{value}) catch unreachable;
        assert(text.len >= 1);
        texts.add(list, index, text);
    }

    fn slice(texts: *const Texts, list: u8) []const u8 {
        assert(list < texts.lens.len);
        assert(texts.lens[list] <= list_size_max);
        return texts.bytes[list][0..texts.lens[list]];
    }
};

pub fn listParameters(character_id: u32, user_id: u64, list: []const dens.Listed, texts: *Texts) StoreList.Parameters {
    assert(list.len <= dens_max);
    texts.lens = @splat(0);
    for (list, 0..) |den, at| {
        texts.number(0, @intCast(at), den.id);
        texts.number(1, @intCast(at), den.planet_id);
    }
    const first = head(character_id, user_id);
    assert(texts.lens[0] >= list.len);
    return .{ first[0], first[1], .{ .text = texts.slice(0) }, .{ .text = texts.slice(1) } };
}

pub fn denParameters(character_id: u32, user_id: u64, den_id: u64, den: *const dens.Den) StoreDen.Parameters {
    assert(den_id >= 1 and den_id <= route.item_id_max);
    assert(den.type_id >= 1 and den.skyhook_id >= 1);
    const first = head(character_id, user_id);
    return .{
        first[0],                                        first[1],
        .{ .int8 = @intCast(den_id) },                   .{ .int8 = den.type_id },
        .{ .int2 = @backingInt(den.state) },             .{ .int8 = @intCast(den.skyhook_id) },
        .{ .int8 = den.skyhook_corporation_id },         .{ .int8 = den.skyhook_planet_id },
        .{ .int8 = den.infomorphs },                     .{ .int8 = den.anarchy },
        .{ .int2 = @backingInt(den.anarchy_level) },     .{ .int8 = den.development },
        .{ .int2 = @backingInt(den.development_level) }, if (den.reinforced_until) |end| .{ .int8 = end } else null,
    };
}

pub fn operationsParameters(character_id: u32, user_id: u64, list: []const dens.OperationListed, texts: *Texts) StoreOperations.Parameters {
    assert(list.len <= operations_max);
    texts.lens = @splat(0);
    for (list, 0..) |*operation, at| {
        assert(route.uuidValid(&operation.id));
        texts.add(0, @intCast(at), &operation.id);
        texts.number(1, @intCast(at), operation.den_id);
    }
    const first = head(character_id, user_id);
    return .{ first[0], first[1], .{ .text = texts.slice(0) }, .{ .text = texts.slice(1) } };
}

pub fn operationParameters(character_id: u32, user_id: u64, id: *const [uuid_size]u8, operation: *const dens.Operation) StoreOperation.Parameters {
    assert(route.uuidValid(id));
    assert(operation.dungeon_type_id >= 1);
    const first = head(character_id, user_id);
    return .{ first[0], first[1], .{ .text = id }, .{ .int8 = operation.dungeon_type_id }, .{ .int8 = operation.expires }, .{ .int2 = @backingInt(operation.state) } };
}

pub fn switchParameters(character_id: u32, user_id: u64, expires: i64) Switch.Parameters {
    assert(expires >= 0);
    const first = head(character_id, user_id);
    return .{ first[0], first[1], .{ .int8 = expires } };
}

pub fn stopParameters(character_id: u32, user_id: u64, expires: i64, failure: Failure) Stop.Parameters {
    assert(expires >= 0);
    const first = head(character_id, user_id);
    return .{ first[0], first[1], .{ .int8 = expires }, .{ .int2 = @backingInt(failure) } };
}

/// `Begin`'s row: whether the dens' list is due.
pub fn decodeBegin(character_field: ?[]const u8, due_field: ?[]const u8) RowError!bool {
    _ = try inventory_store.decodePositive(character_field);
    const bytes = due_field orelse return error.RowInvalid;
    if (bytes.len != 1 or bytes[0] > 1) return error.RowInvalid;
    assert(bytes[0] <= 1);
    return bytes[0] == 1;
}

/// Dens a `DueDens` row names.
pub const DueDenList = struct {
    count: u8 = 0,
    ids: [details_max]u64 = undefined,
};

/// `DueDens`' row: the dens' IDs, comma-separated, each once, at most `details_max`.
pub fn decodeDueDens(character_field: ?[]const u8, list_field: ?[]const u8, out: *DueDenList) RowError!void {
    _ = try inventory_store.decodePositive(character_field);
    const list = list_field orelse return error.RowInvalid;
    out.count = 0;
    if (list.len == 0) return;
    var items = std.mem.splitScalar(u8, list, ',');
    var taken: u32 = 0;
    while (items.next()) |item| : (taken += 1) {
        if (taken == details_max) return error.RowInvalid;
        const id = std.fmt.parseInt(u64, item, 10) catch return error.RowInvalid;
        if (id == 0 or id > route.item_id_max) return error.RowInvalid;
        out.ids[taken] = id;
    }
    out.count = @intCast(taken);
    assert(out.count >= 1);
    assert(out.count <= details_max);
}

/// Operations a `DueOperations` row names.
pub const DueOperationList = struct {
    count: u8 = 0,
    ids: [operations_max][uuid_size]u8 = undefined,
};

/// `DueOperations`' row: the operations' UUIDs, comma-separated, at most `operations_max`.
pub fn decodeDueOperations(character_field: ?[]const u8, list_field: ?[]const u8, out: *DueOperationList) RowError!void {
    _ = try inventory_store.decodePositive(character_field);
    const list = list_field orelse return error.RowInvalid;
    out.count = 0;
    if (list.len == 0) return;
    var items = std.mem.splitScalar(u8, list, ',');
    var taken: u32 = 0;
    while (items.next()) |item| : (taken += 1) {
        if (taken == operations_max) return error.RowInvalid;
        if (item.len != uuid_size or !route.uuidValid(item[0..uuid_size])) return error.RowInvalid;
        @memcpy(&out.ids[taken], item);
    }
    out.count = @intCast(taken);
    assert(out.count >= 1);
    assert(out.count <= operations_max);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn contains(text: []const u8, piece: []const u8) bool {
    return std.mem.find(u8, text, piece) != null;
}

test "dens store: every statement is guarded, and migration 33 forgets what it keeps" {
    for ([_][]const u8{ Begin.text, StoreList.text, DueDens.text, StoreDen.text, StoreOperations.text, DueOperations.text, StoreOperation.text, Switch.text, Stop.text }) |text| {
        try testing.expect(std.mem.startsWith(u8, text, "WITH ok AS (SELECT t.character_id FROM esi_tokens t"));
        try testing.expect(contains(text, "f.feature = 8 WHERE t.character_id = $1 AND c.user_id = $2 AND t.scopes & 49152 = 49152 FOR SHARE OF t, f)"));
    }
    try testing.expect(contains(schema_sql, "route IN (8, 9, 15, 17, 18, 19, 21, 24)"));
    try testing.expect(contains(schema_sql, "DELETE FROM esi_reads WHERE route = 24 AND subject = ANY (ids)"));
    try testing.expect(contains(DueOperations.text, "o.state NOT IN (3, 4, 5)"));
    try testing.expect(contains(DueDens.text, "interval '3150 seconds'") and contains(DueDens.text, "LIMIT 10"));
}

test "dens store: the lists name each den and operation, and the due rows decode by name" {
    var texts: Texts = .{};
    const listed = [_]dens.Listed{ .{ .id = 1046336290101, .planet_id = 40009081 }, .{ .id = route.item_id_max, .planet_id = route.id_max } };
    const parameters = listParameters(7, 3, &listed, &texts);
    try testing.expectEqualStrings("1046336290101,9223372036854775807", parameters[2].?.text);
    try testing.expectEqualStrings("40009081,2147483647", parameters[3].?.text);
    try testing.expectEqualStrings("", listParameters(7, 3, &.{}, &texts)[2].?.text);
    var operations: [2]dens.OperationListed = .{ .{ .den_id = 5 }, .{ .den_id = 6 } };
    @memcpy(&operations[0].id, "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0");
    @memcpy(&operations[1].id, "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f1");
    const second = operationsParameters(7, 3, &operations, &texts);
    try testing.expectEqualStrings("0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0,0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f1", second[2].?.text);
    try testing.expectEqualStrings("5,6", second[3].?.text);
    const one: [8]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 7 };
    try testing.expect(try decodeBegin(&one, &.{1}));
    try testing.expect(!try decodeBegin(&one, &.{0}));
    try testing.expectError(error.RowInvalid, decodeBegin(&one, &.{2}));
    try testing.expectError(error.RowInvalid, decodeBegin(null, &.{1}));
    var due: DueDenList = .{};
    try decodeDueDens(&one, "3,1046336290101", &due);
    try testing.expectEqual(@as(u8, 2), due.count);
    try testing.expectEqual(@as(u64, 1046336290101), due.ids[1]);
    try decodeDueDens(&one, "", &due);
    try testing.expectEqual(@as(u8, 0), due.count);
    try testing.expectError(error.RowInvalid, decodeDueDens(&one, "3,x", &due));
    try testing.expectError(error.RowInvalid, decodeDueDens(&one, "0", &due));
    try testing.expectError(error.RowInvalid, decodeDueDens(&one, "1,2,3,4,5,6,7,8,9,10,11", &due));
    try decodeDueDens(&one, "1,2,3,4,5,6,7,8,9,10", &due);
    try testing.expectEqual(details_max, due.count);
    var due_operations: DueOperationList = .{};
    try decodeDueOperations(&one, "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0", &due_operations);
    try testing.expectEqual(@as(u8, 1), due_operations.count);
    try testing.expectError(error.RowInvalid, decodeDueOperations(&one, "0f1e2d3c", &due_operations));
    try testing.expectError(error.RowInvalid, decodeDueOperations(&one, null, &due_operations));
}

test "dens store: a den's and an operation's parameters, a reinforcement's end or none" {
    var den: dens.Den = .{ .type_id = 85230, .state = .paused, .skyhook_id = 2, .skyhook_corporation_id = 3, .skyhook_planet_id = 4, .infomorphs = 100, .anarchy_level = .level0, .development_level = .level2, .reinforced_until = 1_798_740_000 };
    const parameters = denParameters(7, 3, 1046336290101, &den);
    try testing.expectEqual(@as(i16, 2), parameters[4].?.int2);
    try testing.expectEqual(@as(i16, 1), parameters[10].?.int2);
    try testing.expectEqual(@as(i16, 3), parameters[12].?.int2);
    try testing.expectEqual(@as(i64, 1_798_740_000), parameters[13].?.int8);
    den.reinforced_until = null;
    try testing.expect(denParameters(7, 3, 1, &den)[13] == null);
    const operation: dens.Operation = .{ .dungeon_type_id = 12345, .expires = 1_771_848_000, .state = .available };
    const op = operationParameters(7, 3, "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0", &operation);
    try testing.expectEqual(@as(i16, 1), op[5].?.int2);
    try testing.expectEqual(@as(i16, 1), stopParameters(7, 3, 0, .too_many)[3].?.int2);
}
