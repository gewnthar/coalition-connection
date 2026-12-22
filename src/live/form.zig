//! Form bodies as a browser posts them (application/x-www-form-urlencoded).
//!
//! Job:
//!   Find one field's raw value in a body ("a=1&b=2"), and decode a value: "+" is a space
//!   and "%XY" the byte with that hex value.
//!
//! Inputs:
//!   Request bodies, untrusted: every check is a named error, never an assertion.
//!
//! Outputs:
//!   Slices of the body, or of the caller's buffer once decoded.
//!
//! Limits: the request's own (constants.http_request_size_max) and the caller's buffer.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");

/// The raw value of `name` in a form body ("a=1&b=2"), escapes and all, or null when it
/// isn't there; a value named twice is an error. The caller decodes it.
pub fn value(body: []const u8, comptime name: []const u8) error{QueryInvalid}!?[]const u8 {
    assert(body.len <= constants.http_request_size_max);
    assert(name.len > 0);
    var found: ?[]const u8 = null;
    var pairs = std.mem.splitScalar(u8, body, '&');
    var count: u32 = 0;
    while (pairs.next()) |pair| : (count += 1) {
        assert(count <= body.len);
        if (!std.mem.startsWith(u8, pair, name ++ "=")) continue;
        if (found != null) return error.QueryInvalid;
        found = pair[name.len + 1 ..];
    }
    return found;
}

pub const DecodeError = error{
    /// A '%' not followed by two hex digits.
    EscapeInvalid,
    /// The decoded value doesn't fit the caller's buffer.
    ValueTooLong,
};

/// `encoded` decoded into `out`: "+" is a space and "%XY" one byte. The bytes may be any
/// value, so the caller checks what it takes.
pub fn decode(encoded: []const u8, out: []u8) DecodeError![]const u8 {
    assert(encoded.len <= constants.http_request_size_max);
    assert(out.len > 0);
    var len: usize = 0;
    var at: usize = 0;
    while (at < encoded.len) : (len += 1) {
        assert(len <= at);
        if (len == out.len) return error.ValueTooLong;
        const byte = encoded[at];
        if (byte == '%') {
            if (encoded.len - at < 3) return error.EscapeInvalid;
            const high = std.fmt.charToDigit(encoded[at + 1], 16) catch return error.EscapeInvalid;
            const low = std.fmt.charToDigit(encoded[at + 2], 16) catch return error.EscapeInvalid;
            out[len] = high * 16 + low;
            at += 3;
        } else {
            out[len] = if (byte == '+') ' ' else byte;
            at += 1;
        }
    }
    // Each byte out took one to three bytes in.
    assert(len <= encoded.len and encoded.len <= 3 * len);
    return out[0..len];
}

const testing = std.testing;

test "form: a value keeps its escapes, and one named twice is refused" {
    try testing.expectEqualStrings("A%26B+C", (try value("character=1&label=A%26B+C", "label")).?);
    try testing.expectEqualStrings("", (try value("label=&character=1", "label")).?);
    try testing.expectEqual(@as(?[]const u8, null), try value("character=1&labels=x", "label"));
    try testing.expectError(error.QueryInvalid, value("label=a&label=b", "label"));
}

test "form: a value decodes its escapes and pluses, and a bad escape or a full buffer is refused" {
    var out: [8]u8 = undefined;
    try testing.expectEqualStrings("18:30", try decode("18%3A30", &out));
    try testing.expectEqualStrings("a b+/", try decode("a+b%2b%2F", &out));
    try testing.expectEqualStrings("", try decode("", &out));
    try testing.expectEqualStrings("\x00\xff", try decode("%00%FF", &out));
    for ([_][]const u8{ "%", "%3", "%3G", "%G3", "a%", "%%41" }) |bad| {
        try testing.expectError(error.EscapeInvalid, decode(bad, &out));
    }
    try testing.expectEqualStrings("12345678", try decode("12345678", &out));
    try testing.expectError(error.ValueTooLong, decode("123456789", &out));
    try testing.expectError(error.ValueTooLong, decode("12345678%41", &out));
}
