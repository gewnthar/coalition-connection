//! Postgres's wire protocol, version 3.0 (roadmap core 9): message framing.
//!
//! Job:
//!   Write frontend messages into a caller's buffer, split backend messages off the bytes
//!   read from a connection, and read a body's fields, all without allocating. Every length
//!   that comes from the server is checked against a limit before a byte of what it covers
//!   is taken. What each message means (startup and authentication, queries, rows) comes
//!   with the slices that send and read them.
//!
//! Inputs:
//!   `Writer`: a buffer, then messages built field by field.
//!   `decodeFrame`: the bytes read so far from a connection.
//!   `Reader`: one backend message's body.
//!
//! Outputs:
//!   `Writer`: whole messages at the front of the buffer, or a named error; a refused field
//!   drops the message it was part of, so the buffer never holds half a message.
//!   `decodeFrame`: one message's type, its body (a slice of the input) and the bytes it
//!   took; `error.Incomplete` when it is not all there yet; or a named error. A length
//!   over the limit is refused as soon as the header arrives, before the body does.
//!   `Reader`: each field in turn, or a named error when the body runs out or a length or
//!   count read from it breaks a rule.
//!
//! Every backend message type of protocol 3.0 is taken. A type whose body has a fixed size
//! must have exactly that size; every other type at least its fixed part. Message types
//! not in 3.0 are refused at their first byte.
//!
//! Limits (src/constants.zig):
//!   postgres_message_size_max, postgres_startup_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");

const message_size_max = constants.postgres_message_size_max;
const startup_size_max = constants.postgres_startup_size_max;

/// Protocol 3.0 as the startup message names it: major 3 in the high 16 bits, minor 0.
pub const protocol_version: i32 = 3 << 16;

/// A typed message's header: its type byte, then a length word that counts itself and the
/// body but not the type byte.
pub const header_size: u32 = 5;

/// The largest body a typed message may carry.
pub const body_size_max: u32 = message_size_max - header_size;

/// The most parameters a startup message can hold: after its length word, the version and
/// the final zero, each takes at least a one-byte name and two zeros.
pub const parameters_max: u32 = (startup_size_max - 9) / 3;

comptime {
    // The length word is an int32.
    assert(message_size_max - 1 <= std.math.maxInt(i32));
    assert(message_size_max > header_size);
    // A startup message is its length word, the version, and at least the final zero.
    assert(startup_size_max >= 9);
    assert(startup_size_max <= message_size_max);
}

/// The frontend message types this client sends.
pub const Frontend = enum(u8) {
    bind = 'B',
    close = 'C',
    describe = 'D',
    execute = 'E',
    flush = 'H',
    parse = 'P',
    /// PasswordMessage, SASLInitialResponse and SASLResponse share this type byte.
    password = 'p',
    query = 'Q',
    sync = 'S',
    terminate = 'X',
};

/// Every backend message type of protocol 3.0.
pub const Backend = enum(u8) {
    authentication = 'R',
    backend_key_data = 'K',
    bind_complete = '2',
    close_complete = '3',
    command_complete = 'C',
    copy_data = 'd',
    copy_done = 'c',
    copy_in_response = 'G',
    copy_out_response = 'H',
    copy_both_response = 'W',
    data_row = 'D',
    empty_query_response = 'I',
    error_response = 'E',
    function_call_response = 'V',
    negotiate_protocol_version = 'v',
    no_data = 'n',
    notice_response = 'N',
    notification_response = 'A',
    parameter_description = 't',
    parameter_status = 'S',
    parse_complete = '1',
    portal_suspended = 's',
    ready_for_query = 'Z',
    row_description = 'T',
};

/// The body sizes protocol 3.0 allows a backend message: at least `min` bytes, and exactly
/// `min` when `exact`.
pub const BodySize = struct { min: u32, exact: bool };

/// Each backend type's body size, by type byte; null for a byte that names no type.
const body_sizes: [256]?BodySize = blk: {
    var table: [256]?BodySize = @splat(null);
    for (std.enums.values(Backend)) |kind| table[@backingInt(kind)] = bodySizeOf(kind);
    break :blk table;
};

