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
//!
//! Status: the route table, the request queue (core 22) and the rate limits with retries
//! (core 23 and core 24) are built, with no caller yet; caching and pages follow
//! (docs/roadmap.md, core 25 and core 26).

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");

pub const route = @import("route.zig");
pub const answer = @import("answer.zig");
pub const queue = @import("queue.zig");
pub const limits = @import("limits.zig");
pub const cache = @import("cache.zig");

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
    _ = @import("queue_test.zig");
}
