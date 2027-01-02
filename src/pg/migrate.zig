//! Postgres schema migrations (roadmap core 12): applied at startup, each in one
//! transaction and recorded.
//!
//! Job:
//!   Bring the database's schema up to the version this binary was built for, before the
//!   server takes any request. The table `schema_migrations` records each version applied
//!   and the SHA-256 of the SQL that applied it; a step whose SQL has changed since it ran
//!   stops the start, naming the step, since the database no longer matches the source.
//!   Migration n is compile-time SQL that takes the schema from version n - 1 to n; it runs
//!   with the INSERT that records it as one simple query, which Postgres runs as one
//!   implicit transaction: either both happen or neither does, so any failure, a lost
//!   connection or a crash included, leaves the schema as it was. A database whose schema
//!   is newer than the binary's is refused, never touched.
//!
//!   Like query.zig, the type does no I/O: the caller sends what `start` and `receive`
//!   write, and hands `receive` each backend message `wire.decodeFrame` splits off.
//!
//! Inputs:
//!   The migrations, at compile time: versions 1 to n in order, each SQL with no
//!   placeholders and no statement that ends or opens a transaction of its own
//!   (`checkList` refuses the build otherwise). Then backend messages, one at a time.
//!
//! Outputs:
//!   `.done` with the schema's version, which then equals the binary's; or an error that
//!   names why startup stops: a newer schema, recorded versions that aren't exactly 1 to
//!   some n, an applied step whose SQL changed (its version in `changed`), a step the
//!   server refused (its SQLSTATE in `failed`), or a step that left a transaction open.
//!   An error from query.zig means the connection broke the protocol.
//!
//! One instance migrates at a time: the read and the steps run in separate transactions,
//! so a second instance booting at the same moment finds its step refused (the version's
//! primary key, or the change already made) and stops, with the schema intact. The pod
//! runs one app container, so this never happens in a deployment.
//!
//! Limits: the migrations, fixed at compile time; one row read back.

const std = @import("std");
const assert = std.debug.assert;
const wire = @import("wire.zig");
const query = @import("query.zig");

/// One migration: the schema version it brings the database to, and its SQL.
pub const Migration = struct { version: u32, sql: []const u8 };

/// The schema, oldest first. The tables arrive with the slices that first use them.
pub const schema = [_]Migration{
    .{ .version = 1, .sql = @import("../users/root.zig").schema_sql },
    .{ .version = 2, .sql = @import("../tokens/store.zig").schema_sql },
    .{ .version = 3, .sql = @import("../users/root.zig").characters_cap_sql },
    .{ .version = 4, .sql = @import("../storage/audit.zig").schema_sql },
    .{ .version = 5, .sql = @import("../users/root.zig").label_sql },
    .{ .version = 6, .sql = @import("../users/account.zig").schema_sql },
    .{ .version = 7, .sql = @import("../users/leave.zig").schema_sql },
    .{ .version = 8, .sql = @import("../storage/groups.zig").schema_sql },
    .{ .version = 9, .sql = @import("../mail/queue.zig").schema_sql },
    .{ .version = 10, .sql = @import("../users/contact.zig").schema_sql },
    .{ .version = 11, .sql = @import("../esi/cache.zig").schema_sql },
    .{ .version = 12, .sql = @import("../esi/affiliation.zig").schema_sql },
    .{ .version = 13, .sql = @import("../users/contact_choices.zig").schema_sql },
    .{ .version = 14, .sql = @import("../storage/groups.zig").exclusive_sql },
    .{ .version = 15, .sql = @import("../users/features.zig").schema_sql },
    .{ .version = 16, .sql = @import("../esi/character_store.zig").schema_sql },
    .{ .version = 17, .sql = @import("../esi/names.zig").schema_sql },
    .{ .version = 18, .sql = @import("../esi/names.zig").due_index_sql },
    .{ .version = 19, .sql = @import("../esi/online.zig").schema_sql ++ ";\n" ++ @import("../admin/checkin.zig").schema_sql },
    .{ .version = 20, .sql = @import("../admin/group_reads.zig").name_index_sql ++ ";\n" ++ @import("../admin/leave_list.zig").leave_index_sql },
    .{ .version = 21, .sql = @import("../sde/store.zig").schema_sql ++ ";\n" ++ @import("../sde/store.zig").names_cleanup_sql },
    .{ .version = 22, .sql = @import("../esi/inventory_store.zig").schema_sql },
    .{ .version = 23, .sql = @import("../esi/inventory_store.zig").places_sql },
    .{ .version = 24, .sql = @import("../alerts/watch.zig").schema_sql },
    .{ .version = 25, .sql = @import("../alerts/mail.zig").schema_sql },
    .{ .version = 26, .sql = @import("../esi/structures_store.zig").schema_sql },
    .{ .version = 27, .sql = @import("../alerts/hook.zig").schema_sql },
    .{ .version = 28, .sql = @import("../sde/store.zig").industry_sql ++ ";\n" ++ @import("../esi/industry.zig").schema_sql },
    .{ .version = 29, .sql = @import("../esi/planets_store.zig").schema_sql ++ ";\n" ++ @import("../alerts/planets_watch.zig").schema_sql },
    .{ .version = 30, .sql = @import("../esi/contracts_store.zig").schema_sql ++ ";\n" ++ @import("../alerts/contracts_watch.zig").schema_sql },
    .{ .version = 31, .sql = @import("../esi/projects_store.zig").schema_sql ++ ";\n" ++ @import("../alerts/projects_watch.zig").schema_sql },
    .{ .version = 32, .sql = @import("../esi/industry_jobs_store.zig").schema_sql ++ ";\n" ++ @import("../alerts/industry_watch.zig").schema_sql },
    .{ .version = 33, .sql = @import("../esi/dens_store.zig").schema_sql ++ ";\n" ++ @import("../alerts/dens_watch.zig").schema_sql },
    .{ .version = 34, .sql = @import("../admin/user_reads.zig").people_index_sql },
    .{ .version = 35, .sql = @import("../alerts/watch.zig").regrant_sql },
    .{ .version = 36, .sql = @import("../sde/store.zig").skills_sql ++ ";\n" ++ @import("../esi/attributes_store.zig").schema_sql ++ ";\n" ++ @import("../users/training.zig").schema_sql },
    .{ .version = 37, .sql = @import("../esi/time_in_game.zig").schema_sql },
    .{ .version = 38, .sql = @import("../users/fats.zig").schema_sql },
    .{ .version = 39, .sql = @import("../users/shopping.zig").schema_sql },
    .{ .version = 40, .sql = @import("../users/stockpiles.zig").schema_sql ++ ";\n" ++ @import("../alerts/stockpiles_watch.zig").schema_sql },
};

