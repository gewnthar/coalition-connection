//! Valkey commands (roadmap core 14): the login and the commands sessions and queues send.
//!
//! Job:
//!   Write one command as RESP3 (resp3.zig) and read its reply into a typed result. The
//!   login is HELLO 3 with AUTH, which switches the connection to RESP3 and logs in with the
//!   ACL user in one round trip; the rest are GET, SET with an expiry, SET of a key that
//!   exists keeping its expiry (XX KEEPTTL), DEL, EXPIRE, and a
//!   push to or pop from either end of a list. Like resp3.zig, this does no I/O: the event
//!   loop sends what `encode` writes and hands `parse` the values `resp3.decode` read.
//!
//! Inputs:
//!   `encode`: a `Command` and a buffer of valkey_message_size_max bytes.
//!   `parse`: the kind of command sent, how many values it pushed (`pushedOf`), and the
//!   values of its one decoded reply.
//!
//! Outputs:
//!   `encode`: the command's length in the buffer, or a named error for arguments outside
//!   the rules (an empty key or credential, an expiry outside 1 to
//!   valkey_expiry_seconds_max, a push of no values or too many).
//!   `parse`: a `Result`; `.refused` with the server's error line when it refused the
//!   command (a refused login among them); or `error.ReplyUnexpected` when the reply is not
//!   one the command can get. Like every error from `resp3.decode`, that means the
//!   connection no longer follows the protocol: the caller closes it. A push whose reply
//!   names a list shorter than the values it pushed gets `error.PushLengthShort`: the reply
//!   was whole, so the connection still follows the protocol, but the push can't be trusted
//!   to have stored them all. Strings in a result are slices of the reply's input.
//!
//! Timeouts: a command has none of its own. The pool (pool.zig) gives each one a deadline
//! and closes the connection of one that runs past it.
//!
//! Limits (src/constants.zig):
//!   valkey_command_arguments_max, valkey_expiry_seconds_max, and those of resp3.zig.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const resp3 = @import("resp3.zig");

const arguments_max = constants.valkey_command_arguments_max;
const expiry_seconds_max = constants.valkey_expiry_seconds_max;

/// The protocol version HELLO asks for.
const protocol_version = 3;

/// The most values one push sends: the command's name and key take two arguments.
pub const push_values_max: u32 = arguments_max - 2;

/// Digits in the largest u32, the widest expiry written.
const seconds_digits_max: u32 = 10;

comptime {
    // HELLO 3 AUTH username password is the widest fixed command.
    assert(arguments_max >= 5);
    assert(push_values_max >= 1);
    assert(expiry_seconds_max > 0);
    assert(std.math.maxInt(u32) < std.math.pow(u64, 10, seconds_digits_max));
}

/// Which end of a list a push or pop works on.
pub const Side = enum { left, right };

/// One command. Keys, values and credentials are bytes: RESP3 sends them as bulk strings,
/// so any byte may appear in them.
pub const Command = union(enum) {
    /// HELLO 3 AUTH username password.
    hello: struct { username: []const u8, password: []const u8 },
    /// GET key.
    get: []const u8,
    /// SET key value EX seconds.
    set: struct { key: []const u8, value: []const u8, seconds: u32 },
    /// SET key value XX KEEPTTL: a new value for a key that exists, keeping its expiry; a
    /// missing key stays missing.
    replace: struct { key: []const u8, value: []const u8 },
    /// DEL key.
    del: []const u8,
    /// EXPIRE key seconds.
    expire: struct { key: []const u8, seconds: u32 },
    /// LPUSH or RPUSH key value...
    push: struct { side: Side, key: []const u8, values: []const []const u8 },
    /// LPOP or RPOP key.
    pop: struct { side: Side, key: []const u8 },
};

pub const Kind = std.meta.Tag(Command);

