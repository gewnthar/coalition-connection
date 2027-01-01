//! What the app may read, feature by feature: a compile-time table, and each person's
//! choices of it, kept in `user_features`.
//!
//! Job:
//!   Name every feature that reads a pilot's data from ESI with a stable number, a name,
//!   one plain sentence on what it reads, and the scopes (src/sso/scopes.zig) it needs.
//!   Turn a person's choices into the scopes a grant asks EVE for, and say which chosen
//!   features a token's scopes cover. Own migration 15: tokens record the scopes they
//!   hold, the rows from before (which held none) go, and `user_features` keeps the
//!   choices. Nothing asks EVE for a scope before some row here uses it, so each slice
//!   that reads ESI adds its own row.
//!
//! Inputs:
//!   Feature numbers from a posted form or read back from Postgres (untrusted: checked
//!   against the table, with a named error).
//!
//! Outputs:
//!   A `Set` of features (bit `n` is feature `n`), the scopes a set needs, and the
//!   features' names for the audit log.
//!
//! Limits: feature numbers 1 to 62, so a set is a positive int8.

const std = @import("std");
const assert = std.debug.assert;
const query = @import("../pg/query.zig");
pub const scopes = @import("../sso/scopes.zig");

/// A set of features: bit `n` is the feature numbered `n`. Bit 0 is never used.
pub const Set = u64;

pub const Feature = struct {
    /// Stable: a released number never moves or names another feature.
    id: u6,
    name: []const u8,
    /// One plain sentence on what the feature reads, shown beside its checkbox.
    reads: []const u8,
    /// Every scope the feature reads with.
    scopes: scopes.Mask,
    /// Offered only to fleet commanders, on the fleets page: never on the characters page's
    /// list unless already ticked, so it can be unticked there.
    commanders_only: bool = false,
};

fn scopeBits(comptime list: []const []const u8) scopes.Mask {
    var bits: scopes.Mask = 0;
    for (list) |name| bits |= scopes.bitOf(name).?;
    return bits;
}

/// Every feature, by number. Add one at the end with the next number.
pub const all = [_]Feature{
    .{
        .id = 1,
        .name = "My characters",
        .reads = "Each character's skills and skill queue, where it is and what ship it flies, and its wallet balance.",
        .scopes = scopeBits(&.{
            "esi-skills.read_skills.v1",
            "esi-skills.read_skillqueue.v1",
            "esi-location.read_location.v1",
            "esi-location.read_ship_type.v1",
            "esi-wallet.read_character_wallet.v1",
        }),
    },
    .{
        .id = 2,
        .name = "Last time in game",
        .reads = "When each character was last in the game, read every half hour while it is online and every hour while it isn't, and from that the last date you were in game for an hour or more and for two hours or more across all your characters. That is time logged in, not activity. Leadership sees these dates, and so do you on your account page, so nobody removes you by mistake.",
        .scopes = scopeBits(&.{"esi-location.read_online.v1"}),
    },
    .{
        .id = 3,
        .name = "Inventory",
        .reads = "Everything each character owns and where it is, each blueprint's runs and efficiencies, and the names of the player structures its items are in.",
        .scopes = scopeBits(&.{ "esi-assets.read_assets.v1", "esi-characters.read_blueprints.v1", "esi-universe.read_structures.v1" }),
    },
    .{
        .id = 4,
        .name = "Planets",
        .reads = "Each character's planet colonies: what is on them, what is stored, and when its extractors stop.",
        .scopes = scopeBits(&.{"esi-planets.manage_planets.v1"}),
    },
    .{
        .id = 5,
        .name = "Contracts",
        .reads = "The contracts of each character and of its corporation: who they are with, what they are worth and where they stand.",
        .scopes = scopeBits(&.{ "esi-contracts.read_character_contracts.v1", "esi-contracts.read_corporation_contracts.v1" }),
    },
    .{
        .id = 6,
        .name = "Corporation projects",
        .reads = "The projects of each character's corporation: what they are called, how far they are, what they pay and when they end.",
        .scopes = scopeBits(&.{"esi-corporations.read_projects.v1"}),
    },
    .{
        .id = 7,
        .name = "Industry jobs",
        .reads = "Each character's industry jobs: what is built, researched or reacted, and when it is done.",
        .scopes = scopeBits(&.{"esi-industry.read_character_jobs.v1"}),
    },
    .{
        .id = 8,
        .name = "Mercenary dens",
        .reads = "Each character's mercenary dens: where they are, how they are doing, and the operations they offer.",
        .scopes = scopeBits(&.{ "esi-structures.read_character.v1", "esi-activities.read_character.v1" }),
    },
    .{
        .id = 9,
        .name = "Fleet participation",
        .reads = "The fleet a character is in and, when it is the fleet's boss and you press Record on the fleets page, who is in that fleet, read once. Offered to fleet commanders only.",
        .scopes = scopeBits(&.{"esi-fleets.read_fleet.v1"}),
        .commanders_only = true,
    },
};

