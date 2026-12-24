//! What each Postgres role may do (roadmap core 16): the grants `coalition-connection
//! migrate` gives the app's role, and the check the server runs before it serves.
//!
//! Job:
//!   Two roles share the database. The owner, `postgres_owner_username`, owns it and every
//!   table, sequence and function the migrations make; only the migrate command signs in
//!   as it. The app's role, `postgres_username`, owns nothing and may create nothing. After
//!   the migrations, every time, `Grants` gives the app's role what it uses: SELECT,
//!   INSERT, UPDATE and DELETE on every table, but only SELECT and INSERT on `audit_log`
//!   and only SELECT on `schema_migrations`; USAGE and SELECT on every sequence; EXECUTE on
//!   every function. Granting on every table in the schema covers a table a later
//!   migration adds without another change. It first takes back all the role held, so a
//!   privilege granted by hand once doesn't linger, and it all runs as one simple query,
//!   one transaction, so the role is never seen with UPDATE on the audit log in between.
//!
//!   `Check` is the server's: it reads the schema's version and whether its own role owns
//!   `audit_log` (or is a member of the role that does, as a superuser is) or may update,
//!   delete or truncate it. A role that could would be able to rewrite the audit log, or
//!   switch off the triggers that keep it append-only, so the server refuses to start.
//!
//!   Like query.zig and migrate.zig, the types do no I/O: the driver sends what they write
//!   and hands them each backend message.
//!
//! Inputs: backend messages, one at a time.
//!
//! Outputs: `Grants` ends done or with the SQLSTATE Postgres refused it with. `Check` ends
//! with `ready` (the binary's version, and the role kept apart from the audit log),
//! `older` (a smaller version, or no `schema_migrations` table yet: the migrate unit
//! hasn't finished), or an error that names why the server must not start.
//!
//! Limits: one row read back.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const wire = @import("wire.zig");
const query = @import("query.zig");
const driver = @import("driver.zig");

const app = constants.postgres_username;

/// The grants, run by the owner after every migration. The first statement refuses to run
/// as the app's own role, which could only grant itself what it owns already. The
/// database's TEMPORARY privilege goes too: the app makes no temporary table.
pub const grant_text =
    "DO $grant$ BEGIN IF current_user = '" ++ app ++ "' THEN " ++
    "RAISE EXCEPTION 'migrate signs in as the owner, never as " ++ app ++ "'; END IF; END $grant$;\n" ++
    "REVOKE CREATE ON SCHEMA public FROM PUBLIC;\n" ++
    "GRANT USAGE ON SCHEMA public TO " ++ app ++ ";\n" ++
    "DO $database$ BEGIN EXECUTE format('REVOKE CREATE, TEMPORARY ON DATABASE %I FROM PUBLIC, " ++ app ++
    "', current_database()); END $database$;\n" ++
    "REVOKE ALL ON ALL TABLES IN SCHEMA public FROM " ++ app ++ ";\n" ++
    "GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO " ++ app ++ ";\n" ++
    "REVOKE UPDATE, DELETE ON audit_log FROM " ++ app ++ ";\n" ++
    "REVOKE INSERT, UPDATE, DELETE ON schema_migrations FROM " ++ app ++ ";\n" ++
    "REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM " ++ app ++ ";\n" ++
    "GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO " ++ app ++ ";\n" ++
    "GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO " ++ app;

/// The server's check: the schema's version, then whether the role it signed in as owns
/// `audit_log` or shares its owner's rights, then whether it may change the log's rows.
/// A database with no `schema_migrations` table yet is refused with 42P01, which the
/// check reads as `older`.
pub const check_text =
    "SELECT coalesce(max(version), 0)::int4, " ++
    "coalesce((SELECT pg_has_role(current_user, relowner, 'MEMBER') FROM pg_class " ++
    "WHERE oid = to_regclass('audit_log')), false), " ++
    "coalesce(has_table_privilege(current_user, to_regclass('audit_log')::oid, 'UPDATE, DELETE, TRUNCATE'), false) " ++
    "FROM schema_migrations";

pub const CheckRead = query.Statement(check_text, &.{}, &.{ .int4, .bool, .bool });

/// The SQLSTATE Postgres answers a query on a table that doesn't exist with.
const undefined_table = "42P01".*;

pub const Error = query.Error || error{
    /// Postgres refused the query; `failed` holds its SQLSTATE.
    RoleQueryFailed,
    /// The grants ended inside a transaction, which a simple query never leaves open.
    TransactionLeftOpen,
    /// The database records a version above the binary's.
    SchemaNewer,
    /// The check's row is missing, repeated, or holds a value out of range.
    SchemaInvalid,
    /// The server's role owns `audit_log`, or is a member of the role that does.
    AuditLogOwned,
    /// The server's role may update, delete or truncate `audit_log`.
    AuditLogWritable,
};

/// What the check found.
pub const Found = enum { ready, older };

