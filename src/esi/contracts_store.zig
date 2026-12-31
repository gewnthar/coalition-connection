//! What contract reads keep in Postgres (roadmap core 74): migration 30's lists of
//! contracts, and the statements that store a read page by page.
//!
//! Job:
//!   A list is a character's own contracts or its corporation's, read with one member's
//!   token. A read takes a new read number for its list (`Begin`, which also names the
//!   list: the character, or its corporation now). Each batch of up to `batch_rows_max`
//!   contracts is stored under that number (`StoreBatch`), a contract seen before keeping
//!   its row. `Switch` is the last statement: it marks the read whole and writes the
//!   esi_reads row that vouches for it; only a whole read is judged by the alerts, so a
//!   read that fails half way tells nothing. `Stop` notes why a read was given up (too many
//!   pages, or a failed answer), for the notifications page to tell, and asks nothing
//!   again before the Expires ESI gave.
//!
//!   Every store locks the character's token and its person's tick of Contracts first,
//!   and writes only while the token holds the list's scope, a corporation's list is still
//!   the character's corporation's, and the read number is still the list's latest. One
//!   that writes nothing tells the job the character, its token or its tick went.
//!
//!   A contract stays `contracts_kept_days` after it was last seen; the alerts' sweep
//!   deletes older ones. Triggers delete a character's own list, with its esi_reads rows,
//!   whenever the character, its token or its person's tick goes, and a corporation's list
//!   once nobody is left who may see it: a character of the corporation now, with a token
//!   holding the corporation scope and its person's tick.
//!
//! Inputs:
//!   Parsed contracts; read numbers and owners read back (untrusted, decoded with named
//!   errors).
//!
//! Outputs:
//!   Statement texts and their parameters, written into a `Texts`.
//!
//! Limits (src/constants.zig):
//!   contracts_batch_rows_max, contracts_title_size_max, contracts_kept_days,
//!   postgres_send_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const scopes = @import("../sso/scopes.zig");
const features = @import("../users/features.zig");
const route = @import("route.zig");
const contracts = @import("contracts.zig");
const inventory_store = @import("inventory_store.zig");
const planets_store = @import("planets_store.zig");
const names = @import("names.zig");

pub const batch_rows_max = constants.contracts_batch_rows_max;
pub const kept_days = constants.contracts_kept_days;

/// The feature whose tick lets contracts be read.
pub const feature_id: u8 = 5;
/// The routes whose esi_reads rows vouch for whole reads, the character the subject.
pub const character_route: u8 = @backingInt(route.Route.character_contracts);
pub const corporation_route: u8 = @backingInt(route.Route.corporation_contracts);
pub const character_scope: scopes.Mask = scopes.bitOf("esi-contracts.read_character_contracts.v1").?;
pub const corporation_scope: scopes.Mask = scopes.bitOf("esi-contracts.read_corporation_contracts.v1").?;

/// Why a read was given up, kept for the notifications page to tell.
pub const Failure = enum(u8) {
    /// More pages than `contracts_pages_max`.
    too_many = 1,
    /// An answer failed or couldn't be read, or the pages changed under the read.
    failed = 2,
};

comptime {
    assert((features.byId(feature_id) catch unreachable).scopes == character_scope | corporation_scope);
    // The routes esi_reads took before, and these two.
    assert(character_route == 17 and corporation_route == 18 and planets_store.route_number == 15);
    assert(batch_rows_max >= 1 and batch_rows_max <= contracts.page_rows_max);
}

