//! A bounded JSON reader for the few objects the login reads: a token's header and claims.
//!
//! It reads one value at a time from a complete text, never allocates, and never recurses:
//! a value the caller doesn't want is skipped by a loop that keeps its own stack of at most
//! `depth_max` open containers. The caller walks an object member by member and reads each
//! value as the type it expects; anything else (a wrong type, bad syntax, an unpaired
//! surrogate, a container nested too deep, text after the value) is `error.Syntax`.
//!
//! Strings come back unescaped into the caller's buffer, along with their full length, so a
//! string longer than the buffer is seen as such rather than cut short silently. The caller
//! checks the whole text is UTF-8 first; escapes then can only add valid UTF-8.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

pub const Error = error{Syntax};

/// Containers open at once while skipping a value.
pub const depth_max: u32 = 16;

comptime {
    // Each open container takes one bit of the skip stack.
    assert(depth_max <= 32);
    assert(depth_max > 1);
}

pub const Reader = struct {
    text: []const u8,
    at: u32,

    pub fn init(text: []const u8) Reader {
        assert(text.len < std.math.maxInt(u32));
        const reader: Reader = .{ .text = text, .at = 0 };
        assert(reader.peek() == if (text.len == 0) null else text[0]);
        return reader;
    }

    fn skipSpace(reader: *Reader) void {
        assert(reader.at <= reader.text.len);
        while (reader.at < reader.text.len) : (reader.at += 1) {
            switch (reader.text[reader.at]) {
                ' ', '\t', '\n', '\r' => {},
                else => break,
            }
        }
        assert(reader.at <= reader.text.len);
    }

    fn peek(reader: *const Reader) ?u8 {
        assert(reader.at <= reader.text.len);
        // `at` is a u32, so the text must fit one.
        assert(reader.text.len < std.math.maxInt(u32));
        if (reader.at == reader.text.len) return null;
        return reader.text[reader.at];
    }

    /// Takes `byte` if it comes next.
    fn take(reader: *Reader, byte: u8) bool {
        assert(reader.at <= reader.text.len);
        if (reader.peek() != byte) return false;
        reader.at += 1;
        assert(reader.at <= reader.text.len);
        return true;
    }

    fn expect(reader: *Reader, byte: u8) Error!void {
        assert(reader.at <= reader.text.len);
        if (!reader.take(byte)) return error.Syntax;
        assert(reader.at > 0);
    }

    /// The next byte, which must exist.
    fn next(reader: *Reader) Error!u8 {
        assert(reader.at <= reader.text.len);
        const byte = reader.peek() orelse return error.Syntax;
        reader.at += 1;
        assert(reader.at <= reader.text.len);
        return byte;
    }

    /// Starts an object; call `member` until it returns null.
    pub fn objectBegin(reader: *Reader) Error!void {
        assert(reader.at <= reader.text.len);
        reader.skipSpace();
        try reader.expect('{');
        assert(reader.at >= 1);
    }

    /// The next member's name, unescaped into `name` (its full length is returned, which
    /// may be more than `name` holds), with the colon after it taken; null at the object's
    /// end. `first` is true for the first call on an object.
    pub fn member(reader: *Reader, first: bool, name: []u8) Error!?u32 {
        assert(reader.at > 0);
        assert(name.len > 0);
        reader.skipSpace();
        if (reader.take('}')) return null;
        if (!first) {
            try reader.expect(',');
            reader.skipSpace();
        }
        const len = try reader.string(name);
        reader.skipSpace();
        try reader.expect(':');
        return len;
    }

    /// Starts an array; call `element` until it returns false, reading one value after each
    /// true.
    pub fn arrayBegin(reader: *Reader) Error!void {
        assert(reader.at <= reader.text.len);
        reader.skipSpace();
        try reader.expect('[');
        assert(reader.at >= 1);
    }

    /// Whether another element follows; false at the array's end.
    pub fn element(reader: *Reader, first: bool) Error!bool {
        assert(reader.at > 0);
        reader.skipSpace();
        if (reader.take(']')) return false;
        if (!first) try reader.expect(',');
        assert(reader.at <= reader.text.len);
        return true;
    }

    /// Whether the next value is a string (without taking anything but space).
    pub fn atString(reader: *Reader) bool {
        assert(reader.at > 0);
        reader.skipSpace();
        assert(reader.at <= reader.text.len);
        return reader.peek() == '"';
    }

    /// Whether the next value is an array (without taking anything but space).
    pub fn atArray(reader: *Reader) bool {
        assert(reader.at > 0);
        reader.skipSpace();
        assert(reader.at <= reader.text.len);
        return reader.peek() == '[';
    }

    /// Checks nothing but space follows the top-level value.
    pub fn end(reader: *Reader) Error!void {
        assert(reader.at > 0);
        reader.skipSpace();
        if (reader.at != reader.text.len) return error.Syntax;
        assert(reader.peek() == null);
    }

    /// Reads a string, unescaped into `out` as far as it fits; returns its full length.
    pub fn string(reader: *Reader, out: []u8) Error!u32 {
        assert(out.len > 0);
        reader.skipSpace();
        try reader.expect('"');
        const start = reader.at;
        var len: u32 = 0;
        while (reader.at < reader.text.len) {
            assert(reader.at >= start);
            const byte = try reader.next();
            if (byte == '"') return len;
            if (byte < 0x20) return error.Syntax;
            if (byte != '\\') {
                put(out, &len, byte);
                continue;
            }
            const escape = try reader.next();
            const plain: u8 = switch (escape) {
                '"', '\\', '/' => escape,
                'b' => 0x08,
                'f' => 0x0c,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'u' => 0,
                else => return error.Syntax,
            };
            if (escape != 'u') {
                put(out, &len, plain);
                continue;
            }
            var utf8: [4]u8 = undefined;
            const code_point = try reader.unicodeEscape();
            const utf8_len = std.unicode.utf8Encode(code_point, &utf8) catch return error.Syntax;
            for (utf8[0..utf8_len]) |utf8_byte| put(out, &len, utf8_byte);
        }
        return error.Syntax;
    }

    fn put(out: []u8, len: *u32, byte: u8) void {
        assert(len.* < std.math.maxInt(u32));
        if (len.* < out.len) out[len.*] = byte;
        len.* += 1;
        assert(out.len > 0);
    }

    /// The code point after `\u`: four hex digits, or a surrogate pair as two escapes.
    fn unicodeEscape(reader: *Reader) Error!u21 {
        assert(reader.at >= 2);
        const high = try reader.hex4();
        if (high >= 0xdc00 and high <= 0xdfff) return error.Syntax;
        if (high < 0xd800 or high > 0xdbff) return high;
        try reader.expect('\\');
        try reader.expect('u');
        const low = try reader.hex4();
        if (low < 0xdc00 or low > 0xdfff) return error.Syntax;
        const code_point: u21 = 0x10000 + ((@as(u21, high) - 0xd800) << 10) + (low - 0xdc00);
        assert(code_point >= 0x10000);
        assert(code_point <= 0x10ffff);
        return code_point;
    }

    fn hex4(reader: *Reader) Error!u16 {
        // Called right after a `\u`.
        assert(reader.at >= 2);
        assert(reader.text[reader.at - 1] == 'u');
        if (reader.text.len - reader.at < 4) return error.Syntax;
        const hex = reader.text[reader.at..][0..4];
        var value: u16 = 0;
        for (hex) |digit| {
            const nibble = std.fmt.charToDigit(digit, 16) catch return error.Syntax;
            value = (value << 4) | nibble;
        }
        reader.at += 4;
        return value;
    }

    /// Reads an integer: no fraction, no exponent, no leading zero, within i64.
    pub fn integer(reader: *Reader) Error!i64 {
        reader.skipSpace();
        const negative = reader.take('-');
        const start = reader.at;
        var value: i64 = 0;
        while (reader.peek()) |byte| {
            if (byte < '0' or byte > '9') break;
            if (reader.at > start and reader.text[start] == '0') return error.Syntax;
            const digit: i64 = byte - '0';
            const scaled = std.math.mul(i64, value, 10) catch return error.Syntax;
            value = (if (negative) std.math.sub(i64, scaled, digit) else std.math.add(i64, scaled, digit)) catch
                return error.Syntax;
            reader.at += 1;
        }
        if (reader.at == start) return error.Syntax;
        if (reader.peek()) |byte| switch (byte) {
            '.', 'e', 'E' => return error.Syntax,
            else => {},
        };
        assert(reader.at > start);
        assert(negative == (value < 0) or value == 0);
        return value;
    }

    /// Reads a number in JSON's grammar as a finite f64: fractions and exponents allowed.
    pub fn float(reader: *Reader) Error!f64 {
        reader.skipSpace();
        const start = reader.at;
        try reader.number();
        assert(reader.at > start);
        assert(reader.at <= reader.text.len);
        const value = std.fmt.parseFloat(f64, reader.text[start..reader.at]) catch return error.Syntax;
        // A number past f64's range parses as an infinity: refused, so callers get a value.
        if (!std.math.isFinite(value)) return error.Syntax;
        return value;
    }

    /// Whether the next value is an object (without taking anything but space).
    pub fn atObject(reader: *Reader) bool {
        assert(reader.at > 0);
        reader.skipSpace();
        assert(reader.at <= reader.text.len);
        return reader.peek() == '{';
    }

    /// Takes `true` or `false`.
    pub fn boolean(reader: *Reader) Error!bool {
        assert(reader.at <= reader.text.len);
        reader.skipSpace();
        const rest = reader.text[reader.at..];
        const result = if (std.mem.startsWith(u8, rest, "true")) true else if (std.mem.startsWith(u8, rest, "false")) false else return error.Syntax;
        reader.at += if (result) 4 else 5;
        assert(reader.at <= reader.text.len);
        return result;
    }

    /// Skips one value of any type, checking its syntax, with containers nested at most
    /// `depth_max` deep.
    pub fn skip(reader: *Reader) Error!void {
        assert(reader.at <= reader.text.len);
        // Bit i is set when the container at depth i is an object.
        var objects: u32 = 0;
        var depth: u32 = 0;
        // Every pass takes at least one byte.
        const passes_max = reader.text.len - reader.at + 1;
        const start = reader.at;
        var passes: u32 = 0;
        while (passes < passes_max) : (passes += 1) {
            reader.skipSpace();
            const byte = reader.peek() orelse return error.Syntax;
            if (byte == '{' or byte == '[') {
                if (depth == depth_max) return error.Syntax;
                reader.at += 1;
                const bit = @as(u32, 1) << @intCast(depth);
                objects = if (byte == '{') objects | bit else objects & ~bit;
                depth += 1;
                reader.skipSpace();
                if (!reader.take(if (byte == '{') '}' else ']')) {
                    if (byte == '{') try reader.memberName();
                    continue;
                }
                depth -= 1;
            } else {
                try reader.scalar();
            }
            if (try reader.closeContainers(objects, &depth)) {
                assert(reader.at > start);
                return;
            }
        }
        return error.Syntax;
    }

    /// After a value inside `skip`: closes every container that ends here; true once the
    /// skipped value is whole, false when another element or member follows.
    fn closeContainers(reader: *Reader, objects: u32, depth: *u32) Error!bool {
        assert(depth.* <= depth_max);
        while (depth.* > 0) {
            const in_object = ((objects >> @intCast(depth.* - 1)) & 1) == 1;
            reader.skipSpace();
            if (reader.take(',')) {
                if (in_object) try reader.memberName();
                return false;
            }
            try reader.expect(if (in_object) '}' else ']');
            depth.* -= 1;
        }
        assert(depth.* == 0);
        return true;
    }

    /// A member's name and its colon, the name discarded.
    fn memberName(reader: *Reader) Error!void {
        assert(reader.at > 0);
        var discard: [1]u8 = undefined;
        _ = try reader.string(&discard);
        reader.skipSpace();
        try reader.expect(':');
        // Two quotes and the colon at least.
        assert(reader.at >= 3);
    }

    /// Skips a string, number, true, false or null.
    fn scalar(reader: *Reader) Error!void {
        const byte = reader.peek() orelse return error.Syntax;
        const start = reader.at;
        switch (byte) {
            '"' => {
                var discard: [1]u8 = undefined;
                _ = try reader.string(&discard);
            },
            't' => try reader.literal("true"),
            'f' => try reader.literal("false"),
            'n' => try reader.literal("null"),
            '-', '0'...'9' => try reader.number(),
            else => return error.Syntax,
        }
        assert(reader.at > start);
        assert(reader.at <= reader.text.len);
    }

    fn literal(reader: *Reader, word: []const u8) Error!void {
        // `scalar` saw the word's first byte.
        assert(reader.at < reader.text.len);
        if (!std.mem.startsWith(u8, reader.text[reader.at..], word)) return error.Syntax;
        reader.at += @intCast(word.len);
        assert(reader.at <= reader.text.len);
    }

    /// Skips a number in JSON's grammar: -? (0 | [1-9][0-9]*) (. [0-9]+)? ([eE] [+-]? [0-9]+)?
    fn number(reader: *Reader) Error!void {
        const start = reader.at;
        _ = reader.take('-');
        if (!reader.take('0')) {
            if (reader.digits() == 0) return error.Syntax;
        }
        if (reader.take('.')) {
            if (reader.digits() == 0) return error.Syntax;
        }
        if (reader.take('e') or reader.take('E')) {
            if (!reader.take('+')) _ = reader.take('-');
            if (reader.digits() == 0) return error.Syntax;
        }
        assert(reader.at > start);
        assert(reader.at <= reader.text.len);
    }

    /// Takes a run of digits; returns how many.
    fn digits(reader: *Reader) u32 {
        const start = reader.at;
        while (reader.peek()) |byte| {
            if (byte < '0' or byte > '9') break;
            reader.at += 1;
        }
        assert(reader.at >= start);
        assert(reader.at <= reader.text.len);
        return reader.at - start;
    }
};

