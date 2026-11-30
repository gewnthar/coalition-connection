//! Client address from X-Real-IP (roadmap core 50).
//!
//! Job: name the client each request came from. Only nginx reaches the server: the I/O
//! type admits no peer but the proxy's user (`io.PeerCheck`), and nginx replaces any
//! X-Real-IP a client sent with the address it saw itself (deploy/nginx/nginx.conf). So the one
//! field read is X-Real-IP, never X-Forwarded-For or CF-Connecting-IP, and the parser has
//! already refused a second copy of it (`error.RealIpDuplicate`).
//!
//! The field must hold exactly one IP literal, as nginx writes `$remote_addr`:
//!   - IPv4 in dotted decimal, four parts of 0 to 255 with no leading zeros;
//!   - IPv6 in the text forms of RFC 4291, section 2.2: eight groups of one to four hex
//!     digits in either case, at most one "::" for one or more groups of zeros, and an
//!     IPv4 address in place of the last two groups. No zone ("%eth0"), brackets or port.
//! Anything else (no field, an empty one, a list such as "192.0.2.1, 192.0.2.2", or any
//! other text) is not an address. The request is then the peer's own: the connection's
//! peer is nginx on the local socket, which has no IP address, so the request is answered
//! as coming from the proxy itself (`Client.peer`), with the reason. The server loop
//! counts each reason and logs them, paced (`FallbackLog`).
//!
//! Inputs: a parsed request, or the field's value as the parser gives it: trimmed of the
//! spaces and tabs around it.
//! Outputs: a `Client`, by value; nothing is allocated.
//! Limits: `address_text_max` bytes of address text; longer text is never an address.
//! `constants.client_ip_fallback_log_interval_ns` between log lines.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const io = @import("../io/root.zig");
const http_request = @import("http_request.zig");

/// The longest text an address can take: eight groups with an IPv4 tail, at their widest,
/// "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255".
pub const address_text_max: u32 = 45;

/// An address, in network byte order.
pub const Address = union(enum) {
    ip4: [4]u8,
    ip6: [16]u8,
};

/// Why a request has no address of its own and is the peer's.
pub const Fallback = enum(u8) {
    /// No X-Real-IP field.
    missing,
    /// The field is there, with nothing in it.
    empty,
    /// More than one value: a comma, or a space or tab between two values.
    list,
    /// One value, but not an IP literal.
    invalid,
};

/// The client a request came from.
pub const Client = union(enum) {
    /// The address nginx gave in X-Real-IP.
    address: Address,
    /// No usable X-Real-IP: the request is the peer's, nginx's own, for this reason.
    peer: Fallback,
};

pub const ParseError = error{AddressInvalid};

/// The client of `request`, from its one X-Real-IP field.
pub fn fromRequest(request: *const http_request.Request) Client {
    assert(request.head_len > 0);
    assert(request.header_count <= constants.http_headers_max);
    return fromField(request.header("X-Real-IP"));
}

/// The client a value of X-Real-IP names, or the peer with the reason when it names none.
/// `field` is the value as the parser gives it, trimmed, or null when there is no field.
pub fn fromField(field: ?[]const u8) Client {
    const value = field orelse return .{ .peer = .missing };
    assert(value.len <= constants.http_request_size_max);
    if (value.len == 0) return .{ .peer = .empty };
    // The parser trims the value, so a space or tab in it separates two values; an
    // untrimmed value from another caller is a list too, never an address.
    if (isList(value)) return .{ .peer = .list };
    const address = parse(value) catch return .{ .peer = .invalid };
    // No address is longer than its widest text, and an IPv4 one has no colon.
    assert(value.len <= address_text_max);
    assert(address != .ip4 or std.mem.findScalar(u8, value, ':') == null);
    return .{ .address = address };
}

/// Exactly one IPv4 or IPv6 literal, as the file comment describes; any other text is
/// `error.AddressInvalid`.
pub fn parse(text: []const u8) ParseError!Address {
    assert(text.len <= constants.http_request_size_max);
    if (text.len == 0 or text.len > address_text_max) return error.AddressInvalid;
    const result: Address = if (std.mem.findScalar(u8, text, ':') == null)
        .{ .ip4 = try parseIp4(text) }
    else
        .{ .ip6 = try parseIp6(text) };
    // Dotted IPv4 takes 7 to 15 bytes; IPv6 at least "::".
    assert(result != .ip4 or (text.len >= 7 and text.len <= 15));
    assert(result != .ip6 or text.len >= 2);
    return result;
}