/// What a reply said, by the command it answers.
pub const Result = union(enum) {
    /// HELLO: logged in, speaking RESP3. SET: stored.
    ok,
    /// GET and pops: the value, or null for a missing key or an empty list.
    value: ?[]const u8,
    /// DEL: whether the key existed. EXPIRE: whether the key existed and got its expiry.
    /// SET XX KEEPTTL: whether the key existed and took the value.
    flag: bool,
    /// Pushes: the list's length after the push.
    length: u64,
    /// The server refused the command: its error line, such as "WRONGPASS ...".
    refused: []const u8,
};

pub const EncodeError = error{
    /// An empty key.
    KeyInvalid,
    /// An empty username or password.
    CredentialInvalid,
    /// An expiry of 0 seconds or over valkey_expiry_seconds_max.
    ExpiryInvalid,
    /// A push of no values, or more than push_values_max.
    ValuesCountInvalid,
} || resp3.EncodeError;

pub const ParseError = error{
    /// A reply the command can't get: the wrong type, more than one value where one is
    /// due, a count out of range, or a HELLO that didn't settle on RESP3.
    ReplyUnexpected,
    /// A push's reply names a list shorter than the values the push sent. A longer list is
    /// fine: the list may have held values before.
    PushLengthShort,
};

/// How many values `command` pushes: its value count for a push, 0 for any other command.
/// `parse` checks a push's reply against it. Only for a command `encode` accepted, so a
/// push holds from 1 to push_values_max values.
pub fn pushedOf(command: Command) u32 {
    const pushed: u32 = switch (command) {
        // A length past u32 is past push_values_max too: the assertion below names it.
        .push => |push| std.math.cast(u32, push.values.len) orelse std.math.maxInt(u32),
        .hello, .get, .set, .replace, .del, .expire, .pop => 0,
    };
    assert(pushed <= push_values_max);
    assert((command == .push) == (pushed > 0));
    return pushed;
}

/// Writes `command` into `buffer` and returns its length.
pub fn encode(buffer: []u8, command: Command) EncodeError!u32 {
    assert(buffer.len > 0);
    var arguments: [arguments_max][]const u8 = undefined;
    var seconds_text: [seconds_digits_max]u8 = undefined;
    const count = try collect(&arguments, &seconds_text, command);
    assert(count >= 2 and count <= arguments_max);
    const length = try resp3.encodeCommand(buffer, arguments[0..count]);
    assert(length <= buffer.len);
    return length;
}

/// Writes `command`'s arguments, its name first, into `arguments` and returns how many.
fn collect(arguments: *[arguments_max][]const u8, seconds_text: *[seconds_digits_max]u8, command: Command) EncodeError!u32 {
    const count: u32 = switch (command) {
        .hello => |hello| blk: {
            if (hello.username.len == 0 or hello.password.len == 0) return error.CredentialInvalid;
            arguments[0..5].* = .{ "HELLO", "3", "AUTH", hello.username, hello.password };
            break :blk 5;
        },
        .get, .del => |key| blk: {
            if (key.len == 0) return error.KeyInvalid;
            arguments[0..2].* = .{ if (command == .get) "GET" else "DEL", key };
            break :blk 2;
        },
        .set => |set| blk: {
            if (set.key.len == 0) return error.KeyInvalid;
            const seconds = try secondsText(seconds_text, set.seconds);
            arguments[0..5].* = .{ "SET", set.key, set.value, "EX", seconds };
            break :blk 5;
        },
        .replace => |replace| blk: {
            if (replace.key.len == 0) return error.KeyInvalid;
            arguments[0..5].* = .{ "SET", replace.key, replace.value, "XX", "KEEPTTL" };
            break :blk 5;
        },
        .expire => |expire| blk: {
            if (expire.key.len == 0) return error.KeyInvalid;
            const seconds = try secondsText(seconds_text, expire.seconds);
            arguments[0..3].* = .{ "EXPIRE", expire.key, seconds };
            break :blk 3;
        },
        .push => |push| blk: {
            if (push.key.len == 0) return error.KeyInvalid;
            if (push.values.len == 0 or push.values.len > push_values_max) return error.ValuesCountInvalid;
            arguments[0] = if (push.side == .left) "LPUSH" else "RPUSH";
            arguments[1] = push.key;
            @memcpy(arguments[2..][0..push.values.len], push.values);
            break :blk @intCast(2 + push.values.len);
        },
        .pop => |pop| blk: {
            if (pop.key.len == 0) return error.KeyInvalid;
            arguments[0..2].* = .{ if (pop.side == .left) "LPOP" else "RPOP", pop.key };
            break :blk 2;
        },
    };
    // Every command names itself and then at least one key or argument, none empty but a
    // value.
    assert(count >= 2 and count <= arguments_max);
    assert(arguments[0].len > 0 and arguments[1].len > 0);
    return count;
}