/// The fleet participation feature: offered to fleet commanders only.
pub const fleet_feature: u6 = 9;

/// Every feature's bit.
pub const known: Set = set: {
    var bits: Set = 0;
    for (all) |feature| bits |= @as(Set, 1) << feature.id;
    break :set bits;
};

/// The longest feature name.
pub const name_size_max: u32 = longest: {
    var longest: u32 = 0;
    for (all) |feature| longest = @max(longest, feature.name.len);
    break :longest longest;
};

comptime {
    assert(all.len > 0 and all.len <= 62);
    for (all, 0..) |feature, index| {
        // Numbered from 1 with no gaps, never 63: every set is a positive int8.
        assert(feature.id == index + 1 and feature.id <= 62);
        assert(feature.scopes != 0 and feature.scopes & ~scopes.known == 0);
        assert(feature.name.len > 0 and feature.reads.len > 0);
        // Names go into the audit log's detail and a form's markup as they are.
        // Names go into SQL as literals too (`name_case`).
        for (feature.name) |byte| assert(byte >= 0x20 and byte < 0x7f and byte != ',' and byte != '<' and byte != '&' and byte != '\'' and byte != '"' and byte != '>');
    }
    assert(known & 1 == 0 and known < (@as(Set, 1) << 63));
}

pub const Error = error{
    /// A feature number outside the table, or a set read back with a bit outside it.
    FeatureUnknown,
};

/// The feature numbered `id`, or `FeatureUnknown`.
pub fn byId(id: u64) Error!*const Feature {
    assert(known != 0);
    if (id == 0 or id > all.len) return error.FeatureUnknown;
    const feature = &all[@intCast(id - 1)];
    assert(feature.id == id);
    return feature;
}

/// A set read back from storage: refused if it names a feature the table doesn't.
pub fn setOf(bits: i64) Error!Set {
    if (bits < 0) return error.FeatureUnknown;
    const set: Set = @intCast(bits);
    if (set & ~known != 0) return error.FeatureUnknown;
    assert(set & 1 == 0);
    return set;
}

/// Every scope the features in `set` read with.
pub fn scopesFor(set: Set) scopes.Mask {
    assert(set & ~known == 0);
    var mask: scopes.Mask = 0;
    for (all) |feature| {
        if (set & (@as(Set, 1) << feature.id) != 0) mask |= feature.scopes;
    }
    assert(mask & ~scopes.known == 0);
    assert((set == 0) == (mask == 0));
    return mask;
}

/// The features in `set` whose every scope `held` holds.
pub fn covered(set: Set, held: scopes.Mask) Set {
    assert(set & ~known == 0);
    assert(held & ~scopes.known == 0);
    var result: Set = 0;
    for (all) |feature| {
        const bit = @as(Set, 1) << feature.id;
        if ((set & bit) != 0 and scopes.covers(held, feature.scopes)) result |= bit;
    }
    assert(result & ~set == 0);
    return result;
}

/// The names of the features in `set`, in number order and separated by ", ", written to
/// `buffer`: an audit entry's detail.
pub fn namesText(set: Set, buffer: []u8) error{NoSpaceLeft}![]const u8 {
    assert(set & ~known == 0);
    var writer: std.Io.Writer = .fixed(buffer);
    var count: u32 = 0;
    for (all) |feature| {
        if (set & (@as(Set, 1) << feature.id) == 0) continue;
        if (count > 0) writer.writeAll(", ") catch return error.NoSpaceLeft;
        writer.writeAll(feature.name) catch return error.NoSpaceLeft;
        count += 1;
    }
    assert(count == @popCount(set));
    return writer.buffered();
}

/// The longest `namesText` of any set.
pub const names_text_size_max: u32 = size: {
    var size: u32 = 0;
    for (all) |feature| size += feature.name.len + 2;
    break :size size;
};

