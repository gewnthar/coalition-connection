//! Postgres queries (roadmap core 11): simple and extended queries with typed parameters.
//!
//! Job:
//!   Write a query's frontend messages and follow the server's answer, one backend message
//!   at a time, to its ReadyForQuery. Like startup.zig, the type does no I/O: the event loop
//!   sends what `startSimple` and `startExtended` write, and hands `receive` each message
//!   `wire.decodeFrame` splits off what it reads.
//!
//! SQL is never built from strings: a statement's text is a compile-time constant, given
//! to `Statement` with its parameter and result column types, and values travel only as
//! Bind parameters in binary format. `Statement` checks at compile time that the text's
//! placeholders are exactly $1 to $n for its n parameter types, and `startExtended` checks
//! at run time that each value has its placeholder's type. A simple query takes compile-time
//! text with no placeholders at all.
//!
//! Inputs:
//!   A `Statement` type and one value (or null, for SQL NULL) per parameter; or the text of
//!   a simple query. Then backend messages, one at a time.
//!
//! Outputs:
//!   `receive` returns `.pending`, a `.row` whose fields are slices of the message's body,
//!   or `.done` with the outcome: the SQLSTATE of the server's error, if it sent one, the
//!   rows taken, and the transaction status. An extended query's row description must
//!   match the statement's result types column for column, in binary format; a simple
//!   query's columns come in text format and are not checked against anything. Any error
//!   from `receive` means the connection no longer follows the protocol: the caller closes
//!   it.
//!
//! Timeouts: the query has none of its own. The pool (pool.zig) gives each query a deadline
//! and closes the connection of one that runs past it.
//!
//! Limits (src/constants.zig):
//!   postgres_parameters_max, postgres_columns_max, and those of wire.zig.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const wire = @import("wire.zig");

pub const parameters_max: u16 = constants.postgres_parameters_max;
pub const columns_max: u16 = constants.postgres_columns_max;

/// Most fields an ErrorResponse may carry. Postgres sends at most 18 kinds.
pub const error_fields_max: u32 = 32;

/// The binary format code, which every parameter and extended result column uses.
const format_binary: i16 = 1;
/// The text format code, which a simple query's columns use.
const format_text: i16 = 0;

/// The types parameters and result columns may have, by Postgres type OID.
pub const Type = enum(i32) {
    bool = 16,
    bytea = 17,
    int8 = 20,
    int2 = 21,
    int4 = 23,
    text = 25,
};

/// A parameter's value; a parameter of SQL NULL is a null `?Value`.
pub const Value = union(Type) {
    bool: bool,
    bytea: []const u8,
    int8: i64,
    int2: i16,
    int4: i32,
    text: []const u8,
};

/// A statement: compile-time SQL with its parameter types ($1 to $n, in order) and its
/// result column types (none for a statement that returns no rows).
pub fn Statement(comptime sql: []const u8, comptime parameters: []const Type, comptime columns: []const Type) type {
    comptime {
        if (parameters.len > parameters_max) @compileError("a statement binds more than postgres_parameters_max parameters");
        if (columns.len > columns_max) @compileError("a statement returns more than postgres_columns_max columns");
        checkSql(sql, parameters.len);
    }
    return struct {
        pub const text = sql;
        pub const parameter_types = parameters;
        pub const column_types = columns;
        pub const Parameters = [parameters.len]?Value;
    };
}

/// Fails the build unless `sql` is non-empty, holds no zero byte, and its placeholders are
/// exactly $1 to $`count`.
fn checkSql(comptime sql: []const u8, comptime count: usize) void {
    comptime assert(count <= parameters_max);
    // `want` shifts a u64's 1 left by `count`, which needs count under 64.
    comptime assert(parameters_max < 64);
    if (sql.len == 0) @compileError("a statement's SQL is empty");
    // The zero-byte search below takes a branch per byte; the default quota stops at 1000.
    @setEvalBranchQuota(10 * sql.len + 1000);
    if (std.mem.findScalar(u8, sql, 0) != null) @compileError("a statement's SQL holds a zero byte");
    const seen = placeholders(sql);
    const want: u64 = if (count == 0) 0 else (@as(u64, 1) << @intCast(count)) - 1;
    if (seen != want) @compileError("a statement's placeholders must be exactly $1 to $n for its n parameter types: " ++ sql);
}

