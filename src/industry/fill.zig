//! The book's fill (roadmap core 84): one Postgres job that reads what the industry book
//! (book.zig) holds.
//!
//! Job:
//!   `Stamp` reads, in one row, each table's version and load time and the prices' fetch
//!   number. When they hash to the stamp the current book was filled at, the job ends
//!   there with `unchanged`. Otherwise it empties the spare book and reads `Recipes`: each
//!   published blueprint's manufacturing and reaction products and each planet schematic's
//!   output, with its inputs and skills as "type:amount" lists, sorted by product, then by
//!   source, so the lower ID comes first; a later source of the same product is logged
//!   with both IDs and left out. `Items` then reads each item any of them names (a material the
//!   types table hasn't got is no error: it has no row), sorted by type, with its group's
//!   name and the current prices; a price past any real one reads as missing.
//!
//! Inputs:
//!   Rows read back (untrusted, decoded with named errors); a row past a limit fails the
//!   job by name.
//!
//! Outputs:
//!   The book, filled, once the job ends well; otherwise `failure` (and `sqlstate`).

const std = @import("std");
const assert = std.debug.assert;
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const book_type = @import("book.zig");
const by_hand = @import("by_hand.zig");

const Book = book_type.Book;

pub const Error = book_type.Error || query.Error || query.DecodeError || error{
    /// More than one row, or none, from a statement that gives one.
    RowsInvalid,
    /// Postgres refused a statement.
    QueryRefused,
};

/// The tables the book reads, by their names in sde_tables.
const tables_read = "('types', 'groups', 'blueprints', 'planetSchematics')";

pub const Stamp = query.Statement(
    "SELECT coalesce((SELECT string_agg(name || '=' || version || '@' || extract(epoch FROM loaded_at)::int8, ',' " ++
        "ORDER BY name) FROM sde_tables WHERE name IN " ++ tables_read ++ "), ''), " ++
        "coalesce((SELECT answer_id FROM industry_reads WHERE name = 'prices'), 0)",
    &.{},
    &.{ .text, .int8 },
);

/// Every recipe: product, source, activity (0 manufacturing, 1 reaction, 2 planet), how
/// many a run makes, seconds, and the jsonb lists of materials and skills.
const recipes_cte =
    "r AS (SELECT (p->>'type_id')::int8 AS product, b.id::int8 AS source, k.n AS activity, " ++
    "(p->>'quantity')::int8 AS per_run, (b.activities->k.name->>'time')::int8 AS seconds, " ++
    "b.activities->k.name->'materials' AS materials, b.activities->k.name->'skills' AS skills " ++
    "FROM sde_blueprints b JOIN sde_types t ON t.id = b.id AND t.published " ++
    "CROSS JOIN (VALUES ('manufacturing', 0::int2), ('reaction', 1::int2)) AS k (name, n) " ++
    "CROSS JOIN LATERAL jsonb_array_elements(coalesce(b.activities->k.name->'products', '[]')) AS p " ++
    "UNION ALL SELECT (p->>'type_id')::int8, s.id::int8, 2::int2, (p->>'quantity')::int8, s.cycle_time::int8, " ++
    "(SELECT coalesce(jsonb_agg(x ORDER BY o), '[]') FROM jsonb_array_elements(s.types) WITH ORDINALITY AS e (x, o) " ++
    "WHERE (x->>'input')::bool), '[]'::jsonb " ++
    "FROM sde_schematics s CROSS JOIN LATERAL jsonb_array_elements(s.types) AS p WHERE NOT (p->>'input')::bool)";

pub fn list(comptime column: []const u8, comptime field: []const u8) []const u8 {
    return "coalesce((SELECT string_agg((m->>'type_id') || ':' || (m->>'" ++ field ++ "'), ',' ORDER BY o) " ++
        "FROM jsonb_array_elements(" ++ column ++ ") WITH ORDINALITY AS e (m, o)), '')";
}

pub const Recipes = query.Statement(
    "WITH " ++ recipes_cte ++ " SELECT product, source, activity, per_run, seconds, " ++
        list("materials", "quantity") ++ ", " ++ list("skills", "level") ++ " FROM r ORDER BY product, source",
    &.{},
    &.{ .int8, .int8, .int2, .int8, .int8, .text, .text },
);

