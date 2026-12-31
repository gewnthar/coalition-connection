//! What the inventory page shows (roadmap core 71, second part): one Postgres job that
//! reads a person's characters with how their inventory reads went, then one page of the
//! rows each character's shown read keeps (src/esi/inventory_store.zig, migration 23).
//!
//! Job:
//!   `Who` reads one row per character of the person: name, token scopes, whether the
//!   person ticked Inventory, the inventory read's esi_reads row, when the shown read was
//!   made and why the last one was given up. `Rows` then reads at most `rows_max` rows of
//!   the shown reads, past `start`: those of one character or all, everything or only
//!   blueprints (originals or copies), each search word somewhere in the row's item,
//!   group, own name, character, place or holder in any case (strpos, so nothing needs
//!   escaping), sorted by item, character or place; every row also carries how many rows
//!   match in all. The person is the session's user, a parameter of both statements:
//!   another person's character reads as no row at all, as one that doesn't exist.
//!
//!   Rows read back are untrusted: each value is checked against what the tables allow,
//!   with a named error; a row past a limit fails the job.
//!
//! Inputs:
//!   The session's user and an `Ask` the page parsed; the backend's answers.
//!
//! Outputs:
//!   `who[0..who_count]` and `rows[0..count]` with `total`, once the job ends well;
//!   otherwise `failure` (and `sqlstate` for a refused statement).
//!
//! Limits (src/constants.zig):
//!   characters_per_user_max, inventory_list_rows_max, inventory_search_size_max,
//!   inventory_search_words_max, eve_name_size_max, inventory_name_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const parts = @import("../esi/character_parts.zig");
const store = @import("../esi/inventory_store.zig");
const inventory = @import("../esi/inventory.zig");
const names = @import("../esi/names.zig");
const structures_store = @import("../esi/structures_store.zig");
const mine_type = @import("my_characters.zig");
const sums = @import("inventory_value.zig");

pub const who_max = users.characters_per_user_max;
pub const rows_max = constants.inventory_list_rows_max;
pub const search_size_max = constants.inventory_search_size_max;
pub const words_max = constants.inventory_search_words_max;
pub const own_name_size_max = inventory.name_size_max;
pub const id_max = parts.id_max;
pub const Place = store.Place;
pub const Failure = store.Failure;
pub const EveName = mine_type.EveName;

comptime {
    assert(rows_max <= std.math.maxInt(u16) and who_max <= std.math.maxInt(u16));
    assert(search_size_max <= std.math.maxInt(u8) and words_max == 5);
    assert(own_name_size_max <= std.math.maxInt(u8));
}

