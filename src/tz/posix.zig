//! The POSIX TZ string at the end of a TZif file (its footer): the rule for every second
//! after the file's last transition, such as `EST5EDT,M3.2.0,M11.1.0`.
//!
//! Job:
//!   Parse a footer into a `Rule`, and give the two daylight-saving changes a rule makes in
//!   a year.
//!
//! Inputs:
//!   The footer's text, at most `footer_size_max` bytes, without its newlines.
//!
//! Outputs:
//!   A `Rule` or a named error. Offsets are stored as TZif stores them, in seconds east of
//!   UTC, so POSIX's `EST5` becomes -18000. Rule times may run from -167 to 167 hours, as
//!   TZif version 3 allows (Nuuk changes at -1:00, Jerusalem at 26:00, Gaza at 50:00).
//!   Only the `Mm.w.d` date form is read: zic writes no other for any zone the app
//!   carries, and a footer with the `Jn` or `n` form is refused by name.

const std = @import("std");
const assert = std.debug.assert;
const civil = @import("civil.zig");

pub const footer_size_max: u32 = 64;
/// Hours allowed in a UT offset, and in a rule's time of day (TZif version 3).
const offset_hours_max: u32 = 24;
const rule_hours_max: u32 = 167;
/// Daylight time is an hour ahead of standard time when the footer gives no offset for it.
const dst_shift_default: i32 = 3600;
/// A rule changes at 02:00 local time when it gives no time.
const rule_time_default: i32 = 7200;
const name_size_min: u32 = 3;

pub const ParseError = error{
    FooterTooLong,
    FooterNameInvalid,
    FooterOffsetInvalid,
    FooterRuleInvalid,
    /// A `Jn` or `n` date: valid POSIX, but not a form this reader takes.
    FooterRuleUnsupported,
    FooterTrailing,
};

/// The `Mm.w.d/time` form: weekday `weekday` (0 is Sunday) of week `week` of month
/// `month`, where week 5 means the last such weekday, at `time` seconds after local
/// midnight of the time in effect before the change.
pub const DateRule = struct {
    month: u8,
    week: u8,
    weekday: u8,
    time: i32,
};

pub const Dst = struct {
    utoff: i32,
    start: DateRule,
    end: DateRule,
};

pub const Rule = struct {
    std_utoff: i32,
    /// Null when the zone keeps standard time all year.
    dst: ?Dst,
};

/// One change a rule makes: from `at` on, the offset is `utoff`.
pub const Change = struct {
    at: i64,
    utoff: i32,
    is_dst: bool,
};

const Cursor = struct {
    text: []const u8,
    pos: u32,

    fn peek(self: *const Cursor) ?u8 {
        assert(self.pos <= self.text.len);
        assert(self.text.len <= footer_size_max);
        if (self.pos == self.text.len) return null;
        return self.text[self.pos];
    }

    fn eat(self: *Cursor, byte: u8) bool {
        assert(self.pos <= self.text.len);
        assert(self.text.len <= footer_size_max);
        if (self.peek() != byte) return false;
        self.pos += 1;
        return true;
    }
};

pub fn parse(text: []const u8) ParseError!Rule {
    if (text.len > footer_size_max) return error.FooterTooLong;
    var cursor: Cursor = .{ .text = text, .pos = 0 };
    try parseName(&cursor);
    const std_utoff: i32 = -try parseOffset(&cursor, offset_hours_max);
    if (cursor.peek() == null) return .{ .std_utoff = std_utoff, .dst = null };
    try parseName(&cursor);
    var dst_utoff: i32 = std_utoff + dst_shift_default;
    const after_name = cursor.peek() orelse return error.FooterRuleInvalid;
    if (after_name != ',') dst_utoff = -try parseOffset(&cursor, offset_hours_max);
    if (!cursor.eat(',')) return error.FooterRuleInvalid;
    const start = try parseDateRule(&cursor);
    if (!cursor.eat(',')) return error.FooterRuleInvalid;
    const end = try parseDateRule(&cursor);
    if (cursor.peek() != null) return error.FooterTrailing;
    // Each offset is within 24:59:59 of UTC, so the two differ by under two days.
    assert(@abs(dst_utoff - std_utoff) < 2 * (offset_hours_max + 1) * 3600);
    assert(@abs(std_utoff) < (offset_hours_max + 1) * 3600);
    return .{ .std_utoff = std_utoff, .dst = .{ .utoff = dst_utoff, .start = start, .end = end } };
}

