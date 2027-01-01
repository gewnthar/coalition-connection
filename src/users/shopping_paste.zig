//! A pasted shopping list (roadmap core 94): a thing's name and an amount on each line, as
//! EVE's Multibuy and its inventory window copy them.
//!
//! Lines:
//!   A line with a tab is the inventory's or Multibuy's copy: the name is the first field
//!   and the amount the second, with an empty amount read as one (the inventory leaves a
//!   single item's amount empty). A line without a tab is typed: "Tritanium 100",
//!   "Tritanium x100", "Tritanium x 100", "100 Tritanium", "100x Tritanium", or a name
//!   alone for one. An amount may group its thousands with commas, dots, spaces or
//!   apostrophes, as the game does in each language, but every group after the first is
//!   three digits, so "1.5" is never read as fifteen. Empty lines are skipped.
//!
//!   A line whose amount can't be read, or whose name is empty or too long, is kept as
//!   unreadable, so the page shows it back; nothing is dropped silently. Which names
//!   the static data knows is for Postgres to say (src/users/shopping.zig).
//!
//! Inputs:
//!   The pasted text, untrusted: at most `paste_size_max` bytes and `lines_max` lines,
//!   each refused by name past its limit.
//!
//! Outputs:
//!   `Paste`: each line's name as a slice of the text, and its amount or none.
//!
//! Limits (src/constants.zig): shopping_paste_size_max, shopping_paste_lines_max,
//! shopping_quantity_max, sde_name_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");

pub const paste_size_max = constants.shopping_paste_size_max;
pub const lines_max = constants.shopping_paste_lines_max;
pub const quantity_max = constants.shopping_quantity_max;
pub const name_size_max = constants.sde_name_size_max;

comptime {
    assert(paste_size_max <= std.math.maxInt(u16) and lines_max <= std.math.maxInt(u16));
    assert(quantity_max < std.math.maxInt(i64) / 10);
}

pub const Error = error{
    PasteTooLong,
    PasteTooManyLines,
};

/// One line that wasn't empty: its name as `start` and `len` in the text, its line number
/// from 1, and its amount, or 0 when the line can't be read.
pub const Line = struct {
    start: u16,
    len: u16,
    number: u16,
    amount: u64,

    pub fn readable(line: *const Line) bool {
        return line.amount > 0;
    }
};

pub const Paste = struct {
    lines: [lines_max]Line = undefined,
    count: u16 = 0,

    pub fn slice(paste: *const Paste) []const Line {
        assert(paste.count <= lines_max);
        return paste.lines[0..paste.count];
    }

    pub fn nameOf(paste: *const Paste, text: []const u8, line: *const Line) []const u8 {
        assert(@as(u32, line.start) + line.len <= text.len);
        assert(paste.count <= lines_max);
        return text[line.start..][0..line.len];
    }
};

/// Splits `text` into lines and reads each into `paste`.
pub fn parse(text: []const u8, paste: *Paste) Error!void {
    if (text.len > paste_size_max) return error.PasteTooLong;
    paste.count = 0;
    var start: u32 = 0;
    var number: u16 = 0;
    // Each turn takes one line, and a line is at least its newline: the text's bytes bound it.
    for (0..paste_size_max + 1) |_| {
        if (start >= text.len) break;
        const rest = text[start..];
        const end: u32 = if (std.mem.findScalar(u8, rest, '\n')) |at| @intCast(at) else @intCast(rest.len);
        number += 1;
        const line = std.mem.trimEnd(u8, std.mem.trimStart(u8, rest[0..end], " \r"), " \t\r");
        if (line.len > 0) {
            if (paste.count == lines_max) return error.PasteTooManyLines;
            const offset: u32 = start + @as(u32, @intCast(line.ptr - rest.ptr));
            paste.lines[paste.count] = readLine(line, offset, number);
            paste.count += 1;
        }
        start += end + 1;
    } else unreachable;
    assert(paste.count <= lines_max);
    assert(number <= paste_size_max);
}

