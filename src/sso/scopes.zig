//! The ESI scopes the app knows, each with a stable bit, so what a token holds is one
//! number: the `scopes` int8 of `esi_tokens` (src/tokens/store.zig).
//!
//! Job:
//!   Name every scope some feature (src/users/features.zig) asks for, give each a bit
//!   that never changes once released, and turn names into bits and bits into names.
//!   A scope this list doesn't name has no bit: a token's `scp` claim may hold it, and it
//!   is ignored.
//!
//! Inputs:
//!   Scope names: from this list, or read from a checked token's `scp` claim (untrusted,
//!   compared byte for byte and never kept).
//!
//! Outputs:
//!   A `Mask` (bits of known scopes only), or the names a mask holds, in bit order.
//!
//! Limits: at most 63 scopes, so every mask is a positive int8 (bit 63 is never used).

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");

/// A set of known scopes: bit `n` is the scope whose `bit` is `n`.
pub const Mask = u64;

pub const Scope = struct {
    /// Stable: a released bit never moves or names another scope.
    bit: u6,
    name: []const u8,
};

/// Every scope the app knows, in bit order. Add a scope at the end with the next bit.
pub const all = [_]Scope{
    .{ .bit = 0, .name = "esi-skills.read_skills.v1" },
    .{ .bit = 1, .name = "esi-skills.read_skillqueue.v1" },
    .{ .bit = 2, .name = "esi-location.read_location.v1" },
    .{ .bit = 3, .name = "esi-location.read_ship_type.v1" },
    .{ .bit = 4, .name = "esi-wallet.read_character_wallet.v1" },
    .{ .bit = 5, .name = "esi-location.read_online.v1" },
    .{ .bit = 6, .name = "esi-assets.read_assets.v1" },
    .{ .bit = 7, .name = "esi-characters.read_blueprints.v1" },
    .{ .bit = 8, .name = "esi-universe.read_structures.v1" },
    .{ .bit = 9, .name = "esi-planets.manage_planets.v1" },
    .{ .bit = 10, .name = "esi-contracts.read_character_contracts.v1" },
    .{ .bit = 11, .name = "esi-contracts.read_corporation_contracts.v1" },
    .{ .bit = 12, .name = "esi-corporations.read_projects.v1" },
    .{ .bit = 13, .name = "esi-industry.read_character_jobs.v1" },
    .{ .bit = 14, .name = "esi-structures.read_character.v1" },
    .{ .bit = 15, .name = "esi-activities.read_character.v1" },
    .{ .bit = 16, .name = "esi-fleets.read_fleet.v1" },
};

/// Every known scope's bit.
pub const known: Mask = mask: {
    var bits: Mask = 0;
    for (all) |scope| bits |= @as(Mask, 1) << scope.bit;
    break :mask bits;
};

comptime {
    @setEvalBranchQuota(20_000);
    assert(all.len > 0 and all.len <= 63);
    assert(all.len <= constants.sso_scopes_max);
    for (all, 0..) |scope, index| {
        // In bit order, with no gaps, and never bit 63: every mask is a positive int8.
        assert(scope.bit == index and scope.bit < 63);
        assert(scope.name.len > 0 and scope.name.len <= constants.sso_scope_size_max);
        for (scope.name) |byte| assert(byte > 0x20 and byte < 0x7f and byte != '"' and byte != '\\');
        for (all[0..index]) |before| assert(!std.mem.eql(u8, before.name, scope.name));
    }
    assert(known < (@as(Mask, 1) << 63));
}

/// The bit of the scope named `name`, or null for a name the app doesn't know.
pub fn bitOf(name: []const u8) ?Mask {
    assert(known != 0);
    if (name.len == 0 or name.len > constants.sso_scope_size_max) return null;
    for (all) |scope| {
        if (std.mem.eql(u8, scope.name, name)) {
            const bit = @as(Mask, 1) << scope.bit;
            assert(bit & known == bit);
            return bit;
        }
    }
    return null;
}

/// The names of the scopes in `mask`, in bit order, written to `out`.
pub fn names(mask: Mask, out: *[all.len][]const u8) []const []const u8 {
    assert(mask & ~known == 0);
    var count: u32 = 0;
    for (all) |scope| {
        if (mask & (@as(Mask, 1) << scope.bit) == 0) continue;
        out[count] = scope.name;
        count += 1;
    }
    assert(count == @popCount(mask));
    assert(count == 0 or std.mem.eql(u8, out[count - 1], all[63 - @clz(mask)].name));
    return out[0..count];
}

/// Whether `held` holds every scope in `wanted`.
pub fn covers(held: Mask, wanted: Mask) bool {
    assert(held & ~known == 0);
    assert(wanted & ~known == 0);
    return held & wanted == wanted;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "scopes: every known name has its own bit, and an unknown name has none" {
    var seen: Mask = 0;
    for (all) |scope| {
        const bit = bitOf(scope.name).?;
        try testing.expectEqual(@as(Mask, 1) << scope.bit, bit);
        try testing.expect(seen & bit == 0);
        seen |= bit;
    }
    try testing.expectEqual(known, seen);
    try testing.expectEqual(@as(?Mask, null), bitOf("esi-skills.read_skills.v2"));
    try testing.expectEqual(@as(?Mask, null), bitOf("esi-skills.read_skills.v1 "));
    try testing.expectEqual(@as(?Mask, null), bitOf(""));
    try testing.expectEqual(@as(?Mask, null), bitOf("publicData"));
}

test "scopes: names come back in bit order, and covers compares sets" {
    var out: [all.len][]const u8 = undefined;
    try testing.expectEqual(@as(usize, 0), names(0, &out).len);
    const two = names(0b10100, &out);
    try testing.expectEqual(@as(usize, 2), two.len);
    try testing.expectEqualStrings("esi-location.read_location.v1", two[0]);
    try testing.expectEqualStrings("esi-wallet.read_character_wallet.v1", two[1]);
    try testing.expectEqual(all.len, names(known, &out).len);
    try testing.expect(covers(known, 0b101));
    try testing.expect(covers(0b101, 0b101));
    try testing.expect(!covers(0b100, 0b101));
    try testing.expect(covers(0b100, 0));
}
