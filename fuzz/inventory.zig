//! Fuzz target for the inventory readers (`cc.esi.inventory`): pages of assets and of
//! blueprints, and names answers.
//!
//! Each iteration draws one answer from a model: a page of assets or of blueprints, or a
//! names answer for a few asked items, with members in any order, unknown members between
//! them, escapes in the texts and space anywhere JSON allows. Items and locations reach
//! past 2^32 and up to 2^63 - 1; names are kept or left out (empty, too long, a control
//! byte). Written clean, the reader must give back exactly the model. Then the same answer
//! is broken one way: a named fault (a required member dropped, a bad flag, an item ID of
//! 0, runs below -1, a name for an item not asked about or one twice) must give its named
//! error, and a cut at any byte or one byte changed must give an error or a result inside
//! every bound.
//!
//! The run fails with `error.LimitMissed` unless each kind was read clean, names were
//! kept and left out, and each named fault came up. Every loop is bounded; a failing seed
//! replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const inventory = cc.esi.inventory;

pub const Error = error{ Mismatch, LimitMissed };

const Kind = enum(u8) { assets, blueprints, names };
const Fault = enum(u8) { dropped, flag, item_zero, runs, not_asked, repeated };

/// Rows drawn per answer. Reason: the page limit itself is unit-tested; short answers keep
/// 100,000 iterations quick.
const rows_drawn_max: u32 = 8;
const body_size_max: u32 = 16 * 1024;
/// Members of an asset (six), of a blueprint (seven) and of a name (two), each with room
/// for one unknown member.
const members_max: u32 = 8;

const Counts = struct {
    iterations: u32 = 0,
    clean: [3]u32 = @splat(0),
    kept: u32 = 0,
    left_out: u32 = 0,
    faults: [6]u32 = @splat(0),
    broken: u32 = 0,
};

/// One row as the model draws it: the numbers of an asset or blueprint, or an asked item
/// and its name.
const Row = struct {
    item_id: u64,
    location_id: u64,
    type_id: u32,
    quantity: i32,
    singleton: bool,
    runs: i32,
    material: u8,
    time: u8,
    flag_len: u32,
    flag: [inventory.flag_size_max]u8,
    name_len: u32,
    name: [inventory.name_size_max + 8]u8,

    fn nameKept(row: *const Row) bool {
        assert(row.name_len <= row.name.len);
        assert(row.item_id >= 1);
        return inventory.nameKept(row.name[0..row.name_len]);
    }
};

const State = struct {
    rows: [rows_drawn_max]Row = undefined,
    rows_len: u32 = 0,
    asked: [rows_drawn_max]u64 = undefined,
    body: [body_size_max]u8 = undefined,
    broken: [body_size_max]u8 = undefined,
    items: [inventory.page_rows_max]inventory.Item = undefined,
    blueprints: [inventory.page_rows_max]inventory.Blueprint = undefined,
    names: [inventory.names_ids_max]inventory.Name = undefined,
};

fn drawBig(random: std.Random) u64 {
    const result: u64 = switch (random.uintLessThan(u8, 4)) {
        0 => 1 + random.uintLessThan(u64, 1_000),
        1 => 60_000_000 + random.uintLessThan(u64, 4_000_000),
        2 => inventory.item_id_max - random.uintLessThan(u64, 4),
        else => 1_000_000_000_000 + random.uintLessThan(u64, 1 << 40),
    };
    assert(result >= 1);
    assert(result <= inventory.item_id_max);
    return result;
}

fn drawRow(random: std.Random, row: *Row, item_id: u64) void {
    row.item_id = item_id;
    row.location_id = drawBig(random);
    row.type_id = 1 + random.uintLessThan(u32, inventory.id_max);
    row.quantity = random.int(i32);
    row.singleton = random.boolean();
    row.runs = if (random.boolean()) inventory.runs_original else random.intRangeAtMost(i32, 0, std.math.maxInt(i32));
    row.material = random.uintAtMost(u8, inventory.efficiency_max);
    row.time = random.uintAtMost(u8, inventory.efficiency_max);
    row.flag_len = 1 + random.uintLessThan(u32, inventory.flag_size_max);
    const alphabet = "AZaz09_HangrCgo";
    for (row.flag[0..row.flag_len]) |*byte| byte.* = alphabet[random.uintLessThan(u32, alphabet.len)];
    const shape = random.uintLessThan(u8, 8);
    row.name_len = switch (shape) {
        0 => 0,
        1 => inventory.name_size_max + 1 + random.uintLessThan(u32, 7),
        2 => inventory.name_size_max,
        else => 1 + random.uintLessThan(u32, 24),
    };
    for (row.name[0..row.name_len]) |*byte| byte.* = 0x20 + random.uintLessThan(u8, 0x5f);
    if (row.name_len > 0 and shape == 3) row.name[random.uintLessThan(u32, row.name_len)] = random.uintLessThan(u8, 0x20);
    if (row.name_len >= 2 and shape == 4) @memcpy(row.name[0..2], "\xc3\xa9");
    assert(row.flag_len >= 1 and row.flag_len <= inventory.flag_size_max);
    assert(row.name_len <= row.name.len);
}

