//! Fuzz target for Postgres's message framing (`cc.pg.wire`).
//!
//! Each iteration does one of three things:
//!   - draws a backend message: a type byte (one of protocol 3.0's, or now and then one
//!     that isn't), a body near its type's size rule, a length word that is honest, small,
//!     negative, near the message limit or random, and a cut. A model with its own table
//!     of 3.0's types says what `decodeFrame` must give: the message, or the first rule it
//!     breaks, or Incomplete.
//!   - draws a list of fields, writes them with a `Writer` into a buffer of the exact size
//!     or shorter, and checks the bytes against a model encoder (or BufferTooSmall with
//!     nothing written). The body is then read back with a `Reader`, whole, cut short or
//!     with a byte too many, and each field or the error the model expects must come back.
//!   - feeds random bytes: any frame taken must agree with its own header.
//!
//! The run fails with `error.LimitMissed` unless it reached every backend type, every frame
//! error, every reader error, writes refused and taken, and whole reads. Every loop is
//! bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const wire = cc.pg.wire;

pub const Error = error{ Mismatch, LimitMissed };

const body_drawn_max: u32 = 64;
const input_size: u32 = wire.header_size + body_drawn_max + 8;
const fields_max: u32 = 8;
const string_len_max: u32 = 12;
const body_size: u32 = fields_max * (string_len_max + 1);

/// The model's own table of protocol 3.0's backend types: type byte, smallest body, and
/// whether the body is exactly that size.
const ModelType = struct { byte: u8, min: u32, exact: bool };
const model_types = [_]ModelType{
    .{ .byte = 'R', .min = 4, .exact = false }, .{ .byte = 'K', .min = 8, .exact = true },
    .{ .byte = '2', .min = 0, .exact = true },  .{ .byte = '3', .min = 0, .exact = true },
    .{ .byte = 'C', .min = 1, .exact = false }, .{ .byte = 'd', .min = 0, .exact = false },
    .{ .byte = 'c', .min = 0, .exact = true },  .{ .byte = 'G', .min = 3, .exact = false },
    .{ .byte = 'H', .min = 3, .exact = false }, .{ .byte = 'W', .min = 3, .exact = false },
    .{ .byte = 'D', .min = 2, .exact = false }, .{ .byte = 'I', .min = 0, .exact = true },
    .{ .byte = 'E', .min = 1, .exact = false }, .{ .byte = 'V', .min = 4, .exact = false },
    .{ .byte = 'v', .min = 8, .exact = false }, .{ .byte = 'n', .min = 0, .exact = true },
    .{ .byte = 'N', .min = 1, .exact = false }, .{ .byte = 'A', .min = 6, .exact = false },
    .{ .byte = 't', .min = 2, .exact = false }, .{ .byte = 'S', .min = 2, .exact = false },
    .{ .byte = '1', .min = 0, .exact = true },  .{ .byte = 's', .min = 0, .exact = true },
    .{ .byte = 'Z', .min = 1, .exact = true },  .{ .byte = 'T', .min = 2, .exact = false },
};
/// Type bytes outside 3.0, some of them frontend types.
const unknown_types = "QPBXFpfx\x00\xff";

comptime {
    assert(model_types.len == std.enums.values(wire.Backend).len);
}

const frame_errors = [_]wire.FrameError{
    error.Incomplete,      error.TypeUnknown,     error.LengthInvalid,
    error.MessageTooLarge, error.BodySizeInvalid,
};
const body_errors = [_]wire.BodyError{
    error.BodyTruncated, error.StringUnterminated, error.BodyTrailing,
    error.CountInvalid,  error.LengthInvalid,
};

const Counts = struct {
    iterations: u32 = 0,
    kinds: [model_types.len]u32 = @splat(0),
    frame_errors: [frame_errors.len]u32 = @splat(0),
    body_errors: [body_errors.len]u32 = @splat(0),
    writes_taken: u32 = 0,
    writes_refused: u32 = 0,
    reads_whole: u32 = 0,
    random_taken: u32 = 0,

    fn frameError(self: *Counts, err: wire.FrameError) void {
        for (frame_errors, &self.frame_errors) |known, *seen| {
            if (known == err) {
                seen.* += 1;
                return;
            }
        }
        unreachable;
    }

    fn bodyError(self: *Counts, err: wire.BodyError) void {
        for (body_errors, &self.body_errors) |known, *seen| {
            if (known == err) {
                seen.* += 1;
                return;
            }
        }
        unreachable;
    }
};

