//! TZif files (RFC 8536), as zic writes them: the compiled form of one IANA time zone.
//!
//! Job:
//!   Parse a version 2 or 3 file into a `Zone`: its transitions, local time types and
//!   footer rule, all in fixed arrays the caller owns. The version 1 block every file
//!   starts with is checked for size and skipped, since the 64-bit block after it says
//!   the same and more.
//!
//! Inputs:
//!   The file's bytes, from the data built into the binary (src/tz/zones.zig).
//!
//! Outputs:
//!   A filled `Zone` or a named error; on an error the zone's contents are unspecified.
//!   The bytes are read with bounds checks and checked arithmetic, never assertions,
//!   though the only bytes the app parses are its own.
//!
//! Limits:
//!   `transitions_max` and `types_max` cover every zone the app carries (at most 254
//!   transitions and 11 types in release 2026f); a test parses them all. Leap seconds are
//!   refused: the app's data is built without them.

const std = @import("std");
const assert = std.debug.assert;
const posix = @import("posix.zig");
const civil = @import("civil.zig");

pub const transitions_max: u32 = 256;
pub const types_max: u32 = 16;
const chars_max: u32 = 256;
const header_size: u32 = 44;
/// RFC 8536's bounds on a local time type's UT offset, about 25 and 26 hours.
pub const utoff_min: i32 = -89_999;
pub const utoff_max: i32 = 93_599;

pub const Error = error{
    Truncated,
    MagicInvalid,
    VersionUnsupported,
    CountsInvalid,
    LeapSecondsUnsupported,
    TransitionsUnordered,
    /// A transition before 1800 or after 2200, outside the range the conversions accept.
    TransitionOutOfRange,
    TypeIndexInvalid,
    TypeInvalid,
    FooterMissing,
    TrailingBytes,
} || posix.ParseError;

pub const LocalType = struct {
    /// Seconds east of UTC.
    utoff: i32,
    is_dst: bool,
};

pub const Zone = struct {
    transitions: [transitions_max]i64,
    /// For each transition, the index into `types` in effect from it on.
    transition_types: [transitions_max]u8,
    transition_count: u32,
    types: [types_max]LocalType,
    type_count: u32,
    /// The rule after the last transition; null when the footer is empty.
    rule: ?posix.Rule,
};

const Counts = struct {
    isut: u32,
    isstd: u32,
    leap: u32,
    time: u32,
    type: u32,
    char: u32,
};

const Header = struct {
    version: u8,
    counts: Counts,
};

const Reader = struct {
    bytes: []const u8,
    pos: usize,

    fn take(self: *Reader, size: u64) Error![]const u8 {
        assert(self.pos <= self.bytes.len);
        const left: u64 = self.bytes.len - self.pos;
        if (size > left) return error.Truncated;
        const start = self.pos;
        self.pos += @intCast(size);
        assert(self.pos <= self.bytes.len);
        return self.bytes[start..self.pos];
    }

    fn int(self: *Reader, comptime T: type) Error!T {
        assert(@typeInfo(T).int.bits % 8 == 0);
        assert(@typeInfo(T).int.bits <= 64);
        const size = @divExact(@typeInfo(T).int.bits, 8);
        const slice = try self.take(size);
        return std.mem.readInt(T, slice[0..size], .big);
    }
};

/// Parses `bytes` into `zone`.
pub fn parse(bytes: []const u8, zone: *Zone) Error!void {
    var reader: Reader = .{ .bytes = bytes, .pos = 0 };
    const first = try readHeader(&reader);
    if (first.version != '2' and first.version != '3') return error.VersionUnsupported;
    _ = try reader.take(v1BlockSize(first.counts));
    const second = try readHeader(&reader);
    if (second.version != first.version) return error.VersionUnsupported;
    try checkCounts(second.counts);
    try readTransitions(&reader, second.counts, zone);
    try readTypes(&reader, second.counts, zone);
    // Abbreviations, standard/wall and UT/local indicators: not needed for offsets.
    const skipped: u64 = @as(u64, second.counts.char) + second.counts.isstd + second.counts.isut;
    _ = try reader.take(skipped);
    zone.rule = try readFooter(&reader);
    assert(reader.pos == bytes.len);
    assert(zone.type_count >= 1);
}

