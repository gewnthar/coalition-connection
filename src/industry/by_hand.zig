//! Facts about EVE's industry that CCP's static data export doesn't carry, kept by hand
//! in this one file, each with the date it was last checked against the game.
//!
//!   The structures a job can be put in, what each saves, and what each may build; the
//!   tax at an NPC station and the most a structure may charge; the SCC surcharge; and the
//!   groups whose ships need a particular shipyard, by the group's English name.
//!   The raw materials each kind of planet has, by their English names. The decryptors'
//!   effects on invention.
//!   tools/static_data_check.sh fails when one of those groups, raw materials, slot skills or decryptors is gone
//!   from the export.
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

/// The kinds of planet, in the game's order of their names.
pub const PlanetType = enum(u8) {
    barren,
    gas,
    ice,
    lava,
    oceanic,
    plasma,
    storm,
    temperate,

    pub fn label(planet: PlanetType) []const u8 {
        const text = switch (planet) {
            .barren => "Barren",
            .gas => "Gas",
            .ice => "Ice",
            .lava => "Lava",
            .oceanic => "Oceanic",
            .plasma => "Plasma",
            .storm => "Storm",
            .temperate => "Temperate",
        };
        assert(text.len > 0);
        assert(std.ascii.isUpper(text[0]));
        return text;
    }

    /// The raw materials its surface has, as bits of `planet_raw_names`.
    pub fn raws(planet: PlanetType) u16 {
        const mask = planet_raw_masks[@backingInt(planet)];
        assert(@popCount(mask) == planet_raws_each);
        assert(mask < (@as(u32, 1) << planet_raw_names.len));
        return mask;
    }

    /// Whether it can hold a High-Tech Production Plant, which makes tier 4.
    pub fn holdsHighTech(planet: PlanetType) bool {
        const holds = planet == .barren or planet == .temperate;
        assert(!holds or planet.raws() & planetRawBit("Microorganisms").? != 0);
        return holds;
    }
};

pub const planet_types_count: u32 = std.enums.values(PlanetType).len;
/// Raw materials each kind of planet has.
pub const planet_raws_each: u32 = 5;

/// Checked on 2026-12-25: every raw material a planet's surface has, by its English name,
/// sorted. A bit of a `PlanetType.raws` mask is its place here.
pub const planet_raw_names = [_][]const u8{
    "Aqueous Liquids", "Autotrophs",      "Base Metals",       "Carbon Compounds", "Complex Organisms",
    "Felsic Magma",    "Heavy Metals",    "Ionic Solutions",   "Microorganisms",   "Noble Gas",
    "Noble Metals",    "Non-CS Crystals", "Planktic Colonies", "Reactive Gas",     "Suspended Plasma",
};

/// Checked on 2026-12-25: what each kind of planet has, in `PlanetType`'s order.
const planet_raws = [planet_types_count][planet_raws_each][]const u8{
    .{ "Aqueous Liquids", "Base Metals", "Carbon Compounds", "Microorganisms", "Noble Metals" },
    .{ "Aqueous Liquids", "Base Metals", "Ionic Solutions", "Noble Gas", "Reactive Gas" },
    .{ "Aqueous Liquids", "Heavy Metals", "Microorganisms", "Noble Gas", "Planktic Colonies" },
    .{ "Base Metals", "Felsic Magma", "Heavy Metals", "Non-CS Crystals", "Suspended Plasma" },
    .{ "Aqueous Liquids", "Carbon Compounds", "Complex Organisms", "Microorganisms", "Planktic Colonies" },
    .{ "Base Metals", "Heavy Metals", "Noble Metals", "Non-CS Crystals", "Suspended Plasma" },
    .{ "Aqueous Liquids", "Base Metals", "Ionic Solutions", "Noble Gas", "Suspended Plasma" },
    .{ "Aqueous Liquids", "Autotrophs", "Carbon Compounds", "Complex Organisms", "Microorganisms" },
};

