//! An ESI answer (roadmap core 22): the status, the body, and the headers the rate limits
//! and the cache read (core 23 to core 25), each kept as raw text for them to parse.
//!
//! The reply is read whole by src/net/reply.zig, which decodes a chunked body in place
//! after the head; the head itself is left as it came, so header values stay where they
//! are. A header this file keeps that comes twice is refused: two different limits in
//! one answer can't both be believed.

const std = @import("std");
const assert = std.debug.assert;
const reply = @import("../net/reply.zig");

pub const Error = reply.Error || error{
    /// A header the client reads came more than once.
    HeaderRepeated,
};

/// The headers kept, by name. Values have their surrounding spaces and tabs trimmed and
/// point into the reply buffer.
pub const Headers = struct {
    ratelimit_group: ?[]const u8 = null,
    ratelimit_limit: ?[]const u8 = null,
    ratelimit_remaining: ?[]const u8 = null,
    ratelimit_used: ?[]const u8 = null,
    retry_after: ?[]const u8 = null,
    error_limit_remain: ?[]const u8 = null,
    error_limit_reset: ?[]const u8 = null,
    etag: ?[]const u8 = null,
    expires: ?[]const u8 = null,
    last_modified: ?[]const u8 = null,
    pages: ?[]const u8 = null,
};

/// The wire names of `Headers`' fields, in declaration order.
const names = [_][]const u8{
    "X-Ratelimit-Group",
    "X-Ratelimit-Limit",
    "X-Ratelimit-Remaining",
    "X-Ratelimit-Used",
    "Retry-After",
    "X-ESI-Error-Limit-Remain",
    "X-ESI-Error-Limit-Reset",
    "ETag",
    "Expires",
    "Last-Modified",
    "X-Pages",
};

comptime {
    assert(names.len == @typeInfo(Headers).@"struct".field_names.len);
}

pub const Response = struct {
    status: u16,
    body: []const u8,
    headers: Headers,
};

/// Reads `bytes` as a whole HTTP/1.x reply. The result points into `bytes`.
pub fn read(bytes: []u8) Error!Response {
    const parsed = try reply.parse(bytes);
    // reply.parse found the head's end, so it is there.
    const head_end = std.mem.find(u8, bytes, "\r\n\r\n").?;
    const status_end = std.mem.find(u8, bytes[0 .. head_end + 2], "\r\n").?;
    assert(status_end <= head_end);
    const headers = try readHeaders(bytes[status_end + 2 .. head_end + 2]);
    assert(parsed.body.len <= bytes.len);
    return .{ .status = parsed.status, .body = parsed.body, .headers = headers };
}

/// `head` is the header lines, each ending in CRLF.
fn readHeaders(head: []const u8) Error!Headers {
    assert(head.len == 0 or std.mem.endsWith(u8, head, "\r\n"));
    var headers: Headers = .{};
    var rest = head;
    // Each line takes at least its CRLF, so there are at most head.len / 2 of them.
    var lines: usize = 0;
    while (rest.len > 0) : (lines += 1) {
        assert(lines <= head.len / 2);
        const line_end = std.mem.find(u8, rest, "\r\n").?;
        try keep(&headers, rest[0..line_end]);
        rest = rest[line_end + 2 ..];
    }
    assert(rest.len == 0);
    return headers;
}

fn keep(headers: *Headers, line: []const u8) Error!void {
    // reply.parse refused a line without a name and a colon.
    const colon = std.mem.findScalar(u8, line, ':') orelse return error.ReplyMalformed;
    assert(colon < line.len);
    const name = line[0..colon];
    const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
    inline for (@typeInfo(Headers).@"struct".field_names, 0..) |field_name, index| {
        if (std.ascii.eqlIgnoreCase(name, names[index])) {
            if (@field(headers, field_name) != null) return error.HeaderRepeated;
            @field(headers, field_name) = value;
            assert(@field(headers, field_name).?.len == value.len);
            return;
        }
    }
}

const testing = std.testing;

fn expectRead(text: []const u8) !Response {
    const static = struct {
        var buffer: [512]u8 = undefined;
    };
    assert(text.len <= static.buffer.len);
    @memcpy(static.buffer[0..text.len], text);
    return read(static.buffer[0..text.len]);
}

test "answer: the kept headers are read by name, any case, trimmed" {
    const response = try expectRead("HTTP/1.1 200 OK\r\n" ++
        "x-ratelimit-group: char-detail\r\nX-Ratelimit-Limit: 150/15m\r\n" ++
        "X-Ratelimit-Remaining:\t148 \r\nX-RATELIMIT-USED: 2\r\nETag: \"abc\"\r\n" ++
        "Expires: Wed, 23 Dec 2026 08:15:00 GMT\r\nLast-Modified: Wed, 23 Dec 2026 08:10:00 GMT\r\n" ++
        "X-Pages: 3\r\nX-ESI-Error-Limit-Remain: 100\r\nX-ESI-Error-Limit-Reset: 42\r\n" ++
        "Retry-After: 7\r\nServer: other\r\nContent-Length: 2\r\n\r\n[]");
    try testing.expectEqual(@as(u16, 200), response.status);
    try testing.expectEqualStrings("[]", response.body);
    const h = response.headers;
    try testing.expectEqualStrings("char-detail", h.ratelimit_group.?);
    try testing.expectEqualStrings("150/15m", h.ratelimit_limit.?);
    try testing.expectEqualStrings("148", h.ratelimit_remaining.?);
    try testing.expectEqualStrings("2", h.ratelimit_used.?);
    try testing.expectEqualStrings("\"abc\"", h.etag.?);
    try testing.expectEqualStrings("Wed, 23 Dec 2026 08:15:00 GMT", h.expires.?);
    try testing.expectEqualStrings("Wed, 23 Dec 2026 08:10:00 GMT", h.last_modified.?);
    try testing.expectEqualStrings("3", h.pages.?);
    try testing.expectEqualStrings("100", h.error_limit_remain.?);
    try testing.expectEqualStrings("42", h.error_limit_reset.?);
    try testing.expectEqualStrings("7", h.retry_after.?);
}

test "answer: missing headers stay null and a chunked body is decoded" {
    const response = try expectRead("HTTP/1.1 304 Not Modified\r\nTransfer-Encoding: chunked\r\nETag: x\r\n\r\n2\r\nab\r\n0\r\n\r\n");
    try testing.expectEqual(@as(u16, 304), response.status);
    try testing.expectEqualStrings("ab", response.body);
    try testing.expectEqualStrings("x", response.headers.etag.?);
    try testing.expect(response.headers.pages == null);
    try testing.expect(response.headers.ratelimit_group == null);
}

test "answer: a repeated kept header is refused, a repeated other one is not" {
    try testing.expectError(error.HeaderRepeated, expectRead("HTTP/1.1 200 OK\r\nX-Pages: 1\r\nx-pages: 2\r\nContent-Length: 0\r\n\r\n"));
    _ = try expectRead("HTTP/1.1 200 OK\r\nVia: a\r\nVia: b\r\nContent-Length: 0\r\n\r\n");
}

test "answer: a malformed reply keeps the reader's error" {
    try testing.expectError(error.ReplyMalformed, expectRead("HTTP/1.1 200 OK\r\n"));
    try testing.expectError(error.BodyMalformed, expectRead("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nab"));
}