/// A name of at least three letters, or of at least three letters, digits, `+` or `-`
/// between `<` and `>`.
fn parseName(cursor: *Cursor) ParseError!void {
    assert(cursor.pos <= cursor.text.len);
    const start = cursor.pos;
    const quoted = cursor.eat('<');
    var length: u32 = 0;
    while (cursor.peek()) |byte| {
        const allowed = std.ascii.isAlphabetic(byte) or
            (quoted and (std.ascii.isDigit(byte) or byte == '+' or byte == '-'));
        if (!allowed) break;
        cursor.pos += 1;
        length += 1;
    }
    if (length < name_size_min) return error.FooterNameInvalid;
    if (quoted and !cursor.eat('>')) return error.FooterNameInvalid;
    assert(cursor.pos >= start + length);
}

/// `[+-]hh[:mm[:ss]]` as signed seconds, as written (POSIX: positive is west of UTC).
fn parseOffset(cursor: *Cursor, hours_max: u32) ParseError!i32 {
    assert(hours_max == offset_hours_max or hours_max == rule_hours_max);
    const start = cursor.pos;
    var negative = false;
    if (cursor.eat('-')) {
        negative = true;
    } else {
        _ = cursor.eat('+');
    }
    const hours = parseNumber(cursor, 3) orelse return error.FooterOffsetInvalid;
    if (hours > hours_max) return error.FooterOffsetInvalid;
    var seconds: u32 = hours * 3600;
    if (cursor.eat(':')) {
        const minutes = parseNumber(cursor, 2) orelse return error.FooterOffsetInvalid;
        if (minutes > 59) return error.FooterOffsetInvalid;
        seconds += minutes * 60;
        if (cursor.eat(':')) {
            const secs = parseNumber(cursor, 2) orelse return error.FooterOffsetInvalid;
            if (secs > 59) return error.FooterOffsetInvalid;
            seconds += secs;
        }
    }
    assert(cursor.pos > start);
    assert(seconds < (rule_hours_max + 1) * 3600);
    const value: i32 = @intCast(seconds);
    return if (negative) -value else value;
}

/// One to `digits_max` decimal digits, or null when none come first.
fn parseNumber(cursor: *Cursor, digits_max: u32) ?u32 {
    assert(digits_max >= 1);
    assert(digits_max <= 3);
    var value: u32 = 0;
    var digits: u32 = 0;
    while (digits < digits_max) : (digits += 1) {
        const byte = cursor.peek() orelse break;
        if (!std.ascii.isDigit(byte)) break;
        value = value * 10 + (byte - '0');
        cursor.pos += 1;
    }
    if (digits == 0) return null;
    return value;
}

/// `Mm.w.d[/time]`.
fn parseDateRule(cursor: *Cursor) ParseError!DateRule {
    assert(cursor.pos <= cursor.text.len);
    const start = cursor.pos;
    const first = cursor.peek() orelse return error.FooterRuleInvalid;
    if (first == 'J' or std.ascii.isDigit(first)) return error.FooterRuleUnsupported;
    if (!cursor.eat('M')) return error.FooterRuleInvalid;
    const month = parseNumber(cursor, 2) orelse return error.FooterRuleInvalid;
    if (!cursor.eat('.')) return error.FooterRuleInvalid;
    const week = parseNumber(cursor, 1) orelse return error.FooterRuleInvalid;
    if (!cursor.eat('.')) return error.FooterRuleInvalid;
    const day = parseNumber(cursor, 1) orelse return error.FooterRuleInvalid;
    if (month < 1 or month > 12 or week < 1 or week > 5 or day > 6) return error.FooterRuleInvalid;
    var time: i32 = rule_time_default;
    if (cursor.eat('/')) time = parseOffset(cursor, rule_hours_max) catch return error.FooterRuleInvalid;
    assert(cursor.pos > start);
    assert(time >= -@as(i32, rule_hours_max * 3600) - 3599 and time <= rule_hours_max * 3600 + 3599);
    return .{ .month = @intCast(month), .week = @intCast(week), .weekday = @intCast(day), .time = time };
}