/// Draws the rows; names' asked items come in ascending order, then their answers shuffle.
fn drawRows(random: std.Random, state: *State, kind: Kind) void {
    state.rows_len = (if (kind == .names) @as(u32, 1) else 0) + random.uintLessThan(u32, rows_drawn_max);
    var next: u64 = 1 + random.uintLessThan(u64, 1_000);
    for (state.rows[0..state.rows_len], 0..) |*row, index| {
        drawRow(random, row, next);
        state.asked[index] = next;
        next += 1 + random.uintLessThan(u64, 1 << 44);
    }
    if (kind == .names) random.shuffle(Row, state.rows[0..state.rows_len]);
    assert(state.rows_len <= rows_drawn_max);
    assert(kind != .names or state.rows_len >= 1);
}

fn space(random: std.Random, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (random.uintLessThan(u8, 4) == 0) try w.writeAll(" \n");
    assert(w.end <= w.buffer.len);
}

/// Writes a JSON string of `text`, escaping what must be and some of the rest.
fn writeString(random: std.Random, w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (text) |byte| {
        if (byte == '"' or byte == '\\') {
            try w.writeByte('\\');
            try w.writeByte(byte);
        } else if (byte < 0x20 or (byte < 0x80 and random.uintLessThan(u8, 16) == 0)) {
            try w.print("\\u{x:0>4}", .{byte});
        } else try w.writeByte(byte);
    }
    try w.writeByte('"');
    assert(w.end >= 2);
}

/// The members a kind's object has, the last one unknown.
fn memberCount(kind: Kind) u8 {
    const count: u8 = switch (kind) {
        .assets => 7,
        .blueprints => 8,
        .names => 3,
    };
    assert(count <= members_max);
    assert(count >= 3);
    return count;
}

fn writeMember(random: std.Random, w: *std.Io.Writer, kind: Kind, row: *const Row, member: u8, fault: ?Fault) std.Io.Writer.Error!void {
    const item_id: u64 = if (fault == .item_zero) 0 else row.item_id;
    const flag = if (fault == .flag) "Han gar" else row.flag[0..row.flag_len];
    switch (kind) {
        .assets => switch (member) {
            0 => try w.print("\"item_id\":{d}", .{item_id}),
            1 => try w.print("\"location_id\":{d}", .{row.location_id}),
            2 => try w.print("\"type_id\":{d}", .{row.type_id}),
            3 => try w.print("\"quantity\":{d}", .{row.quantity}),
            4 => try w.print("\"is_singleton\":{}", .{row.singleton}),
            5 => {
                try w.writeAll("\"location_flag\":");
                try writeString(random, w, flag);
            },
            else => try w.writeAll("\"location_type\":\"item\""),
        },
        .blueprints => switch (member) {
            0 => try w.print("\"item_id\":{d}", .{item_id}),
            1 => try w.print("\"location_id\":{d}", .{row.location_id}),
            2 => try w.print("\"type_id\":{d}", .{row.type_id}),
            3 => try w.print("\"runs\":{d}", .{if (fault == .runs) -2 else row.runs}),
            4 => try w.print("\"material_efficiency\":{d}", .{row.material}),
            5 => try w.print("\"time_efficiency\":{d}", .{row.time}),
            6 => {
                try w.writeAll("\"location_flag\":");
                try writeString(random, w, flag);
            },
            else => try w.writeAll("\"quantity\":[-1,{\"a\":null}]"),
        },
        .names => switch (member) {
            0 => try w.print("\"item_id\":{d}", .{item_id}),
            1 => {
                try w.writeAll("\"name\":");
                try writeString(random, w, row.name[0..row.name_len]);
            },
            else => try w.writeAll("\"extra\":{}"),
        },
    }
}

