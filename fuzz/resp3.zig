//! Fuzz target for Valkey's RESP3 codec (`cc.valkey.resp3`).
//!
//! Each iteration does one of three things:
//!   - draws a reply of every type the decoder takes, nested up to one level past the
//!     depth limit, writes it with a model encoder and decodes it into a table of a drawn
//!     size. A model walk of the drawn values says what must come back: the values
//!     themselves and the whole input taken, or NestingTooDeep or ValuesTooMany at the
//!     first value that breaks a limit. A random shorter prefix of a reply that decodes must
//!     be Incomplete.
//!   - mutates such a reply (a byte changed, dropped or put in). The decoder may refuse
//!     it; if it takes it, the values must encode back to exactly the bytes it took, since
//!     the decoder only takes the canonical form. Refusals must come up under each name:
//!     a bad type, line, length and integer, and Incomplete.
//!   - encodes a drawn command and decodes it again: an array of the same bulk strings.
//!
//! The run fails with `error.LimitMissed` unless it reached every value type, both limit
//! errors, Incomplete, mutated replies both taken and refused, and commands. Every loop
//! is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const resp3 = cc.valkey.resp3;
const Value = resp3.Value;
const depth_max = cc.constants.valkey_reply_depth_max;

pub const Error = error{ Mismatch, LimitMissed };

/// Values drawn in one reply, and the most the decoder's table holds here.
const values_drawn_max: u32 = 48;
const table_max: u32 = 64;
const pool_size: u32 = 2048;
const text_size: u32 = 8192;
const string_len_max: u32 = 24;
const children_max: u32 = 4;

/// Bulk strings may hold anything; simple strings and errors no CR or LF.
const bulk_alphabet = "aZ09 -:+$*%_\r\n\x00\xff";
const line_alphabet = "aZ09 -:+$*%_\x00\xff";
/// Bytes a mutation puts in: type bytes, digits, signs and line ends.
const mutation_alphabet = "+-:_$*%#>,!0123456789\r\nx";
const integer_edges = [_]i64{ 0, 1, -1, 10, std.math.maxInt(i64), std.math.minInt(i64) };

comptime {
    assert(values_drawn_max < table_max);
    assert(table_max <= cc.constants.valkey_reply_values_max);
    assert(text_size <= cc.constants.valkey_message_size_max);
    // A drawn reply always fits the text buffer: each value's bytes are at most a
    // header of 24 bytes, a string and CRLF.
    assert(values_drawn_max * (24 + string_len_max + 2) <= text_size);
}

const Draw = struct {
    values: [values_drawn_max]Value = undefined,
    /// The nesting level each value sits at.
    depths: [values_drawn_max]u32 = undefined,
    count: u32 = 0,
    pool: [pool_size]u8 = undefined,
    pool_len: u32 = 0,
    text: [text_size]u8 = undefined,
    text_len: u32 = 0,

    fn string(self: *Draw, random: std.Random, alphabet: []const u8) []const u8 {
        const len = random.uintAtMost(u32, string_len_max);
        assert(self.pool_len + len <= pool_size);
        const start = self.pool_len;
        for (self.pool[start..][0..len]) |*byte| {
            byte.* = alphabet[random.uintLessThan(u32, @intCast(alphabet.len))];
        }
        self.pool_len += len;
        assert(self.pool_len <= pool_size);
        return self.pool[start..self.pool_len];
    }
};

const Counts = struct {
    iterations: u32 = 0,
    kinds: [@typeInfo(std.meta.Tag(Value)).@"enum".field_names.len]u32 = @splat(0),
    incomplete: u32 = 0,
    too_deep: u32 = 0,
    too_many: u32 = 0,
    mutated_taken: u32 = 0,
    mutated_refused: u32 = 0,
    refused_type: u32 = 0,
    refused_line: u32 = 0,
    refused_length: u32 = 0,
    refused_integer: u32 = 0,
    refused_incomplete: u32 = 0,
    commands: u32 = 0,
};

/// Draws one value at `depth` that owes no more than `room` elements.
fn drawValue(random: std.Random, draw: *Draw, depth: u32, room: u32) Value {
    assert(depth <= depth_max + 1);
    assert(draw.count < values_drawn_max);
    const aggregate_allowed = depth <= depth_max;
    const choice = random.uintLessThan(u32, if (aggregate_allowed) 9 else 5);
    const value: Value = switch (choice) {
        0 => .{ .simple_string = draw.string(random, line_alphabet) },
        1 => .{ .simple_error = draw.string(random, line_alphabet) },
        2 => .{ .bulk_string = draw.string(random, bulk_alphabet) },
        3 => .{ .integer = if (random.boolean())
            integer_edges[random.uintLessThan(u32, integer_edges.len)]
        else
            random.int(i64) },
        4 => .null,
        5, 6, 7 => .{ .array = random.uintAtMost(u32, @min(children_max, room)) },
        else => .{ .map = random.uintAtMost(u32, @min(children_max, room) / 2) },
    };
    assert(childrenOf(value) <= room);
    return value;
}