/// `text` written `count` times, for tests.
fn repeat(comptime text: []const u8, comptime count: usize) *const [text.len * count]u8 {
    const result = comptime written: {
        @setEvalBranchQuota(4 * count + 1000);
        var out: [text.len * count]u8 = undefined;
        for (0..count) |index| @memcpy(out[index * text.len ..][0..text.len], text);
        break :written out;
    };
    return &result;
}

fn expectSkips(text: []const u8, rest: []const u8) !void {
    var reader = Reader.init(text);
    try reader.skip();
    try testing.expectEqualStrings(rest, text[reader.at..]);
}

fn expectSkipRefused(text: []const u8) !void {
    var reader = Reader.init(text);
    try testing.expectError(error.Syntax, reader.skip());
}

test "json: skip takes exactly one value of each type" {
    try expectSkips("\"a\\\"b\" ,1", " ,1");
    try expectSkips("-0.5e+10]", "]");
    try expectSkips("0,", ",");
    try expectSkips("true}", "}");
    try expectSkips("false", "");
    try expectSkips("null ", " ");
    try expectSkips("[]x", "x");
    try expectSkips("{}x", "x");
    try expectSkips("[1, [2, {\"a\": [null, {}]}], \"]\"] ,", " ,");
    try expectSkips("{\"a\":{\"b\":{\"c\":[1,2]}},\"d\":\"}\"}x", "x");
}

