//! Postgres: the wire protocol the storage component speaks to Postgres.
//!
//! Job:
//!   Frame frontend and backend messages of protocol 3.0 over fixed buffers. Startup,
//!   SCRAM authentication, queries and migrations come in later slices.
//!
//! Limits (src/constants.zig):
//!   postgres_message_size_max, postgres_startup_size_max.

pub const wire = @import("wire.zig");

test {
    _ = wire;
}