/// Whether `value` holds more than one value: a comma, a space or a tab anywhere in it.
fn isList(value: []const u8) bool {
    assert(value.len > 0);
    assert(value.len <= constants.http_request_size_max);
    for (value) |byte| {
        if (byte == ',' or byte == ' ' or byte == '\t') return true;
    }
    return false;
}

/// Four dotted decimal parts of 0 to 255, with no leading zeros.
fn parseIp4(text: []const u8) ParseError![4]u8 {
    assert(text.len > 0 and text.len <= address_text_max);
    var bytes: [4]u8 = @splat(0);
    var part: u32 = 0;
    var digits: u32 = 0;
    var value: u32 = 0;
    for (text) |byte| {
        if (byte == '.') {
            if (digits == 0 or part == 3) return error.AddressInvalid;
            bytes[part] = @intCast(value);
            part += 1;
            digits = 0;
            value = 0;
            continue;
        }
        if (byte < '0' or byte > '9') return error.AddressInvalid;
        // A part starting with 0 is that 0 alone. A fourth digit after any other start
        // takes the part past 255, refused below.
        if (digits == 1 and value == 0) return error.AddressInvalid;
        value = value * 10 + (byte - '0');
        digits += 1;
        if (value > 255) return error.AddressInvalid;
    }
    if (part != 3 or digits == 0) return error.AddressInvalid;
    bytes[3] = @intCast(value);
    // Four parts of one to three digits, with three dots between them.
    assert(text.len >= 7 and text.len <= 15);
    return bytes;
}

/// One to four hex digits, in either case.
fn parseGroup(text: []const u8) ParseError!u16 {
    assert(text.len <= address_text_max);
    if (text.len == 0 or text.len > 4) return error.AddressInvalid;
    var value: u16 = 0;
    for (text) |byte| {
        const digit: u16 = switch (byte) {
            '0'...'9' => byte - '0',
            'a'...'f' => byte - 'a' + 10,
            'A'...'F' => byte - 'A' + 10,
            else => return error.AddressInvalid,
        };
        value = value * 16 + digit;
    }
    // Each digit takes four bits, so fewer than four leave the top bits clear.
    assert(text.len == 4 or value < (@as(u32, 1) << @intCast(4 * text.len)));
    return value;
}

/// The groups read so far, before the "::" (`head`) and after it (`tail`).
const Groups = struct {
    head: [8]u16 = @splat(0),
    head_len: u32 = 0,
    tail: [8]u16 = @splat(0),
    tail_len: u32 = 0,
    compressed: bool = false,

    fn len(groups: *const Groups) u32 {
        assert(groups.head_len <= 8 and groups.tail_len <= 8);
        assert(groups.compressed or groups.tail_len == 0);
        return groups.head_len + groups.tail_len;
    }

    /// Adds one group, refusing a ninth, or an eighth beside a "::", which stands for at
    /// least one group of zeros.
    fn push(groups: *Groups, value: u16) ParseError!void {
        const before = groups.len();
        assert(before <= 8);
        const room: u32 = if (groups.compressed) 7 else 8;
        if (before >= room) return error.AddressInvalid;
        if (groups.compressed) {
            groups.tail[groups.tail_len] = value;
            groups.tail_len += 1;
        } else {
            groups.head[groups.head_len] = value;
            groups.head_len += 1;
        }
        assert(groups.len() == before + 1);
    }

    /// The address: the head, then zeros in place of the "::", then the tail. Without a
    /// "::" there must be eight groups, and beside one at most seven: a "::" after eight
    /// groups adds none, so `push` never saw it.
    fn bytes(groups: *const Groups) ParseError![16]u8 {
        assert(groups.len() <= 8);
        const want_max: u32 = if (groups.compressed) 7 else 8;
        if (groups.len() > want_max) return error.AddressInvalid;
        if (!groups.compressed and groups.len() != 8) return error.AddressInvalid;
        var words: [8]u16 = @splat(0);
        @memcpy(words[0..groups.head_len], groups.head[0..groups.head_len]);
        @memcpy(words[8 - groups.tail_len ..], groups.tail[0..groups.tail_len]);
        var result: [16]u8 = undefined;
        for (words, 0..) |word, index| std.mem.writeInt(u16, result[index * 2 ..][0..2], word, .big);
        // The head starts the address and the tail ends it.
        assert(groups.head_len == 0 or std.mem.readInt(u16, result[0..2], .big) == groups.head[0]);
        assert(groups.tail_len == 0 or std.mem.readInt(u16, result[14..16], .big) == groups.tail[groups.tail_len - 1]);
        return result;
    }
};

