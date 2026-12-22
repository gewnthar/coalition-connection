//! Groups (roadmap core 28): who may join, ask, decide and see, and what a group's name,
//! description and a request's note may hold.
//!
//! Job:
//!   Decide, as pure functions, what one person may do to one group. A group is one of
//!   three kinds: open (any logged-in pilot joins at once), request (a pilot asks, and a
//!   leader of that group or a holder of the groups permission approves or refuses) and
//!   hidden (never listed to people outside it, nobody can ask, and only the groups
//!   permission adds people). A person stands to a group as an outsider, as someone
//!   asking to join, as a member or as one of its leaders. A group may have no leader:
//!   the groups permission still covers it.
//!
//!   The rules answer whether an action is allowed, not whether it changes anything:
//!   joining a group one is already in is allowed and changes nothing, as is cancelling
//!   a request that was never made. The statements that change groups
//!   (src/storage/groups.zig) make the same checks in SQL, in the statement that makes
//!   the change, so a leader who lost the role a moment ago is refused.
//!
//!   A name is valid UTF-8 of 1 to `name_size_max` bytes once its outer spaces are
//!   trimmed; a description or a note is the same, but of at most `text_size_max` bytes
//!   and possibly empty. All three refuse the characters an account label refuses
//!   (src/users/label.zig): control characters, the line and paragraph separators and
//!   the bidirectional formatting characters.
//!
//! Inputs:
//!   A group's kind, how the person stands to it, whether they hold the groups permission;
//!   text from a form or read back from Postgres.
//!
//! Outputs:
//!   Yes or no for each action; `Name` and `Text`, or a named error.
//!
//! Limits (src/constants.zig): group_name_size_max, group_text_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const label = @import("../users/label.zig");

pub const name_size_max: u32 = constants.group_name_size_max;
pub const text_size_max: u32 = constants.group_text_size_max;

comptime {
    // Each length fits the u8 that keeps it.
    assert(name_size_max > 0 and name_size_max <= std.math.maxInt(u8));
    assert(text_size_max > 0 and text_size_max <= std.math.maxInt(u8));
}

/// A group's kind, stored as its name.
pub const Kind = enum(u8) {
    open,
    request,
    hidden,

    /// The kind `text` names, as stored; null for any other text.
    pub fn parse(text: []const u8) ?Kind {
        assert(text.len <= constants.http_request_size_max);
        var found: ?Kind = null;
        inline for (comptime std.enums.values(Kind)) |kind| {
            if (std.mem.eql(u8, text, @tagName(kind))) found = kind;
        }
        assert(found == null or std.mem.eql(u8, text, @tagName(found.?)));
        return found;
    }
};

/// How one person stands to one group.
pub const Standing = enum(u8) {
    outsider,
    /// Has a waiting request to join.
    asking,
    member,
    /// A member marked as one of the group's leaders.
    leader,
};

/// The person acting: how they stand to the group, and whether they hold the groups
/// permission, which covers every group.
pub const Viewer = struct {
    standing: Standing,
    admin: bool,
};

/// What a person may try to do to a group.
pub const Act = enum(u8) {
    /// See it in lists: a hidden group shows only to its members and to holders of the
    /// groups permission.
    see,
    /// Join at once: only an open group. Joining clears the person's own waiting request;
    /// joining a group they are in changes nothing.
    join,
    /// Ask to join: a request group they are not in. Asking again changes nothing.
    ask,
    /// Cancel their own request, or leave: always, on their own behalf; with nothing to
    /// cancel or leave, nothing changes. A leader who leaves is no longer a leader.
    withdraw,
    /// Approve or refuse a request: a leader of that group or a holder of the groups
    /// permission; never in a hidden group, where nobody can ask.
    decide,
    /// Remove a member: a holder of the groups permission anyone, a leader of that group
    /// only members who aren't leaders.
    remove,
    /// Create, edit or delete a group, add people to one, give or take leadership: only a
    /// holder of the groups permission.
    manage,
};

/// Whether `viewer` may `act` on a group of `kind`. `target` is how the person removed
/// stands to the group, given for `remove` and only for it.
pub fn allows(act: Act, kind: Kind, viewer: Viewer, target: ?Standing) bool {
    assert((act == .remove) == (target != null));
    const in_group = viewer.standing == .member or viewer.standing == .leader;
    const leader = viewer.standing == .leader;
    const result = switch (act) {
        .see => kind != .hidden or viewer.admin or in_group,
        .join => kind == .open,
        .ask => kind == .request and !in_group,
        .withdraw => true,
        .decide => kind != .hidden and (viewer.admin or leader),
        .remove => viewer.admin or (leader and target.? != .leader),
        .manage => viewer.admin,
    };
    // Nobody outside the permission brings people into a hidden group or changes another
    // person's place in it but its leaders, and nobody acts on a group without standing in
    // it but by the permission, except to see it, join, ask or withdraw.
    assert(!result or kind != .hidden or viewer.admin or act == .see or act == .withdraw or act == .remove);
    assert(!result or viewer.admin or leader or act == .see or act == .join or act == .ask or act == .withdraw);
    return result;
}