/// Migration 30's tables of contracts, with the triggers that forget them.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE esi_reads DROP CONSTRAINT esi_reads_route_check,
    \\    ADD CONSTRAINT esi_reads_route_check CHECK (route BETWEEN 0 AND 6 OR route IN (8, 9, 15, {[own]d}, {[corp]d}));
    \\CREATE INDEX characters_by_corporation ON characters (corporation_id, character_id);
    \\CREATE TABLE contract_lists (
    \\    corporation bool NOT NULL,
    \\    owner_id int8 NOT NULL CHECK (owner_id BETWEEN 1 AND {[id]d}),
    \\    latest int8 NOT NULL CHECK (latest >= 1),
    \\    shown int8 NOT NULL DEFAULT 0 CHECK (shown >= 0 AND shown <= latest),
    \\    shown_at timestamptz,
    \\    failure int2 CHECK (failure BETWEEN 1 AND 2),
    \\    CHECK ((shown = 0) = (shown_at IS NULL)),
    \\    PRIMARY KEY (corporation, owner_id)
    \\);
    \\CREATE TABLE contracts (
    \\    corporation bool NOT NULL,
    \\    owner_id int8 NOT NULL,
    \\    contract_id int8 NOT NULL CHECK (contract_id BETWEEN 1 AND {[id]d}),
    \\    read int8 NOT NULL CHECK (read >= 1),
    \\    type int2 NOT NULL CHECK (type BETWEEN 0 AND {[types]d}),
    \\    status int2 NOT NULL CHECK (status BETWEEN 0 AND {[statuses]d}),
    \\    availability int2 NOT NULL CHECK (availability BETWEEN 0 AND {[availabilities]d}),
    \\    issuer_id int8 NOT NULL CHECK (issuer_id BETWEEN 1 AND {[id]d}),
    \\    issuer_corporation_id int8 NOT NULL CHECK (issuer_corporation_id BETWEEN 1 AND {[id]d}),
    \\    for_corporation bool NOT NULL,
    \\    assignee_id int8 NOT NULL CHECK (assignee_id BETWEEN 0 AND {[id]d}),
    \\    acceptor_id int8 NOT NULL CHECK (acceptor_id BETWEEN 0 AND {[id]d}),
    \\    title text NOT NULL CHECK (octet_length(title) <= {[title]d}),
    \\    price_cents int8 NOT NULL CHECK (price_cents BETWEEN 0 AND {[cents]d}),
    \\    reward_cents int8 NOT NULL CHECK (reward_cents BETWEEN 0 AND {[cents]d}),
    \\    collateral_cents int8 NOT NULL CHECK (collateral_cents BETWEEN 0 AND {[cents]d}),
    \\    volume float8 NOT NULL CHECK (volume >= 0),
    \\    days_to_complete int2 NOT NULL CHECK (days_to_complete >= 0),
    \\    issued_at timestamptz NOT NULL,
    \\    expires_at timestamptz NOT NULL,
    \\    accepted_at timestamptz,
    \\    completed_at timestamptz,
    \\    seen_at timestamptz NOT NULL DEFAULT now(),
    \\    PRIMARY KEY (corporation, owner_id, contract_id),
    \\    FOREIGN KEY (corporation, owner_id) REFERENCES contract_lists (corporation, owner_id) ON DELETE CASCADE
    \\);
    \\CREATE INDEX contracts_by_age ON contracts (seen_at);
    \\CREATE FUNCTION contract_lists_tidy(corps int8[]) RETURNS void LANGUAGE sql AS $tidy$
    \\    DELETE FROM contract_lists l WHERE l.corporation AND l.owner_id = ANY (corps) AND NOT EXISTS (
    \\        SELECT 1 FROM characters c JOIN esi_tokens t ON t.character_id = c.character_id
    \\        JOIN user_features f ON f.user_id = c.user_id AND f.feature = {[feature]d}
    \\        WHERE c.corporation_id = l.owner_id AND t.scopes & {[corp_scope]d} = {[corp_scope]d});
    \\$tidy$;
    \\CREATE FUNCTION contract_lists_forget(ids int8[]) RETURNS void LANGUAGE sql AS $forget$
    \\    DELETE FROM contract_lists WHERE NOT corporation AND owner_id = ANY (ids);
    \\    DELETE FROM esi_reads WHERE route IN ({[own]d}, {[corp]d}) AND subject = ANY (ids);
    \\    SELECT contract_lists_tidy(ARRAY(SELECT DISTINCT corporation_id FROM characters WHERE character_id = ANY (ids)
    \\        AND corporation_id IS NOT NULL));
    \\$forget$;
    \\CREATE FUNCTION contract_lists_gone() RETURNS trigger LANGUAGE plpgsql AS $gone$
    \\BEGIN
    \\    PERFORM contract_lists_forget(ARRAY[OLD.character_id]);
    \\    RETURN NULL;
    \\END
    \\$gone$;
    \\CREATE TRIGGER contract_lists_token_gone AFTER DELETE ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION contract_lists_gone();
    \\CREATE FUNCTION contract_lists_character_gone() RETURNS trigger LANGUAGE plpgsql AS $character$
    \\BEGIN
    \\    PERFORM contract_lists_forget(ARRAY[OLD.character_id]);
    \\    IF OLD.corporation_id IS NOT NULL THEN
    \\        PERFORM contract_lists_tidy(ARRAY[OLD.corporation_id]);
    \\    END IF;
    \\    RETURN NULL;
    \\END
    \\$character$;
    \\CREATE TRIGGER contract_lists_character_gone AFTER DELETE ON characters
    \\    FOR EACH ROW EXECUTE FUNCTION contract_lists_character_gone();
    \\CREATE FUNCTION contract_lists_corporation_left() RETURNS trigger LANGUAGE plpgsql AS $left$
    \\BEGIN
    \\    DELETE FROM esi_reads WHERE route = {[corp]d} AND subject = OLD.character_id;
    \\    PERFORM contract_lists_tidy(ARRAY[OLD.corporation_id]);
    \\    RETURN NULL;
    \\END
    \\$left$;
    \\CREATE TRIGGER contract_lists_corporation_left AFTER UPDATE OF corporation_id ON characters
    \\    FOR EACH ROW WHEN (OLD.corporation_id IS DISTINCT FROM NEW.corporation_id AND OLD.corporation_id IS NOT NULL)
    \\    EXECUTE FUNCTION contract_lists_corporation_left();
    \\CREATE FUNCTION contract_lists_unticked() RETURNS trigger LANGUAGE plpgsql AS $unticked$
    \\BEGIN
    \\    IF OLD.feature = {[feature]d} THEN
    \\        PERFORM contract_lists_forget(ARRAY(SELECT character_id FROM characters WHERE user_id = OLD.user_id));
    \\    END IF;
    \\    RETURN NULL;
    \\END
    \\$unticked$;
    \\CREATE TRIGGER contract_lists_tick_gone AFTER DELETE ON user_features
    \\    FOR EACH ROW EXECUTE FUNCTION contract_lists_unticked();
    \\CREATE FUNCTION contract_lists_granted() RETURNS trigger LANGUAGE plpgsql AS $granted$
    \\BEGIN
    \\    UPDATE esi_reads SET refused_at = NULL WHERE route IN ({[own]d}, {[corp]d}) AND subject = NEW.character_id
    \\        AND refused_at IS NOT NULL;
    \\    IF NEW.scopes & {[own_scope]d} = 0 THEN
    \\        DELETE FROM contract_lists WHERE NOT corporation AND owner_id = NEW.character_id;
    \\        DELETE FROM esi_reads WHERE route = {[own]d} AND subject = NEW.character_id;
    \\    END IF;
    \\    IF NEW.scopes & {[corp_scope]d} = 0 THEN
    \\        DELETE FROM esi_reads WHERE route = {[corp]d} AND subject = NEW.character_id;
    \\        PERFORM contract_lists_tidy(ARRAY(SELECT corporation_id FROM characters WHERE character_id = NEW.character_id
    \\            AND corporation_id IS NOT NULL));
    \\    END IF;
    \\    RETURN NULL;
    \\END
    \\$granted$;
    \\CREATE TRIGGER contract_lists_regranted AFTER UPDATE OF scopes ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION contract_lists_granted()