/// Most bytes one migration's SQL may hold: far more than a schema change needs, and well
/// inside one Query message.
pub const migration_size_max: u32 = 64 * 1024;

comptime {
    assert(migration_size_max + 256 < wire.body_size_max);
}

pub const Error = query.Error || error{
    /// The database records a version above the binary's: an older binary must not run.
    SchemaNewer,
    /// The recorded versions aren't exactly 1 to some n, or the row read back isn't one.
    SchemaInvalid,
    /// The server refused a query, a step or the table's creation, and rolled it back;
    /// `failed` holds its SQLSTATE.
    MigrationFailed,
    /// A step ended inside a transaction, which no step may leave open.
    TransactionLeftOpen,
    /// An applied step's recorded hash differs from this binary's SQL for that version:
    /// the step changed after it ran. `changed` names the version.
    StepChanged,
};

pub const Phase = enum { creating, reading, applying, done };

pub const Step = union(enum) {
    pending,
    /// The schema's version, now the binary's.
    done: u32,
};

/// The table that records each version applied and the SHA-256 of the SQL that applied it.
/// A version is never 0 and never repeats. A table made before hashes were recorded gains
/// the column here, and the first start that sees its rows records their hashes then: a
/// step edited before that start can't be told apart. The column is added only when it is
/// missing, since ALTER TABLE locks the whole table even when the column is there, and
/// would make a second instance wait out the first one's step instead of failing it.
pub const create_text =
    "CREATE TABLE IF NOT EXISTS schema_migrations (" ++
    "version int4 PRIMARY KEY CHECK (version > 0), " ++
    "sha256 bytea CHECK (octet_length(sha256) = 32), " ++
    "applied_at timestamptz NOT NULL DEFAULT now());\n" ++
    "DO $add$ BEGIN IF NOT EXISTS (SELECT FROM pg_attribute " ++
    "WHERE attrelid = 'schema_migrations'::regclass AND attname = 'sha256' AND NOT attisdropped) " ++
    "THEN ALTER TABLE schema_migrations ADD COLUMN sha256 bytea CHECK (octet_length(sha256) = 32); " ++
    "END IF; END $add$";