fn readHeader(reader: *Reader) Error!Header {
    assert(reader.pos <= reader.bytes.len);
    const start = reader.pos;
    const bytes = try reader.take(header_size);
    if (!std.mem.eql(u8, bytes[0..4], "TZif")) return error.MagicInvalid;
    var counts_reader: Reader = .{ .bytes = bytes[20..header_size], .pos = 0 };
    const counts: Counts = .{
        .isut = try counts_reader.int(u32),
        .isstd = try counts_reader.int(u32),
        .leap = try counts_reader.int(u32),
        .time = try counts_reader.int(u32),
        .type = try counts_reader.int(u32),
        .char = try counts_reader.int(u32),
    };
    assert(counts_reader.pos == header_size - 20);
    assert(reader.pos == start + header_size);
    return .{ .version = bytes[4], .counts = counts };
}

/// The version 1 data block's size: 32-bit times and leap records. Six u32 counts with
/// multipliers summing to 22 can't overflow u64.
fn v1BlockSize(counts: Counts) u64 {
    const size: u64 = @as(u64, counts.time) * 5 + @as(u64, counts.type) * 6 + counts.char +
        @as(u64, counts.leap) * 8 + counts.isstd + counts.isut;
    assert(size >= @as(u64, counts.type) * 6);
    assert(size <= 22 * @as(u64, std.math.maxInt(u32)));
    return size;
}

fn checkCounts(counts: Counts) Error!void {
    if (counts.leap != 0) return error.LeapSecondsUnsupported;
    if (counts.time > transitions_max) return error.CountsInvalid;
    if (counts.type < 1 or counts.type > types_max) return error.CountsInvalid;
    if (counts.char < 1 or counts.char > chars_max) return error.CountsInvalid;
    if (counts.isstd != 0 and counts.isstd != counts.type) return error.CountsInvalid;
    if (counts.isut != 0 and counts.isut != counts.type) return error.CountsInvalid;
    assert(counts.isstd <= types_max and counts.isut <= types_max);
    assert(v1BlockSize(counts) <= 22 * @as(u64, @max(transitions_max, chars_max)));
}

fn readTransitions(reader: *Reader, counts: Counts, zone: *Zone) Error!void {
    assert(counts.time <= transitions_max);
    assert(counts.type >= 1 and counts.type <= types_max);
    var index: u32 = 0;
    while (index < counts.time) : (index += 1) {
        const at = try reader.int(i64);
        if (at < civil.time_min or at > civil.time_max) return error.TransitionOutOfRange;
        if (index > 0 and at <= zone.transitions[index - 1]) return error.TransitionsUnordered;
        zone.transitions[index] = at;
    }
    index = 0;
    while (index < counts.time) : (index += 1) {
        const type_index = try reader.int(u8);
        if (type_index >= counts.type) return error.TypeIndexInvalid;
        zone.transition_types[index] = type_index;
    }
    zone.transition_count = counts.time;
}

fn readTypes(reader: *Reader, counts: Counts, zone: *Zone) Error!void {
    assert(counts.type >= 1 and counts.type <= types_max);
    assert(counts.char >= 1);
    var index: u32 = 0;
    while (index < counts.type) : (index += 1) {
        const utoff = try reader.int(i32);
        const is_dst = try reader.int(u8);
        const abbreviation = try reader.int(u8);
        if (utoff < utoff_min or utoff > utoff_max) return error.TypeInvalid;
        if (is_dst > 1 or abbreviation >= counts.char) return error.TypeInvalid;
        zone.types[index] = .{ .utoff = utoff, .is_dst = is_dst == 1 };
    }
    zone.type_count = counts.type;
}

/// The footer: a newline, the POSIX TZ string (possibly empty), a newline, and nothing
/// after it.
fn readFooter(reader: *Reader) Error!?posix.Rule {
    assert(reader.pos <= reader.bytes.len);
    const rest = reader.bytes[reader.pos..];
    if (rest.len < 2 or rest[0] != '\n') return error.FooterMissing;
    const end = std.mem.findScalarPos(u8, rest, 1, '\n') orelse return error.FooterMissing;
    if (end - 1 > posix.footer_size_max) return error.FooterTooLong;
    if (end + 1 != rest.len) return error.TrailingBytes;
    reader.pos = reader.bytes.len;
    const text = rest[1..end];
    assert(text.len <= posix.footer_size_max);
    assert(rest[end] == '\n');
    if (text.len == 0) return null;
    return try posix.parse(text);
}