/// Writes `seconds` in decimal into `text`, after checking it is a valid expiry.
fn secondsText(text: *[seconds_digits_max]u8, seconds: u32) EncodeError![]const u8 {
    if (seconds == 0 or seconds > expiry_seconds_max) return error.ExpiryInvalid;
    // Digits are written from the end of `text` backwards.
    var rest = seconds;
    var start: u32 = seconds_digits_max;
    while (rest > 0) : (rest /= 10) {
        assert(start > 0);
        start -= 1;
        text[start] = '0' + @as(u8, @intCast(rest % 10));
    }
    const written = text[start..];
    assert(written.len > 0);
    assert(written[0] != '0');
    return written;
}

/// Reads the reply to a command of `kind` from its decoded values (`resp3.decode`'s table,
/// cut to the reply's count). `pushed` is `pushedOf` the command sent: from 1 to
/// push_values_max for a push, 0 for any other command.
pub fn parse(kind: Kind, pushed: u32, values: []const resp3.Value) ParseError!Result {
    assert(values.len > 0);
    assert(values.len <= constants.valkey_reply_values_max);
    assert((kind == .push) == (pushed > 0));
    assert(pushed <= push_values_max);
    switch (values[0]) {
        .simple_error => |line| {
            // An error is one value: nothing may follow it.
            if (values.len != 1) return error.ReplyUnexpected;
            return .{ .refused = line };
        },
        else => {},
    }
    if (kind == .hello) return parseHello(values);
    // Every other command's reply is a single value.
    if (values.len != 1) return error.ReplyUnexpected;
    const value = values[0];
    const result: Result = switch (kind) {
        .hello => unreachable, // Handled above.
        .set => if (value == .simple_string and std.mem.eql(u8, value.simple_string, "OK"))
            .ok
        else
            return error.ReplyUnexpected,
        // XX answers OK when the key existed and took the value, null when it was missing.
        .replace => switch (value) {
            .simple_string => |line| if (std.mem.eql(u8, line, "OK")) .{ .flag = true } else return error.ReplyUnexpected,
            .null => .{ .flag = false },
            else => return error.ReplyUnexpected,
        },
        .get, .pop => switch (value) {
            .bulk_string => |bytes| .{ .value = bytes },
            .null => .{ .value = null },
            else => return error.ReplyUnexpected,
        },
        // DEL of one key and EXPIRE both answer 0 or 1.
        .del, .expire => switch (value) {
            .integer => |number| if (number == 0 or number == 1)
                .{ .flag = number == 1 }
            else
                return error.ReplyUnexpected,
            else => return error.ReplyUnexpected,
        },
        // A list's length is never negative, and a push leaves at least the values it
        // pushed.
        .push => switch (value) {
            .integer => |number| if (number < 0)
                return error.ReplyUnexpected
            else if (number < pushed)
                return error.PushLengthShort
            else
                .{ .length = @intCast(number) },
            else => return error.ReplyUnexpected,
        },
    };
    return result;
}

