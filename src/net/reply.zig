//! An outgoing exchange's HTTP reply, read once it is whole (roadmap core 7).
//!
//! Job:
//!   Split the bytes a worker read (tls.zig moves bytes and leaves HTTP to the caller)
//!   into a status code and a body. The server closed the connection to end the reply, so
//!   the bytes are the whole reply: a `Content-Length` body must fill the rest exactly, a
//!   chunked body is decoded in place and must end at the last byte, and a reply with
//!   neither runs to the end.
//!
//! Inputs:
//!   The reply's bytes, in the buffer the request handed the pool.
//!
//! Outputs:
//!   The status code and the body, a slice of the same buffer; or a named error. A reply
//!   read from the network is never trusted: every length is bounded by the bytes there,
//!   and nothing here asserts on its content.
//!
//! Not understood, so refused: any transfer coding but chunked, a repeated
//! `Content-Length` or `Transfer-Encoding`, both at once, and header lines folded over two
//! lines. Requests ask for no compression, so a `Content-Encoding` is refused too.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

pub const Error = error{
    /// Not an HTTP/1.x status line, headers and a blank line, or a header line without a
    /// name and a colon.
    ReplyMalformed,
    /// A header this reader doesn't understand: a transfer coding other than chunked, a
    /// content coding, a repeated length or coding, or both a length and a coding.
    ReplyUnsupported,
    /// The body is shorter or longer than its length says, or its chunks are malformed
    /// or end before the last chunk.
    BodyMalformed,
};

pub const Reply = struct {
    status: u16,
    body: []const u8,
};

/// What the headers say about the body.
const Framing = union(enum) {
    to_close,
    length: u64,
    chunked,
};

/// Reads `bytes` as a whole HTTP/1.x reply; a chunked body is decoded in place.
pub fn parse(bytes: []u8) Error!Reply {
    const head_end = std.mem.find(u8, bytes, "\r\n\r\n") orelse return error.ReplyMalformed;
    const status_end = std.mem.find(u8, bytes[0 .. head_end + 2], "\r\n").?;
    const status = try statusCode(bytes[0..status_end]);
    const framing = try headers(bytes[status_end + 2 .. head_end + 2]);
    const rest = bytes[head_end + 4 ..];
    const body: []const u8 = switch (framing) {
        .to_close => rest,
        .length => |length| if (length == rest.len) rest else return error.BodyMalformed,
        .chunked => try dechunk(rest),
    };
    assert(body.len <= rest.len);
    assert(head_end + 4 + rest.len == bytes.len);
    return .{ .status = status, .body = body };
}

/// "HTTP/1.0 " or "HTTP/1.1 ", three digits, then a space and a reason or nothing.
fn statusCode(line: []const u8) Error!u16 {
    assert(std.mem.find(u8, line, "\r\n") == null);
    const prefix_len = "HTTP/1.x ".len;
    if (line.len < prefix_len + 3) return error.ReplyMalformed;
    if (!std.mem.startsWith(u8, line, "HTTP/1.")) return error.ReplyMalformed;
    if ((line[7] != '0' and line[7] != '1') or line[8] != ' ') return error.ReplyMalformed;
    if (line.len > prefix_len + 3 and line[prefix_len + 3] != ' ') return error.ReplyMalformed;
    var status: u16 = 0;
    for (line[prefix_len .. prefix_len + 3]) |digit| {
        if (digit < '0' or digit > '9') return error.ReplyMalformed;
        status = status * 10 + (digit - '0');
    }
    if (status < 100) return error.ReplyMalformed;
    assert(line.len >= prefix_len + 3);
    return status;
}