test "json: skip refuses bad syntax" {
    const refused = [_][]const u8{
        "",           "[",         "[1,]", "[1 2]",    "{\"a\"}", "{\"a\":}",
        "{\"a\":1,}", "{1:2}",     "[01]", "1.",       "1e",      "-",
        ".5",         "tru",       "nul",  "\"abc",    "\"\\x\"", "\"\\u12\"",
        "]",          "{\"a\":1]", "[}",   "\"\x01\"", "+1",      "{,}",
    };
    for (refused) |text| try expectSkipRefused(text);
}

test "json: skip stops at depth_max" {
    const deepest = repeat("[", depth_max) ++ repeat("]", depth_max);
    try expectSkips(deepest, "");
    try expectSkipRefused(repeat("[", (depth_max + 1)) ++ repeat("]", (depth_max + 1)));
    try expectSkipRefused(repeat("{\"a\":", depth_max) ++ "[]" ++ repeat("}", depth_max));
    try expectSkips(repeat("{\"a\":", (depth_max - 1)) ++ "[]" ++ repeat("}", (depth_max - 1)), "");
}

test "json: string unescapes and reports its full length" {
    var out: [16]u8 = undefined;
    var reader = Reader.init("\"a\\n\\u00e9\\ud83d\\ude80\\/\"");
    const len = try reader.string(&out);
    try testing.expectEqualStrings("a\n\xc3\xa9\xf0\x9f\x9a\x80/", out[0..len]);

    var small: [2]u8 = undefined;
    reader = Reader.init("\"abcdef\"");
    try testing.expectEqual(@as(u32, 6), try reader.string(&small));
    try testing.expectEqualStrings("ab", &small);
    try reader.end();
}

