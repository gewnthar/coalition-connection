//! Unchanged answers (roadmap core 25): when a stored read expires, and the table that
//! remembers each read.
//!
//! The client never keeps a body. A caller stores what it parsed, and beside it one row
//! of `esi_reads` (migration 11) with the answer's ETag, Expires, Last-Modified and, for a
//! paged route's first page, X-Pages. It writes that row in the same statement as its own
//! rows, as src/mail/queue.zig's insertText writes a message, so an ETag never vouches
//! for rows that weren't stored. Its next request carries the ETag and the Expires back
//! (src/esi/route.zig, src/esi/queue.zig); a 304 then says that what it stored still
//! stands.
//!
//! ESI bans apps that ask again before Expires, so `expiresAt` turns the header into the
//! time to store: an Expires more than `esi_expires_ahead_max_s` ahead counts as that far,
//! and one that is missing or can't be read counts as `esi_expires_default_s`.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const route = @import("route.zig");

pub const expires_ahead_max_s: i64 = constants.esi_expires_ahead_max_s;
pub const expires_default_s: i64 = constants.esi_expires_default_s;

/// The latest time `httpDate` reads: the last second of year 9999.
pub const date_max: i64 = 253_402_300_799;

pub const DateError = error{
    /// The text is not an IMF-fixdate, such as "Sun, 06 Nov 1994 08:49:37 GMT", or names
    /// a day, hour, minute or second that doesn't exist, or a year before 1970.
    DateInvalid,
};

/// Reads an IMF-fixdate (RFC 9110, 5.6.7), the only form ESI sends, as Unix seconds.
pub fn httpDate(text: []const u8) DateError!i64 {
    if (text.len != 29) return error.DateInvalid;
    if (text[3] != ',' or text[4] != ' ' or text[7] != ' ' or text[11] != ' ') return error.DateInvalid;
    if (text[16] != ' ' or text[19] != ':' or text[22] != ':') return error.DateInvalid;
    if (!std.mem.eql(u8, text[25..29], " GMT")) return error.DateInvalid;
    _ = indexOf(&day_names, text[0..3]) orelse return error.DateInvalid;
    const month = (indexOf(&month_names, text[8..11]) orelse return error.DateInvalid) + 1;
    const day = try number(text[5..7]);
    const year = try number(text[12..16]);
    const hour = try number(text[17..19]);
    const minute = try number(text[20..22]);
    const second = try number(text[23..25]);
    if (year < 1970 or hour > 23 or minute > 59 or second > 59) return error.DateInvalid;
    if (day < 1 or day > daysIn(year, month)) return error.DateInvalid;
    const days = daysFromCivil(year, month, day);
    const seconds = days * std.time.s_per_day + hour * 3600 + minute * 60 + second;
    assert(seconds >= 0);
    assert(seconds <= date_max);
    return seconds;
}

const day_names = [_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

fn indexOf(comptime names: []const []const u8, text: []const u8) ?i64 {
    assert(text.len == 3);
    assert(names[0].len == 3);
    for (names, 0..) |name, index| {
        if (std.mem.eql(u8, name, text)) return @intCast(index);
    }
    return null;
}

/// Reads two or four ASCII digits.
fn number(text: []const u8) DateError!i64 {
    assert(text.len == 2 or text.len == 4);
    var value: i64 = 0;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return error.DateInvalid;
        value = value * 10 + (byte - '0');
    }
    assert(@mod(value, 10) == text[text.len - 1] - '0');
    return value;
}