pub fn bodySizeOf(kind: Backend) BodySize {
    const size: BodySize = switch (kind) {
        .bind_complete,
        .close_complete,
        .copy_done,
        .empty_query_response,
        .no_data,
        .parse_complete,
        .portal_suspended,
        => .{ .min = 0, .exact = true },
        // The transaction status.
        .ready_for_query => .{ .min = 1, .exact = true },
        // The process id and the secret key.
        .backend_key_data => .{ .min = 8, .exact = true },
        .copy_data => .{ .min = 0, .exact = false },
        // A string's zero, or the zero that ends a list of fields.
        .command_complete, .error_response, .notice_response => .{ .min = 1, .exact = false },
        // An int16 count; two strings' zeros.
        .data_row, .row_description, .parameter_description, .parameter_status => .{ .min = 2, .exact = false },
        // The format byte and an int16 count.
        .copy_in_response, .copy_out_response, .copy_both_response => .{ .min = 3, .exact = false },
        // An int32: the request code, or a result's length.
        .authentication, .function_call_response => .{ .min = 4, .exact = false },
        // The process id and two strings' zeros.
        .notification_response => .{ .min = 6, .exact = false },
        // The newest minor version and an int32 count.
        .negotiate_protocol_version => .{ .min = 8, .exact = false },
    };
    // No fixed part is wider than two int32s, and only CopyData may be empty and still
    // carry a body of any size.
    assert(size.min <= 8);
    assert(size.min > 0 or size.exact or kind == .copy_data);
    return size;
}

// ---- Frontend ----------------------------------------------------------------------------

pub const EncodeError = error{
    /// The message would be over postgres_message_size_max, or a startup message over
    /// postgres_startup_size_max.
    MessageTooLarge,
    /// The message fits its limit but not the buffer given.
    BufferTooSmall,
    /// A string holding a zero byte, which would end it early; or a startup parameter
    /// with an empty name, which would end the list.
    StringInvalid,
};

/// A startup parameter: a name such as "user" or "database", and its value.
pub const Parameter = struct { name: []const u8, value: []const u8 };