const testing = std.testing;
const zones = @import("zones.zig");

/// A test file's version 2 block, written after a minimal version 1 block.
const TestFile = struct {
    version: u8 = '2',
    leap: u32 = 0,
    isstd: u32 = 0,
    isut: u32 = 0,
    transitions: []const i64 = &.{},
    transition_types: []const u8 = &.{},
    types: []const [6]u8 = &.{.{ 0, 0, 0, 0, 0, 0 }},
    char: u32 = 4,
    footer: []const u8 = "\nUTC0\n",
};

fn writeHeader(writer: *std.Io.Writer, version: u8, counts: [6]u32) !void {
    assert(version >= '0' and version <= '9');
    const start = writer.end;
    try writer.writeAll("TZif");
    try writer.writeByte(version);
    try writer.splatByteAll(0, 15);
    for (counts) |value| try writer.writeInt(u32, value, .big);
    assert(writer.end == start + header_size);
}

fn buildTestFile(buffer: []u8, file: TestFile) ![]const u8 {
    assert(file.transitions.len == file.transition_types.len);
    assert(buffer.len >= 2 * header_size);
    var writer: std.Io.Writer = .fixed(buffer);
    // Version 1: one type, one abbreviation byte.
    try writeHeader(&writer, file.version, .{ 0, 0, 0, 0, 1, 1 });
    try writer.writeAll(&.{ 0, 0, 0, 0, 0, 0, 0 });
    const types_len: u32 = @intCast(file.types.len);
    const time_len: u32 = @intCast(file.transitions.len);
    try writeHeader(&writer, file.version, .{ file.isut, file.isstd, file.leap, time_len, types_len, file.char });
    for (file.transitions) |at| try writer.writeInt(i64, at, .big);
    try writer.writeAll(file.transition_types);
    for (file.types) |local_type| try writer.writeAll(&local_type);
    try writer.splatByteAll('A', file.char);
    try writer.splatByteAll(0, @as(usize, file.leap) * 12 + file.isstd + file.isut);
    try writer.writeAll(file.footer);
    return writer.buffered();
}

test "tzif: a built test file parses" {
    var buffer: [1024]u8 = undefined;
    var zone: Zone = undefined;
    const bytes = try buildTestFile(&buffer, .{
        .transitions = &.{ -100, 0, 100 },
        .transition_types = &.{ 1, 0, 1 },
        .types = &.{ .{ 0, 0, 0, 0, 0, 0 }, .{ 0, 0, 0x0e, 0x10, 1, 0 } },
    });
    try parse(bytes, &zone);
    try testing.expectEqual(@as(u32, 3), zone.transition_count);
    try testing.expectEqual(@as(u32, 2), zone.type_count);
    try testing.expectEqual(LocalType{ .utoff = 3600, .is_dst = true }, zone.types[1]);
    try testing.expectEqual(@as(u8, 1), zone.transition_types[2]);
    try testing.expectEqual(posix.Rule{ .std_utoff = 0, .dst = null }, zone.rule.?);
    const version_3 = try buildTestFile(&buffer, .{ .version = '3', .isstd = 1, .isut = 1, .footer = "\n<-02>2<-01>,M3.5.0/-1,M10.5.0/0\n" });
    try parse(version_3, &zone);
    try testing.expectEqual(@as(i32, -3600), zone.rule.?.dst.?.start.time);
    const empty_footer = try buildTestFile(&buffer, .{ .footer = "\n\n" });
    try parse(empty_footer, &zone);
    try testing.expect(zone.rule == null);
}