test "json: string refuses unpaired surrogates" {
    var out: [8]u8 = undefined;
    const refused = [_][]const u8{
        "\"\\ud83d\"", "\"\\ude80\"", "\"\\ud83d\\u0041\"", "\"\\ud83dx\"", "\"\\ud83d\\ud83d\"",
    };
    for (refused) |text| {
        var reader = Reader.init(text);
        try testing.expectError(error.Syntax, reader.string(&out));
    }
}

test "json: integer takes only whole numbers within i64" {
    const cases = [_]struct { text: []const u8, value: i64 }{
        .{ .text = "0", .value = 0 },
        .{ .text = " 1765000000", .value = 1765000000 },
        .{ .text = "-42", .value = -42 },
        .{ .text = "9223372036854775807", .value = std.math.maxInt(i64) },
        .{ .text = "-9223372036854775808", .value = std.math.minInt(i64) },
    };
    for (cases) |case| {
        var reader = Reader.init(case.text);
        try testing.expectEqual(case.value, try reader.integer());
        try reader.end();
    }
    const refused = [_][]const u8{ "9223372036854775808", "1.5", "1e9", "01", "-", "", "\"1\"", "-01" };
    for (refused) |text| {
        var reader = Reader.init(text);
        try testing.expectError(error.Syntax, reader.integer());
    }
}

