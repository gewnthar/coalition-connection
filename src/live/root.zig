//! Live updates: server-rendered pages plus a websocket that pushes changes.
//!
//! Job:
//!   Render pages as HTML on the server and, when something changes, push the changed
//!   fragment to every page watching it. Every event has an id, so a page that reconnects
//!   catches up from the last event it saw; every page still works with the socket down.
//!
//! Inputs:
//!   Change events from the other components (through Valkey pub/sub); HTTP and websocket
//!   connections from browsers.
//!
//! Outputs:
//!   HTML pages and websocket messages carrying page fragments.
//!
//! Limits (src/constants.zig):
//!   http_connections_max
//!   http_connection_entry_size_max
//!   http_request_size_max
//!   http_headers_max
//!   http_response_size_max
//!   http_response_headers_max
//!   http_response_head_room
//!   http_response_buffers_max
//!   websocket_connections_max
//!   websocket_message_size_max
//!   live_events_backlog_max
//!   live_events_backlog_bytes_max
//!
//! Status: the connection table (roadmap core 4) is in `connections.zig`, each
//! connection's state machine in `connection_state.zig`, the HTTP/1.1
//! request parser (roadmap core 5) in `http_request.zig`, and the response writer and the
//! router (roadmap core 6) in `http_response.zig` and `router.zig`, the client address
//! from X-Real-IP (roadmap core 50) in `client_ip.zig`, and the server loop that joins
//! them (roadmap core 3 and core 6) in `server.zig`, with the login routes (roadmap core
//! 18, part 1) in `login.zig`; the rest is a stub.
//! See docs/roadmap.md (core milestone, live-update slices).

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");

pub const client_ip = @import("client_ip.zig");
pub const connection_state = @import("connection_state.zig");
pub const connections = @import("connections.zig");
pub const http_request = @import("http_request.zig");
pub const http_response = @import("http_response.zig");
pub const login = @import("login.zig");
pub const leave_form = @import("leave_form.zig");
/// The account page's form, for fuzz/account_form.zig.
pub const account_page = @import("account_page.zig");
pub const contact_page = @import("contact_page.zig");
pub const group_list = @import("group_list.zig");
pub const groups_page = @import("groups_page.zig");
/// The inventory page: its query and its words.
pub const inventory_page = @import("inventory_page.zig");
/// The blueprint library: the inventory's rows, blueprints only, grouped by product.
pub const blueprints_page = @import("blueprints_page.zig");
/// The Build page: its address, what it works out, and its words.
pub const build_address = @import("build_address.zig");
pub const build_plan = @import("build_plan.zig");
pub const build_page = @import("build_page.zig");
pub const build_chain_page = @import("build_chain_page.zig");
pub const build_tree_page = @import("build_tree_page.zig");
pub const build_who_page = @import("build_who_page.zig");
pub const training_page = @import("training_page.zig");
pub const planets_address = @import("planets_address.zig");
pub const planets_page = @import("planets_page.zig");
/// What needs the pilot now: the front page's list.
pub const today_list = @import("today_list.zig");
/// The notifications page: its words and forms.
pub const notifications_page = @import("notifications_page.zig");
/// The stockpiles' pages: their addresses, form and words.
pub const stockpiles_page = @import("stockpiles_page.zig");
/// The scripted Valkey and SSO the login's tests and simulation run against.
pub const login_world = @import("login_world.zig");
pub const outgoing = @import("outgoing.zig");
pub const router = @import("router.zig");
pub const server = @import("server.zig");

comptime {
    assert(constants.websocket_connections_max <= constants.http_connections_max);
    assert(constants.websocket_message_size_max <= constants.http_response_size_max);
}

test "live: stub compiles and its limits are set" {
    try std.testing.expect(constants.http_connections_max > 0);
    try std.testing.expect(constants.http_request_size_max > 0);
    try std.testing.expect(constants.http_headers_max > 0);
    try std.testing.expect(constants.http_response_size_max > 0);
    try std.testing.expect(constants.http_response_buffers_max > 0);
    try std.testing.expect(constants.websocket_connections_max > 0);
    try std.testing.expect(constants.websocket_message_size_max > 0);
    try std.testing.expect(constants.live_events_backlog_max > 0);
    try std.testing.expect(constants.live_events_backlog_bytes_max > 0);
}

test {
    _ = client_ip;
    _ = connection_state;
    _ = connections;
    _ = http_request;
    _ = http_response;
    _ = login;
    _ = contact_page;
    _ = blueprints_page;
    _ = build_address;
    _ = build_plan;
    _ = training_page;
    _ = build_page;
    _ = build_chain_page;
    _ = build_tree_page;
    _ = build_who_page;
    _ = planets_address;
    _ = planets_page;
    _ = today_list;
    _ = outgoing;
    _ = router;
    _ = server;
    _ = @import("server_differential.zig");
}
