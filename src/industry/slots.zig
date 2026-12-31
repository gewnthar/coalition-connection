//! Industry slots and planets (roadmap core 86): how many a character's skills allow, what
//! kind of slot a job holds, and which skill level would add one next.
//!
//!   A character has 1 manufacturing slot plus one a level of Mass Production and of
//!   Advanced Mass Production; science slots go by Laboratory Operation and Advanced
//!   Laboratory Operation, reaction slots by Mass Reactions and Advanced Mass Reactions,
//!   each to 11 at most. Planets are 1 plus a level of Interplanetary Consolidation, 6 at
//!   most. The skills' IDs are in by_hand.zig.
//!
//!   A job's activity, as ESI's industry jobs route numbers it (the static data's
//!   ramActivities): 1 is manufacturing, 9 and 11 reactions, and 3, 4, 5, 7 and 8 (time and
//!   material research, copying, reverse engineering, invention) science. Any other number
//!   is unknown: counted and named apart, never dropped.
//!
//! Inputs:
//!   Active skill levels, 0 to 5, in by_hand.slot_skills' order; activity numbers.
//!
//! Outputs:
//!   Slots available, a job's class, and the next skill level that adds a slot.

const std = @import("std");
const assert = std.debug.assert;
const by_hand = @import("by_hand.zig");

/// A skill's highest level.
pub const level_max: u8 = 5;
/// The most slots of one kind: 1 and two skills at their highest level.
pub const slots_ceiling: u8 = 1 + 2 * level_max;
/// The most planets: 1 and one skill at its highest level.
pub const planets_ceiling: u8 = 1 + level_max;
/// Active levels of by_hand.slot_skills, in that order.
pub const Levels = [by_hand.slot_skills.len]u8;

/// What a meter counts: three kinds of slot and planets.
pub const Meter = enum(u8) {
    manufacturing,
    science,
    reactions,
    planets,

    pub fn label(meter: Meter) []const u8 {
        return meter_labels[@backingInt(meter)];
    }

    /// The index in by_hand.slot_skills of the skill that adds the first slots: each meter's
    /// two skills stand together, in the meters' order.
    fn basic(meter: Meter) u8 {
        return 2 * @as(u8, @backingInt(meter));
    }

    /// The index of the advanced skill, or null for planets, which have none.
    fn advanced(meter: Meter) ?u8 {
        return if (meter == .planets) null else meter.basic() + 1;
    }

    pub fn ceiling(meter: Meter) u8 {
        return if (meter == .planets) planets_ceiling else slots_ceiling;
    }
};

pub const meters = std.enums.values(Meter);
const meter_labels = [_][]const u8{ "Manufacturing", "Science", "Reactions", "Planets" };

/// The class of slot a job holds, or unknown.
pub const Class = enum(u8) { manufacturing, science, reactions, unknown };

pub const classes = std.enums.values(Class);

comptime {
    // A known class and its meter share a number, so a class names its meter.
    for (classes[0 .. classes.len - 1], meters[0 .. classes.len - 1]) |class, meter| assert(@backingInt(class) == @backingInt(meter));
    assert(std.mem.eql(u8, by_hand.slot_skills[0].name, "Mass Production"));
    assert(std.mem.eql(u8, by_hand.slot_skills[6].name, "Interplanetary Consolidation"));
    assert(std.mem.eql(u8, by_hand.slot_skills[2 * @backingInt(Meter.reactions)].name, "Mass Reactions"));
    assert(meter_labels.len == meters.len);
}

/// The activities, as ESI numbers them, that each known class holds.
pub const manufacturing_activities = [_]u16{1};
pub const science_activities = [_]u16{ 3, 4, 5, 7, 8 };
pub const reaction_activities = [_]u16{ 9, 11 };

