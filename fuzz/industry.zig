//! Fuzz target for the readers of ESI's prices and cost indexes (`cc.esi.industry`).
//!
//! Each iteration draws a kind and a few rows from a model: distinct IDs in any order,
//! each value there or missing, members in any order, unknown members and (for cost
//! indexes) unknown activities between them, and space anywhere JSON allows. Written
//! clean, the reader must give back exactly the model's rows, sorted by ID. Then the same
//! answer is broken one way: a named fault (an ID twice, a negative value, an ID dropped,
//! no rows) must give its named error, and a cut at any byte or one byte changed must give
//! an error or rows inside every bound: sorted, distinct, each value from zero up.
//!
//! The run fails with `error.LimitMissed` unless each named fault came up. Every loop is
//! bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const industry = cc.esi.industry;
const Kind = industry.Kind;
const Row = industry.Row;

pub const Error = error{ Mismatch, LimitMissed };

const Fault = enum(u8) { repeated, negative, dropped, empty };

/// Rows drawn per iteration. Reason: the bounds are unit-tested; short answers keep the
/// iterations quick.
const rows_draw_max: u32 = 8;
const body_size_max: u32 = 8 * 1024;
const iterations: u32 = 50_000;

const Counts = struct {
    iterations: u32 = 0,
    kept: u32 = 0,
    faults: [std.enums.values(Fault).len]u32 = @splat(0),
};

const State = struct {
    model: [rows_draw_max]Row = undefined,
    model_len: u32 = 0,
    rows: [industry.prices_max]Row = undefined,
    body: [body_size_max]u8 = undefined,
};

fn space(random: std.Random, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (random.uintLessThan(u8, 4) == 0) try w.writeAll(" \n\t");
    assert(w.end <= w.buffer.len);
}

fn drawValue(random: std.Random) ?f64 {
    if (random.uintLessThan(u8, 4) == 0) return null;
    const value: f64 = @floatFromInt(random.uintLessThan(u32, 10_000_000));
    assert(value >= 0);
    return value / 100;
}

fn drawModel(random: std.Random, state: *State) void {
    state.model_len = 1 + random.uintLessThan(u32, rows_draw_max);
    // Distinct IDs: each step skips ahead at least one, from a random start.
    var id: u32 = 1 + random.uintLessThan(u32, 1_000_000);
    for (state.model[0..state.model_len]) |*row| {
        row.* = .{ .id = id, .first = drawValue(random), .second = drawValue(random) };
        id += 1 + random.uintLessThan(u32, 1000);
    }
    random.shuffle(Row, state.model[0..state.model_len]);
    assert(state.model_len <= rows_draw_max);
}

/// One member: a comma unless first, the name, a colon, with space around.
fn member(random: std.Random, w: *std.Io.Writer, first: *bool, name: []const u8) std.Io.Writer.Error!void {
    assert(name.len > 0);
    if (!first.*) try w.writeByte(',');
    first.* = false;
    try space(random, w);
    try w.print("\"{s}\"", .{name});
    try w.writeByte(':');
    try space(random, w);
}

fn writeRow(random: std.Random, w: *std.Io.Writer, kind: Kind, row: Row, fault: ?Fault) std.Io.Writer.Error!void {
    assert(row.id >= 1);
    assert(w.buffer.len == body_size_max);
    var first = true;
    try w.writeByte('{');
    if (random.boolean()) {
        try member(random, w, &first, "unknown");
        try w.writeAll("[{\"a\":\"]\"},null]");
    }
    if (fault != .dropped) {
        try member(random, w, &first, if (kind == .prices) "type_id" else "solar_system_id");
        try w.print("{d}", .{row.id});
    }
    if (kind == .prices) {
        if (row.first) |value| {
            try member(random, w, &first, "average_price");
            try w.print("{d}", .{value});
        }
        if (row.second) |value| {
            try member(random, w, &first, "adjusted_price");
            try w.print("{e}", .{value});
        }
        if (fault == .negative) {
            try member(random, w, &first, "average_price");
            try w.writeAll("-0.01");
        }
    } else {
        try member(random, w, &first, "cost_indices");
        try writeIndexes(random, w, row, fault == .negative);
    }
    try space(random, w);
    try w.writeByte('}');
}