/// IPv6 text, as the file comment describes. Each pass of the loop adds one group (an
/// IPv4 tail adds two) or refuses, and at most eight fit, so a ninth pass is the most
/// there can be, and its group is refused.
fn parseIp6(text: []const u8) ParseError![16]u8 {
    assert(text.len > 0 and text.len <= address_text_max);
    assert(std.mem.findScalar(u8, text, ':') != null);
    var groups: Groups = .{};
    var at: u32 = 0;
    if (std.mem.startsWith(u8, text, "::")) {
        groups.compressed = true;
        at = 2;
    } else if (text[0] == ':') return error.AddressInvalid;
    var passes: u32 = 0;
    while (at < text.len) : (passes += 1) {
        assert(passes <= 8 and groups.len() == passes);
        const end: u32 = @intCast(std.mem.findScalarPos(u8, text, at, ':') orelse text.len);
        const group = text[at..end];
        if (std.mem.findScalar(u8, group, '.') != null) {
            // An IPv4 tail ends the text and takes the last two groups.
            if (end != text.len) return error.AddressInvalid;
            const ip4 = try parseIp4(group);
            try groups.push(std.mem.readInt(u16, ip4[0..2], .big));
            try groups.push(std.mem.readInt(u16, ip4[2..4], .big));
            break;
        }
        try groups.push(try parseGroup(group));
        if (end == text.len) break;
        // After a group, one colon and then another group, or "::" once.
        if (end + 1 == text.len) return error.AddressInvalid;
        if (text[end + 1] == ':') {
            if (groups.compressed) return error.AddressInvalid;
            groups.compressed = true;
            at = end + 2;
        } else {
            at = end + 1;
        }
    }
    return groups.bytes();
}

/// Paces the log lines about requests answered as the peer's own: the first is logged at
/// once, and later ones are summed into at most one line per
/// `constants.client_ip_fallback_log_interval_ns`, naming the count and the latest reason,
/// so a misconfigured proxy, or a flood of odd requests, can't flood the log.
pub const FallbackLog = struct {
    /// Fallbacks counted, how many of them the lines logged so far covered, and the lines.
    fallbacks: u64 = 0,
    logged: u64 = 0,
    lines: u64 = 0,
    /// The clock reading the latest line was logged at, or null before the first.
    logged_at: ?io.Instant = null,

    /// What a line says: the fallbacks since the last line, and the latest one's reason.
    pub const Line = struct {
        since: u64,
        latest: Fallback,
    };

    /// Counts one fallback at `reading` and returns the line to log when one is due.
    pub fn record(log: *FallbackLog, reading: io.Instant, reason: Fallback) ?Line {
        assert(log.lines <= log.logged and log.logged <= log.fallbacks);
        assert((log.logged_at == null) == (log.lines == 0));
        log.fallbacks += 1;
        if (log.logged_at) |at| {
            // Readings come from one monotonic clock.
            assert(at <= reading);
            if (reading - at < constants.client_ip_fallback_log_interval_ns) return null;
        }
        const line: Line = .{ .since = log.fallbacks - log.logged, .latest = reason };
        log.logged = log.fallbacks;
        log.logged_at = reading;
        log.lines += 1;
        // Each line covers at least the fallback that made it due.
        assert(line.since > 0 and log.lines <= log.logged);
        return line;
    }
};

const testing = std.testing;

fn expectIp4(text: []const u8, want: [4]u8) !void {
    const address = try parse(text);
    try testing.expectEqualSlices(u8, &want, &address.ip4);
}