/// The class of slot activity `activity` holds.
pub fn classOf(activity: u16) Class {
    const result: Class = for (manufacturing_activities) |known| {
        if (known == activity) break .manufacturing;
    } else for (science_activities) |known| {
        if (known == activity) break .science;
    } else for (reaction_activities) |known| {
        if (known == activity) break .reactions;
    } else .unknown;
    assert(result != .manufacturing or activity == 1);
    assert(result != .unknown or (activity != 1 and activity != 9));
    return result;
}

/// The slots or planets that `levels` allow for `meter`.
pub fn available(meter: Meter, levels: *const Levels) u8 {
    for (levels) |level| assert(level <= level_max);
    const extra = if (meter.advanced()) |at| levels[at] else 0;
    const result = 1 + levels[meter.basic()] + extra;
    assert(result >= 1 and result <= meter.ceiling());
    return result;
}

/// A skill level to train: by_hand.slot_skills[skill] at `level`.
pub const Next = struct { skill: u8, level: u8 };

/// The skill level that adds the next slot or planet, or null at the ceiling. The basic
/// skill comes first: it trains faster, and the advanced one needs it.
pub fn next(meter: Meter, levels: *const Levels) ?Next {
    const basic = meter.basic();
    assert(levels[basic] <= level_max);
    const result: ?Next = if (levels[basic] < level_max)
        .{ .skill = basic, .level = levels[basic] + 1 }
    else if (meter.advanced()) |at|
        (if (levels[at] < level_max) Next{ .skill = at, .level = levels[at] + 1 } else null)
    else
        null;
    assert((result == null) == (available(meter, levels) == meter.ceiling()));
    return result;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "slots: no skills allow one of each; every level of either skill adds one, to 11 and 6" {
    var levels: Levels = @splat(0);
    for (meters) |meter| try testing.expectEqual(@as(u8, 1), available(meter, &levels));
    levels = .{ 4, 0, 5, 3, 1, 0, 2 };
    try testing.expectEqual(@as(u8, 5), available(.manufacturing, &levels));
    try testing.expectEqual(@as(u8, 9), available(.science, &levels));
    try testing.expectEqual(@as(u8, 2), available(.reactions, &levels));
    try testing.expectEqual(@as(u8, 3), available(.planets, &levels));
    levels = @splat(level_max);
    try testing.expectEqual(@as(u8, 11), available(.manufacturing, &levels));
    try testing.expectEqual(@as(u8, 11), available(.reactions, &levels));
    try testing.expectEqual(@as(u8, 6), available(.planets, &levels));
}

test "slots: the next slot comes from the basic skill first, then the advanced, none at the ceiling" {
    var levels: Levels = .{ 4, 0, 5, 3, 5, 5, 5 };
    try testing.expectEqual(Next{ .skill = 0, .level = 5 }, next(.manufacturing, &levels).?);
    try testing.expectEqual(Next{ .skill = 3, .level = 4 }, next(.science, &levels).?);
    try testing.expectEqualStrings("Advanced Laboratory Operation", by_hand.slot_skills[3].name);
    try testing.expectEqual(@as(?Next, null), next(.reactions, &levels));
    try testing.expectEqual(@as(?Next, null), next(.planets, &levels));
    levels[6] = 0;
    try testing.expectEqual(Next{ .skill = 6, .level = 1 }, next(.planets, &levels).?);
    // An advanced level held without the basic one at 5 still counts.
    levels[0] = 2;
    levels[1] = 3;
    try testing.expectEqual(@as(u8, 6), available(.manufacturing, &levels));
    try testing.expectEqual(Next{ .skill = 0, .level = 3 }, next(.manufacturing, &levels).?);
}

test "slots: each activity ESI names holds its class; any other is unknown" {
    try testing.expectEqual(Class.manufacturing, classOf(1));
    for ([_]u16{ 3, 4, 5, 7, 8 }) |activity| try testing.expectEqual(Class.science, classOf(activity));
    try testing.expectEqual(Class.reactions, classOf(9));
    try testing.expectEqual(Class.reactions, classOf(11));
    for ([_]u16{ 0, 2, 6, 10, 12, 1000 }) |activity| try testing.expectEqual(Class.unknown, classOf(activity));
}
