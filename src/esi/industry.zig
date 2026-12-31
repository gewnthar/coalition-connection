//! EVE's public prices and industry cost indexes (roadmap core 83): the two answers, their
//! storage and the statements that read and replace it.
//!
//! Job:
//!   `parsePrices` reads GET /markets/prices: each type's average price (for costs) and
//!   adjusted price (for a job's fee), either of which may be missing. `parseSystems`
//!   reads GET /industry/systems: each solar system's cost index for each activity, of
//!   which manufacturing and reaction are kept. A missing value stays missing (NULL),
//!   never 0. Each answer is read whole, sorted by ID and refused when an ID repeats, before
//!   anything is stored.
//!
//!   An answer is stored in batches under a new fetch number; the last batch, in the same
//!   statement, points `industry_reads` at that number and deletes every other fetch's
//!   rows. So pages that read through `industry_reads` see one whole answer or the one
//!   before it, never a mix, and a load cut short leaves only rows no one reads, which the
//!   next whole one deletes.
//!
//! Inputs:
//!   ESI's bodies: untrusted, at most `esi_response_size_max` bytes; parsed with bounds
//!   and named errors.
//!
//! Limits (src/constants.zig):
//!   industry_prices_max, industry_systems_max, industry_batch_rows_max.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const json = @import("../sso/json.zig");
const query = @import("../pg/query.zig");
const route = @import("route.zig");

pub const prices_max = constants.industry_prices_max;
pub const systems_max = constants.industry_systems_max;
pub const batch_rows_max = constants.industry_batch_rows_max;
pub const id_max = route.id_max;
pub const separator: u8 = 0x1f;

/// What is read: prices, then cost indexes.
pub const Kind = enum(u8) {
    prices,
    systems,

    /// Its name in `industry_reads`.
    pub fn name(kind: Kind) []const u8 {
        return @tagName(kind);
    }

    pub fn route_of(kind: Kind) route.Route {
        return switch (kind) {
            .prices => .market_prices,
            .systems => .industry_systems,
        };
    }

    pub fn rows_max(kind: Kind) u32 {
        return switch (kind) {
            .prices => prices_max,
            .systems => systems_max,
        };
    }
};

pub const kind_count = std.enums.values(Kind).len;

/// One row of either answer: an ID and two values, each missing or finite and from zero
/// up. A price: type, average, adjusted. A system: system, manufacturing, reaction.
pub const Row = struct {
    id: u32,
    first: ?f64 = null,
    second: ?f64 = null,
};

pub const ParseError = error{
    /// Not a JSON array of objects.
    Syntax,
    /// An ID missing, or outside 1 to 2^31 - 1; a value negative or not a number.
    FieldInvalid,
    /// More rows than the kind may hold.
    RowsTooMany,
    /// The same ID twice.
    IdRepeated,
    /// No rows: stored, it would leave pages with nothing.
    Empty,
};

/// The longest member or activity name compared; a longer one matches none.
const name_size_max: u32 = 40;

/// The fields this parser requires, for tools/esi_spec_check.zig: a dot goes into an
/// object's field, and an array is looked into for its elements.
pub const prices_spec_fields = [_][]const u8{"type_id"};

/// The fields this parser requires, for tools/esi_spec_check.zig: a dot goes into an
/// object's field, and an array is looked into for its elements.
pub const systems_spec_fields = [_][]const u8{ "solar_system_id", "cost_indices", "cost_indices.activity", "cost_indices.cost_index" };

/// Reads `body` as `kind`'s answer into `out`, sorted by ID; returns the row count.
pub fn parse(kind: Kind, body: []const u8, out: []Row) ParseError!u32 {
    assert(out.len >= kind.rows_max());
    assert(body.len <= std.math.maxInt(u32));
    var reader: json.Reader = .init(body);
    reader.arrayBegin() catch return error.Syntax;
    var count: u32 = 0;
    var first = true;
    // Every element takes at least three bytes ("{}" and a comma).
    const elements_max = body.len / 3 + 1;
    var elements: u32 = 0;
    while (elements < elements_max) : (elements += 1) {
        if (!(reader.element(first) catch return error.Syntax)) break;
        first = false;
        if (count == kind.rows_max()) return error.RowsTooMany;
        out[count] = switch (kind) {
            .prices => try readPrice(&reader),
            .systems => try readSystem(&reader),
        };
        count += 1;
    } else return error.Syntax;
    reader.end() catch return error.Syntax;
    if (count == 0) return error.Empty;
    const rows = out[0..count];
    std.sort.heap(Row, rows, {}, lessById);
    for (rows[1..], rows[0 .. count - 1]) |row, before| {
        if (row.id == before.id) return error.IdRepeated;
    }
    assert(count <= kind.rows_max());
    return count;
}