/// Reads one trimmed, non-empty line that starts at `offset` in the text.
fn readLine(line: []const u8, offset: u32, number: u16) Line {
    assert(line.len > 0 and number >= 1);
    assert(offset + line.len <= paste_size_max);
    var name: []const u8 = line;
    var amount: u64 = 0;
    if (std.mem.findScalar(u8, line, '\t')) |tab| {
        name = std.mem.trim(u8, line[0..tab], " \r");
        const after = line[tab + 1 ..];
        const field = std.mem.trim(u8, after[0 .. std.mem.findScalar(u8, after, '\t') orelse after.len], " \r");
        amount = if (field.len == 0) 1 else parseAmount(field) orelse 0;
    } else {
        const typed = readTyped(line);
        name = typed.name;
        amount = typed.amount;
    }
    if (name.len == 0 or name.len > name_size_max or hasControl(name) or !std.unicode.utf8ValidateSlice(name)) amount = 0;
    const name_start: u32 = offset + @as(u32, @intCast(name.ptr - line.ptr));
    return .{ .start = @intCast(name_start), .len = @intCast(name.len), .number = number, .amount = amount };
}

const Typed = struct { name: []const u8, amount: u64 };

/// A typed line: an amount at its end ("x100", "x 100", "100") or at its start ("100",
/// "100x"), else the whole line is a name, for one.
fn readTyped(line: []const u8) Typed {
    assert(line.len > 0);
    assert(std.mem.findScalar(u8, line, '\t') == null);
    if (std.mem.findScalarLast(u8, line, ' ')) |space| {
        const last = line[space + 1 ..];
        var name = std.mem.trimEnd(u8, line[0..space], " ");
        const digits = if (last.len > 1 and (last[0] == 'x' or last[0] == 'X')) last[1..] else last;
        if (parseAmount(digits)) |amount| {
            // "Tritanium x 100": the x stands alone before the amount.
            if (digits.len == last.len and name.len >= 2 and (name[name.len - 1] == 'x' or name[name.len - 1] == 'X') and
                name[name.len - 2] == ' ')
            {
                name = std.mem.trimEnd(u8, name[0 .. name.len - 1], " ");
            }
            return .{ .name = name, .amount = amount };
        }
        const first_end = std.mem.findScalar(u8, line, ' ').?;
        const first = line[0..first_end];
        const lead = if (first.len > 1 and (first[first.len - 1] == 'x' or first[first.len - 1] == 'X')) first[0 .. first.len - 1] else first;
        if (parseAmount(lead)) |amount| {
            return .{ .name = std.mem.trimStart(u8, line[first_end + 1 ..], " "), .amount = amount };
        }
    }
    const result: Typed = .{ .name = line, .amount = 1 };
    assert(result.name.len == line.len);
    return result;
}

/// An amount from 1 to `quantity_max`, its thousands grouped or not; null for anything else.
pub fn parseAmount(field: []const u8) ?u64 {
    assert(field.len <= paste_size_max);
    var value: u64 = 0;
    var group: u8 = 0;
    var groups: u32 = 0;
    var index: u32 = 0;
    // Each turn takes at least one byte of the field.
    for (0..field.len + 1) |_| {
        if (index >= field.len) break;
        const skip = separatorAt(field[index..]);
        if (skip > 0) {
            // A separator ends a group: the first of one to three digits, each later of three.
            if (group == 0 or group > 3 or (groups > 0 and group != 3)) return null;
            groups += 1;
            group = 0;
            index += skip;
            continue;
        }
        const byte = field[index];
        if (byte < '0' or byte > '9') return null;
        value = value * 10 + (byte - '0');
        if (value > quantity_max) return null;
        group +|= 1;
        index += 1;
    } else unreachable;
    if (group == 0 or (groups > 0 and group != 3)) return null;
    assert(value <= quantity_max);
    return if (value == 0) null else value;
}

/// Bytes of the thousands separator that starts `bytes`, or 0: a comma, a dot, a space,
/// an apostrophe, a no-break space or a narrow no-break space.
fn separatorAt(bytes: []const u8) u32 {
    assert(bytes.len > 0);
    switch (bytes[0]) {
        ',', '.', ' ', '\'' => return 1,
        else => {},
    }
    if (std.mem.startsWith(u8, bytes, "\u{a0}")) return 2;
    if (std.mem.startsWith(u8, bytes, "\u{202f}")) return 3;
    assert(bytes[0] != ',');
    return 0;
}

