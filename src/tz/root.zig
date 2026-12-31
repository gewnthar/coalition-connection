//! Time zones: IANA's data built into the binary, its TZif parser, and conversions between
//! UTC and local time, for the account page's timezone and availability (roadmap core 62).
//!
//! Nothing here allocates: a parsed `Zone` is a fixed-size value the caller owns.

const std = @import("std");
const assert = std.debug.assert;

pub const civil = @import("civil.zig");
pub const posix = @import("posix.zig");
pub const tzif = @import("tzif.zig");
pub const convert = @import("convert.zig");
pub const zones = @import("zones.zig");

pub const Zone = tzif.Zone;
pub const LocalType = tzif.LocalType;
pub const Local = convert.Local;

pub const LoadError = error{ZoneUnknown} || tzif.Error;

/// Parses the built-in zone named `name` into `zone`.
pub fn load(name: []const u8, zone: *Zone) LoadError!void {
    assert(zones.count >= 1);
    const bytes = zones.find(name) orelse return error.ZoneUnknown;
    try tzif.parse(bytes, zone);
    assert(zone.type_count >= 1);
}

/// Bytes of a `minuteText`: "YYYY-MM-DD HH:MM".
pub const minute_text_size: u32 = 16;

/// Writes `time` (UTC seconds) as "YYYY-MM-DD HH:MM" in `zone`, or in UTC when there is
/// none or the zone can't place it; a time outside the calendar's range is clamped.
pub fn minuteText(out: *[32]u8, zone: ?*const Zone, time: i64) []const u8 {
    const clamped = std.math.clamp(time, civil.time_min + civil.seconds_per_day, civil.time_max - civil.seconds_per_day);
    const offset: i64 = if (zone) |z| (if (convert.localType(z, clamped)) |local| local.utoff else |_| 0) else 0;
    const local = clamped + offset;
    const days = @divFloor(local, civil.seconds_per_day);
    const date = civil.civilFromDays(days);
    const second = local - days * civil.seconds_per_day;
    assert(second >= 0 and second < civil.seconds_per_day);
    civil.writeDate(out[0..10], date);
    out[10] = ' ';
    civil.writeClock(out[11..16], @intCast(@divFloor(second, 60)));
    comptime assert(minute_text_size == 10 + 1 + 5);
    const written = out[0..minute_text_size];
    assert(written[4] == '-' and written[13] == ':');
    return written;
}

test {
    _ = civil;
    _ = posix;
    _ = tzif;
    _ = convert;
    _ = zones;
}

const testing = std.testing;

test "tz: every built-in zone parses, and its limits hold" {
    var zone: Zone = undefined;
    var transitions_most: u32 = 0;
    var types_most: u32 = 0;
    var disagreeing: u32 = 0;
    for (zones.entries) |entry| {
        try tzif.parse(entry.bytes, &zone);
        transitions_most = @max(transitions_most, zone.transition_count);
        types_most = @max(types_most, zone.type_count);
        if (zone.transition_count == 0 or zone.rule == null) continue;
        // After the last transition the footer rules (RFC 8536), and it should agree with
        // the table's last type. One zone doesn't: Ojinaga's slim file ends at its
        // 2022-10-30 change to CST, where the footer's US rule still says CDT until
        // 2022-11-06, so those seven days read an hour ahead, as in any reader of the file.
        const last = zone.transitions[zone.transition_count - 1];
        const from_table = zone.types[zone.transition_types[zone.transition_count - 1]];
        try testing.expectEqual(from_table, try convert.localType(&zone, last));
        const from_rule = try convert.localType(&zone, last + 1);
        if (from_rule.utoff == from_table.utoff) continue;
        try testing.expectEqualStrings("America/Ojinaga", entry.name);
        try testing.expectEqual(@as(i32, -18_000), from_rule.utoff);
        disagreeing += 1;
    }
    try testing.expectEqual(@as(u32, 1), disagreeing);
    try testing.expectEqual(@as(u32, 254), transitions_most);
    try testing.expectEqual(@as(u32, 11), types_most);
}

const Case = struct {
    zone: []const u8,
    time: i64,
    utoff: i32,
    is_dst: bool,
};