fn lessById(_: void, a: Row, b: Row) bool {
    return a.id < b.id;
}

/// One price: {"adjusted_price", "average_price", "type_id"}; other members skipped.
fn readPrice(reader: *json.Reader) ParseError!Row {
    assert(reader.at > 0);
    if (!reader.atObject()) return error.FieldInvalid;
    reader.objectBegin() catch return error.Syntax;
    var row: Row = .{ .id = 0 };
    var name: [name_size_max]u8 = undefined;
    var first = true;
    const members_max = reader.text.len / 4 + 1;
    var members: u32 = 0;
    while (members < members_max) : (members += 1) {
        const len = (reader.member(first, &name) catch return error.Syntax) orelse break;
        first = false;
        const text = name[0..@min(len, name.len)];
        if (std.mem.eql(u8, text, "type_id")) {
            row.id = try readId(reader);
        } else if (std.mem.eql(u8, text, "average_price")) {
            row.first = try readValue(reader);
        } else if (std.mem.eql(u8, text, "adjusted_price")) {
            row.second = try readValue(reader);
        } else {
            reader.skip() catch return error.Syntax;
        }
    } else return error.Syntax;
    if (row.id == 0) return error.FieldInvalid;
    assert(row.id <= id_max);
    return row;
}

/// One system: {"cost_indices": [{"activity", "cost_index"}...], "solar_system_id"}.
fn readSystem(reader: *json.Reader) ParseError!Row {
    assert(reader.at > 0);
    if (!reader.atObject()) return error.FieldInvalid;
    reader.objectBegin() catch return error.Syntax;
    var row: Row = .{ .id = 0 };
    var name: [name_size_max]u8 = undefined;
    var first = true;
    const members_max = reader.text.len / 4 + 1;
    var members: u32 = 0;
    while (members < members_max) : (members += 1) {
        const len = (reader.member(first, &name) catch return error.Syntax) orelse break;
        first = false;
        const text = name[0..@min(len, name.len)];
        if (std.mem.eql(u8, text, "solar_system_id")) {
            row.id = try readId(reader);
        } else if (std.mem.eql(u8, text, "cost_indices")) {
            try readIndexes(reader, &row);
        } else {
            reader.skip() catch return error.Syntax;
        }
    } else return error.Syntax;
    if (row.id == 0) return error.FieldInvalid;
    assert(row.id <= id_max);
    return row;
}

/// A system's cost indexes: manufacturing's into `first`, reaction's into `second`; any
/// other activity skipped.
fn readIndexes(reader: *json.Reader, row: *Row) ParseError!void {
    assert(reader.at > 0);
    reader.arrayBegin() catch return error.FieldInvalid;
    var name: [name_size_max]u8 = undefined;
    var activity: [name_size_max]u8 = undefined;
    var first = true;
    const items_max = reader.text.len / 3 + 1;
    var items: u32 = 0;
    while (items < items_max) : (items += 1) {
        if (!(reader.element(first) catch return error.Syntax)) break;
        first = false;
        if (!reader.atObject()) return error.FieldInvalid;
        reader.objectBegin() catch return error.Syntax;
        var activity_len: u32 = 0;
        var value: ?f64 = null;
        var inner_first = true;
        var members: u32 = 0;
        while (members < items_max) : (members += 1) {
            const len = (reader.member(inner_first, &name) catch return error.Syntax) orelse break;
            inner_first = false;
            const text = name[0..@min(len, name.len)];
            if (std.mem.eql(u8, text, "activity")) {
                if (!reader.atString()) return error.FieldInvalid;
                activity_len = reader.string(&activity) catch return error.Syntax;
            } else if (std.mem.eql(u8, text, "cost_index")) {
                value = try readValue(reader);
            } else {
                reader.skip() catch return error.Syntax;
            }
        } else return error.Syntax;
        const named = activity[0..@min(activity_len, activity.len)];
        if (std.mem.eql(u8, named, "manufacturing")) row.first = value orelse return error.FieldInvalid;
        if (std.mem.eql(u8, named, "reaction")) row.second = value orelse return error.FieldInvalid;
    } else return error.Syntax;
    assert(row.first == null or row.first.? >= 0);
}