/// The audit actions a change of features logs, one entry per feature.
pub const chosen_action = "feature.chosen";
pub const dropped_action = "feature.dropped";
/// The audit action a removed token logs.
pub const removed_action = "access.removed";

/// SQL for the name of the feature numbered by column `feature`: an audit entry's detail.
const name_case: []const u8 = text: {
    var text: []const u8 = "CASE feature";
    for (all) |feature| text = text ++ std.fmt.comptimePrint(" WHEN {d} THEN '{s}'", .{ feature.id, feature.name });
    // Never NULL, which the detail column refuses: a number the table lacks is named as one.
    break :text text ++ " ELSE 'feature ' || feature END";
};

/// SQL for an audit detail naming character `id` and the features whose every scope the
/// int8 `held` holds, as `grantDetail` (link.zig) writes it: "character <id>: <names>", or
/// "no whole feature".
fn coveredDetail(comptime id: []const u8, comptime held: []const u8) []const u8 {
    var names: []const u8 = "";
    for (all) |feature| names = names ++ std.fmt.comptimePrint(", CASE WHEN {s} & {d} = {d} THEN '{s}' END", .{ held, feature.scopes, feature.scopes, feature.name });
    return "'character ' || " ++ id ++ " || ': ' || coalesce(nullif(concat_ws(', '" ++ names ++ "), ''), 'no whole feature')";
}

/// Makes user $1's chosen features the set $2 (bit n for feature n, checked against the
/// table), writing an audit entry for each feature chosen or dropped, and returns the name
/// of one of the user's characters, the lowest ID: a row whenever the user has any. A user
/// with none (and so no page) gets no row, though the choice is kept. Choosing a feature
/// already chosen changes nothing and logs nothing.
pub const SetFeatures = query.Statement(
    "WITH dropped AS (DELETE FROM user_features WHERE user_id = $1 AND ($2::int8 >> feature) & 1 = 0 RETURNING feature), " ++
        "added AS (INSERT INTO user_features (user_id, feature) SELECT $1, g FROM generate_series(1, 62) g " ++
        "WHERE ($2::int8 >> g) & 1 = 1 ON CONFLICT (user_id, feature) DO NOTHING RETURNING feature), " ++
        "logged AS (INSERT INTO audit_log (actor_user_id, action, subject_user_id, detail) " ++
        "SELECT $1, '" ++ chosen_action ++ "', $1, " ++ name_case ++ " FROM added UNION ALL " ++
        "SELECT $1, '" ++ dropped_action ++ "', $1, " ++ name_case ++ " FROM dropped RETURNING id) " ++
        "SELECT name FROM characters WHERE user_id = $1 ORDER BY character_id LIMIT 1",
    &.{ .int8, .int8 },
    &.{.text},
);

/// Deletes the stored token of character $2 when it is user $1's, with its audit entry
/// naming the character and the features the token covered, and returns the character's name whether it had a token or not. No row means the
/// character isn't theirs: nothing changed.
pub const RemoveAccess = query.Statement(
    "WITH gone AS (DELETE FROM esi_tokens t USING characters c WHERE t.character_id = $2 " ++
        "AND c.character_id = t.character_id AND c.user_id = $1 RETURNING t.character_id, t.scopes), " ++
        "logged AS (INSERT INTO audit_log (actor_user_id, action, subject_user_id, detail) " ++
        "SELECT $1, '" ++ removed_action ++ "', $1, " ++ coveredDetail("character_id", "scopes") ++ " FROM gone RETURNING id) " ++
        "SELECT name FROM characters WHERE character_id = $2 AND user_id = $1",
    &.{ .int8, .int8 },
    &.{.text},
);

/// The parameters that make `user`'s chosen features `set`.
pub fn setParameters(user: u64, set: Set) error{UserIdInvalid}!SetFeatures.Parameters {
    assert(set & ~known == 0);
    if (user == 0 or user > std.math.maxInt(i64)) return error.UserIdInvalid;
    const parameters: SetFeatures.Parameters = .{ .{ .int8 = @intCast(user) }, .{ .int8 = @intCast(set) } };
    assert(parameters[0].?.int8 > 0);
    return parameters;
}