/// HELLO answers a map of the server's properties; it must hold "proto" set to 3.
fn parseHello(values: []const resp3.Value) ParseError!Result {
    assert(values.len > 0);
    assert(values[0] != .simple_error);
    const pairs = switch (values[0]) {
        .map => |pairs| pairs,
        else => return error.ReplyUnexpected,
    };
    var index: u32 = 1;
    var proto_seen = false;
    for (0..pairs) |_| {
        // The decoder hands over whole replies, so every promised key and value is there.
        if (index >= values.len) return error.ReplyUnexpected;
        const key = values[index];
        index = try skip(values, index);
        if (index >= values.len) return error.ReplyUnexpected;
        const is_proto = (key == .bulk_string and std.mem.eql(u8, key.bulk_string, "proto")) or
            (key == .simple_string and std.mem.eql(u8, key.simple_string, "proto"));
        if (is_proto) {
            if (proto_seen) return error.ReplyUnexpected;
            proto_seen = true;
            const value = values[index];
            if (value != .integer or value.integer != protocol_version) return error.ReplyUnexpected;
        }
        index = try skip(values, index);
    }
    if (index != values.len or !proto_seen) return error.ReplyUnexpected;
    assert(index <= values.len);
    return .ok;
}

/// The index after the whole value at `start`, its elements included. Values come in
/// prefix order, so a count of values still owed walks the subtree without recursion.
fn skip(values: []const resp3.Value, start: u32) ParseError!u32 {
    assert(start < values.len);
    assert(values.len <= constants.valkey_reply_values_max);
    var index = start;
    var owed: u64 = 1;
    while (owed > 0) {
        if (index >= values.len) return error.ReplyUnexpected;
        owed -= 1;
        owed += switch (values[index]) {
            .array => |count| count,
            .map => |pairs| @as(u64, pairs) * 2,
            else => 0,
        };
        index += 1;
    }
    assert(index > start);
    return index;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn expectEncoded(command: Command, expected: []const u8) !void {
    var buffer: [256]u8 = undefined;
    const length = try encode(&buffer, command);
    try testing.expectEqualStrings(expected, buffer[0..length]);
}

/// Decodes `input` as one whole reply and parses it as the reply to `kind`.
/// A push is taken to have sent one value.
fn parseText(kind: Kind, input: []const u8, values: []resp3.Value) !Result {
    return parsePushed(kind, if (kind == .push) 1 else 0, input, values);
}

/// Decodes `input` as one whole reply and parses it as the reply to `kind` with `pushed`
/// values pushed.
fn parsePushed(kind: Kind, pushed: u32, input: []const u8, values: []resp3.Value) !Result {
    const reply = try resp3.decode(input, values);
    try testing.expectEqual(input.len, reply.consumed);
    return parse(kind, pushed, values[0..reply.count]);
}

test "commands: each command encodes as its arguments in order" {
    try expectEncoded(.{ .hello = .{ .username = "app", .password = "p\r\nw" } }, "*5\r\n$5\r\nHELLO\r\n$1\r\n3\r\n$4\r\nAUTH\r\n$3\r\napp\r\n$4\r\np\r\nw\r\n");
    try expectEncoded(.{ .get = "session:1" }, "*2\r\n$3\r\nGET\r\n$9\r\nsession:1\r\n");
    try expectEncoded(.{ .set = .{ .key = "k", .value = "", .seconds = 3600 } }, "*5\r\n$3\r\nSET\r\n$1\r\nk\r\n$0\r\n\r\n$2\r\nEX\r\n$4\r\n3600\r\n");
    try expectEncoded(.{ .replace = .{ .key = "k", .value = "v" } }, "*5\r\n$3\r\nSET\r\n$1\r\nk\r\n$1\r\nv\r\n$2\r\nXX\r\n$7\r\nKEEPTTL\r\n");
    try expectEncoded(.{ .del = "k" }, "*2\r\n$3\r\nDEL\r\n$1\r\nk\r\n");
    try expectEncoded(.{ .expire = .{ .key = "k", .seconds = 1 } }, "*3\r\n$6\r\nEXPIRE\r\n$1\r\nk\r\n$1\r\n1\r\n");
    try expectEncoded(.{ .push = .{ .side = .left, .key = "q", .values = &.{ "a", "bc" } } }, "*4\r\n$5\r\nLPUSH\r\n$1\r\nq\r\n$1\r\na\r\n$2\r\nbc\r\n");
    try expectEncoded(.{ .push = .{ .side = .right, .key = "q", .values = &.{"a"} } }, "*3\r\n$5\r\nRPUSH\r\n$1\r\nq\r\n$1\r\na\r\n");
    try expectEncoded(.{ .pop = .{ .side = .left, .key = "q" } }, "*2\r\n$4\r\nLPOP\r\n$1\r\nq\r\n");
    try expectEncoded(.{ .pop = .{ .side = .right, .key = "q" } }, "*2\r\n$4\r\nRPOP\r\n$1\r\nq\r\n");
}

test "commands: arguments outside the rules are refused before anything is written" {
    var buffer: [256]u8 = @splat(0xaa);
    try testing.expectError(error.KeyInvalid, encode(&buffer, .{ .get = "" }));
    try testing.expectError(error.KeyInvalid, encode(&buffer, .{ .del = "" }));
    try testing.expectError(error.KeyInvalid, encode(&buffer, .{ .pop = .{ .side = .left, .key = "" } }));
    try testing.expectError(error.KeyInvalid, encode(&buffer, .{ .set = .{ .key = "", .value = "v", .seconds = 1 } }));
    try testing.expectError(error.KeyInvalid, encode(&buffer, .{ .expire = .{ .key = "", .seconds = 1 } }));
    try testing.expectError(error.KeyInvalid, encode(&buffer, .{ .replace = .{ .key = "", .value = "v" } }));
    try testing.expectError(error.KeyInvalid, encode(&buffer, .{ .push = .{ .side = .left, .key = "", .values = &.{"a"} } }));
    try testing.expectError(error.CredentialInvalid, encode(&buffer, .{ .hello = .{ .username = "", .password = "p" } }));
    try testing.expectError(error.CredentialInvalid, encode(&buffer, .{ .hello = .{ .username = "u", .password = "" } }));
    try testing.expectError(error.ExpiryInvalid, encode(&buffer, .{ .set = .{ .key = "k", .value = "v", .seconds = 0 } }));
    try testing.expectError(error.ExpiryInvalid, encode(&buffer, .{ .expire = .{ .key = "k", .seconds = expiry_seconds_max + 1 } }));
    try testing.expectError(error.ValuesCountInvalid, encode(&buffer, .{ .push = .{ .side = .right, .key = "q", .values = &.{} } }));
    const too_many: [push_values_max + 1][]const u8 = @splat("v");
    try testing.expectError(error.ValuesCountInvalid, encode(&buffer, .{ .push = .{ .side = .right, .key = "q", .values = &too_many } }));
    for (buffer) |byte| try testing.expectEqual(@as(u8, 0xaa), byte);
    // The limits themselves are accepted.
    _ = try encode(&buffer, .{ .expire = .{ .key = "k", .seconds = expiry_seconds_max } });
    _ = try encode(&buffer, .{ .push = .{ .side = .right, .key = "q", .values = too_many[0..push_values_max] } });
}

test "commands: a buffer too small for the command is refused" {
    var buffer: [8]u8 = undefined;
    try testing.expectError(error.BufferTooSmall, encode(&buffer, .{ .get = "session:1" }));
}

test "commands: each reply parses to its command's result" {
    var values: [16]resp3.Value = undefined;
    try testing.expectEqual(Result.ok, try parseText(.set, "+OK\r\n", &values));
    try testing.expectEqualStrings("v", (try parseText(.get, "$1\r\nv\r\n", &values)).value.?);
    try testing.expectEqual(@as(?[]const u8, null), (try parseText(.get, "_\r\n", &values)).value);
    try testing.expectEqualStrings("", (try parseText(.pop, "$0\r\n\r\n", &values)).value.?);
    try testing.expectEqual(@as(?[]const u8, null), (try parseText(.pop, "_\r\n", &values)).value);
    try testing.expectEqual(Result{ .flag = true }, try parseText(.del, ":1\r\n", &values));
    try testing.expectEqual(Result{ .flag = false }, try parseText(.expire, ":0\r\n", &values));
    try testing.expectEqual(Result{ .flag = true }, try parseText(.replace, "+OK\r\n", &values));
    try testing.expectEqual(Result{ .flag = false }, try parseText(.replace, "_\r\n", &values));
    try testing.expectEqual(Result{ .length = 7 }, try parseText(.push, ":7\r\n", &values));
    const refused = try parseText(.get, "-WRONGTYPE Operation against a key\r\n", &values);
    try testing.expectEqualStrings("WRONGTYPE Operation against a key", refused.refused);
}

test "commands: a reply of the wrong shape for its command is unexpected" {
    var values: [16]resp3.Value = undefined;
    const cases = [_]struct { kind: Kind, input: []const u8 }{
        .{ .kind = .set, .input = "+QUEUED\r\n" },
        .{ .kind = .set, .input = "_\r\n" },
        .{ .kind = .set, .input = "$2\r\nOK\r\n" },
        .{ .kind = .get, .input = ":1\r\n" },
        .{ .kind = .get, .input = "*1\r\n$1\r\nv\r\n" },
        .{ .kind = .pop, .input = "+v\r\n" },
        .{ .kind = .del, .input = ":2\r\n" },
        .{ .kind = .del, .input = ":-1\r\n" },
        .{ .kind = .expire, .input = "+OK\r\n" },
        .{ .kind = .replace, .input = "+QUEUED\r\n" },
        .{ .kind = .replace, .input = ":1\r\n" },
        .{ .kind = .replace, .input = "$2\r\nOK\r\n" },
        .{ .kind = .push, .input = ":-1\r\n" },
        .{ .kind = .push, .input = "_\r\n" },
        .{ .kind = .hello, .input = "+OK\r\n" },
    };
    for (cases) |case| {
        try testing.expectError(error.ReplyUnexpected, parseText(case.kind, case.input, &values));
    }
}

test "commands: a push's reply must name at least the values it pushed" {
    var values: [16]resp3.Value = undefined;
    // As many as pushed, or more when the list held values before.
    try testing.expectEqual(Result{ .length = 3 }, try parsePushed(.push, 3, ":3\r\n", &values));
    try testing.expectEqual(Result{ .length = 9 }, try parsePushed(.push, 3, ":9\r\n", &values));
    const max: i64 = std.math.maxInt(i64);
    const longest = std.fmt.comptimePrint(":{d}\r\n", .{max});
    try testing.expectEqual(Result{ .length = max }, try parsePushed(.push, push_values_max, longest, &values));
    // Fewer than pushed: the server lost some, or never stored them.
    try testing.expectError(error.PushLengthShort, parsePushed(.push, 3, ":2\r\n", &values));
    try testing.expectError(error.PushLengthShort, parsePushed(.push, 3, ":0\r\n", &values));
    try testing.expectError(error.PushLengthShort, parsePushed(.push, 1, ":0\r\n", &values));
    try testing.expectError(error.PushLengthShort, parsePushed(.push, push_values_max, std.fmt.comptimePrint(":{d}\r\n", .{push_values_max - 1}), &values));
    // A negative length is no list at all, and a refusal is the server's answer whatever
    // was pushed.
    try testing.expectError(error.ReplyUnexpected, parsePushed(.push, 3, ":-1\r\n", &values));
    const refused = try parsePushed(.push, 3, "-WRONGTYPE Operation against a key\r\n", &values);
    try testing.expectEqualStrings("WRONGTYPE Operation against a key", refused.refused);
}

test "commands: pushedOf counts a push's values and nothing else" {
    const one = [_][]const u8{"a"};
    const most: [push_values_max][]const u8 = @splat("v");
    try testing.expectEqual(@as(u32, 1), pushedOf(.{ .push = .{ .side = .left, .key = "q", .values = &one } }));
    try testing.expectEqual(push_values_max, pushedOf(.{ .push = .{ .side = .right, .key = "q", .values = &most } }));
    try testing.expectEqual(@as(u32, 0), pushedOf(.{ .get = "q" }));
    try testing.expectEqual(@as(u32, 0), pushedOf(.{ .pop = .{ .side = .left, .key = "q" } }));
    try testing.expectEqual(@as(u32, 0), pushedOf(.{ .set = .{ .key = "q", .value = "v", .seconds = 1 } }));
    try testing.expectEqual(@as(u32, 0), pushedOf(.{ .hello = .{ .username = "u", .password = "p" } }));
    try testing.expectEqual(@as(u32, 0), pushedOf(.{ .del = "q" }));
    try testing.expectEqual(@as(u32, 0), pushedOf(.{ .expire = .{ .key = "q", .seconds = 1 } }));
}

test "commands: HELLO's reply must settle on RESP3, whatever else it carries" {
    var values: [32]resp3.Value = undefined;
    const accepted = "%3\r\n$6\r\nserver\r\n$6\r\nvalkey\r\n$5\r\nproto\r\n:3\r\n" ++
        "$7\r\nmodules\r\n*1\r\n%1\r\n$4\r\nname\r\n$1\r\nm\r\n";
    try testing.expectEqual(Result.ok, try parseText(.hello, accepted, &values));
    try testing.expectEqual(Result.ok, try parseText(.hello, "%1\r\n+proto\r\n:3\r\n", &values));
    const refused = try parseText(.hello, "-WRONGPASS invalid username-password pair\r\n", &values);
    try testing.expectEqualStrings("WRONGPASS invalid username-password pair", refused.refused);
    const unexpected = [_][]const u8{
        "%1\r\n$5\r\nproto\r\n:2\r\n",
        "%1\r\n$5\r\nproto\r\n$1\r\n3\r\n",
        "%1\r\n$6\r\nserver\r\n$6\r\nvalkey\r\n",
        "%0\r\n",
        "%2\r\n$5\r\nproto\r\n:3\r\n$5\r\nproto\r\n:3\r\n",
        // "proto" as a value, not a key, doesn't count.
        "%1\r\n$1\r\nx\r\n*1\r\n$5\r\nproto\r\n",
    };
    for (unexpected) |input| {
        try testing.expectError(error.ReplyUnexpected, parseText(.hello, input, &values));
    }
}

test "commands: an error with values after it, or a table cut short, is unexpected" {
    const error_then_more = [_]resp3.Value{ .{ .simple_error = "ERR" }, .null };
    try testing.expectError(error.ReplyUnexpected, parse(.get, 0, &error_then_more));
    const value_then_more = [_]resp3.Value{ .{ .bulk_string = "v" }, .null };
    try testing.expectError(error.ReplyUnexpected, parse(.get, 0, &value_then_more));
    // A map promising a pair the table doesn't hold.
    const cut = [_]resp3.Value{ .{ .map = 1 }, .{ .bulk_string = "proto" } };
    try testing.expectError(error.ReplyUnexpected, parse(.hello, 0, &cut));
    const nested_cut = [_]resp3.Value{ .{ .map = 1 }, .{ .array = 2 }, .null };
    try testing.expectError(error.ReplyUnexpected, parse(.hello, 0, &nested_cut));
    // A whole HELLO map with a value after it is not one reply.
    const trailing = [_]resp3.Value{ .{ .map = 1 }, .{ .bulk_string = "proto" }, .{ .integer = 3 }, .null };
    try testing.expectError(error.ReplyUnexpected, parse(.hello, 0, &trailing));
    try testing.expectEqual(Result.ok, try parse(.hello, 0, trailing[0..3]));
}

test "commands: every encoded command decodes back to its arguments" {
    var buffer: [256]u8 = undefined;
    var values: [16]resp3.Value = undefined;
    const length = try encode(&buffer, .{ .set = .{ .key = "a", .value = "b", .seconds = 42 } });
    const reply = try resp3.decode(buffer[0..length], &values);
    try testing.expectEqual(@as(u32, 6), reply.count);
    const expected = [_][]const u8{ "SET", "a", "b", "EX", "42" };
    for (expected, values[1..6]) |text, value| try testing.expectEqualStrings(text, value.bulk_string);
}
