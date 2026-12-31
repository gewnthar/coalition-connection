//! The static data's storage on Postgres (roadmap core 70): its schema, its statements,
//! and the store that runs them for the loader (src/sde/loader.zig).
//!
//! Job:
//!   `Versions` reads the version each table was last loaded at. A batch is upserted by
//!   its table's statement, with each column written as text with a separator between
//!   values, as the name sweep's store does. The statement for a table's last batch
//!   also, in the same statement, deletes the rows its release doesn't have and notes the
//!   table's version: a table is marked loaded only with its last rows, and only once.
//!   One job at a time, under `job_tag`.
//!
//! Every row carries the release that last wrote it. Rows the last batch's release
//! doesn't have are the ones whose release differs and whose ID isn't in that batch: no
//! row is both upserted and deleted by one statement.
//!
//! Inputs:
//!   The loader's jobs; the driver's frames; rows read back (untrusted, checked).
//!
//! Outputs:
//!   Driver jobs, and each one's result through `onDone`.
//!
//! Limits (src/constants.zig):
//!   sde_batch_rows_max rows a batch; postgres_send_size_max bytes a statement.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const tables = @import("tables.zig");
const records = @import("records.zig");
const index = @import("index.zig");

const Table = tables.Table;
const Row = records.Row;
pub const batch_rows_max = constants.sde_batch_rows_max;
pub const separator: u8 = 0x1f;
/// The most columns a table's batch writes.
const columns_max: u32 = 8;

/// The tag the store's jobs carry: below 16 bits, so never one of the login's, and none
/// of the other stores'.
pub const job_tag: u64 = 0x4a50;

comptime {
    assert(job_tag < 1 << 16);
    assert(job_tag != @import("../esi/names_store.zig").job_tag);
    assert(job_tag != @import("../esi/affiliation_store.zig").job_tag);
    assert(job_tag != @import("../tokens/sweep.zig").job_tag);
    assert(job_tag != @import("../mail/sender.zig").job_tag);
    assert(job_tag != @import("../esi/online_sweep.zig").job_tag);
    assert(!@import("../esi/character_reads_store.zig").isJobTag(job_tag));
}

pub const schema_sql = std.fmt.comptimePrint(
    \\CREATE TABLE sde_tables (
    \\    name text PRIMARY KEY,
    \\    version text NOT NULL CHECK (octet_length(version) BETWEEN 1 AND {[token]d}),
    \\    release text NOT NULL CHECK (octet_length(release) BETWEEN 1 AND {[token]d}),
    \\    loaded_at timestamptz NOT NULL
    \\);
    \\CREATE TABLE sde_types (
    \\    id int4 PRIMARY KEY CHECK (id > 0),
    \\    group_id int4 NOT NULL,
    \\    name text CHECK (octet_length(name) BETWEEN 1 AND {[name]d}),
    \\    published bool NOT NULL,
    \\    volume float8 NOT NULL,
    \\    capacity float8 NOT NULL,
    \\    release text NOT NULL
    \\);
    \\CREATE INDEX sde_types_group ON sde_types (group_id);
    \\CREATE TABLE sde_groups (
    \\    id int4 PRIMARY KEY CHECK (id > 0),
    \\    category_id int4 NOT NULL,
    \\    name text CHECK (octet_length(name) BETWEEN 1 AND {[name]d}),
    \\    release text NOT NULL
    \\);
    \\CREATE INDEX sde_groups_category ON sde_groups (category_id);
    \\CREATE TABLE sde_categories (
    \\    id int4 PRIMARY KEY CHECK (id > 0),
    \\    name text CHECK (octet_length(name) BETWEEN 1 AND {[name]d}),
    \\    release text NOT NULL
    \\);
    \\CREATE TABLE sde_schematics (
    \\    id int4 PRIMARY KEY CHECK (id > 0),
    \\    name text CHECK (octet_length(name) BETWEEN 1 AND {[name]d}),
    \\    cycle_time int4 NOT NULL,
    \\    types jsonb NOT NULL,
    \\    release text NOT NULL
    \\);
    \\CREATE TABLE sde_systems (
    \\    id int4 PRIMARY KEY CHECK (id > 0),
    \\    name text CHECK (octet_length(name) BETWEEN 1 AND {[name]d}),
    \\    security float8 NOT NULL,
    \\    release text NOT NULL
    \\)
, .{ .token = index.token_size_max, .name = records.name_size_max });

