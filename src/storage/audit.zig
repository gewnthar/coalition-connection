//! The audit log (roadmap core 16): append-only entries for admin actions and views of a
//! member's private data, in Postgres.
//!
//! Job:
//!   Record who did what, when, and to whom. An entry is written once by one INSERT and
//!   never changed: this file holds no statement that updates or deletes an entry, and
//!   the table's triggers refuse an ordinary UPDATE, DELETE or TRUNCATE with their own
//!   SQLSTATE, so a later statement can't rewrite the trail by mistake. An insert's time is
//!   always the server's. The triggers don't stop the table's owner, which the app's role
//!   is: it could disable them or drop the table. Holding the trail against the app itself
//!   needs a separate owner role that grants the app only INSERT and SELECT.
//!
//! Inputs:
//!   An `Entry`: the acting user, an action code fixed at compile time, the user acted on
//!   (none for an action on no one person), and a short detail. The backend's answers,
//!   one message at a time; the entry ID read back is untrusted and parsed with a named
//!   error.
//!
//! Outputs:
//!   Once the job ends well, the new entry's ID. On any failure, `failure` (and `sqlstate`
//!   for a refused statement) says why. The time is Postgres's statement_timestamp(), when
//!   the INSERT began.
//!
//! Limits (src/constants.zig): audit_action_size_max, audit_detail_size_max, and the
//! whole entry inside audit_entry_size_max.
//!
//! Like the users jobs (src/users/choose.zig), the job is a driver `Exchange` whose context
//! is this struct: it must stay where it is until the driver hands back its end.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");

/// A user's ID, as the users table numbers them from 1.
pub const UserId = @import("../users/root.zig").UserId;

pub const action_size_max: u32 = constants.audit_action_size_max;
pub const detail_size_max: u32 = constants.audit_detail_size_max;

/// The SQLSTATE the table's triggers raise for an UPDATE, DELETE or TRUNCATE. A code of
/// the app's own, in a class Postgres leaves to applications (as users/root.zig's are),
/// so no other refusal is read as an attempt to rewrite the log.
pub const append_only_sqlstate = "UA001";

/// The migration that makes the table: its checks repeat the rules `appendParameters`
/// applies (matched by hand to `actionValid` and `detailValid`), so a row that skips the
/// app's checks is refused all the same. A trigger sets each row's time to the statement's,
/// whatever the insert names. No foreign key to users: the trail outlives whatever happens
/// to the people in it.
pub const schema_sql = std.fmt.comptimePrint(
    \\CREATE TABLE audit_log (
    \\    id int8 GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    \\    at timestamptz NOT NULL DEFAULT now(),
    \\    actor_user_id int8 NOT NULL CHECK (actor_user_id > 0),
    \\    action text NOT NULL CHECK (octet_length(action) BETWEEN 1 AND {d}
    \\        AND action ~ '^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)*$'),
    \\    subject_user_id int8 CHECK (subject_user_id > 0),
    \\    detail text NOT NULL CHECK (octet_length(detail) <= {d} AND detail !~ '[[:cntrl:]]')
    \\);
    \\CREATE FUNCTION audit_log_stamp() RETURNS trigger LANGUAGE plpgsql AS $stamp$
    \\BEGIN
    \\    NEW.at := statement_timestamp();
    \\    RETURN NEW;
    \\END
    \\$stamp$;
    \\CREATE TRIGGER audit_log_time BEFORE INSERT ON audit_log
    \\    FOR EACH ROW EXECUTE FUNCTION audit_log_stamp();
    \\CREATE INDEX audit_log_subject ON audit_log (subject_user_id, at) WHERE subject_user_id IS NOT NULL;
    \\CREATE FUNCTION audit_log_refuse() RETURNS trigger LANGUAGE plpgsql AS $refuse$
    \\BEGIN
    \\    RAISE EXCEPTION 'the audit log is append-only' USING ERRCODE = '{s}';
    \\END
    \\$refuse$;
    \\CREATE TRIGGER audit_log_no_change BEFORE UPDATE OR DELETE ON audit_log
    \\    FOR EACH ROW EXECUTE FUNCTION audit_log_refuse();
    \\CREATE TRIGGER audit_log_no_truncate BEFORE TRUNCATE ON audit_log
    \\    FOR EACH STATEMENT EXECUTE FUNCTION audit_log_refuse()
, .{ action_size_max, detail_size_max, append_only_sqlstate });

