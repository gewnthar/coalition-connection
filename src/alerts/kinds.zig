//! The kinds of alert a pilot can turn on (roadmap core 72): a compile-time table, as the
//! features are (src/users/features.zig).
//!
//! Job:
//!   Name every kind with a stable number, a name, one plain sentence on when it tells,
//!   and the feature and scope its reads need, and the character part
//!   (src/esi/character_parts.zig) a scheduled read of it asks ESI for.
//!
//! Inputs:
//!   Kind numbers from a posted form or read back from Postgres (untrusted: checked
//!   against the table, with a named error).
//!
//! Outputs:
//!   A `Set` of kinds (bit `n` is kind `n`), and each kind's words.
//!
//! Limits: kind numbers 1 to 62, so a set is a positive int8.

const std = @import("std");
const assert = std.debug.assert;
const features = @import("../users/features.zig");
const scopes = @import("../sso/scopes.zig");
const parts = @import("../esi/character_parts.zig");

/// A set of kinds: bit `n` is the kind numbered `n`. Bit 0 is never used.
pub const Set = u64;

pub const Kind = struct {
    /// Stable: a released number never moves or names another kind.
    id: u6,
    name: []const u8,
    /// One plain sentence on when the kind tells, shown beside its checkbox.
    tells: []const u8,
    /// The feature whose tick its reads need.
    feature: u6,
    /// The scope its reads need.
    scope: scopes.Mask,
    /// The part a scheduled read asks for.
    part: parts.Part,
};

/// Every kind, by number. Add one at the end with the next number.
pub const all = [_]Kind{
    .{
        .id = 1,
        .name = "Skill queues",
        .tells = "When a character's skill queue ends within a day, and when it has stopped.",
        .feature = parts.Part.skillqueue.feature(),
        .scope = parts.Part.skillqueue.scope(),
        .part = .skillqueue,
    },
};

/// Kind 1's number, which the judging statement knows.
pub const skill_queues: u6 = 1;

/// What a skill queue alert says, on the notifications page and in its emails alike: the
/// queue ends within a day, at a time; or it has stopped, ended at a time when it has one.
pub const queue_ending = "Skill queue ends within a day, at ";
pub const queue_ending_unknown = "an unknown time";
pub const queue_stopped = "Skill queue has stopped";
pub const queue_stopped_at = " (it ended ";
pub const queue_stopped_at_end = ")";

/// Every kind's bit.
pub const known: Set = set: {
    var bits: Set = 0;
    for (all) |kind| bits |= @as(Set, 1) << kind.id;
    break :set bits;
};

comptime {
    assert(all.len > 0 and all.len <= 62);
    assert(all[skill_queues - 1].part == .skillqueue);
    for (all, 0..) |kind, index| {
        // Numbered from 1 with no gaps, never 63: every set is a positive int8.
        assert(kind.id == index + 1 and kind.id <= 62);
        assert(kind.name.len > 0 and kind.tells.len > 0);
        // The scope is the part's and one of its feature's.
        assert(@popCount(kind.scope) == 1 and kind.scope == kind.part.scope());
        const feature = features.byId(kind.feature) catch unreachable;
        assert((feature.scopes & kind.scope) != 0 and kind.feature == kind.part.feature());
        // Names and sentences go into a page's markup as they are.
        for (kind.name ++ kind.tells) |byte| assert(byte >= 0x20 and byte < 0x7f and byte != '<' and byte != '&' and byte != '"' and byte != '>');
    }
    assert((known & 1) == 0 and known < (@as(Set, 1) << 63));
}

pub const Error = error{
    /// A kind number outside the table, or a set read back with a bit outside it.
    KindUnknown,
};

/// The kind numbered `id`, or `KindUnknown`.
pub fn byId(id: u64) Error!*const Kind {
    assert(known != 0);
    if (id == 0 or id > all.len) return error.KindUnknown;
    const kind = &all[@intCast(id - 1)];
    assert(kind.id == id);
    return kind;
}

/// A set read back from storage: refused if it names a kind the table doesn't.
pub fn setOf(bits: i64) Error!Set {
    if (bits < 0) return error.KindUnknown;
    const set: Set = @intCast(bits);
    if ((set & ~known) != 0) return error.KindUnknown;
    return set;
}

/// SQL for the name of the kind numbered by column `column`: an audit entry's detail.
pub fn nameCase(comptime column: []const u8) []const u8 {
    return comptime text: {
        assert(column.len > 0 and all.len > 0);
        var text: []const u8 = "CASE " ++ column;
        for (all) |kind| text = text ++ std.fmt.comptimePrint(" WHEN {d} THEN '{s}'", .{ kind.id, kind.name });
        // Never NULL, which the detail column refuses: a number the table lacks is named as one.
        const result = text ++ " ELSE 'kind ' || " ++ column ++ " END";
        assert(std.mem.startsWith(u8, result, "CASE ") and result.len > column.len);
        break :text result;
    };
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "kinds: the table maps numbers to features and parts, and unknown numbers are refused" {
    const queues = try byId(1);
    try testing.expectEqualStrings("Skill queues", queues.name);
    try testing.expectEqual(@as(u6, 1), queues.feature);
    try testing.expectEqual(parts.Part.skillqueue, queues.part);
    try testing.expectError(error.KindUnknown, byId(0));
    try testing.expectError(error.KindUnknown, byId(all.len + 1));
    try testing.expectEqual(@as(Set, 2), try setOf(2));
    try testing.expectEqual(@as(Set, 0), try setOf(0));
    try testing.expectError(error.KindUnknown, setOf(-1));
    try testing.expectError(error.KindUnknown, setOf(1));
    try testing.expectError(error.KindUnknown, setOf(4));
    try testing.expectEqualStrings("CASE kind WHEN 1 THEN 'Skill queues' ELSE 'kind ' || kind END", nameCase("kind"));
}