/// Run with migration 28: blueprints, and each type's packaged size (NULL when the export
/// gives the type no size at all). The types table's stored version goes, so the next look
/// reads types again and fills the new column; the index's ETag is kept only in memory, so
/// the restart that runs this forgets it too.
pub const industry_sql =
    \\ALTER TABLE sde_types ADD COLUMN packaged_volume float8 CHECK (packaged_volume >= 0);
    \\CREATE TABLE sde_blueprints (
    \\    id int4 PRIMARY KEY CHECK (id > 0),
    \\    max_production_limit int4 NOT NULL CHECK (max_production_limit >= 0),
    \\    activities jsonb NOT NULL,
    \\    release text NOT NULL
    \\);
    \\DELETE FROM sde_tables WHERE name = 'types'
;

/// Run with migration 36: each skill's rank, its primary and secondary attribute (164 to
/// 168, charisma to willpower) and the skills it needs, as [{"type_id", "level"}], from
/// the export's typeDogma (training plans, roadmap core 88).
pub const skills_sql =
    \\CREATE TABLE sde_skills (
    \\    id int4 PRIMARY KEY CHECK (id > 0),
    \\    rank int2 NOT NULL CHECK (rank BETWEEN 1 AND 16),
    \\    primary_attribute int2 NOT NULL CHECK (primary_attribute BETWEEN 164 AND 168),
    \\    secondary_attribute int2 NOT NULL CHECK (secondary_attribute BETWEEN 164 AND 168),
    \\    requires jsonb NOT NULL,
    \\    release text NOT NULL
    \\)
;

/// Run with the schema (migration 21): skills, ship types and systems are named by the
/// static data from here on, so the name sweep stops reading them. Their rows in eve_names
/// go: those read as a type or a system, and those not yet read whose ID only a skill, a
/// ship or a system uses.
pub const names_cleanup_sql =
    \\DELETE FROM eve_names WHERE category IN ('inventory_type', 'solar_system')
    \\    OR (category IS NULL AND id IN (SELECT skill_id FROM character_skills
    \\        UNION SELECT skill_id FROM character_queue UNION SELECT ship_type_id FROM character_state
    \\        UNION SELECT system_id FROM character_state)
    \\    AND id NOT IN (SELECT station_id FROM character_state WHERE station_id IS NOT NULL
    \\        UNION SELECT corporation_id FROM characters WHERE corporation_id IS NOT NULL
    \\        UNION SELECT alliance_id FROM characters WHERE alliance_id IS NOT NULL))
;

/// One column of a table's batch: its name, its SQL type, and how a row writes it.
const Column = struct {
    name: []const u8,
    sql_type: []const u8,
    /// The longest value it writes, in bytes.
    size_max: u32,
    /// An empty value is stored as NULL.
    nullable: bool = false,
    write: *const fn (row: *const Row, writer: *std.Io.Writer) std.Io.Writer.Error!void,
};

/// The longest f64 in Zig's scientific form: a sign, 17 digits, a point, e and -308.
const float_size_max: u32 = 24;
/// The longest schematic type in JSON, with a comma.
const schematic_type_size_max: u32 = "{\"type_id\":2147483647,\"quantity\":2147483647,\"input\":false},".len;

fn writeId(row: *const Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{d}", .{row.id});
}
fn writeName(row: *const Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll(row.nameSlice());
}
fn writeGroup(row: *const Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{d}", .{row.group});
}
fn writeCategory(row: *const Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{d}", .{row.category});
}
fn writePublished(row: *const Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeByte(if (row.published) 't' else 'f');
}
fn writeVolume(row: *const Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{e}", .{row.volume});
}
fn writeCapacity(row: *const Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{e}", .{row.capacity});
}
fn writeCycle(row: *const Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{d}", .{row.cycle_time});
}
fn writeSecurity(row: *const Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{e}", .{row.security});
}
fn writePackaged(row: *const Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
    // No size: nothing, which the statement reads as NULL.
    if (row.packaged_volume) |value| try w.print("{e}", .{value});
}
fn writeLimit(row: *const Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{d}", .{row.max_production_limit});
}
fn writeActivities(row: *const Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
    assert(row.id > 0);
    assert(row.unknown_activity_len <= row.unknown_activity.len);
    try w.writeByte('{');
    var first = true;
    for (&row.activities, 0..) |*activity, at| {
        if (!activity.present) continue;
        if (!first) try w.writeByte(',');
        first = false;
        const name = @as(tables.Activity, @fromBackingInt(@intCast(at))).file();
        try w.print("\"{s}\":{{\"time\":{d},\"materials\":", .{ name, activity.time });
        try writeItems(activity.materials[0..activity.materials_len], w);
        try w.writeAll(",\"products\":");
        try writeItems(activity.products[0..activity.products_len], w);
        try w.writeAll(",\"skills\":[");
        for (activity.skills[0..activity.skills_len], 0..) |skill, n| {
            if (n > 0) try w.writeByte(',');
            try w.print("{{\"type_id\":{d},\"level\":{d}}}", .{ skill.type_id, skill.level });
        }
        try w.writeAll("]}");
    }
    try w.writeByte('}');
}
fn writeRank(row: *const Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{d}", .{row.rank});
}
fn writePrimary(row: *const Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{d}", .{row.primary_attribute});
}
fn writeSecondary(row: *const Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{d}", .{row.secondary_attribute});
}
fn writeRequires(row: *const Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
    assert(row.id > 0);
    assert(row.rank >= 1 and row.rank <= tables.rank_max);
    try w.writeByte('[');
    for (row.requiresSlice(), 0..) |skill, n| {
        if (n > 0) try w.writeByte(',');
        try w.print("{{\"type_id\":{d},\"level\":{d}}}", .{ skill.type_id, skill.level });
    }
    try w.writeByte(']');
}
fn writeItems(items: []const records.Item, w: *std.Io.Writer) std.Io.Writer.Error!void {
    assert(items.len <= @max(records.materials_max, records.products_max));
    assert(w.buffer.len > 0);
    try w.writeByte('[');
    for (items, 0..) |item, n| {
        if (n > 0) try w.writeByte(',');
        try w.print("{{\"type_id\":{d},\"quantity\":{d}", .{ item.type_id, item.quantity });
        if (item.probability) |value| try w.print(",\"probability\":{e}", .{value});
        try w.writeByte('}');
    }
    try w.writeByte(']');
}
fn writeTypes(row: *const Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
    assert(row.id > 0);
    assert(row.types_len <= records.schematic_types_max);
    try w.writeByte('[');
    for (row.types[0..row.types_len], 0..) |item, at| {
        if (at > 0) try w.writeByte(',');
        try w.print("{{\"type_id\":{d},\"quantity\":{d},\"input\":{}}}", .{ item.type_id, item.quantity, item.input });
    }
    try w.writeByte(']');
}

