//! Fuzz targets for the static data readers (`cc.sde.records` and `cc.sde.stream`).
//!
//! records: each iteration draws a record of any table from a model: its key under
//! either name, a name as a string or an object of languages (with escapes), each field
//! the table reads or not, unknown members between them, a schematic's types keyed or in
//! an array, a blueprint's activities (unknown ones between them) with their materials,
//! products, chances and skills, members in any order and space anywhere JSON allows. Written clean, the
//! reader must give back exactly the model's row. Then the same record is broken one
//! way: a named fault (no key, a name past its bound, too many types, a negative volume,
//! too many materials)
//! must give its named error, and a cut at any byte or one byte changed must give an
//! error or a row inside every bound.
//!
//! stream: each iteration draws a few records and sends them as a reply, plain or gzip,
//! in one batch or across several. Whole, every record must reach the loop in order, the
//! last batch once. Cut short or with one byte changed, the stream must fail with no last
//! batch, or (a changed byte gzip doesn't check, such as its time) give the same records.
//!
//! The run fails with `error.LimitMissed` unless each named fault came up and streams
//! both failed and passed. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const records = cc.sde.records;
const tables = cc.sde.tables;
const stream_type = cc.sde.stream;
const Table = tables.Table;

pub const Error = error{ Mismatch, LimitMissed };

const Fault = enum(u8) { no_key, long_name, many_types, negative, many_materials, bad_rank };

const line_size_max: u32 = 8192;
/// Items a drawn activity's list holds at most. Reason: the bounds are unit-tested; short
/// lists keep the record inside `line_size_max`.
const list_draw_max: u32 = 3;
/// Stream iterations are slower (each compresses its body): one in this many.
const stream_share: u32 = 50;
const stream_records_max: u32 = 24;

const Counts = struct {
    iterations: u32 = 0,
    kept: u32 = 0,
    faults: [std.enums.values(Fault).len]u32 = @splat(0),
    streams_passed: u32 = 0,
    streams_failed: u32 = 0,
};

const State = struct {
    model: records.Row = .{},
    line: [line_size_max]u8 = undefined,
    broken: [line_size_max]u8 = undefined,
    row: records.Row = .{},
    reply: [stream_records_max * 128 + 512]u8 = undefined,
    text: [stream_records_max * 128]u8 = undefined,
    window: [std.compress.flate.max_window_len]u8 = undefined,
    stream: stream_type.Stream = .{},
};

fn space(random: std.Random, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (random.uintLessThan(u8, 4) == 0) try w.writeAll(" \n\t");
    assert(w.end <= w.buffer.len);
}

/// A member name and its colon, with space around as JSON allows.
fn member(random: std.Random, w: *std.Io.Writer, first: *bool, name: []const u8) std.Io.Writer.Error!void {
    assert(name.len > 0);
    if (!first.*) try w.writeByte(',');
    first.* = false;
    try space(random, w);
    try w.print("\"{s}\"", .{name});
    try space(random, w);
    try w.writeByte(':');
    try space(random, w);
}

fn pick(random: std.Random, names: tables.Names) []const u8 {
    assert(names.len > 0);
    return names[random.uintLessThan(usize, names.len)];
}

/// A name the reader keeps: printable ASCII, some written as escapes.
fn drawName(random: std.Random, model: *records.Row) void {
    model.name_len = random.uintLessThan(u32, 24);
    if (random.uintLessThan(u8, 16) == 0) model.name_len = records.name_size_max;
    for (model.name[0..model.name_len]) |*byte| byte.* = 0x20 + random.uintLessThan(u8, 0x5f);
    assert(model.name_len <= records.name_size_max);
}

fn writeName(random: std.Random, w: *std.Io.Writer, model: *const records.Row) std.Io.Writer.Error!void {
    const object = random.boolean();
    if (object) try w.writeAll("{\"de\":\"x\",\"en\":");
    try w.writeByte('"');
    for (model.nameSlice()) |byte| switch (byte) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        'A' => try w.writeAll("\\u0041"),
        else => try w.writeByte(byte),
    };
    try w.writeByte('"');
    if (object) try w.writeAll(",\"fr\":{\"a\":[1]}}");
}