/// Writes frontend messages one after another into a fixed buffer. Begin a message, add
/// its fields, then finish it. A refused field drops the open message.
pub const Writer = struct {
    buffer: []u8,
    /// The end of the last whole message.
    length: u32 = 0,
    /// The end of what the open message has so far.
    position: u32 = 0,
    open: bool = false,
    /// The open message's type, or null for a startup message.
    kind: ?Frontend = null,

    pub fn init(buffer: []u8) Writer {
        // Positions are u32: a caller's buffer is a few messages long, never 4 GiB.
        assert(buffer.len <= std.math.maxInt(u32));
        const writer: Writer = .{ .buffer = buffer };
        assert(writer.written().len == 0);
        return writer;
    }

    /// The whole messages written so far.
    pub fn written(self: *const Writer) []const u8 {
        assert(self.length <= self.position);
        assert(!self.open or self.position >= self.length + 4);
        return self.buffer[0..self.length];
    }

    /// Opens a typed message: its type byte and a length word filled in by `finish`.
    pub fn begin(self: *Writer, kind: Frontend) EncodeError!void {
        assert(!self.open);
        assert(self.position == self.length);
        if (self.buffer.len - self.length < header_size) return error.BufferTooSmall;
        self.open = true;
        self.kind = kind;
        self.buffer[self.length] = @backingInt(kind);
        self.position = self.length + header_size;
    }

    /// Writes a whole startup message: the protocol version, then each parameter's name
    /// and value, then the zero that ends the list.
    pub fn startup(self: *Writer, parameters: []const Parameter) EncodeError!void {
        assert(!self.open);
        assert(self.position == self.length);
        // Every parameter takes at least three bytes after the length word, the version and
        // the final zero, so a longer list can't fit.
        if (parameters.len > parameters_max) return error.MessageTooLarge;
        if (self.buffer.len - self.length < 4) return error.BufferTooSmall;
        self.open = true;
        self.kind = null;
        self.position = self.length + 4;
        try self.int32(protocol_version);
        for (parameters) |parameter| {
            if (parameter.name.len == 0) return self.drop(error.StringInvalid);
            try self.string(parameter.name);
            try self.string(parameter.value);
        }
        try self.byte(0);
        assert(self.position - self.length >= 9);
        self.finish();
    }

    pub fn byte(self: *Writer, value: u8) EncodeError!void {
        assert(self.open);
        const room = try self.reserve(1);
        room[0] = value;
        assert(self.buffer[self.position - 1] == value);
    }

    pub fn int16(self: *Writer, value: i16) EncodeError!void {
        assert(self.open);
        const room = try self.reserve(2);
        std.mem.writeInt(i16, room[0..2], value, .big);
        assert(room.ptr + 2 == self.buffer[self.position..].ptr);
    }

    pub fn int32(self: *Writer, value: i32) EncodeError!void {
        assert(self.open);
        const room = try self.reserve(4);
        std.mem.writeInt(i32, room[0..4], value, .big);
        assert(room.ptr + 4 == self.buffer[self.position..].ptr);
    }

    /// Raw bytes, such as a parameter's value after its length word.
    pub fn bytes(self: *Writer, value: []const u8) EncodeError!void {
        assert(self.open);
        const room = try self.reserve(value.len);
        @memcpy(room, value);
        assert(room.ptr + value.len == self.buffer[self.position..].ptr);
    }

    /// A string and the zero that ends it.
    pub fn string(self: *Writer, value: []const u8) EncodeError!void {
        if (std.mem.findScalar(u8, value, 0) != null) return self.drop(error.StringInvalid);
        const room = try self.reserve(@as(u64, value.len) + 1);
        @memcpy(room[0..value.len], value);
        room[value.len] = 0;
    }

    /// Closes the open message: fills in its length word and makes it whole.
    pub fn finish(self: *Writer) void {
        assert(self.open);
        const word = self.length + @as(u32, if (self.kind == null) 0 else 1);
        const size = self.position - word;
        assert(size >= 4);
        // Sync, Flush and Terminate carry no body.
        if (self.kind) |kind| {
            switch (kind) {
                .sync, .flush, .terminate => assert(size == 4),
                else => {},
            }
        }
        std.mem.writeInt(i32, self.buffer[word..][0..4], @intCast(size), .big);
        self.length = self.position;
        self.open = false;
    }

    /// Room for `count` more bytes of the open message, or the open message dropped.
    fn reserve(self: *Writer, count: u64) EncodeError![]u8 {
        assert(self.open);
        assert(self.position <= self.buffer.len);
        const limit: u32 = if (self.kind == null) startup_size_max else message_size_max;
        const end = @as(u64, self.position) + count;
        if (end - self.length > limit) return self.drop(error.MessageTooLarge);
        if (end > self.buffer.len) return self.drop(error.BufferTooSmall);
        const start = self.position;
        self.position = @intCast(end);
        return self.buffer[start..self.position];
    }

    /// Drops the open message and returns `err`.
    fn drop(self: *Writer, err: EncodeError) EncodeError {
        assert(self.open);
        assert(self.position >= self.length);
        self.position = self.length;
        self.open = false;
        return err;
    }
};

// ---- Backend -----------------------------------------------------------------------------

pub const FrameError = error{
    /// The message isn't all there yet: read more and decode again from the start.
    Incomplete,
    /// A type byte that names no backend message of protocol 3.0.
    TypeUnknown,
    /// A length word under 4, the bytes it counts itself.
    LengthInvalid,
    /// A message over postgres_message_size_max.
    MessageTooLarge,
    /// A body shorter than its type's fixed part, or not the size of a fixed-size type.
    BodySizeInvalid,
};

/// One backend message: `consumed` bytes of input, of which `body` follows the header.
pub const Frame = struct {
    kind: Backend,
    body: []const u8,
    consumed: u32,
};