/// What `decodeFrame` must give for a message drawn with these parts, cut to `available`.
fn expectedFrame(model: ?ModelType, length: i32, available: u32) wire.FrameError!u32 {
    assert(available <= input_size);
    if (available == 0) return error.Incomplete;
    const rule = model orelse return error.TypeUnknown;
    if (available < wire.header_size) return error.Incomplete;
    if (length < 4) return error.LengthInvalid;
    const body: u64 = @as(u64, @intCast(length)) - 4;
    if (body > wire.body_size_max) return error.MessageTooLarge;
    if (body < rule.min or (rule.exact and body != rule.min)) return error.BodySizeInvalid;
    if (available < wire.header_size + body) return error.Incomplete;
    return @intCast(body);
}

fn drawLength(random: std.Random, body: u32) i32 {
    assert(body <= body_drawn_max);
    const choice = random.uintLessThan(u32, 8);
    const length: i32 = switch (choice) {
        0, 1, 2, 3 => @intCast(4 + body),
        4 => random.intRangeAtMost(i32, -1, 5),
        5 => @intCast(@as(i64, wire.body_size_max) + 4 + random.intRangeAtMost(i64, -1, 1)),
        6 => random.int(i32),
        else => std.math.minInt(i32),
    };
    assert(choice > 3 or length - 4 == body);
    return length;
}

fn stepFrame(random: std.Random, counts: *Counts) Error!void {
    var input: [input_size]u8 = undefined;
    random.bytes(&input);
    const known = random.uintLessThan(u32, 8) != 0;
    const model: ?ModelType = if (known) model_types[random.uintLessThan(usize, model_types.len)] else null;
    input[0] = if (model) |rule| rule.byte else unknown_types[random.uintLessThan(usize, unknown_types.len)];
    const base: u32 = if (model) |rule| rule.min else 0;
    const body: u32 = switch (random.uintLessThan(u32, 4)) {
        0 => base -| 1,
        1 => base,
        2 => base + 1,
        else => random.uintAtMost(u32, body_drawn_max),
    };
    const length = drawLength(random, body);
    std.mem.writeInt(i32, input[1..5], length, .big);
    const whole: u32 = wire.header_size + body;
    // Most draws are whole, some with bytes of the next message after them.
    const available: u32 = switch (random.uintLessThan(u32, 4)) {
        0 => random.uintAtMost(u32, whole),
        1 => random.uintAtMost(u32, input_size),
        else => whole,
    };
    const expected = expectedFrame(model, length, available);
    const actual = wire.decodeFrame(input[0..available]);
    if (expected) |body_length| {
        const frame = actual catch return error.Mismatch;
        if (@backingInt(frame.kind) != input[0]) return error.Mismatch;
        if (frame.consumed != wire.header_size + body_length) return error.Mismatch;
        if (frame.body.ptr != input[wire.header_size..].ptr) return error.Mismatch;
        if (frame.body.len != body_length) return error.Mismatch;
        const index = std.mem.findScalar(u8, kindBytes(), input[0]).?;
        counts.kinds[index] += 1;
    } else |err| {
        if (actual) |_| return error.Mismatch else |got| if (got != err) return error.Mismatch;
        counts.frameError(err);
    }
}

fn kindBytes() []const u8 {
    const bytes = comptime blk: {
        var out: [model_types.len]u8 = undefined;
        for (model_types, 0..) |rule, index| out[index] = rule.byte;
        break :blk out;
    };
    assert(bytes.len == model_types.len);
    assert(bytes[0] == model_types[0].byte);
    return &bytes;
}

const Field = union(enum) {
    byte: u8,
    int16: i16,
    int32: i32,
    string: []const u8,
    bytes: []const u8,
    /// An int16 count read back with this limit.
    count: struct { value: i16, max: u16 },
    /// An int32 length: -1 for null, under -1 refused.
    length: i32,
};

/// The error a field's own rule gives when read back whole, if any.
fn ruleError(field: Field) ?wire.BodyError {
    return switch (field) {
        .count => |c| if (c.value < 0 or c.value > c.max) error.CountInvalid else null,
        .length => |value| if (value < -1) error.LengthInvalid else null,
        else => null,
    };
}

const Fields = struct {
    items: [fields_max]Field = undefined,
    /// Each field's end in the body.
    ends: [fields_max]u32 = undefined,
    count: u32 = 0,
    text: [fields_max * string_len_max]u8 = undefined,
    body: [body_size]u8 = undefined,
    body_len: u32 = 0,
};

