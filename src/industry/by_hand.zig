//! Facts about EVE's industry that CCP's static data export doesn't carry, kept by hand
//! in this one file, each with the date it was last checked against the game.
//!
//!   The structures a job can be put in, what each saves, and what each may build; the
//!   tax at an NPC station and the most a structure may charge; the SCC surcharge; and the
//!   groups whose ships need a particular shipyard, by the group's English name.
//!   tools/static_data_check.sh fails when one of those groups is gone from the export.
//!
//! Units: savings and rates in basis points (1/100 of a percent), so 1% is 100.

const std = @import("std");
const assert = std.debug.assert;

/// One basis point is 1/10,000; a whole is this many.
pub const whole_bp: u32 = 10_000;

/// Checked on 2026-12-25 against EVE University's wiki: the SCC surcharge on every job's
/// estimated item value.
pub const scc_surcharge_bp: u32 = 400;
/// Checked on 2026-12-25: the facility tax at an NPC station.
pub const npc_tax_bp: u32 = 25;
/// Checked on 2026-12-25: the most a structure's owner may set as its tax.
pub const tax_max_bp: u32 = 1_000;
/// The most the pilot may type as rigs' material saving: a T2 rig's 2.4% in null or a
/// wormhole (×2.1) is 5.04%; 20% leaves room for any bonus to come without allowing 100%.
pub const rig_saving_max_bp: u32 = 2_000;
/// Highest security status, in hundredths, a reaction may run in: 0.4. Checked on
/// 2026-12-25.
pub const reaction_security_max: i32 = 40;
/// Highest security status, in hundredths, a capital may be built in: below high
/// security, so 0.4. Checked on 2026-12-25.
pub const capital_security_max: i32 = 40;

/// What a job is: made from a blueprint, reacted from a formula, or made on a planet.
pub const Activity = enum(u8) { manufacturing, reaction, planet };

/// Where a job is put. Checked on 2026-12-25: an Engineering Complex saves 1% of the
/// materials, and 3%, 4% and 5% of the cost index part of the fee; a refinery saves
/// neither for reactions (its rigs do, which the pilot types).
pub const Structure = enum(u8) {
    npc_station,
    raitaru,
    azbel,
    sotiyo,
    athanor,
    tatara,

    pub fn materialSavingBp(structure: Structure) u32 {
        return switch (structure) {
            .npc_station, .athanor, .tatara => 0,
            .raitaru, .azbel, .sotiyo => 100,
        };
    }

    pub fn feeSavingBp(structure: Structure) u32 {
        const saving: u32 = switch (structure) {
            .npc_station, .athanor, .tatara => 0,
            .raitaru => 300,
            .azbel => 400,
            .sotiyo => 500,
        };
        assert(saving < whole_bp);
        assert(saving == 0 or structure.materialSavingBp() > 0);
        return saving;
    }

    /// Whether a job of `activity` may run there. Planets need no structure.
    pub fn runs(structure: Structure, activity: Activity) bool {
        const fits = switch (activity) {
            .manufacturing => switch (structure) {
                .npc_station, .raitaru, .azbel, .sotiyo => true,
                .athanor, .tatara => false,
            },
            .reaction => structure == .athanor or structure == .tatara,
            .planet => true,
        };
        // A structure runs manufacturing or reactions, never both.
        assert(activity != .manufacturing or fits != (structure == .athanor or structure == .tatara));
        assert(activity != .reaction or fits == (structure.materialSavingBp() == 0 and structure != .npc_station));
        return fits;
    }

    pub fn label(structure: Structure) []const u8 {
        const text = switch (structure) {
            .npc_station => "NPC station",
            .raitaru => "Raitaru",
            .azbel => "Azbel",
            .sotiyo => "Sotiyo",
            .athanor => "Athanor",
            .tatara => "Tatara",
        };
        assert(text.len > 0);
        assert(std.ascii.isUpper(text[0]));
        return text;
    }
};