fn childrenOf(value: Value) u32 {
    const children: u32 = switch (value) {
        .array => |elements| elements,
        .map => |pairs| 2 * pairs,
        else => 0,
    };
    // Only drawn values come here, and none promises more than children_max elements.
    assert(children <= children_max);
    assert(value != .map or children % 2 == 0);
    return children;
}

/// Draws a whole reply into `draw.values`, in prefix order, the way the decoder walks it.
fn drawReply(random: std.Random, draw: *Draw) void {
    draw.* = .{ .pool_len = 0, .count = 0, .text_len = 0 };
    var pending: [depth_max + 3]u32 = @splat(0);
    pending[0] = 1;
    var depth: u32 = 0;
    var promised: u32 = 1;
    while (draw.count < values_drawn_max) {
        assert(draw.count < promised);
        const value = drawValue(random, draw, depth, values_drawn_max - promised);
        draw.values[draw.count] = value;
        draw.depths[draw.count] = depth;
        draw.count += 1;
        pending[depth] -= 1;
        const children = childrenOf(value);
        if (children > 0) {
            promised += children;
            depth += 1;
            pending[depth] = children;
        }
        while (depth > 0 and pending[depth] == 0) depth -= 1;
        if (depth == 0 and pending[0] == 0) break;
    }
    assert(draw.count == promised);
    assert(promised <= values_drawn_max);
}

/// Writes `values` as RESP3 into `out` and returns the length.
fn encodeValues(values: []const Value, out: []u8) Error!u32 {
    assert(values.len > 0);
    assert(out.len > 0);
    var length: u32 = 0;
    for (values) |value| {
        const rest = out[length..];
        const written = switch (value) {
            .simple_string => |text| std.fmt.bufPrint(rest, "+{s}\r\n", .{text}),
            .simple_error => |text| std.fmt.bufPrint(rest, "-{s}\r\n", .{text}),
            .bulk_string => |text| std.fmt.bufPrint(rest, "${d}\r\n{s}\r\n", .{ text.len, text }),
            .integer => |integer| std.fmt.bufPrint(rest, ":{d}\r\n", .{integer}),
            .null => std.fmt.bufPrint(rest, "_\r\n", .{}),
            .array => |elements| std.fmt.bufPrint(rest, "*{d}\r\n", .{elements}),
            .map => |pairs| std.fmt.bufPrint(rest, "%{d}\r\n", .{pairs}),
        } catch return error.Mismatch;
        length += @intCast(written.len);
    }
    assert(length <= out.len);
    return length;
}

fn sameValue(expected: Value, actual: Value) bool {
    if (std.meta.activeTag(expected) != std.meta.activeTag(actual)) return false;
    return switch (expected) {
        .simple_string => |text| std.mem.eql(u8, text, actual.simple_string),
        .simple_error => |text| std.mem.eql(u8, text, actual.simple_error),
        .bulk_string => |text| std.mem.eql(u8, text, actual.bulk_string),
        .integer => |integer| integer == actual.integer,
        .null => true,
        .array => |elements| elements == actual.array,
        .map => |pairs| pairs == actual.map,
    };
}

fn isError(result: resp3.DecodeError!resp3.Reply, expected: resp3.DecodeError) bool {
    const got = if (result) |_| return false else |err| err;
    return got == expected;
}

/// What decoding the drawn reply into a table of `table_len` must give: null for the
/// whole reply, or the error at the first value that breaks a limit.
fn expectedError(draw: *const Draw, table_len: u32) ?resp3.DecodeError {
    assert(draw.count > 0);
    assert(table_len > 0);
    var promised: u32 = 1;
    for (draw.values[0..draw.count], draw.depths[0..draw.count]) |value, depth| {
        const aggregate = value == .array or value == .map;
        if (aggregate and depth == depth_max) return error.NestingTooDeep;
        const children = childrenOf(value);
        if (children == 0) continue;
        if (children > table_len - promised) return error.ValuesTooMany;
        promised += children;
    }
    // Within both limits, every value was promised and the table held them all.
    assert(promised == draw.count);
    assert(promised <= table_len);
    return null;
}

/// Draws a reply, decodes it into a table of a drawn size and checks the answer.
fn stepReply(random: std.Random, draw: *Draw, counts: *Counts) Error!void {
    drawReply(random, draw);
    draw.text_len = try encodeValues(draw.values[0..draw.count], &draw.text);
    const text = draw.text[0..draw.text_len];
    var table: [table_max]Value = undefined;
    const table_len = if (random.uintLessThan(u32, 4) == 0)
        random.intRangeAtMost(u32, 1, draw.count)
    else
        table_max;
    assert(table_len <= table_max);
    const expected = expectedError(draw, table_len);
    const result = resp3.decode(text, table[0..table_len]);
    if (expected) |err| {
        if (!isError(result, err)) return error.Mismatch;
        if (err == error.NestingTooDeep) counts.too_deep += 1 else counts.too_many += 1;
        return;
    }
    const reply = result catch return error.Mismatch;
    if (reply.consumed != text.len or reply.count != draw.count) return error.Mismatch;
    for (draw.values[0..draw.count], table[0..reply.count]) |want, got| {
        if (!sameValue(want, got)) return error.Mismatch;
        counts.kinds[@backingInt(got)] += 1;
    }
    const cut = random.uintLessThan(u32, draw.text_len);
    const partial = resp3.decode(text[0..cut], table[0..table_len]);
    if (!isError(partial, error.Incomplete)) return error.Mismatch;
    counts.incomplete += 1;
}