// Each change is checked on both sides; the values match Python's zoneinfo on the same files.
const cases = [_]Case{
    .{ .zone = "UTC", .time = 0, .utoff = 0, .is_dst = false },
    .{ .zone = "Asia/Kolkata", .time = 1_798_759_800, .utoff = 19_800, .is_dst = false },
    .{ .zone = "America/New_York", .time = -2_208_988_800, .utoff = -18_000, .is_dst = false },
    // Before the first transition (1883), type 0 (local mean time), not the first change's.
    .{ .zone = "America/New_York", .time = -3_000_000_000, .utoff = -17_762, .is_dst = false },
    // 1990's changes, from the transition table rather than the footer.
    .{ .zone = "America/New_York", .time = 638_953_199, .utoff = -18_000, .is_dst = false },
    .{ .zone = "America/New_York", .time = 638_953_200, .utoff = -14_400, .is_dst = true },
    .{ .zone = "America/New_York", .time = 657_093_599, .utoff = -14_400, .is_dst = true },
    .{ .zone = "America/New_York", .time = 657_093_600, .utoff = -18_000, .is_dst = false },
    // Gaza and Hebron in October 2038: their tables keep standard time where the footer's
    // rule would still say daylight time, so the table's future entries must be read.
    .{ .zone = "Asia/Gaza", .time = 2_169_504_000, .utoff = 7200, .is_dst = false },
    .{ .zone = "Asia/Hebron", .time = 2_169_504_000, .utoff = 7200, .is_dst = false },
    .{ .zone = "America/New_York", .time = 1_772_953_199, .utoff = -18_000, .is_dst = false },
    .{ .zone = "America/New_York", .time = 1_772_953_200, .utoff = -14_400, .is_dst = true },
    .{ .zone = "America/New_York", .time = 1_793_512_799, .utoff = -14_400, .is_dst = true },
    .{ .zone = "America/New_York", .time = 1_793_512_800, .utoff = -18_000, .is_dst = false },
    // 2100-03-14 07:00 UTC, long after the table, from the footer rule.
    .{ .zone = "America/New_York", .time = 4_108_690_799, .utoff = -18_000, .is_dst = false },
    .{ .zone = "America/New_York", .time = 4_108_690_800, .utoff = -14_400, .is_dst = true },
    .{ .zone = "Europe/London", .time = 1_774_745_999, .utoff = 0, .is_dst = false },
    .{ .zone = "Europe/London", .time = 1_774_746_000, .utoff = 3600, .is_dst = true },
    // Nuuk changes at -1:00 on Sunday, Saturday 23:00 local, the same second as Europe.
    .{ .zone = "America/Nuuk", .time = 1_774_745_999, .utoff = -7200, .is_dst = false },
    .{ .zone = "America/Nuuk", .time = 1_774_746_000, .utoff = -3600, .is_dst = true },
    // Jerusalem changes at 26:00 on the fourth Thursday of March.
    .{ .zone = "Asia/Jerusalem", .time = 1_774_569_599, .utoff = 7200, .is_dst = false },
    .{ .zone = "Asia/Jerusalem", .time = 1_774_569_600, .utoff = 10_800, .is_dst = true },
    // Gaza in 2090, from its footer's 50:00 changes.
    .{ .zone = "Asia/Gaza", .time = 3_794_083_199, .utoff = 7200, .is_dst = false },
    .{ .zone = "Asia/Gaza", .time = 3_794_083_200, .utoff = 10_800, .is_dst = true },
    .{ .zone = "Asia/Gaza", .time = 3_812_828_399, .utoff = 10_800, .is_dst = true },
    .{ .zone = "Asia/Gaza", .time = 3_812_828_400, .utoff = 7200, .is_dst = false },
    // Lord Howe moves its clocks by half an hour.
    .{ .zone = "Australia/Lord_Howe", .time = 1_791_041_399, .utoff = 37_800, .is_dst = false },
    .{ .zone = "Australia/Lord_Howe", .time = 1_791_041_400, .utoff = 39_600, .is_dst = true },
    // Dublin's standard time is summer's; winter's GMT is its daylight saving type.
    .{ .zone = "Europe/Dublin", .time = 1_782_864_000, .utoff = 3600, .is_dst = false },
    .{ .zone = "Europe/Dublin", .time = 1_767_225_600, .utoff = 0, .is_dst = true },
};