/// Reads the header lines (each ending in CRLF) for the body's framing.
fn headers(lines: []const u8) Error!Framing {
    assert(lines.len == 0 or std.mem.endsWith(u8, lines, "\r\n"));
    var length: ?u64 = null;
    var chunked: ?bool = null;
    var at: usize = 0;
    // Every line takes at least its CRLF.
    var count: usize = 0;
    while (at < lines.len) : (count += 1) {
        assert(count < lines.len);
        const end = at + std.mem.find(u8, lines[at..], "\r\n").?;
        const line = lines[at..end];
        at = end + 2;
        if (line.len == 0 or line[0] == ' ' or line[0] == '\t') return error.ReplyMalformed;
        const colon = std.mem.findScalar(u8, line, ':') orelse return error.ReplyMalformed;
        // A name must end at its colon: "Transfer-Encoding : chunked" is refused, never
        // read as some other header.
        if (colon == 0 or line[colon - 1] == ' ' or line[colon - 1] == '\t') return error.ReplyMalformed;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            if (length != null) return error.ReplyUnsupported;
            length = number(value, 10) orelse return error.ReplyMalformed;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (chunked != null) return error.ReplyUnsupported;
            chunked = std.ascii.eqlIgnoreCase(value, "chunked");
        } else if (std.ascii.eqlIgnoreCase(name, "content-encoding")) {
            if (!std.ascii.eqlIgnoreCase(value, "identity")) return error.ReplyUnsupported;
        }
    }
    assert(at == lines.len);
    if (chunked) |is_chunked| {
        if (!is_chunked or length != null) return error.ReplyUnsupported;
        return .chunked;
    }
    if (length) |value| return .{ .length = value };
    return .to_close;
}

/// Digits in `radix` (10 or 16) and nothing else, within u64; null otherwise. Stricter
/// than std's parser, which also takes underscores and a sign.
fn number(text: []const u8, radix: u8) ?u64 {
    assert(radix == 10 or radix == 16);
    if (text.len == 0) return null;
    var value: u64 = 0;
    for (text) |byte| {
        const digit = std.fmt.charToDigit(byte, radix) catch return null;
        value = std.math.mul(u64, value, radix) catch return null;
        value = std.math.add(u64, value, digit) catch return null;
    }
    // Only zeros read as zero.
    assert(value != 0 or text[0] == '0');
    return value;
}

/// Longest chunk-size line, extensions and all. A size this long has many leading zeros.
const chunk_line_max: usize = 256;

/// Decodes a chunked body in place: each chunk's data moves down over the size lines
/// before it. The last chunk (size zero) and any trailer lines must end the bytes.
fn dechunk(bytes: []u8) Error![]const u8 {
    var read: usize = 0;
    var written: usize = 0;
    // Every chunk but the last takes at least four bytes: a digit, CRLF, a byte of data.
    var chunks: usize = 0;
    while (chunks <= bytes.len) : (chunks += 1) {
        const window = bytes[read..@min(bytes.len, read + chunk_line_max)];
        const line_end = std.mem.find(u8, window, "\r\n") orelse return error.BodyMalformed;
        const size_text = window[0 .. std.mem.findScalar(u8, window[0..line_end], ';') orelse line_end];
        const size = number(std.mem.trim(u8, size_text, " \t"), 16) orelse return error.BodyMalformed;
        read += line_end + 2;
        if (size == 0) break;
        if (size > bytes.len - read or bytes.len - read - size < 2) return error.BodyMalformed;
        const data_len: usize = @intCast(size);
        if (!std.mem.eql(u8, bytes[read + data_len ..][0..2], "\r\n")) return error.BodyMalformed;
        @memmove(bytes[written..][0..data_len], bytes[read..][0..data_len]);
        written += data_len;
        read += data_len + 2;
        assert(written < read);
    } else return error.BodyMalformed;
    try trailers(bytes[read..]);
    assert(written <= read);
    return bytes[0..written];
}

/// The trailer lines after the last chunk, then the blank line, and nothing after.
fn trailers(rest: []const u8) Error!void {
    if (std.mem.eql(u8, rest, "\r\n")) return;
    const end = std.mem.find(u8, rest, "\r\n\r\n") orelse return error.BodyMalformed;
    if (end + 4 != rest.len) return error.BodyMalformed;
    // Each trailer line is a header line: a name, then a colon.
    var at: usize = 0;
    var lines: usize = 0;
    while (at < end + 2) : (lines += 1) {
        assert(lines <= rest.len / 2);
        const line_end = at + std.mem.find(u8, rest[at..], "\r\n").?;
        const colon = std.mem.findScalar(u8, rest[at..line_end], ':') orelse return error.BodyMalformed;
        if (colon == 0) return error.BodyMalformed;
        at = line_end + 2;
    }
    assert(at == end + 2);
}

// ---- Tests -------------------------------------------------------------------------------

fn parseCopy(buffer: []u8, text: []const u8) Error!Reply {
    @memcpy(buffer[0..text.len], text);
    return parse(buffer[0..text.len]);
}