/// Draws a reply, changes one byte, drops one or puts one in, and checks that whatever
/// the decoder takes is canonical.
fn stepMutated(random: std.Random, draw: *Draw, counts: *Counts) Error!void {
    drawReply(random, draw);
    draw.text_len = try encodeValues(draw.values[0..draw.count], draw.text[0 .. text_size - 1]);
    assert(draw.text_len < text_size);
    const at = random.uintLessThan(u32, draw.text_len);
    const byte = mutation_alphabet[random.uintLessThan(u32, mutation_alphabet.len)];
    switch (random.uintLessThan(u32, 3)) {
        0 => draw.text[at] = byte,
        1 => {
            @memmove(draw.text[at .. draw.text_len - 1], draw.text[at + 1 .. draw.text_len]);
            draw.text_len -= 1;
        },
        else => {
            @memmove(draw.text[at + 1 .. draw.text_len + 1], draw.text[at..draw.text_len]);
            draw.text[at] = byte;
            draw.text_len += 1;
        },
    }
    const text = draw.text[0..draw.text_len];
    var table: [table_max]Value = undefined;
    const reply = resp3.decode(text, &table) catch |err| {
        counts.mutated_refused += 1;
        // Each refusal must come up under its own name, so a decoder that answers
        // Incomplete (or anything else) in place of a refusal misses a limit.
        switch (err) {
            error.TypeUnsupported => counts.refused_type += 1,
            error.LineInvalid => counts.refused_line += 1,
            error.LengthInvalid => counts.refused_length += 1,
            error.IntegerInvalid => counts.refused_integer += 1,
            error.Incomplete => counts.refused_incomplete += 1,
            else => {},
        }
        return;
    };
    if (reply.consumed == 0 or reply.consumed > text.len) return error.Mismatch;
    if (reply.count == 0 or reply.count > table_max) return error.Mismatch;
    var again: [text_size]u8 = undefined;
    const length = try encodeValues(table[0..reply.count], &again);
    if (!std.mem.eql(u8, again[0..length], text[0..reply.consumed])) return error.Mismatch;
    counts.mutated_taken += 1;
}

/// Encodes a drawn command and checks it decodes to the same arguments.
fn stepCommand(random: std.Random, draw: *Draw, counts: *Counts) Error!void {
    draw.* = .{ .pool_len = 0, .count = 0, .text_len = 0 };
    var arguments: [cc.constants.valkey_command_arguments_max][]const u8 = undefined;
    const count = random.intRangeAtMost(u32, 1, cc.constants.valkey_command_arguments_max);
    for (arguments[0..count]) |*argument| argument.* = draw.string(random, bulk_alphabet);
    const length = resp3.encodeCommand(&draw.text, arguments[0..count]) catch return error.Mismatch;
    var table: [table_max]Value = undefined;
    const reply = resp3.decode(draw.text[0..length], &table) catch return error.Mismatch;
    if (reply.consumed != length or reply.count != count + 1) return error.Mismatch;
    if (table[0] != .array or table[0].array != count) return error.Mismatch;
    for (arguments[0..count], table[1..reply.count]) |argument, value| {
        if (value != .bulk_string) return error.Mismatch;
        if (!std.mem.eql(u8, argument, value.bulk_string)) return error.Mismatch;
    }
    assert(count <= cc.constants.valkey_command_arguments_max);
    assert(length <= text_size);
    counts.commands += 1;
}

fn reachedAll(counts: *const Counts) bool {
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    assert(counts.commands <= counts.iterations);
    for (counts.kinds) |seen| {
        if (seen == 0) return false;
    }
    return counts.incomplete > 0 and counts.too_deep > 0 and counts.too_many > 0 and
        counts.mutated_taken > 0 and counts.mutated_refused > 0 and counts.commands > 0 and
        counts.refused_type > 0 and counts.refused_line > 0 and counts.refused_length > 0 and
        counts.refused_integer > 0 and counts.refused_incomplete > 0;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x7e5b_3c0d_ec0d_e5ee);
    const random = prng.random();
    var counts: Counts = .{};
    var draw: Draw = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        const result = switch (random.uintLessThan(u32, 4)) {
            0, 1 => stepReply(random, &draw, &counts),
            2 => stepMutated(random, &draw, &counts),
            else => stepCommand(random, &draw, &counts),
        };
        result catch |err| {
            std.debug.print("fuzz resp3: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz resp3: seed={d} incomplete={d} too deep={d} too many={d} mutated taken={d} refused={d} commands={d}\n", .{
        seed,                 counts.incomplete,      counts.too_deep, counts.too_many,
        counts.mutated_taken, counts.mutated_refused, counts.commands,
    });
    if (!reachedAll(&counts)) return error.LimitMissed;
}