/// A price in cents, or NULL when there is none or it is past any real one.
fn cents(comptime column: []const u8) []const u8 {
    return "CASE WHEN " ++ column ++ " < 1e15 THEN round(" ++ column ++ " * 100)::int8 END";
}

/// The decryptors' type IDs, comma separated.
const decryptor_ids = ids: {
    var text: []const u8 = "";
    for (by_hand.decryptors, 0..) |decryptor, at| {
        text = text ++ (if (at == 0) "" else ",") ++ std.fmt.comptimePrint("{d}", .{decryptor.id});
    }
    break :ids text;
};

pub const Items = query.Statement(
    "WITH " ++ recipes_cte ++ ", ids AS (SELECT product AS id FROM r UNION SELECT source FROM r WHERE activity <> 2 UNION " ++
        "SELECT (m->>'type_id')::int8 FROM r, jsonb_array_elements(r.materials) AS m UNION " ++
        // Datacores: only inventing takes them, and the Build page names and prices them.
        "SELECT (m->>'type_id')::int8 FROM sde_blueprints b, jsonb_array_elements(b.activities->'invention'->'materials') AS m UNION " ++
        // Decryptors, which an invention may take, by the IDs src/industry/by_hand.zig keeps.
        "SELECT unnest(ARRAY[" ++ decryptor_ids ++ "]::int8[])) " ++
        "SELECT t.id::int8, t.name, t.group_id::int8, g.name, " ++
        "CASE WHEN t.packaged_volume < 1e12 THEN round(t.packaged_volume * 1000000)::int8 END, " ++
        cents("pr.average_price") ++ ", " ++ cents("pr.adjusted_price") ++ " " ++
        "FROM ids JOIN sde_types t ON t.id = ids.id LEFT JOIN sde_groups g ON g.id = t.group_id " ++
        "LEFT JOIN eve_prices pr ON pr.answer_id = (SELECT answer_id FROM industry_reads WHERE name = 'prices') " ++
        "AND pr.type_id = t.id ORDER BY t.id",
    &.{},
    &.{ .int8, .text, .int8, .text, .int8, .int8, .int8 },
);

pub const Phase = enum(u8) { stamp, recipes, items };

