//! The time zones built into the binary: every zone in IANA's zone.tab, plus UTC, compiled
//! by tools/tz_data.sh from the release named in data/zones.txt and embedded here.
//!
//! Job:
//!   Find a zone's TZif bytes by its IANA name, such as `Europe/Berlin`.
//!
//! Inputs:
//!   data/zones.txt: comment lines starting with `#`, then one name per line in byte order,
//!   each naming a file under data/.
//!
//! Outputs:
//!   `names` and `find`. The list is checked at compile time: sorted, no duplicates, no
//!   empty or overlong names.

const std = @import("std");
const assert = std.debug.assert;

pub const name_size_max: u32 = 64;
const list = @embedFile("data/zones.txt");
/// Branches the compile-time walk of the list may take, about 30 per byte.
const eval_branch_quota: u32 = 400_000;

pub const Entry = struct {
    name: []const u8,
    bytes: []const u8,
};

pub const count: u32 = countNames();
pub const entries: [count]Entry = buildEntries();

fn countNames() u32 {
    @setEvalBranchQuota(eval_branch_quota);
    assert(list.len > 0);
    assert(list[list.len - 1] == '\n');
    var names: u32 = 0;
    var lines = std.mem.splitScalar(u8, list[0 .. list.len - 1], '\n');
    while (lines.next()) |line| {
        if (line.len > 0 and line[0] == '#') continue;
        names += 1;
    }
    return names;
}

fn buildEntries() [count]Entry {
    @setEvalBranchQuota(eval_branch_quota);
    assert(count > 0);
    var result: [count]Entry = undefined;
    var index: u32 = 0;
    var lines = std.mem.splitScalar(u8, list[0 .. list.len - 1], '\n');
    while (lines.next()) |line| {
        if (line.len > 0 and line[0] == '#') continue;
        if (line.len == 0 or line.len > name_size_max) @compileError("zone name empty or too long: " ++ line);
        if (std.mem.find(u8, line, "..") != null) @compileError("zone name leaves data/: " ++ line);
        if (index > 0 and std.mem.order(u8, result[index - 1].name, line) != .lt) {
            @compileError("zones.txt out of order at " ++ line);
        }
        result[index] = .{ .name = line, .bytes = @embedFile("data/" ++ line) };
        index += 1;
    }
    assert(index == count);
    return result;
}

/// The TZif bytes of the zone named `name`, or null when the app carries no such zone.
pub fn find(name: []const u8) ?[]const u8 {
    assert(count >= 1);
    if (name.len == 0 or name.len > name_size_max) return null;
    var low: u32 = 0;
    var high: u32 = count;
    // Invariant: the name, if present, is in [low, high). Each round halves the range.
    var rounds: u32 = 0;
    while (low < high) : (rounds += 1) {
        assert(rounds <= 32);
        const middle = low + (high - low) / 2;
        switch (std.mem.order(u8, entries[middle].name, name)) {
            .eq => return entries[middle].bytes,
            .lt => low = middle + 1,
            .gt => high = middle,
        }
    }
    return null;
}

const testing = std.testing;

test "zones: every listed zone is found, and names outside the list are not" {
    try testing.expectEqual(@as(u32, 419), count);
    for (entries) |entry| {
        const bytes = find(entry.name) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(entry.bytes.ptr, bytes.ptr);
        try testing.expect(std.mem.startsWith(u8, bytes, "TZif"));
    }
    try testing.expect(find("UTC") != null);
    try testing.expect(find("America/Nuuk") != null);
    try testing.expect(find("Asia/Gaza") != null);
    try testing.expect(find("") == null);
    try testing.expect(find("utc") == null);
    try testing.expect(find("Europe/Berlin ") == null);
    try testing.expect(find("Africa/Abidja") == null);
    try testing.expect(find("Pacific/Zzz") == null);
    // Links (US/Eastern) and zones outside zone.tab (EST5EDT) aren't carried.
    try testing.expect(find("US/Eastern") == null);
    try testing.expect(find("EST5EDT") == null);
    const long: [name_size_max + 1]u8 = @splat('A');
    try testing.expect(find(&long) == null);
}