/// Splits one backend message off the front of `input`. Bytes after it are left alone:
/// they belong to the next one.
pub fn decodeFrame(input: []const u8) FrameError!Frame {
    if (input.len == 0) return error.Incomplete;
    const size = body_sizes[input[0]] orelse return error.TypeUnknown;
    if (input.len < header_size) return error.Incomplete;
    const length = std.mem.readInt(i32, input[1..header_size], .big);
    if (length < 4) return error.LengthInvalid;
    const body_length: u32 = @intCast(length - 4);
    if (body_length > body_size_max) return error.MessageTooLarge;
    if (body_length < size.min) return error.BodySizeInvalid;
    if (size.exact and body_length != size.min) return error.BodySizeInvalid;
    const end = header_size + body_length;
    if (input.len < end) return error.Incomplete;
    const frame: Frame = .{
        .kind = @fromBackingInt(input[0]),
        .body = input[header_size..end],
        .consumed = end,
    };
    assert(frame.consumed <= message_size_max);
    assert(frame.body.len >= size.min);
    return frame;
}

pub const BodyError = error{
    /// A field runs past the end of the body.
    BodyTruncated,
    /// A string with no zero before the body ends.
    StringUnterminated,
    /// A value's length under -1 (-1 is a null).
    LengthInvalid,
    /// A count that is negative or over the caller's limit.
    CountInvalid,
    /// Bytes left after the last field.
    BodyTrailing,
};

/// Reads a backend message's body field by field. Strings and byte runs are slices of the
/// body, so they live as long as its buffer.
pub const Reader = struct {
    body: []const u8,
    position: u32 = 0,

    pub fn init(body: []const u8) Reader {
        assert(body.len <= body_size_max);
        const reader: Reader = .{ .body = body };
        assert(reader.remaining() == body.len);
        return reader;
    }

    pub fn remaining(self: *const Reader) u32 {
        assert(self.body.len <= body_size_max);
        assert(self.position <= self.body.len);
        return @intCast(self.body.len - self.position);
    }

    pub fn byte(self: *Reader) BodyError!u8 {
        const taken = try self.take(1);
        assert(taken.len == 1);
        assert(self.position >= 1);
        return taken[0];
    }

    pub fn int16(self: *Reader) BodyError!i16 {
        const taken = try self.take(2);
        assert(taken.len == 2);
        assert(self.position >= 2);
        return std.mem.readInt(i16, taken[0..2], .big);
    }

    pub fn int32(self: *Reader) BodyError!i32 {
        const taken = try self.take(4);
        assert(taken.len == 4);
        assert(self.position >= 4);
        return std.mem.readInt(i32, taken[0..4], .big);
    }

    /// An int16 count of what follows, at most `max`. A refused count takes nothing.
    pub fn count(self: *Reader, max: u16) BodyError!u16 {
        // An int16 can't count past its own largest value.
        assert(max <= std.math.maxInt(i16));
        const start = self.position;
        const value = try self.int16();
        if (value < 0 or value > max) {
            self.position = start;
            return error.CountInvalid;
        }
        assert(self.position == start + 2);
        return @intCast(value);
    }

    /// A value's int32 length: null for -1, which stands for SQL NULL. A refused length
    /// takes nothing.
    pub fn length(self: *Reader) BodyError!?u32 {
        const start = self.position;
        const value = try self.int32();
        assert(self.position == start + 4);
        if (value == -1) return null;
        if (value < -1) {
            self.position = start;
            return error.LengthInvalid;
        }
        return @intCast(value);
    }

    /// The next `size` bytes, checked against what the body holds before any is taken.
    pub fn bytes(self: *Reader, size: u32) BodyError![]const u8 {
        const taken = try self.take(size);
        assert(taken.len == size);
        assert(self.position >= size);
        return taken;
    }

    /// A string up to its zero; the zero is taken but not returned.
    pub fn string(self: *Reader) BodyError![]const u8 {
        const rest = self.body[self.position..];
        const zero = std.mem.findScalar(u8, rest, 0) orelse return error.StringUnterminated;
        assert(rest[zero] == 0);
        const text = rest[0..zero];
        self.position += @as(u32, @intCast(zero)) + 1;
        assert(self.position <= self.body.len);
        return text;
    }

    /// Succeeds only when every byte of the body was read.
    pub fn finish(self: *const Reader) BodyError!void {
        assert(self.position <= self.body.len);
        if (self.remaining() != 0) return error.BodyTrailing;
        assert(self.position == self.body.len);
    }

    fn take(self: *Reader, size: u32) BodyError![]const u8 {
        if (size > self.remaining()) return error.BodyTruncated;
        const start = self.position;
        self.position += size;
        assert(self.position <= self.body.len);
        assert(start + size <= self.body.len);
        return self.body[start..self.position];
    }
};

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "wire: writes typed messages with their length words" {
    var buffer: [64]u8 = undefined;
    var writer: Writer = .init(&buffer);
    try writer.begin(.query);
    try writer.string("SELECT 1");
    writer.finish();
    try writer.begin(.bind);
    try writer.string("");
    try writer.string("s1");
    try writer.int16(1);
    try writer.int32(2);
    try writer.bytes("ab");
    writer.finish();
    try writer.begin(.sync);
    writer.finish();
    try testing.expectEqualSlices(u8, "Q\x00\x00\x00\x0dSELECT 1\x00" ++
        "B\x00\x00\x00\x10\x00s1\x00\x00\x01\x00\x00\x00\x02ab" ++
        "S\x00\x00\x00\x04", writer.written());
}