/// The longest f32 in Zig's scientific form: a sign, 9 digits, a point, e and -45.
const float32_size_max: u32 = 16;
const item_size_max: u32 = "{\"type_id\":2147483647,\"quantity\":2147483647},".len;
const product_size_max: u32 = item_size_max + ",\"probability\":".len + float32_size_max;
const skill_size_max: u32 = "{\"type_id\":2147483647,\"level\":5},".len;
const activity_size_max: u32 = "\"research_material\":{\"time\":2147483647,\"materials\":[],\"products\":[],\"skills\":[]},".len +
    item_size_max * records.materials_max + product_size_max * records.products_max + skill_size_max * records.skills_max;
const activities_size_max: u32 = 2 + activity_size_max * tables.activity_count;

const id_column: Column = .{ .name = "id", .sql_type = "int4", .size_max = 10, .write = writeId };
const name_column: Column = .{ .name = "name", .sql_type = "text", .size_max = records.name_size_max, .write = writeName };

/// By `Table`, in its order: each table's columns, the key first.
const table_columns = [_][]const Column{
    &.{
        id_column,
        name_column,
        .{ .name = "group_id", .sql_type = "int4", .size_max = 10, .write = writeGroup },
        .{ .name = "published", .sql_type = "bool", .size_max = 1, .write = writePublished },
        .{ .name = "volume", .sql_type = "float8", .size_max = float_size_max, .write = writeVolume },
        .{ .name = "capacity", .sql_type = "float8", .size_max = float_size_max, .write = writeCapacity },
        .{ .name = "packaged_volume", .sql_type = "float8", .size_max = float_size_max, .nullable = true, .write = writePackaged },
    },
    &.{ id_column, name_column, .{ .name = "category_id", .sql_type = "int4", .size_max = 10, .write = writeCategory } },
    &.{ id_column, name_column },
    &.{
        id_column,
        name_column,
        .{ .name = "cycle_time", .sql_type = "int4", .size_max = 10, .write = writeCycle },
        .{ .name = "types", .sql_type = "jsonb", .size_max = 2 + schematic_type_size_max * records.schematic_types_max, .write = writeTypes },
    },
    &.{ id_column, name_column, .{ .name = "security", .sql_type = "float8", .size_max = float_size_max, .write = writeSecurity } },
    &.{
        id_column,
        .{ .name = "max_production_limit", .sql_type = "int4", .size_max = 10, .write = writeLimit },
        .{ .name = "activities", .sql_type = "jsonb", .size_max = activities_size_max, .write = writeActivities },
    },
    &.{
        id_column,
        .{ .name = "rank", .sql_type = "int2", .size_max = 2, .write = writeRank },
        .{ .name = "primary_attribute", .sql_type = "int2", .size_max = 3, .write = writePrimary },
        .{ .name = "secondary_attribute", .sql_type = "int2", .size_max = 3, .write = writeSecondary },
        .{ .name = "requires", .sql_type = "jsonb", .size_max = 2 + skill_size_max * tables.requires_max, .write = writeRequires },
    },
};

