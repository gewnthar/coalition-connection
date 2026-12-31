//! Civil dates: days since 1970-01-01 to and from year, month and day, in the proleptic
//! Gregorian calendar, with no loops (Howard Hinnant's days_from_civil and civil_from_days).
//!
//! Inputs are limited to `year_min` through `year_max`, wide enough for every date the app
//! stores and narrow enough that no day or second count can overflow.

const std = @import("std");
const assert = std.debug.assert;
const fits = @import("../fits.zig");

pub const seconds_per_day: i64 = 86_400;
pub const year_min: i32 = 1800;
pub const year_max: i32 = 2200;

/// The first and last second the conversions accept, 1800-01-01 and 2200-12-31 UTC.
pub const time_min: i64 = -5_364_662_400;
pub const time_max: i64 = 7_289_654_399;

/// Days from 1970-01-01 to 2000-03-01, the base of the 400-year era arithmetic.
const days_epoch_to_era: i64 = 719_468;
const days_per_era: i64 = 146_097;

pub const Date = struct {
    year: i32,
    /// 1 to 12.
    month: u8,
    /// 1 to 31.
    day: u8,
};

pub fn isLeapYear(year: i32) bool {
    assert(year >= year_min - 2);
    assert(year <= year_max + 1);
    return (@mod(year, 4) == 0 and @mod(year, 100) != 0) or @mod(year, 400) == 0;
}

pub fn monthLength(year: i32, month: u8) u8 {
    assert(month >= 1);
    assert(month <= 12);
    const lengths = [12]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (month == 2 and isLeapYear(year)) return 29;
    return lengths[month - 1];
}

/// Days from 1970-01-01 to the given date; negative before it.
pub fn daysFromCivil(date: Date) i64 {
    assert(date.year >= year_min - 2 and date.year <= year_max + 1);
    assert(date.day >= 1 and date.day <= monthLength(date.year, date.month));
    const month: i64 = date.month;
    const y: i64 = @as(i64, date.year) - @intFromBool(month <= 2);
    // y is at least 1797, so the division needs no flooring.
    const era: i64 = @divTrunc(y, 400);
    const year_of_era: i64 = y - era * 400;
    const month_shifted: i64 = if (month > 2) month - 3 else month + 9;
    const day_of_year: i64 = @divTrunc(153 * month_shifted + 2, 5) + date.day - 1;
    const day_of_era: i64 = year_of_era * 365 + @divTrunc(year_of_era, 4) -
        @divTrunc(year_of_era, 100) + day_of_year;
    return era * days_per_era + day_of_era - days_epoch_to_era;
}

/// The date `days` days after 1970-01-01.
pub fn civilFromDays(days: i64) Date {
    assert(days >= @divFloor(time_min, seconds_per_day) - 800);
    assert(days <= @divFloor(time_max, seconds_per_day) + 400);
    const z: i64 = days + days_epoch_to_era;
    const era: i64 = @divTrunc(z, days_per_era);
    const day_of_era: i64 = z - era * days_per_era;
    const year_of_era: i64 = @divTrunc(day_of_era - @divTrunc(day_of_era, 1460) +
        @divTrunc(day_of_era, 36_524) - @divTrunc(day_of_era, 146_096), 365);
    const day_of_year: i64 = day_of_era -
        (365 * year_of_era + @divTrunc(year_of_era, 4) - @divTrunc(year_of_era, 100));
    const month_shifted: i64 = @divTrunc(5 * day_of_year + 2, 153);
    const day: i64 = day_of_year - @divTrunc(153 * month_shifted + 2, 5) + 1;
    const month: i64 = if (month_shifted < 10) month_shifted + 3 else month_shifted - 9;
    const year: i64 = year_of_era + era * 400 + @intFromBool(month <= 2);
    return .{ .year = @intCast(year), .month = @intCast(month), .day = @intCast(day) };
}

/// The UTC year of a second in the accepted range.
pub fn yearOf(time: i64) i32 {
    assert(time >= time_min);
    assert(time <= time_max);
    return civilFromDays(@divFloor(time, seconds_per_day)).year;
}

/// 0 for Sunday through 6 for Saturday; 1970-01-01 was a Thursday.
pub fn weekday(days: i64) u8 {
    assert(days >= @divFloor(time_min, seconds_per_day) - 800);
    assert(days <= @divFloor(time_max, seconds_per_day) + 400);
    return @intCast(@mod(days + 4, 7));
}