fn writeIndexes(random: std.Random, w: *std.Io.Writer, row: Row, negative: bool) std.Io.Writer.Error!void {
    assert(row.id >= 1);
    assert(w.end < w.buffer.len);
    try w.writeByte('[');
    var first = true;
    if (random.boolean()) {
        try w.writeAll("{\"activity\":\"copying\",\"cost_index\":0.5}");
        first = false;
    }
    const values = [_]?f64{ row.first, row.second };
    const names = [_][]const u8{ "manufacturing", "reaction" };
    for (values, names) |value, name| {
        const index = value orelse continue;
        if (!first) try w.writeByte(',');
        first = false;
        try space(random, w);
        if (random.boolean()) {
            try w.print("{{\"activity\":\"{s}\",\"cost_index\":{d}}}", .{ name, index });
        } else {
            try w.print("{{\"cost_index\":{e},\"activity\":\"{s}\"}}", .{ index, name });
        }
    }
    if (negative) {
        if (!first) try w.writeByte(',');
        try w.writeAll("{\"activity\":\"reaction\",\"cost_index\":-1}");
    }
    try w.writeByte(']');
}

/// Writes the model's answer, broken by `fault`; returns its length.
fn writeAnswer(random: std.Random, state: *State, kind: Kind, fault: ?Fault) std.Io.Writer.Error!u32 {
    assert(state.model_len >= 1);
    var w: std.Io.Writer = .fixed(&state.body);
    try space(random, &w);
    try w.writeByte('[');
    if (fault != .empty) {
        const broken = random.uintLessThan(u32, state.model_len);
        for (state.model[0..state.model_len], 0..) |row, at| {
            if (at > 0) try w.writeByte(',');
            const row_fault: ?Fault = if (at == broken and fault != .repeated) fault else null;
            try writeRow(random, &w, kind, row, row_fault);
        }
        if (fault == .repeated) {
            try w.writeByte(',');
            try writeRow(random, &w, kind, state.model[broken], null);
        }
    }
    try w.writeByte(']');
    try space(random, &w);
    return @intCast(w.end);
}

fn lessById(_: void, a: Row, b: Row) bool {
    return a.id < b.id;
}

fn checkClean(state: *State, kind: Kind, len: u32) Error!void {
    assert(len <= body_size_max);
    assert(state.model_len >= 1);
    const count = industry.parse(kind, state.body[0..len], &state.rows) catch return error.Mismatch;
    if (count != state.model_len) return error.Mismatch;
    const model = state.model[0..state.model_len];
    std.sort.heap(Row, model, {}, lessById);
    for (model, state.rows[0..count]) |want, got| if (!std.meta.eql(want, got)) return error.Mismatch;
}

fn withinBounds(rows: []const Row, kind: Kind) bool {
    if (rows.len == 0 or rows.len > kind.rows_max()) return false;
    for (rows, 0..) |row, at| {
        if (row.id == 0 or row.id > industry.id_max) return false;
        if (at > 0 and rows[at - 1].id >= row.id) return false;
        if (row.first) |value| if (!(value >= 0) or !std.math.isFinite(value)) return false;
        if (row.second) |value| if (!(value >= 0) or !std.math.isFinite(value)) return false;
    }
    return true;
}

fn step(random: std.Random, state: *State, counts: *Counts) Error!void {
    const kind: Kind = if (random.boolean()) .prices else .systems;
    drawModel(random, state);
    const len = writeAnswer(random, state, kind, null) catch return error.Mismatch;
    // Changed bytes and cuts first, while the body is the clean one.
    const at = random.uintLessThan(u32, len);
    const original = state.body[at];
    if (random.boolean()) state.body[at] = random.int(u8);
    const text = if (state.body[at] == original) state.body[0..at] else state.body[0..len];
    if (industry.parse(kind, text, &state.rows)) |count| {
        if (!withinBounds(state.rows[0..count], kind)) return error.Mismatch;
    } else |_| {}
    state.body[at] = original;
    try checkClean(state, kind, len);
    counts.kept += 1;
    const values = std.enums.values(Fault);
    const fault = values[random.uintLessThan(usize, values.len)];
    const broken = writeAnswer(random, state, kind, fault) catch return error.Mismatch;
    const expected: industry.ParseError = switch (fault) {
        .repeated => error.IdRepeated,
        .negative, .dropped => error.FieldInvalid,
        .empty => error.Empty,
    };
    if (industry.parse(kind, state.body[0..broken], &state.rows)) |_| {
        return error.Mismatch;
    } else |err| if (err != expected) return error.Mismatch;
    counts.faults[@backingInt(fault)] += 1;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x1d57_1d57_1d57_1d57);
    const random = prng.random();
    const static = struct {
        var state: State = .{};
    };
    var counts: Counts = .{};
    while (counts.iterations < iterations) : (counts.iterations += 1) {
        step(random, &static.state, &counts) catch |err| {
            std.debug.print("fuzz industry: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    std.debug.print("fuzz industry: seed={d} kept={d} faults={any}\n", .{ seed, counts.kept, counts.faults });
    for (counts.faults) |faults| if (faults == 0) return error.LimitMissed;
}
