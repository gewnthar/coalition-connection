//! EVE's static data (roadmap core 70): types, groups, categories, planet schematics and
//! solar systems, loaded from CCP's export at sde.evetech.net and kept in Postgres.
//!
//!   tables.zig   the tables and every table and field name, in one compile-time list
//!   records.zig  one record's reader
//!   index.zig    the index's reader, and the check on every path followed
//!   stream.zig   one download, read as it arrives on an outgoing worker
//!   store.zig    the schema, the statements, and the store that runs them
//!   loader.zig   the loop's side: when to look, what to load, one table at a time

pub const tables = @import("tables.zig");
pub const records = @import("records.zig");
pub const index = @import("index.zig");
pub const stream = @import("stream.zig");
pub const store = @import("store.zig");
pub const loader = @import("loader.zig");

test {
    _ = tables;
    _ = records;
    _ = index;
    _ = stream;
    _ = store;
    _ = loader;
}