pub const Error = users.Error || query.Error || error{
    /// More rows than a person may have characters, or than a page shows.
    RowsTooMany,
    /// An ID outside its range, a number outside what the tables allow, or a value of the
    /// wrong type.
    ValueInvalid,
    /// A name that is empty, too long or not UTF-8.
    TextInvalid,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

/// What the table shows: everything, or blueprints of either kind or one, or originals
/// with research left to do.
pub const Filter = enum(u8) { all = 0, blueprints = 1, originals = 2, copies = 3, researching = 4 };
/// What the table is sorted by first: the blueprints page sorts by what a blueprint makes.
pub const Sort = enum(u8) { item = 0, character = 1, place = 2, product = 3 };
/// Which page asks: both read the same rows; the blueprints page groups them by product.
pub const Page = enum(u8) { inventory = 0, blueprints = 1 };
/// The efficiencies of a fully researched original.
pub const material_full: u8 = 10;
pub const time_full: u8 = 20;
/// The highest unit price counted, in whole ISK: past it a price reads as missing. Reason:
/// past anything sold in EVE, and its cents times the most of one item a person can hold
/// still fit an i128 summed over every row (`inventory_value.worth_max`).
pub const price_isk_max: u64 = constants.inventory_price_isk_max;

/// One page's question, as the page parsed it from its query string.
pub const Ask = struct {
    /// The search as given: UTF-8, at most `search_size_max` bytes.
    search: [search_size_max]u8 = undefined,
    search_len: u8 = 0,
    /// Its words: up to `words_max` slices of `search`, by offset and length.
    word_starts: [words_max]u8 = @splat(0),
    word_lens: [words_max]u8 = @splat(0),
    word_count: u8 = 0,
    filter: Filter = .all,
    /// One character, or 0 for all.
    character: u32 = 0,
    sort: Sort = .item,
    page: Page = .inventory,
    /// The first row shown, counted from 0.
    start: u32 = 0,

    pub fn searchSlice(ask: *const Ask) []const u8 {
        assert(ask.search_len <= search_size_max);
        assert(ask.word_count <= words_max);
        return ask.search[0..ask.search_len];
    }

    /// Word `index`, or "" past the last.
    pub fn word(ask: *const Ask, index: usize) []const u8 {
        assert(index < words_max);
        assert(ask.word_count <= words_max);
        if (index >= ask.word_count) return "";
        const start = ask.word_starts[index];
        const len = ask.word_lens[index];
        if (@as(u32, start) + len > ask.search_len) return "";
        return ask.search[start..][0..len];
    }
};

/// The words a row's place is told in; the statement searches and sorts them as the page
/// writes them.
pub const words = struct {
    pub const station = "Station ";
    pub const system = "System ";
    pub const asset_safety = "Asset safety";
    pub const structure = "A player structure ";
    pub const flying = "The ship being flown";
    pub const other = "Another place ";
    pub const unknown = "An unknown place";
};

/// One character's row of `Who`.
pub const Who = struct {
    id: u32,
    name: [users.name_size_max]u8,
    name_len: u8,
    /// The token's known scopes, or null with no token.
    scopes: ?u64,
    ticked: bool,
    stored: parts.Stored,
    /// Unix seconds when the shown read was made; null when none is shown.
    shown_at: ?i64,
    /// Why the last read was given up, if it was.
    failure: ?Failure,

    pub fn nameSlice(who: *const Who) []const u8 {
        assert(who.name_len > 0 and who.name_len <= users.name_size_max);
        assert(who.id > 0);
        return who.name[0..who.name_len];
    }
};

/// A name the pilot gave: empty when none.
pub const OwnName = struct {
    len: u8 = 0,
    bytes: [own_name_size_max]u8 = undefined,

    pub fn slice(name: *const OwnName) []const u8 {
        assert(name.len <= own_name_size_max);
        return name.bytes[0..name.len];
    }
};

/// One row of `Rows`: stacks alike in all of it.
pub const Row = struct {
    type_id: u32,
    type_name: EveName,
    group_name: EveName,
    own: OwnName,
    character_id: u32,
    place: Place,
    /// The place's ID, 0 for a place told without one.
    place_id: u64,
    /// The station's or system's name, empty until EVE or the static data gives it; or the
    /// structure's, empty unless one of the person's characters was given it.
    place_name: EveName,
    /// The item that holds the stacks, by type and own name; type 0 for none.
    holder_type: u32,
    holder_type_name: EveName,
    holder_name: OwnName,
    /// More steps lie between the holder and the place.
    deeper: bool,
    /// A blueprint's runs (-1 an original), or null for anything else.
    runs: ?i32,
    material_efficiency: u8,
    time_efficiency: u8,
    /// A blueprint not among the items: it may be in a running job.
    in_job: bool,
    quantity: i64,
    stacks: u32,
    /// What a blueprint makes, by type and name; 0 for anything else or unknown.
    product_id: u32,
    product_name: EveName,
    /// EVE's average price of one, in cents; null without one, and for a copy.
    unit_cents: ?i64,

    /// What the row is worth in cents, or null without a price.
    pub fn worth(row: *const Row) ?i128 {
        assert(row.quantity >= 1);
        assert(row.unit_cents == null or row.unit_cents.? >= 0);
        const cents = row.unit_cents orelse return null;
        return @as(i128, row.quantity) * cents;
    }
};

const who_columns = [_]query.Type{ .int8, .text, .int8, .bool, .int8, .int8, .bool, .int8, .int2 };
const row_columns = [_]query.Type{
    .int8, .text, .text, .text, .int8, .int2, .int8, .text, .int8, .text, .text, .bool,
    .int8, .int2, .int2, .bool, .int8, .int8, .int8, .text, .int8, .int8,
};

/// Person $1's characters, by name, with how their inventory reads went.
pub const WhoList = query.Statement(
    std.fmt.comptimePrint("SELECT c.character_id, c.name, tok.scopes, " ++
        "EXISTS (SELECT 1 FROM user_features f WHERE f.user_id = c.user_id AND f.feature = {[feature]d}), " ++
        "extract(epoch FROM r.read_at)::int8, extract(epoch FROM r.expires_at)::int8, coalesce(r.refused_at IS NOT NULL, false), " ++
        "extract(epoch FROM i.shown_at)::int8, i.failure FROM characters c " ++
        "LEFT JOIN esi_tokens tok ON tok.character_id = c.character_id " ++
        "LEFT JOIN esi_reads r ON r.route = {[route]d} AND r.subject = c.character_id AND r.page = 0 " ++
        "LEFT JOIN character_inventory i ON i.character_id = c.character_id " ++
        "WHERE c.user_id = $1 ORDER BY c.name COLLATE \"C\", c.character_id LIMIT {[limit]d}", .{
        .feature = store.feature_id,
        .route = store.route_number,
        .limit = who_max + 1,
    }),
    &.{.int8},
    &who_columns,
);

/// The words of a row's place, as the page writes them: a structure by the name one of
/// the person's own characters was given (src/esi/structures_store.zig), if any.
const place_text = std.fmt.comptimePrint("CASE r.place WHEN {d} THEN coalesce(st.name, '{s}' || r.place_id) " ++
    "WHEN {d} THEN coalesce(r.system_name, '{s}' || r.place_id) WHEN {d} THEN '{s}' WHEN {d} THEN coalesce(sn.name, '{s}' || r.place_id) " ++
    "WHEN {d} THEN '{s}' WHEN {d} THEN '{s}' || r.place_id ELSE '{s}' END", .{
    @backingInt(Place.station),      words.station,      @backingInt(Place.system),    words.system,
    @backingInt(Place.asset_safety), words.asset_safety, @backingInt(Place.structure), words.structure,
    @backingInt(Place.flying),       words.flying,       @backingInt(Place.other),     words.other,
    words.unknown,
});

/// Search word $`n` in the row's stored words, its character or its place, in any case;
/// an empty word matches every row.
fn wordMatch(comptime n: u8) []const u8 {
    return std.fmt.comptimePrint("AND (${[n]d} = '' OR strpos(n.words, lower(${[n]d})) > 0 " ++
        "OR strpos(lower(n.who || ' ' || n.spot), lower(${[n]d})) > 0) ", .{ .n = n });
}

/// The first product of a blueprint's manufacturing, or else of its reaction, from the
/// static data; NULL for anything else, and for a type ID that isn't one.
const product_of = "coalesce(bp.activities->'manufacturing'->'products'->0->>'type_id', " ++
    "bp.activities->'reaction'->'products'->0->>'type_id')";
const product_text = "CASE WHEN " ++ product_of ++ " ~ '^[1-9][0-9]{0,8}$' THEN " ++ product_of ++ "::int8 END";
/// A reaction formula: it can't be researched, so it never has research left to do.
const formula_text = "coalesce(bp.activities ? 'reaction' AND NOT bp.activities ? 'manufacturing', false)";
/// EVE's average price in cents, from the prices read last; none for a copy or past the cap.
pub const cents_text = std.fmt.comptimePrint("CASE WHEN r.runs >= 0 THEN NULL WHEN pr.average_price < {d} " ++
    "THEN round(pr.average_price * 100)::int8 END", .{price_isk_max});

/// Person $1's rows that match: character $2 or all (0), words $3 to $7, `Filter` $8; `m`
/// holds them, each with what it makes, its unit price and how many match in all. Both the
/// rows and the totals read it, so they never disagree.
pub const matched_sql = "WITH " ++ structures_store.personNames("$1") ++ ", n AS (SELECT r.*, c.name AS who, st.name AS station_name, sn.name AS structure_name, " ++ place_text ++ " AS spot, " ++
    product_text ++ " AS product, " ++ cents_text ++ " AS cents, " ++ formula_text ++ " AS formula FROM characters c " ++
    "JOIN character_inventory i ON i.character_id = c.character_id " ++
    "JOIN character_item_rows r ON r.character_id = c.character_id AND r.read = i.shown " ++
    std.fmt.comptimePrint("LEFT JOIN eve_names st ON r.place = {d} AND st.id = r.place_id ", .{@backingInt(Place.station)}) ++
    std.fmt.comptimePrint("LEFT JOIN sn ON r.place = {d} AND sn.structure_id = r.place_id ", .{@backingInt(Place.structure)}) ++
    "LEFT JOIN sde_blueprints bp ON r.runs IS NOT NULL AND bp.id = r.type_id " ++
    "LEFT JOIN eve_prices pr ON pr.answer_id = (SELECT answer_id FROM industry_reads WHERE name = 'prices') AND pr.type_id = r.type_id " ++
    "WHERE c.user_id = $1 AND ($2 = 0 OR c.character_id = $2) AND ($8 = 0 OR ($8 = 1 AND r.runs IS NOT NULL) " ++
    std.fmt.comptimePrint("OR ($8 = 2 AND r.runs = -1) OR ($8 = 3 AND r.runs >= 0) OR ($8 = 4 AND r.runs = -1 AND NOT " ++ formula_text ++ " AND " ++
        "(r.material_efficiency < {d} OR r.time_efficiency < {d})))), ", .{ material_full, time_full }) ++
    "m AS (SELECT n.*, count(*) OVER () AS matched FROM n WHERE true " ++
    wordMatch(3) ++ wordMatch(4) ++ wordMatch(5) ++ wordMatch(6) ++ wordMatch(7) ++ ")";

/// A page of person $1's rows: character $2 or all (0), words $3 to $7, `Filter` $8,
/// `Sort` $9, from row $10; each with how many rows match in all.
pub const Rows = query.Statement(
    matched_sql ++ " " ++
        std.fmt.comptimePrint("SELECT type_id::int8, type_name, group_name, own_name, character_id, place, place_id, " ++
            "CASE place WHEN {d} THEN station_name WHEN {d} THEN system_name WHEN {d} THEN structure_name END, coalesce(holder_type, 0)::int8, holder_type_name, " ++
            "holder_name, deeper, runs::int8, material_efficiency, time_efficiency, in_job, quantity, stacks::int8, " ++
            "coalesce(product, 0), pt.name, cents, matched FROM m LEFT JOIN sde_types pt ON pt.id = m.product " ++
            "ORDER BY CASE WHEN $9 = 1 THEN who END COLLATE \"C\", CASE WHEN $9 = 2 THEN spot END COLLATE \"C\", " ++
            "CASE WHEN $9 = 3 THEN pt.name END COLLATE \"C\" NULLS LAST, CASE WHEN $9 = 3 THEN product END, " ++
            "type_name COLLATE \"C\", own_name COLLATE \"C\" NULLS FIRST, who COLLATE \"C\", spot COLLATE \"C\", " ++
            "holder_type_name COLLATE \"C\", holder_name COLLATE \"C\", runs, first_id LIMIT {d} OFFSET $10", .{ @backingInt(Place.station), @backingInt(Place.system), @backingInt(Place.structure), rows_max }),
    &.{ .int8, .int8, .text, .text, .text, .text, .text, .int2, .int2, .int8 },
    &row_columns,
);

comptime {
    assert(WhoList.column_types.len == who_columns.len and Rows.column_types.len == row_columns.len);
    assert(Rows.parameter_types.len == 10);
}

pub const Phase = enum(u8) { who, rows, totals };

pub const Job = struct {
    user: users.UserId,
    ask: *const Ask,
    /// Whether `Rows` runs after `Who`: not for a search the page refused.
    with_rows: bool,
    phase: Phase = .who,
    query: query.Query = undefined,
    who: [who_max]Who = undefined,
    who_count: u32 = 0,
    rows: [rows_max]Row = undefined,
    count: u32 = 0,
    /// How many rows match in all; 0 when no row came back.
    total: u64 = 0,
    /// What the matching rows are worth, by character and by place, read after the rows.
    totals: sums.Totals = .{},
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    /// Sets up the job in place: it is too large to copy. `ask` must stay put with it.
    pub fn init(job: *Job, user: users.UserId, ask: *const Ask, with_rows: bool) void {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(ask.character <= id_max and ask.word_count <= words_max);
        assert(ask.search_len <= search_size_max and ask.start <= std.math.maxInt(i64));
        job.* = .{ .user = user, .ask = ask, .with_rows = with_rows };
    }

    /// The job to submit. `job` must stay put until the driver ends it.
    pub fn exchange(job: *Job) driver.Exchange {
        assert(!job.done and job.count == 0 and job.who_count == 0);
        assert(job.failure == null);
        return .{ .context = job, .start = start, .receive = receive };
    }

    pub fn whoParameters(job: *const Job) WhoList.Parameters {
        assert(job.user > 0);
        assert(job.phase == .who);
        return .{.{ .int8 = @intCast(job.user) }};
    }

    pub fn rowsParameters(job: *const Job) Rows.Parameters {
        const ask = job.ask;
        assert(job.user > 0 and ask.character <= id_max);
        assert(ask.word_count <= words_max);
        return .{
            .{ .int8 = @intCast(job.user) },    .{ .int8 = ask.character },
            .{ .text = ask.word(0) },           .{ .text = ask.word(1) },
            .{ .text = ask.word(2) },           .{ .text = ask.word(3) },
            .{ .text = ask.word(4) },           .{ .int2 = @backingInt(ask.filter) },
            .{ .int2 = @backingInt(ask.sort) }, .{ .int8 = ask.start },
        };
    }

    pub fn totalsParameters(job: *const Job) sums.Sums.Parameters {
        assert(job.phase == .totals);
        const rows = job.rowsParameters();
        var parameters: sums.Sums.Parameters = undefined;
        @memcpy(&parameters, rows[0..parameters.len]);
        assert(parameters[7].?.int2 == @backingInt(job.ask.filter));
        return parameters;
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.who_count == 0 and job.phase == .who);
        job.query = query.startExtended(writer, WhoList, &job.whoParameters()) catch |err| return job.fail(err);
        assert(writer.written().len > 0);
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.failure == null);
        assert(job.query.state != .done);
        const step = job.query.receive(frame) catch |err| return job.fail(err);
        switch (step) {
            .pending => return .pending,
            .row => |row| {
                var fields = row;
                const taken = switch (job.phase) {
                    .who => job.takeWho(&fields),
                    .rows => job.takeRow(&fields),
                    .totals => job.totals.take(&fields, job.who[0..job.who_count]),
                };
                taken catch |err| return job.fail(err);
                return .pending;
            },
            .done => |outcome| {
                if (outcome.sqlstate) |sqlstate| {
                    job.done = true;
                    job.sqlstate = sqlstate;
                    job.failure = error.QueryRefused;
                    return .{ .done = outcome.status };
                }
                if (job.phase == .who and job.with_rows) {
                    job.phase = .rows;
                    job.query = query.startExtended(writer, Rows, &job.rowsParameters()) catch |err| return job.fail(err);
                    return .pending;
                }
                if (job.phase == .rows) {
                    job.phase = .totals;
                    job.query = query.startExtended(writer, sums.Sums, &job.totalsParameters()) catch |err| return job.fail(err);
                    return .pending;
                }
                job.done = true;
                return .{ .done = outcome.status };
            },
        }
    }

    pub fn takeWho(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .who);
        assert(job.who_count <= who_max);
        if (job.who_count == who_max) return error.RowsTooMany;
        const who = &job.who[job.who_count];
        who.id = try idOf(try row.field());
        const name = try users.decodeName(try row.field());
        @memcpy(who.name[0..name.len], name);
        who.name_len = @intCast(name.len);
        const held = try row.field();
        who.scopes = if (held) |bytes| try users.decodeScopes(bytes) else null;
        who.ticked = try boolOf(try row.field());
        const read_at = try optionalInt(try row.field());
        const expires = try optionalInt(try row.field());
        // A part read has its Expires; one never read has neither.
        if ((read_at == null) != (expires == null)) return error.ValueInvalid;
        who.stored = .{ .read_at = read_at, .expires_at = expires orelse 0, .refused = try boolOf(try row.field()) };
        who.shown_at = try optionalInt(try row.field());
        const failure = try row.field();
        who.failure = if (failure) |bytes| try failureOf(bytes) else null;
        job.who_count += 1;
        assert(row.taken == who_columns.len);
    }

    pub fn takeRow(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .rows);
        assert(job.count <= rows_max);
        if (job.count == rows_max) return error.RowsTooMany;
        const out = &job.rows[job.count];
        out.type_id = try idOf(try row.field());
        try decodeEveName(&out.type_name, try row.field());
        try decodeEveName(&out.group_name, try row.field());
        try decodeOwnName(&out.own, try row.field());
        out.character_id = try idOf(try row.field());
        try decodePlace(out, row);
        out.holder_type = try optionalId(try row.field());
        try decodeEveName(&out.holder_type_name, try row.field());
        try decodeOwnName(&out.holder_name, try row.field());
        // A holder has a type; a name or a deeper place without one is not a row the
        // statement writes.
        out.deeper = try boolOf(try row.field());
        if (out.holder_type == 0 and (out.holder_name.len > 0 or out.deeper or out.holder_type_name.len > 0)) return error.ValueInvalid;
        try decodeBlueprint(out, row);
        out.quantity = try intOf(i64, try row.field());
        const stacks = try intOf(i64, try row.field());
        try decodeProduct(out, row);
        const total = try intOf(i64, try row.field());
        if (out.quantity < 1 or stacks < 1 or stacks > std.math.maxInt(u32) or total < 1) return error.ValueInvalid;
        if (job.count > 0 and total != job.total) return error.ValueInvalid;
        out.stacks = @intCast(stacks);
        job.total = @intCast(total);
        if (job.ask.character != 0 and out.character_id != job.ask.character) return error.ValueInvalid;
        job.count += 1;
        assert(row.taken == row_columns.len);
    }

    fn fail(job: *Job, err: Error) error{ExchangeFailed} {
        assert(job.failure == null);
        assert(!job.done);
        job.failure = err;
        return error.ExchangeFailed;
    }
};

