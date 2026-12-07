//! Valkey's RESP3 wire format (roadmap core 13): commands out, replies in.
//!
//! Job:
//!   Encode a command as RESP3 sends it (an array of bulk strings), and decode one reply
//!   into a flat table of values, without allocating. The decoder is strict: for the types
//!   it takes, it takes only the canonical form Valkey writes, so a decoded reply encodes
//!   back to exactly the bytes it came from. Push frames (pub/sub), sets, doubles and the
//!   other RESP3 types come with the slices that need them.
//!
//! Inputs:
//!   `encodeCommand`: the arguments, the command's name first, and a buffer.
//!   `decode`: the bytes read so far from a connection, and a table of values to fill.
//!
//! Outputs:
//!   `encodeCommand`: the command's length in the buffer, or a named error.
//!   `decode`: a `Reply` (the bytes it took and the values it wrote), `error.Incomplete`
//!   when the reply is not all there yet, or a named error for a reply that breaks a
//!   rule or a limit. Strings point into the input, so they live as long as its buffer.
//!   The caller reads into a buffer of valkey_message_size_max bytes: a full buffer that
//!   still holds no whole reply is MessageTooLarge, so a smaller buffer would wait forever.
//!
//! Values come out in prefix order: an array's elements, or a map's keys and values in
//! turn, follow it, each a whole value with its own elements. Types decoded: simple
//! strings (+), simple errors (-), integers (:), bulk strings ($), nulls (_), arrays (*)
//! and maps (%). Every other type is refused, as are RESP2's -1 lengths, signs and
//! leading zeros on numbers other than a single 0, "-0", and a bare CR or LF in a line.
//!
//! Limits (src/constants.zig):
//!   valkey_message_size_max, valkey_command_arguments_max, valkey_reply_values_max,
//!   valkey_reply_depth_max, valkey_line_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");

const message_size_max = constants.valkey_message_size_max;
const values_max = constants.valkey_reply_values_max;
const depth_max = constants.valkey_reply_depth_max;
const line_size_max = constants.valkey_line_size_max;

/// Digits in the largest u32, the widest length or count written or read.
const length_digits_max: u32 = 10;
/// Digits in the largest i64 magnitude.
const integer_digits_max: u32 = 19;

comptime {
    assert(constants.valkey_command_arguments_max >= 5);
    // The argument count is written as a u32 header.
    assert(constants.valkey_command_arguments_max <= std.math.maxInt(u32));
    // Positions are u32: a bulk string's end (its start, a length up to the message
    // limit, and CRLF) is summed in u64 and checked against the limit before narrowing.
    assert(@as(u64, message_size_max) * 2 + 2 <= std.math.maxInt(u32));
    assert(std.math.maxInt(u32) < std.math.pow(u64, 10, length_digits_max));
    assert(values_max <= message_size_max);
    assert(depth_max >= 3);
    // A line and its CRLF after a type byte fit in a message.
    assert(line_size_max + 3 <= message_size_max);
    // integer_digits_max digits reach past i64's magnitude (10^19 is computed in u64, so
    // they also fit it), and one digit fewer would not reach it.
    assert(std.math.pow(u64, 10, integer_digits_max) - 1 > @as(u64, 1) << 63);
    assert(std.math.pow(u64, 10, integer_digits_max - 1) < std.math.maxInt(i64));
    // constants.zig prices a decoded value at 24 bytes.
    assert(@sizeOf(Value) == 24);
}

/// One decoded value. Strings are slices of the input.
pub const Value = union(enum) {
    simple_string: []const u8,
    simple_error: []const u8,
    bulk_string: []const u8,
    integer: i64,
    null,
    /// The number of elements that follow.
    array: u32,
    /// The number of pairs that follow, each a key then a value.
    map: u32,
};

/// A whole reply: `consumed` bytes of input made `count` values.
pub const Reply = struct {
    consumed: u32,
    count: u32,
};