/// Writes one entry and returns its ID. The only statement on the table.
pub const Append = query.Statement(
    "INSERT INTO audit_log (actor_user_id, action, subject_user_id, detail) VALUES ($1, $2, $3, $4) RETURNING id",
    &.{ .int8, .text, .int8, .text },
    &.{.int8},
);

pub const Error = query.Error || error{
    /// An actor or subject ID of zero or above int8's range.
    UserIdInvalid,
    /// An action code that is empty, too long, or not dot-separated words of a-z, 0-9 and
    /// _, each starting with a letter.
    ActionInvalid,
    /// A detail that is too long, not UTF-8, or holds a control character.
    DetailInvalid,
    /// An entry ID read back that is null, not an int8, or not above zero.
    EntryIdInvalid,
    /// The statement returned no row, though an INSERT that succeeds returns one.
    RowMissing,
    /// The statement returned more than its one row.
    RowsTooMany,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

/// What an entry records. Make the action with `Action.named`, which checks the code when
/// the program compiles; `appendParameters` checks it again in case one was built by hand.
pub const Entry = struct {
    actor: UserId,
    action: Action,
    subject: ?UserId,
    detail: []const u8,
};

/// An action code, checked when the program compiles.
pub const Action = struct {
    code: []const u8,

    pub fn named(comptime code: []const u8) Action {
        comptime if (!actionValid(code)) @compileError("audit: action code '" ++ code ++ "' is invalid");
        return .{ .code = code };
    }
};

/// Whether `code` is 1 to `action_size_max` bytes of dot-separated words, each a lowercase
/// letter then lowercase letters, digits or underscores.
pub fn actionValid(code: []const u8) bool {
    if (code.len == 0 or code.len > action_size_max) return false;
    var word_start = true;
    var dots: u32 = 0;
    for (code) |byte| {
        const letter = byte >= 'a' and byte <= 'z';
        if (word_start) {
            if (!letter) return false;
            word_start = false;
        } else if (byte == '.') {
            word_start = true;
            dots += 1;
        } else if (!letter and !(byte >= '0' and byte <= '9') and byte != '_') {
            return false;
        }
    }
    assert(code[0] >= 'a' and code[0] <= 'z');
    assert(dots < code.len); // Each dot follows a letter or digit, so dots never fill the code.
    return !word_start; // A trailing dot leaves an empty last word.
}

/// Whether `detail` fits and is UTF-8 with no control character: no C0 byte, no DEL, and
/// no C1 code point (U+0080 to U+009F), as Postgres's [[:cntrl:]] matches them.
pub fn detailValid(detail: []const u8) bool {
    if (detail.len > detail_size_max) return false;
    if (!std.unicode.utf8ValidateSlice(detail)) return false;
    var checked: u32 = 0;
    for (detail, 0..) |byte, index| {
        if (byte < 0x20 or byte == 0x7f) return false;
        // In valid UTF-8, 0xC2 leads exactly the two-byte code points U+0080 to U+00BF.
        if (byte == 0xc2 and detail[index + 1] <= 0x9f) return false;
        checked += 1;
    }
    assert(checked == detail.len);
    assert(checked <= detail_size_max);
    return true;
}

/// `Append`'s parameters for `entry`, or why it can't be written.
pub fn appendParameters(entry: *const Entry) Error!Append.Parameters {
    const actor = try userIdValue(entry.actor);
    const subject: ?query.Value = if (entry.subject) |user| .{ .int8 = try userIdValue(user) } else null;
    if (!actionValid(entry.action.code)) return error.ActionInvalid;
    if (!detailValid(entry.detail)) return error.DetailInvalid;
    const parameters: Append.Parameters = .{
        .{ .int8 = actor },
        .{ .text = entry.action.code },
        subject,
        .{ .text = entry.detail },
    };
    assert(parameters[1].?.text.len <= action_size_max);
    assert(parameters[3].?.text.len <= detail_size_max);
    return parameters;
}

fn userIdValue(user: UserId) Error!i64 {
    if (user == 0 or user > std.math.maxInt(i64)) return error.UserIdInvalid;
    assert(user > 0);
    assert(user <= std.math.maxInt(i64));
    return @intCast(user);
}

/// The entry ID `Append` returns, from its one field as `query.Row.field` gives it.
pub fn decodeEntryId(field: ?[]const u8) Error!u64 {
    const bytes = field orelse return error.EntryIdInvalid;
    const id = query.decodeInt(i64, bytes) catch return error.EntryIdInvalid;
    if (id <= 0) return error.EntryIdInvalid;
    assert(bytes.len == 8);
    assert(id > 0);
    return @intCast(id);
}

/// One entry's write: a Postgres job for the driver.
pub const Write = struct {
    entry: Entry,
    query: query.Query = undefined,
    id: u64 = 0,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    /// `entry.detail` must stay put until the driver starts the job (the Bind copies it
    /// then). An entry that breaks the rules fails the job's start with a named error.
    pub fn init(entry: Entry) Write {
        assert(entry.action.code.len > 0);
        assert(actionValid(entry.action.code)); // Codes come from `Action.named`.
        return .{ .entry = entry };
    }

    /// The job to submit. `self` must stay put until the driver ends it.
    pub fn exchange(self: *Write) driver.Exchange {
        assert(!self.done and self.id == 0);
        assert(self.failure == null);
        return .{ .context = self, .start = start, .receive = receive };
    }

    /// The new entry's ID, once the job ended well.
    pub fn entryId(self: *const Write) u64 {
        assert(self.done and self.failure == null);
        assert(self.id > 0);
        return self.id;
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *Write = @ptrCast(@alignCast(context));
        assert(!self.done and self.id == 0);
        const parameters = appendParameters(&self.entry) catch |err| return self.fail(err);
        self.query = query.startExtended(writer, Append, &parameters) catch |err| return self.fail(err);
        assert(self.query.state == .awaiting_parse);
        assert(writer.written().len > 0);
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const self: *Write = @ptrCast(@alignCast(context));
        assert(!self.done and self.failure == null);
        assert(self.query.state != .done); // The driver hands nothing on after the end.
        _ = writer; // One statement: nothing more to send.
        const step = self.query.receive(frame) catch |err| return self.fail(err);
        switch (step) {
            .pending => return .pending,
            .row => |row| {
                var fields = row;
                self.takeRow(&fields) catch |err| return self.fail(err);
                return .pending;
            },
            .done => |outcome| {
                self.done = true;
                if (outcome.sqlstate) |sqlstate| {
                    // The statement ended in the protocol: the connection stays usable.
                    self.sqlstate = sqlstate;
                    self.failure = error.QueryRefused;
                } else if (self.id == 0) {
                    self.failure = error.RowMissing;
                }
                return .{ .done = outcome.status };
            },
        }
    }

    fn takeRow(self: *Write, row: *query.Row) Error!void {
        assert(!self.done);
        assert(row.columns == 1);
        if (self.id != 0) return error.RowsTooMany;
        self.id = try decodeEntryId(try row.field());
        assert(self.failure == null);
    }

    fn fail(self: *Write, err: Error) error{ExchangeFailed} {
        assert(self.failure == null);
        assert(!self.done);
        self.failure = err;
        return error.ExchangeFailed;
    }
};

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const removed = Action.named("admin.group.member_removed");

test "audit: action codes are dot-separated lowercase words" {
    const good = [_][]const u8{ "a", "admin.group.member_removed", "view.characters2", "x_y.z" };
    for (good) |code| try testing.expect(actionValid(code));
    const longest: [action_size_max]u8 = @splat('a');
    try testing.expect(actionValid(&longest));
    const bad = [_][]const u8{ "", "Admin", "admin.", ".admin", "admin..group", "1admin", "admin._x", "admin group", "admin-group", "admin.é" };
    for (bad) |code| try testing.expect(!actionValid(code));
    const too_long: [action_size_max + 1]u8 = @splat('a');
    try testing.expect(!actionValid(&too_long));
}

test "audit: a detail is short UTF-8 with no control character" {
    const good = [_][]const u8{ "", "removed from Fleet Command", "Gewnthar's alt", "café ¡ U+00A0:\u{a0}", "日本語" };
    for (good) |detail| try testing.expect(detailValid(detail));
    const longest: [detail_size_max]u8 = @splat('x');
    try testing.expect(detailValid(&longest));
    const bad = [_][]const u8{ "a\nb", "tab\there", "\x00", "del\x7f", "c1 \u{85} next line", "c1 \u{9f}", "\xc3\x28", "\xc2" };
    for (bad) |detail| try testing.expect(!detailValid(detail));
    const too_long: [detail_size_max + 1]u8 = @splat('x');
    try testing.expect(!detailValid(&too_long));
}

test "audit: parameters carry the entry, and a bad entry writes nothing" {
    const parameters = try appendParameters(&.{ .actor = 3, .action = removed, .subject = 9, .detail = "spam" });
    try testing.expectEqual(@as(i64, 3), parameters[0].?.int8);
    try testing.expectEqualStrings("admin.group.member_removed", parameters[1].?.text);
    try testing.expectEqual(@as(i64, 9), parameters[2].?.int8);
    try testing.expectEqualStrings("spam", parameters[3].?.text);
    const no_one = try appendParameters(&.{ .actor = 3, .action = removed, .subject = null, .detail = "" });
    try testing.expectEqual(@as(?query.Value, null), no_one[2]);
    const max: u64 = std.math.maxInt(i64);
    try testing.expectError(error.UserIdInvalid, appendParameters(&.{ .actor = 0, .action = removed, .subject = 9, .detail = "" }));
    try testing.expectError(error.UserIdInvalid, appendParameters(&.{ .actor = max + 1, .action = removed, .subject = 9, .detail = "" }));
    try testing.expectError(error.UserIdInvalid, appendParameters(&.{ .actor = 3, .action = removed, .subject = 0, .detail = "" }));
    try testing.expectError(error.ActionInvalid, appendParameters(&.{ .actor = 3, .action = .{ .code = "Bad" }, .subject = null, .detail = "" }));
    try testing.expectError(error.DetailInvalid, appendParameters(&.{ .actor = 3, .action = removed, .subject = null, .detail = "a\nb" }));
    _ = try appendParameters(&.{ .actor = max, .action = removed, .subject = max, .detail = "" });
}

test "audit: the entry ID read back is checked" {
    try testing.expectEqual(@as(u64, 42), try decodeEntryId(&be64(42)));
    try testing.expectError(error.EntryIdInvalid, decodeEntryId(null));
    try testing.expectError(error.EntryIdInvalid, decodeEntryId(&be64(0)));
    try testing.expectError(error.EntryIdInvalid, decodeEntryId(&be64(-5)));
    try testing.expectError(error.EntryIdInvalid, decodeEntryId("\x00\x00\x00\x2a"));
}

test "audit: the migration's checks and triggers match the rules here" {
    try testing.expect(std.mem.find(u8, schema_sql, "BETWEEN 1 AND 48") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "octet_length(detail) <= 1024") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "CHECK (actor_user_id > 0)") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "AND action ~ '^[a-z][a-z0-9_]*(\\.[a-z][a-z0-9_]*)*$')") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "AND detail !~ '[[:cntrl:]]')") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "NEW.at := statement_timestamp()") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "BEFORE INSERT ON audit_log") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "CHECK (subject_user_id > 0)") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "BEFORE UPDATE OR DELETE ON audit_log") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "BEFORE TRUNCATE ON audit_log") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "ERRCODE = 'UA001'") != null);
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, schema_sql, "REFERENCES"));
}