/// The place, its ID and its name: an ID only where the place is told by one, a name only
/// for a station, a system or a structure.
fn decodePlace(out: *Row, row: *query.Row) Error!void {
    assert(row.taken == 5);
    const number = try intOf(i16, try row.field());
    if (number < 1 or number > std.enums.values(Place).len) return error.ValueInvalid;
    out.place = @fromBackingInt(@intCast(number));
    const id = try intOf(i64, try row.field());
    if (id < 0 or (id == 0) == out.place.hasId()) return error.ValueInvalid;
    out.place_id = @intCast(id);
    try decodeEveName(&out.place_name, try row.field());
    if (out.place_name.len > 0 and out.place != .station and out.place != .system and out.place != .structure) return error.ValueInvalid;
    assert(row.taken == 8);
}

/// What a blueprint makes and the row's unit price: a product only for a blueprint, a
/// price never for a copy, and never one past the cap.
fn decodeProduct(out: *Row, row: *query.Row) Error!void {
    assert(row.taken == 18);
    out.product_id = try optionalId(try row.field());
    try decodeEveName(&out.product_name, try row.field());
    if (out.runs == null and out.product_id != 0) return error.ValueInvalid;
    if (out.product_id == 0 and out.product_name.len > 0) return error.ValueInvalid;
    out.unit_cents = try optionalInt(try row.field());
    if (out.unit_cents) |cents| {
        if (cents < 0 or cents > sums.unit_cents_max) return error.ValueInvalid;
        if (out.runs != null and out.runs.? >= 0) return error.ValueInvalid;
    }
    assert(row.taken == 21);
}