fn columns(comptime table: Table) []const Column {
    return table_columns[@backingInt(table)];
}

/// A table's batch statement: its columns as $1 to $n, then the release, the version and
/// whether this is the last batch.
fn upsertSql(comptime table: Table) []const u8 {
    const list = columns(table);
    // The key first: the conflict target and the delete's match.
    assert(std.mem.eql(u8, list[0].name, "id"));
    // Each column's end fits `Store.ends`.
    assert(list.len <= columns_max);
    var arrays: []const u8 = "";
    var names: []const u8 = "";
    var picks: []const u8 = "";
    var sets: []const u8 = "";
    for (list, 0..) |column, at| {
        const comma = if (at == 0) "" else ", ";
        // A nullable column's empty value is NULL; any other's is the value itself.
        const nulls = if (column.nullable) ", ''" else "";
        arrays = arrays ++ comma ++ std.fmt.comptimePrint("string_to_array($" ++ "{d}, chr({d}){s})::{s}[]", .{ at + 1, separator, nulls, column.sql_type });
        names = names ++ comma ++ column.name;
        // A record with no name is stored with none (NULL), as pages show an unread name;
        // a lone empty name reads back as no element, which unnest pads with NULL too.
        picks = picks ++ comma ++ (if (std.mem.eql(u8, column.name, "name")) "NULLIF(b.name, '')" else "b." ++ column.name);
        if (at > 0) sets = sets ++ (if (at == 1) "" else ", ") ++ column.name ++ " = EXCLUDED." ++ column.name;
    }
    const n = list.len;
    return std.fmt.comptimePrint(
        "WITH b AS (SELECT * FROM unnest({[arrays]s}) AS u({[names]s})), " ++
            "up AS (INSERT INTO {[table]s} ({[names]s}, release) SELECT {[picks]s}, ${[release]d} FROM b " ++
            "ON CONFLICT (id) DO UPDATE SET {[sets]s}, release = EXCLUDED.release RETURNING 1), " ++
            "gone AS (DELETE FROM {[table]s} WHERE ${[last]d} AND release <> ${[release]d} " ++
            "AND id NOT IN (SELECT b.id FROM b) RETURNING 1), " ++
            "noted AS (INSERT INTO sde_tables (name, version, release, loaded_at) " ++
            "SELECT '{[file]s}', ${[version]d}, ${[release]d}, now() WHERE ${[last]d} " ++
            "ON CONFLICT (name) DO UPDATE SET version = EXCLUDED.version, release = EXCLUDED.release, " ++
            "loaded_at = EXCLUDED.loaded_at RETURNING 1) " ++
            "SELECT (SELECT count(*) FROM up), (SELECT count(*) FROM gone), (SELECT count(*) FROM noted)",
        .{
            .arrays = arrays,
            .names = names,
            .picks = picks,
            .sets = sets,
            .table = table.sql(),
            .file = table.file(),
            .release = n + 1,
            .version = n + 2,
            .last = n + 3,
        },
    );
}

/// A batch statement's parameters: each column as text, the release and the version as
/// text, and whether the batch is the last.
fn upsertTypes(comptime table: Table) [columns(table).len + 3]query.Type {
    const count = columns(table).len;
    var list: [count + 3]query.Type = @splat(.text);
    list[count + 2] = .bool;
    return list;
}

const counts_types: []const query.Type = &.{ .int8, .int8, .int8 };

pub const UpsertTypes = query.Statement(upsertSql(.types), &upsertTypes(.types), counts_types);
pub const UpsertGroups = query.Statement(upsertSql(.groups), &upsertTypes(.groups), counts_types);
pub const UpsertCategories = query.Statement(upsertSql(.categories), &upsertTypes(.categories), counts_types);
pub const UpsertSchematics = query.Statement(upsertSql(.planet_schematics), &upsertTypes(.planet_schematics), counts_types);
pub const UpsertSystems = query.Statement(upsertSql(.solar_systems), &upsertTypes(.solar_systems), counts_types);
pub const UpsertBlueprints = query.Statement(upsertSql(.blueprints), &upsertTypes(.blueprints), counts_types);
pub const UpsertSkills = query.Statement(upsertSql(.type_dogma), &upsertTypes(.type_dogma), counts_types);

/// Each table's name and the version it was last loaded at.
pub const Versions = query.Statement("SELECT name, version FROM sde_tables", &.{}, &.{ .text, .text });

/// The longest text one batch writes: every column of every row at its longest.
fn textSizeMax(comptime table: Table) u32 {
    var row_size: u32 = 0;
    for (columns(table)) |column| row_size += column.size_max + 1;
    return row_size * table.batchRows();
}

