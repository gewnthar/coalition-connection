//! ESI client.
//!
//! Job:
//!   Fetch data from EVE's ESI API for every other component, within ESI's limits: track
//!   each rate-limit group's token bucket from the response headers, stop before the error
//!   limit, honour Retry-After, use ETags to skip unchanged data, and walk paged routes.
//!   It never decides what to fetch; callers queue requests and it schedules them.
//!
//! Inputs:
//!   Queued requests (route, character, token) from other components; ESI responses.
//!
//! Outputs:
//!   Response bodies handed back to the caller, or an explicit error per request.
//!
//! Limits (src/constants.zig):
//!   esi_queue_open_max
//!   esi_requests_out_max
//!   esi_response_size_max
//!   esi_request_size_max
//!   esi_rate_limit_groups_max
//!   esi_error_limit_floor
//!   esi_retries_max
//!   esi_etag_size_max
//!   esi_expires_ahead_max_s
//!   esi_expires_default_s
//!   esi_page_reads_out_max
//!   esi_page_restarts_max
//!
//! Status: the route table, the request queue (core 22), the rate limits with retries
//! (core 23 and core 24), unchanged answers with paged reads (core 25), and the first
//! caller, each character's corporation and alliance (core 26), are built
//! (docs/roadmap.md).

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");

pub const route = @import("route.zig");
pub const answer = @import("answer.zig");
pub const queue = @import("queue.zig");
pub const limits = @import("limits.zig");
pub const cache = @import("cache.zig");
pub const pages = @import("pages.zig");
pub const affiliation = @import("affiliation.zig");
pub const affiliation_sweep = @import("affiliation_sweep.zig");
pub const id_sweep = @import("id_sweep.zig");
pub const names = @import("names.zig");
pub const names_sweep = @import("names_sweep.zig");
pub const names_store = @import("names_store.zig");
pub const industry = @import("industry.zig");
pub const industry_store = @import("industry_store.zig");
pub const industry_sweep = @import("industry_sweep.zig");
pub const online = @import("online.zig");
pub const time_in_game = @import("time_in_game.zig");
pub const inventory = @import("inventory.zig");
pub const inventory_store = @import("inventory_store.zig");
pub const inventory_walk = @import("inventory_walk.zig");
pub const planets = @import("planets.zig");
pub const contracts = @import("contracts.zig");
pub const projects = @import("projects.zig");
pub const projects_store = @import("projects_store.zig");
pub const projects_walk = @import("projects_walk.zig");
pub const industry_jobs = @import("industry_jobs.zig");
pub const dens = @import("dens.zig");
pub const dens_store = @import("dens_store.zig");
pub const dens_walk = @import("dens_walk.zig");
pub const fleet_walk = @import("fleet_walk.zig");
pub const fleet = @import("fleet.zig");
pub const industry_jobs_store = @import("industry_jobs_store.zig");
pub const attributes_store = @import("attributes_store.zig");
pub const contracts_store = @import("contracts_store.zig");
pub const contracts_walk = @import("contracts_walk.zig");
pub const planets_store = @import("planets_store.zig");
pub const planets_walk = @import("planets_walk.zig");
pub const structures_store = @import("structures_store.zig");
pub const online_sweep = @import("online_sweep.zig");
pub const affiliation_store = @import("affiliation_store.zig");
pub const character_parts = @import("character_parts.zig");
pub const spec = @import("spec.zig");
pub const character_store = @import("character_store.zig");
pub const character_reads = @import("character_reads.zig");
pub const character_reads_store = @import("character_reads_store.zig");

comptime {
    assert(constants.esi_error_limit_floor > 0);
    assert(constants.esi_requests_in_flight_max <= constants.http_connections_max);
}

test {
    _ = route;
    _ = answer;
    _ = queue;
    _ = limits;
    _ = cache;
    _ = pages;
    _ = affiliation;
    _ = affiliation_sweep;
    _ = id_sweep;
    _ = names;
    _ = names_sweep;
    _ = names_store;
    _ = industry;
    _ = industry_store;
    _ = industry_sweep;
    _ = online;
    _ = inventory;
    _ = inventory_store;
    _ = inventory_walk;
    _ = planets;
    _ = contracts;
    _ = projects;
    _ = projects_store;
    _ = projects_walk;
    _ = industry_jobs;
    _ = dens;
    _ = dens_store;
    _ = dens_walk;
    _ = fleet_walk;
    _ = fleet;
    _ = industry_jobs_store;
    _ = attributes_store;
    _ = contracts_store;
    _ = contracts_walk;
    _ = planets_store;
    _ = planets_walk;
    _ = structures_store;
    _ = @import("inventory_walk_test.zig");
    _ = online_sweep;
    _ = affiliation_store;
    _ = character_parts;
    _ = spec;
    _ = character_store;
    _ = character_reads;
    _ = character_reads_store;
    _ = @import("queue_test.zig");
    _ = @import("affiliation_sweep_test.zig");
    _ = @import("character_reads_test.zig");
}