fn expectIp6(text: []const u8, want: [16]u8) !void {
    const address = try parse(text);
    try testing.expectEqualSlices(u8, &want, &address.ip6);
}

test "client_ip: IPv4 in dotted decimal, at each part's bounds" {
    try expectIp4("192.0.2.7", .{ 192, 0, 2, 7 });
    try expectIp4("0.0.0.0", .{ 0, 0, 0, 0 });
    try expectIp4("255.255.255.255", .{ 255, 255, 255, 255 });
    try expectIp4("10.200.30.4", .{ 10, 200, 30, 4 });
    const refused = [_][]const u8{
        "256.0.0.1",  "1.2.3.256", "1.2.3",      "1.2.3.4.5",  "01.2.3.4",
        "1.2.3.04",   "1.2.3.00",  "1..3.4",     ".1.2.3",     "1.2.3.",
        "1.2.3.4a",   "1.2.3.-4",  "+1.2.3.4",   "1000.2.3.4", "0x1.2.3.4",
        "1.2.3.4/24", "1",         "4294967295", "1.2.3. 4",   "1.2.3.4\x00",
    };
    for (refused) |text| try testing.expectError(error.AddressInvalid, parse(text));
}

test "client_ip: IPv6 text forms, compressed or not, with an IPv4 tail" {
    try expectIp6("2001:db8::7", .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7 });
    try expectIp6("::", @splat(0));
    try expectIp6("::1", .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 });
    try expectIp6("1::", .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    try expectIp6("1:2:3:4:5:6:7:8", .{ 0, 1, 0, 2, 0, 3, 0, 4, 0, 5, 0, 6, 0, 7, 0, 8 });
    try expectIp6("FFFF:ffff:0:00:000:0000:aBcD:1", .{
        0xff, 0xff, 0xff, 0xff, 0, 0, 0, 0, 0, 0, 0, 0, 0xab, 0xcd, 0, 1,
    });
    // "::" for a single group of zeros, at the start, middle and end.
    try expectIp6("::2:3:4:5:6:7:8", .{ 0, 0, 0, 2, 0, 3, 0, 4, 0, 5, 0, 6, 0, 7, 0, 8 });
    try expectIp6("1:2:3::5:6:7:8", .{ 0, 1, 0, 2, 0, 3, 0, 0, 0, 5, 0, 6, 0, 7, 0, 8 });
    try expectIp6("1:2:3:4:5:6:7::", .{ 0, 1, 0, 2, 0, 3, 0, 4, 0, 5, 0, 6, 0, 7, 0, 0 });
    try expectIp6("::1.2.3.4", .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4 });
    try expectIp6("::ffff:192.0.2.7", .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 192, 0, 2, 7 });
    try expectIp6("1:2:3:4:5:6:1.2.3.4", .{ 0, 1, 0, 2, 0, 3, 0, 4, 0, 5, 0, 6, 1, 2, 3, 4 });
    try expectIp6("ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255", @splat(0xff));
    comptime assert("ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255".len == address_text_max);
}

test "client_ip: IPv6 text that is not one address is refused" {
    const refused = [_][]const u8{
        ":",                 ":::",               "1:2",                   "1:2:3:4:5:6:7",
        "1:2:3:4:5:6:7:8:9", "1::2::3",           "::1::",                 ":1:2:3:4:5:6:7:8",
        "1:2:3:4:5:6:7:8:",  "1:2:3:4:5:6:7:8::", "::1:2:3:4:5:6:7:8",     "1:2:3::4:5:6:7:8",
        "12345::",           "g::1",              "fe80::1%eth0",          "[::1]",
        "[::1]:443",         "::1.2.3",           "::1.2.3.4.5",           "::01.2.3.4",
        "1.2.3.4::",         "::1.2.3.4:5",       "1:2:3:4:5:6:7:1.2.3.4", "::ffff:256.1.1.1",
        "1:::2",             "::-1",              "1: 2::",                "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.2550",
    };
    for (refused) |text| try testing.expectError(error.AddressInvalid, parse(text));
}