const planet_raw_masks: [planet_types_count]u16 = masks: {
    @setEvalBranchQuota(20_000);
    var masks: [planet_types_count]u16 = undefined;
    for (planet_raws, 0..) |names, at| {
        var mask: u16 = 0;
        for (names) |name| mask |= planetRawBit(name).?;
        masks[at] = mask;
    }
    break :masks masks;
};

/// The bit of the raw material named `name` (English), or null for none.
pub fn planetRawBit(name: []const u8) ?u16 {
    assert(name.len <= 1024);
    assert(planet_raw_names.len <= 16);
    for (planet_raw_names, 0..) |raw, at| {
        if (std.mem.eql(u8, raw, name)) return @as(u16, 1) << @intCast(at);
    }
    return null;
}

/// The kinds of planet that have the raw materials of `raws`, as bits of `PlanetType`.
pub fn planetsWith(raws: u16) u8 {
    assert(raws < (@as(u32, 1) << planet_raw_names.len));
    assert(planet_types_count <= 8);
    var planets: u8 = 0;
    for (std.enums.values(PlanetType)) |planet| {
        if (planet.raws() & raws == raws) planets |= @as(u8, 1) << @intCast(@backingInt(planet));
    }
    return planets;
}

/// A skill that adds industry slots or planets, by its ID and English name.
pub const SlotSkill = struct { id: u32, name: []const u8 };

/// Checked on 2026-12-31 against the static data's skill names, and checked again by name
/// in tools/static_data_check.sh: each level of these adds one slot or one planet.
pub const slot_skills = [_]SlotSkill{
    .{ .id = 3387, .name = "Mass Production" },
    .{ .id = 24625, .name = "Advanced Mass Production" },
    .{ .id = 3406, .name = "Laboratory Operation" },
    .{ .id = 24624, .name = "Advanced Laboratory Operation" },
    .{ .id = 45748, .name = "Mass Reactions" },
    .{ .id = 45749, .name = "Advanced Mass Reactions" },
    .{ .id = 2495, .name = "Interplanetary Consolidation" },
};

/// A decryptor: what it does to an invention's chance (as a multiplier in basis points),
/// the invented copy's runs, and its material and time efficiency.
pub const Decryptor = struct {
    id: u32,
    name: []const u8,
    chance_bp: u32,
    runs: i8,
    material: i8,
    time: i8,
};

/// Checked on 2027-01-01 against EVE University's wiki, "Invention"
/// (wiki.eveuniversity.org/Invention), for the effects, and the static data's type names
/// for the IDs, checked again by name in tools/static_data_check.sh. The export's typeDogma
/// has the effects too, but the app keeps its attributes only for skills (sde_skills).
pub const decryptors = [_]Decryptor{
    .{ .id = 34201, .name = "Accelerant Decryptor", .chance_bp = 12_000, .runs = 1, .material = 2, .time = 10 },
    .{ .id = 34202, .name = "Attainment Decryptor", .chance_bp = 18_000, .runs = 4, .material = -1, .time = 4 },
    .{ .id = 34203, .name = "Augmentation Decryptor", .chance_bp = 6_000, .runs = 9, .material = -2, .time = 2 },
    .{ .id = 34207, .name = "Optimized Attainment Decryptor", .chance_bp = 19_000, .runs = 2, .material = 1, .time = -2 },
    .{ .id = 34208, .name = "Optimized Augmentation Decryptor", .chance_bp = 9_000, .runs = 7, .material = 2, .time = 0 },
    .{ .id = 34204, .name = "Parity Decryptor", .chance_bp = 15_000, .runs = 3, .material = 1, .time = -2 },
    .{ .id = 34205, .name = "Process Decryptor", .chance_bp = 11_000, .runs = 0, .material = 3, .time = 6 },
    .{ .id = 34206, .name = "Symmetry Decryptor", .chance_bp = 10_000, .runs = 2, .material = 1, .time = 8 },
};

