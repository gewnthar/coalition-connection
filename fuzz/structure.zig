//! Fuzz target for the structure reader (`cc.esi.inventory.parseStructure`): the answer
//! of GET /universe/structures/{id}.
//!
//! Each iteration draws an answer from a model: a name of one to `name_size_max` bytes in
//! several alphabets, a solar system anywhere in the systems' range, and the members the
//! reader skips (owner, type, a position object, an unknown member), in any order, with
//! escapes in the name and space anywhere JSON allows. Written clean, the reader must give
//! back exactly the model. Then the same answer is broken one way: a named fault (the name
//! or the system dropped, the system out of range on either side, a name empty, too long
//! or holding a control byte, the name given twice, a name that isn't a string) must give
//! its named error, and a cut at any byte or one byte changed must give an error or a
//! result inside every bound.
//!
//! The run fails with `error.LimitMissed` unless answers were read clean and each named
//! fault came up. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const inventory = cc.esi.inventory;

pub const Error = error{ Mismatch, LimitMissed };

const Fault = enum(u8) { no_name, no_system, system_low, system_high, name_empty, name_long, name_control, name_twice, name_number };

const fault_count = std.enums.values(Fault).len;
const name_size_max = inventory.name_size_max;
/// A name at its longest, each byte escaped as \u00XX, with the other members around it.
const body_size_max: u32 = 8 * 1024;
/// Members one answer may have: name (twice for a fault), system, owner, type, position
/// and an unknown one.
const members_max: u8 = 7;
/// Pieces a name is drawn from: letters, digits, space, characters JSON must escape, and
/// two- and three-byte UTF-8.
const pieces = [_][]const u8{ "a", "Z", "7", " ", "-", "\"", "\\", "/", "Ж", "✓" };

const Counts = struct {
    iterations: u32 = 0,
    clean: u32 = 0,
    faults: [fault_count]u32 = @splat(0),
    broken: u32 = 0,
};

const State = struct {
    name: [name_size_max + 8]u8 = undefined,
    name_len: u32 = 0,
    system_id: u32 = 0,
    body: [body_size_max]u8 = undefined,
    out: inventory.Structure = .{},
};

/// A name of 1 to `name_size_max` bytes, pieces whole.
fn drawName(random: std.Random, state: *State) void {
    const target = 1 + random.uintLessThan(u32, name_size_max);
    state.name_len = 0;
    var tries: u32 = 0;
    while (tries < name_size_max) : (tries += 1) {
        const piece = pieces[random.uintLessThan(usize, pieces.len)];
        if (state.name_len + piece.len > target) break;
        @memcpy(state.name[state.name_len..][0..piece.len], piece);
        state.name_len += @intCast(piece.len);
    }
    if (state.name_len == 0) {
        state.name[0] = 'a';
        state.name_len = 1;
    }
    assert(state.name_len >= 1 and state.name_len <= name_size_max);
    assert(inventory.nameKept(state.name[0..state.name_len]));
}

fn space(random: std.Random, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (random.uintLessThan(u8, 4) == 0) try w.writeAll(" \n\t");
    assert(w.end <= w.buffer.len);
}

/// Writes a JSON string of `text`, escaping what must be and some of the rest.
fn writeString(random: std.Random, w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    const start = w.end;
    try w.writeByte('"');
    for (text) |byte| {
        if (byte == '"' or byte == '\\') {
            try w.writeByte('\\');
            try w.writeByte(byte);
        } else if (byte < 0x20 or (byte < 0x80 and random.uintLessThan(u8, 8) == 0)) {
            try w.print("\\u{x:0>4}", .{byte});
        } else try w.writeByte(byte);
    }
    try w.writeByte('"');
    assert(w.end >= start + 2);
}

/// The name as the fault wants it written.
fn writeName(random: std.Random, w: *std.Io.Writer, state: *const State, fault: ?Fault) std.Io.Writer.Error!void {
    const name = state.name[0..state.name_len];
    assert(name.len >= 1);
    const f = fault orelse return writeString(random, w, name);
    switch (f) {
        .name_empty => try w.writeAll("\"\""),
        .name_long => try writeString(random, w, &@as([name_size_max + 1]u8, @splat('x'))),
        .name_control => {
            try w.writeAll("\"a\\u001f");
            try w.writeAll("\"");
        },
        .name_number => try w.writeAll("12"),
        else => try writeString(random, w, name),
    }
}