pub const Job = struct {
    book: *Book,
    /// The stamp the current book was filled at; 0 for none.
    known: u64,
    phase: Phase = .stamp,
    query: query.Query = undefined,
    stamps: u32 = 0,
    unchanged: bool = false,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    pub fn init(job: *Job, book: *Book, known: u64) void {
        assert(book.recipe_count <= book_type.recipes_max);
        job.* = .{ .book = book, .known = known };
        assert(!job.done and job.phase == .stamp);
    }

    /// The job to submit. `job` and its book must stay put until the driver ends it.
    pub fn exchange(job: *Job) driver.Exchange {
        assert(!job.done and job.failure == null);
        assert(job.phase == .stamp and job.stamps == 0);
        return .{ .context = job, .start = start, .receive = receive };
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.phase == .stamp);
        job.query = query.startExtended(writer, Stamp, &.{}) catch |err| return job.fail(err);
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
                    .stamp => job.takeStamp(&fields),
                    .recipes => job.takeRecipe(&fields),
                    .items => job.takeItem(&fields),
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
                return job.next(writer, outcome.status);
            },
        }
    }

    /// The statement after the one that ended, or the job's end.
    fn next(job: *Job, writer: *wire.Writer, status: query.TransactionStatus) error{ExchangeFailed}!driver.Exchange.Step {
        assert(!job.done);
        assert(job.failure == null);
        switch (job.phase) {
            .stamp => {
                if (job.stamps != 1) return job.fail(error.RowsInvalid);
                if (job.unchanged) {
                    job.done = true;
                    return .{ .done = status };
                }
                job.phase = .recipes;
                job.query = query.startExtended(writer, Recipes, &.{}) catch |err| return job.fail(err);
            },
            .recipes => {
                job.phase = .items;
                job.query = query.startExtended(writer, Items, &.{}) catch |err| return job.fail(err);
            },
            .items => {
                job.done = true;
                return .{ .done = status };
            },
        }
        return .pending;
    }

    pub fn takeStamp(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .stamp);
        assert(job.stamps <= 1);
        if (job.stamps == 1) return error.RowsInvalid;
        job.stamps = 1;
        const versions = (try row.field()) orelse return error.ValueInvalid;
        const prices = try intOf(i64, try row.field());
        if (prices < 0) return error.ValueInvalid;
        var hash = std.hash.Wyhash.init(0x1d84);
        hash.update(versions);
        hash.update(std.mem.asBytes(&prices));
        // 0 means no book at all.
        const stamp = @max(hash.final(), 1);
        if (stamp == job.known) {
            job.unchanged = true;
            return;
        }
        job.book.clear();
        job.book.stamp = stamp;
        assert(row.taken == Stamp.column_types.len);
    }

    pub fn takeRecipe(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .recipes);
        assert(job.book.stamp != 0);
        const product = try idOf(try row.field());
        const source = try idOf(try row.field());
        const activity = try intOf(i16, try row.field());
        if (activity < 0 or activity > 2) return error.ValueInvalid;
        const per_run = try intOf(i64, try row.field());
        const seconds = try intOf(i64, try row.field());
        if (per_run < 1 or per_run > book_type.id_max or seconds < 0 or seconds > book_type.id_max) return error.ValueInvalid;
        const inputs = (try row.field()) orelse return error.ValueInvalid;
        const skills = (try row.field()) orelse return error.ValueInvalid;
        const recipe: book_type.RecipeRow = .{
            .product = product,
            .source = source,
            .activity = @fromBackingInt(@intCast(activity)),
            .per_run = @intCast(per_run),
            .time = @intCast(seconds),
            .inputs = inputs,
            .skills = skills,
        };
        switch (try job.book.addRecipe(&recipe)) {
            .added => {},
            .duplicate => |kept| std.log.info("industry book: {d} is made by both {d} and {d}; {d} is kept", .{ product, kept, source, kept }),
        }
        assert(row.taken == Recipes.column_types.len);
    }

    pub fn takeItem(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .items);
        assert(job.book.stamp != 0);
        var item: book_type.Item = undefined;
        item.type_id = try idOf(try row.field());
        const name = (try row.field()) orelse "";
        if (name.len > book_type.name_size_max) return error.ValueInvalid;
        @memcpy(item.name[0..name.len], name);
        item.name_len = @intCast(name.len);
        item.group_id = try idOf(try row.field());
        const group = (try row.field()) orelse "";
        item.volume_micro = try optionalAmount(try row.field());
        item.average_cents = try optionalAmount(try row.field());
        item.adjusted_cents = try optionalAmount(try row.field());
        try job.book.addItem(&item);
        try job.book.addGroup(item.group_id, group);
        assert(row.taken == Items.column_types.len);
    }

    fn fail(job: *Job, err: Error) error{ExchangeFailed} {
        assert(job.failure == null);
        assert(!job.done);
        job.failure = err;
        return error.ExchangeFailed;
    }
};

fn intOf(comptime T: type, field: ?[]const u8) Error!T {
    const bytes = field orelse return error.ValueInvalid;
    assert(@sizeOf(T) <= 8);
    return query.decodeInt(T, bytes);
}

fn idOf(field: ?[]const u8) Error!u32 {
    const value = try intOf(i64, field);
    if (value < 1 or value > book_type.id_max) return error.ValueInvalid;
    assert(field.?.len == 8);
    return @intCast(value);
}

fn optionalAmount(field: ?[]const u8) Error!?u64 {
    const bytes = field orelse return null;
    const value = try query.decodeInt(i64, bytes);
    if (value < 0) return error.ValueInvalid;
    assert(bytes.len == 8);
    return @intCast(value);
}

test "industry fill: a recipe's blueprint is an item too, so the page can name it" {
    try std.testing.expect(std.mem.find(u8, Items.text, "SELECT product AS id FROM r UNION SELECT source FROM r WHERE activity <> 2 UNION") != null);
    // Datacores are named and priced too: only inventing takes them.
    try std.testing.expect(std.mem.find(u8, Items.text, "b.activities->'invention'->'materials'") != null);
    // And so are the decryptors.
    try std.testing.expect(std.mem.find(u8, Items.text, "SELECT unnest(ARRAY[34201,34202,34203,34207,34208,34204,34205,34206]::int8[]))") != null);
    // A schematic's number is no type's: planet recipes (activity 2) are left out.
    try std.testing.expect(std.mem.find(u8, recipes_cte, "2::int2") != null);
}