/// What a thing has to be built in, beyond the activity's own structures.
pub const Needs = enum(u8) {
    /// Any structure that runs the activity.
    any,
    /// A refinery with a reactor, in a system of 0.4 or less.
    reactor,
    /// An Azbel or Sotiyo with a capital shipyard, outside high security.
    capital_shipyard,
    /// A Sotiyo with a supercapital shipyard, which needs a sovereignty upgrade.
    supercapital_shipyard,

    pub fn sentence(needs: Needs) []const u8 {
        const text = switch (needs) {
            .any => "",
            .reactor => "A reaction needs an Athanor or Tatara with a reactor, in a system of security 0.4 or less.",
            .capital_shipyard => "This needs an Azbel or Sotiyo with a capital shipyard, outside high security.",
            .supercapital_shipyard => "This needs a Sotiyo with a supercapital shipyard, which needs a sovereignty upgrade.",
        };
        assert((text.len == 0) == (needs == .any));
        assert(text.len == 0 or text[text.len - 1] == '.');
        return text;
    }

    /// Whether `structure` can hold the job at all, shipyard aside.
    pub fn allows(needs: Needs, structure: Structure) bool {
        const allowed = switch (needs) {
            .any => true,
            .reactor => structure == .athanor or structure == .tatara,
            .capital_shipyard => structure == .azbel or structure == .sotiyo,
            .supercapital_shipyard => structure == .sotiyo,
        };
        assert(allowed or needs != .any);
        assert(!allowed or needs == .any or structure != .npc_station);
        return allowed;
    }
};

/// Checked on 2026-12-25: groups whose ships need a capital shipyard.
pub const capital_groups = [_][]const u8{ "Dreadnought", "Lancer Dreadnought", "Carrier", "Force Auxiliary", "Capital Industrial Ship" };
/// Checked on 2026-12-25: groups whose ships need a supercapital shipyard.
pub const supercapital_groups = [_][]const u8{ "Titan", "Supercarrier" };

/// What a thing of `activity` in group `group_name` (English) has to be built in.
pub fn needsOf(activity: Activity, group_name: []const u8) Needs {
    assert(group_name.len <= 1024);
    assert(capital_groups.len + supercapital_groups.len == 7);
    if (activity == .reaction) return .reactor;
    if (activity == .planet) return .any;
    for (supercapital_groups) |name| {
        if (std.mem.eql(u8, name, group_name)) return .supercapital_shipyard;
    }
    for (capital_groups) |name| {
        if (std.mem.eql(u8, name, group_name)) return .capital_shipyard;
    }
    return .any;
}

comptime {
    assert(scc_surcharge_bp < whole_bp and tax_max_bp < whole_bp and npc_tax_bp <= tax_max_bp);
    assert(rig_saving_max_bp < whole_bp);
    for (std.enums.values(Structure)) |structure| {
        assert(structure.materialSavingBp() < whole_bp and structure.feeSavingBp() < whole_bp);
    }
}

const testing = std.testing;

test "by hand: each structure saves what the game says" {
    try testing.expectEqual(@as(u32, 0), Structure.npc_station.materialSavingBp());
    try testing.expectEqual(@as(u32, 100), Structure.azbel.materialSavingBp());
    try testing.expectEqual(@as(u32, 300), Structure.raitaru.feeSavingBp());
    try testing.expectEqual(@as(u32, 500), Structure.sotiyo.feeSavingBp());
    try testing.expect(Structure.npc_station.runs(.manufacturing));
    try testing.expect(!Structure.npc_station.runs(.reaction));
    try testing.expect(Structure.tatara.runs(.reaction));
    try testing.expect(!Structure.tatara.runs(.manufacturing));
}

test "by hand: what a thing needs goes by its group's name and its activity" {
    try testing.expectEqual(Needs.reactor, needsOf(.reaction, "Composite"));
    try testing.expectEqual(Needs.capital_shipyard, needsOf(.manufacturing, "Dreadnought"));
    try testing.expectEqual(Needs.capital_shipyard, needsOf(.manufacturing, "Capital Industrial Ship"));
    try testing.expectEqual(Needs.supercapital_shipyard, needsOf(.manufacturing, "Titan"));
    try testing.expectEqual(Needs.any, needsOf(.manufacturing, "Frigate"));
    try testing.expectEqual(Needs.any, needsOf(.planet, "Titan"));
    try testing.expect(!Needs.capital_shipyard.allows(.raitaru));
    try testing.expect(Needs.supercapital_shipyard.allows(.sotiyo));
    try testing.expect(!Needs.supercapital_shipyard.allows(.azbel));
}
