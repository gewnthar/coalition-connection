//! Formats into a fixed buffer with a compile-time proof that the longest output fits.
//!
//! `print` works out, from the format and the argument types alone, the most bytes the
//! output can take, and fails to compile when the buffer is shorter. So its one
//! `catch unreachable` is proven for every value. It takes `{d}` (with an optional width,
//! as in `{d:0>2}`) on integers, `{e}` on floats, `{c}` on a u8 and `{s}` on arrays or
//! pointers to arrays, whose length the type carries. A slice has no such bound: write it
//! with `try`, and handle the named error.

const std = @import("std");
const assert = std.debug.assert;

/// The most bytes `{e}` writes for an f64: a sign, 17 significant digits, a point and "e-308",
/// as in "-2.2250738585072014e-308".
pub const float64_scientific_max: u32 = 24;
/// The most bytes `{e}` writes for an f32: a sign, 9 significant digits, a point and "e-45".
pub const float32_scientific_max: u32 = 15;

/// Formats `args` into `buffer`, a pointer to an array, and returns the bytes written.
pub fn print(buffer: anytype, comptime format: []const u8, args: anytype) []u8 {
    const length = comptime arrayLength(@TypeOf(buffer));
    const most = comptime longest(format, @TypeOf(args));
    if (most > length) @compileError(std.fmt.comptimePrint("fits: \"{s}\" can write {d} bytes, more than the buffer's {d}", .{ format, most, length }));
    comptime assert(most <= length);
    const written = std.fmt.bufPrint(buffer, format, args) catch unreachable;
    assert(written.len <= most);
    assert(@intFromPtr(written.ptr) == @intFromPtr(buffer));
    return written;
}

/// Writes `value` as exactly as many decimal digits as `out`, a pointer to an array, holds,
/// with leading zeros. Nothing can fail: `value` must have no more digits than that.
pub fn digits(out: anytype, value: u64) void {
    const length = comptime arrayLength(@TypeOf(out));
    comptime assert(length > 0 and length <= 19);
    assert(value < std.math.pow(u64, 10, length));
    var left = value;
    var index: u32 = length;
    while (index > 0) {
        index -= 1;
        out[index] = '0' + @as(u8, @intCast(left % 10));
        left /= 10;
    }
    assert(left == 0);
}

/// The most bytes `{d}` writes for a value of the integer type `T`.
pub fn decimalMax(comptime T: type) u32 {
    return comptime blk: {
        assert(@typeInfo(T) == .int);
        const high = std.fmt.comptimePrint("{d}", .{std.math.maxInt(T)}).len;
        const low = std.fmt.comptimePrint("{d}", .{std.math.minInt(T)}).len;
        assert(high > 0 and low > 0);
        break :blk @max(high, low);
    };
}

/// The most bytes `format` can write with arguments of the tuple type `Args`.
pub fn longest(comptime format: []const u8, comptime Args: type) u32 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        assert(format.len > 0);
        const info = @typeInfo(Args).@"struct";
        const types = info.field_types;
        var total: u32 = 0;
        var argument: u32 = 0;
        var index: u32 = 0;
        while (index < format.len) {
            const byte = format[index];
            if ((byte == '{' or byte == '}') and index + 1 < format.len and format[index + 1] == byte) {
                total += 1;
                index += 2;
                continue;
            }
            if (byte == '}') @compileError("fits: a lone } in the format");
            if (byte != '{') {
                total += 1;
                index += 1;
                continue;
            }
            const close = std.mem.findScalarPos(u8, format, index, '}') orelse @compileError("fits: an open {");
            if (argument >= types.len) @compileError("fits: more placeholders than arguments");
            total += if (types[argument] == comptime_int)
                std.fmt.comptimePrint("{" ++ format[index + 1 .. close] ++ "}", .{
                    info.field_attrs[argument].defaultValue(comptime_int).?,
                }).len
            else
                placeholderMax(format[index + 1 .. close], types[argument]);
            argument += 1;
            index = close + 1;
        }
        if (argument != types.len) @compileError("fits: more arguments than placeholders");
        assert(index == format.len);
        break :blk total;
    };
}

/// The most bytes one placeholder, the text between its braces, writes for a `T`.
fn placeholderMax(comptime spec: []const u8, comptime T: type) u32 {
    return comptime blk: {
        assert(spec.len > 0);
        const colon = std.mem.findScalar(u8, spec, ':');
        const kind = if (colon) |at| spec[0..at] else spec;
        const width: u32 = if (colon) |at| widthOf(spec[at + 1 ..]) else 0;
        const most: u32 = if (std.mem.eql(u8, kind, "d"))
            decimalMax(T)
        else if (std.mem.eql(u8, kind, "c") and T == u8)
            1
        else if (std.mem.eql(u8, kind, "s"))
            arrayLength(T)
        else if (std.mem.eql(u8, kind, "e") and T == f64)
            float64_scientific_max
        else if (std.mem.eql(u8, kind, "e") and T == f32)
            float32_scientific_max
        else
            @compileError("fits: no bound for {" ++ spec ++ "} on " ++ @typeName(T));
        assert(most > 0 or kind[0] == 's');
        break :blk @max(most, width);
    };
}