/// The placeholders `sql` names, as a bit set: bit n-1 for $n. A '$' followed by a digit is
/// a placeholder wherever it stands, so statements keep '$' digits out of literals.
fn placeholders(comptime sql: []const u8) u64 {
    @setEvalBranchQuota(100 * sql.len + 1000);
    var seen: u64 = 0;
    var index: usize = 0;
    while (index < sql.len) : (index += 1) {
        if (sql[index] != '$') continue;
        var number: u32 = 0;
        var digits: u32 = 0;
        while (index + 1 < sql.len and std.ascii.isDigit(sql[index + 1])) : (index += 1) {
            if (digits == 2) @compileError("a placeholder number over two digits: " ++ sql);
            number = number * 10 + (sql[index + 1] - '0');
            digits += 1;
        }
        if (digits == 0) continue;
        if (number == 0 or number > parameters_max) @compileError("a placeholder out of range: " ++ sql);
        seen |= @as(u64, 1) << @intCast(number - 1);
    }
    assert(index == sql.len);
    assert(@popCount(seen) <= parameters_max);
    return seen;
}

pub const Error = wire.BodyError || wire.EncodeError || error{
    /// A parameter's value doesn't have its placeholder's type.
    ParameterTypeMismatch,
    /// A message that has no place at this point of the query.
    UnexpectedMessage,
    /// A row description that doesn't match the statement's result types or format, or a
    /// data row with a different number of columns than its description.
    ResultShapeInvalid,
    /// An ErrorResponse with no SQLSTATE, a malformed one, or too many fields.
    ErrorResponseInvalid,
    /// A ReadyForQuery whose transaction status is none of idle, in a transaction or failed.
    StatusInvalid,
};

pub const Mode = enum { simple, extended };

pub const State = enum {
    /// Extended: waiting for ParseComplete.
    awaiting_parse,
    /// Extended: waiting for BindComplete.
    awaiting_bind,
    /// Extended: waiting for RowDescription or NoData.
    awaiting_description,
    /// Simple: waiting for the next statement's result, or ReadyForQuery.
    awaiting_result,
    /// Rows, then CommandComplete (or EmptyQueryResponse for an empty simple query).
    in_rows,
    /// The command finished or the server sent an error: waiting for ReadyForQuery.
    awaiting_ready,
    done,
};

pub const TransactionStatus = enum(u8) {
    idle = 'I',
    in_transaction = 'T',
    failed = 'E',
};

pub const Outcome = struct {
    /// The SQLSTATE of the server's ErrorResponse, or null when the query succeeded.
    sqlstate: ?[5]u8,
    /// The data rows taken.
    rows: u64,
    status: TransactionStatus,
};

/// One data row, already checked: `columns` fields, each a value or null, filling the
/// whole body.
pub const Row = struct {
    reader: wire.Reader,
    columns: u16,
    taken: u16 = 0,

    /// The next field: its bytes, or null for SQL NULL. `receive` checked the whole row
    /// before handing it out, so an error here means the row was changed since.
    pub fn field(self: *Row) wire.BodyError!?[]const u8 {
        assert(self.taken < self.columns);
        assert(self.reader.position >= 2);
        self.taken += 1;
        const size = try self.reader.length() orelse return null;
        return try self.reader.bytes(size);
    }
};

pub const Step = union(enum) {
    pending,
    row: Row,
    done: Outcome,
};

/// Writes a simple query: compile-time text, with no placeholders. Its columns come back
/// in text format.
pub fn startSimple(writer: *wire.Writer, comptime sql: []const u8) Error!Query {
    comptime checkSql(sql, 0);
    const before = writer.written().len;
    try writer.begin(.query);
    try writer.string(sql);
    writer.finish();
    const query: Query = .{ .mode = .simple, .state = .awaiting_result, .types = &.{} };
    assert(writer.written().len > before);
    assert(query.rows == 0);
    return query;
}

/// Writes an extended query, unnamed statement and portal: Parse, Bind, Describe, Execute
/// and Sync. On an error nothing is left in the buffer.
pub fn startExtended(writer: *wire.Writer, comptime S: type, parameters: *const S.Parameters) Error!Query {
    const before: u32 = @intCast(writer.written().len);
    errdefer rewind(writer, before);
    try checkParameters(S.parameter_types, parameters);
    try writeParse(writer, S.text, S.parameter_types);
    try writeBind(writer, parameters);
    try writer.begin(.describe);
    try writer.byte('P');
    try writer.string("");
    writer.finish();
    try writer.begin(.execute);
    try writer.string("");
    // Zero: every row, with no PortalSuspended.
    try writer.int32(0);
    writer.finish();
    try writer.begin(.sync);
    writer.finish();
    const query: Query = .{ .mode = .extended, .state = .awaiting_parse, .types = S.column_types };
    assert(writer.written().len > before);
    assert(query.types.len <= columns_max);
    return query;
}

/// Drops every message written since `length`, an earlier end of the written messages.
fn rewind(writer: *wire.Writer, length: u32) void {
    assert(length <= writer.length);
    // A refused field has already dropped its open message.
    assert(!writer.open);
    writer.length = length;
    writer.position = length;
    assert(writer.written().len == length);
}