fn daysIn(year: i64, month: i64) i64 {
    assert(month >= 1 and month <= 12);
    assert(year >= 1970);
    const leap = (@mod(year, 4) == 0 and @mod(year, 100) != 0) or @mod(year, 400) == 0;
    const lengths = [12]i64{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    return lengths[@intCast(month - 1)];
}

/// Days from 1970-01-01 to the date: Howard Hinnant's days_from_civil, with no loop.
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    assert(year >= 1970 and year <= 9999);
    assert(day >= 1 and day <= 31);
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const year_of_era = y - era * 400;
    const shifted_month = if (month > 2) month - 3 else month + 9;
    const day_of_year = @divFloor(153 * shifted_month + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    return era * 146_097 + day_of_era - 719_468;
}

/// The Expires to store for an answer read at `wall` (Unix seconds): the header's time,
/// at most `expires_ahead_max_s` ahead; `expires_default_s` ahead when it is missing or
/// can't be read. A time already past stands: the next read may go at once.
/// Any wall clock is taken, even one far off: the sums saturate.
pub fn expiresAt(header: ?[]const u8, wall: i64) i64 {
    const fallback = wall +| expires_default_s;
    const read: ?i64 = if (header) |text| (httpDate(text) catch null) else null;
    const result = if (read) |at| @min(at, wall +| expires_ahead_max_s) else fallback;
    assert(result <= wall +| expires_ahead_max_s);
    assert(read != null or result == fallback);
    return result;
}

/// Migration 11: one row per stored read, by route (`route.Route`'s number), subject (a
/// character's, corporation's or alliance's ID; 0 on a public route) and page (0 on a
/// route that isn't paged). `pages` is page 1's X-Pages, so a 304 for page 1 still says
/// how many pages the stored read has; 0 on other rows.
pub const schema_sql = std.fmt.comptimePrint(
    \\CREATE TABLE esi_reads (
    \\    route int2 NOT NULL CHECK (route BETWEEN 0 AND {d}),
    \\    subject int8 NOT NULL CHECK (subject BETWEEN 0 AND {d}),
    \\    page int2 NOT NULL CHECK (page BETWEEN 0 AND {d}),
    \\    etag text CHECK (octet_length(etag) BETWEEN 1 AND {d}),
    \\    expires_at timestamptz NOT NULL,
    \\    last_modified timestamptz,
    \\    pages int2 NOT NULL DEFAULT 0 CHECK (pages BETWEEN 0 AND {d}),
    \\    read_at timestamptz NOT NULL DEFAULT now(),
    \\    PRIMARY KEY (route, subject, page)
    \\);
, .{ route_number_max, route.id_max, route.pages_max, route.etag_size_max, route.pages_max });

/// The highest route number a stored read may name: fixed by migration 11, whose SQL may
/// never change. Routes added after it keep no reads here (POST /universe/names), or are
/// let in by a migration of their own (last time in game, migration 19 in
/// src/esi/online.zig).
const route_number_max: u8 = @backingInt(route.Route.wallet_journal);

comptime {
    // The rows name routes by number: the numbers must be dense from 0.
    for (std.enums.values(route.Route), 0..) |r, index| assert(@backingInt(r) == index);
    assert(route_number_max == 6 and @backingInt(route.Route.names) > route_number_max);
    assert(expires_default_s <= expires_ahead_max_s);
}

const testing = std.testing;

test "cache: an IMF-fixdate reads as Unix seconds" {
    try testing.expectEqual(@as(i64, 784_111_777), try httpDate("Sun, 06 Nov 1994 08:49:37 GMT"));
    try testing.expectEqual(@as(i64, 0), try httpDate("Thu, 01 Jan 1970 00:00:00 GMT"));
    try testing.expectEqual(@as(i64, 951_782_400), try httpDate("Tue, 29 Feb 2000 00:00:00 GMT"));
    try testing.expectEqual(@as(i64, 1_798_070_399), try httpDate("Wed, 23 Dec 2026 23:59:59 GMT"));
    try testing.expectEqual(date_max, try httpDate("Fri, 31 Dec 9999 23:59:59 GMT"));
}

test "cache: anything but an IMF-fixdate is refused by name" {
    const bad = [_][]const u8{
        "",
        "Sun, 06 Nov 1994 08:49:37 UTC",
        "Sunday, 06-Nov-94 08:49:37 GMT",
        "Sun Nov  6 08:49:37 1994",
        "Sun, 06 Nov 1994 08:49:37 GMT ",
        "Xyz, 06 Nov 1994 08:49:37 GMT",
        "Sun, 06 Noo 1994 08:49:37 GMT",
        "Sun, 6x Nov 1994 08:49:37 GMT",
        "Sun, 00 Nov 1994 08:49:37 GMT",
        "Sun, 31 Nov 1994 08:49:37 GMT",
        "Sun, 29 Feb 1900 08:49:37 GMT",
        "Sun, 29 Feb 2100 08:49:37 GMT",
        "Sun, 06 Nov 1969 08:49:37 GMT",
        "Sun, 06 Nov 1994 24:00:00 GMT",
        "Sun, 06 Nov 1994 23:60:00 GMT",
        "Sun, 06 Nov 1994 23:59:60 GMT",
        "Sun, 06 Nov 1994 08:49:37+GMT",
        "Sun; 06 Nov 1994 08:49:37 GMT",
        "Sun, 06 Nov 1994 08-49:37 GMT",
    };
    for (bad) |text| try testing.expectError(error.DateInvalid, httpDate(text));
    try testing.expectEqual(@as(i64, 951_868_800), try httpDate("Wed, 01 Mar 2000 00:00:00 GMT"));
}

test "cache: Expires is believed up to a day ahead, and missing or unread counts as a minute" {
    const wall = try httpDate("Wed, 23 Dec 2026 12:00:00 GMT");
    try testing.expectEqual(wall + 300, expiresAt("Wed, 23 Dec 2026 12:05:00 GMT", wall));
    try testing.expectEqual(wall - 60, expiresAt("Wed, 23 Dec 2026 11:59:00 GMT", wall));
    try testing.expectEqual(wall + expires_ahead_max_s, expiresAt("Thu, 24 Dec 2026 12:00:00 GMT", wall));
    try testing.expectEqual(wall + expires_ahead_max_s, expiresAt("Thu, 24 Dec 2026 12:00:01 GMT", wall));
    try testing.expectEqual(wall + expires_ahead_max_s, expiresAt("Fri, 31 Dec 9999 23:59:59 GMT", wall));
    try testing.expectEqual(wall + expires_default_s, expiresAt(null, wall));
    try testing.expectEqual(wall + expires_default_s, expiresAt("0", wall));
    try testing.expectEqual(wall + expires_default_s, expiresAt("Wed, 23 Dec 2026 12:05:00 UTC", wall));
    // A wall clock far off saturates instead of overflowing.
    try testing.expectEqual(std.math.maxInt(i64), expiresAt(null, std.math.maxInt(i64)));
    try testing.expectEqual(@as(i64, 0), expiresAt("Thu, 01 Jan 1970 00:00:00 GMT", std.math.maxInt(i64)));
    try testing.expectEqual(std.math.minInt(i64) + expires_default_s, expiresAt(null, std.math.minInt(i64)));
}

test "cache: the table bounds every column the client bounds" {
    try testing.expect(std.mem.find(u8, schema_sql, "PRIMARY KEY (route, subject, page)") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "BETWEEN 1 AND 128") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "page BETWEEN 0 AND 512") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "subject BETWEEN 0 AND 2147483647") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "route BETWEEN 0 AND 6") != null);
}