fn writeTypes(random: std.Random, w: *std.Io.Writer, model: *const records.Row, count: u32) std.Io.Writer.Error!void {
    assert(count <= records.schematic_types_max + 1);
    const keyed = random.boolean();
    try w.writeByte(if (keyed) '{' else '[');
    for (0..count) |at| {
        if (at > 0) try w.writeByte(',');
        const item = if (at < model.types_len) model.types[at] else records.SchematicType{ .type_id = 99, .quantity = 1, .input = false };
        if (keyed) try w.print("\"{d}\":", .{item.type_id});
        try w.writeByte('{');
        if (!keyed) try w.print("\"{s}\":{d},", .{ pick(random, tables.schematic_type_key), item.type_id });
        try w.print("\"quantity\":{d},\"isInput\":{},\"x\":null}}", .{ item.quantity, item.input });
    }
    try w.writeByte(if (keyed) '}' else ']');
}

/// Draws the model's row for `table`: the key, and each field the table reads or not.
fn drawModel(random: std.Random, table: Table, model: *records.Row) void {
    model.* = .{};
    model.id = 1 + random.uintLessThan(u32, records.id_max);
    for (table.fields()) |field| {
        if (random.uintLessThan(u8, 5) == 0) continue;
        switch (field) {
            .name => drawName(random, model),
            .group => model.group = 1 + random.uintLessThan(u32, 100_000),
            .category => model.category = 1 + random.uintLessThan(u32, 100),
            .published => model.published = random.boolean(),
            .volume => model.volume = @floatFromInt(random.uintLessThan(u32, 1_000_000)),
            .capacity => model.capacity = @as(f64, @floatFromInt(random.uintLessThan(u32, 1000))) / 4,
            .cycle_time => model.cycle_time = 1 + random.uintLessThan(u32, 100_000),
            .security => model.security = @as(f64, @floatFromInt(random.uintLessThan(u32, 21))) / 10 - 1,
            .packaged_volume => model.packaged_volume = @floatFromInt(random.uintLessThan(u32, 100_000)),
            .max_production_limit => model.max_production_limit = 1 + random.uintLessThan(u32, 1_000_000),
            .activities => drawActivities(random, model),
            .dogma_attributes => drawDogma(random, model),
            .schematic_types => {
                model.types_len = random.uintLessThan(u32, records.schematic_types_max + 1);
                for (model.types[0..model.types_len], 0..) |*item, at| {
                    item.* = .{ .type_id = @intCast(at + 1), .quantity = 1 + random.uintLessThan(u32, 1000), .input = random.boolean() };
                }
            },
        }
    }
    assert(model.id > 0);
}

/// A skill (a rank, two attributes, up to six needed skills) or, one time in four, a type
/// with no rank, whose record reads as the placeholder.
fn drawDogma(random: std.Random, model: *records.Row) void {
    assert(model.rank == 0);
    if (random.uintLessThan(u8, 4) == 0) return;
    model.rank = 1 + random.uintLessThan(u8, tables.rank_max);
    model.primary_attribute = @intCast(tables.attribute_first + random.uintAtMost(u32, tables.attribute_last - tables.attribute_first));
    model.secondary_attribute = @intCast(tables.attribute_first + random.uintAtMost(u32, tables.attribute_last - tables.attribute_first));
    model.requires_len = random.uintAtMost(u8, tables.requires_max);
    for (model.requires[0..model.requires_len]) |*skill| {
        skill.* = .{ .type_id = 1 + random.uintLessThan(u32, records.id_max), .level = 1 + random.uintLessThan(u8, 5) };
    }
    assert(model.rank <= tables.rank_max);
}

/// The model's dogma as the export writes it: each value a float, the attributes in a
/// random order among one the reader skips.
fn writeDogma(random: std.Random, w: *std.Io.Writer, model: *const records.Row) std.Io.Writer.Error!void {
    assert(model.requires_len <= tables.requires_max);
    assert(model.rank > 0 or model.requires_len == 0);
    var pairs: [3 + 2 * tables.requires_max + 1][2]u32 = undefined;
    var count: u32 = 0;
    pairs[count] = .{ 9, 1 };
    count += 1;
    if (model.rank > 0) {
        pairs[count] = .{ tables.attribute_rank, model.rank };
        pairs[count + 1] = .{ tables.attribute_primary, model.primary_attribute };
        pairs[count + 2] = .{ tables.attribute_secondary, model.secondary_attribute };
        count += 3;
    }
    for (model.requires[0..model.requires_len], 0..) |skill, at| {
        pairs[count] = .{ tables.attribute_required_skills[at], skill.type_id };
        pairs[count + 1] = .{ tables.attribute_required_levels[at], skill.level };
        count += 2;
    }
    random.shuffle([2]u32, pairs[0..count]);
    try w.writeByte('[');
    for (pairs[0..count], 0..) |pair, at| {
        try w.print("{s}{{\"attributeID\":{d},\"value\":{d}.0}}", .{ if (at == 0) "" else ",", pair[0], pair[1] });
    }
    try w.writeByte(']');
}