/// Days from 1970-01-01 to the day `rule` names in `year`.
fn ruleDay(rule: DateRule, year: i32) i64 {
    assert(rule.month >= 1 and rule.month <= 12);
    assert(rule.week >= 1 and rule.week <= 5);
    const first = civil.daysFromCivil(.{ .year = year, .month = rule.month, .day = 1 });
    const first_weekday = civil.weekday(first);
    var day: u8 = 1 + (rule.weekday + 7 - first_weekday) % 7 + (rule.week - 1) * 7;
    // Week 5 is the last such weekday, which may be in week 4.
    if (day > civil.monthLength(year, rule.month)) day -= 7;
    assert(day >= 1 and day <= civil.monthLength(year, rule.month));
    return first + day - 1;
}

/// The two changes `rule` makes in `year`, in the order the rule names them (start of
/// daylight time, then its end), which in the southern hemisphere is not time order.
pub fn changesInYear(rule: Rule, year: i32) [2]Change {
    assert(rule.dst != null);
    assert(year >= civil.year_min - 2 and year <= civil.year_max + 1);
    const dst = rule.dst.?;
    // Each change is given in the local time in effect before it.
    const start_at = ruleDay(dst.start, year) * civil.seconds_per_day + dst.start.time - rule.std_utoff;
    const end_at = ruleDay(dst.end, year) * civil.seconds_per_day + dst.end.time - dst.utoff;
    return .{
        .{ .at = start_at, .utoff = dst.utoff, .is_dst = true },
        .{ .at = end_at, .utoff = rule.std_utoff, .is_dst = false },
    };
}

const testing = std.testing;

test "posix: standard time only" {
    try testing.expectEqual(Rule{ .std_utoff = -18000, .dst = null }, try parse("EST5"));
    try testing.expectEqual(Rule{ .std_utoff = 0, .dst = null }, try parse("UTC0"));
    try testing.expectEqual(Rule{ .std_utoff = 19800, .dst = null }, try parse("IST-5:30"));
    try testing.expectEqual(Rule{ .std_utoff = 20700, .dst = null }, try parse("<+0545>-5:45"));
    try testing.expectEqual(Rule{ .std_utoff = -34200, .dst = null }, try parse("<-0930>9:30"));
    try testing.expectEqual(Rule{ .std_utoff = -3723, .dst = null }, try parse("LMT+1:02:03"));
    const seconds = try parse("AAA1BBB0:00:30,M3.2.0/1:02:03,M11.1.0");
    try testing.expectEqual(@as(i32, -30), seconds.dst.?.utoff);
    try testing.expectEqual(@as(i32, 3723), seconds.dst.?.start.time);
    try testing.expectEqual(Rule{ .std_utoff = 50400, .dst = null }, try parse("<+14>-14"));
}

test "posix: daylight saving rules" {
    const new_york = try parse("EST5EDT,M3.2.0,M11.1.0");
    try testing.expectEqual(@as(i32, -18000), new_york.std_utoff);
    try testing.expectEqual(Dst{
        .utoff = -14400,
        .start = .{ .month = 3, .week = 2, .weekday = 0, .time = 7200 },
        .end = .{ .month = 11, .week = 1, .weekday = 0, .time = 7200 },
    }, new_york.dst.?);
    const nuuk = try parse("<-02>2<-01>,M3.5.0/-1,M10.5.0/0");
    try testing.expectEqual(@as(i32, -3600), nuuk.dst.?.start.time);
    try testing.expectEqual(@as(i32, -3600), nuuk.dst.?.utoff);
    const gaza = try parse("EET-2EEST,M3.4.4/50,M10.4.4/50");
    try testing.expectEqual(@as(i32, 180_000), gaza.dst.?.end.time);
    const lord_howe = try parse("<+1030>-10:30<+11>-11,M10.1.0,M4.1.0");
    try testing.expectEqual(@as(i32, 39600), lord_howe.dst.?.utoff);
    // Dublin's daylight time is winter's GMT, an hour behind its standard IST.
    const dublin = try parse("IST-1GMT0,M10.5.0,M3.5.0/1");
    try testing.expectEqual(@as(i32, 3600), dublin.std_utoff);
    try testing.expectEqual(@as(i32, 0), dublin.dst.?.utoff);
    const chatham = try parse("<+1245>-12:45<+1345>,M9.5.0/2:45,M4.1.0/3:45");
    try testing.expectEqual(@as(i32, 49500), chatham.dst.?.utoff);
    try testing.expectEqual(@as(i32, 9900), chatham.dst.?.start.time);
}

