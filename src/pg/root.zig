//! Postgres: the wire protocol the storage component speaks to Postgres.
//!
//! Job:
//!   Frame frontend and backend messages of protocol 3.0 over fixed buffers, and log in
//!   with SCRAM-SHA-256. Queries and migrations come in later slices.
//!
//! Limits (src/constants.zig):
//!   postgres_message_size_max, postgres_startup_size_max, postgres_credential_size_max,
//!   postgres_scram_iterations_max, postgres_scram_salt_size_max,
//!   postgres_scram_message_size_max.

pub const wire = @import("wire.zig");
pub const scram = @import("scram.zig");
pub const startup = @import("startup.zig");

test {
    _ = wire;
    _ = scram;
    _ = startup;
}
