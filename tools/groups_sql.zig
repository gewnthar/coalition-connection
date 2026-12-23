//! Prints, on stderr, the SQL that tools/groups_race.sh runs against a real Postgres: every
//! migration in order, as the server applies them, then the group statements an ask races
//! (ask, join, add, approve), each as a prepared statement named after its action.
//! Built and run by `zig build groups-sql`; never installed.

const std = @import("std");
const assert = std.debug.assert;
const app = @import("coalition_connection");
const migrate = app.pg.migrate;
const groups = app.storage.groups;
const query = app.pg.query;

/// The actions an ask can race, and the ask itself.
const raced = [_]groups.Action{ .ask, .join, .add, .approve };

pub fn main() void {
    comptime assert(migrate.schema.len > 0);
    inline for (migrate.schema, 0..) |migration, index| {
        comptime assert(migration.version == index + 1);
        std.debug.print("{s}\n;\n", .{migration.sql});
    }
    inline for (raced) |action| {
        const Statement = groups.StatementOf(action);
        // tools/groups_race.sh finds each statement as one line beginning "PREPARE ".
        comptime assert(std.mem.findScalar(u8, Statement.text, '\n') == null);
        std.debug.print("PREPARE group_{s} ({s}) AS {s};\n", .{
            @tagName(action), comptime typeNames(Statement.parameter_types), Statement.text,
        });
    }
}

/// The parameter types as PREPARE lists them: "int8, bool, int8".
fn typeNames(comptime types: []const query.Type) []const u8 {
    comptime assert(types.len > 0);
    var names: []const u8 = "";
    for (types, 0..) |kind, index| {
        names = names ++ (if (index == 0) "" else ", ") ++ @tagName(kind);
    }
    comptime assert(names.len >= 4 * types.len);
    return names;
}