test "wire: writes a startup message" {
    var buffer: [64]u8 = undefined;
    var writer: Writer = .init(&buffer);
    try writer.startup(&.{
        .{ .name = "user", .value = "cc" },
        .{ .name = "database", .value = "" },
    });
    try testing.expectEqualSlices(u8, "\x00\x00\x00\x1b\x00\x03\x00\x00" ++
        "user\x00cc\x00database\x00\x00\x00", writer.written());
    // The version alone and the final zero: nine bytes.
    var bare: Writer = .init(buffer[0..9]);
    try bare.startup(&.{});
    try testing.expectEqualSlices(u8, "\x00\x00\x00\x09\x00\x03\x00\x00\x00", bare.written());
    var short: Writer = .init(buffer[0..8]);
    try testing.expectError(error.BufferTooSmall, short.startup(&.{}));
}

test "wire: a refused field drops its message and keeps the ones before it" {
    var buffer: [16]u8 = undefined;
    var writer: Writer = .init(&buffer);
    try writer.begin(.sync);
    writer.finish();
    try writer.begin(.query);
    try testing.expectError(error.StringInvalid, writer.string("a\x00b"));
    try testing.expectEqualSlices(u8, "S\x00\x00\x00\x04", writer.written());
    // 11 bytes are left: the header, five bytes and the zero fill them; six bytes don't fit.
    try writer.begin(.query);
    try testing.expectError(error.BufferTooSmall, writer.string("abcdef"));
    try writer.begin(.query);
    try writer.string("abcde");
    writer.finish();
    try testing.expectEqual(@as(usize, 16), writer.written().len);
    try testing.expectError(error.BufferTooSmall, writer.begin(.sync));
    var unnamed: Writer = .init(&buffer);
    try testing.expectError(error.StringInvalid, unnamed.startup(&.{.{ .name = "", .value = "x" }}));
    try testing.expectEqual(@as(usize, 0), unnamed.written().len);
}