fn writeRow(random: std.Random, w: *std.Io.Writer, kind: Kind, row: *const Row, fault: ?Fault, drop: ?u8) std.Io.Writer.Error!void {
    const count = memberCount(kind);
    var order: [members_max]u8 = undefined;
    for (order[0..count], 0..) |*member, index| member.* = @intCast(index);
    random.shuffle(u8, order[0..count]);
    try w.writeByte('{');
    var first = true;
    for (order[0..count]) |member| {
        if (drop == member) continue;
        if (member == count - 1 and random.boolean()) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try space(random, w);
        try writeMember(random, w, kind, row, member, fault);
    }
    try w.writeByte('}');
    assert(w.end >= 2);
}

/// Writes the answer, with one fault on one row when `fault` names one; returns its length.
fn writeAnswer(random: std.Random, state: *State, kind: Kind, fault: ?Fault) std.Io.Writer.Error!u32 {
    var writer: std.Io.Writer = .fixed(&state.body);
    const w = &writer;
    try w.writeByte('[');
    const at = if (state.rows_len == 0) 0 else random.uintLessThan(u32, state.rows_len);
    const drop: ?u8 = if (fault == .dropped) random.uintLessThan(u8, memberCount(kind) - 1) else null;
    // A stranger or a repeat takes another row's place: one more would be too many.
    var other = state.rows[at];
    if (fault == .not_asked) other.item_id = state.asked[state.rows_len - 1] + 1;
    const other_at = if (fault == .repeated) (at + 1) % state.rows_len else at;
    assert(fault != .repeated or other_at != at);
    for (state.rows[0..state.rows_len], 0..) |*row, index| {
        if (index > 0) try w.writeByte(',');
        try space(random, w);
        const here = index == at;
        const swapped = (fault == .not_asked or fault == .repeated) and index == other_at;
        try writeRow(random, w, kind, if (swapped) &other else row, if (here and !swapped) fault else null, if (here) drop else null);
    }
    try space(random, w);
    try w.writeByte(']');
    assert(w.end <= body_size_max);
    return @intCast(w.end);
}

fn checkAssets(state: *State, len: u32) Error!void {
    const count = inventory.parseAssets(state.body[0..len], &state.items) catch return error.Mismatch;
    if (count != state.rows_len) return error.Mismatch;
    for (state.rows[0..count], state.items[0..count]) |*row, *item| {
        if (item.item_id != row.item_id or item.location_id != row.location_id or item.type_id != row.type_id) return error.Mismatch;
        if (item.quantity != row.quantity or item.singleton != row.singleton) return error.Mismatch;
        if (!std.mem.eql(u8, item.flag.slice(), row.flag[0..row.flag_len])) return error.Mismatch;
    }
}

fn checkBlueprints(state: *State, len: u32) Error!void {
    const count = inventory.parseBlueprints(state.body[0..len], &state.blueprints) catch return error.Mismatch;
    if (count != state.rows_len) return error.Mismatch;
    for (state.rows[0..count], state.blueprints[0..count]) |*row, *print| {
        if (print.item_id != row.item_id or print.location_id != row.location_id or print.type_id != row.type_id) return error.Mismatch;
        if (print.runs != row.runs or print.material_efficiency != row.material or print.time_efficiency != row.time) return error.Mismatch;
        if (!std.mem.eql(u8, print.flag.slice(), row.flag[0..row.flag_len])) return error.Mismatch;
    }
}

fn checkNames(state: *State, len: u32, counts: *Counts) Error!void {
    const count = inventory.parseNames(state.body[0..len], state.asked[0..state.rows_len], &state.names) catch return error.Mismatch;
    var expected: u32 = 0;
    for (state.rows[0..state.rows_len]) |*row| {
        if (!row.nameKept()) {
            counts.left_out += 1;
            continue;
        }
        const name = &state.names[expected];
        if (name.item_id != row.item_id or !std.mem.eql(u8, name.slice(), row.name[0..row.name_len])) return error.Mismatch;
        expected += 1;
    }
    if (count != expected) return error.Mismatch;
    counts.kept += count;
}