pub const EncodeError = error{
    /// No arguments, or more than valkey_command_arguments_max.
    ArgumentsCountInvalid,
    /// The command would be over valkey_message_size_max.
    CommandTooLarge,
    /// The command fits the limit but not the buffer given.
    BufferTooSmall,
};

pub const DecodeError = error{
    /// The reply isn't all there yet: read more and decode again from the start.
    Incomplete,
    /// The reply is over valkey_message_size_max.
    MessageTooLarge,
    /// A type byte this decoder doesn't take.
    TypeUnsupported,
    /// A line over valkey_line_size_max, holding a bare CR or LF, or not ending in CRLF;
    /// a null with text; a bulk string not followed by CRLF.
    LineInvalid,
    /// A length or count that isn't plain decimal digits, or is over its limit.
    LengthInvalid,
    /// An integer that isn't canonical decimal, or is outside i64.
    IntegerInvalid,
    /// Arrays and maps nested deeper than valkey_reply_depth_max.
    NestingTooDeep,
    /// More values than the table holds.
    ValuesTooMany,
};

/// Writes `arguments` into `buffer` as one RESP3 command and returns its length.
pub fn encodeCommand(buffer: []u8, arguments: []const []const u8) EncodeError!u32 {
    if (arguments.len == 0) return error.ArgumentsCountInvalid;
    if (arguments.len > constants.valkey_command_arguments_max) return error.ArgumentsCountInvalid;
    const size = commandSize(arguments);
    if (size > message_size_max) return error.CommandTooLarge;
    if (size > buffer.len) return error.BufferTooSmall;
    const count: u32 = @intCast(arguments.len);

    var position: u32 = writeHeader(buffer, 0, '*', count);
    for (arguments) |argument| {
        const length: u32 = @intCast(argument.len);
        position = writeHeader(buffer, position, '$', length);
        @memcpy(buffer[position..][0..length], argument);
        position += length;
        buffer[position] = '\r';
        buffer[position + 1] = '\n';
        position += 2;
    }
    assert(position == size);
    assert(buffer[0] == '*');
    return position;
}

/// The bytes `arguments` take as a command. Summed in u64, so an over-long argument
/// can't wrap the total.
fn commandSize(arguments: []const []const u8) u64 {
    assert(arguments.len > 0);
    assert(arguments.len <= constants.valkey_command_arguments_max);
    var size: u64 = headerSize(@intCast(arguments.len));
    for (arguments) |argument| {
        // An argument over the message limit makes the command too large whatever its
        // header; capping it keeps the header's length within u32.
        if (argument.len > message_size_max) return @as(u64, message_size_max) + 1;
        const length: u32 = @intCast(argument.len);
        size += headerSize(length) + length + 2;
    }
    assert(size >= 4 + 6 * arguments.len);
    return size;
}

/// The bytes of a header line: the type byte, the decimal digits and CRLF.
fn headerSize(value: u32) u64 {
    const digits = digitCount(value);
    assert(digits >= 1);
    assert(digits <= length_digits_max);
    return 1 + @as(u64, digits) + 2;
}

fn digitCount(value: u32) u32 {
    var rest = value;
    var digits: u32 = 1;
    while (rest >= 10) : (digits += 1) {
        assert(digits < length_digits_max);
        rest /= 10;
    }
    assert(rest < 10);
    return digits;
}

/// Writes a header line (`kind`, then `value` in decimal, then CRLF) at `position` and
/// returns the position after it. The caller has checked the room.
fn writeHeader(buffer: []u8, position: u32, kind: u8, value: u32) u32 {
    const digits = digitCount(value);
    assert(position + 1 + digits + 2 <= buffer.len);
    assert(kind == '*' or kind == '$');
    buffer[position] = kind;
    var rest = value;
    var index: u32 = digits;
    while (index > 0) {
        index -= 1;
        buffer[position + 1 + index] = '0' + @as(u8, @intCast(rest % 10));
        rest /= 10;
    }
    assert(rest == 0);
    buffer[position + 1 + digits] = '\r';
    buffer[position + 2 + digits] = '\n';
    return position + 3 + digits;
}