test "wire: a message over the limit is refused even when the buffer holds it" {
    const buffer = try testing.allocator.alloc(u8, message_size_max + 1);
    defer testing.allocator.free(buffer);
    const source = try testing.allocator.alloc(u8, message_size_max);
    defer testing.allocator.free(source);
    @memset(source, 'x');
    var writer: Writer = .init(buffer);
    // The header and body_size_max bytes make exactly the largest message.
    try writer.begin(.password);
    try writer.bytes(source[0..body_size_max]);
    writer.finish();
    try testing.expectEqual(@as(usize, message_size_max), writer.written().len);
    var over: Writer = .init(buffer);
    try over.begin(.password);
    try testing.expectError(error.MessageTooLarge, over.bytes(source[0 .. body_size_max + 1]));
    try testing.expectEqual(@as(usize, 0), over.written().len);
    // A startup message has its own, smaller limit: 10000 bytes.
    comptime assert(startup_size_max == 10_000);
    var startup: Writer = .init(buffer);
    const fits = source[0 .. startup_size_max - 8 - 4];
    try startup.startup(&.{.{ .name = "u", .value = fits }});
    try testing.expectEqual(@as(usize, startup_size_max), startup.written().len);
    var too_long: Writer = .init(buffer);
    const long = source[0 .. startup_size_max - 8 - 3];
    try testing.expectError(error.MessageTooLarge, too_long.startup(&.{.{ .name = "u", .value = long }}));
    // A field over the limit and over the buffer at once: the limit is named.
    var small: Writer = .init(buffer[0..20]);
    const huge = source[0..startup_size_max];
    try testing.expectError(error.MessageTooLarge, small.startup(&.{.{ .name = "u", .value = huge }}));
    // The most parameters fit; one more is refused before a byte is written, even by a
    // buffer too small to show it.
    var most: [parameters_max + 1]Parameter = @splat(.{ .name = "u", .value = "" });
    var full: Writer = .init(buffer);
    try full.startup(most[0..parameters_max]);
    try testing.expectEqual(@as(usize, 9 + 3 * parameters_max), full.written().len);
    try testing.expectError(error.MessageTooLarge, small.startup(&most));
}

test "wire: splits a backend message and leaves the next" {
    const input = "Z\x00\x00\x00\x05I" ++ "C\x00\x00\x00\x0dSELECT 1\x00" ++ "1\x00";
    const first = try decodeFrame(input);
    try testing.expectEqual(Backend.ready_for_query, first.kind);
    try testing.expectEqualSlices(u8, "I", first.body);
    try testing.expectEqual(@as(u32, 6), first.consumed);
    const second = try decodeFrame(input[first.consumed..]);
    try testing.expectEqual(Backend.command_complete, second.kind);
    try testing.expectEqualSlices(u8, "SELECT 1\x00", second.body);
    try testing.expectError(error.Incomplete, decodeFrame(input[first.consumed + second.consumed ..]));
    const empty = try decodeFrame("1\x00\x00\x00\x04");
    try testing.expectEqual(Backend.parse_complete, empty.kind);
    try testing.expectEqual(@as(usize, 0), empty.body.len);
}

test "wire: every prefix of a backend message is incomplete" {
    const input = "D\x00\x00\x00\x10\x00\x02\x00\x00\x00\x02hi\xff\xff\xff\xff";
    const frame = try decodeFrame(input);
    try testing.expectEqual(@as(u32, input.len), frame.consumed);
    for (0..input.len) |cut| {
        try testing.expectError(error.Incomplete, decodeFrame(input[0..cut]));
    }
}