fn checkParameters(types: []const Type, parameters: []const ?Value) Error!void {
    assert(types.len == parameters.len);
    assert(types.len <= parameters_max);
    for (types, parameters) |kind, parameter| {
        const value = parameter orelse continue;
        if (std.meta.activeTag(value) != kind) return error.ParameterTypeMismatch;
        switch (value) {
            // Postgres text can't hold a zero byte.
            .text, .bytea => |bytes| {
                // The length word is an int32; the writer refuses what is over the message
                // limit, but only after this length is computed.
                if (bytes.len > wire.body_size_max) return error.MessageTooLarge;
                // Postgres text can't hold a zero byte.
                if (kind == .text and std.mem.findScalar(u8, bytes, 0) != null) return error.StringInvalid;
            },
            else => {},
        }
    }
}

fn writeParse(writer: *wire.Writer, comptime sql: []const u8, comptime types: []const Type) Error!void {
    comptime assert(types.len <= parameters_max);
    const before = writer.written().len;
    try writer.begin(.parse);
    try writer.string("");
    try writer.string(sql);
    try writer.int16(types.len);
    inline for (types) |kind| try writer.int32(@backingInt(kind));
    writer.finish();
    assert(writer.written().len > before);
}

fn writeBind(writer: *wire.Writer, parameters: []const ?Value) Error!void {
    assert(parameters.len <= parameters_max);
    const before = writer.written().len;
    try writer.begin(.bind);
    try writer.string(""); // The unnamed portal.
    try writer.string(""); // The unnamed statement.
    // One format code covers every parameter; none when there are no parameters.
    if (parameters.len == 0) {
        try writer.int16(0);
    } else {
        try writer.int16(1);
        try writer.int16(format_binary);
    }
    try writer.int16(@intCast(parameters.len));
    for (parameters) |parameter| {
        if (parameter) |value| try writeValue(writer, value) else try writer.int32(-1);
    }
    // Every result column in binary format.
    try writer.int16(1);
    try writer.int16(format_binary);
    writer.finish();
    assert(writer.written().len > before);
}

/// A parameter's length word and its bytes in binary format.
fn writeValue(writer: *wire.Writer, value: Value) Error!void {
    assert(writer.open);
    const start = writer.position;
    switch (value) {
        .bool => |flag| {
            try writer.int32(1);
            try writer.byte(@intFromBool(flag));
        },
        .int2 => |number| {
            try writer.int32(2);
            try writer.int16(number);
        },
        .int4 => |number| {
            try writer.int32(4);
            try writer.int32(number);
        },
        .int8 => |number| {
            var word: [8]u8 = undefined;
            std.mem.writeInt(i64, &word, number, .big);
            try writer.int32(8);
            try writer.bytes(&word);
        },
        .text, .bytea => |bytes| {
            // checkParameters refused anything over the body limit, which fits an int32.
            assert(bytes.len <= wire.body_size_max);
            try writer.int32(@intCast(bytes.len));
            try writer.bytes(bytes);
        },
    }
    assert(writer.position >= start + 4);
}