fn readId(reader: *json.Reader) ParseError!u32 {
    assert(reader.at > 0);
    const value = reader.integer() catch return error.FieldInvalid;
    if (value < 1 or value > id_max) return error.FieldInvalid;
    assert(reader.at <= reader.text.len);
    return @intCast(value);
}

/// A price or an index: a finite number from zero up.
fn readValue(reader: *json.Reader) ParseError!f64 {
    assert(reader.at > 0);
    const value = reader.float() catch return error.FieldInvalid;
    if (value < 0) return error.FieldInvalid;
    assert(reader.at <= reader.text.len);
    return value;
}

// ---- Storage -----------------------------------------------------------------------------

/// Run with migration 28. `industry_reads` names, for each kind, the fetch whose rows
/// pages read, and the ETag of the answer it came from.
pub const schema_sql = std.fmt.comptimePrint(
    \\CREATE TABLE industry_reads (
    \\    name text PRIMARY KEY CHECK (name IN ('prices', 'systems')),
    \\    answer_id int8 NOT NULL CHECK (answer_id > 0),
    \\    etag text CHECK (octet_length(etag) BETWEEN 1 AND {[etag]d}),
    \\    row_count int4 NOT NULL CHECK (row_count > 0),
    \\    read_at timestamptz NOT NULL
    \\);
    \\CREATE TABLE eve_prices (
    \\    answer_id int8 NOT NULL,
    \\    type_id int4 NOT NULL CHECK (type_id > 0),
    \\    average_price float8 CHECK (average_price >= 0),
    \\    adjusted_price float8 CHECK (adjusted_price >= 0),
    \\    PRIMARY KEY (answer_id, type_id)
    \\);
    \\CREATE TABLE eve_cost_indexes (
    \\    answer_id int8 NOT NULL,
    \\    system_id int4 NOT NULL CHECK (system_id > 0),
    \\    manufacturing float8 CHECK (manufacturing >= 0),
    \\    reaction float8 CHECK (reaction >= 0),
    \\    PRIMARY KEY (answer_id, system_id)
    \\)
, .{ .etag = route.etag_size_max });

/// For each kind: its stored ETag, and the next fetch number, above every one stored.
pub const State = query.Statement(
    "SELECT k.name, r.etag, greatest(r.answer_id, (SELECT max(answer_id) FROM eve_prices WHERE k.name = 'prices'), " ++
        "(SELECT max(answer_id) FROM eve_cost_indexes WHERE k.name = 'systems'), 0) + 1 " ++
        "FROM (VALUES ('prices'), ('systems')) AS k (name) LEFT JOIN industry_reads r ON r.name = k.name",
    &.{},
    &.{ .text, .text, .int8 },
);

fn storeSql(comptime table: []const u8, comptime id: []const u8, comptime first: []const u8, comptime second: []const u8, comptime kind: Kind) []const u8 {
    comptime assert(std.mem.startsWith(u8, table, "eve_"));
    comptime assert(!std.mem.eql(u8, first, second));
    const arrays = std.fmt.comptimePrint("string_to_array($1, chr({d}))::int4[], string_to_array($2, chr({d}), '')::float8[], " ++
        "string_to_array($3, chr({d}), '')::float8[]", .{ separator, separator, separator });
    return "WITH b AS (SELECT * FROM unnest(" ++ arrays ++ ") AS u (" ++ id ++ ", " ++ first ++ ", " ++ second ++ ")), " ++
        "up AS (INSERT INTO " ++ table ++ " (answer_id, " ++ id ++ ", " ++ first ++ ", " ++ second ++ ") " ++
        "SELECT $4, " ++ id ++ ", " ++ first ++ ", " ++ second ++ " FROM b RETURNING 1), " ++
        "noted AS (INSERT INTO industry_reads (name, answer_id, etag, row_count, read_at) " ++
        "SELECT '" ++ kind.name() ++ "', $4, $5, $6, now() WHERE $7 " ++
        "ON CONFLICT (name) DO UPDATE SET answer_id = EXCLUDED.answer_id, etag = EXCLUDED.etag, row_count = EXCLUDED.row_count, " ++
        "read_at = EXCLUDED.read_at RETURNING 1), " ++
        "gone AS (DELETE FROM " ++ table ++ " WHERE $7 AND answer_id <> $4 RETURNING 1) " ++
        "SELECT (SELECT count(*) FROM up), (SELECT count(*) FROM gone), (SELECT count(*) FROM noted)";
}