test "client_ip: text past the longest address is refused" {
    // 46 bytes that would be a valid address but for one leading zero too many.
    const long = "0ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255";
    comptime assert(long.len == address_text_max + 1);
    try testing.expectError(error.AddressInvalid, parse(long));
    try testing.expectError(error.AddressInvalid, parse("1.2.3.4" ++ "0000000000" ++ "0000000000" ++ "0000000000" ++ "0000000000"));
    try testing.expectError(error.AddressInvalid, parse(""));
}

test "client_ip: a field gives its address; a missing, empty, listed or odd one falls back to the peer" {
    try testing.expectEqualDeep(Client{ .address = .{ .ip4 = .{ 192, 0, 2, 7 } } }, fromField("192.0.2.7"));
    try testing.expectEqualDeep(Client{ .address = .{ .ip6 = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } } }, fromField("2001:db8::"));
    try testing.expectEqualDeep(Client{ .peer = .missing }, fromField(null));
    try testing.expectEqualDeep(Client{ .peer = .empty }, fromField(""));
    const lists = [_][]const u8{ "1.1.1.1, 2.2.2.2", "1.1.1.1,2.2.2.2", "1.1.1.1 2.2.2.2", "1.1.1.1\t2.2.2.2", "::1,", ",1.1.1.1" };
    for (lists) |text| try testing.expectEqualDeep(Client{ .peer = .list }, fromField(text));
    const odd = [_][]const u8{ "unknown", "localhost", "1.1.1", "::1%lo", "[::1]", "1.2.3.4:80", "_" };
    for (odd) |text| try testing.expectEqualDeep(Client{ .peer = .invalid }, fromField(text));
}

test "client_ip: a request's X-Real-IP is read, and X-Forwarded-For and CF-Connecting-IP never are" {
    const cases = [_]struct { text: []const u8, want: Client }{
        .{ .text = "GET / HTTP/1.1\r\nHost: a\r\nx-real-ip: \t 198.51.100.2 \r\n\r\n", .want = .{ .address = .{ .ip4 = .{ 198, 51, 100, 2 } } } },
        .{ .text = "GET / HTTP/1.1\r\nHost: a\r\nX-Forwarded-For: 203.0.113.5\r\nCF-Connecting-IP: 203.0.113.6\r\n\r\n", .want = .{ .peer = .missing } },
        .{ .text = "GET / HTTP/1.1\r\nHost: a\r\nCF-Connecting-IP: 203.0.113.6\r\nX-Real-IP:\r\n\r\n", .want = .{ .peer = .empty } },
        .{ .text = "GET / HTTP/1.1\r\nHost: a\r\nX-Real-IP: 192.0.2.1, 203.0.113.6\r\n\r\n", .want = .{ .peer = .list } },
        .{ .text = "GET / HTTP/1.1\r\nHost: a\r\nX-Real-IP-Chain: 192.0.2.1\r\n\r\n", .want = .{ .peer = .missing } },
    };
    for (cases) |case| {
        var scan: http_request.HeadScan = .{};
        const request = try http_request.parse(case.text, &scan);
        try testing.expectEqualDeep(case.want, fromRequest(&request));
    }
}

test "client_ip: fallback lines come at the first, then at most one per interval, summing the rest" {
    const interval = constants.client_ip_fallback_log_interval_ns;
    var log: FallbackLog = .{};
    try testing.expectEqualDeep(FallbackLog.Line{ .since = 1, .latest = .missing }, log.record(1_000, .missing).?);
    // Within the interval: counted, not logged.
    try testing.expectEqual(null, log.record(1_000, .list));
    try testing.expectEqual(null, log.record(1_000 + interval - 1, .invalid));
    // At the interval: one line for the three since the last, naming the latest reason.
    try testing.expectEqualDeep(FallbackLog.Line{ .since = 3, .latest = .empty }, log.record(1_000 + interval, .empty).?);
    // After a quiet spell, the next one is logged at once.
    try testing.expectEqualDeep(FallbackLog.Line{ .since = 1, .latest = .invalid }, log.record(1_000 + 5 * interval, .invalid).?);
    try testing.expectEqual(@as(u64, 5), log.fallbacks);
    try testing.expectEqual(log.fallbacks, log.logged);
    try testing.expectEqual(@as(u64, 3), log.lines);
}