/// One query's progress through the server's answer.
pub const Query = struct {
    mode: Mode,
    state: State,
    /// An extended query's result column types; empty for a simple query.
    types: []const Type,
    /// Columns in the current result, from its RowDescription.
    columns: u16 = 0,
    rows: u64 = 0,
    sqlstate: ?[5]u8 = null,

    /// Takes one backend message. A message after the ReadyForQuery that ended the query
    /// is refused: the caller hands it to the next query, or to whatever listens for
    /// notifications.
    pub fn receive(self: *Query, frame: wire.Frame) Error!Step {
        assert(self.columns <= columns_max);
        assert(self.mode == .extended or self.types.len == 0);
        if (self.state == .done) return error.UnexpectedMessage;
        switch (frame.kind) {
            // These may come at any time and change nothing here, but are checked for shape.
            .notice_response => {
                _ = try readSqlstate(frame.body);
                return .pending;
            },
            .notification_response => {
                var reader: wire.Reader = .init(frame.body);
                _ = try reader.int32(); // The notifying process.
                _ = try reader.string(); // The channel.
                _ = try reader.string(); // The payload.
                try reader.finish();
                return .pending;
            },
            .parameter_status => {
                var reader: wire.Reader = .init(frame.body);
                _ = try reader.string();
                _ = try reader.string();
                try reader.finish();
                return .pending;
            },
            .error_response => {
                // The server skips to the Sync after an error; the first error is the one
                // that counts.
                const sqlstate = try readSqlstate(frame.body);
                if (self.sqlstate == null) self.sqlstate = sqlstate;
                self.state = .awaiting_ready;
                return .pending;
            },
            .ready_for_query => return self.ready(frame.body),
            else => return self.result(frame),
        }
    }

    fn ready(self: *Query, body: []const u8) Error!Step {
        assert(body.len == 1);
        assert(self.state != .done);
        if (self.state != .awaiting_ready and self.state != .awaiting_result) return error.UnexpectedMessage;
        const status: TransactionStatus = switch (body[0]) {
            'I' => .idle,
            'T' => .in_transaction,
            'E' => .failed,
            else => return error.StatusInvalid,
        };
        self.state = .done;
        return .{ .done = .{ .sqlstate = self.sqlstate, .rows = self.rows, .status = status } };
    }

    /// Everything between the query's start and its ReadyForQuery, in the order the
    /// protocol sends it.
    fn result(self: *Query, frame: wire.Frame) Error!Step {
        assert(self.state != .done);
        assert(self.mode == .extended or self.types.len == 0);
        switch (self.state) {
            .awaiting_parse => self.state = try expect(frame, .parse_complete, .awaiting_bind),
            .awaiting_bind => self.state = try expect(frame, .bind_complete, .awaiting_description),
            .awaiting_description => switch (frame.kind) {
                .no_data => {
                    if (self.types.len != 0) return error.ResultShapeInvalid;
                    self.columns = 0;
                    self.state = .in_rows;
                },
                .row_description => try self.describe(frame.body),
                else => return error.UnexpectedMessage,
            },
            .awaiting_result => switch (frame.kind) {
                .row_description => try self.describe(frame.body),
                .command_complete => try commandTag(frame.body),
                .empty_query_response => {},
                else => return error.UnexpectedMessage,
            },
            .in_rows => switch (frame.kind) {
                .data_row => return .{ .row = try self.row(frame.body) },
                .command_complete => {
                    try commandTag(frame.body);
                    self.state = if (self.mode == .simple) .awaiting_result else .awaiting_ready;
                },
                .empty_query_response => {
                    if (self.columns != 0) return error.UnexpectedMessage;
                    self.state = if (self.mode == .simple) .awaiting_result else .awaiting_ready;
                },
                else => return error.UnexpectedMessage,
            },
            .awaiting_ready => return error.UnexpectedMessage,
            .done => unreachable,
        }
        assert(self.state != .done);
        return .pending;
    }

    /// Reads a RowDescription: its column count, and each column's type and format, which
    /// must match the statement for an extended query.
    fn describe(self: *Query, body: []const u8) Error!void {
        assert(self.state == .awaiting_description or self.state == .awaiting_result);
        assert(self.types.len <= columns_max);
        var reader: wire.Reader = .init(body);
        const count = reader.count(columns_max) catch |err| switch (err) {
            error.CountInvalid => return error.ResultShapeInvalid,
            else => return err,
        };
        if (self.mode == .extended and count != self.types.len) return error.ResultShapeInvalid;
        for (0..count) |index| {
            _ = try reader.string(); // The column's name.
            _ = try reader.int32(); // Its table's OID.
            _ = try reader.int16(); // Its column number in that table.
            const oid = try reader.int32();
            _ = try reader.int16(); // The type's size.
            _ = try reader.int32(); // The type modifier.
            const format = try reader.int16();
            const want: i16 = if (self.mode == .extended) format_binary else format_text;
            if (format != want) return error.ResultShapeInvalid;
            if (self.mode == .extended and oid != @backingInt(self.types[index])) return error.ResultShapeInvalid;
        }
        try reader.finish();
        self.columns = count;
        self.state = .in_rows;
    }

    /// Checks a DataRow whole: as many fields as the description named, each inside the
    /// body, and nothing after them.
    fn row(self: *Query, body: []const u8) Error!Row {
        assert(self.state == .in_rows);
        assert(self.columns <= columns_max);
        var reader: wire.Reader = .init(body);
        const count = reader.count(columns_max) catch |err| switch (err) {
            error.CountInvalid => return error.ResultShapeInvalid,
            else => return err,
        };
        if (count != self.columns) return error.ResultShapeInvalid;
        for (0..count) |_| {
            const size = try reader.length() orelse continue;
            _ = try reader.bytes(size);
        }
        try reader.finish();
        self.rows += 1;
        return .{ .reader = .{ .body = body, .position = 2 }, .columns = count };
    }
};

/// Returns `next` when `frame` is of the one kind expected.
fn expect(frame: wire.Frame, kind: wire.Backend, next: State) Error!State {
    assert(next != .done);
    assert(wire.bodySizeOf(kind).exact);
    if (frame.kind != kind) return error.UnexpectedMessage;
    return next;
}

/// A CommandComplete's tag, such as "SELECT 3": one string filling the body.
fn commandTag(body: []const u8) Error!void {
    assert(body.len >= 1);
    var reader: wire.Reader = .init(body);
    _ = try reader.string();
    try reader.finish();
}