fn hasControl(name: []const u8) bool {
    assert(name.len <= paste_size_max);
    for (name) |byte| {
        if (byte < 0x20 or byte == 0x7f) return true;
    }
    assert(name.len == 0 or name[0] >= 0x20);
    return false;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// `unit` written `times` times, for tests.
pub fn testRepeat(comptime unit: []const u8, comptime times: u32) *const [unit.len * times]u8 {
    comptime assert(unit.len > 0 and times > 0);
    const filled = comptime fill: {
        @setEvalBranchQuota(100_000);
        var bytes: [unit.len * times]u8 = undefined;
        for (0..times) |index| @memcpy(bytes[index * unit.len ..][0..unit.len], unit);
        break :fill bytes;
    };
    assert(filled.len == unit.len * times);
    return &filled;
}

fn expectLine(text: []const u8, name: []const u8, amount: u64) !void {
    var paste: Paste = .{};
    try parse(text, &paste);
    try testing.expectEqual(@as(u16, 1), paste.count);
    try testing.expectEqualStrings(name, paste.nameOf(text, &paste.lines[0]));
    try testing.expectEqual(amount, paste.lines[0].amount);
}

test "shopping_paste: each way a line names a thing and its amount" {
    try expectLine("Tritanium\t28800", "Tritanium", 28800);
    try expectLine("Tritanium\t1,000\tMineral\t\t\t10 m3\t5,000.00 ISK", "Tritanium", 1000);
    try expectLine("Hammerhead II\t\tMedium Scout Drone\tDrone", "Hammerhead II", 1);
    try expectLine("Tritanium 100", "Tritanium", 100);
    try expectLine("Tritanium x100", "Tritanium", 100);
    try expectLine("Tritanium X 100", "Tritanium", 100);
    try expectLine("100 Tritanium", "Tritanium", 100);
    try expectLine("100x Hammerhead II", "Hammerhead II", 100);
    try expectLine("Hammerhead II", "Hammerhead II", 1);
    try expectLine("  Rifter  \r\n", "Rifter", 1);
    try expectLine("Tritanium\t1.234.567", "Tritanium", 1_234_567);
    try expectLine("Tritanium\t1\u{a0}234", "Tritanium", 1234);
    try expectLine("Tritanium\t1'234", "Tritanium", 1234);
    try expectLine("Tritanium 1,000", "Tritanium", 1000);
    // A name that ends in an x keeps it: only a lone x before the amount is dropped.
    try expectLine("Pax 5", "Pax", 5);
}

test "shopping_paste: an amount that can't be read keeps the line, as unreadable" {
    try expectLine("Tritanium\t1.5", "Tritanium", 0);
    try expectLine("Tritanium\t12,34", "Tritanium", 0);
    try expectLine("Tritanium\t0", "Tritanium", 0);
    try expectLine("Tritanium\t-3", "Tritanium", 0);
    try expectLine("Tritanium\t1000000000001", "Tritanium", 0);
    try expectLine("\t5", "", 0);
    try expectLine("Tritanium\t,100", "Tritanium", 0);
    try expectLine("Tritanium\t1234,567", "Tritanium", 0);
    const long = testRepeat("A", name_size_max + 1);
    try expectLine(long, long, 0);
    try expectLine("Trit\x01anium", "Trit\x01anium", 0);
    try expectLine("Trit\xffanium\t10", "Trit\xffanium", 0);
    try expectLine("Trit\xc3 10", "Trit\xc3", 0);
    try expectLine("Tritanium\xc3\xa9\t10", "Tritanium\xc3\xa9", 10);
    try testing.expectEqual(@as(?u64, quantity_max), parseAmount("1,000,000,000,000"));
    try testing.expectEqual(@as(?u64, null), parseAmount(""));
    try testing.expectEqual(@as(?u64, null), parseAmount("1,"));
}

test "shopping_paste: lines are numbered, empty ones skipped, and the limits refused by name" {
    const text = "Tritanium\t10\n\n   \nPyerite 5\r\nnonsense line\n";
    var paste: Paste = .{};
    try parse(text, &paste);
    try testing.expectEqual(@as(u16, 3), paste.count);
    try testing.expectEqual(@as(u16, 1), paste.lines[0].number);
    try testing.expectEqual(@as(u16, 4), paste.lines[1].number);
    try testing.expectEqualStrings("Pyerite", paste.nameOf(text, &paste.lines[1]));
    try testing.expectEqual(@as(u16, 5), paste.lines[2].number);
    try testing.expectEqualStrings("nonsense line", paste.nameOf(text, &paste.lines[2]));
    try testing.expect(paste.lines[2].readable());
    const many = testRepeat("a\n", lines_max + 1);
    try testing.expectError(error.PasteTooManyLines, parse(many, &paste));
    try parse(many[0 .. lines_max * 2], &paste);
    try testing.expectEqual(@as(u16, lines_max), paste.count);
    const big = testRepeat("a", paste_size_max + 1);
    try testing.expectError(error.PasteTooLong, parse(big, &paste));
    try parse("", &paste);
    try testing.expectEqual(@as(u16, 0), paste.count);
}