pub const text_size_max: u32 = blk: {
    var largest: u32 = 0;
    for (std.enums.values(Table)) |table| largest = @max(largest, textSizeMax(table));
    break :blk largest;
};

comptime {
    // A batch's statement, with its SQL, release and version, fits one send buffer.
    for (std.enums.values(Table)) |table| {
        assert(textSizeMax(table) + upsertSql(table).len + 2 * index.token_size_max + 512 <= constants.postgres_send_size_max);
    }
    assert(batch_rows_max > 0);
}

pub const Error = query.Error || error{
    /// A row read back isn't a table name and a version within bounds.
    RowInvalid,
    /// A read returned more rows than it may.
    RowsTooMany,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

pub const StoreError = error{StoreFailed};

pub const Job = union(enum) {
    /// Reads each table's stored version into `versions`, by `Table`; a table never loaded
    /// is left empty.
    versions: *[tables.count]index.Token,
    batch: Batch,
};

pub const Batch = struct {
    table: Table,
    rows: []const Row,
    last: bool,
    release: []const u8,
    version: []const u8,
};

/// Generic over `Storage`: the driver, or a test's stand-in with `stopping` and `submit`.
pub fn Store(comptime Storage: type) type {
    return struct {
        const Self = @This();

        storage: *Storage,
        job: ?Job,
        query: query.Query,
        rows: u32,
        failure: ?Error,
        sqlstate: ?[5]u8,
        /// Each column's text, one after another; `ends` marks where each stops.
        text: [text_size_max]u8,
        ends: [columns_max]u32,
        release: index.Token,
        version: index.Token,

        pub fn init(self: *Self, storage: *Storage) void {
            self.storage = storage;
            self.job = null;
            self.rows = 0;
            self.failure = null;
            self.sqlstate = null;
            self.release = .{};
            self.version = .{};
            assert(!storage.stopping);
            assert(@intFromPtr(self.storage) == @intFromPtr(storage));
        }

        /// Hands `job` to the driver, or refuses it while one is out or the driver can't
        /// take it. A batch's rows are copied out before this returns.
        pub fn submit(self: *Self, job: Job, now: u64) error{Busy}!void {
            assert(now > 0);
            if (self.job != null or self.storage.stopping) return error.Busy;
            if (job == .batch) self.copyBatch(job.batch);
            self.rows = 0;
            self.failure = null;
            self.sqlstate = null;
            self.job = job;
            self.storage.submit(job_tag, .{ .context = self, .start = start, .receive = receive }, now) catch {
                self.job = null;
                return error.Busy;
            };
            assert(!self.storage.stopping);
        }

        pub fn busy(self: *const Self) bool {
            return self.job != null or self.storage.stopping;
        }

        /// The driver ended the job under `job_tag`: the rows read or written, or why it
        /// failed.
        pub fn onDone(self: *Self, done: driver.Done) StoreError!u32 {
            assert(done.tag == job_tag);
            assert(self.job != null);
            self.job = null;
            done.result catch |err| {
                if (err == error.ExchangeFailed) {
                    if (self.sqlstate) |state| {
                        std.log.warn("static data store: refused, SQLSTATE {s}", .{&state});
                    } else std.log.warn("static data store: {t}", .{self.failure.?});
                }
                return error.StoreFailed;
            };
            assert(self.failure == null);
            return self.rows;
        }

        /// Keeps the batch's release and version, which the index checked.
        fn keepNames(self: *Self, batch: Batch) void {
            assert(batch.release.len > 0 and batch.version.len > 0);
            self.release.set(batch.release) catch unreachable;
            self.version.set(batch.version) catch unreachable;
            assert(self.release.len == batch.release.len);
        }

        /// Writes each column of the batch's rows, separated, into `text`.
        fn copyBatch(self: *Self, batch: Batch) void {
            assert(batch.rows.len <= batch.table.batchRows());
            assert(self.job == null);
            self.keepNames(batch);
            var writer: std.Io.Writer = .fixed(&self.text);
            switch (batch.table) {
                inline else => |table| inline for (comptime columns(table), 0..) |column, at| {
                    // Every column of every row at its longest, each with its separator.
                    comptime assert(textSizeMax(table) <= text_size_max);
                    for (batch.rows, 0..) |*row, n| {
                        if (n > 0) writer.writeByte(separator) catch unreachable;
                        column.write(row, &writer) catch unreachable;
                    }
                    self.ends[at] = @intCast(writer.end);
                },
            }
            assert(writer.end <= text_size_max);
        }

        fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.rows == 0);
            self.query = self.startQuery(writer) catch |err| return self.fail(err);
            assert(writer.written().len > 0);
        }

        fn startQuery(self: *Self, writer: *wire.Writer) Error!query.Query {
            assert(self.job != null);
            assert(self.rows == 0);
            switch (self.job.?) {
                .versions => return query.startExtended(writer, Versions, &.{}),
                .batch => |batch| switch (batch.table) {
                    .types => return self.startUpsert(UpsertTypes, writer, batch),
                    .groups => return self.startUpsert(UpsertGroups, writer, batch),
                    .categories => return self.startUpsert(UpsertCategories, writer, batch),
                    .planet_schematics => return self.startUpsert(UpsertSchematics, writer, batch),
                    .solar_systems => return self.startUpsert(UpsertSystems, writer, batch),
                    .blueprints => return self.startUpsert(UpsertBlueprints, writer, batch),
                    .type_dogma => return self.startUpsert(UpsertSkills, writer, batch),
                },
            }
        }

        fn startUpsert(self: *Self, comptime S: type, writer: *wire.Writer, batch: Batch) Error!query.Query {
            const count = S.parameter_types.len - 3;
            assert(count <= self.ends.len);
            assert(self.ends[count - 1] <= text_size_max);
            var parameters: S.Parameters = undefined;
            var from: u32 = 0;
            inline for (0..count) |at| {
                parameters[at] = .{ .text = self.text[from..self.ends[at]] };
                from = self.ends[at];
            }
            parameters[count] = .{ .text = self.release.slice() };
            parameters[count + 1] = .{ .text = self.version.slice() };
            parameters[count + 2] = .{ .bool = batch.last };
            return query.startExtended(writer, S, &parameters);
        }

        fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.job != null);
            assert(self.failure == null);
            // Each job is one statement: nothing more is written after `start`.
            _ = writer;
            const step = self.query.receive(frame) catch |err| return self.fail(err);
            switch (step) {
                .pending => return .pending,
                .row => |row| {
                    var fields = row;
                    self.takeRow(&fields) catch |err| return self.fail(err);
                    return .pending;
                },
                .done => |outcome| {
                    if (outcome.sqlstate) |state| {
                        self.sqlstate = state;
                        return self.fail(error.QueryRefused);
                    }
                    return .{ .done = outcome.status };
                },
            }
        }

        fn takeRow(self: *Self, row: *query.Row) Error!void {
            assert(self.job != null);
            assert(self.rows <= tables.count + 1);
            switch (self.job.?) {
                .versions => |versions| {
                    assert(row.columns == 2);
                    if (self.rows == tables.count) return error.RowsTooMany;
                    const name = (try row.field()) orelse return error.RowInvalid;
                    const version = (try row.field()) orelse return error.RowInvalid;
                    const table = for (std.enums.values(Table)) |table| {
                        if (std.mem.eql(u8, table.file(), name)) break table;
                    } else return error.RowInvalid;
                    versions[@backingInt(table)].set(version) catch return error.RowInvalid;
                },
                .batch => |batch| {
                    assert(row.columns == 3);
                    if (self.rows == 1) return error.RowsTooMany;
                    const bytes = (try row.field()) orelse return error.RowInvalid;
                    const stored = query.decodeInt(i64, bytes) catch return error.RowInvalid;
                    if (stored != @as(i64, @intCast(batch.rows.len))) return error.RowInvalid;
                },
            }
            self.rows += 1;
        }

        fn fail(self: *Self, err: Error) error{ExchangeFailed} {
            assert(self.failure == null);
            assert(self.job != null);
            self.failure = err;
            return error.ExchangeFailed;
        }
    };
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const Backend = @import("../tokens/test_backend.zig").Backend;