/// Parses `body` as `kind`, true when it reads; any result must be inside every bound.
fn parseAny(state: *State, kind: Kind, body: []const u8) bool {
    switch (kind) {
        .assets => {
            const count = inventory.parseAssets(body, &state.items) catch return false;
            assert(count <= inventory.page_rows_max);
            for (state.items[0..count]) |*item| assert(item.item_id >= 1 and item.flag.len >= 1 and item.type_id >= 1);
        },
        .blueprints => {
            const count = inventory.parseBlueprints(body, &state.blueprints) catch return false;
            for (state.blueprints[0..count]) |*print| {
                assert(print.runs >= inventory.runs_original and print.material_efficiency <= inventory.efficiency_max);
            }
        },
        .names => {
            const count = inventory.parseNames(body, state.asked[0..state.rows_len], &state.names) catch return false;
            assert(count <= state.rows_len);
            for (state.names[0..count]) |*name| assert(inventory.nameKept(name.slice()));
        },
    }
    return true;
}

/// The faults that fit `kind` and the drawn rows, or null when none does.
fn drawFault(random: std.Random, kind: Kind, rows: u32) ?Fault {
    const fits: []const Fault = switch (kind) {
        .assets => &.{ .dropped, .flag, .item_zero },
        .blueprints => &.{ .dropped, .flag, .item_zero, .runs },
        .names => &.{ .dropped, .item_zero, .not_asked, .repeated },
    };
    if (rows == 0) return null;
    const fault = fits[random.uintLessThan(u32, @intCast(fits.len))];
    if (fault == .repeated and rows < 2) return null;
    assert(fault != .runs or kind == .blueprints);
    return fault;
}

fn expectedError(fault: Fault) inventory.ParseError {
    return switch (fault) {
        .dropped => error.FieldInvalid,
        .flag => error.FlagInvalid,
        .item_zero => error.IdInvalid,
        .runs => error.NumberInvalid,
        .not_asked, .repeated => error.Repeated,
    };
}

fn checkFault(state: *State, kind: Kind, fault: Fault, len: u32) Error!void {
    const body = state.body[0..len];
    const result: inventory.ParseError!u32 = switch (kind) {
        .assets => inventory.parseAssets(body, &state.items),
        .blueprints => inventory.parseBlueprints(body, &state.blueprints),
        .names => inventory.parseNames(body, state.asked[0..state.rows_len], &state.names),
    };
    if (result) |_| return error.Mismatch else |err| if (err != expectedError(fault)) return error.Mismatch;
}

fn step(random: std.Random, state: *State, counts: *Counts) Error!void {
    const kind: Kind = @fromBackingInt(@intCast(random.uintLessThan(u8, 3)));
    drawRows(random, state, kind);
    const len = writeAnswer(random, state, kind, null) catch return error.Mismatch;
    switch (kind) {
        .assets => try checkAssets(state, len),
        .blueprints => try checkBlueprints(state, len),
        .names => try checkNames(state, len, counts),
    }
    counts.clean[@backingInt(kind)] += 1;
    if (drawFault(random, kind, state.rows_len)) |fault| {
        const faulty = writeAnswer(random, state, kind, fault) catch return error.Mismatch;
        try checkFault(state, kind, fault, faulty);
        counts.faults[@backingInt(fault)] += 1;
    }
    // Broken: a cut at any byte, or one byte changed.
    @memcpy(state.broken[0..len], state.body[0..len]);
    const at = random.uintLessThan(u32, len);
    const cut = random.boolean();
    if (!cut) state.broken[at] = random.int(u8);
    _ = parseAny(state, kind, state.broken[0..if (cut) at else len]);
    counts.broken += 1;
    assert(counts.broken == counts.iterations + 1);
}

pub fn run(seed: u64) Error!void {
    const static = struct {
        var state: State = .{};
    };
    var prng = std.Random.DefaultPrng.init(seed ^ 0x1a7e_47a1);
    const random = prng.random();
    var counts: Counts = .{};
    const iterations = @import("coalition_connection").constants.fuzz_iterations_max / 4;
    while (counts.iterations < iterations) : (counts.iterations += 1) {
        try step(random, &static.state, &counts);
    }
    for (counts.clean) |clean| if (clean == 0) return error.LimitMissed;
    for (counts.faults) |fault| if (fault == 0) return error.LimitMissed;
    if (counts.kept == 0 or counts.left_out == 0) return error.LimitMissed;
    std.debug.print("fuzz inventory: {d} iterations, {d} kept and {d} left out names, {d} broken\n", .{ counts.iterations, counts.kept, counts.left_out, counts.broken });
}
