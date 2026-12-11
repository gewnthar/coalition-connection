//! Outgoing HTTPS: the app's only connections out, to EVE's hosts (roadmap core 7).
//!
//! Job:
//!   Exchange the login code, fetch EVE's signing keys and call ESI over TLS, without
//!   ever stalling the event loop. std's TLS client blocks until each step's bytes arrive,
//!   so it runs on a fixed pool of worker threads; the loop submits requests and polls for
//!   completions. std's moving parts (its TLS client, DNS lookup and Io) live only here:
//!   the core loop in src/io/ doesn't depend on this component.
//!
//! Inputs:
//!   Requests naming a host (`hosts.Host`: EVE's hosts only), the bytes to send and a
//!   buffer for the reply; the system CA bundle, read once at startup.
//!
//! Outputs:
//!   Completions: the reply's length, or a named error.
//!
//! Every certificate is checked against the system CA bundle and the host's name; every
//! connect, read and write has a timeout, and each exchange a deadline.
//!
//! Limits (src/constants.zig):
//!   outgoing_workers_max, outgoing_requests_max, outgoing_connect_timeout_ms,
//!   outgoing_step_timeout_ms, outgoing_request_timeout_ms, outgoing_dns_results_max,
//!   outgoing_tls_buffer_size.

pub const hosts = @import("hosts.zig");
pub const socket = @import("socket.zig");
pub const tls = @import("tls.zig");
pub const pool = @import("pool.zig");
pub const reply = @import("reply.zig");

test {
    _ = hosts;
    _ = socket;
    _ = tls;
    _ = pool;
    _ = reply;
}