/// Draws fields and writes the model's body for them: big-endian integers, strings with
/// their zero, bytes as they are.
fn drawFields(random: std.Random, fields: *Fields) void {
    fields.count = random.uintAtMost(u32, fields_max);
    fields.body_len = 0;
    for (0..fields.count) |index| {
        const text = fields.text[index * string_len_max ..][0..random.uintAtMost(u32, string_len_max)];
        random.bytes(text);
        const field: Field = switch (random.uintLessThan(u32, 7)) {
            5 => .{ .count = .{ .value = random.intRangeAtMost(i16, -2, 10), .max = random.uintAtMost(u16, 8) } },
            6 => .{ .length = switch (random.uintLessThan(u32, 4)) {
                0 => -1,
                1 => random.intRangeAtMost(i32, std.math.minInt(i32), -2),
                2 => random.intRangeAtMost(i32, 0, 16),
                else => random.int(i32),
            } },
            0 => .{ .byte = random.int(u8) },
            1 => .{ .int16 = random.int(i16) },
            2 => .{ .int32 = random.int(i32) },
            3 => blk: {
                for (text) |*c| c.* |= 1;
                break :blk .{ .string = text };
            },
            else => .{ .bytes = text },
        };
        const out = fields.body[fields.body_len..];
        const size: u32 = switch (field) {
            .byte => |value| blk: {
                out[0] = value;
                break :blk 1;
            },
            .int16 => |value| blk: {
                std.mem.writeInt(i16, out[0..2], value, .big);
                break :blk 2;
            },
            .int32, .length => |value| blk: {
                std.mem.writeInt(i32, out[0..4], value, .big);
                break :blk 4;
            },
            .count => |c| blk: {
                std.mem.writeInt(i16, out[0..2], c.value, .big);
                break :blk 2;
            },
            .string => |value| blk: {
                @memcpy(out[0..value.len], value);
                out[value.len] = 0;
                break :blk @intCast(value.len + 1);
            },
            .bytes => |value| blk: {
                @memcpy(out[0..value.len], value);
                break :blk @intCast(value.len);
            },
        };
        fields.items[index] = field;
        fields.body_len += size;
        fields.ends[index] = fields.body_len;
    }
    assert(fields.body_len <= body_size);
    assert(fields.count == 0 or fields.ends[fields.count - 1] == fields.body_len);
}

fn writeFields(writer: *wire.Writer, kind: wire.Frontend, fields: *const Fields) wire.EncodeError!void {
    assert(fields.count <= fields_max);
    assert(fields.count == 0 or (kind != .sync and kind != .flush and kind != .terminate));
    try writer.begin(kind);
    for (fields.items[0..fields.count]) |field| {
        switch (field) {
            .byte => |value| try writer.byte(value),
            .int16 => |value| try writer.int16(value),
            .int32, .length => |value| try writer.int32(value),
            .count => |c| try writer.int16(c.value),
            .string => |value| try writer.string(value),
            .bytes => |value| try writer.bytes(value),
        }
    }
    writer.finish();
}

fn stepFields(random: std.Random, fields: *Fields, counts: *Counts) Error!void {
    drawFields(random, fields);
    const kinds = [_]wire.Frontend{ .bind, .close, .describe, .execute, .parse, .password, .query };
    const empty = [_]wire.Frontend{ .sync, .flush, .terminate };
    const kind = if (fields.count == 0 and random.boolean())
        empty[random.uintLessThan(usize, empty.len)]
    else
        kinds[random.uintLessThan(usize, kinds.len)];
    const whole = wire.header_size + fields.body_len;
    var buffer: [body_size + wire.header_size]u8 = undefined;
    const size = if (random.uintLessThan(u32, 4) == 0) random.uintLessThan(u32, whole) else whole;
    var writer: wire.Writer = .init(buffer[0..size]);
    writeFields(&writer, kind, fields) catch |err| {
        if (err != error.BufferTooSmall or size >= whole) return error.Mismatch;
        if (writer.written().len != 0 or writer.open) return error.Mismatch;
        counts.writes_refused += 1;
        return;
    };
    if (size != whole) return error.Mismatch;
    const out = writer.written();
    if (out.len != whole or out[0] != @backingInt(kind)) return error.Mismatch;
    if (std.mem.readInt(i32, out[1..5], .big) != whole - 1) return error.Mismatch;
    if (!std.mem.eql(u8, out[wire.header_size..], fields.body[0..fields.body_len])) return error.Mismatch;
    counts.writes_taken += 1;
    try readFields(random, fields, out[wire.header_size..], counts);
}