fn drawActivities(random: std.Random, model: *records.Row) void {
    assert(model.id > 0);
    for (&model.activities) |*activity| {
        if (random.boolean()) continue;
        activity.* = .{ .present = true, .time = random.uintLessThan(u32, 10_800_000) };
        activity.materials_len = random.uintLessThan(u32, list_draw_max + 1);
        for (activity.materials[0..activity.materials_len]) |*item| {
            item.* = .{ .type_id = 1 + random.uintLessThan(u32, 100_000), .quantity = 1 + random.uintLessThan(u32, 80_000_000) };
        }
        activity.products_len = random.uintLessThan(u32, list_draw_max + 1);
        for (activity.products[0..activity.products_len]) |*item| {
            const chance: ?f32 = if (random.boolean()) @as(f32, @floatFromInt(random.uintLessThan(u32, 101))) / 100 else null;
            item.* = .{ .type_id = 1 + random.uintLessThan(u32, 100_000), .quantity = 1 + random.uintLessThan(u32, 5_000), .probability = chance };
        }
        activity.skills_len = random.uintLessThan(u32, list_draw_max + 1);
        for (activity.skills[0..activity.skills_len]) |*skill| {
            skill.* = .{ .type_id = 1 + random.uintLessThan(u32, 100_000), .level = random.uintLessThan(u8, 6) };
        }
    }
    assert(model.unknown_activity_len == 0);
}

/// A blueprint's activities as the export writes them, an unknown one among them at times.
fn writeActivities(random: std.Random, w: *std.Io.Writer, model: *const records.Row) std.Io.Writer.Error!void {
    assert(model.id > 0);
    assert(model.activities.len == tables.activity_count);
    var first = true;
    try w.writeByte('{');
    if (random.uintLessThan(u8, 4) == 0) {
        try member(random, w, &first, "tinkering");
        try w.writeAll("{\"time\":-1,\"materials\":[{\"typeID\":0}]}");
    }
    for (&model.activities, 0..) |*activity, at| {
        if (!activity.present) continue;
        try member(random, w, &first, @as(tables.Activity, @fromBackingInt(@intCast(at))).file());
        var inner = true;
        try w.writeByte('{');
        try member(random, w, &inner, "time");
        try w.print("{d}", .{activity.time});
        if (activity.materials_len > 0 or random.boolean()) {
            try member(random, w, &inner, "materials");
            try writeItems(random, w, activity.materials[0..activity.materials_len]);
        }
        if (activity.products_len > 0 or random.boolean()) {
            try member(random, w, &inner, "products");
            try writeItems(random, w, activity.products[0..activity.products_len]);
        }
        if (activity.skills_len > 0) {
            try member(random, w, &inner, "skills");
            try w.writeByte('[');
            for (activity.skills[0..activity.skills_len], 0..) |skill, n| {
                if (n > 0) try w.writeByte(',');
                try w.print("{{\"level\":{d},\"typeID\":{d}}}", .{ skill.level, skill.type_id });
            }
            try w.writeByte(']');
        }
        try w.writeByte('}');
    }
    try space(random, w);
    try w.writeByte('}');
}

fn writeItems(random: std.Random, w: *std.Io.Writer, items: []const records.Item) std.Io.Writer.Error!void {
    assert(items.len <= records.products_max);
    assert(w.buffer.len > 0);
    try w.writeByte('[');
    for (items, 0..) |item, n| {
        if (n > 0) try w.writeByte(',');
        try space(random, w);
        if (item.probability) |chance| {
            try w.print("{{\"probability\":{d},\"quantity\":{d},\"typeID\":{d}}}", .{ chance, item.quantity, item.type_id });
        } else if (random.boolean()) {
            try w.print("{{\"quantity\":{d},\"typeID\":{d}}}", .{ item.quantity, item.type_id });
        } else {
            try w.print("{{\"typeID\":{d},\"x\":[1],\"quantity\":{d}}}", .{ item.type_id, item.quantity });
        }
    }
    try w.writeByte(']');
}