test "audit: a write sends the entry and keeps the ID Postgres returns" {
    var job: Write = .init(.{ .actor = 3, .action = removed, .subject = 9, .detail = "spam" });
    const answer = parse_complete ++ bind_complete ++ id_description ++ backend(.data_row, &(be16(1) ++ be32(8) ++ be64(77))) ++
        backend(.command_complete, "INSERT 0 1\x00") ++ ready_idle;
    const status = try runJob(&job, &answer);
    try testing.expectEqual(query.TransactionStatus.idle, status);
    try testing.expectEqual(@as(u64, 77), job.entryId());
    try testing.expectEqual(@as(?Error, null), job.failure);
}

test "audit: a refused write keeps its SQLSTATE, and a write with no row fails" {
    var refused: Write = .init(.{ .actor = 3, .action = removed, .subject = null, .detail = "" });
    const check_violation = backend(.error_response, "SERROR\x00C23514\x00Mcheck\x00\x00");
    _ = try runJob(&refused, &(parse_complete ++ bind_complete ++ id_description ++ check_violation ++ ready_idle));
    try testing.expectEqual(@as(?Error, error.QueryRefused), refused.failure);
    try testing.expectEqualStrings("23514", &refused.sqlstate.?);
    var empty: Write = .init(.{ .actor = 3, .action = removed, .subject = null, .detail = "" });
    _ = try runJob(&empty, &(parse_complete ++ bind_complete ++ id_description ++
        backend(.command_complete, "INSERT 0 0\x00") ++ ready_idle));
    try testing.expectEqual(@as(?Error, error.RowMissing), empty.failure);
    try testing.expectEqual(@as(?[5]u8, null), empty.sqlstate);
}