, .{
    .own = character_route,
    .corp = corporation_route,
    .id = route.id_max,
    .types = std.enums.values(contracts.Type).len - 1,
    .statuses = std.enums.values(contracts.Status).len - 1,
    .availabilities = std.enums.values(contracts.Availability).len - 1,
    .title = contracts.title_size_max,
    .cents = contracts.isk_max * 100,
    .feature = feature_id,
    .corp_scope = corporation_scope,
    .own_scope = character_scope,
});

/// The lock every store takes first: the character's token and its person's tick, while
/// the character is person $2's and its token holds the scope of list kind $3 (true for
/// the corporation's), and the list's owner: the character, or its corporation now.
pub const guard = std.fmt.comptimePrint("WITH ok AS (SELECT t.character_id, CASE WHEN $3 THEN c.corporation_id ELSE c.character_id END AS owner_id " ++
    "FROM esi_tokens t JOIN characters c ON c.character_id = t.character_id " ++
    "JOIN user_features f ON f.user_id = c.user_id AND f.feature = {[feature]d} WHERE t.character_id = $1 AND c.user_id = $2 " ++
    "AND t.scopes & (CASE WHEN $3 THEN {[corp]d} ELSE {[own]d} END) <> 0 AND (NOT $3 OR c.corporation_id IS NOT NULL) " ++
    "FOR SHARE OF t, f), ", .{ .feature = feature_id, .corp = corporation_scope, .own = character_scope });