/// The SQLSTATE an ErrorResponse or NoticeResponse names: at most error_fields_max fields,
/// each a type byte and a string, ended by a zero byte. The 'C' field must be there once
/// and be five characters.
fn readSqlstate(body: []const u8) Error![5]u8 {
    assert(body.len >= 1);
    var reader: wire.Reader = .init(body);
    var sqlstate: ?[5]u8 = null;
    // One pass per field, and one more for the zero that ends them.
    for (0..error_fields_max + 1) |_| {
        const kind = try reader.byte();
        if (kind == 0) {
            try reader.finish();
            return sqlstate orelse error.ErrorResponseInvalid;
        }
        const value = try reader.string();
        if (kind == 'C') {
            if (value.len != 5 or sqlstate != null) return error.ErrorResponseInvalid;
            sqlstate = value[0..5].*;
        }
    }
    // Every field took a type byte and at least a string's zero.
    assert(reader.position >= 2 * (error_fields_max + 1));
    return error.ErrorResponseInvalid;
}

pub const DecodeError = error{
    /// A field whose size or bytes aren't a value of the type asked for.
    ValueInvalid,
};

/// An int2, int4 or int8 column in binary format.
pub fn decodeInt(comptime T: type, bytes: []const u8) DecodeError!T {
    comptime assert(T == i16 or T == i32 or T == i64);
    comptime assert(@sizeOf(T) * 8 == @bitSizeOf(T));
    if (bytes.len != @sizeOf(T)) return error.ValueInvalid;
    return std.mem.readInt(T, bytes[0..@sizeOf(T)], .big);
}