/// Runs and both efficiencies, all null for anything but a blueprint; and whether it may
/// be in a job, which only a blueprint may.
fn decodeBlueprint(out: *Row, row: *query.Row) Error!void {
    assert(row.taken == 12);
    const runs = try optionalInt(try row.field());
    const material = try row.field();
    const time = try row.field();
    out.in_job = try boolOf(try row.field());
    if (runs) |value| {
        if (value < -1 or value > std.math.maxInt(i32)) return error.ValueInvalid;
        out.runs = @intCast(value);
        out.material_efficiency = try efficiencyOf(material);
        out.time_efficiency = try efficiencyOf(time);
    } else {
        if (material != null or time != null or out.in_job) return error.ValueInvalid;
        out.runs = null;
        out.material_efficiency = 0;
        out.time_efficiency = 0;
    }
    assert(row.taken == 16);
}

fn efficiencyOf(field: ?[]const u8) Error!u8 {
    const value = try intOf(i16, field);
    if (value < 0 or value > inventory.efficiency_max) return error.ValueInvalid;
    return @intCast(value);
}

fn failureOf(bytes: []const u8) Error!Failure {
    const value = query.decodeInt(i16, bytes) catch return error.ValueInvalid;
    inline for (comptime std.enums.values(Failure)) |failure| {
        if (value == @backingInt(failure)) return failure;
    }
    return error.ValueInvalid;
}