test "posix: refused footers" {
    try testing.expectError(error.FooterNameInvalid, parse(""));
    try testing.expectError(error.FooterNameInvalid, parse("ES5"));
    try testing.expectError(error.FooterNameInvalid, parse("<+03-3"));
    try testing.expectError(error.FooterNameInvalid, parse("<+3>-3"));
    try testing.expectError(error.FooterOffsetInvalid, parse("EST"));
    try testing.expectError(error.FooterOffsetInvalid, parse("EST25"));
    try testing.expectError(error.FooterOffsetInvalid, parse("EST5:60"));
    try testing.expectError(error.FooterOffsetInvalid, parse("EST5:00:60"));
    try testing.expectError(error.FooterRuleInvalid, parse("EST5EDT"));
    try testing.expectError(error.FooterRuleInvalid, parse("EST5EDT,M3.2.0"));
    try testing.expectError(error.FooterRuleInvalid, parse("EST5EDT,M13.2.0,M11.1.0"));
    try testing.expectError(error.FooterRuleInvalid, parse("EST5EDT,M3.6.0,M11.1.0"));
    try testing.expectError(error.FooterRuleInvalid, parse("EST5EDT,M3.2.7,M11.1.0"));
    try testing.expectError(error.FooterRuleInvalid, parse("EST5EDT,M3.2.0/168,M11.1.0"));
    try testing.expectError(error.FooterRuleUnsupported, parse("EST5EDT,J60,J300"));
    try testing.expectError(error.FooterRuleUnsupported, parse("EST5EDT,59,299"));
    try testing.expectError(error.FooterTrailing, parse("EST5EDT,M3.2.0,M11.1.0x"));
    try testing.expectError(error.FooterTrailing, parse("EST5EDT,M3.2.0,M11.1.0,M12.1.0"));
    const long: [footer_size_max + 1]u8 = @splat('A');
    try testing.expectError(error.FooterTooLong, parse(&long));
}

test "posix: changes in a year, north and south" {
    const new_york = try parse("EST5EDT,M3.2.0,M11.1.0");
    const changes_2026 = changesInYear(new_york, 2026);
    // 2026-03-08 07:00 UTC and 2026-11-01 06:00 UTC.
    try testing.expectEqual(Change{ .at = 1_772_953_200, .utoff = -14400, .is_dst = true }, changes_2026[0]);
    try testing.expectEqual(Change{ .at = 1_793_512_800, .utoff = -18000, .is_dst = false }, changes_2026[1]);
    // Week 5 in a month with four Sundays: 2026-10-25 is October's last Sunday.
    const berlin = try parse("CET-1CEST,M3.5.0,M10.5.0/3");
    try testing.expectEqual(@as(i64, 1_792_890_000), changesInYear(berlin, 2026)[1].at);
    // Sydney starts daylight time in October and ends it in April.
    const sydney = try parse("AEST-10AEDT,M10.1.0,M4.1.0/3");
    const changes = changesInYear(sydney, 2026);
    try testing.expect(changes[1].at < changes[0].at);
    // 2026-04-05 03:00 AEDT is 2026-04-04 16:00 UTC.
    try testing.expectEqual(@as(i64, 1_775_318_400), changes[1].at);
}