/// Writes the model as one record, with `fault` breaking it one way, or none.
fn writeRecord(random: std.Random, w: *std.Io.Writer, table: Table, model: *const records.Row, fault: ?Fault) std.Io.Writer.Error!void {
    assert(model.id > 0);
    var first = true;
    try w.writeByte('{');
    if (fault != .no_key) {
        try member(random, w, &first, pick(random, table.key()));
        try w.print("{d}", .{model.id});
    }
    if (random.boolean()) {
        try member(random, w, &first, "unknown");
        try w.writeAll("[{\"a\":\"}\"},2.5e3,null]");
    }
    if (fault == .long_name) {
        try member(random, w, &first, "name");
        try w.writeByte('"');
        for (0..records.name_size_max + 1) |_| try w.writeByte('n');
        try w.writeByte('"');
    }
    if (fault == .negative) {
        try member(random, w, &first, "volume");
        try w.writeAll("-0.5");
    }
    if (fault == .many_materials) {
        try member(random, w, &first, "activities");
        try w.writeAll("{\"manufacturing\":{\"materials\":[");
        for (0..records.materials_max + 1) |n| try w.print("{s}{{\"typeID\":{d},\"quantity\":1}}", .{ if (n == 0) "" else ",", n + 1 });
        try w.writeAll("]}}");
    }
    if (fault == .bad_rank) {
        try member(random, w, &first, "dogmaAttributes");
        try w.writeAll("[{\"attributeID\":275,\"value\":17.0},{\"attributeID\":180,\"value\":165.0},{\"attributeID\":181,\"value\":165.0}]");
    }
    if (fault == .many_types) {
        try member(random, w, &first, "types");
        try writeTypes(random, w, model, records.schematic_types_max + 1);
    }
    try writeFields(random, w, table, model, &first);
    try space(random, w);
    try w.writeByte('}');
}

fn writeFields(random: std.Random, w: *std.Io.Writer, table: Table, model: *const records.Row, first: *bool) std.Io.Writer.Error!void {
    assert(model.id > 0);
    assert(model.types_len <= records.schematic_types_max);
    for (table.fields()) |field| {
        const set = switch (field) {
            .name => model.name_len > 0,
            .group => model.group > 0,
            .category => model.category > 0,
            .published => model.published,
            .volume => model.volume > 0,
            .capacity => model.capacity > 0,
            .cycle_time => model.cycle_time > 0,
            .security => model.security != 0,
            .schematic_types => model.types_len > 0,
            .packaged_volume => model.packaged_volume != null,
            .max_production_limit => model.max_production_limit > 0,
            .activities => true,
            .dogma_attributes => model.rank > 0 or random.boolean(),
        };
        if (!set) continue;
        try member(random, w, first, pick(random, field.names()));
        switch (field) {
            .name => try writeName(random, w, model),
            .group => try w.print("{d}", .{model.group}),
            .category => try w.print("{d}", .{model.category}),
            .published => try w.writeAll("true"),
            .volume => try w.print("{d}", .{model.volume}),
            .capacity => try w.print("{e}", .{model.capacity}),
            .cycle_time => try w.print("{d}", .{model.cycle_time}),
            .security => try w.print("{d}", .{model.security}),
            .schematic_types => try writeTypes(random, w, model, model.types_len),
            .packaged_volume => try w.print("{d}", .{model.packaged_volume.?}),
            .max_production_limit => try w.print("{d}", .{model.max_production_limit}),
            .activities => try writeActivities(random, w, model),
            .dogma_attributes => try writeDogma(random, w, model),
        }
    }
}

fn same(table: Table, a: *const records.Row, b: *const records.Row) bool {
    assert(a.types_len <= records.schematic_types_max);
    assert(b.types_len <= records.schematic_types_max);
    // Only a skill's dogma is kept: any other type reads as the placeholder.
    const id = if (table == .type_dogma and b.rank == 0) 0 else b.id;
    if (a.id != id or a.rank != b.rank or a.primary_attribute != b.primary_attribute) return false;
    if (a.secondary_attribute != b.secondary_attribute or a.requires_len != b.requires_len) return false;
    for (a.requiresSlice(), b.requiresSlice()) |x, y| if (!std.meta.eql(x, y)) return false;
    if (a.group != b.group or a.group != b.group or a.category != b.category or a.published != b.published) return false;
    if (a.volume != b.volume or a.capacity != b.capacity or a.cycle_time != b.cycle_time or a.security != b.security) return false;
    if (!std.mem.eql(u8, a.nameSlice(), b.nameSlice()) or a.types_len != b.types_len) return false;
    for (a.types[0..a.types_len], b.types[0..b.types_len]) |x, y| if (!std.meta.eql(x, y)) return false;
    if (a.max_production_limit != b.max_production_limit) return false;
    for (&a.activities, &b.activities) |*x, *y| if (!sameActivity(x, y)) return false;
    // The model is what was written: a type written with a size and no packaged size is
    // read as packed at its size.
    const packaged = b.packaged_volume orelse (if (b.volume > 0) b.volume else null);
    return std.meta.eql(a.packaged_volume, packaged);
}