/// The guarded list while it is still owner $4's and read $5 is still its latest.
const current = "cur AS (SELECT l.corporation, l.owner_id, ok.character_id FROM contract_lists l JOIN ok ON ok.owner_id = l.owner_id " ++
    "WHERE l.corporation = $3 AND l.owner_id = $4 AND l.latest = $5), ";

/// A new read number for the list of character $1 of person $2, of kind $3: the latest
/// plus one. Rows (read number, owner).
pub const Begin = query.Statement(
    guard ++ "began AS (INSERT INTO contract_lists (corporation, owner_id, latest) SELECT $3, owner_id, 1 FROM ok " ++
        "ON CONFLICT (corporation, owner_id) DO UPDATE SET latest = contract_lists.latest + 1 RETURNING owner_id, latest) " ++
        "SELECT latest, owner_id FROM began",
    &.{ .int8, .int8, .bool },
    &.{ .int8, .int8 },
);

/// One batch of read $5 of owner $4's list: lists of contract IDs $6, types $7, statuses
/// $8, availabilities $9, issuers $10, their corporations $11, for-corporation flags $12,
/// assignees $13, acceptors $14, prices $15, rewards $16 and collaterals $17 in cents,
/// volumes $18, days $19, issue $20, expiry $21, acceptance $22 and completion $23 times
/// (Unix seconds, an empty field for none), and titles $24, each after a '~', parted by
/// byte 31. A contract seen before keeps its row with the new values.
pub const StoreBatch = query.Statement(
    guard ++ current ++ "kept AS (INSERT INTO contracts (corporation, owner_id, contract_id, read, type, status, availability, issuer_id, " ++
        "issuer_corporation_id, for_corporation, assignee_id, acceptor_id, title, price_cents, reward_cents, collateral_cents, volume, " ++
        "days_to_complete, issued_at, expires_at, accepted_at, completed_at, seen_at) SELECT cur.corporation, cur.owner_id, k.id, $5, k.type, " ++
        "k.status, k.availability, k.issuer, k.issuer_corp, k.for_corp, k.assignee, k.acceptor, substr(k.title, 2), k.price, k.reward, " ++
        "k.collateral, k.volume, k.days, to_timestamp(k.issued), to_timestamp(k.expires), to_timestamp(k.accepted), to_timestamp(k.completed), " ++
        "now() FROM cur, unnest(string_to_array($6, ',')::int8[], string_to_array($7, ',')::int2[], string_to_array($8, ',')::int2[], " ++
        "string_to_array($9, ',')::int2[], string_to_array($10, ',')::int8[], string_to_array($11, ',')::int8[], string_to_array($12, ',')::bool[], " ++
        "string_to_array($13, ',')::int8[], string_to_array($14, ',')::int8[], string_to_array($15, ',')::int8[], string_to_array($16, ',')::int8[], " ++
        "string_to_array($17, ',')::int8[], string_to_array($18, ',')::float8[], string_to_array($19, ',')::int2[], string_to_array($20, ',')::int8[], " ++
        "string_to_array($21, ',')::int8[], string_to_array($22, ',', '')::int8[], string_to_array($23, ',', '')::int8[], " ++
        "string_to_array($24, chr(31))) AS k(id, type, status, availability, issuer, issuer_corp, for_corp, assignee, acceptor, price, reward, " ++
        "collateral, volume, days, issued, expires, accepted, completed, title) ON CONFLICT (corporation, owner_id, contract_id) DO UPDATE SET " ++
        "read = EXCLUDED.read, type = EXCLUDED.type, status = EXCLUDED.status, availability = EXCLUDED.availability, " ++
        "issuer_id = EXCLUDED.issuer_id, issuer_corporation_id = EXCLUDED.issuer_corporation_id, for_corporation = EXCLUDED.for_corporation, " ++
        "assignee_id = EXCLUDED.assignee_id, acceptor_id = EXCLUDED.acceptor_id, title = EXCLUDED.title, price_cents = EXCLUDED.price_cents, " ++
        "reward_cents = EXCLUDED.reward_cents, collateral_cents = EXCLUDED.collateral_cents, volume = EXCLUDED.volume, " ++
        "days_to_complete = EXCLUDED.days_to_complete, issued_at = EXCLUDED.issued_at, expires_at = EXCLUDED.expires_at, " ++
        "accepted_at = EXCLUDED.accepted_at, completed_at = EXCLUDED.completed_at, seen_at = now()), named AS (" ++
        names.addDue("SELECT x FROM cur, unnest(string_to_array($10, ',')::int8[] || string_to_array($14, ',')::int8[]) AS x") ++
        ") SELECT character_id FROM cur",
    &.{ .int8, .int8, .bool, .int8, .int8, .text, .text, .text, .text, .text, .text, .text, .text, .text, .text, .text, .text, .text, .text, .text, .text, .text, .text, .text },
    &.{.int8},
);