test "tz: offsets across daylight saving changes" {
    var zone: Zone = undefined;
    for (cases) |case| {
        try load(case.zone, &zone);
        const local_type = try convert.localType(&zone, case.time);
        testing.expectEqual(LocalType{ .utoff = case.utoff, .is_dst = case.is_dst }, local_type) catch |err| {
            std.debug.print("{s} at {d}\n", .{ case.zone, case.time });
            return err;
        };
    }
}

test "tz: local to UTC, once, twice, never, and past midnight" {
    var zone: Zone = undefined;
    try load("America/New_York", &zone);
    // 2026-03-08 02:30 never happens: clocks go from 02:00 to 03:00 at 07:00 UTC.
    try testing.expectEqual(Local{ .skipped = .{ .change = 1_772_953_200 } }, try convert.toUtc(&zone, 1_772_937_000));
    // 2026-11-01 01:30 happens at 05:30 and again at 06:30 UTC.
    try testing.expectEqual(
        Local{ .repeated = .{ .earlier = 1_793_511_000, .later = 1_793_514_600 } },
        try convert.toUtc(&zone, 1_793_496_600),
    );
    // 2026-12-31 23:30 is 2027-01-01 04:30 UTC, the next day.
    try testing.expectEqual(Local{ .unique = 1_798_777_800 }, try convert.toUtc(&zone, 1_798_759_800));
    // The second before and after the gap.
    try testing.expectEqual(Local{ .unique = 1_772_953_199 }, try convert.toUtc(&zone, 1_772_935_199));
    try testing.expectEqual(Local{ .unique = 1_772_953_200 }, try convert.toUtc(&zone, 1_772_938_800));

    // The same in 1990, from the transition table.
    try testing.expectEqual(Local{ .skipped = .{ .change = 638_953_200 } }, try convert.toUtc(&zone, 638_937_000));
    try testing.expectEqual(
        Local{ .repeated = .{ .earlier = 657_091_800, .later = 657_095_400 } },
        try convert.toUtc(&zone, 657_077_400),
    );

    // Ojinaga's footer takes over the second after its last transition, with a different
    // offset (see the first test): 2022-10-30 03:30 local reads as CDT, 08:30 UTC.
    try load("America/Ojinaga", &zone);
    try testing.expectEqual(Local{ .unique = 1_667_118_600 }, try convert.toUtc(&zone, 1_667_100_600));

    try load("Australia/Lord_Howe", &zone);
    // 2026-10-04 02:15 never happens: clocks go from 02:00 to 02:30.
    try testing.expectEqual(Local{ .skipped = .{ .change = 1_791_041_400 } }, try convert.toUtc(&zone, 1_791_080_100));

    try load("Asia/Kolkata", &zone);
    try testing.expectEqual(Local{ .unique = 1_798_740_000 }, try convert.toUtc(&zone, 1_798_759_800));
}

test "tz: refused times and names" {
    var zone: Zone = undefined;
    try testing.expectError(error.ZoneUnknown, load("Mars/Olympus_Mons", &zone));
    try load("Europe/Berlin", &zone);
    try testing.expectError(error.TimeOutOfRange, convert.localType(&zone, civil.time_min - 1));
    try testing.expectError(error.TimeOutOfRange, convert.localType(&zone, civil.time_max + 1));
    _ = try convert.localType(&zone, civil.time_min);
    _ = try convert.localType(&zone, civil.time_max);
    try testing.expectError(error.TimeOutOfRange, convert.toUtc(&zone, civil.time_min));
    try testing.expectError(error.TimeOutOfRange, convert.toUtc(&zone, civil.time_max));
    const window: i64 = 93_600;
    try testing.expectError(error.TimeOutOfRange, convert.toUtc(&zone, civil.time_min + window - 1));
    try testing.expectError(error.TimeOutOfRange, convert.toUtc(&zone, civil.time_max - window + 1));
    _ = try convert.toUtc(&zone, civil.time_min + window);
    _ = try convert.toUtc(&zone, civil.time_max - window);
}

test "tz: minuteText writes 16 bytes at both ends of the calendar" {
    var out: [32]u8 = undefined;
    try std.testing.expectEqualStrings("2026-12-31 04:05", minuteText(&out, null, 1_798_689_900));
    const first = minuteText(&out, null, std.math.minInt(i64));
    try std.testing.expectEqual(@as(usize, minute_text_size), first.len);
    try std.testing.expectEqual(@as(usize, minute_text_size), minuteText(&out, null, std.math.maxInt(i64)).len);
}