const testing = std.testing;

/// "YYYY-MM-DD" for `date`, whose year has at most four digits.
pub fn writeDate(out: *[10]u8, date: Date) void {
    assert(date.year >= 0 and date.year <= 9999);
    assert(date.month >= 1 and date.month <= 12 and date.day >= 1 and date.day <= 31);
    out.* = "0000-00-00".*;
    fits.digits(out[0..4], @intCast(date.year));
    fits.digits(out[5..7], date.month);
    fits.digits(out[8..10], date.day);
}

/// "HH:MM" for `minute` of the day.
pub fn writeClock(out: *[5]u8, minute: u32) void {
    assert(minute < 24 * 60);
    out.* = "00:00".*;
    fits.digits(out[0..2], minute / 60);
    fits.digits(out[3..5], minute % 60);
    assert(out[0] <= '2' and out[3] <= '5');
}

test "civil: known dates" {
    try testing.expectEqual(@as(i64, 0), daysFromCivil(.{ .year = 1970, .month = 1, .day = 1 }));
    try testing.expectEqual(@as(i64, 11_017), daysFromCivil(.{ .year = 2000, .month = 3, .day = 1 }));
    try testing.expectEqual(@as(i64, -1), daysFromCivil(.{ .year = 1969, .month = 12, .day = 31 }));
    try testing.expectEqual(@divFloor(time_min, seconds_per_day), daysFromCivil(.{ .year = 1800, .month = 1, .day = 1 }));
    try testing.expectEqual(@divFloor(time_max, seconds_per_day), daysFromCivil(.{ .year = 2200, .month = 12, .day = 31 }));
    try testing.expectEqual(@divFloor(time_max + 1, seconds_per_day), daysFromCivil(.{ .year = 2201, .month = 1, .day = 1 }));
    try testing.expectEqual(@mod(time_min, seconds_per_day), 0);
    try testing.expectEqual(@as(u8, 4), weekday(0));
    // 2026-12-22 is a Tuesday.
    try testing.expectEqual(@as(u8, 2), weekday(daysFromCivil(.{ .year = 2026, .month = 12, .day = 22 })));
    try testing.expectEqual(@as(i32, 1969), yearOf(-1));
    try testing.expectEqual(@as(i32, 1970), yearOf(0));
}

test "civil: leap years and month lengths" {
    try testing.expect(isLeapYear(2000));
    try testing.expect(!isLeapYear(1900));
    try testing.expect(!isLeapYear(2100));
    try testing.expect(isLeapYear(2024));
    try testing.expectEqual(@as(u8, 29), monthLength(2000, 2));
    try testing.expectEqual(@as(u8, 28), monthLength(2100, 2));
    try testing.expectEqual(@as(u8, 30), monthLength(2026, 11));
}

test "civil: every day from 1798 to 2201 round-trips and counts up by one" {
    const first: i64 = daysFromCivil(.{ .year = 1798, .month = 1, .day = 1 });
    const last: i64 = daysFromCivil(.{ .year = 2201, .month = 12, .day = 31 });
    var previous: Date = civilFromDays(first);
    try testing.expectEqual(Date{ .year = 1798, .month = 1, .day = 1 }, previous);
    var days: i64 = first + 1;
    while (days <= last) : (days += 1) {
        const date = civilFromDays(days);
        try testing.expectEqual(days, daysFromCivil(date));
        if (date.day == 1) {
            try testing.expectEqual(monthLength(previous.year, previous.month), previous.day);
        } else {
            try testing.expectEqual(previous.day + 1, date.day);
        }
        previous = date;
    }
}

test "writeDate and writeClock pad every part" {
    var date: [10]u8 = undefined;
    writeDate(&date, .{ .year = 1800, .month = 1, .day = 2 });
    try std.testing.expectEqualStrings("1800-01-02", &date);
    writeDate(&date, .{ .year = 9999, .month = 12, .day = 31 });
    try std.testing.expectEqualStrings("9999-12-31", &date);
    var clock: [5]u8 = undefined;
    writeClock(&clock, 0);
    try std.testing.expectEqualStrings("00:00", &clock);
    writeClock(&clock, 24 * 60 - 1);
    try std.testing.expectEqualStrings("23:59", &clock);
}