/// Member `member` of the answer, in the order drawn: 0 name, 1 system, 2 owner, 3 type,
/// 4 position, 5 unknown, 6 the name again.
fn writeMember(random: std.Random, w: *std.Io.Writer, state: *const State, member: u8, fault: ?Fault) std.Io.Writer.Error!void {
    assert(member < members_max);
    const start = w.end;
    switch (member) {
        0, 6 => {
            try w.writeAll("\"name\":");
            try space(random, w);
            try writeName(random, w, state, fault);
        },
        1 => {
            const system: i64 = if (fault == Fault.system_low) inventory.system_id_min - 1 - random.uintLessThan(u32, 1000) else if (fault == Fault.system_high)
                @as(i64, inventory.system_id_max) + 1 + random.uintLessThan(u32, 1000)
            else
                state.system_id;
            try w.print("\"solar_system_id\":{d}", .{system});
        },
        2 => try w.print("\"owner_id\":{d}", .{random.intRangeAtMost(u32, 1, std.math.maxInt(i32))}),
        3 => try w.print("\"type_id\":{d}", .{random.intRangeAtMost(u32, 1, 60000)}),
        4 => try w.print("\"position\":{{\"x\":{d}.5,\"y\":-{d}e3,\"z\":0}}", .{ random.int(u16), random.int(u16) }),
        5 => try w.writeAll("\"services\":[\"x\",{\"a\":null},true]"),
        else => unreachable,
    }
    assert(w.end > start);
}

/// Writes the answer, `fault` applied; returns its length.
fn writeAnswer(random: std.Random, state: *State, fault: ?Fault) std.Io.Writer.Error!u32 {
    var order: [members_max]u8 = .{ 0, 1, 2, 3, 4, 5, 6 };
    random.shuffle(u8, order[0..6]);
    const count: u8 = if (fault == Fault.name_twice) 7 else 6;
    var w: std.Io.Writer = .fixed(&state.body);
    try space(random, &w);
    try w.writeByte('{');
    var written: u8 = 0;
    for (order[0..count]) |member| {
        if (member == 0 and fault == Fault.no_name) continue;
        if (member == 1 and fault == Fault.no_system) continue;
        if (written > 0) try w.writeByte(',');
        try space(random, &w);
        try writeMember(random, &w, state, member, fault);
        written += 1;
    }
    try w.writeByte('}');
    try space(random, &w);
    assert(written >= count - 1);
    return @intCast(w.end);
}

fn expectedError(fault: Fault) inventory.ParseError {
    return switch (fault) {
        .no_name, .no_system, .name_twice => error.FieldInvalid,
        .system_low, .system_high => error.IdInvalid,
        .name_empty, .name_long, .name_control => error.NameInvalid,
        .name_number => error.AnswerSyntax,
    };
}

/// A result read from a broken answer must still be inside every bound.
fn checkBounds(out: *const inventory.Structure) Error!void {
    if (out.len < 1 or out.len > name_size_max) return error.Mismatch;
    if (!inventory.nameKept(out.slice())) return error.Mismatch;
    if (out.system_id < inventory.system_id_min or out.system_id > inventory.system_id_max) return error.Mismatch;
}

fn step(random: std.Random, state: *State, counts: *Counts) Error!void {
    drawName(random, state);
    state.system_id = random.intRangeAtMost(u32, inventory.system_id_min, inventory.system_id_max);
    const len = writeAnswer(random, state, null) catch return error.Mismatch;
    inventory.parseStructure(state.body[0..len], &state.out) catch return error.Mismatch;
    if (!std.mem.eql(u8, state.out.slice(), state.name[0..state.name_len])) return error.Mismatch;
    if (state.out.system_id != state.system_id) return error.Mismatch;
    counts.clean += 1;
    // Broken one way: a named fault, a cut, or a changed byte.
    switch (random.uintLessThan(u8, 3)) {
        0 => {
            const fault: Fault = @fromBackingInt(random.uintLessThan(u8, fault_count));
            const broken = writeAnswer(random, state, fault) catch return error.Mismatch;
            if (inventory.parseStructure(state.body[0..broken], &state.out)) |_| return error.Mismatch else |err| {
                if (err != expectedError(fault)) return error.Mismatch;
            }
            counts.faults[@backingInt(fault)] += 1;
        },
        1 => {
            const cut = random.uintLessThan(u32, len);
            if (inventory.parseStructure(state.body[0..cut], &state.out)) |_| try checkBounds(&state.out) else |_| {}
            counts.broken += 1;
        },
        else => {
            state.body[random.uintLessThan(u32, len)] = random.int(u8);
            if (inventory.parseStructure(state.body[0..len], &state.out)) |_| try checkBounds(&state.out) else |_| {}
            counts.broken += 1;
        },
    }
}

pub fn run(seed: u64) Error!void {
    const static = struct {
        var state: State = .{};
    };
    var prng = std.Random.DefaultPrng.init(seed ^ 0x57c7_0a3e);
    const random = prng.random();
    var counts: Counts = .{};
    const iterations = cc.constants.fuzz_iterations_max / 8;
    while (counts.iterations < iterations) : (counts.iterations += 1) {
        try step(random, &static.state, &counts);
    }
    if (counts.clean == 0 or counts.broken == 0) return error.LimitMissed;
    for (counts.faults) |fault| if (fault == 0) return error.LimitMissed;
    std.debug.print("fuzz structure: {d} iterations, {d} clean, {d} broken\n", .{ counts.iterations, counts.clean, counts.broken });
}