/// A bool column in binary format: one byte, 0 or 1.
pub fn decodeBool(bytes: []const u8) DecodeError!bool {
    if (bytes.len != 1) return error.ValueInvalid;
    return switch (bytes[0]) {
        0 => false,
        1 => true,
        else => error.ValueInvalid,
    };
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const PilotByName = Statement(
    "SELECT id, active FROM pilots WHERE name = $1 AND corporation = $2",
    &.{ .text, .int8 },
    &.{ .int8, .bool },
);
const InsertNote = Statement("INSERT INTO notes (body) VALUES ($1)", &.{.bytea}, &.{});

/// A test body as a slice, whether it was built as an array or a slice.
fn slice(comptime body: anytype) []const u8 {
    return if (@typeInfo(@TypeOf(body)) == .array) &body else body;
}

/// One backend message, framed: type byte, length word, body. Call it at comptime.
fn backend(comptime kind: wire.Backend, comptime raw: anytype) [5 + slice(raw).len]u8 {
    const body = comptime slice(raw);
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

/// A RowDescription column: its name, then the type OID and format code; the other fields
/// are zero.
fn column(comptime name: []const u8, comptime oid: i32, comptime format: i16) []const u8 {
    return name ++ "\x00" ++ be32(0) ++ be16(0) ++ be32(oid) ++ be16(8) ++ be32(-1) ++ be16(format);
}

const parse_complete = backend(.parse_complete, "");
const bind_complete = backend(.bind_complete, "");
const no_data = backend(.no_data, "");
const ready_idle = backend(.ready_for_query, "I");
const pilot_description = backend(.row_description, be16(2) ++ column("id", 20, 1) ++ column("active", 16, 1));
const pilot_row = backend(.data_row, be16(2) ++ be32(8) ++ "\x00\x00\x00\x00\x00\x00\x00\x2a" ++ be32(1) ++ "\x01");
const pilot_row_null = backend(.data_row, be16(2) ++ be32(8) ++ "\x00\x00\x00\x00\x00\x00\x00\x07" ++ be32(-1));
const select_complete = backend(.command_complete, "SELECT 2\x00");
const unique_violation = backend(.error_response, "SERROR\x00C23505\x00Mduplicate key\x00\x00");

/// Feeds every message in `stream` to `query` and returns the last step.
fn feed(query: *Query, stream: []const u8) Error!Step {
    var rest = stream;
    var step: Step = .pending;
    for (0..64) |_| {
        if (rest.len == 0) break;
        const frame = wire.decodeFrame(rest) catch unreachable;
        step = try query.receive(frame);
        rest = rest[frame.consumed..];
    }
    assert(rest.len == 0);
    return step;
}

test "query: an extended query writes Parse, Bind, Describe, Execute and Sync" {
    var buffer: [512]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    const parameters: PilotByName.Parameters = .{ .{ .text = "Gewnthar" }, .{ .int8 = 98_000_001 } };
    const query = try startExtended(&writer, PilotByName, &parameters);
    try testing.expectEqual(State.awaiting_parse, query.state);
    const expected = "P" ++ be32(4 + 1 + PilotByName.text.len + 1 + 2 + 8) ++ "\x00" ++ PilotByName.text ++ "\x00" ++
        be16(2) ++ be32(25) ++ be32(20) ++
        "B" ++ be32(4 + 2 + 4 + 2 + 4 + 8 + 4 + 8 + 4) ++ "\x00\x00" ++ be16(1) ++ be16(1) ++ be16(2) ++
        be32(8) ++ "Gewnthar" ++ be32(8) ++ "\x00\x00\x00\x00\x05\xd7\x5c\x81" ++ be16(1) ++ be16(1) ++
        "D" ++ be32(6) ++ "P\x00" ++
        "E" ++ be32(9) ++ "\x00" ++ be32(0) ++
        "S" ++ be32(4);
    try testing.expectEqualSlices(u8, expected, writer.written());
}

test "query: a null parameter is a length of -1, and no parameters take no format code" {
    var buffer: [256]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    _ = try startExtended(&writer, InsertNote, &.{null});
    const written = writer.written();
    const bind = std.mem.findScalar(u8, written, 'B').?;
    // The two empty names, one format code (binary), one parameter, a null.
    try testing.expectEqualSlices(u8, "\x00\x00" ++ be16(1) ++ be16(1) ++ be16(1) ++ be32(-1), written[bind + 5 ..][0..12]);

    const Now = Statement("SELECT now()", &.{}, &.{.int8});
    writer = .init(&buffer);
    _ = try startExtended(&writer, Now, &.{});
    const bind_empty = std.mem.findScalar(u8, writer.written(), 'B').?;
    try testing.expectEqualSlices(u8, "\x00\x00" ++ be16(0) ++ be16(0) ++ be16(1) ++ be16(1), writer.written()[bind_empty + 5 ..][0..10]);
}

test "query: a value of the wrong type, or text holding a zero, writes nothing" {
    var buffer: [512]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    _ = try startSimple(&writer, "BEGIN");
    const before = writer.written().len;
    try testing.expectError(error.ParameterTypeMismatch, startExtended(&writer, PilotByName, &.{ .{ .text = "a" }, .{ .int4 = 1 } }));
    try testing.expectError(error.StringInvalid, startExtended(&writer, PilotByName, &.{ .{ .text = "a\x00b" }, null }));
    try testing.expectEqual(before, writer.written().len);
}

test "query: a query too large for the buffer leaves the messages before it whole" {
    var buffer: [100]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    _ = try startSimple(&writer, "BEGIN");
    const before = writer.written().len;
    // Parse fits; Bind's 64-byte value doesn't.
    try testing.expectError(error.BufferTooSmall, startExtended(&writer, InsertNote, &.{.{ .bytea = &(@as([64]u8, @splat('x'))) }}));
    try testing.expectEqual(before, writer.written().len);
    try testing.expect(!writer.open);
    try testing.expectEqual(writer.length, writer.position);
}

test "query: an extended query's rows come out typed, then its outcome" {
    var buffer: [512]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    var query = try startExtended(&writer, PilotByName, &.{ .{ .text = "a" }, .{ .int8 = 1 } });
    try testing.expectEqual(Step.pending, try feed(&query, &(parse_complete ++ bind_complete ++ pilot_description)));
    const first = try feed(&query, &pilot_row);
    var row = first.row;
    try testing.expectEqual(@as(i64, 42), try decodeInt(i64, (try row.field()).?));
    try testing.expectEqual(true, try decodeBool((try row.field()).?));
    var second = (try feed(&query, &pilot_row_null)).row;
    try testing.expectEqual(@as(i64, 7), try decodeInt(i64, (try second.field()).?));
    try testing.expectEqual(@as(?[]const u8, null), try second.field());
    try testing.expectEqual(Step.pending, try feed(&query, &select_complete));
    const done = (try feed(&query, &ready_idle)).done;
    try testing.expectEqual(@as(u64, 2), done.rows);
    try testing.expectEqual(@as(?[5]u8, null), done.sqlstate);
    try testing.expectEqual(TransactionStatus.idle, done.status);
}

test "query: a server error is the outcome, after the server skips to ReadyForQuery" {
    var buffer: [512]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    var query = try startExtended(&writer, InsertNote, &.{.{ .bytea = "x" }});
    const answer = parse_complete ++ bind_complete ++ no_data ++ unique_violation ++ ready_idle;
    const done = (try feed(&query, &answer)).done;
    try testing.expectEqualSlices(u8, "23505", &done.sqlstate.?);
    try testing.expectEqual(TransactionStatus.idle, done.status);
    try testing.expectEqual(@as(u64, 0), done.rows);
    // A Parse the server refuses: the error, then straight to ReadyForQuery, here inside
    // a transaction the error has failed.
    writer = .init(&buffer);
    query = try startExtended(&writer, InsertNote, &.{.{ .bytea = "x" }});
    const refused = (try feed(&query, &(backend(.error_response, "C42601\x00\x00") ++ backend(.ready_for_query, "E")))).done;
    try testing.expectEqualSlices(u8, "42601", &refused.sqlstate.?);
    try testing.expectEqual(TransactionStatus.failed, refused.status);
    // A message after the ReadyForQuery belongs to no query of this one's.
    try testing.expectError(error.UnexpectedMessage, feed(&query, &ready_idle));
}

test "query: notices and notifications are checked for shape wherever they come" {
    var buffer: [512]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    var query = try startExtended(&writer, InsertNote, &.{.{ .bytea = "x" }});
    const notice = backend(.notice_response, "SNOTICE\x00C00000\x00\x00");
    const notification = backend(.notification_response, be32(7) ++ "pilots\x00joined\x00");
    const answer = parse_complete ++ notice ++ bind_complete ++ notification ++ no_data ++ backend(.command_complete, "INSERT 0 1\x00") ++ ready_idle;
    try testing.expectEqual(@as(u64, 0), (try feed(&query, &answer)).done.rows);
    const malformed = [_][]const u8{
        &backend(.notice_response, "SNOTICE\x00\x00"),
        &backend(.notification_response, be32(7) ++ "pilots\x00"),
        &backend(.notification_response, be32(7) ++ "pilots\x00joined\x00!"),
    };
    for (malformed) |message| {
        writer = .init(&buffer);
        query = try startExtended(&writer, InsertNote, &.{.{ .bytea = "x" }});
        try testing.expect(std.meta.isError(feed(&query, message)));
    }
}

test "query: a text or bytea value over the message limit is refused before writing" {
    var buffer: [256]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    const Echo = Statement("SELECT $1", &.{.text}, &.{.text});
    const static = struct {
        var huge: [wire.body_size_max + 1]u8 = @splat('x');
    };
    const huge: []const u8 = &static.huge;
    try testing.expectError(error.MessageTooLarge, startExtended(&writer, Echo, &.{.{ .text = huge }}));
    try testing.expectError(error.MessageTooLarge, startExtended(&writer, InsertNote, &.{.{ .bytea = huge }}));
    try testing.expectEqual(@as(usize, 0), writer.written().len);
}

test "query: a row description that doesn't match the statement is refused" {
    var buffer: [512]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    const cases = [_][]const u8{
        // A column fewer.
        &backend(.row_description, be16(1) ++ column("id", 20, 1)),
        // int4 where the statement reads int8.
        &backend(.row_description, be16(2) ++ column("id", 23, 1) ++ column("active", 16, 1)),
        // Text format.
        &backend(.row_description, be16(2) ++ column("id", 20, 0) ++ column("active", 16, 1)),
        // NoData for a statement that returns columns.
        &no_data,
    };
    for (cases) |description| {
        writer = .init(&buffer);
        var query = try startExtended(&writer, PilotByName, &.{ .{ .text = "a" }, .{ .int8 = 1 } });
        _ = try feed(&query, &(parse_complete ++ bind_complete));
        try testing.expectError(error.ResultShapeInvalid, feed(&query, description));
    }
}

test "query: a data row of the wrong width, or running past its body, is refused" {
    const cases = [_]struct { row: []const u8, err: Error }{
        .{ .row = &backend(.data_row, be16(1) ++ be32(-1)), .err = error.ResultShapeInvalid },
        .{ .row = &backend(.data_row, be16(2) ++ be32(9) ++ "12345678" ++ be32(-1)), .err = error.BodyTruncated },
        .{ .row = &backend(.data_row, be16(2) ++ be32(-1) ++ be32(-2)), .err = error.LengthInvalid },
        .{ .row = &backend(.data_row, be16(2) ++ be32(-1) ++ be32(-1) ++ "!"), .err = error.BodyTrailing },
    };
    var buffer: [512]u8 = undefined;
    for (cases) |case| {
        var writer: wire.Writer = .init(&buffer);
        var query = try startExtended(&writer, PilotByName, &.{ .{ .text = "a" }, .{ .int8 = 1 } });
        _ = try feed(&query, &(parse_complete ++ bind_complete ++ pilot_description));
        try testing.expectError(case.err, feed(&query, case.row));
        try testing.expectEqual(@as(u64, 0), query.rows);
    }
}

test "query: messages out of order are refused" {
    var buffer: [512]u8 = undefined;
    const cases = [_][]const u8{
        // Rows before the description, BindComplete before ParseComplete, ReadyForQuery
        // before the command finished, a CommandComplete after it did, and a
        // PortalSuspended, which an Execute of every row never gets.
        &(parse_complete ++ bind_complete ++ pilot_row),
        &bind_complete,
        &(parse_complete ++ ready_idle),
        &(parse_complete ++ bind_complete ++ pilot_description ++ select_complete ++ select_complete),
        &(parse_complete ++ backend(.portal_suspended, "")),
        // An empty query's answer after a description of columns.
        &(parse_complete ++ bind_complete ++ pilot_description ++ backend(.empty_query_response, "")),
    };
    for (cases) |stream| {
        var writer: wire.Writer = .init(&buffer);
        var query = try startExtended(&writer, PilotByName, &.{ .{ .text = "a" }, .{ .int8 = 1 } });
        try testing.expectError(error.UnexpectedMessage, feed(&query, stream));
    }
}

test "query: a simple query takes several results in text format, and notices anywhere" {
    var buffer: [64]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    var query = try startSimple(&writer, "SELECT 1; SELECT 2");
    try testing.expectEqualSlices(u8, "Q" ++ be32(4 + 19) ++ "SELECT 1; SELECT 2\x00", writer.written());
    const one = backend(.row_description, be16(1) ++ column("x", 23, 0)) ++ backend(.data_row, be16(1) ++ be32(1) ++ "1") ++
        backend(.command_complete, "SELECT 1\x00");
    const notice = backend(.notice_response, "SNOTICE\x00C00000\x00\x00") ++ backend(.parameter_status, "TimeZone\x00UTC\x00");
    try testing.expect((try feed(&query, &(one ++ notice))) == .pending);
    var row = (try feed(&query, &(backend(.row_description, be16(1) ++ column("x", 23, 0)) ++ backend(.data_row, be16(1) ++ be32(1) ++ "2")))).row;
    try testing.expectEqualSlices(u8, "2", (try row.field()).?);
    const done = (try feed(&query, &(backend(.command_complete, "SELECT 1\x00") ++ backend(.ready_for_query, "T")))).done;
    try testing.expectEqual(@as(u64, 2), done.rows);
    try testing.expectEqual(TransactionStatus.in_transaction, done.status);
}

test "query: a simple query's binary column, an empty query and a bad status" {
    var buffer: [64]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    var query = try startSimple(&writer, "SELECT 1");
    try testing.expectError(error.ResultShapeInvalid, feed(&query, &backend(.row_description, be16(1) ++ column("x", 23, 1))));
    writer = .init(&buffer);
    query = try startSimple(&writer, "SELECT 1");
    const done = (try feed(&query, &(backend(.empty_query_response, "") ++ ready_idle))).done;
    try testing.expectEqual(@as(u64, 0), done.rows);
    writer = .init(&buffer);
    query = try startSimple(&writer, "SELECT 1");
    try testing.expectError(error.StatusInvalid, feed(&query, &backend(.ready_for_query, "X")));
}

/// error_fields_max fields that aren't the SQLSTATE.
const many_fields: []const u8 = blk: {
    var fields: []const u8 = "";
    for (0..error_fields_max) |_| fields = fields ++ "Mx\x00";
    break :blk fields;
};

test "query: an error response needs exactly one five-character SQLSTATE" {
    const cases = [_][]const u8{
        &backend(.error_response, "SERROR\x00Mno code\x00\x00"),
        &backend(.error_response, "C2350\x00\x00"),
        &backend(.error_response, "C23505\x00C23505\x00\x00"),
        &backend(.error_response, "C23505\x00"),
        // One field more than error_fields_max.
        &backend(.error_response, many_fields ++ "C23505\x00\x00"),
    };
    var buffer: [64]u8 = undefined;
    for (cases) |response| {
        var writer: wire.Writer = .init(&buffer);
        var query = try startSimple(&writer, "SELECT 1");
        try testing.expect(std.meta.isError(feed(&query, response)));
        try testing.expectEqual(@as(?[5]u8, null), query.sqlstate);
    }
}

test "query: an error response of exactly error_fields_max fields is taken" {
    var buffer: [64]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    var query = try startSimple(&writer, "SELECT 1");
    // error_fields_max - 1 message fields, then the SQLSTATE.
    const response = backend(.error_response, many_fields[3..] ++ "C23505\x00\x00");
    _ = try feed(&query, &response);
    try testing.expectEqualSlices(u8, "23505", &query.sqlstate.?);
}

test "query: decoding checks a value's size and bytes" {
    try testing.expectEqual(@as(i16, -2), try decodeInt(i16, &be16(-2)));
    try testing.expectEqual(@as(i32, 70000), try decodeInt(i32, &be32(70000)));
    try testing.expectError(error.ValueInvalid, decodeInt(i32, &be16(1)));
    try testing.expectError(error.ValueInvalid, decodeInt(i64, &be32(1)));
    try testing.expectEqual(false, try decodeBool("\x00"));
    try testing.expectError(error.ValueInvalid, decodeBool("\x02"));
    try testing.expectError(error.ValueInvalid, decodeBool(""));
}

test "query: placeholders are found wherever they stand" {
    try testing.expectEqual(@as(u64, 0b101), comptime placeholders("a = $1 and b = $3"));
    try testing.expectEqual(@as(u64, 0), comptime placeholders("SELECT $$text$$, $ 1"));
    try testing.expectEqual(@as(u64, 1 << 11), comptime placeholders("($12)"));
    try testing.expectEqual(@as(u64, 1), comptime placeholders("$1$1"));
}