/// The esi_reads row that vouches for a read of kind $3, its Expires $6 (Unix seconds),
/// for the characters `from` selects.
fn vouch(comptime from: []const u8) []const u8 {
    return std.fmt.comptimePrint("vouched AS (INSERT INTO esi_reads (route, subject, page, etag, expires_at, read_at, refused_at) " ++
        "SELECT CASE WHEN $3 THEN {d} ELSE {d} END, character_id, 0, NULL, to_timestamp($6), now(), NULL FROM {s} " ++
        "ON CONFLICT (route, subject, page) DO UPDATE SET etag = NULL, expires_at = EXCLUDED.expires_at, read_at = now(), " ++
        "refused_at = NULL RETURNING subject) ", .{ corporation_route, character_route, from });
}

/// The last statement of a whole read $5 of owner $4's list: whole from now, its Expires
/// $6.
pub const Switch = query.Statement(
    guard ++ "cur AS (UPDATE contract_lists l SET shown = $5, shown_at = now(), failure = NULL FROM ok WHERE l.corporation = $3 " ++
        "AND l.owner_id = $4 AND ok.owner_id = l.owner_id AND l.latest = $5 RETURNING ok.character_id), " ++ vouch("cur") ++
        "SELECT subject FROM vouched",
    &.{ .int8, .int8, .bool, .int8, .int8, .int8 },
    &.{.int8},
);

/// Read $5 of owner $4's list given up for `Failure` $7, while it is still the latest:
/// noted for the notifications page, and nothing is asked again before Expires $6.
pub const Stop = query.Statement(
    guard ++ "cur AS (UPDATE contract_lists l SET failure = $7 FROM ok WHERE l.corporation = $3 AND l.owner_id = $4 " ++
        "AND ok.owner_id = l.owner_id AND l.latest = $5 RETURNING ok.character_id), " ++ vouch("cur") ++ "SELECT subject FROM vouched",
    &.{ .int8, .int8, .bool, .int8, .int8, .int8, .int2 },
    &.{.int8},
);