const TestStorage = struct {
    stopping: bool = false,
    full: bool = false,
    exchange: ?driver.Exchange = null,

    pub fn submit(self: *TestStorage, tag: u64, exchange: driver.Exchange, now: u64) driver.SubmitError!void {
        assert(tag == job_tag and now > 0);
        if (self.full) return error.QueueFull;
        assert(self.exchange == null);
        self.exchange = exchange;
    }
};

const Run = struct {
    storage: TestStorage = .{},
    store: Store(TestStorage) = undefined,
    buffer: [constants.postgres_send_size_max]u8 = undefined,
    writer: wire.Writer = undefined,

    fn begin(run: *Run, job: Job) !void {
        try run.store.submit(job, 1);
        const exchange = run.storage.exchange.?;
        run.writer = .init(&run.buffer);
        try exchange.start(exchange.context, &run.writer);
    }

    fn feed(run: *Run, backend: *const Backend) error{ExchangeFailed}!driver.Exchange.Step {
        const exchange = run.storage.exchange.?;
        return backend.feed(exchange.context, exchange.receive, &run.writer);
    }

    fn done(run: *Run, result: driver.JobError!void) StoreError!u32 {
        run.storage.exchange = null;
        return run.store.onDone(.{ .tag = job_tag, .result = result });
    }
};

