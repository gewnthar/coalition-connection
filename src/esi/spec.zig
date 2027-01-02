//! What the app needs of ESI's published spec, for tools/esi_spec_check.zig: each route of
//! route.zig with its method and path as the spec writes them, the scope the app asks
//! for it, and the fields its parser requires, kept beside each parser. Also the routes
//! the app means to read next, whose spec text the check prints.

const std = @import("std");
const assert = std.debug.assert;
const route = @import("route.zig");
const scopes = @import("../sso/scopes.zig");
const affiliation = @import("affiliation.zig");
const character_parts = @import("character_parts.zig");
const names = @import("names.zig");
const inventory = @import("inventory.zig");
const industry = @import("industry.zig");
const planets = @import("planets.zig");
const contracts = @import("contracts.zig");
const projects = @import("projects.zig");
const industry_jobs = @import("industry_jobs.zig");
const dens = @import("dens.zig");
const fleet = @import("fleet.zig");

const Route = route.Route;

pub const Entry = struct {
    route: Route,
    /// The scope the app asks for the route; null for a public one.
    scope: ?[]const u8,
    fields: []const []const u8,
};

const wallet_scope = "esi-wallet.read_character_wallet.v1";

/// One entry a route, in `Route`'s order.
pub const entries = [_]Entry{
    .{ .route = .affiliation, .scope = null, .fields = &affiliation.spec_fields },
    .{ .route = .skills, .scope = "esi-skills.read_skills.v1", .fields = &character_parts.skills_spec_fields },
    .{ .route = .skillqueue, .scope = "esi-skills.read_skillqueue.v1", .fields = &character_parts.queue_spec_fields },
    .{ .route = .location, .scope = "esi-location.read_location.v1", .fields = &character_parts.location_spec_fields },
    .{ .route = .ship, .scope = "esi-location.read_ship_type.v1", .fields = &character_parts.ship_spec_fields },
    .{ .route = .wallet, .scope = wallet_scope, .fields = &character_parts.wallet_spec_fields },
    // Nothing reads the journal yet: its scope is checked, and no field.
    .{ .route = .wallet_journal, .scope = wallet_scope, .fields = &.{} },
    .{ .route = .names, .scope = null, .fields = &names.spec_fields },
    .{ .route = .online, .scope = "esi-location.read_online.v1", .fields = &character_parts.online_spec_fields },
    .{ .route = .assets, .scope = "esi-assets.read_assets.v1", .fields = &inventory.assets_spec_fields },
    .{ .route = .blueprints, .scope = "esi-characters.read_blueprints.v1", .fields = &inventory.blueprints_spec_fields },
    .{ .route = .asset_names, .scope = "esi-assets.read_assets.v1", .fields = &inventory.names_spec_fields },
    .{ .route = .structure, .scope = "esi-universe.read_structures.v1", .fields = &inventory.structure_spec_fields },
    .{ .route = .market_prices, .scope = null, .fields = &industry.prices_spec_fields },
    .{ .route = .industry_systems, .scope = null, .fields = &industry.systems_spec_fields },
    .{ .route = .planets, .scope = planets_scope, .fields = &planets.colonies_spec_fields },
    .{ .route = .colony, .scope = planets_scope, .fields = &planets.layout_spec_fields },
    .{ .route = .character_contracts, .scope = "esi-contracts.read_character_contracts.v1", .fields = &contracts.spec_fields },
    .{ .route = .corporation_contracts, .scope = "esi-contracts.read_corporation_contracts.v1", .fields = &contracts.spec_fields },
    .{ .route = .corporation_projects, .scope = projects_scope, .fields = &projects.listing_spec_fields },
    .{ .route = .corporation_project, .scope = projects_scope, .fields = &projects.detail_spec_fields },
    .{ .route = .industry_jobs, .scope = "esi-industry.read_character_jobs.v1", .fields = &industry_jobs.spec_fields },
    .{ .route = .dens, .scope = dens_scope, .fields = &dens.list_spec_fields },
    .{ .route = .den, .scope = dens_scope, .fields = &dens.detail_spec_fields },
    .{ .route = .den_operations, .scope = operations_scope, .fields = &dens.operations_spec_fields },
    .{ .route = .den_operation, .scope = operations_scope, .fields = &dens.operation_spec_fields },
    .{ .route = .attributes, .scope = "esi-skills.read_skills.v1", .fields = &character_parts.attributes_spec_fields },
    .{ .route = .fleet, .scope = fleet_scope, .fields = &fleet.fleet_spec_fields },
    .{ .route = .fleet_members, .scope = fleet_scope, .fields = &fleet.members_spec_fields },
};

const fleet_scope = "esi-fleets.read_fleet.v1";

const planets_scope = "esi-planets.manage_planets.v1";
const dens_scope = "esi-structures.read_character.v1";
const operations_scope = "esi-activities.read_character.v1";
const projects_scope = "esi-corporations.read_projects.v1";

/// Routes the app means to read next: their whole spec text is printed. A path ending in
/// "/" names every route below it too.
pub const coming = [_][]const u8{};