/// Decodes one reply from the front of `input` into `values`. Bytes after the reply are
/// left alone: they belong to the next one.
pub fn decode(input: []const u8, values: []Value) DecodeError!Reply {
    assert(values.len > 0);
    assert(values.len <= values_max);
    // The caller's buffer is at most a message long; this holds even if it isn't.
    const limit: u32 = @intCast(@min(input.len, message_size_max));
    const bytes = input[0..limit];

    // pending[d]: values still owed at nesting level d. promised: values written plus
    // values owed, never more than the table holds.
    var pending: [depth_max + 1]u32 = @splat(0);
    pending[0] = 1;
    var depth: u32 = 0;
    var promised: u32 = 1;
    var position: u32 = 0;
    var count: u32 = 0;
    while (count < values.len) {
        assert(count < promised);
        assert(promised <= values.len);
        const parsed = parseValue(bytes, position) catch |err| switch (err) {
            // A full buffer that still holds no whole reply never will.
            error.Incomplete => return if (input.len >= message_size_max)
                error.MessageTooLarge
            else
                error.Incomplete,
            else => |e| return e,
        };
        values[count] = parsed.value;
        count += 1;
        position = parsed.next;
        pending[depth] -= 1;
        // An aggregate, even an empty one, opens a level.
        const aggregate = parsed.value == .array or parsed.value == .map;
        if (aggregate and depth == depth_max) return error.NestingTooDeep;
        if (parsed.children > 0) {
            if (parsed.children > values.len - promised) return error.ValuesTooMany;
            promised += parsed.children;
            depth += 1;
            pending[depth] = parsed.children;
        }
        while (depth > 0 and pending[depth] == 0) depth -= 1;
        // The top level owes nothing and no aggregate is open: the reply is whole.
        if (depth == 0 and pending[0] == 0) {
            assert(count == promised);
            return .{ .consumed = position, .count = count };
        }
    }
    // promised never passes values.len, so the reply ends before the table does.
    unreachable;
}

const Parsed = struct {
    value: Value,
    /// The position after the value's own bytes (an aggregate's elements follow).
    next: u32,
    /// Values that follow as this one's elements.
    children: u32,
};

/// Reads one value's own bytes at `position`.
fn parseValue(bytes: []const u8, position: u32) DecodeError!Parsed {
    assert(bytes.len <= message_size_max);
    assert(position <= bytes.len);
    if (position == bytes.len) return error.Incomplete;
    const kind = bytes[position];
    switch (kind) {
        '+', '-', ':', '_', '$', '*', '%' => {},
        else => return error.TypeUnsupported,
    }
    const line = try readLine(bytes, position + 1);
    const text = bytes[line.start..line.end];
    const leaf = struct {
        fn of(value: Value, next: u32) Parsed {
            return .{ .value = value, .next = next, .children = 0 };
        }
    }.of;
    return switch (kind) {
        '+' => leaf(.{ .simple_string = text }, line.next),
        '-' => leaf(.{ .simple_error = text }, line.next),
        ':' => leaf(.{ .integer = try parseInteger(text) }, line.next),
        '_' => if (text.len == 0) leaf(.null, line.next) else error.LineInvalid,
        '$' => parseBulk(bytes, line.next, try parseLength(text, message_size_max)),
        '*' => blk: {
            const elements = try parseLength(text, values_max);
            break :blk .{ .value = .{ .array = elements }, .next = line.next, .children = elements };
        },
        '%' => blk: {
            const pairs = try parseLength(text, values_max / 2);
            break :blk .{ .value = .{ .map = pairs }, .next = line.next, .children = 2 * pairs };
        },
        else => unreachable,
    };
}

const Line = struct { start: u32, end: u32, next: u32 };