const static = struct {
    var run: Run = .{};
    var rows: [batch_rows_max]Row = undefined;
};

fn written(run: *const Run, text: []const u8) bool {
    return std.mem.find(u8, run.writer.written(), text) != null;
}

fn countsRow(backend: *Backend, values: [3]i64) void {
    var body: [2 + 3 * 12]u8 = undefined;
    std.mem.writeInt(i16, body[0..2], 3, .big);
    for (values, 0..) |value, at| {
        std.mem.writeInt(i32, body[2 + at * 12 ..][0..4], 8, .big);
        std.mem.writeInt(i64, body[6 + at * 12 ..][0..8], value, .big);
    }
    backend.message('D', &body);
}

fn textRow(backend: *Backend, a: []const u8, b: []const u8) void {
    var body: [128]u8 = undefined;
    std.mem.writeInt(i16, body[0..2], 2, .big);
    std.mem.writeInt(i32, body[2..6], @intCast(a.len), .big);
    @memcpy(body[6..][0..a.len], a);
    std.mem.writeInt(i32, body[6 + a.len ..][0..4], @intCast(b.len), .big);
    @memcpy(body[10 + a.len ..][0..b.len], b);
    backend.message('D', body[0 .. 10 + a.len + b.len]);
}

test "static data store: a batch writes each column, separated, and its last flag" {
    const run = &static.run;
    run.* = .{};
    run.store.init(&run.storage);
    var seen: records.Seen = .empty;
    try records.parse(.types, "{\"_key\":587,\"groupID\":25,\"name\":\"Rifter\",\"published\":true,\"volume\":27289}", &static.rows[0], &seen);
    try records.parse(.types, "{\"_key\":588,\"groupID\":25,\"name\":\"Reaper\"}", &static.rows[1], &seen);
    try run.begin(.{ .batch = .{ .table = .types, .rows = static.rows[0..2], .last = true, .release = "3142455", .version = "v1" } });
    try testing.expect(written(run, "587\x1f588"));
    try testing.expect(written(run, "Rifter\x1fReaper"));
    try testing.expect(written(run, "t\x1ff"));
    try testing.expect(written(run, "2.7289e4\x1f0e0"));
    // The Reaper's record gives no size, so its packaged size is empty: NULL.
    // Its parameter is 9 bytes long: the Rifter's size and the separator.
    try testing.expect(written(run, "\x00\x00\x00\x092.7289e4\x1f\x00"));
    try testing.expect(written(run, "string_to_array($7, chr(31), '')::float8[]"));
    try testing.expect(written(run, "string_to_array($6, chr(31))::float8[]"));
    try testing.expect(written(run, "INSERT INTO sde_types (id, name, group_id, published, volume, capacity, packaged_volume, release)"));
    var backend: Backend = .{};
    backend.head(&.{ @backingInt(query.Type.int8), @backingInt(query.Type.int8), @backingInt(query.Type.int8) });
    countsRow(&backend, .{ 2, 5, 1 });
    backend.end("SELECT 1\x00");
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&backend));
    try testing.expectEqual(@as(u32, 1), try run.done({}));
    // A count that isn't the batch's is refused.
    try run.begin(.{ .batch = .{ .table = .types, .rows = static.rows[0..2], .last = false, .release = "1", .version = "v" } });
    backend = .{};
    backend.head(&.{ @backingInt(query.Type.int8), @backingInt(query.Type.int8), @backingInt(query.Type.int8) });
    countsRow(&backend, .{ 1, 0, 0 });
    try testing.expectError(error.ExchangeFailed, run.feed(&backend));
    try testing.expectError(error.StoreFailed, run.done(error.ExchangeFailed));
}

test "static data store: a blueprint's activities are written as JSON, each list whole" {
    const run = &static.run;
    run.* = .{};
    run.store.init(&run.storage);
    var seen: records.Seen = .empty;
    try records.parse(.blueprints, records.blueprint_691, &static.rows[0], &seen);
    try records.parse(.blueprints, records.blueprint_46209, &static.rows[1], &seen);
    try run.begin(.{ .batch = .{ .table = .blueprints, .rows = static.rows[0..2], .last = false, .release = "1", .version = "v" } });
    try testing.expect(written(run, "691\x1f46209"));
    try testing.expect(written(run, "30\x1f1000"));
    try testing.expect(written(run, "{\"manufacturing\":{\"time\":6000,\"materials\":[{\"type_id\":34,\"quantity\":32000}," ++
        "{\"type_id\":35,\"quantity\":6000},{\"type_id\":36,\"quantity\":2500},{\"type_id\":37,\"quantity\":500}]," ++
        "\"products\":[{\"type_id\":587,\"quantity\":1}],\"skills\":[{\"type_id\":3380,\"level\":1}]},"));
    try testing.expect(written(run, "\"products\":[{\"type_id\":11372,\"quantity\":1,\"probability\":3e-1}"));
    try testing.expect(written(run, "\"copying\":{\"time\":4800,\"materials\":[],\"products\":[],\"skills\":[]}"));
    try testing.expect(written(run, "}\x1f{\"reaction\":{\"time\":10800,"));
    try testing.expect(written(run, "INSERT INTO sde_blueprints (id, max_production_limit, activities, release)"));
}