pub const TextError = error{
    /// Text that isn't valid UTF-8.
    TextNotUtf8,
    /// More bytes than allowed once trimmed.
    TextTooLong,
    /// A name that is empty once trimmed.
    NameEmpty,
    /// A control or bidirectional formatting character.
    TextCharacterRefused,
};

/// Text of at most `size_max` bytes, its outer spaces trimmed; a length of 0 is empty.
pub fn Bounded(comptime size_max: u32) type {
    comptime assert(size_max > 0 and size_max <= std.math.maxInt(u8));
    return struct {
        const Self = @This();
        pub const bytes_max = size_max;

        bytes: [size_max]u8 = undefined,
        len: u8 = 0,

        pub fn slice(self: *const Self) []const u8 {
            assert(self.len <= size_max);
            assert(self.len == 0 or (self.bytes[0] != ' ' and self.bytes[self.len - 1] != ' '));
            return self.bytes[0..self.len];
        }
    };
}

/// A group's name: 1 to `name_size_max` bytes.
pub const Name = Bounded(name_size_max);
/// A group's description or a request's note: up to `text_size_max` bytes, maybe empty.
pub const Text = Bounded(text_size_max);

/// The name `text` names, trimmed and checked.
pub fn parseName(text: []const u8) TextError!Name {
    const name = try parseBounded(Name, text);
    if (name.len == 0) return error.NameEmpty;
    assert(name.len <= name_size_max);
    assert(name.slice().len > 0);
    return name;
}

/// The description or note `text` names, trimmed and checked; empty is allowed.
pub fn parseText(text: []const u8) TextError!Text {
    const parsed = try parseBounded(Text, text);
    assert(parsed.len <= text_size_max);
    assert(parsed.len <= text.len);
    return parsed;
}