pub fn decodeEveName(name: *EveName, field: ?[]const u8) Error!void {
    assert(field == null or field.?.len <= constants.postgres_message_size_max);
    const bytes = field orelse {
        name.len = 0;
        return;
    };
    if (bytes.len == 0 or bytes.len > names.name_size_max) return error.TextInvalid;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.TextInvalid;
    @memcpy(name.bytes[0..bytes.len], bytes);
    name.len = @intCast(bytes.len);
    assert(name.slice().ptr == &name.bytes);
}

fn decodeOwnName(name: *OwnName, field: ?[]const u8) Error!void {
    assert(field == null or field.?.len <= constants.postgres_message_size_max);
    const bytes = field orelse {
        name.len = 0;
        return;
    };
    if (bytes.len == 0 or bytes.len > own_name_size_max) return error.TextInvalid;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.TextInvalid;
    @memcpy(name.bytes[0..bytes.len], bytes);
    name.len = @intCast(bytes.len);
    assert(name.slice().ptr == &name.bytes);
}

pub fn intOf(comptime T: type, field: ?[]const u8) Error!T {
    const bytes = field orelse return error.ValueInvalid;
    return query.decodeInt(T, bytes) catch return error.ValueInvalid;
}

pub fn optionalInt(field: ?[]const u8) Error!?i64 {
    const bytes = field orelse return null;
    return query.decodeInt(i64, bytes) catch return error.ValueInvalid;
}

