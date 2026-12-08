//! Postgres: the wire protocol the storage component speaks to Postgres.
//!
//! Job:
//!   Frame frontend and backend messages of protocol 3.0 over fixed buffers, and log in
//!   with SCRAM-SHA-256; run simple and extended queries with typed parameters over a
//!   fixed pool of connections, each query under a deadline. Migrations come in a later slice.
//!
//! Limits (src/constants.zig):
//!   postgres_message_size_max, postgres_startup_size_max, postgres_credential_size_max,
//!   postgres_scram_iterations_max, postgres_scram_salt_size_max,
//!   postgres_scram_message_size_max, postgres_parameters_max, postgres_columns_max,
//!   postgres_query_timeout_ns, postgres_login_timeout_ns.

pub const wire = @import("wire.zig");
pub const scram = @import("scram.zig");
pub const startup = @import("startup.zig");
pub const query = @import("query.zig");
pub const pool = @import("pool.zig");

test {
    _ = wire;
    _ = scram;
    _ = startup;
    _ = query;
    _ = pool;
}
