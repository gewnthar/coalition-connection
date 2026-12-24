//! Fuzz target for the reader of POST /universe/names answers (`cc.esi.names`).
//!
//! Each iteration draws a few asked IDs and an answer from a model: some IDs answered,
//! with a known or unknown category and a name that is kept or left out (empty, too long,
//! or with a control character), members in any order, unknown members between them,
//! escapes in the names, and space anywhere JSON allows. Written clean, the reader must
//! keep exactly the model's kept names and mark exactly their IDs seen. Then the same
//! answer is broken one way: a named fault (an ID not asked about, an ID twice, a required
//! member dropped) must give its named error, and a cut at any byte or one byte changed
//! must give an error or a result inside every bound.
//!
//! The run fails with `error.LimitMissed` unless names were kept and left out and each
//! named fault came up. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const names = cc.esi.names;

pub const Error = error{ Mismatch, LimitMissed };

const Fault = enum(u8) { not_asked, repeated, dropped };

/// IDs asked per iteration. Reason: the limits themselves are unit-tested; short answers
/// keep 100,000 iterations quick.
const asked_max: u32 = 8;
const body_size_max: u32 = 8 * 1024;

const Counts = struct {
    iterations: u32 = 0,
    kept: u32 = 0,
    left_out: u32 = 0,
    faults: [3]u32 = @splat(0),
};

/// One answered ID as the model draws it.
const Entry = struct {
    id: u32,
    category: ?names.Category,
    /// The name's bytes as the reader must give them back.
    text: [names.name_size_max + 8]u8,
    len: u32,

    fn kept(entry: *const Entry) bool {
        assert(entry.len <= entry.text.len);
        if (entry.category == null or entry.len == 0 or entry.len > names.name_size_max) return false;
        for (entry.text[0..entry.len]) |byte| if (byte < 0x20 or byte == 0x7f) return false;
        return true;
    }
};

const State = struct {
    asked: [asked_max]u32 = undefined,
    asked_len: u32 = 0,
    entries: [asked_max]Entry = undefined,
    entries_len: u32 = 0,
    body: [body_size_max]u8 = undefined,
    broken: [body_size_max]u8 = undefined,
    out: [asked_max]names.Name = undefined,
    seen: [asked_max]bool = undefined,
};

fn drawAsked(random: std.Random, state: *State) void {
    state.asked_len = 1 + random.uintLessThan(u32, asked_max);
    var next: u32 = 1 + random.uintLessThan(u32, 1_000);
    for (state.asked[0..state.asked_len]) |*id| {
        id.* = next;
        next += 1 + random.uintLessThan(u32, 50_000_000);
    }
    assert(state.asked[state.asked_len - 1] <= names.id_max);
    assert(state.asked_len >= 1);
}

fn drawName(random: std.Random, entry: *Entry) void {
    const shape = random.uintLessThan(u8, 10);
    entry.len = switch (shape) {
        0 => 0,
        1 => names.name_size_max + 1 + random.uintLessThan(u32, 7),
        2 => names.name_size_max,
        else => 1 + random.uintLessThan(u32, 24),
    };
    for (entry.text[0..entry.len]) |*byte| byte.* = 0x20 + random.uintLessThan(u8, 0x5f);
    if (entry.len > 0 and shape == 3) entry.text[random.uintLessThan(u32, entry.len)] = random.uintLessThan(u8, 0x20);
    assert(entry.len <= entry.text.len);
    assert(shape < 10);
}

/// Draws which asked IDs are answered, in a shuffled order.
fn drawEntries(random: std.Random, state: *State) void {
    state.entries_len = 0;
    for (state.asked[0..state.asked_len]) |id| {
        if (random.uintLessThan(u8, 5) == 0) continue;
        const entry = &state.entries[state.entries_len];
        entry.id = id;
        const categories = std.enums.values(names.Category);
        const pick = random.uintLessThan(u32, @intCast(categories.len + 1));
        entry.category = if (pick == categories.len) null else categories[pick];
        drawName(random, entry);
        state.entries_len += 1;
    }
    random.shuffle(Entry, state.entries[0..state.entries_len]);
    assert(state.entries_len <= state.asked_len);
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
        } else if (byte < 0x20 or random.uintLessThan(u8, 16) == 0) {
            try w.print("\\u{x:0>4}", .{byte});
        } else try w.writeByte(byte);
    }
    try w.writeByte('"');
    assert(w.end >= 2);
}

fn writeEntry(random: std.Random, w: *std.Io.Writer, entry: *const Entry, drop: ?u8) std.Io.Writer.Error!void {
    var order = [_]u8{ 0, 1, 2, 3 };
    random.shuffle(u8, &order);
    try w.writeByte('{');
    var first = true;
    for (order) |member| {
        if (drop == member) continue;
        if (member == 3 and random.boolean()) continue;
        if (!first) try w.writeByte(',');
        first = false;
        try space(random, w);
        switch (member) {
            0 => try w.print("\"id\":{d}", .{entry.id}),
            1 => {
                try w.writeAll("\"category\":");
                const text = if (entry.category) |category| @tagName(category) else "planet";
                try writeString(random, w, text);
            },
            2 => {
                try w.writeAll("\"name\":");
                try writeString(random, w, entry.text[0..entry.len]);
            },
            else => try w.writeAll("\"extra\":[1,{\"a\":null}]"),
        }
    }
    try w.writeByte('}');
    assert(w.end >= 2);
}