/// Migration 15: a token records the scopes it holds (never none, as a login stores a
/// token only when it holds some), the tokens stored before (which held no scope) go, and
/// each person's chosen features are kept, one row each, gone with the person.
pub const schema_sql = std.fmt.comptimePrint(
    \\DELETE FROM esi_tokens;
    \\ALTER TABLE esi_tokens ADD COLUMN scopes int8 NOT NULL CHECK (scopes > 0);
    \\CREATE TABLE user_features (
    \\    user_id int8 NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    \\    feature int2 NOT NULL CHECK (feature BETWEEN 1 AND {d}),
    \\    chosen_at timestamptz NOT NULL DEFAULT now(),
    \\    PRIMARY KEY (user_id, feature)
    \\)
, .{62});

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "features: the table maps numbers to scopes, and unknown numbers are refused" {
    const mine = try byId(1);
    try testing.expectEqualStrings("My characters", mine.name);
    try testing.expectEqual(@as(scopes.Mask, 31), mine.scopes);
    const online = try byId(2);
    try testing.expectEqualStrings("Last time in game", online.name);
    try testing.expectEqual(@as(scopes.Mask, 32), online.scopes);
    const inventory = try byId(3);
    try testing.expectEqualStrings("Inventory", inventory.name);
    try testing.expectEqual(@as(scopes.Mask, 0b1_1100_0000), inventory.scopes);
    const planets = try byId(4);
    try testing.expectEqualStrings("Planets", planets.name);
    try testing.expectEqual(@as(scopes.Mask, 0b10_0000_0000), planets.scopes);
    const contracts = try byId(5);
    try testing.expectEqualStrings("Contracts", contracts.name);
    try testing.expectEqual(@as(scopes.Mask, 0b1100_0000_0000), contracts.scopes);
    const projects = try byId(6);
    try testing.expectEqualStrings("Corporation projects", projects.name);
    try testing.expectEqual(@as(scopes.Mask, 0b1_0000_0000_0000), projects.scopes);
    const jobs = try byId(7);
    try testing.expectEqualStrings("Industry jobs", jobs.name);
    try testing.expectEqual(@as(scopes.Mask, 0b10_0000_0000_0000), jobs.scopes);
    const den = try byId(8);
    try testing.expectEqualStrings("Mercenary dens", den.name);
    try testing.expectEqual(@as(scopes.Mask, 0b1100_0000_0000_0000), den.scopes);
    const fleet = try byId(9);
    try testing.expectEqualStrings("Fleet participation", fleet.name);
    try testing.expectEqual(@as(scopes.Mask, 0b1_0000_0000_0000_0000), fleet.scopes);
    try testing.expect(fleet.commanders_only and !den.commanders_only and !mine.commanders_only);
    try testing.expectEqual(scopes.known, mine.scopes | online.scopes | inventory.scopes | planets.scopes | contracts.scopes | projects.scopes | jobs.scopes | den.scopes | fleet.scopes);
    try testing.expectError(error.FeatureUnknown, byId(0));
    try testing.expectError(error.FeatureUnknown, byId(all.len + 1));
    try testing.expectEqual(@as(Set, 0b10), try setOf(2));
    try testing.expectEqual(@as(Set, 0), try setOf(0));
    try testing.expectError(error.FeatureUnknown, setOf(1));
    try testing.expectEqual(@as(Set, 0b110), try setOf(6));
    try testing.expectEqual(@as(Set, 0b1110), try setOf(14));
    try testing.expectEqual(@as(Set, 0b11110), try setOf(30));
    try testing.expectEqual(@as(Set, 0b111110), try setOf(62));
    try testing.expectEqual(@as(Set, 0b1111110), try setOf(126));
    try testing.expectEqual(@as(Set, 0b11111110), try setOf(254));
    try testing.expectEqual(@as(Set, 0b111111110), try setOf(510));
    try testing.expectEqual(@as(Set, 0b1111111110), try setOf(1022));
    try testing.expectError(error.FeatureUnknown, setOf(1024));
    try testing.expectError(error.FeatureUnknown, setOf(-2));
}