/// A batch: IDs and both values as separated text, the fetch, the ETag (NULL for none),
/// the answer's row count, and whether this is the last batch. The fetch is new, so its
/// rows are only ever inserted.
const store_types: []const query.Type = &.{ .text, .text, .text, .int8, .text, .int4, .bool };
const counts_types: []const query.Type = &.{ .int8, .int8, .int8 };
pub const StorePrices = query.Statement(storeSql("eve_prices", "type_id", "average_price", "adjusted_price", .prices), store_types, counts_types);
pub const StoreSystems = query.Statement(storeSql("eve_cost_indexes", "system_id", "manufacturing", "reaction", .systems), store_types, counts_types);

/// The longest f64 in Zig's scientific form.
const float_size_max: u32 = fits.float64_scientific_max;
/// The longest text of one column of a batch.
pub const column_size_max: u32 = (float_size_max + 1) * batch_rows_max;

comptime {
    assert(3 * column_size_max + 2 * 1024 + route.etag_size_max <= constants.postgres_send_size_max);
    assert(prices_max >= batch_rows_max and systems_max >= batch_rows_max);
}

/// Writes `rows`' IDs and both values as three separated columns; returns their lengths.
pub fn writeColumns(rows: []const Row, ids: *[column_size_max]u8, firsts: *[column_size_max]u8, seconds: *[column_size_max]u8) [3]u32 {
    assert(rows.len >= 1 and rows.len <= batch_rows_max);
    var w_ids: std.Io.Writer = .fixed(ids);
    var w_first: std.Io.Writer = .fixed(firsts);
    var w_second: std.Io.Writer = .fixed(seconds);
    // Each column holds every row at its longest, with a separator: an ID or a value.
    comptime assert(batch_rows_max * (1 + @max(fits.decimalMax(@FieldType(Row, "id")), fits.float64_scientific_max)) <= column_size_max);
    for (rows, 0..) |row, n| {
        if (n > 0) {
            w_ids.writeByte(separator) catch unreachable;
            w_first.writeByte(separator) catch unreachable;
            w_second.writeByte(separator) catch unreachable;
        }
        w_ids.print("{d}", .{row.id}) catch unreachable;
        // A missing value is written as nothing, which the statement reads as NULL.
        if (row.first) |value| w_first.print("{e}", .{value}) catch unreachable;
        if (row.second) |value| w_second.print("{e}", .{value}) catch unreachable;
    }
    assert(w_ids.end > 0);
    return .{ @intCast(w_ids.end), @intCast(w_first.end), @intCast(w_second.end) };
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const static = struct {
    var rows: [prices_max]Row = undefined;
    var body: [32 * systems_max + 64]u8 = undefined;
};

test "industry: prices are read sorted, a missing price left missing" {
    const body =
        \\[{"adjusted_price":306072.49,"average_price":306554.15,"type_id":32772},
        \\{"adjusted_price":0.0,"type_id":587,"extra":[1]},{"average_price":12.5,"type_id":34}]
    ;
    const count = try parse(.prices, body, &static.rows);
    try testing.expectEqual(@as(u32, 3), count);
    try testing.expectEqual(Row{ .id = 34, .first = 12.5, .second = null }, static.rows[0]);
    try testing.expectEqual(Row{ .id = 587, .first = null, .second = 0.0 }, static.rows[1]);
    try testing.expectEqual(Row{ .id = 32772, .first = 306554.15, .second = 306072.49 }, static.rows[2]);
}

test "industry: a system keeps manufacturing and reaction, and skips the rest" {
    const body =
        \\[{"cost_indices":[{"activity":"manufacturing","cost_index":0.0512},{"activity":"researching_time_efficiency",
        \\"cost_index":0.02},{"activity":"reaction","cost_index":0.001}],"solar_system_id":30000142},
        \\{"solar_system_id":30000001,"cost_indices":[{"activity":"copying","cost_index":0.1}]}]
    ;
    const count = try parse(.systems, body, &static.rows);
    try testing.expectEqual(@as(u32, 2), count);
    try testing.expectEqual(Row{ .id = 30000001 }, static.rows[0]);
    try testing.expectEqual(Row{ .id = 30000142, .first = 0.0512, .second = 0.001 }, static.rows[1]);
}

test "industry: each bad answer gives its named error" {
    try testing.expectError(error.Syntax, parse(.prices, "{}", &static.rows));
    try testing.expectError(error.Syntax, parse(.prices, "[{\"type_id\":1}", &static.rows));
    try testing.expectError(error.Empty, parse(.prices, "[]", &static.rows));
    try testing.expectError(error.FieldInvalid, parse(.prices, "[{\"average_price\":1}]", &static.rows));
    try testing.expectError(error.FieldInvalid, parse(.prices, "[{\"type_id\":0}]", &static.rows));
    try testing.expectError(error.FieldInvalid, parse(.prices, "[{\"type_id\":2147483648}]", &static.rows));
    try testing.expectError(error.FieldInvalid, parse(.prices, "[{\"type_id\":1,\"average_price\":-1}]", &static.rows));
    try testing.expectError(error.FieldInvalid, parse(.prices, "[{\"type_id\":1,\"average_price\":\"1\"}]", &static.rows));
    try testing.expectError(error.FieldInvalid, parse(.prices, "[1]", &static.rows));
    try testing.expectError(error.IdRepeated, parse(.prices, "[{\"type_id\":5},{\"type_id\":2},{\"type_id\":5}]", &static.rows));
    try testing.expectError(error.FieldInvalid, parse(.systems, "[{\"solar_system_id\":1,\"cost_indices\":[{\"activity\":\"reaction\"}]}]", &static.rows));
    try testing.expectError(error.FieldInvalid, parse(.systems, "[{\"solar_system_id\":1,\"cost_indices\":{}}]", &static.rows));
    try testing.expectError(error.FieldInvalid, parse(.systems, "[{\"cost_indices\":[]}]", &static.rows));
}

test "industry: an answer at its bound is kept and one past it refused" {
    var writer: std.Io.Writer = .fixed(&static.body);
    try writer.writeByte('[');
    for (0..systems_max) |n| try writer.print("{s}{{\"solar_system_id\":{d}}}", .{ if (n == 0) "" else ",", n + 1 });
    const at = writer.end;
    try writer.writeByte(']');
    try testing.expectEqual(systems_max, try parse(.systems, writer.buffered(), &static.rows));
    writer.end = at;
    try writer.writeAll(",{\"solar_system_id\":99999999}]");
    try testing.expectError(error.RowsTooMany, parse(.systems, writer.buffered(), &static.rows));
}

test "industry: a batch's columns leave a missing value empty" {
    var ids: [column_size_max]u8 = undefined;
    var firsts: [column_size_max]u8 = undefined;
    var seconds: [column_size_max]u8 = undefined;
    const rows = [_]Row{ .{ .id = 34, .first = 12.5 }, .{ .id = 587, .second = 0 } };
    const lengths = writeColumns(&rows, &ids, &firsts, &seconds);
    try testing.expectEqualStrings("34\x1f587", ids[0..lengths[0]]);
    try testing.expectEqualStrings("1.25e1\x1f", firsts[0..lengths[1]]);
    try testing.expectEqualStrings("\x1f0e0", seconds[0..lengths[2]]);
    try testing.expect(std.mem.find(u8, StorePrices.text, "INSERT INTO eve_prices (answer_id, type_id, average_price, adjusted_price)") != null);
    try testing.expect(std.mem.find(u8, StoreSystems.text, "SELECT 'systems', $4, $5, $6, now() WHERE $7") != null);
}