test "reply: a body framed by its length, by chunks, or by the close" {
    var buffer: [256]u8 = undefined;
    const sized = try parseCopy(&buffer, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello");
    try testing.expectEqual(@as(u16, 200), sized.status);
    try testing.expectEqualStrings("hello", sized.body);
    const chunked = try parseCopy(&buffer, "HTTP/1.1 200 OK\r\ntransfer-encoding: Chunked\r\n\r\n" ++
        "3;ext=1\r\nhel\r\n2\r\nlo\r\n0\r\n\r\n");
    try testing.expectEqualStrings("hello", chunked.body);
    const trailed = try parseCopy(&buffer, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        "A\r\n0123456789\r\n0\r\nX-Trailer: 1\r\n\r\n");
    try testing.expectEqualStrings("0123456789", trailed.body);
    const closed = try parseCopy(&buffer, "HTTP/1.0 503\r\nServer: x\r\n\r\ndown");
    try testing.expectEqual(@as(u16, 503), closed.status);
    try testing.expectEqualStrings("down", closed.body);
    const empty = try parseCopy(&buffer, "HTTP/1.1 204 No Content\r\n\r\n");
    try testing.expectEqualStrings("", empty.body);
}

test "reply: a body that doesn't match its framing is refused" {
    var buffer: [256]u8 = undefined;
    try testing.expectError(error.BodyMalformed, parseCopy(&buffer, "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nhello"));
    try testing.expectError(error.BodyMalformed, parseCopy(&buffer, "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nhello"));
    const chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n";
    // Cut before the last chunk, a size past the bytes, data without its CRLF, bytes after.
    try testing.expectError(error.BodyMalformed, parseCopy(&buffer, chunked ++ "5\r\nhello\r\n"));
    try testing.expectError(error.BodyMalformed, parseCopy(&buffer, chunked ++ "9\r\nhello\r\n0\r\n\r\n"));
    try testing.expectError(error.BodyMalformed, parseCopy(&buffer, chunked ++ "4\r\nhello\r\n0\r\n\r\n"));
    try testing.expectError(error.BodyMalformed, parseCopy(&buffer, chunked ++ "2\r\nhiXX0\r\n\r\n"));
    try testing.expectError(error.BodyMalformed, parseCopy(&buffer, chunked ++ "0\r\n\r\nx"));
    try testing.expectError(error.BodyMalformed, parseCopy(&buffer, chunked ++ "0\r\nNoColon\r\n\r\n"));
    try testing.expectError(error.BodyMalformed, parseCopy(&buffer, chunked ++ "0\r\n\r\n\r\n"));
    try testing.expectError(error.BodyMalformed, parseCopy(&buffer, chunked ++ "g\r\nhello\r\n0\r\n\r\n"));
    try testing.expectError(error.BodyMalformed, parseCopy(&buffer, chunked ++ "ffffffffffffffffff\r\n"));
}

test "reply: framing this reader doesn't understand is refused" {
    var buffer: [256]u8 = undefined;
    const cases = [_][]const u8{
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx",
        "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\nx",
    };
    for (cases) |case| try testing.expectError(error.ReplyUnsupported, parseCopy(&buffer, case));
    try testing.expectEqualStrings("x", (try parseCopy(&buffer, "HTTP/1.1 200 OK\r\nContent-Encoding: identity\r\n\r\nx")).body);
}

test "reply: a malformed status line or header is refused" {
    var buffer: [256]u8 = undefined;
    const cases = [_][]const u8{
        "HTTP/1.1 200 OK\r\nno end",
        "HTTP/2 200 OK\r\n\r\n",
        "HTTP/1.1 20 OK\r\n\r\n",
        "HTTP/1.1 2000 OK\r\n\r\n",
        "HTTP/1.1 099 OK\r\n\r\n",
        "HTTP/1.1 2x0 OK\r\n\r\n",
        "HTTP/1.1 200 OK\r\nNoColon\r\n\r\n",
        "HTTP/1.1 200 OK\r\n: empty name\r\n\r\n",
        "HTTP/1.1 200 OK\r\nA: b\r\n folded\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding : chunked\r\n\r\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 1_0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: +1\r\n\r\nx",
    };
    for (cases) |case| try testing.expectError(error.ReplyMalformed, parseCopy(&buffer, case));
}