fn parseBounded(comptime T: type, text: []const u8) TextError!T {
    if (!std.unicode.utf8ValidateSlice(text)) return error.TextNotUtf8;
    const trimmed = std.mem.trim(u8, text, " ");
    if (trimmed.len > T.bytes_max) return error.TextTooLong;
    var view = std.unicode.Utf8View.initUnchecked(trimmed).iterator();
    var count: u32 = 0;
    while (view.nextCodepoint()) |code_point| : (count += 1) {
        assert(count < trimmed.len); // Each code point takes at least one byte.
        if (label.refused(code_point)) return error.TextCharacterRefused;
    }
    var result: T = .{ .len = @intCast(trimmed.len) };
    @memcpy(result.bytes[0..trimmed.len], trimmed);
    assert(count <= trimmed.len);
    assert(std.mem.eql(u8, result.slice(), trimmed));
    return result;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// `count` copies of `unit`, for tests.
fn repeat(comptime unit: []const u8, comptime count: u32) []const u8 {
    comptime assert(count > 0);
    comptime assert(unit.len > 0);
    const result = comptime filled: {
        var bytes: [unit.len * count]u8 = undefined;
        for (0..count) |index| @memcpy(bytes[index * unit.len ..][0..unit.len], unit);
        break :filled bytes;
    };
    return &result;
}

/// The rules written a second way, as the roadmap states them, kind by kind: who may.
fn modelAllows(act: Act, kind: Kind, standing: Standing, admin: bool, target: ?Standing) bool {
    const in_group = standing == .member or standing == .leader;
    const leader = standing == .leader;
    return switch (kind) {
        .open => switch (act) {
            .see, .join, .withdraw => true,
            .ask => false,
            .decide => admin or leader,
            .remove => admin or (leader and target.? != .leader),
            .manage => admin,
        },
        .request => switch (act) {
            .see, .withdraw => true,
            .join => false,
            .ask => standing == .outsider or standing == .asking,
            .decide => admin or leader,
            .remove => admin or (leader and target.? != .leader),
            .manage => admin,
        },
        .hidden => switch (act) {
            .see => admin or in_group,
            .withdraw => true,
            .join, .ask, .decide => false,
            .remove => admin or (leader and target.? != .leader),
            .manage => admin,
        },
    };
}

test "groups: every rule agrees with the model for every kind, standing, permission and target" {
    var checked: u32 = 0;
    for (std.enums.values(Act)) |act| {
        for (std.enums.values(Kind)) |kind| {
            for (std.enums.values(Standing)) |standing| {
                for ([_]bool{ false, true }) |admin| {
                    for (std.enums.values(Standing)) |target| {
                        const whom: ?Standing = if (act == .remove) target else null;
                        const viewer: Viewer = .{ .standing = standing, .admin = admin };
                        try testing.expectEqual(modelAllows(act, kind, standing, admin, whom), allows(act, kind, viewer, whom));
                        checked += 1;
                    }
                }
            }
        }
    }
    try testing.expectEqual(@as(u32, 7 * 3 * 4 * 2 * 4), checked);
}

test "groups: a hidden group takes no one but by the permission, and a leader decides only their own" {
    const outsider: Viewer = .{ .standing = .outsider, .admin = false };
    const member: Viewer = .{ .standing = .member, .admin = false };
    const leader: Viewer = .{ .standing = .leader, .admin = false };
    const admin: Viewer = .{ .standing = .outsider, .admin = true };
    try testing.expect(!allows(.see, .hidden, outsider, null) and allows(.see, .hidden, member, null));
    try testing.expect(!allows(.join, .hidden, outsider, null) and !allows(.ask, .hidden, outsider, null));
    try testing.expect(!allows(.decide, .hidden, admin, null));
    try testing.expect(allows(.manage, .hidden, admin, null) and !allows(.manage, .open, leader, null));
    try testing.expect(allows(.decide, .request, leader, null) and !allows(.decide, .request, member, null));
    try testing.expect(allows(.remove, .open, leader, .member) and !allows(.remove, .open, leader, .leader));
    try testing.expect(allows(.remove, .hidden, admin, .leader) and !allows(.remove, .open, member, .member));
    try testing.expect(!allows(.ask, .request, .{ .standing = .member, .admin = true }, null));
    try testing.expect(allows(.join, .open, .{ .standing = .asking, .admin = false }, null));
}

test "groups: kinds parse from their stored names and nothing else" {
    try testing.expectEqual(@as(?Kind, .open), Kind.parse("open"));
    try testing.expectEqual(@as(?Kind, .request), Kind.parse("request"));
    try testing.expectEqual(@as(?Kind, .hidden), Kind.parse("hidden"));
    for ([_][]const u8{ "", "Open", "open ", "hide", "requests" }) |text| {
        try testing.expectEqual(@as(?Kind, null), Kind.parse(text));
    }
}

test "groups: a name is trimmed, 1 to its longest, and refuses what a label refuses" {
    try testing.expectEqualStrings("Capital pilots", (try parseName("  Capital pilots ")).slice());
    try testing.expectError(error.NameEmpty, parseName(""));
    try testing.expectError(error.NameEmpty, parseName("   "));
    const longest = repeat("\u{1F680}", name_size_max / 4);
    try testing.expectEqual(@as(u8, name_size_max), (try parseName(longest)).len);
    try testing.expectEqual(@as(u8, name_size_max), (try parseName(repeat("a", name_size_max))).len);
    try testing.expectError(error.TextTooLong, parseName(repeat("a", name_size_max + 1)));
    try testing.expectError(error.TextTooLong, parseName(comptime repeat("\u{1F680}", name_size_max / 4) ++ "a"));
    try testing.expectError(error.TextNotUtf8, parseName("bad \xff byte"));
    for ([_][]const u8{ "line\nbreak", "tab\there", "\u{202E}reversed", "\u{2066}isolate", "del\x7f", "\u{2028}" }) |text| {
        try testing.expectError(error.TextCharacterRefused, parseName(text));
    }
    // Not UTF-8 is named before too long, and too long before a refused character.
    try testing.expectError(error.TextNotUtf8, parseName(repeat("\xff", name_size_max + 1)));
    try testing.expectError(error.TextTooLong, parseName(repeat("\n", name_size_max + 1)));
}

test "groups: a description or note may be empty, and is at most its longest" {
    try testing.expectEqual(@as(u8, 0), (try parseText("")).len);
    try testing.expectEqual(@as(u8, 0), (try parseText("    ")).len);
    try testing.expectEqualStrings("Ore and moons", (try parseText(" Ore and moons  ")).slice());
    try testing.expectEqual(@as(u8, text_size_max), (try parseText(repeat("a", text_size_max))).len);
    try testing.expectEqual(@as(u8, text_size_max), (try parseText(repeat("\u{1F680}", text_size_max / 4))).len);
    try testing.expectError(error.TextTooLong, parseText(repeat("a", text_size_max + 1)));
    try testing.expectError(error.TextNotUtf8, parseText("\xc3"));
    try testing.expectError(error.TextCharacterRefused, parseText("a\x00b"));
}