/// Finds the line that starts at `start`: its text runs to the first CR, which must be
/// followed by LF, and holds no LF of its own.
fn readLine(bytes: []const u8, start: u32) DecodeError!Line {
    assert(start >= 1);
    assert(start <= bytes.len);
    const window_end: u32 = @intCast(@min(bytes.len, @as(usize, start) + line_size_max + 1));
    const window = bytes[start..window_end];
    const cr = std.mem.findScalar(u8, window, '\r') orelse {
        if (window.len > line_size_max) return error.LineInvalid;
        if (std.mem.findScalar(u8, window, '\n') != null) return error.LineInvalid;
        return error.Incomplete;
    };
    // The window ends one byte past the longest line, and a full window with no CR in
    // its first line_size_max + 1 bytes was refused above.
    assert(cr <= line_size_max);
    const end: u32 = start + @as(u32, @intCast(cr));
    if (std.mem.findScalar(u8, bytes[start..end], '\n') != null) return error.LineInvalid;
    if (end + 1 == bytes.len) return error.Incomplete;
    if (bytes[end + 1] != '\n') return error.LineInvalid;
    assert(end + 2 <= bytes.len);
    return .{ .start = start, .end = end, .next = end + 2 };
}

/// A bulk string's body of `length` bytes at `start`, then CRLF.
fn parseBulk(bytes: []const u8, start: u32, length: u32) DecodeError!Parsed {
    assert(start <= bytes.len);
    assert(length <= message_size_max);
    const end = @as(u64, start) + length + 2;
    if (end > message_size_max) return error.MessageTooLarge;
    if (end > bytes.len) return error.Incomplete;
    const body_end = start + length;
    if (bytes[body_end] != '\r' or bytes[body_end + 1] != '\n') return error.LineInvalid;
    return .{ .value = .{ .bulk_string = bytes[start..body_end] }, .next = body_end + 2, .children = 0 };
}

/// A length or count: plain decimal digits, no sign, no leading zero, at most `max`.
fn parseLength(text: []const u8, max: u32) DecodeError!u32 {
    assert(max > 0);
    assert(max <= message_size_max);
    if (text.len == 0 or text.len > length_digits_max) return error.LengthInvalid;
    if (text.len > 1 and text[0] == '0') return error.LengthInvalid;
    var value: u64 = 0;
    for (text) |c| {
        if (c < '0' or c > '9') return error.LengthInvalid;
        value = value * 10 + (c - '0');
    }
    if (value > max) return error.LengthInvalid;
    return @intCast(value);
}