/// Writes the answer, with one fault when `fault` names one; returns its length.
fn writeAnswer(random: std.Random, state: *State, fault: ?Fault) std.Io.Writer.Error!u32 {
    var writer: std.Io.Writer = .fixed(&state.body);
    const w = &writer;
    try w.writeByte('[');
    const drop: ?u8 = if (fault == .dropped) random.uintLessThan(u8, 3) else null;
    const dropped_at = if (drop != null) random.uintLessThan(u32, state.entries_len) else 0;
    for (state.entries[0..state.entries_len], 0..) |*entry, index| {
        if (index > 0) try w.writeByte(',');
        try space(random, w);
        try writeEntry(random, w, entry, if (index == dropped_at) drop else null);
    }
    if (fault == .repeated) {
        try w.writeByte(',');
        try writeEntry(random, w, &state.entries[random.uintLessThan(u32, state.entries_len)], null);
    }
    if (fault == .not_asked) {
        if (state.entries_len > 0) try w.writeByte(',');
        var stranger: Entry = .{ .id = state.asked[state.asked_len - 1] + 1, .category = .region, .text = undefined, .len = 1 };
        stranger.text[0] = 'x';
        try writeEntry(random, w, &stranger, null);
    }
    try space(random, w);
    try w.writeByte(']');
    assert(w.end <= body_size_max);
    return @intCast(w.end);
}

fn checkClean(state: *State, len: u32, counts: *Counts) Error!void {
    const count = names.parse(state.body[0..len], state.asked[0..state.asked_len], state.seen[0..state.asked_len], &state.out) catch
        return error.Mismatch;
    var expected: u32 = 0;
    for (state.entries[0..state.entries_len]) |*entry| {
        if (!entry.kept()) {
            counts.left_out += 1;
            continue;
        }
        const name = &state.out[expected];
        if (name.id != entry.id or name.category != entry.category.?) return error.Mismatch;
        if (!std.mem.eql(u8, name.slice(), entry.text[0..entry.len])) return error.Mismatch;
        expected += 1;
    }
    if (count != expected) return error.Mismatch;
    counts.kept += count;
    for (state.asked[0..state.asked_len], state.seen[0..state.asked_len]) |id, seen| {
        const kept = for (state.out[0..count]) |name| {
            if (name.id == id) break true;
        } else false;
        if (seen != kept) return error.Mismatch;
    }
}

/// A broken answer may be refused or read; what is read stays inside every bound.
fn checkBroken(state: *State, len: u32) Error!void {
    const asked = state.asked[0..state.asked_len];
    const count = names.parse(state.broken[0..len], asked, state.seen[0..asked.len], &state.out) catch return;
    if (count > asked.len) return error.Mismatch;
    for (state.out[0..count]) |*name| {
        if (name.len == 0 or name.len > names.name_size_max) return error.Mismatch;
        if (std.sort.binarySearch(u32, asked, name.id, orderId) == null) return error.Mismatch;
        for (name.slice()) |byte| if (byte < 0x20 or byte == 0x7f) return error.Mismatch;
    }
}

fn orderId(key: u32, item: u32) std.math.Order {
    return std.math.order(key, item);
}

fn step(random: std.Random, state: *State, counts: *Counts) Error!void {
    drawAsked(random, state);
    drawEntries(random, state);
    const len = writeAnswer(random, state, null) catch return error.Mismatch;
    try checkClean(state, len, counts);
    const faults = std.enums.values(Fault);
    const fault = faults[random.uintLessThan(usize, faults.len)];
    if (state.entries_len > 0 or fault == .not_asked) {
        const faulty = writeAnswer(random, state, fault) catch return error.Mismatch;
        const expected: names.ParseError = switch (fault) {
            .not_asked => error.IdNotAsked,
            .repeated => error.IdRepeated,
            .dropped => error.FieldInvalid,
        };
        const asked = state.asked[0..state.asked_len];
        const result = names.parse(state.body[0..faulty], asked, state.seen[0..asked.len], &state.out);
        if (result) |_| return error.Mismatch else |err| if (err != expected) return error.Mismatch;
        counts.faults[@backingInt(fault)] += 1;
    }
    // One cut, then one byte changed, on the clean answer.
    const clean = writeAnswer(random, state, null) catch return error.Mismatch;
    const cut = random.uintLessThan(u32, clean);
    @memcpy(state.broken[0..cut], state.body[0..cut]);
    try checkBroken(state, cut);
    @memcpy(state.broken[0..clean], state.body[0..clean]);
    state.broken[random.uintLessThan(u32, clean)] = random.int(u8);
    try checkBroken(state, clean);
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x4a3e_4a3e_4a3e_4a3e);
    const random = prng.random();
    const static = struct {
        var state: State = .{};
    };
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &static.state, &counts) catch |err| {
            std.debug.print("fuzz names: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz names: seed={d} kept={d} left out={d} faults={any}\n", .{ seed, counts.kept, counts.left_out, counts.faults });
    if (counts.kept == 0 or counts.left_out == 0) return error.LimitMissed;
    for (counts.faults) |faults| if (faults == 0) return error.LimitMissed;
}