test "audit: a second row, or a bad ID, fails the write" {
    var job: Write = .init(.{ .actor = 3, .action = removed, .subject = null, .detail = "" });
    const row = backend(.data_row, &(be16(1) ++ be32(8) ++ be64(77)));
    const answer = parse_complete ++ bind_complete ++ id_description ++ row ++ row;
    try testing.expectError(error.ExchangeFailed, runJob(&job, &answer));
    try testing.expectEqual(@as(?Error, error.RowsTooMany), job.failure);
    var bad: Write = .init(.{ .actor = 3, .action = removed, .subject = null, .detail = "" });
    const zero = parse_complete ++ bind_complete ++ id_description ++ backend(.data_row, &(be16(1) ++ be32(8) ++ be64(0)));
    try testing.expectError(error.ExchangeFailed, runJob(&bad, &zero));
    try testing.expectEqual(@as(?Error, error.EntryIdInvalid), bad.failure);
}

test "audit: an entry that can't be written fails before anything is sent" {
    const cases = [_]struct { entry: Entry, failure: Error }{
        .{ .entry = .{ .actor = 3, .action = removed, .subject = null, .detail = "a\x07" }, .failure = error.DetailInvalid },
        .{ .entry = .{ .actor = 0, .action = removed, .subject = null, .detail = "" }, .failure = error.UserIdInvalid },
    };
    for (cases) |case| {
        var job: Write = .init(case.entry);
        var sent: [512]u8 = undefined;
        var writer: wire.Writer = .init(&sent);
        const exchange = job.exchange();
        try testing.expectError(error.ExchangeFailed, exchange.start(exchange.context, &writer));
        try testing.expectEqual(@as(?Error, case.failure), job.failure);
        try testing.expectEqual(@as(usize, 0), writer.written().len);
    }
}

