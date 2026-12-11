//! Valkey: the wire protocol the storage component speaks to Valkey.
//!
//! Job:
//!   Encode commands and decode replies (RESP3) over fixed buffers; log in with HELLO and
//!   AUTH and send the commands sessions and queues use (GET, SET with an expiry, DEL,
//!   EXPIRE, list pushes and pops) over a fixed pool of connections, each command under a
//!   deadline, driven from the event loop over the I/O boundary (driver.zig). Pub/sub
//!   comes in a later slice.
//!
//! Limits (src/constants.zig):
//!   valkey_connections_max, valkey_message_size_max, valkey_command_arguments_max,
//!   valkey_reply_values_max, valkey_reply_depth_max, valkey_line_size_max,
//!   valkey_command_timeout_ns, valkey_login_timeout_ns, valkey_expiry_seconds_max.

pub const resp3 = @import("resp3.zig");
pub const commands = @import("commands.zig");
pub const pool = @import("pool.zig");
pub const driver = @import("driver.zig");

test {
    _ = resp3;
    _ = commands;
    _ = pool;
    _ = driver;
}