/// An integer as Valkey writes it: an optional '-', then decimal digits with no leading
/// zero; "-0" and values outside i64 are refused.
fn parseInteger(text: []const u8) DecodeError!i64 {
    assert(text.len <= line_size_max);
    const negative = text.len > 0 and text[0] == '-';
    const digits = text[@intFromBool(negative)..];
    if (digits.len == 0 or digits.len > integer_digits_max) return error.IntegerInvalid;
    if (digits[0] == '0' and (digits.len > 1 or negative)) return error.IntegerInvalid;
    var magnitude: u64 = 0;
    for (digits) |c| {
        if (c < '0' or c > '9') return error.IntegerInvalid;
        magnitude = magnitude * 10 + (c - '0');
    }
    const max_magnitude: u64 = @as(u64, std.math.maxInt(i64)) + @intFromBool(negative);
    if (magnitude > max_magnitude) return error.IntegerInvalid;
    assert(magnitude <= @as(u64, 1) << 63);
    if (negative) return @intCast(-@as(i65, magnitude));
    return @intCast(magnitude);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// `text` written `times` times over, at compile time.
fn repeat(comptime text: []const u8, comptime times: u32) [text.len * times]u8 {
    assert(text.len > 0);
    assert(times > 0);
    var out: [text.len * times]u8 = undefined;
    for (0..times) |index| @memcpy(out[index * text.len ..][0..text.len], text);
    return out;
}

fn decodeAll(input: []const u8, values: []Value) !Reply {
    const reply = try decode(input, values);
    try testing.expectEqual(@as(u32, @intCast(input.len)), reply.consumed);
    return reply;
}

test "resp3: encodes a command as an array of bulk strings" {
    var buffer: [64]u8 = undefined;
    const length = try encodeCommand(&buffer, &.{ "SET", "session:ab", "", "EX", "3600" });
    try testing.expectEqualStrings(
        "*5\r\n$3\r\nSET\r\n$10\r\nsession:ab\r\n$0\r\n\r\n$2\r\nEX\r\n$4\r\n3600\r\n",
        buffer[0..length],
    );
}

test "resp3: encode refuses bad argument counts and sizes" {
    var buffer: [64]u8 = undefined;
    try testing.expectError(error.ArgumentsCountInvalid, encodeCommand(&buffer, &.{}));
    const many: [constants.valkey_command_arguments_max + 1][]const u8 = @splat("A");
    try testing.expectError(error.ArgumentsCountInvalid, encodeCommand(&buffer, &many));
    const most: [constants.valkey_command_arguments_max][]const u8 = @splat("A");
    var wide: [128]u8 = undefined;
    const length = try encodeCommand(&wide, &most);
    try testing.expectEqual(@as(u32, 5 + 7 * constants.valkey_command_arguments_max), length);

    // "*1\r\n$4\r\nPING\r\n" is 14 bytes: 13 is one short, 14 fits exactly.
    try testing.expectError(error.BufferTooSmall, encodeCommand(buffer[0..13], &.{"PING"}));
    try testing.expectEqual(@as(u32, 14), try encodeCommand(buffer[0..14], &.{"PING"}));

    // SET and a value of L bytes (six digits) take 24 + L bytes.
    const big = try testing.allocator.alloc(u8, message_size_max + 1);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    const fits = big[0 .. message_size_max - 24];
    try testing.expectError(error.BufferTooSmall, encodeCommand(&buffer, &.{ "SET", fits }));
    const over = big[0 .. message_size_max - 23];
    try testing.expectError(error.CommandTooLarge, encodeCommand(&buffer, &.{ "SET", over }));
    try testing.expectError(error.CommandTooLarge, encodeCommand(&buffer, &.{big}));
}

test "resp3: decodes every type taken" {
    var values: [16]Value = undefined;
    const input = "%2\r\n+OK\r\n*3\r\n:-42\r\n_\r\n$5\r\nhe\r\nl\r\n-ERR no\r\n:0\r\n";
    const reply = try decodeAll(input, &values);
    try testing.expectEqual(@as(u32, 8), reply.count);
    try testing.expectEqual(@as(u32, 2), values[0].map);
    try testing.expectEqualStrings("OK", values[1].simple_string);
    try testing.expectEqual(@as(u32, 3), values[2].array);
    try testing.expectEqual(@as(i64, -42), values[3].integer);
    try testing.expect(values[4] == .null);
    try testing.expectEqualStrings("he\r\nl", values[5].bulk_string);
    try testing.expectEqualStrings("ERR no", values[6].simple_error);
    try testing.expectEqual(@as(i64, 0), values[7].integer);
}

test "resp3: decodes one reply and leaves the next" {
    var values: [4]Value = undefined;
    const reply = try decode("*0\r\n+PONG\r\n", &values);
    try testing.expectEqual(@as(u32, 4), reply.consumed);
    try testing.expectEqual(@as(u32, 1), reply.count);
    try testing.expectEqual(@as(u32, 0), values[0].array);
    const empty = try decode("%0\r\n$0\r\n\r\n", &values);
    try testing.expectEqual(@as(u32, 4), empty.consumed);
    try testing.expectEqual(@as(u32, 0), values[0].map);
}

test "resp3: every prefix of a reply is incomplete" {
    var values: [8]Value = undefined;
    const input = "*2\r\n$3\r\nabc\r\n%1\r\n:9223372036854775807\r\n:-9223372036854775808\r\n";
    const reply = try decodeAll(input, &values);
    try testing.expectEqual(@as(u32, 5), reply.count);
    try testing.expectEqual(std.math.maxInt(i64), values[3].integer);
    try testing.expectEqual(std.math.minInt(i64), values[4].integer);
    for (0..input.len) |cut| {
        try testing.expectError(error.Incomplete, decode(input[0..cut], &values));
    }
}

test "resp3: refuses types, lines and lengths outside the rules" {
    var values: [8]Value = undefined;
    const cases = [_]struct { input: []const u8, err: DecodeError }{
        .{ .input = "#t\r\n", .err = error.TypeUnsupported },
        .{ .input = ">1\r\n", .err = error.TypeUnsupported },
        .{ .input = "*1\r\n,1.5\r\n", .err = error.TypeUnsupported },
        .{ .input = "+O\nK\r\n", .err = error.LineInvalid },
        .{ .input = "+OK\rX", .err = error.LineInvalid },
        .{ .input = "+OK\n", .err = error.LineInvalid },
        .{ .input = "_x\r\n", .err = error.LineInvalid },
        .{ .input = "$2\r\nabc\r\n", .err = error.LineInvalid },
        .{ .input = "$-1\r\n", .err = error.LengthInvalid },
        .{ .input = "*-1\r\n", .err = error.LengthInvalid },
        .{ .input = "$01\r\na\r\n", .err = error.LengthInvalid },
        .{ .input = "$+1\r\na\r\n", .err = error.LengthInvalid },
        .{ .input = "$\r\n", .err = error.LengthInvalid },
        .{ .input = "*99999999999\r\n", .err = error.LengthInvalid },
        .{ .input = ":-0\r\n", .err = error.IntegerInvalid },
        .{ .input = ":01\r\n", .err = error.IntegerInvalid },
        .{ .input = ":+1\r\n", .err = error.IntegerInvalid },
        .{ .input = ":\r\n", .err = error.IntegerInvalid },
        .{ .input = ":-\r\n", .err = error.IntegerInvalid },
        .{ .input = ":1_0\r\n", .err = error.IntegerInvalid },
        .{ .input = ":9223372036854775808\r\n", .err = error.IntegerInvalid },
        .{ .input = ":-9223372036854775809\r\n", .err = error.IntegerInvalid },
        .{ .input = ":99999999999999999999\r\n", .err = error.IntegerInvalid },
    };
    for (cases) |case| {
        try testing.expectError(case.err, decode(case.input, &values));
    }
}

test "resp3: refuses a line over its limit without waiting for its end" {
    var values: [2]Value = undefined;
    var input: [line_size_max + 4]u8 = @splat('a');
    input[0] = '+';
    // A line of exactly line_size_max bytes is taken.
    input[line_size_max + 1] = '\r';
    input[line_size_max + 2] = '\n';
    const reply = try decode(input[0 .. line_size_max + 3], &values);
    try testing.expectEqual(@as(u32, line_size_max), @as(u32, @intCast(values[0].simple_string.len)));
    try testing.expectEqual(@as(u32, line_size_max + 3), reply.consumed);
    // One byte more, with no CR yet, is refused at once.
    input[line_size_max + 1] = 'a';
    try testing.expectError(error.LineInvalid, decode(input[0 .. line_size_max + 2], &values));
    try testing.expectError(error.Incomplete, decode(input[0 .. line_size_max + 1], &values));
}

test "resp3: refuses nesting past the depth limit" {
    var values: [16]Value = undefined;
    const deepest = comptime repeat("*1\r\n", depth_max) ++ ":1\r\n".*;
    const reply = try decodeAll(&deepest, &values);
    try testing.expectEqual(@as(u32, depth_max + 1), reply.count);
    const deeper = comptime repeat("*1\r\n", depth_max + 1) ++ ":1\r\n".*;
    try testing.expectError(error.NestingTooDeep, decode(&deeper, &values));
    // An empty array or map past the limit is still a level too deep.
    const empty_array = comptime repeat("*1\r\n", depth_max) ++ "*0\r\n".*;
    try testing.expectError(error.NestingTooDeep, decode(&empty_array, &values));
    const empty_map = comptime repeat("%1\r\n_\r\n", depth_max) ++ "%0\r\n".*;
    try testing.expectError(error.NestingTooDeep, decode(&empty_map, &values));
    // Past the depth limit and over the table at once: the depth check comes first.
    const both = comptime repeat("*1\r\n", depth_max) ++ "*12\r\n".*;
    try testing.expectError(error.NestingTooDeep, decode(&both, values[0 .. depth_max + 1]));
    // Maps nested through their keys, each key's value following it.
    const maps = comptime repeat("%1\r\n", depth_max - 1) ++ "*2\r\n_\r\n_\r\n" ++ repeat("_\r\n", depth_max - 1);
    _ = try decodeAll(maps, &values);
}

test "resp3: refuses more values than the table holds, as soon as they are promised" {
    var values: [4]Value = undefined;
    _ = try decodeAll("*3\r\n_\r\n_\r\n_\r\n", &values);
    // Refused at the header, before the elements arrive.
    try testing.expectError(error.ValuesTooMany, decode("*4\r\n", &values));
    try testing.expectError(error.ValuesTooMany, decode("%2\r\n", &values));
    try testing.expectError(error.ValuesTooMany, decode("*2\r\n_\r\n*2\r\n", &values));
    // Values owed count, not only values written.
    try testing.expectError(error.ValuesTooMany, decode("*3\r\n*1\r\n", &values));
    _ = try decodeAll("%1\r\n_\r\n*1\r\n_\r\n", &values);
    try testing.expectError(error.LengthInvalid, decode("%513\r\n", &values));
    var most: [values_max]Value = undefined;
    try testing.expectError(error.ValuesTooMany, decode("%512\r\n", &most));
    try testing.expectError(error.Incomplete, decode("%511\r\n", &most));
}

test "resp3: a bulk string past the message limit is refused before it arrives" {
    var values: [2]Value = undefined;
    // A header of 9 bytes, the body, and CRLF: 524277 bytes of body fill the message.
    comptime assert(message_size_max == 524288);
    try testing.expectError(error.MessageTooLarge, decode("$524278\r\n", &values));
    try testing.expectError(error.Incomplete, decode("$524277\r\n", &values));
    try testing.expectError(error.LengthInvalid, decode("$524289\r\n", &values));
}

test "resp3: a full buffer with no whole reply is too large" {
    var values: [4]Value = undefined;
    const input = try testing.allocator.alloc(u8, message_size_max);
    defer testing.allocator.free(input);
    // One whole bulk string, then a second header still waiting for its CRLF.
    @memset(input, '9');
    const head = "*2\r\n$524271\r\n";
    @memcpy(input[0..head.len], head);
    @memcpy(input[head.len + 524271 ..][0..3], "\r\n$");
    comptime assert(head.len + 524271 + 3 == message_size_max - 1);
    try testing.expectError(error.MessageTooLarge, decode(input, &values));
    try testing.expectError(error.Incomplete, decode(input[0 .. message_size_max - 1], &values));
}

test "resp3: an encoded command decodes back to its arguments" {
    var buffer: [128]u8 = undefined;
    const arguments = [_][]const u8{ "RPUSH", "queue:esi", "a\r\nb", "", "0" };
    const length = try encodeCommand(&buffer, &arguments);
    var values: [8]Value = undefined;
    const reply = try decodeAll(buffer[0..length], &values);
    try testing.expectEqual(@as(u32, arguments.len + 1), reply.count);
    try testing.expectEqual(@as(u32, arguments.len), values[0].array);
    for (arguments, values[1..reply.count]) |argument, value| {
        try testing.expectEqualStrings(argument, value.bulk_string);
    }
}