/// The decryptor with type `id`, or null for any other type.
pub fn decryptorOf(id: u32) ?*const Decryptor {
    assert(id <= std.math.maxInt(i32));
    for (&decryptors) |*decryptor| {
        if (decryptor.id == id) {
            assert(decryptor.chance_bp > 0);
            return decryptor;
        }
    }
    return null;
}

/// Checked on 2026-12-31 on Red Frog Freight's own site (red-frog.org): the most one of
/// its high-sec contracts takes, in m³ and in ISK of collateral. PushX's own site gives
/// no limit, so none is kept for it.
pub const red_frog_highsec_m3: u64 = 845_000;
pub const red_frog_highsec_collateral_isk: u64 = 1_500_000_000;

comptime {
    // The list's page compares them in millionths of m³ and in cents.
    assert(red_frog_highsec_m3 * 1_000_000 <= std.math.maxInt(u64) and red_frog_highsec_collateral_isk * 100 <= std.math.maxInt(u64));
    assert(scc_surcharge_bp < whole_bp and tax_max_bp < whole_bp and npc_tax_bp <= tax_max_bp);
    assert(rig_saving_max_bp < whole_bp);
    for (std.enums.values(Structure)) |structure| {
        assert(structure.materialSavingBp() < whole_bp and structure.feeSavingBp() < whole_bp);
    }
    // Every raw material is on some planet, and the names are sorted and distinct.
    var every: u16 = 0;
    for (planet_raw_masks) |mask| every |= mask;
    assert(@popCount(every) == planet_raw_names.len);
    for (planet_raw_names[1..], 0..) |name, at| assert(std.mem.order(u8, planet_raw_names[at], name) == .lt);
    // The slot skills are distinct.
    for (slot_skills, 0..) |skill, at| {
        for (slot_skills[at + 1 ..]) |other| assert(skill.id != other.id);
    }
    // The decryptors are distinct, and none makes a chance more than doubled or nil.
    for (decryptors, 0..) |decryptor, at| {
        assert(decryptor.chance_bp > 0 and decryptor.chance_bp <= 2 * whole_bp);
        for (decryptors[at + 1 ..]) |other| assert(decryptor.id != other.id);
    }
}

const testing = std.testing;

test "by hand: a decryptor is found by its type, and no other type is one" {
    const parity = decryptorOf(34204).?;
    try testing.expectEqualStrings("Parity Decryptor", parity.name);
    try testing.expectEqual(@as(u32, 15_000), parity.chance_bp);
    try testing.expectEqual(@as(i8, 3), parity.runs);
    try testing.expectEqual(@as(i8, -2), decryptorOf(34203).?.material);
    try testing.expect(decryptorOf(34200) == null);
    try testing.expect(decryptorOf(34209) == null);
    try testing.expect(decryptorOf(0) == null);
}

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

test "by hand: each kind of planet has five raw materials, and Plasma has Robotics' four" {
    const four = planetRawBit("Base Metals").? | planetRawBit("Noble Metals").? | planetRawBit("Heavy Metals").? | planetRawBit("Non-CS Crystals").?;
    try testing.expectEqual(@as(u8, 1) << @backingInt(PlanetType.plasma), planetsWith(four));
    try testing.expectEqual(@as(?u16, null), planetRawBit("Robotics"));
    try testing.expectEqual(@as(u8, 0xff), planetsWith(0));
    // Aqueous Liquids is on every kind but Lava and Plasma.
    const aqueous = planetsWith(planetRawBit("Aqueous Liquids").?);
    try testing.expectEqual(@as(u32, 6), @popCount(aqueous));
    try testing.expect(aqueous & (@as(u8, 1) << @backingInt(PlanetType.lava)) == 0);
    try testing.expect(PlanetType.barren.holdsHighTech() and PlanetType.temperate.holdsHighTech());
    try testing.expect(!PlanetType.gas.holdsHighTech());
    try testing.expectEqualStrings("Temperate", PlanetType.temperate.label());
}