// ---- Parameters --------------------------------------------------------------------------

/// Bytes one contract takes in the lists at their longest: nine numbers of up to 20
/// digits, six of up to 6, a flag, a volume of up to 24 characters, each with its
/// separator, and its title with its marker.
const row_max: u32 = 9 * 21 + 6 * 7 + 6 + 25 + 2 + contracts.title_size_max;

/// Bytes `Texts` holds: a batch at its longest.
pub const texts_size_max: u32 = batch_rows_max * row_max;

comptime {
    // The statement's text and parameters, with the protocol's framing, fit one send.
    assert(texts_size_max + StoreBatch.text.len + 1024 <= constants.postgres_send_size_max);
}

/// The lists one statement sends, written one after another into one buffer.
pub const Texts = struct {
    len: u32 = 0,
    bytes: [texts_size_max]u8 = undefined,

    fn list(texts: *Texts, rows: []const contracts.Contract, separator: u8, comptime get: fn (*const contracts.Contract, *W) W.Error!void) []const u8 {
        assert(texts.len <= texts_size_max);
        assert(rows.len <= batch_rows_max);
        // Every list of a batch at its longest: each row's parts in all of them sum to `row_max`.
        comptime assert(batch_rows_max * row_max <= texts.bytes.len);
        const start = texts.len;
        var writer: W = .fixed(texts.bytes[texts.len..]);
        for (rows, 0..) |*row, index| {
            if (index > 0) writer.writeByte(separator) catch unreachable;
            get(row, &writer) catch unreachable;
        }
        texts.len += @intCast(writer.end);
        assert(texts.len <= texts_size_max);
        return texts.bytes[start..texts.len];
    }
};

const W = std.Io.Writer;
const C = contracts.Contract;

fn number(comptime field: []const u8) fn (*const C, *W) W.Error!void {
    comptime assert(@hasField(C, field));
    comptime assert(!std.mem.eql(u8, field, "title"));
    return struct {
        fn get(row: *const C, writer: *W) W.Error!void {
            assert(row.contract_id >= 1);
            const start = writer.end;
            defer assert(writer.end > start or @typeInfo(@TypeOf(@field(row, field))) == .optional);
            const value = @field(row, field);
            switch (@typeInfo(@TypeOf(value))) {
                .@"enum" => try writer.print("{d}", .{@backingInt(value)}),
                .bool => try writer.writeAll(if (value) "t" else "f"),
                .optional => if (value) |known| try writer.print("{d}", .{known}),
                else => try writer.print("{d}", .{value}),
            }
        }
    }.get;
}

fn writeTitle(row: *const C, writer: *W) W.Error!void {
    try writer.writeByte('~');
    try writer.writeAll(row.titleSlice());
}

/// `Begin`'s parameters: the character, its person, and whether the list is its
/// corporation's.
pub fn beginParameters(character_id: u32, user_id: u64, corporation: bool) Begin.Parameters {
    const parameters: Begin.Parameters = .{ inventory_store.characterValue(character_id), inventory_store.userValue(user_id), .{ .bool = corporation } };
    assert(parameters.len == Begin.parameter_types.len);
    assert(parameters[0].?.int8 == character_id);
    return parameters;
}

/// The parameters every statement after `Begin` starts with.
pub const Head = struct { character_id: u32, user_id: u64, corporation: bool, owner_id: u32, read: i64 };

fn headValues(head: Head) [5]?query.Value {
    assert(head.owner_id >= 1 and head.owner_id <= route.id_max);
    assert(head.corporation or head.owner_id == head.character_id);
    return .{
        inventory_store.characterValue(head.character_id), inventory_store.userValue(head.user_id),
        .{ .bool = head.corporation },                     .{ .int8 = head.owner_id },
        inventory_store.readValue(head.read),
    };
}