test "features: the statements log each change, and a set's parameters are checked" {
    try testing.expect(std.mem.find(u8, SetFeatures.text, "CASE feature WHEN 1 THEN 'My characters' WHEN 2 THEN 'Last time in game' WHEN 3 THEN 'Inventory' WHEN 4 THEN 'Planets' WHEN 5 THEN 'Contracts' WHEN 6 THEN 'Corporation projects' WHEN 7 THEN 'Industry jobs' WHEN 8 THEN 'Mercenary dens' WHEN 9 THEN 'Fleet participation' ELSE") != null);
    try testing.expect(std.mem.find(u8, SetFeatures.text, "'feature.chosen'") != null);
    try testing.expect(std.mem.find(u8, SetFeatures.text, "'feature.dropped'") != null);
    try testing.expect(std.mem.find(u8, RemoveAccess.text, "'access.removed'") != null);
    try testing.expect(std.mem.find(u8, RemoveAccess.text, "CASE WHEN scopes & 31 = 31 THEN 'My characters' END, CASE WHEN scopes & 32 = 32 THEN 'Last time in game' END, CASE WHEN scopes & 448 = 448 THEN 'Inventory' END, CASE WHEN scopes & 512 = 512 THEN 'Planets' END, CASE WHEN scopes & 3072 = 3072 THEN 'Contracts' END, CASE WHEN scopes & 4096 = 4096 THEN 'Corporation projects' END, CASE WHEN scopes & 8192 = 8192 THEN 'Industry jobs' END, CASE WHEN scopes & 49152 = 49152 THEN 'Mercenary dens' END, CASE WHEN scopes & 65536 = 65536 THEN 'Fleet participation' END") != null);
    try testing.expect(std.mem.find(u8, SetFeatures.text, "ELSE 'feature ' || feature END") != null);
    const parameters = try setParameters(4, known);
    try testing.expectEqual(@as(i64, 4), parameters[0].?.int8);
    try testing.expectEqual(@as(i64, @intCast(known)), parameters[1].?.int8);
    try testing.expectError(error.UserIdInvalid, setParameters(0, 0));
    try testing.expectError(error.UserIdInvalid, setParameters(@as(u64, std.math.maxInt(i64)) + 1, 0));
}

test "features: a set's scopes, what a token covers, and the names logged" {
    try testing.expectEqual(@as(scopes.Mask, 0), scopesFor(0));
    try testing.expectEqual(scopes.known, scopesFor(known));
    try testing.expectEqual(known, covered(known, scopes.known));
    // One scope short covers nothing of its feature, and the other feature still counts.
    try testing.expectEqual(@as(Set, 0b1111111100), covered(known, scopes.known & ~@as(scopes.Mask, 1)));
    try testing.expectEqual(@as(Set, 0b1111110110), covered(known, scopes.known & ~@as(scopes.Mask, 0b1000_0000)));
    try testing.expectEqual(@as(Set, 0b1111101110), covered(known, scopes.known & ~@as(scopes.Mask, 0b10_0000_0000)));
    // Contracts needs both its scopes.
    try testing.expectEqual(@as(Set, 0b1111011110), covered(known, scopes.known & ~@as(scopes.Mask, 0b1000_0000_0000)));
    try testing.expectEqual(@as(Set, 0b1110111110), covered(known, scopes.known & ~@as(scopes.Mask, 0b1_0000_0000_0000)));
    try testing.expectEqual(@as(Set, 0b1101111110), covered(known, scopes.known & ~@as(scopes.Mask, 0b10_0000_0000_0000)));
    // Mercenary dens needs both its scopes.
    try testing.expectEqual(@as(Set, 0b10_1111_1110), covered(known, scopes.known & ~@as(scopes.Mask, 0b100_0000_0000_0000)));
    try testing.expectEqual(@as(Set, 0b10_1111_1110), covered(known, scopes.known & ~@as(scopes.Mask, 0b1000_0000_0000_0000)));
    try testing.expectEqual(@as(Set, 0b1_1111_1110), covered(known, scopes.known & ~@as(scopes.Mask, 0b1_0000_0000_0000_0000)));
    try testing.expectEqual(@as(Set, 0b10), covered(known, 31));
    try testing.expectEqual(@as(Set, 0), covered(0, scopes.known));
    var buffer: [names_text_size_max]u8 = undefined;
    try testing.expectEqualStrings("My characters, Last time in game, Inventory, Planets, Contracts, Corporation projects, Industry jobs, Mercenary dens, Fleet participation", try namesText(known, &buffer));
    try testing.expectEqualStrings("Inventory", try namesText(0b1000, &buffer));
    try testing.expectEqualStrings("Last time in game", try namesText(0b100, &buffer));
    try testing.expectEqualStrings("", try namesText(0, &buffer));
    try testing.expectError(error.NoSpaceLeft, namesText(known, buffer[0..3]));
}