/// The width of options such as "0>2" or ">12": the digits at their end.
fn widthOf(comptime options: []const u8) u32 {
    return comptime blk: {
        assert(options.len > 0);
        var first: u32 = options.len;
        while (first > 0 and std.ascii.isDigit(options[first - 1])) first -= 1;
        if (first == options.len) @compileError("fits: options without a width: " ++ options);
        if (first > 2) @compileError("fits: only a fill, an alignment and a width: " ++ options);
        const width = std.fmt.parseInt(u32, options[first..], 10) catch @compileError("fits: width " ++ options);
        assert(width > 0);
        break :blk width;
    };
}

/// The length of an array type, or of the array a pointer type points to.
fn arrayLength(comptime T: type) u32 {
    return comptime blk: {
        const Array = switch (@typeInfo(T)) {
            .array => T,
            .pointer => |pointer| if (pointer.size == .one) pointer.child else
                @compileError("fits: a slice has no length bound: " ++ @typeName(T)),
            else => @compileError("fits: not an array: " ++ @typeName(T)),
        };
        if (@typeInfo(Array) != .array) @compileError("fits: not an array: " ++ @typeName(T));
        const array = @typeInfo(Array).array;
        assert(array.child == u8);
        assert(array.len <= std.math.maxInt(u32));
        break :blk array.len;
    };
}

test "decimalMax covers both ends of each type" {
    try std.testing.expectEqual(@as(u32, 3), decimalMax(u8));
    try std.testing.expectEqual(@as(u32, 4), decimalMax(i8));
    try std.testing.expectEqual(@as(u32, 10), decimalMax(u32));
    try std.testing.expectEqual(@as(u32, 20), decimalMax(i64));
    try std.testing.expectEqual(@as(u32, 20), decimalMax(u64));
    try std.testing.expectEqual(@as(u32, 1), decimalMax(u1));
}

test "longest counts literals, widths, arrays and escaped braces" {
    try std.testing.expectEqual(@as(u32, 20), longest("{d}", struct { i64 }));
    try std.testing.expectEqual(@as(u32, 5), longest("{d:0>2}:{d:0>2}", struct { u6, u1 }));
    try std.testing.expectEqual(@as(u32, 13), longest("{d:>12}{c}", struct { u8, u8 }));
    try std.testing.expectEqual(@as(u32, 7), longest("{{{s}}}", struct { *const [5:0]u8 }));
    try std.testing.expectEqual(@as(u32, 24), longest("{e}", struct { f64 }));
    try std.testing.expectEqual(@as(u32, 4), longest("{d}", @TypeOf(.{1234})));
}

test "the longest value of each type fits exactly" {
    var number: [20]u8 = undefined;
    try std.testing.expectEqualStrings("-9223372036854775808", print(&number, "{d}", .{@as(i64, std.math.minInt(i64))}));
    try std.testing.expectEqualStrings("18446744073709551615", print(&number, "{d}", .{@as(u64, std.math.maxInt(u64))}));
    var time: [5]u8 = undefined;
    try std.testing.expectEqualStrings("07:01", print(&time, "{d:0>2}:{d:0>2}", .{ @as(u6, 7), @as(u1, 1) }));
    var floats: [float64_scientific_max]u8 = undefined;
    const lowest: f64 = -std.math.floatMin(f64);
    try std.testing.expectEqual(@as(usize, float64_scientific_max), print(&floats, "{e}", .{lowest}).len);
    var small: [float32_scientific_max]u8 = undefined;
    const singles = [_]f32{ -std.math.floatMin(f32), -std.math.floatTrueMin(f32), -std.math.floatMax(f32), -0.1, -1.0 / 3.0 };
    for (singles) |single| try std.testing.expect(print(&small, "{e}", .{single}).len <= float32_scientific_max);
}

test "digits pads with zeros and fills the array" {
    var four: [4]u8 = undefined;
    digits(&four, 7);
    try std.testing.expectEqualStrings("0007", &four);
    digits(&four, 9999);
    try std.testing.expectEqualStrings("9999", &four);
    var nineteen: [19]u8 = undefined;
    digits(&nineteen, 9_999_999_999_999_999_999);
    try std.testing.expectEqualStrings("9999999999999999999", &nineteen);
}

test "print returns the buffer's start" {
    var text: [47]u8 = undefined;
    const written = print(&text, "Showing {d} to {d} of {d}.", .{ @as(u32, 1), @as(u32, 20), @as(u32, 300) });
    try std.testing.expectEqualStrings("Showing 1 to 20 of 300.", written);
    try std.testing.expectEqual(@as(u32, 47), longest("Showing {d} to {d} of {d}.", struct { u32, u32, u32 }));
}