test "wire: refuses types, lengths and sizes outside protocol 3.0" {
    const cases = [_]struct { input: []const u8, err: FrameError }{
        // Refused at the type byte, before the length arrives.
        .{ .input = "Q", .err = error.TypeUnknown },
        .{ .input = "\x00\x00\x00\x00\x04", .err = error.TypeUnknown },
        .{ .input = "Z\x00\x00\x00\x03", .err = error.LengthInvalid },
        .{ .input = "Z\xff\xff\xff\xff", .err = error.LengthInvalid },
        .{ .input = "Z\x80\x00\x00\x00", .err = error.LengthInvalid },
        .{ .input = "Z\x00\x00\x00\x04", .err = error.BodySizeInvalid },
        .{ .input = "Z\x00\x00\x00\x06", .err = error.BodySizeInvalid },
        .{ .input = "1\x00\x00\x00\x05", .err = error.BodySizeInvalid },
        .{ .input = "K\x00\x00\x00\x0b", .err = error.BodySizeInvalid },
        .{ .input = "R\x00\x00\x00\x07", .err = error.BodySizeInvalid },
        .{ .input = "v\x00\x00\x00\x0b", .err = error.BodySizeInvalid },
        .{ .input = "C\x00\x00\x00\x04", .err = error.BodySizeInvalid },
        // Over the limit: refused at the header, before the body arrives.
        .{ .input = "D\x00\x10\x00\x00", .err = error.MessageTooLarge },
        .{ .input = "d\x7f\xff\xff\xff", .err = error.MessageTooLarge },
    };
    for (cases) |case| {
        try testing.expectError(case.err, decodeFrame(case.input));
    }
    // The largest body: the header and the length word give 2^20 - 1.
    comptime assert(message_size_max == 0x10_0000);
    try testing.expectError(error.Incomplete, decodeFrame("d\x00\x0f\xff\xff"));
    // A fixed-size type with a size it can't have is refused before a long body arrives.
    try testing.expectError(error.BodySizeInvalid, decodeFrame("n\x00\x00\x10\x00"));
}

test "wire: every backend type is taken at its smallest body" {
    var input: [header_size + 8]u8 = @splat(0);
    for (std.enums.values(Backend)) |kind| {
        const size = bodySizeOf(kind);
        input[0] = @backingInt(kind);
        std.mem.writeInt(i32, input[1..5], @intCast(4 + size.min), .big);
        const frame = try decodeFrame(input[0 .. header_size + size.min]);
        try testing.expectEqual(kind, frame.kind);
        try testing.expectEqual(header_size + size.min, frame.consumed);
        if (size.min == 0) continue;
        std.mem.writeInt(i32, input[1..5], @intCast(4 + size.min - 1), .big);
        try testing.expectError(error.BodySizeInvalid, decodeFrame(&input));
    }
}

test "wire: reads a body's fields and refuses what runs past it" {
    // A DataRow: two columns, "hi" and a null.
    var reader: Reader = .init("\x00\x02\x00\x00\x00\x02hi\xff\xff\xff\xff");
    try testing.expectEqual(@as(u16, 2), try reader.count(2));
    const size = (try reader.length()).?;
    try testing.expectEqualSlices(u8, "hi", try reader.bytes(size));
    try testing.expectEqual(@as(?u32, null), try reader.length());
    try reader.finish();

    var fields: Reader = .init("SFATAL\x00\x7f");
    try testing.expectEqual(@as(u8, 'S'), try fields.byte());
    try testing.expectEqualStrings("FATAL", try fields.string());
    try testing.expectError(error.BodyTrailing, fields.finish());
    try testing.expectError(error.StringUnterminated, fields.string());
    try testing.expectError(error.BodyTruncated, fields.int16());
    // A refused field takes nothing: the byte is still there.
    try testing.expectEqual(@as(u8, 0x7f), try fields.byte());

    // A refused count or length takes nothing: the field is still there to read.
    var bad: Reader = .init("\x00\x03\xff\xff\xff\xfe\x00\x00\x00\x09abc");
    try testing.expectError(error.CountInvalid, bad.count(2));
    try testing.expectEqual(@as(u16, 3), try bad.count(3));
    try testing.expectError(error.LengthInvalid, bad.length());
    try testing.expectEqual(@as(i32, -2), try bad.int32());
    var negative: Reader = .init("\xff\xff");
    try testing.expectError(error.CountInvalid, negative.count(2));
    try testing.expectEqual(@as(i16, -1), try negative.int16());
    // The length is read whole; the bytes it promises are not there.
    try testing.expectEqual(@as(?u32, 9), try bad.length());
    try testing.expectError(error.BodyTruncated, bad.bytes(9));
    try testing.expectEqualSlices(u8, "abc", try bad.bytes(3));
    try bad.finish();
}