test "tzif: refused test files" {
    var buffer: [8192]u8 = undefined;
    var zone: Zone = undefined;
    const Refusal = struct { file: TestFile, err: Error };
    const too_many_times: [transitions_max + 1]i64 = @splat(0);
    const too_many_types: [transitions_max + 1]u8 = @splat(0);
    const footer_too_long: [posix.footer_size_max + 1]u8 = @splat('A');
    const refusals = [_]Refusal{
        .{ .file = .{ .version = '1' }, .err = error.VersionUnsupported },
        .{ .file = .{ .version = '4' }, .err = error.VersionUnsupported },
        .{ .file = .{ .leap = 1 }, .err = error.LeapSecondsUnsupported },
        .{ .file = .{ .types = &.{} }, .err = error.CountsInvalid },
        .{ .file = .{ .char = 0 }, .err = error.CountsInvalid },
        .{ .file = .{ .isstd = 2 }, .err = error.CountsInvalid },
        .{ .file = .{ .transitions = &too_many_times, .transition_types = &too_many_types }, .err = error.CountsInvalid },
        .{ .file = .{ .transitions = &.{ 5, 5 }, .transition_types = &.{ 0, 0 } }, .err = error.TransitionsUnordered },
        .{ .file = .{ .transitions = &.{ 5, 4 }, .transition_types = &.{ 0, 0 } }, .err = error.TransitionsUnordered },
        .{ .file = .{ .transitions = &.{std.math.maxInt(i64)}, .transition_types = &.{0} }, .err = error.TransitionOutOfRange },
        .{ .file = .{ .transitions = &.{civil.time_min - 1}, .transition_types = &.{0} }, .err = error.TransitionOutOfRange },
        .{ .file = .{ .isut = 2 }, .err = error.CountsInvalid },
        .{ .file = .{ .footer = "\n" ++ footer_too_long ++ "\n" }, .err = error.FooterTooLong },
        .{ .file = .{ .transitions = &.{5}, .transition_types = &.{1} }, .err = error.TypeIndexInvalid },
        .{ .file = .{ .types = &.{.{ 0, 0, 0, 0, 2, 0 }} }, .err = error.TypeInvalid },
        .{ .file = .{ .types = &.{.{ 0, 0, 0, 0, 0, 4 }} }, .err = error.TypeInvalid },
        // 93600 seconds, an hour past RFC 8536's bound.
        .{ .file = .{ .types = &.{.{ 0, 1, 0x6d, 0xa0, 0, 0 }} }, .err = error.TypeInvalid },
        .{ .file = .{ .footer = "" }, .err = error.FooterMissing },
        .{ .file = .{ .footer = "\nUTC0" }, .err = error.FooterMissing },
        .{ .file = .{ .footer = "UTC0\n" }, .err = error.FooterMissing },
        .{ .file = .{ .footer = "\nUTC0\nx" }, .err = error.TrailingBytes },
        .{ .file = .{ .footer = "\nUTC0\n\n" }, .err = error.TrailingBytes },
        .{ .file = .{ .footer = "\nEST5EDT,J60,J300\n" }, .err = error.FooterRuleUnsupported },
    };
    for (refusals) |refusal| {
        const bytes = try buildTestFile(&buffer, refusal.file);
        try testing.expectError(refusal.err, parse(bytes, &zone));
    }
}

test "tzif: every shortened or altered copy of a real file is refused" {
    const bytes = zones.find("America/New_York").?;
    var zone: Zone = undefined;
    try parse(bytes, &zone);
    var length: usize = 0;
    while (length < bytes.len) : (length += 1) {
        if (parse(bytes[0..length], &zone)) |_| return error.TestUnexpectedResult else |_| {}
    }
    var copy: [4096]u8 = undefined;
    @memcpy(copy[0..bytes.len], bytes);
    copy[0] = 'X';
    try testing.expectError(error.MagicInvalid, parse(copy[0..bytes.len], &zone));
    copy[0] = 'T';
    // The second header's version must match the first's.
    const second_header = 44 + v1BlockSize(.{ .isut = 0, .isstd = 0, .leap = 0, .time = 0, .type = 1, .char = 1 });
    try testing.expectEqual(@as(u8, 'T'), copy[second_header]);
    copy[second_header + 4] = '3';
    try testing.expectError(error.VersionUnsupported, parse(copy[0..bytes.len], &zone));
}