fn sameActivity(a: *const records.BlueprintActivity, b: *const records.BlueprintActivity) bool {
    assert(a.materials_len <= records.materials_max and b.materials_len <= records.materials_max);
    assert(a.skills_len <= records.skills_max and b.skills_len <= records.skills_max);
    if (a.present != b.present) return false;
    if (!a.present) return true;
    if (a.time != b.time or a.materials_len != b.materials_len or a.products_len != b.products_len or a.skills_len != b.skills_len) return false;
    for (a.materials[0..a.materials_len], b.materials[0..b.materials_len]) |x, y| if (!std.meta.eql(x, y)) return false;
    for (a.products[0..a.products_len], b.products[0..b.products_len]) |x, y| if (!std.meta.eql(x, y)) return false;
    for (a.skills[0..a.skills_len], b.skills[0..b.skills_len]) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

fn withinBounds(row: *const records.Row) bool {
    if (row.rank > tables.rank_max or row.requires_len > tables.requires_max) return false;
    if (row.rank > 0 and (row.primary_attribute < tables.attribute_first or row.secondary_attribute > tables.attribute_last)) return false;
    for (row.requiresSlice()) |skill| if (skill.level < 1 or skill.level > 5 or skill.type_id == 0) return false;
    return row.keyed and row.id <= records.id_max and row.name_len <= records.name_size_max and
        row.types_len <= records.schematic_types_max and activitiesWithin(row);
}

fn activitiesWithin(row: *const records.Row) bool {
    for (&row.activities) |*activity| {
        if (activity.materials_len > records.materials_max or activity.products_len > records.products_max) return false;
        if (activity.skills_len > records.skills_max or activity.time > records.id_max) return false;
        for (activity.skills[0..activity.skills_len]) |skill| if (skill.level > 5) return false;
        for (activity.products[0..activity.products_len]) |item| {
            if (item.probability) |chance| if (!(chance >= 0 and chance <= 1)) return false;
        }
    }
    return row.unknown_activity_len <= row.unknown_activity.len;
}

fn stepRecord(random: std.Random, state: *State, counts: *Counts) Error!void {
    const values = std.enums.values(Table);
    const table = values[random.uintLessThan(usize, values.len)];
    drawModel(random, table, &state.model);
    var writer: std.Io.Writer = .fixed(&state.line);
    writeRecord(random, &writer, table, &state.model, null) catch return error.Mismatch;
    const line = writer.buffered();
    var seen: records.Seen = .empty;
    records.parse(table, line, &state.row, &seen) catch return error.Mismatch;
    if (!same(table, &state.row, &state.model)) return error.Mismatch;
    counts.kept += 1;
    try stepFault(random, state, counts, table);
    // A cut or a changed byte: an error, or a row inside every bound.
    const length: u32 = @intCast(line.len);
    @memcpy(state.broken[0..length], line);
    const at = random.uintLessThan(u32, length);
    const cut = random.boolean();
    if (!cut) state.broken[at] = random.int(u8);
    const text = if (cut) state.broken[0..at] else state.broken[0..length];
    records.parse(table, text, &state.row, &seen) catch return;
    if (!withinBounds(&state.row)) return error.Mismatch;
}

fn stepFault(random: std.Random, state: *State, counts: *Counts, table: Table) Error!void {
    const fault: Fault = switch (table) {
        .types => if (random.boolean()) .negative else .no_key,
        .planet_schematics => if (random.boolean()) .many_types else .long_name,
        .blueprints => if (random.boolean()) .many_materials else .no_key,
        .type_dogma => if (random.boolean()) .bad_rank else .no_key,
        else => if (random.boolean()) .no_key else .long_name,
    };
    const expected: records.Error = switch (fault) {
        .no_key => error.KeyInvalid,
        .long_name => error.NameInvalid,
        .many_types => error.TypesTooMany,
        .negative => error.FieldInvalid,
        .many_materials => error.MaterialsTooMany,
        .bad_rank => error.FieldInvalid,
    };
    var writer: std.Io.Writer = .fixed(&state.broken);
    writeRecord(random, &writer, table, &state.model, fault) catch return error.Mismatch;
    var seen: records.Seen = .empty;
    if (records.parse(table, writer.buffered(), &state.row, &seen)) |_| {
        return error.Mismatch;
    } else |err| if (err != expected) return error.Mismatch;
    counts.faults[@backingInt(fault)] += 1;
}

/// Keeps each batch's IDs, as the loop would.
const Taker = struct {
    var ids: [stream_records_max]u32 = undefined;
    var count: u32 = 0;
    var lasts: u32 = 0;

    fn take(stream: *stream_type.Stream) stream_type.Error!void {
        assert(stream.handed <= stream_type.batch_rows_max);
        for (stream.rows[0..stream.handed]) |row| {
            if (count == ids.len) return error.RecordsTooMany;
            ids[count] = row.id;
            count += 1;
        }
        lasts += @intFromBool(stream.last);
    }
};

fn stepStream(random: std.Random, state: *State, counts: *Counts) Error!void {
    const count = random.uintLessThan(u32, stream_records_max + 1);
    var expected: [stream_records_max]u32 = undefined;
    var body: std.Io.Writer = .fixed(&state.text);
    for (0..count) |at| {
        expected[at] = @intCast(at + 1 + random.uintLessThan(u32, 1000) * stream_records_max);
        body.print("{{\"_key\":{d},\"name\":\"c{d}\"}}\n", .{ expected[at], at }) catch return error.Mismatch;
    }
    var reply: std.Io.Writer = .fixed(&state.reply);
    reply.writeAll("HTTP/1.1 200 OK\r\nETag: \"x\"\r\n\r\n") catch return error.Mismatch;
    const head_len = reply.end;
    const gzip = random.boolean();
    if (gzip) {
        var compress = std.compress.flate.Compress.init(&reply, &state.window, .gzip, .default) catch return error.Mismatch;
        compress.writer.writeAll(body.buffered()) catch return error.Mismatch;
        compress.finish() catch return error.Mismatch;
    } else reply.writeAll(body.buffered()) catch return error.Mismatch;
    const whole = reply.buffered();
    const broken = random.uintLessThan(u8, 3) != 0 and whole.len > head_len + 1;
    var text = whole;
    if (broken) {
        // Past the body's first byte: an empty body is an empty table, refused unbroken too.
        const at = head_len + 1 + random.uintLessThan(usize, whole.len - head_len - 1);
        if (random.boolean()) text = whole[0..at] else state.reply[at] ^= @as(u8, 1) << random.int(u3);
    }
    try runStream(state, text, expected[0..count], broken, gzip, counts);
}

fn runStream(state: *State, text: []const u8, expected: []const u32, broken: bool, gzip: bool, counts: *Counts) Error!void {
    assert(expected.len <= stream_records_max);
    const stream = &state.stream;
    stream.* = .{ .handoff = Taker.take };
    stream.begin(.table, .categories, 1);
    Taker.count = 0;
    Taker.lasts = 0;
    var reader: std.Io.Reader = .fixed(text);
    if (stream.consume(&reader)) |records_read| {
        // Whole, or broken where nothing checks it (gzip's header) or a plain body's text
        // still parsed: every record that reached the loop is one the model wrote.
        if (Taker.lasts != 1 or Taker.count != records_read) return error.Mismatch;
        if (records_read == 0) return error.Mismatch;
        if (!broken or gzip) {
            if (!std.mem.eql(u32, Taker.ids[0..Taker.count], expected)) return error.Mismatch;
        }
        counts.streams_passed += 1;
    } else |err| {
        // A table with no records is refused though nothing broke it.
        const empty = expected.len == 0 and err == error.TableEmpty;
        if ((!broken and !empty) or Taker.lasts != 0) return error.Mismatch;
        counts.streams_failed += 1;
    }
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x5de5_5de5_5de5_5de5);
    const random = prng.random();
    const static = struct {
        var state: State = .{};
    };
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        const failed = if (counts.iterations % stream_share == 0)
            stepStream(random, &static.state, &counts)
        else
            stepRecord(random, &static.state, &counts);
        failed catch |err| {
            std.debug.print("fuzz sde: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz sde: seed={d} kept={d} faults={any} streams passed={d} failed={d}\n", .{
        seed, counts.kept, counts.faults, counts.streams_passed, counts.streams_failed,
    });
    if (counts.kept == 0 or counts.streams_passed == 0 or counts.streams_failed == 0) return error.LimitMissed;
    for (counts.faults) |faults| if (faults == 0) return error.LimitMissed;
}