pub fn idOf(field: ?[]const u8) Error!u32 {
    const value = try intOf(i64, field);
    if (value < 1 or value > id_max) return error.ValueInvalid;
    assert(field.?.len == 8);
    return @intCast(value);
}

/// An ID, or 0 for 0.
pub fn optionalId(field: ?[]const u8) Error!u32 {
    const value = try intOf(i64, field);
    if (value == 0) return 0;
    return idOf(field);
}

fn boolOf(field: ?[]const u8) Error!bool {
    const bytes = field orelse return error.ValueInvalid;
    return query.decodeBool(bytes) catch return error.ValueInvalid;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const TestRow = mine_type.TestRow;

pub fn testWhoRow(out: *TestRow, id: i64, name: []const u8, shown_at: ?i64, failure: ?i16) void {
    assert(name.len <= users.name_size_max);
    assert(shown_at == null or shown_at.? > 0);
    out.* = .{};
    out.int(i64, id);
    out.text(name);
    out.int(i64, store.scope_mask);
    out.boolean(true);
    out.int(i64, 1_800_000_000);
    out.int(i64, 1_800_003_600);
    out.boolean(false);
    if (shown_at) |at| out.int(i64, at) else out.null_();
    if (failure) |value| out.int(i16, value) else out.null_();
}

/// A row of 3 stacks of type 34 in a crate at a station, or a copy in a job when
/// `blueprint`.
pub fn testRow(out: *TestRow, character: i64, blueprint: bool, total: i64) void {
    testPricedRow(out, character, blueprint, total, if (blueprint) null else 500);
}

/// As `testRow`, with the unit price in cents given.
fn testPricedRow(out: *TestRow, character: i64, blueprint: bool, total: i64, cents: ?i64) void {
    assert(character >= 0 and character <= id_max);
    assert(total >= 0);
    out.* = .{};
    out.int(i64, 34);
    out.text("Tritanium");
    out.text("Mineral");
    out.null_();
    out.int(i64, character);
    out.int(i16, @backingInt(Place.station));
    out.int(i64, 60003760);
    out.text("Jita IV - Moon 4");
    out.int(i64, 3465);
    out.text("Large Secure Container");
    out.text("Ore «1»");
    out.boolean(true);
    if (blueprint) {
        out.int(i64, 7);
        out.int(i16, 10);
        out.int(i16, 20);
        out.boolean(true);
    } else {
        out.null_();
        out.null_();
        out.null_();
        out.boolean(false);
    }
    out.int(i64, 1200);
    out.int(i64, 3);
    if (blueprint) {
        out.int(i64, 587);
        out.text("Rifter");
    } else {
        out.int(i64, 0);
        out.null_();
    }
    if (cents) |value| out.int(i64, value) else out.null_();
    out.int(i64, total);
    assert(out.columns == row_columns.len);
}

test "inventory: a characters row and a page row decode every column they carry" {
    var ask: Ask = .{};
    var job: Job = undefined;
    job.init(7, &ask, true);
    var buffer: TestRow = undefined;
    testWhoRow(&buffer, 90000001, "Ann Bee", null, @backingInt(Failure.too_many_pages));
    var row = buffer.row();
    try job.takeWho(&row);
    try testing.expectEqualStrings("Ann Bee", job.who[0].nameSlice());
    try testing.expectEqual(@as(?Failure, .too_many_pages), job.who[0].failure);
    try testing.expectEqual(@as(?i64, null), job.who[0].shown_at);
    try testing.expectEqual(@as(?i64, 1_800_000_000), job.who[0].stored.read_at);
    job.phase = .rows;
    testRow(&buffer, 90000001, true, 2);
    row = buffer.row();
    try job.takeRow(&row);
    const got = &job.rows[0];
    try testing.expectEqualStrings("Tritanium", got.type_name.slice());
    try testing.expectEqualStrings("Ore «1»", got.holder_name.slice());
    try testing.expectEqual(@as(?i32, 7), got.runs);
    try testing.expect(got.in_job and got.deeper);
    try testing.expectEqual(@as(u64, 2), job.total);
    try testing.expectEqual(@as(u32, 3), got.stacks);
}

test "inventory: bad values are named, and a row of another character than asked is refused" {
    var ask: Ask = .{ .character = 90000002 };
    var job: Job = undefined;
    job.init(7, &ask, true);
    job.phase = .rows;
    var buffer: TestRow = undefined;
    testRow(&buffer, 90000001, false, 1);
    var row = buffer.row();
    try testing.expectError(error.ValueInvalid, job.takeRow(&row));
    // A failure past the three is refused; so is a read with no Expires.
    job.phase = .who;
    testWhoRow(&buffer, 90000001, "Ann Bee", null, 4);
    row = buffer.row();
    try testing.expectError(error.ValueInvalid, job.takeWho(&row));
    testWhoRow(&buffer, 0, "Ann Bee", null, null);
    row = buffer.row();
    try testing.expectError(error.ValueInvalid, job.takeWho(&row));
    buffer = .{};
    buffer.int(i64, 90000001);
    buffer.text("Ann Bee");
    buffer.null_();
    buffer.boolean(true);
    buffer.int(i64, 1_800_000_000);
    buffer.null_(); // read, with no Expires
    buffer.boolean(false);
    buffer.null_();
    buffer.null_();
    row = buffer.row();
    try testing.expectError(error.ValueInvalid, job.takeWho(&row));
    try testing.expectEqual(@as(u32, 0), job.who_count);
}

test "inventory: a copy with a price, or a price past the cap, is refused" {
    var ask: Ask = .{};
    var job: Job = undefined;
    job.init(7, &ask, true);
    job.phase = .rows;
    var buffer: TestRow = undefined;
    testPricedRow(&buffer, 90000001, true, 1, 100);
    var row = buffer.row();
    try testing.expectError(error.ValueInvalid, job.takeRow(&row));
    testPricedRow(&buffer, 90000001, false, 1, sums.unit_cents_max + 1);
    row = buffer.row();
    try testing.expectError(error.ValueInvalid, job.takeRow(&row));
    testPricedRow(&buffer, 90000001, false, 1, sums.unit_cents_max);
    row = buffer.row();
    try job.takeRow(&row);
    try testing.expectEqual(@as(?i128, @as(i128, 1200) * sums.unit_cents_max), job.rows[0].worth());
}

test "inventory: a station row without its ID, or a name for a place that has none, is refused" {
    var ask: Ask = .{};
    var job: Job = undefined;
    job.init(7, &ask, true);
    job.phase = .rows;
    var buffer: TestRow = undefined;
    testRow(&buffer, 90000001, false, 1);
    // Byte offset of the place's ID: rewrite it to 0.
    const id_at = std.mem.find(u8, &buffer.buffer, &std.mem.toBytes(std.mem.nativeToBig(i64, 60003760))).?;
    std.mem.writeInt(i64, buffer.buffer[id_at..][0..8], 0, .big);
    var row = buffer.row();
    try testing.expectError(error.ValueInvalid, job.takeRow(&row));
    // Asset safety with a name.
    testRow(&buffer, 90000001, false, 1);
    const place_at = id_at - 4 - 2;
    std.mem.writeInt(i16, buffer.buffer[place_at..][0..2], @backingInt(Place.asset_safety), .big);
    std.mem.writeInt(i64, buffer.buffer[id_at..][0..8], 0, .big);
    row = buffer.row();
    try testing.expectError(error.ValueInvalid, job.takeRow(&row));
    try testing.expectEqual(@as(u32, 0), job.count);
}

test "inventory: the statements filter on the person, and the words match the page's" {
    try testing.expect(std.mem.find(u8, WhoList.text, "WHERE c.user_id = $1 ORDER BY") != null);
    try testing.expect(std.mem.find(u8, Rows.text, "WHERE c.user_id = $1 AND ($2 = 0 OR c.character_id = $2)") != null);
    try testing.expect(std.mem.find(u8, Rows.text, "JOIN character_item_rows r ON r.character_id = c.character_id AND r.read = i.shown") != null);
    try testing.expectEqual(@as(usize, 5), std.mem.count(u8, Rows.text, "strpos(n.words, lower("));
    try testing.expect(std.mem.find(u8, Rows.text, "LIKE") == null);
    try testing.expect(std.mem.find(u8, Rows.text, "WHEN 3 THEN 'Asset safety'") != null);
    try testing.expect(std.mem.find(u8, Rows.text, "LIMIT 500 OFFSET $10") != null);
}

test "inventory: the stand-in Postgres describes the statements' columns as they are" {
    const stand_in_login = @import("../pg/stand_in_login.zig");
    inline for (.{ .{ WhoList.column_types, stand_in_login.inventory_who_types }, .{ Rows.column_types, stand_in_login.inventory_row_types } }) |pair| {
        try testing.expectEqual(pair[0].len, pair[1].len);
        for (pair[0], pair[1]) |kind, letter| {
            const expected: u8 = switch (kind) {
                .bool => 'b',
                .int2 => '2',
                .int8 => '8',
                .text => 't',
                else => unreachable,
            };
            try testing.expectEqual(expected, letter);
        }
    }
    try testing.expectEqual(@as(u64, store.feature_id), stand_in_login.inventory_feature_id);
}