test "json: members and elements walk an object" {
    var reader = Reader.init(" { \"a\" : [ \"x\" , \"y\" ] , \"b\":{\"c\":1} } ");
    var name: [4]u8 = undefined;
    try reader.objectBegin();
    try testing.expectEqual(@as(?u32, 1), try reader.member(true, &name));
    try testing.expect(reader.atArray());
    try reader.arrayBegin();
    var count: u32 = 0;
    while (try reader.element(count == 0)) : (count += 1) {
        var value: [1]u8 = undefined;
        try testing.expectEqual(@as(u32, 1), try reader.string(&value));
    }
    try testing.expectEqual(@as(u32, 2), count);
    try testing.expectEqual(@as(?u32, 1), try reader.member(false, &name));
    try testing.expectEqual(@as(u8, 'b'), name[0]);
    try reader.skip();
    try testing.expectEqual(@as(?u32, null), try reader.member(false, &name));
    try reader.end();
}

test "json: a trailing comma in an object or array is refused" {
    var name: [4]u8 = undefined;
    var reader = Reader.init("{\"a\":1,}");
    try reader.objectBegin();
    _ = try reader.member(true, &name);
    _ = try reader.integer();
    try testing.expectError(error.Syntax, reader.member(false, &name));

    reader = Reader.init("[\"a\",]");
    try reader.arrayBegin();
    try testing.expect(try reader.element(true));
    var value: [1]u8 = undefined;
    _ = try reader.string(&value);
    try testing.expect(try reader.element(false));
    try testing.expectError(error.Syntax, reader.string(&value));
}

test "json: float takes any JSON number and refuses the rest" {
    const cases = [_]struct { text: []const u8, value: f64 }{
        .{ .text = "0", .value = 0 },
        .{ .text = " -1.5", .value = -1.5 },
        .{ .text = "2.5e2", .value = 250 },
        .{ .text = "0.858", .value = 0.858 },
        .{ .text = "1E-2", .value = 0.01 },
    };
    for (cases) |case| {
        var reader = Reader.init(case.text);
        try testing.expectEqual(case.value, try reader.float());
        try reader.end();
    }
    const refused = [_][]const u8{ "", "-", "1.", ".5", "1e", "\"1\"", "1e999", "-1e999", "nan" };
    for (refused) |text| {
        var reader = Reader.init(text);
        try testing.expectError(error.Syntax, reader.float());
    }
}

test "json: atObject sees an object next and nothing else" {
    var reader = Reader.init("[ {}, 1]");
    try reader.arrayBegin();
    try testing.expect(try reader.element(true));
    try testing.expect(reader.atObject());
    try reader.skip();
    try testing.expect(try reader.element(false));
    try testing.expect(!reader.atObject());
}