comptime {
    @setEvalBranchQuota(10_000);
    assert(entries.len == std.enums.values(Route).len);
    for (entries, 0..) |entry, at| {
        assert(@backingInt(entry.route) == at);
        if (entry.scope) |scope| assert(scopes.bitOf(scope) != null);
        assert((entry.scope != null) == entry.route.info().token);
    }
    // Each scope is one the app asks for the part that reads the route; Inventory's routes
    // (assets, blueprints, their names and structures) share its scopes.
    for (std.enums.values(character_parts.Part)) |part| {
        const asked = part.scope();
        assert(scopes.bitOf(entries[@backingInt(part.routeOf())].scope.?).? & asked != 0);
        if (part == .inventory) {
            for ([_]Route{ .blueprints, .asset_names, .structure }) |shared| {
                assert(scopes.bitOf(entries[@backingInt(shared)].scope.?).? & asked != 0);
            }
        }
    }
}

/// The route's path as the spec writes it, its IDs named as the spec names them.
pub fn pathOf(entry: *const Entry, buffer: *[128]u8) []const u8 {
    const info = entry.route.info();
    assert(info.before.len > 0 and info.before.len + info.after.len < buffer.len - 32);
    const id: []const u8 = switch (info.subject) {
        .none => "",
        .character => "{character_id}",
        .structure => "{structure_id}",
        .colony, .den, .operation => "{character_id}",
        .corporation, .project => "{corporation_id}",
        .fleet => "{fleet_id}",
    };
    const planet: []const u8 = switch (info.subject) {
        .colony => "{planet_id}",
        .project => "{project_id}",
        .den => "{mercenary_den_id}",
        .operation => "{operation_id}",
        else => "",
    };
    // With the assertion above: the longest ID and planet placeholders fit the 32 bytes left.
    comptime assert("{character_id}".len + "{mercenary_den_id}".len <= 32);
    const path = std.fmt.bufPrint(buffer, "{s}{s}{s}{s}", .{ info.before, id, info.after, planet }) catch unreachable;
    assert(path[0] == '/' and path[path.len - 1] != '/');
    return path;
}

pub fn methodOf(entry: *const Entry) []const u8 {
    const method: []const u8 = switch (entry.route.info().method) {
        .get => "get",
        .post => "post",
    };
    assert(method.len >= 3);
    assert(std.ascii.isLower(method[0]));
    return method;
}

const testing = std.testing;

test "spec: each route's path is the spec's, its IDs named" {
    var buffer: [128]u8 = undefined;
    try testing.expectEqualStrings("/characters/{character_id}/skills", pathOf(&entries[@backingInt(Route.skills)], &buffer));
    try testing.expectEqualStrings("/universe/structures/{structure_id}", pathOf(&entries[@backingInt(Route.structure)], &buffer));
    try testing.expectEqualStrings("/characters/{character_id}/assets/names", pathOf(&entries[@backingInt(Route.asset_names)], &buffer));
    try testing.expectEqualStrings("/markets/prices", pathOf(&entries[@backingInt(Route.market_prices)], &buffer));
    try testing.expectEqualStrings("/characters/{character_id}/planets/{planet_id}", pathOf(&entries[@backingInt(Route.colony)], &buffer));
    try testing.expectEqualStrings("/characters/{character_id}/planets", pathOf(&entries[@backingInt(Route.planets)], &buffer));
    try testing.expectEqualStrings("/corporations/{corporation_id}/projects", pathOf(&entries[@backingInt(Route.corporation_projects)], &buffer));
    try testing.expectEqualStrings("/corporations/{corporation_id}/projects/{project_id}", pathOf(&entries[@backingInt(Route.corporation_project)], &buffer));
    try testing.expectEqualStrings("/characters/{character_id}/industry/jobs", pathOf(&entries[@backingInt(Route.industry_jobs)], &buffer));
    try testing.expectEqualStrings("/characters/{character_id}/structures/mercenary-dens", pathOf(&entries[@backingInt(Route.dens)], &buffer));
    try testing.expectEqualStrings("/characters/{character_id}/structures/mercenary-dens/{mercenary_den_id}", pathOf(&entries[@backingInt(Route.den)], &buffer));
    try testing.expectEqualStrings("/characters/{character_id}/mercenary-tactical-operations", pathOf(&entries[@backingInt(Route.den_operations)], &buffer));
    try testing.expectEqualStrings("/characters/{character_id}/fleet", pathOf(&entries[@backingInt(Route.fleet)], &buffer));
    try testing.expectEqualStrings("/fleets/{fleet_id}/members", pathOf(&entries[@backingInt(Route.fleet_members)], &buffer));
    try testing.expectEqualStrings("/characters/{character_id}/mercenary-tactical-operations/{operation_id}", pathOf(&entries[@backingInt(Route.den_operation)], &buffer));
    try testing.expectEqualStrings("post", methodOf(&entries[@backingInt(Route.names)]));
    try testing.expectEqualStrings("get", methodOf(&entries[@backingInt(Route.wallet)]));
}