/// The SHA-256 of `sql` as lowercase hex, worked out at compile time.
pub fn stepHash(comptime sql: []const u8) [64]u8 {
    comptime {
        @setEvalBranchQuota(100_000 + 2_000 * sql.len);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(sql, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        for (hex) |digit| assert(std.ascii.isDigit(digit) or (digit >= 'a' and digit <= 'f'));
        return hex;
    }
}

/// Each migration's version and hash as SQL rows: "(1, '\\x...'::bytea), (2, ...)".
fn hashRows(comptime list: []const Migration) []const u8 {
    comptime {
        assert(list.len > 0);
        var rows: []const u8 = "";
        for (list, 0..) |migration, index| {
            const separator = if (index == 0) "" else ", ";
            rows = rows ++ separator ++ std.fmt.comptimePrint("({d}, '\\x", .{migration.version}) ++
                &stepHash(migration.sql) ++ "'::bytea)";
        }
        assert(std.mem.count(u8, rows, "'::bytea)") == list.len);
        return rows;
    }
}

/// The first query: the table, then the hash of each version recorded without one.
pub fn createText(comptime list: []const Migration) []const u8 {
    comptime {
        const text = create_text ++ ";\nUPDATE schema_migrations SET sha256 = s.h FROM (VALUES " ++
            hashRows(list) ++ ") AS s(v, h) WHERE version = s.v AND sha256 IS NULL";
        assert(std.mem.count(u8, text, "'::bytea)") == list.len);
        assert(std.mem.count(u8, text, ";\n") == 2);
        return text;
    }
}

/// The read, as one row: the highest version recorded, how many are, and the lowest
/// version whose recorded hash differs from this binary's SQL for it (null when none does).
pub fn readText(comptime list: []const Migration) []const u8 {
    comptime {
        const text = "SELECT coalesce(max(version), 0)::int4, count(*)::int8, " ++
            "(SELECT min(m.version) FROM schema_migrations m JOIN (VALUES " ++ hashRows(list) ++
            ") AS s(v, h) ON m.version = s.v WHERE m.sha256 IS DISTINCT FROM s.h)::int4 " ++
            "FROM schema_migrations";
        assert(std.mem.count(u8, text, "'::bytea)") == list.len);
        assert(std.mem.findScalar(u8, text, ';') == null);
        return text;
    }
}

/// The query text of each step: a migration's SQL, then the INSERT that records it with
/// the SQL's hash. The newline before the semicolon ends a trailing line comment in the
/// migration.
pub fn stepTexts(comptime list: []const Migration) [list.len][]const u8 {
    comptime {
        var texts: [list.len][]const u8 = undefined;
        for (list, 0..) |migration, index| {
            assert(migration.version == index + 1);
            texts[index] = migration.sql ++ "\n;\nINSERT INTO schema_migrations (version, sha256) VALUES (" ++
                std.fmt.comptimePrint("{d}", .{migration.version}) ++ ", '\\x" ++ &stepHash(migration.sql) ++ "')";
        }
        for (texts, list) |text, migration| assert(text.len > migration.sql.len);
        return texts;
    }
}

/// The migrator for `list`, checked at compile time.
pub fn Migrator(comptime list: []const Migration) type {
    comptime {
        var size: u32 = 0;
        for (list) |migration| size += @intCast(migration.sql.len);
        @setEvalBranchQuota(10_000 + 50 * size);
        if (listProblem(list)) |problem| @compileError("migrations: " ++ problem);
        if (list.len == 0) @compileError("migrations: a migrator needs at least one migration");
        // The first query and the read grow with the list; each must fit one message, as
        // a step does.
        if (createText(list).len > migration_size_max or readText(list).len > migration_size_max)
            @compileError("migrations: too many for the first query or the read to fit migration_size_max");
        assert(list.len < std.math.maxInt(i32));
    }
    const texts = comptime stepTexts(list);
    const create = comptime createText(list);
    return struct {
        const Self = @This();

        /// The version this binary brings the schema to.
        pub const version_latest: u32 = list.len;
        pub const step_texts = texts;
        pub const create_query = create;
        pub const Read = query.Statement(readText(list), &.{}, &.{ .int4, .int8, .int4 });

        phase: Phase,
        query: query.Query,
        /// The schema's version, as read back and then as each step is applied.
        version: u32 = 0,
        /// The rows the read gave.
        rows: u32 = 0,
        /// The SQLSTATE of the query the server refused.
        failed: ?[5]u8 = null,
        /// The applied version whose recorded hash differs from this binary's SQL for it.
        changed: ?u32 = null,

        /// Writes the first query: the table that records the versions.
        pub fn start(writer: *wire.Writer) Error!Self {
            const before = writer.written().len;
            const self: Self = .{ .phase = .creating, .query = try query.startSimple(writer, create) };
            assert(writer.written().len > before);
            assert(self.version == 0);
            return self;
        }

        /// Takes one backend message, and writes the next query when one ends. Any error
        /// ends the migration: the caller stops startup and closes the connection.
        pub fn receive(self: *Self, frame: wire.Frame, writer: *wire.Writer) Error!Step {
            assert(self.version <= version_latest);
            assert(self.rows <= 1);
            // Nothing may follow the ReadyForQuery that finished the migration.
            if (self.phase == .done) return error.UnexpectedMessage;
            switch (try self.query.receive(frame)) {
                .pending => return .pending,
                .row => |row| {
                    var taken = row;
                    try self.take(&taken);
                    return .pending;
                },
                .done => |outcome| return self.next(outcome, writer),
            }
        }

        /// The read's one row: the highest version, the count of versions, and the lowest
        /// version whose hash differs, if any.
        fn take(self: *Self, row: *query.Row) Error!void {
            assert(self.phase != .done);
            // A step may return rows (a backfill's SELECT, say), which change nothing here.
            if (self.phase == .applying) return;
            // The table's creation returns none.
            if (self.phase != .reading) return error.UnexpectedMessage;
            self.rows += 1;
            if (self.rows > 1) return error.SchemaInvalid;
            // The read's row description matched Read's three columns, or receive refused
            // it; and only the first row sets the version.
            assert(row.columns == 3);
            assert(self.version == 0 and self.changed == null);
            const highest_bytes = try row.field() orelse return error.SchemaInvalid;
            const count_bytes = try row.field() orelse return error.SchemaInvalid;
            const changed_bytes = try row.field();
            const highest = query.decodeInt(i32, highest_bytes) catch return error.SchemaInvalid;
            const count = query.decodeInt(i64, count_bytes) catch return error.SchemaInvalid;
            // Versions are 1, 2, ... n with none missing exactly when the count is the
            // highest: the table refuses 0, negatives and repeats.
            if (highest < 0 or count != highest) return error.SchemaInvalid;
            if (highest > version_latest) return error.SchemaNewer;
            if (changed_bytes) |bytes| {
                const changed = query.decodeInt(i32, bytes) catch return error.SchemaInvalid;
                // Only a recorded version can differ.
                if (changed < 1 or changed > highest) return error.SchemaInvalid;
                self.changed = @intCast(changed);
                return error.StepChanged;
            }
            self.version = @intCast(highest);
        }

        /// One query ended: check how, then write the next one or finish.
        fn next(self: *Self, outcome: query.Outcome, writer: *wire.Writer) Error!Step {
            assert(self.phase != .done);
            assert(self.version <= version_latest);
            if (outcome.sqlstate) |sqlstate| {
                self.failed = sqlstate;
                return error.MigrationFailed;
            }
            if (outcome.status != .idle) return error.TransactionLeftOpen;
            switch (self.phase) {
                .creating => {
                    self.phase = .reading;
                    self.query = try query.startExtended(writer, Read, &.{});
                    return .pending;
                },
                .reading => if (self.rows != 1) return error.SchemaInvalid,
                .applying => self.version += 1,
                .done => unreachable,
            }
            if (self.version == version_latest) {
                self.phase = .done;
                return .{ .done = self.version };
            }
            self.phase = .applying;
            self.query = try writeStep(writer, self.version);
            assert(self.version < version_latest);
            return .pending;
        }

        /// Writes the step that takes the schema from `version` to `version + 1`.
        fn writeStep(writer: *wire.Writer, version: u32) Error!query.Query {
            assert(version < version_latest);
            assert(!writer.open);
            inline for (texts, 0..) |text, index| {
                if (index == version) return query.startSimple(writer, text);
            }
            unreachable;
        }
    };
}

/// Why `list` can't be the schema, or null when it can: versions must be 1 to n in order,
/// and each migration's SQL non-empty, under the size limit, and free of transaction control.
pub fn listProblem(list: []const Migration) ?[]const u8 {
    // Versions are int4 in the table.
    if (list.len >= std.math.maxInt(i32)) return "too many migrations for an int4 version";
    for (list, 0..) |migration, index| {
        if (migration.version != index + 1) return "versions must be 1 to n, in order";
        if (migration.sql.len == 0) return "a migration's SQL is empty";
        if (migration.sql.len > migration_size_max) return "a migration's SQL is over migration_size_max";
        if (transactionProblem(migration.sql)) |problem| return problem;
    }
    assert(list.len == 0 or list[list.len - 1].version == list.len);
    return null;
}

/// Statements that would end the step's transaction early or open another, so that part
/// of a step could commit without its record; and statements Postgres refuses inside a
/// transaction, which would fail every boot.
const control_words = [_][]const u8{
    "abort", "begin", "commit", "discard", "end", "prepare", "release", "rollback", "savepoint", "start", "vacuum",
};

/// Statements of two words that can't run inside a transaction.
const control_pairs = [_][2][]const u8{
    .{ "alter", "system" },
    .{ "create", "database" },
    .{ "drop", "database" },
    .{ "create", "tablespace" },
    .{ "drop", "tablespace" },
};

const control_problem = "a migration may not open, end or split a transaction, nor run a statement that can't run in one";

/// Why `sql` can't be one step's SQL, or null when it can. No statement may start with a
/// transaction-control word or one Postgres refuses in a transaction, and no word may be
/// CONCURRENTLY. No string, quoted identifier, comment or dollar-quoted body may run past
/// the end, where it would swallow the recording INSERT. Statements inside dollar-quoted
/// bodies, as in a function's BEGIN ... END, aren't the step's own; but a body in the
/// standard's BEGIN ATOMIC ... END form is refused, since its END looks like the step's.
pub fn transactionProblem(sql: []const u8) ?[]const u8 {
    var index: usize = 0;
    var statement_start = true;
    while (index < sql.len) {
        const character = sql[index];
        if (std.ascii.isWhitespace(character)) {
            index += 1;
            continue;
        }
        const skipped = skipQuoted(sql, index) catch return "a quote, comment or dollar-quoted body runs past the end";
        if (skipped != index) {
            assert(skipped > index and skipped <= sql.len);
            // A comment leaves the statement where it was; anything quoted is part of it.
            const comment = character == '-' or character == '/';
            statement_start = statement_start and comment;
            index = skipped;
            continue;
        }
        if (isIdentifier(character)) {
            const length = wordLength(sql[index..]);
            if (wordProblem(sql[index..], length, statement_start)) return control_problem;
            index += length;
            statement_start = false;
            continue;
        }
        statement_start = character == ';';
        index += 1;
    }
    assert(index == sql.len);
    return null;
}

fn isIdentifier(character: u8) bool {
    return std.ascii.isAlphanumeric(character) or character == '_' or character == '$';
}

/// The length of the word, identifier or number at the start of `rest`.
fn wordLength(rest: []const u8) usize {
    assert(rest.len > 0);
    assert(isIdentifier(rest[0]));
    var length: usize = 1;
    while (length < rest.len and isIdentifier(rest[length])) length += 1;
    return length;
}

/// Whether the word of `length` bytes at the start of `rest` is refused: CONCURRENTLY
/// anywhere, and the control words and pairs at a statement's start.
fn wordProblem(rest: []const u8, length: usize, statement_start: bool) bool {
    assert(length > 0 and length <= rest.len);
    assert(isIdentifier(rest[0]));
    const word = rest[0..length];
    if (std.ascii.eqlIgnoreCase(word, "concurrently")) return true;
    if (!statement_start) return false;
    for (control_words) |control| {
        if (std.ascii.eqlIgnoreCase(word, control)) return true;
    }
    // The next word, past whitespace alone: a comment between the two isn't looked through.
    var next = length;
    while (next < rest.len and std.ascii.isWhitespace(rest[next])) next += 1;
    if (next == rest.len or !isIdentifier(rest[next])) return false;
    const second = rest[next..][0..wordLength(rest[next..])];
    for (control_pairs) |pair| {
        if (std.ascii.eqlIgnoreCase(word, pair[0]) and std.ascii.eqlIgnoreCase(second, pair[1])) return true;
    }
    return false;
}

/// The index just past a string, quoted identifier, comment or dollar-quoted body starting
/// at `start`, or `start` itself when none starts there.
fn skipQuoted(sql: []const u8, start: usize) error{Unterminated}!usize {
    assert(start < sql.len);
    const rest = sql[start..];
    const after_word = start > 0 and isIdentifier(sql[start - 1]);
    assert(rest.len > 0);
    switch (rest[0]) {
        '\'', '"' => return skipString(sql, start + 1, false),
        // E'...' takes backslash escapes; an E ending a longer word is that word's.
        'e', 'E' => {
            if (after_word or rest.len < 2 or rest[1] != '\'') return start;
            return skipString(sql, start + 2, true);
        },
        '-' => {
            if (rest.len < 2 or rest[1] != '-') return start;
            // A line comment may end the text: the step's newline closes it.
            const found = std.mem.findScalar(u8, rest, '\n') orelse return sql.len;
            return start + found + 1;
        },
        '/' => return if (rest.len > 1 and rest[1] == '*') skipComment(sql, start) else start,
        // A dollar inside a word is part of the word, never a quote.
        '$' => return if (after_word) start else skipDollar(sql, start),
        else => return start,
    }
}

/// The index past a string or quoted identifier whose first character is at `first`; its
/// quote is the byte before `first`. A doubled quote is the quote itself, and with
/// `escapes` a backslash takes the next byte as it is.
fn skipString(sql: []const u8, first: usize, escapes: bool) error{Unterminated}!usize {
    assert(first > 0 and first <= sql.len);
    const quote = sql[first - 1];
    assert(quote == '\'' or quote == '"');
    var index = first;
    while (index < sql.len) {
        const character = sql[index];
        if (escapes and character == '\\') {
            index += 2;
        } else if (character != quote) {
            index += 1;
        } else if (index + 1 < sql.len and sql[index + 1] == quote) {
            index += 2;
        } else {
            return index + 1;
        }
    }
    return error.Unterminated;
}

/// The index past a block comment starting at `start`; block comments nest.
fn skipComment(sql: []const u8, start: usize) error{Unterminated}!usize {
    assert(start + 1 < sql.len);
    assert(sql[start] == '/' and sql[start + 1] == '*');
    var depth: usize = 1;
    var index = start + 2;
    while (index + 1 < sql.len) {
        if (sql[index] == '/' and sql[index + 1] == '*') {
            depth += 1;
            index += 2;
        } else if (sql[index] == '*' and sql[index + 1] == '/') {
            depth -= 1;
            index += 2;
            if (depth == 0) return index;
        } else {
            index += 1;
        }
    }
    return error.Unterminated;
}

/// The index past a dollar-quoted body, `$tag$ ... $tag$`, starting at `start`; `start`
/// when the dollar opens none (a positional parameter, which statements can't hold).
fn skipDollar(sql: []const u8, start: usize) error{Unterminated}!usize {
    assert(sql[start] == '$');
    assert(start < sql.len);
    var length: usize = 1;
    while (start + length < sql.len) : (length += 1) {
        const character = sql[start + length];
        if (character == '$') break;
        const tag_character = std.ascii.isAlphabetic(character) or character == '_' or
            (length > 1 and std.ascii.isDigit(character));
        if (!tag_character) return start;
    }
    if (start + length == sql.len) return start;
    const tag = sql[start .. start + length + 1];
    const body_start = start + tag.len;
    const found = std.mem.find(u8, sql[body_start..], tag) orelse return error.Unterminated;
    return body_start + found + tag.len;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const two = [_]Migration{
    .{ .version = 1, .sql = "CREATE TABLE pilots (id int8 PRIMARY KEY) -- the first table" },
    .{ .version = 2, .sql = "ALTER TABLE pilots ADD COLUMN name text" },
};
const Two = Migrator(&two);

/// Backend messages written into a fixed buffer.
const Backend = struct {
    buffer: [1024]u8 = undefined,
    length: u32 = 0,

    fn message(self: *Backend, kind: u8, body: []const u8) void {
        assert(self.length + 5 + body.len <= self.buffer.len);
        assert(kind != 0);
        self.buffer[self.length] = kind;
        std.mem.writeInt(i32, self.buffer[self.length + 1 ..][0..4], @intCast(body.len + 4), .big);
        @memcpy(self.buffer[self.length + 5 ..][0..body.len], body);
        self.length += @intCast(5 + body.len);
    }

    /// A simple query's whole answer: its command tag, then ReadyForQuery with `status`.
    fn command(self: *Backend, tag: []const u8, status: u8) void {
        assert(tag.len > 0);
        const before = self.length;
        self.message('C', tag);
        self.message('Z', &.{status});
        assert(self.length > before);
    }

    /// The read's answer: one row with `highest`, `count` and no changed step.
    fn read(self: *Backend, highest: i32, count: i64) void {
        const before = self.length;
        self.readChanged(highest, count, null);
        assert(self.length > before);
        assert(self.buffer[self.length - 6] == 'Z');
    }

    /// The read's answer: one row with `highest`, `count` and `changed`, null or not.
    fn readChanged(self: *Backend, highest: i32, count: i64, changed: ?i32) void {
        var row: [2 + 4 + 4 + 4 + 8 + 4 + 4]u8 = undefined;
        std.mem.writeInt(i16, row[0..2], 3, .big);
        std.mem.writeInt(i32, row[2..6], 4, .big);
        std.mem.writeInt(i32, row[6..10], highest, .big);
        std.mem.writeInt(i32, row[10..14], 8, .big);
        std.mem.writeInt(i64, row[14..22], count, .big);
        var length: usize = 26;
        if (changed) |version| {
            std.mem.writeInt(i32, row[22..26], 4, .big);
            std.mem.writeInt(i32, row[26..30], version, .big);
            length = 30;
        } else {
            std.mem.writeInt(i32, row[22..26], -1, .big);
        }
        assert(length == 26 or length == 30);
        self.readHead();
        self.message('D', row[0..length]);
        self.message('C', "SELECT 1\x00");
        self.message('Z', "I");
        assert(self.length > row.len);
    }

    fn readHead(self: *Backend) void {
        const column = "\x00" ++ "\x00\x00\x00\x00" ++ "\x00\x00";
        const first = "max" ++ column ++ "\x00\x00\x00\x17" ++ "\x00\x04" ++ "\xff\xff\xff\xff" ++ "\x00\x01";
        const second = "count" ++ column ++ "\x00\x00\x00\x14" ++ "\x00\x08" ++ "\xff\xff\xff\xff" ++ "\x00\x01";
        const third = "min" ++ column ++ "\x00\x00\x00\x17" ++ "\x00\x04" ++ "\xff\xff\xff\xff" ++ "\x00\x01";
        self.message('1', "");
        self.message('2', "");
        self.message('T', "\x00\x03" ++ first ++ second ++ third);
        assert(self.length >= 15);
    }
};

/// Hands `m` every message in `backend`, writing the queries it starts into `writer`.
/// Returns the last step, or the error that ended it.
fn feed(m: anytype, backend: *const Backend, writer: *wire.Writer) Error!Step {
    var position: u32 = 0;
    var step: Step = .pending;
    while (position < backend.length) {
        const frame = wire.decodeFrame(backend.buffer[position..backend.length]) catch unreachable;
        position += frame.consumed;
        step = try m.receive(frame, writer);
    }
    assert(position == backend.length);
    return step;
}

/// Starts a migrator for `M` and answers its creating query.
fn created(comptime M: type, writer: *wire.Writer) !M {
    var m = try M.start(writer);
    try testing.expectEqualStrings(M.create_query, simpleText(writer.written()));
    writer.* = .init(writer.buffer);
    // What Postgres answers on a database that has the table: a notice, then a tag for
    // each of the three statements.
    var backend: Backend = .{};
    backend.message('N', "SNOTICE\x00C42P07\x00Mrelation already exists, skipping\x00\x00");
    backend.message('C', "CREATE TABLE\x00");
    backend.message('C', "DO\x00");
    backend.command("UPDATE 0\x00", 'I');
    try testing.expectEqual(Step.pending, try feed(&m, &backend, writer));
    try testing.expectEqual(Phase.reading, m.phase);
    return m;
}

/// The text of the one simple Query message in `written`.
fn simpleText(written: []const u8) []const u8 {
    assert(written.len > 6);
    assert(written[0] == 'Q');
    const length: u32 = @intCast(std.mem.readInt(i32, written[1..5], .big));
    assert(written.len == 1 + length);
    return written[5 .. written.len - 1];
}

test "a fresh database gets every step, each recording its version" {
    var buffer: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    var m = try created(Two, &writer);
    try testing.expectEqual(@as(u8, 'P'), writer.written()[0]);
    writer = .init(&buffer);
    var backend: Backend = .{};
    backend.read(0, 0);
    try testing.expectEqual(Step.pending, try feed(&m, &backend, &writer));
    try testing.expectEqualStrings(Two.step_texts[0], simpleText(writer.written()));
    const recorded = "\n;\nINSERT INTO schema_migrations (version, sha256) VALUES (1, '\\x" ++ comptime stepHash(two[0].sql) ++ "')";
    try testing.expect(std.mem.endsWith(u8, Two.step_texts[0], recorded));
    writer = .init(&buffer);
    backend = .{};
    backend.command("INSERT 0 1\x00", 'I');
    try testing.expectEqual(Step.pending, try feed(&m, &backend, &writer));
    try testing.expectEqualStrings(Two.step_texts[1], simpleText(writer.written()));
    writer = .init(&buffer);
    backend = .{};
    backend.command("INSERT 0 1\x00", 'I');
    try testing.expectEqual(Step{ .done = 2 }, try feed(&m, &backend, &writer));
    try testing.expectEqual(@as(usize, 0), writer.written().len);
    try testing.expectEqual(Phase.done, m.phase);
}

test "a database part way applies only the steps after its version" {
    var buffer: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    var m = try created(Two, &writer);
    writer = .init(&buffer);
    var backend: Backend = .{};
    backend.read(1, 1);
    try testing.expectEqual(Step.pending, try feed(&m, &backend, &writer));
    try testing.expectEqualStrings(Two.step_texts[1], simpleText(writer.written()));
    try testing.expectEqual(@as(u32, 1), m.version);
}

test "a database at the binary's version is left alone" {
    var buffer: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    var m = try created(Two, &writer);
    writer = .init(&buffer);
    var backend: Backend = .{};
    backend.read(2, 2);
    try testing.expectEqual(Step{ .done = 2 }, try feed(&m, &backend, &writer));
    try testing.expectEqual(@as(usize, 0), writer.written().len);
}

test "the read back is refused unless it is versions 1 to n, no newer than the binary's" {
    const cases = [_]struct { highest: i32, count: i64, err: Error }{
        .{ .highest = 3, .count = 3, .err = error.SchemaNewer },
        .{ .highest = 2, .count = 1, .err = error.SchemaInvalid },
        .{ .highest = 1, .count = 2, .err = error.SchemaInvalid },
        .{ .highest = -1, .count = -1, .err = error.SchemaInvalid },
        // Newer and with gaps: the gap is the first thing wrong.
        .{ .highest = 9, .count = 4, .err = error.SchemaInvalid },
    };
    for (cases) |case| {
        var buffer: [1024]u8 = undefined;
        var writer: wire.Writer = .init(&buffer);
        var m = try created(Two, &writer);
        writer = .init(&buffer);
        var backend: Backend = .{};
        backend.read(case.highest, case.count);
        try testing.expectError(case.err, feed(&m, &backend, &writer));
        try testing.expectEqual(@as(usize, 0), writer.written().len);
        try testing.expectEqual(@as(u32, 0), m.version);
    }
}

test "a read of two rows, no row or a null field is refused" {
    var buffer: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    var m = try created(Two, &writer);
    writer = .init(&buffer);
    var backend: Backend = .{};
    backend.readHead();
    // Two rows that each read as a valid version: the second must still be refused.
    const row = "\x00\x03" ++ "\x00\x00\x00\x04" ++ "\x00\x00\x00\x01" ++ "\x00\x00\x00\x08" ++ "\x00\x00\x00\x00\x00\x00\x00\x01" ++ "\xff\xff\xff\xff";
    backend.message('D', row);
    backend.message('D', row);
    try testing.expectError(error.SchemaInvalid, feed(&m, &backend, &writer));

    writer = .init(&buffer);
    m = try created(Two, &writer);
    writer = .init(&buffer);
    backend = .{};
    backend.readHead();
    backend.command("SELECT 0\x00", 'I');
    try testing.expectError(error.SchemaInvalid, feed(&m, &backend, &writer));

    writer = .init(&buffer);
    m = try created(Two, &writer);
    writer = .init(&buffer);
    backend = .{};
    backend.readHead();
    backend.message('D', "\x00\x03" ++ "\xff\xff\xff\xff" ++ "\x00\x00\x00\x08" ++ "\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\xff\xff\xff\xff");
    try testing.expectError(error.SchemaInvalid, feed(&m, &backend, &writer));
    try testing.expectEqual(@as(usize, 0), writer.written().len);
}

test "a refused step stops with its SQLSTATE and the version before it" {
    var buffer: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    var m = try created(Two, &writer);
    writer = .init(&buffer);
    var backend: Backend = .{};
    backend.read(1, 1);
    _ = try feed(&m, &backend, &writer);
    writer = .init(&buffer);
    backend = .{};
    backend.message('E', "SERROR\x00C42701\x00Mcolumn already exists\x00\x00");
    backend.message('Z', "I");
    try testing.expectError(error.MigrationFailed, feed(&m, &backend, &writer));
    try testing.expectEqualStrings("42701", &m.failed.?);
    try testing.expectEqual(@as(u32, 1), m.version);
    try testing.expectEqual(@as(usize, 0), writer.written().len);
}

test "a step that ends inside a transaction stops, and so does a refused table" {
    var buffer: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    var m = try created(Two, &writer);
    writer = .init(&buffer);
    var backend: Backend = .{};
    backend.read(0, 0);
    _ = try feed(&m, &backend, &writer);
    writer = .init(&buffer);
    backend = .{};
    backend.command("INSERT 0 1\x00", 'T');
    try testing.expectError(error.TransactionLeftOpen, feed(&m, &backend, &writer));
    try testing.expectEqual(@as(u32, 0), m.version);

    writer = .init(&buffer);
    m = try Two.start(&writer);
    writer = .init(&buffer);
    backend = .{};
    backend.message('E', "SERROR\x00C42501\x00Mpermission denied\x00\x00");
    backend.message('Z', "I");
    try testing.expectError(error.MigrationFailed, feed(&m, &backend, &writer));
    try testing.expectEqualStrings("42501", &m.failed.?);
}

test "rows a step returns change nothing, and nothing may follow the end" {
    var buffer: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    var m = try created(Two, &writer);
    writer = .init(&buffer);
    var backend: Backend = .{};
    backend.read(1, 1);
    _ = try feed(&m, &backend, &writer);
    writer = .init(&buffer);
    backend = .{};
    backend.message('T', "\x00\x01" ++ "x\x00" ++ "\x00\x00\x00\x00" ++ "\x00\x00" ++ "\x00\x00\x00\x19" ++ "\xff\xff" ++ "\xff\xff\xff\xff" ++ "\x00\x00");
    backend.message('D', "\x00\x01" ++ "\x00\x00\x00\x01" ++ "x");
    backend.command("SELECT 1\x00", 'I');
    try testing.expectEqual(Step{ .done = 2 }, try feed(&m, &backend, &writer));
    try testing.expectEqual(@as(u32, 1), m.rows);
    backend = .{};
    backend.message('Z', "I");
    try testing.expectError(error.UnexpectedMessage, feed(&m, &backend, &writer));
}

test "rows outside the read are refused" {
    var buffer: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    var m = try Two.start(&writer);
    writer = .init(&buffer);
    var backend: Backend = .{};
    backend.message('T', "\x00\x01" ++ "x\x00" ++ "\x00\x00\x00\x00" ++ "\x00\x00" ++ "\x00\x00\x00\x19" ++ "\xff\xff" ++ "\xff\xff\xff\xff" ++ "\x00\x00");
    backend.message('D', "\x00\x01" ++ "\x00\x00\x00\x01" ++ "x");
    try testing.expectError(error.UnexpectedMessage, feed(&m, &backend, &writer));
}

test "the shipped schema migrates an empty database, one step per migration" {
    const Shipped = Migrator(&schema);
    // Room for the longest step, migration 19's.
    var buffer: [16 * 1024]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    var m = try created(Shipped, &writer);
    writer = .init(&buffer);
    var backend: Backend = .{};
    backend.read(0, 0);
    try testing.expectEqual(Step.pending, try feed(&m, &backend, &writer));
    for (Shipped.step_texts, 0..) |text, index| {
        try testing.expectEqualStrings(text, simpleText(writer.written()));
        writer = .init(&buffer);
        backend = .{};
        backend.command("INSERT 0 1\x00", 'I');
        const want: Step = if (index + 1 == schema.len) .{ .done = schema.len } else .pending;
        try testing.expectEqual(want, try feed(&m, &backend, &writer));
    }
    try testing.expectEqual(@as(u32, schema.len), m.version);
}

test "an applied step whose hash differs stops the start, naming the step" {
    const cases = [_]struct { highest: i32, count: i64, changed: i32, err: Error }{
        .{ .highest = 2, .count = 2, .changed = 1, .err = error.StepChanged },
        .{ .highest = 2, .count = 2, .changed = 2, .err = error.StepChanged },
        .{ .highest = 1, .count = 1, .changed = 1, .err = error.StepChanged },
        // Only a recorded version can differ.
        .{ .highest = 1, .count = 1, .changed = 2, .err = error.SchemaInvalid },
        .{ .highest = 2, .count = 2, .changed = 0, .err = error.SchemaInvalid },
        // A newer schema, or versions with a gap, is the first thing wrong.
        .{ .highest = 3, .count = 3, .changed = 1, .err = error.SchemaNewer },
        .{ .highest = 2, .count = 1, .changed = 1, .err = error.SchemaInvalid },
    };
    for (cases) |case| {
        var buffer: [1024]u8 = undefined;
        var writer: wire.Writer = .init(&buffer);
        var m = try created(Two, &writer);
        writer = .init(&buffer);
        var backend: Backend = .{};
        backend.readChanged(case.highest, case.count, case.changed);
        try testing.expectError(case.err, feed(&m, &backend, &writer));
        // Nothing is applied, and the version stays unread.
        try testing.expectEqual(@as(usize, 0), writer.written().len);
        try testing.expectEqual(@as(u32, 0), m.version);
        const named: ?u32 = if (case.err == error.StepChanged) @intCast(case.changed) else null;
        try testing.expectEqual(named, m.changed);
    }
}

test "a changed-step field that isn't four bytes is refused" {
    var buffer: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    var m = try created(Two, &writer);
    writer = .init(&buffer);
    var backend: Backend = .{};
    backend.readHead();
    backend.message('D', "\x00\x03" ++ "\x00\x00\x00\x04" ++ "\x00\x00\x00\x02" ++ "\x00\x00\x00\x08" ++
        "\x00\x00\x00\x00\x00\x00\x00\x02" ++ "\x00\x00\x00\x02" ++ "\x00\x01");
    try testing.expectError(error.SchemaInvalid, feed(&m, &backend, &writer));
    try testing.expectEqual(@as(?u32, null), m.changed);
    try testing.expectEqual(@as(u32, 0), m.version);
}

test "a step's recorded hash is the SHA-256 of its SQL, in the steps, the read and the backfill" {
    inline for (two, 0..) |migration, index| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(migration.sql, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        try testing.expectEqualStrings(&hex, &(comptime stepHash(migration.sql)));
        const row = std.fmt.comptimePrint("({d}, '\\x", .{migration.version}) ++ hex ++ "'::bytea)";
        try testing.expect(std.mem.find(u8, Two.Read.text, row) != null);
        try testing.expect(std.mem.find(u8, Two.create_query, row) != null);
        try testing.expect(std.mem.find(u8, Two.step_texts[index], "'\\x" ++ hex ++ "')") != null);
    }
    // Different SQL, different hash: a changed step can't match the one recorded.
    try testing.expect(!std.mem.eql(u8, &(comptime stepHash(two[0].sql)), &(comptime stepHash(two[1].sql))));
    try testing.expect(std.mem.startsWith(u8, Two.create_query, create_text));
    try testing.expect(std.mem.endsWith(u8, Two.create_query, "WHERE version = s.v AND sha256 IS NULL"));
}

test "transaction control at a statement's start is refused, anywhere else it isn't" {
    const refused = [_][]const u8{
        "BEGIN",
        "create table a (x int); commit",
        "CREATE TABLE a (x int);\n  Rollback;",
        "SELECT 1; END",
        "savepoint s; release s",
        "start transaction",
        "prepare transaction 'x'",
        "abort",
        "/* note */ COMMIT",
        "SELECT E'\\''; COMMIT; --'",
        "CREATE TABLE t$a$x (i int); COMMIT; CREATE TABLE u$a$y (i int)",
        "/* /* */ '*/; COMMIT; --'",
        "CREATE INDEX CONCURRENTLY pilots_by_name ON pilots (name)",
        "vacuum pilots",
        "ALTER SYSTEM SET work_mem = '64MB'",
        "create  database other",
        "DROP TABLESPACE spare",
        "discard all",
        "CREATE FUNCTION f() RETURNS int LANGUAGE sql BEGIN ATOMIC SELECT 1; END",
    };
    for (refused) |sql| try testing.expect(transactionProblem(sql) != null);
    const allowed = [_][]const u8{
        "CREATE TABLE starts (id int8, end_tick int8)",
        "CREATE FUNCTION f() RETURNS int AS $$ BEGIN RETURN 1; END $$ LANGUAGE plpgsql",
        "CREATE FUNCTION g() RETURNS int AS $body$ BEGIN; COMMIT; END $body$ LANGUAGE plpgsql",
        "INSERT INTO notes VALUES ('commit; begin')",
        "CREATE TABLE \"commit\" (x int)",
        "SELECT 1 -- ; commit",
        "SELECT 1 /* ; commit */",
        "SELECT 'it''s'; SELECT 2",
        "SELECT E'it\\'s; commit'; SELECT 2",
        "SELECT e'\\\\'; SELECT 2",
        "/* outer /* inner; commit */ still; commit */ SELECT 1",
        "CREATE TABLE t$1 (concurrent_users int8, end_tick int8)",
        "ALTER DATABASE coalition SET timezone = 'UTC'",
        "SELECT 'drop database x'",
        "beginning_table_name_is_not_a_statement_but_not_refused_here_either",
    };
    // The last one is no valid SQL; the check only reads the first word as a whole.
    for (allowed) |sql| try testing.expectEqual(@as(?[]const u8, null), transactionProblem(sql));
}

test "quotes, comments and dollar bodies that run past the end are refused" {
    const refused = [_][]const u8{ "SELECT 'open", "SELECT \"open", "SELECT /* open", "SELECT $$ open", "SELECT $t$ open $u$", "SELECT E'open\\'", "SELECT /* /* */ open" };
    for (refused) |sql| try testing.expect(transactionProblem(sql) != null);
    // A line comment may end the text: the step's newline closes it.
    try testing.expectEqual(@as(?[]const u8, null), transactionProblem("SELECT 1 -- the end"));
}

test "a list must run 1 to n with SQL in each" {
    try testing.expectEqual(@as(?[]const u8, null), listProblem(&two));
    try testing.expectEqual(@as(?[]const u8, null), listProblem(&.{}));
    try testing.expect(listProblem(&.{.{ .version = 2, .sql = "SELECT 1" }}) != null);
    try testing.expect(listProblem(&.{ two[0], two[0] }) != null);
    try testing.expect(listProblem(&.{.{ .version = 1, .sql = "" }}) != null);
    try testing.expect(listProblem(&.{.{ .version = 1, .sql = "BEGIN" }}) != null);
}