/// `StoreBatch`'s parameters for `rows`, their lists written into `texts` from the start.
pub fn batchParameters(head: Head, rows: []const C, texts: *Texts) StoreBatch.Parameters {
    assert(rows.len >= 1 and rows.len <= batch_rows_max);
    texts.len = 0;
    const h = headValues(head);
    const parameters: StoreBatch.Parameters = .{
        h[0],                                                                h[1],                                                           h[2],                                                      h[3],                                                           h[4],
        .{ .text = texts.list(rows, ',', number("contract_id")) },           .{ .text = texts.list(rows, ',', number("type")) },             .{ .text = texts.list(rows, ',', number("status")) },      .{ .text = texts.list(rows, ',', number("availability")) },     .{ .text = texts.list(rows, ',', number("issuer_id")) },
        .{ .text = texts.list(rows, ',', number("issuer_corporation_id")) }, .{ .text = texts.list(rows, ',', number("for_corporation")) },  .{ .text = texts.list(rows, ',', number("assignee_id")) }, .{ .text = texts.list(rows, ',', number("acceptor_id")) },      .{ .text = texts.list(rows, ',', number("price_cents")) },
        .{ .text = texts.list(rows, ',', number("reward_cents")) },          .{ .text = texts.list(rows, ',', number("collateral_cents")) }, .{ .text = texts.list(rows, ',', number("volume")) },      .{ .text = texts.list(rows, ',', number("days_to_complete")) }, .{ .text = texts.list(rows, ',', number("issued")) },
        .{ .text = texts.list(rows, ',', number("expires")) },               .{ .text = texts.list(rows, ',', number("accepted")) },         .{ .text = texts.list(rows, ',', number("completed")) },   .{ .text = texts.list(rows, 31, writeTitle) },
    };
    assert(parameters.len == StoreBatch.parameter_types.len);
    assert(texts.len <= texts_size_max);
    return parameters;
}

pub fn switchParameters(head: Head, expires: i64) Switch.Parameters {
    const h = headValues(head);
    const parameters: Switch.Parameters = .{ h[0], h[1], h[2], h[3], h[4], .{ .int8 = expires } };
    assert(parameters.len == Switch.parameter_types.len);
    assert(parameters[4].?.int8 == head.read);
    return parameters;
}

pub fn stopParameters(head: Head, failure: Failure, expires: i64) Stop.Parameters {
    const h = headValues(head);
    const parameters: Stop.Parameters = .{ h[0], h[1], h[2], h[3], h[4], .{ .int8 = expires }, .{ .int2 = @backingInt(failure) } };
    assert(parameters.len == Stop.parameter_types.len);
    assert(parameters[6].?.int2 >= 1);
    return parameters;
}