/// Reads `body` back field by field, cut short, whole, or with one byte too many.
fn readFields(random: std.Random, fields: *const Fields, body: []const u8, counts: *Counts) Error!void {
    assert(body.len == fields.body_len);
    assert(body.len <= body_size);
    var copy: [body_size + 1]u8 = undefined;
    @memcpy(copy[0..body.len], body);
    copy[body.len] = random.int(u8);
    const cut: u32 = switch (random.uintLessThan(u32, 3)) {
        0 => random.uintAtMost(u32, fields.body_len),
        1 => fields.body_len + 1,
        else => fields.body_len,
    };
    var reader: wire.Reader = .init(copy[0..cut]);
    for (fields.items[0..fields.count], fields.ends[0..fields.count]) |field, end| {
        const result = readField(&reader, field);
        if (end <= cut) {
            if (ruleError(field)) |expected| {
                // A refused count or length takes nothing.
                const size: u32 = if (field == .length) 4 else 2;
                if (reader.position + size != end) return error.Mismatch;
                if (result) |_| return error.Mismatch else |err| if (err != expected) return error.Mismatch;
                counts.bodyError(expected);
                return;
            }
            const same = result catch return error.Mismatch;
            if (!same) return error.Mismatch;
            continue;
        }
        const expected: wire.BodyError = if (field == .string) error.StringUnterminated else error.BodyTruncated;
        if (result) |_| return error.Mismatch else |err| if (err != expected) return error.Mismatch;
        counts.bodyError(expected);
        return;
    }
    if (cut > fields.body_len) {
        if (reader.finish()) |_| return error.Mismatch else |err| if (err != error.BodyTrailing) return error.Mismatch;
        counts.bodyError(error.BodyTrailing);
        return;
    }
    reader.finish() catch return error.Mismatch;
    counts.reads_whole += 1;
}

/// Reads `field` and says whether the value matches.
fn readField(reader: *wire.Reader, field: Field) wire.BodyError!bool {
    const before = reader.remaining();
    const same = switch (field) {
        .byte => |value| value == try reader.byte(),
        .int16 => |value| value == try reader.int16(),
        .int32 => |value| value == try reader.int32(),
        .string => |value| std.mem.eql(u8, value, try reader.string()),
        .bytes => |value| std.mem.eql(u8, value, try reader.bytes(@intCast(value.len))),
        .count => |c| c.value == try reader.count(c.max),
        .length => |value| if (try reader.length()) |got| got == value else value == -1,
    };
    assert(reader.remaining() < before or (field == .bytes and field.bytes.len == 0));
    assert(reader.remaining() <= before);
    return same;
}

fn stepRandom(random: std.Random, counts: *Counts) Error!void {
    var input: [32]u8 = undefined;
    const len = random.uintAtMost(u32, input.len);
    random.bytes(input[0..len]);
    // Small length words, so some random inputs hold a whole message.
    if (len >= 5 and random.boolean()) input[1..4].* = @splat(0);
    if (len >= 1 and random.boolean()) input[0] = model_types[random.uintLessThan(usize, model_types.len)].byte;
    const frame = wire.decodeFrame(input[0..len]) catch return;
    const rule = for (model_types) |model| {
        if (model.byte == input[0]) break model;
    } else return error.Mismatch;
    if (frame.body.len < rule.min or (rule.exact and frame.body.len != rule.min)) return error.Mismatch;
    if (frame.consumed > len or frame.consumed != wire.header_size + frame.body.len) return error.Mismatch;
    if (std.mem.readInt(i32, input[1..5], .big) != frame.body.len + 4) return error.Mismatch;
    if (@backingInt(frame.kind) != input[0]) return error.Mismatch;
    counts.random_taken += 1;
}

fn reachedAll(counts: *const Counts) bool {
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    assert(counts.writes_taken + counts.writes_refused <= counts.iterations);
    for (counts.kinds) |seen| if (seen == 0) return false;
    for (counts.frame_errors) |seen| if (seen == 0) return false;
    for (counts.body_errors) |seen| if (seen == 0) return false;
    return counts.writes_taken > 0 and counts.writes_refused > 0 and counts.reads_whole > 0 and
        counts.random_taken > 0;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x9a_3e5f_0b1e_c0de);
    const random = prng.random();
    var counts: Counts = .{};
    var fields: Fields = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        const result = switch (random.uintLessThan(u32, 4)) {
            0, 1 => stepFrame(random, &counts),
            2 => stepFields(random, &fields, &counts),
            else => stepRandom(random, &counts),
        };
        result catch |err| {
            std.debug.print("fuzz pg_wire: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz pg_wire: seed={d} writes taken={d} refused={d} whole reads={d} random taken={d}\n", .{
        seed, counts.writes_taken, counts.writes_refused, counts.reads_whole, counts.random_taken,
    });
    if (!reachedAll(&counts)) return error.LimitMissed;
}