/// Starts `job`, then feeds it each message of `answer` until it ends; returns its status.
fn runJob(job: *Write, answer: []const u8) error{ExchangeFailed}!query.TransactionStatus {
    var sent: [512]u8 = undefined;
    var writer: wire.Writer = .init(&sent);
    const exchange = job.exchange();
    try exchange.start(exchange.context, &writer);
    assert(std.mem.find(u8, writer.written(), Append.text) != null);
    var rest = answer;
    for (0..16) |_| {
        const frame = wire.decodeFrame(rest) catch unreachable;
        rest = rest[frame.consumed..];
        const step = try exchange.receive(exchange.context, frame, &writer);
        if (step == .done) {
            assert(rest.len == 0);
            return step.done;
        }
    }
    unreachable; // Every test answer ends in a ReadyForQuery within 16 messages.
}

/// One backend message, framed: type byte, length word, body. Call it at comptime.
fn backend(comptime kind: wire.Backend, comptime body: []const u8) [5 + body.len]u8 {
    var length: [4]u8 = undefined;
    std.mem.writeInt(i32, &length, @intCast(body.len + 4), .big);
    const framed = [_]u8{@backingInt(kind)} ++ length ++ body[0..body.len].*;
    assert(std.mem.readInt(i32, framed[1..5], .big) == framed.len - 1);
    assert(framed[0] == @backingInt(kind));
    return framed;
}

fn be16(comptime value: i16) [2]u8 {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(i16, &bytes, value, .big);
    return bytes;
}

fn be32(comptime value: i32) [4]u8 {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(i32, &bytes, value, .big);
    return bytes;
}

fn be64(comptime value: i64) [8]u8 {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, value, .big);
    return bytes;
}

const parse_complete = backend(.parse_complete, "");
const bind_complete = backend(.bind_complete, "");
const ready_idle = backend(.ready_for_query, "I");
/// The one int8 column, binary: name, table OID, column number, type OID, size, modifier, format.
const id_description = backend(.row_description, &(be16(1) ++ "id\x00".* ++ be32(0) ++ be16(0) ++ be32(20) ++ be16(8) ++ be32(-1) ++ be16(1)));