/// Decodes `Begin`'s row: the read number and the list's owner.
pub fn decodeBegin(read_field: ?[]const u8, owner_field: ?[]const u8) inventory_store.RowError!struct { read: u64, owner_id: u32 } {
    const read = try inventory_store.decodePositive(read_field);
    const owner = try inventory_store.decodePositive(owner_field);
    if (owner > route.id_max) return error.RowInvalid;
    assert(read >= 1 and owner >= 1);
    return .{ .read = read, .owner_id = @intCast(owner) };
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "contracts store: a batch's lists name each field, an empty field for none, titles marked" {
    const static = struct {
        var rows: [contracts.page_rows_max]C = undefined;
        var texts: Texts = .{};
    };
    const body =
        \\[{"contract_id":5,"issuer_id":1,"issuer_corporation_id":2,"for_corporation":true,"assignee_id":0,"acceptor_id":9,
        \\"type":"courier","status":"in_progress","availability":"personal","date_issued":"1970-01-01T00:00:10Z",
        \\"date_expired":"1970-01-01T00:00:20Z","date_accepted":"1970-01-01T00:00:15Z","title":"a,b","reward":3.5,"volume":2.5,"days_to_complete":3},
        \\{"contract_id":6,"issuer_id":1,"issuer_corporation_id":2,"for_corporation":false,"assignee_id":7,"acceptor_id":0,
        \\"type":"item_exchange","status":"outstanding","availability":"public","date_issued":"1970-01-01T00:00:10Z",
        \\"date_expired":"1970-01-01T00:00:30Z","price":12500000}]
    ;
    const count = try contracts.parsePage(body, &static.rows);
    const p = batchParameters(.{ .character_id = 1, .user_id = 3, .corporation = true, .owner_id = 2, .read = 4 }, static.rows[0..count], &static.texts);
    try testing.expectEqual(true, p[2].?.bool);
    try testing.expectEqualStrings("5,6", p[5].?.text);
    try testing.expectEqualStrings("3,1", p[6].?.text);
    try testing.expectEqualStrings("1,0", p[7].?.text);
    try testing.expectEqualStrings("t,f", p[11].?.text);
    try testing.expectEqualStrings("0,7", p[12].?.text);
    try testing.expectEqualStrings("0,1250000000", p[14].?.text);
    try testing.expectEqualStrings("350,0", p[15].?.text);
    try testing.expectEqualStrings("2.5,0", p[17].?.text);
    try testing.expectEqualStrings("15,", p[21].?.text);
    try testing.expectEqualStrings(",", p[22].?.text);
    try testing.expectEqualStrings("~a,b\x1f~", p[23].?.text);
}

test "contracts store: a batch at every limit fits one send" {
    const static = struct {
        var rows: [batch_rows_max]C = undefined;
        var texts: Texts = .{};
    };
    for (&static.rows, 0..) |*row, index| {
        row.* = .{
            .contract_id = route.id_max - @as(u32, @intCast(index)),
            .issuer_id = route.id_max,
            .issuer_corporation_id = route.id_max,
            .assignee_id = route.id_max,
            .acceptor_id = route.id_max,
            .for_corporation = true,
            .type = .item_exchange,
            .status = .finished_contractor,
            .availability = .corporation,
            .price_cents = contracts.isk_max * 100,
            .reward_cents = contracts.isk_max * 100,
            .collateral_cents = contracts.isk_max * 100,
            .volume = 123456789.123456789,
            .days_to_complete = contracts.days_max,
            .issued = 99_999_999_999,
            .expires = 99_999_999_999,
            .accepted = 99_999_999_999,
            .completed = 99_999_999_999,
            .title_len = contracts.title_size_max,
        };
        @memset(&row.title, 'x');
    }
    const p = batchParameters(.{ .character_id = route.id_max, .user_id = std.math.maxInt(i64), .corporation = false, .owner_id = route.id_max, .read = std.math.maxInt(i64) }, &static.rows, &static.texts);
    try testing.expect(static.texts.len > texts_size_max / 2);
    try testing.expectEqual(@as(usize, batch_rows_max * (contracts.title_size_max + 2) - 1), p[23].?.text.len);
}

test "contracts store: statements guard by the list's scope and owner, and migration 30 forgets" {
    try testing.expect(std.mem.find(u8, guard, "t.scopes & (CASE WHEN $3 THEN 2048 ELSE 1024 END) <> 0") != null);
    try testing.expect(std.mem.find(u8, StoreBatch.text, "l.latest = $5") != null);
    try testing.expect(std.mem.find(u8, Switch.text, "CASE WHEN $3 THEN 18 ELSE 17 END") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "route IN (8, 9, 15, 17, 18)") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "f.feature = 5") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "t.scopes & 2048 = 2048") != null);
    const begun = try decodeBegin(&.{ 0, 0, 0, 0, 0, 0, 0, 2 }, &.{ 0, 0, 0, 0, 0, 0, 0, 9 });
    try testing.expectEqual(@as(u64, 2), begun.read);
    try testing.expectEqual(@as(u32, 9), begun.owner_id);
    try testing.expectError(error.RowInvalid, decodeBegin(&.{ 0, 0, 0, 0, 0, 0, 0, 2 }, &.{ 0, 0, 0, 1, 0, 0, 0, 0 }));
    try testing.expectError(error.RowInvalid, decodeBegin(null, &.{ 0, 0, 0, 0, 0, 0, 0, 9 }));
}