test "static data store: a batch of blueprints at every bound fits its statement" {
    // Each table's batch at its longest fits one send buffer (checked at compile time);
    // here the longest blueprint is written for real and measured against its bound.
    const row = &static.rows[0];
    row.* = .{ .id = records.id_max, .keyed = true, .max_production_limit = records.id_max };
    for (&row.activities) |*activity| {
        activity.* = .{ .present = true, .time = records.id_max, .materials_len = records.materials_max, .products_len = records.products_max, .skills_len = records.skills_max };
        @memset(&activity.materials, .{ .type_id = records.id_max, .quantity = records.id_max });
        @memset(&activity.products, .{ .type_id = records.id_max, .quantity = records.id_max, .probability = 1.1754944e-38 });
        @memset(&activity.skills, .{ .type_id = records.id_max, .level = 5 });
    }
    var text: [activities_size_max + 1]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&text);
    try writeActivities(row, &writer);
    try testing.expect(writer.end <= activities_size_max);
    try testing.expect(writer.end > activities_size_max - 128 * tables.activity_count);
}

test "static data store: a skill's requires is written whole, at its longest within bound" {
    const row = &static.rows[0];
    var seen: records.Seen = .empty;
    try records.parse(.type_dogma, records.dogma_24625, row, &seen);
    var text: [2 + skill_size_max * tables.requires_max]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&text);
    try writeRequires(row, &writer);
    try testing.expectEqualStrings("[{\"type_id\":3387,\"level\":4},{\"type_id\":3380,\"level\":5}]", writer.buffered());
    row.requires_len = tables.requires_max;
    @memset(&row.requires, .{ .type_id = records.id_max, .level = 5 });
    writer = .fixed(&text);
    try writeRequires(row, &writer);
    try testing.expect(writer.end > text.len - tables.requires_max);
    try testing.expect(std.mem.find(u8, comptime upsertSql(.type_dogma), "INSERT INTO sde_skills (id, rank, primary_attribute, secondary_attribute, requires, release)") != null);
}

test "static data store: versions are read by table name, and a stranger refused" {
    const run = &static.run;
    run.* = .{};
    run.store.init(&run.storage);
    var versions: [tables.count]index.Token = @splat(.{});
    try run.begin(.{ .versions = &versions });
    var backend: Backend = .{};
    backend.head(&.{ @backingInt(query.Type.text), @backingInt(query.Type.text) });
    textRow(&backend, "mapSolarSystems", "abc");
    backend.end("SELECT 1\x00");
    _ = try run.feed(&backend);
    try testing.expectEqual(@as(u32, 1), try run.done({}));
    try testing.expectEqualStrings("abc", versions[@backingInt(Table.solar_systems)].slice());
    try testing.expectEqual(@as(u32, 0), versions[@backingInt(Table.types)].len);
    for ([_][2][]const u8{ .{ "dogma", "v" }, .{ "types", "" }, .{ "types", "a b" } }) |pair| {
        try run.begin(.{ .versions = &versions });
        backend = .{};
        backend.head(&.{ @backingInt(query.Type.text), @backingInt(query.Type.text) });
        textRow(&backend, pair[0], pair[1]);
        try testing.expectError(error.ExchangeFailed, run.feed(&backend));
        try testing.expectError(error.StoreFailed, run.done(error.ExchangeFailed));
    }
}

test "static data store: a schematic's types go as JSON, and a lone empty name is kept" {
    const run = &static.run;
    run.* = .{};
    run.store.init(&run.storage);
    var seen: records.Seen = .empty;
    try records.parse(.planet_schematics, "{\"_key\":65,\"cycleTime\":1800,\"types\":{\"9828\":{\"isInput\":true,\"quantity\":10}}}", &static.rows[0], &seen);
    try run.begin(.{ .batch = .{ .table = .planet_schematics, .rows = static.rows[0..1], .last = false, .release = "1", .version = "v" } });
    try testing.expect(written(run, "[{\"type_id\":9828,\"quantity\":10,\"input\":true}]"));
    try testing.expect(written(run, "NULLIF(b.name, '')"));
    try testing.expect(run.store.busy());
    try testing.expectError(error.Busy, run.store.submit(.{ .versions = undefined }, 1));
}