/// The grants as a driver job. The driver reports only that the exchange failed;
/// `failure` keeps the reason, and `failed` the SQLSTATE when Postgres refused it.
pub const GrantExchange = struct {
    query: query.Query = undefined,
    done: bool = false,
    failure: ?Error = null,
    failed: ?[5]u8 = null,

    pub fn exchange(self: *GrantExchange) driver.Exchange {
        assert(!self.done);
        assert(self.failure == null);
        return .{ .context = self, .start = start, .receive = receive };
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *GrantExchange = @ptrCast(@alignCast(context));
        assert(!self.done and self.failure == null);
        self.query = query.startSimple(writer, grant_text) catch |err| return self.fail(err);
        assert(writer.written().len > grant_text.len);
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const self: *GrantExchange = @ptrCast(@alignCast(context));
        _ = writer;
        assert(!self.done and self.failure == null);
        const step = self.query.receive(frame) catch |err| return self.fail(err);
        switch (step) {
            // GRANT and REVOKE return no rows; a row would mean another query ran.
            .row => return self.fail(error.UnexpectedMessage),
            .pending => return .pending,
            .done => |outcome| {
                if (outcome.sqlstate) |sqlstate| {
                    self.failed = sqlstate;
                    return self.fail(error.RoleQueryFailed);
                }
                if (outcome.status != .idle) return self.fail(error.TransactionLeftOpen);
                self.done = true;
                return .{ .done = .idle };
            },
        }
    }

    fn fail(self: *GrantExchange, err: Error) error{ExchangeFailed} {
        assert(self.failure == null);
        assert(!self.done);
        self.failure = err;
        return error.ExchangeFailed;
    }
};

/// The server's check as a driver job, for a binary built for `version_latest`.
/// `found` is set once it ends well; `failure` keeps why it didn't.
pub fn CheckExchange(comptime version_latest: u32) type {
    comptime assert(version_latest > 0 and version_latest < std.math.maxInt(i32));
    return struct {
        const Self = @This();

        query: query.Query = undefined,
        rows: u32 = 0,
        version: u32 = 0,
        owned: bool = false,
        writable: bool = false,
        found: ?Found = null,
        failure: ?Error = null,
        failed: ?[5]u8 = null,

        pub fn exchange(self: *Self) driver.Exchange {
            assert(self.found == null);
            assert(self.failure == null and self.rows == 0);
            return .{ .context = self, .start = start, .receive = receive };
        }

        fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.found == null and self.failure == null);
            self.query = query.startExtended(writer, CheckRead, &.{}) catch |err| return self.fail(err);
            assert(writer.written().len > check_text.len);
        }

        fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
            const self: *Self = @ptrCast(@alignCast(context));
            _ = writer;
            assert(self.found == null and self.failure == null);
            const step = self.query.receive(frame) catch |err| return self.fail(err);
            switch (step) {
                .pending => return .pending,
                .row => |row| {
                    var taken = row;
                    self.take(&taken) catch |err| return self.fail(err);
                    return .pending;
                },
                .done => |outcome| {
                    self.found = self.decide(outcome) catch |err| return self.fail(err);
                    return .{ .done = outcome.status };
                },
            }
        }

        /// The one row: the version, owned, writable. Read as bounded values, never trusted.
        fn take(self: *Self, row: *query.Row) Error!void {
            assert(row.columns == 3);
            assert(self.rows <= 1);
            self.rows += 1;
            if (self.rows > 1) return error.SchemaInvalid;
            const version_bytes = try row.field() orelse return error.SchemaInvalid;
            const owned_bytes = try row.field() orelse return error.SchemaInvalid;
            const writable_bytes = try row.field() orelse return error.SchemaInvalid;
            const version = query.decodeInt(i32, version_bytes) catch return error.SchemaInvalid;
            if (version < 0) return error.SchemaInvalid;
            self.version = @intCast(version);
            self.owned = query.decodeBool(owned_bytes) catch return error.SchemaInvalid;
            self.writable = query.decodeBool(writable_bytes) catch return error.SchemaInvalid;
        }

        /// The query ended: older, newer, ready, or a role that must not serve. A newer
        /// schema is refused before the audit log is looked at, and ownership before
        /// rights, since an owner may always change its table.
        fn decide(self: *Self, outcome: query.Outcome) Error!Found {
            assert(self.rows <= 1);
            assert(self.found == null);
            if (outcome.sqlstate) |sqlstate| {
                if (std.mem.eql(u8, &sqlstate, &undefined_table)) return .older;
                self.failed = sqlstate;
                return error.RoleQueryFailed;
            }
            if (outcome.status != .idle) return error.TransactionLeftOpen;
            if (self.rows != 1) return error.SchemaInvalid;
            if (self.version > version_latest) return error.SchemaNewer;
            if (self.version < version_latest) return .older;
            if (self.owned) return error.AuditLogOwned;
            if (self.writable) return error.AuditLogWritable;
            return .ready;
        }

        fn fail(self: *Self, err: Error) error{ExchangeFailed} {
            assert(self.failure == null);
            assert(self.found == null);
            self.failure = err;
            return error.ExchangeFailed;
        }
    };
}

test "roles: the grants name the app's role and keep it from changing the audit log" {
    try std.testing.expect(std.mem.find(u8, grant_text, "REVOKE UPDATE, DELETE ON audit_log FROM coalition_app") != null);
    try std.testing.expect(std.mem.find(u8, grant_text, "REVOKE INSERT, UPDATE, DELETE ON schema_migrations FROM coalition_app") != null);
    // The audit log's revoke follows the grant on every table, or the grant would undo it.
    const granted = std.mem.find(u8, grant_text, "GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES").?;
    const revoked = std.mem.find(u8, grant_text, "REVOKE UPDATE, DELETE ON audit_log").?;
    try std.testing.expect(granted < revoked);
    try std.testing.expect(std.mem.find(u8, grant_text, "TRUNCATE") == null);
}
