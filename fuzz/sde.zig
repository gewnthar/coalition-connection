//! Fuzz targets for the static data readers (`cc.sde.records` and `cc.sde.stream`).
//!
//! records: each iteration draws a record of any table from a model: its key under
//! either name, a name as a string or an object of languages (with escapes), each field
//! the table reads or not, unknown members between them, a schematic's types keyed or in
//! an array, members in any order and space anywhere JSON allows. Written clean, the
//! reader must give back exactly the model's row. Then the same record is broken one
//! way: a named fault (no key, a name past its bound, too many types, a negative volume)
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

const Fault = enum(u8) { no_key, long_name, many_types, negative };

const line_size_max: u32 = 4096;
/// Stream iterations are slower (each compresses its body): one in this many.
const stream_share: u32 = 50;
const stream_records_max: u32 = 24;

const Counts = struct {
    iterations: u32 = 0,
    kept: u32 = 0,
    faults: [4]u32 = @splat(0),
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
        }
    }
}

fn same(a: *const records.Row, b: *const records.Row) bool {
    assert(a.types_len <= records.schematic_types_max);
    assert(b.types_len <= records.schematic_types_max);
    if (a.id != b.id or a.group != b.group or a.category != b.category or a.published != b.published) return false;
    if (a.volume != b.volume or a.capacity != b.capacity or a.cycle_time != b.cycle_time or a.security != b.security) return false;
    if (!std.mem.eql(u8, a.nameSlice(), b.nameSlice()) or a.types_len != b.types_len) return false;
    for (a.types[0..a.types_len], b.types[0..b.types_len]) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

fn withinBounds(row: *const records.Row) bool {
    return row.id >= 1 and row.id <= records.id_max and row.name_len <= records.name_size_max and
        row.types_len <= records.schematic_types_max;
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
    if (!same(&state.row, &state.model)) return error.Mismatch;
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
        else => if (random.boolean()) .no_key else .long_name,
    };
    const expected: records.Error = switch (fault) {
        .no_key => error.KeyInvalid,
        .long_name => error.NameInvalid,
        .many_types => error.TypesTooMany,
        .negative => error.FieldInvalid,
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
