//! Cloudflare's published address ranges, as data for nginx and firewalld (roadmap core 49).
//!
//! Job: turn Cloudflare's two published lists (https://www.cloudflare.com/ips-v4 and
//! https://www.cloudflare.com/ips-v6, one range per line) into every file the deployment
//! reads them from, so nginx's real-IP rules, its peer check and firewalld's ipsets come
//! from one list and can't disagree (docs/architecture.md, Cloudflare):
//!   - real-ip.conf: a `set_real_ip_from <range>;` line per range, IPv4 then IPv6;
//!   - ranges.geo: a `<range> 1;` line per range, in the same order;
//!   - cloudflare-ipv4.xml and cloudflare-ipv6.xml: firewalld ipsets of type hash:net, one
//!     per address family, since an ipset holds a single family.
//!
//! A list is refused whole, never trimmed, so a bad download can't shrink or widen what
//! the files allow. Each line must be exactly one range: an address as client_ip.parse
//! takes it (dotted IPv4 without leading zeros, or IPv6 in RFC 4291's text forms), a "/",
//! and a prefix length in decimal without leading zeros, with no address bits set past the
//! prefix. A list holds only its own family, never two ranges that overlap (the same
//! network twice, or one inside another, which firewalld's hash:net ipsets refuse), nothing
//! wider than `prefix_ip4_min` or `prefix_ip6_min`, and nothing overlapping a
//! special-purpose block (`reserved_ip4` and `reserved_ip6`: private, loopback, link-local,
//! multicast, IPv4-mapped and translated space), so neither a default route nor any other
//! catch-all can open the web port to most of the internet. A list cut short at a line's end
//! still parses, so a download is used only when its transfer reports success. Lines end in "\n"; the last
//! may end without one. A blank line, a carriage return, a space or a comment is refused.
//!
//! Inputs: each list's text, as read from its file.
//! Outputs: a `List` per family, then the files' bytes, written into buffers the caller
//! owns. Nothing is allocated.
//! Limits: `list_size_max` bytes and `ranges_max` ranges a list; `range_text_max` bytes a
//! line; `output_size_max` bytes for each file written.

const std = @import("std");
const assert = std.debug.assert;
const client_ip = @import("../live/client_ip.zig");

/// The most ranges one family's list may hold. Cloudflare publishes 15 IPv4 and 7 IPv6
/// ranges; four times as many leaves room for growth, and more than that is not a list
/// Cloudflare would publish.
pub const ranges_max: u32 = 64;

/// The longest line: the longest address, a "/" and a three-digit prefix.
pub const range_text_max: u32 = client_ip.address_text_max + 4;

/// The largest list: `ranges_max` lines at their longest, each with its newline.
pub const list_size_max: u32 = ranges_max * (range_text_max + 1);

/// The widest IPv4 range accepted, a /12: Cloudflare's widest is a /13.
pub const prefix_ip4_min: u8 = 12;

/// The widest IPv6 range accepted, a /24: Cloudflare's widest is a /29.
pub const prefix_ip6_min: u8 = 24;

/// Room for the largest file: the header and both lists at `ranges_max` of their longest
/// lines, each with at most 20 bytes of framing (the ipsets' "  <entry>" and "</entry>",
/// 17 bytes) and its newline.
pub const output_size_max: u32 = 1024 + 2 * ranges_max * (range_text_max + 20);

pub const Family = enum(u8) { ip4, ip6 };

/// One range: its text as the list gave it, which the files repeat, and what it means.
pub const Range = struct {
    text: []const u8,
    /// The network address, in network byte order: the first 4 bytes for IPv4.
    address: [16]u8,
    prefix: u8,
};

/// One family's ranges, in the order the list gave them.
pub const List = struct {
    family: Family,
    ranges: [ranges_max]Range = undefined,
    len: u32 = 0,

    pub fn slice(list: *const List) []const Range {
        assert(list.len <= ranges_max);
        assert(list.len == 0 or list.ranges[0].text.len > 0);
        return list.ranges[0..list.len];
    }
};

pub const ParseError = error{
    /// No ranges at all.
    ListEmpty,
    /// More than `ranges_max` ranges, or more than `list_size_max` bytes.
    ListTooLong,
    /// A blank line before the end.
    LineEmpty,
    /// A line longer than `range_text_max`.
    LineTooLong,
    /// No "/", or the address part isn't one address.
    RangeInvalid,
    /// An IPv6 range in the IPv4 list, or the other way round.
    FamilyWrong,
    /// The prefix isn't a decimal length of at most 32 (IPv4) or 128 (IPv6).
    PrefixInvalid,
    /// The prefix is shorter than `prefix_ip4_min` or `prefix_ip6_min`.
    PrefixTooWide,
    /// An address bit past the prefix is set: not the start of its network.
    HostBitsSet,
    /// The same network twice, or one inside another.
    RangeOverlap,
    /// Overlaps a special-purpose block that no Cloudflare range can be in.
    RangeReserved,
};

/// Where a list was refused: the line, counting from 1, or 0 for the list as a whole.
pub const Report = struct {
    line: u32 = 0,
};

/// Parses the list `text` of `family` into `list`, all or nothing: on an error `list` is
/// left empty and `report` names the line.
pub fn parseList(text: []const u8, family: Family, list: *List, report: *Report) ParseError!void {
    assert(list.len == 0 and list.family == family);
    assert(report.line == 0);
    errdefer list.len = 0;
    if (text.len > list_size_max) return error.ListTooLong;
    // Every line but the last ends in "\n", so there are at most `ranges_max + 1` passes
    // before the count check refuses: one more than the most a list may hold.
    var at: u32 = 0;
    var line: u32 = 0;
    while (at < text.len) : (line += 1) {
        assert(line <= ranges_max);
        report.line = line + 1;
        if (line == ranges_max) return error.ListTooLong;
        const end: u32 = @intCast(std.mem.findScalarPos(u8, text, at, '\n') orelse text.len);
        list.ranges[line] = try parseRange(text[at..end], family);
        if (overlapsAny(list.ranges[0..line], &list.ranges[line])) return error.RangeOverlap;
        list.len = line + 1;
        at = end + 1;
    }
    if (list.len == 0) {
        report.line = 0;
        return error.ListEmpty;
    }
    report.line = 0;
    assert(list.len >= 1 and list.len <= ranges_max);
    assert(list.ranges[list.len - 1].text.len > 0);
}

/// Whether `range` overlaps any of `ranges`, all of one family.
fn overlapsAny(ranges: []const Range, range: *const Range) bool {
    assert(ranges.len <= ranges_max);
    assert(range.prefix > 0);
    for (ranges) |other| {
        if (overlaps(&other, range)) return true;
    }
    return false;
}

/// Whether two networks of one family share an address: they agree on the bits of the
/// shorter prefix, since each holds every address that starts with its own bits.
fn overlaps(a: *const Range, b: *const Range) bool {
    assert(a.prefix > 0 and b.prefix > 0);
    assert(a.prefix <= 128 and b.prefix <= 128);
    const shorter: u8 = @min(a.prefix, b.prefix);
    const whole: u32 = shorter / 8;
    const rest: u3 = @intCast(shorter % 8);
    if (!std.mem.eql(u8, a.address[0..whole], b.address[0..whole])) return false;
    if (rest == 0) return true;
    const network_mask: u8 = ~(@as(u8, 0xff) >> rest);
    return (a.address[whole] & network_mask) == (b.address[whole] & network_mask);
}

/// Special-purpose blocks no Cloudflare range can overlap (RFC 6890's registries), so a
/// list naming them is not Cloudflare's. The documentation ranges (RFC 5737, RFC 3849)
/// are left out: CI's lists use them. A test checks each block's address against its text.
const reserved_ip4 = [_]Range{
    block4("0.0.0.0/8", .{ 0, 0, 0, 0 }, 8),
    block4("10.0.0.0/8", .{ 10, 0, 0, 0 }, 8),
    block4("100.64.0.0/10", .{ 100, 64, 0, 0 }, 10),
    block4("127.0.0.0/8", .{ 127, 0, 0, 0 }, 8),
    block4("169.254.0.0/16", .{ 169, 254, 0, 0 }, 16),
    block4("172.16.0.0/12", .{ 172, 16, 0, 0 }, 12),
    block4("192.168.0.0/16", .{ 192, 168, 0, 0 }, 16),
    block4("198.18.0.0/15", .{ 198, 18, 0, 0 }, 15),
    block4("224.0.0.0/4", .{ 224, 0, 0, 0 }, 4),
    block4("240.0.0.0/4", .{ 240, 0, 0, 0 }, 4),
};
const reserved_ip6 = [_]Range{
    // IPv4-mapped and -compatible addresses, loopback and the unspecified address.
    block6("::/8", .{ 0x00, 0x00 }, 8),
    // NAT64 and Teredo, which reach the IPv4 internet; 6to4, which any IPv4 host can use.
    block6("64:ff9b::/96", .{ 0x00, 0x64, 0xff, 0x9b }, 96),
    block6("2001::/32", .{ 0x20, 0x01 }, 32),
    block6("2002::/16", .{ 0x20, 0x02 }, 16),
    // Unique local, link-local and multicast.
    block6("fc00::/7", .{ 0xfc, 0x00 }, 7),
    block6("fe80::/10", .{ 0xfe, 0x80 }, 10),
    block6("ff00::/8", .{ 0xff, 0x00 }, 8),
};

fn block4(comptime text: []const u8, comptime bytes: [4]u8, comptime prefix: u8) Range {
    var address: [16]u8 = @splat(0);
    @memcpy(address[0..4], &bytes);
    return .{ .text = text, .address = address, .prefix = prefix };
}

/// An IPv6 block from the bytes its text names, the rest zero.
fn block6(comptime text: []const u8, comptime head: anytype, comptime prefix: u8) Range {
    var address: [16]u8 = @splat(0);
    const bytes: [head.len]u8 = head;
    @memcpy(address[0..bytes.len], &bytes);
    return .{ .text = text, .address = address, .prefix = prefix };
}

/// Whether `range` overlaps a special-purpose block of its family.
fn reserved(range: *const Range, family: Family) bool {
    assert(range.prefix > 0);
    assert(family == .ip6 or range.prefix <= 32);
    const blocks: []const Range = if (family == .ip4) &reserved_ip4 else &reserved_ip6;
    for (blocks) |*block| {
        if (overlaps(block, range)) return true;
    }
    return false;
}

/// One line of a list: "<address>/<prefix>" of `family`, as the file comment describes.
pub fn parseRange(text: []const u8, family: Family) ParseError!Range {
    assert(text.len <= list_size_max);
    assert(std.mem.findScalar(u8, text, '\n') == null);
    if (text.len == 0) return error.LineEmpty;
    if (text.len > range_text_max) return error.LineTooLong;
    const slash = std.mem.findScalar(u8, text, '/') orelse return error.RangeInvalid;
    const parsed = client_ip.parse(text[0..slash]) catch return error.RangeInvalid;
    var range: Range = .{ .text = text, .address = @splat(0), .prefix = 0 };
    const bits: u8 = switch (parsed) {
        .ip4 => |bytes| blk: {
            if (family != .ip4) return error.FamilyWrong;
            @memcpy(range.address[0..4], &bytes);
            break :blk 32;
        },
        .ip6 => |bytes| blk: {
            if (family != .ip6) return error.FamilyWrong;
            range.address = bytes;
            break :blk 128;
        },
    };
    range.prefix = try parsePrefix(text[slash + 1 ..], bits);
    const widest: u8 = if (family == .ip4) prefix_ip4_min else prefix_ip6_min;
    if (range.prefix < widest) return error.PrefixTooWide;
    if (!hostBitsClear(range.address[0 .. bits / 8], range.prefix)) return error.HostBitsSet;
    if (reserved(&range, family)) return error.RangeReserved;
    assert(range.prefix >= widest and range.prefix <= bits);
    // An IPv4 range leaves the rest of the address clear, so it compares as itself alone.
    assert(family == .ip6 or std.mem.allEqual(u8, range.address[4..], 0));
    return range;
}

/// A prefix length: one to three decimal digits, no leading zero, at most `bits`.
fn parsePrefix(text: []const u8, bits: u8) ParseError!u8 {
    assert(bits == 32 or bits == 128);
    assert(text.len < range_text_max);
    if (text.len == 0 or text.len > 3) return error.PrefixInvalid;
    if (text[0] == '0' and text.len > 1) return error.PrefixInvalid;
    var value: u32 = 0;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return error.PrefixInvalid;
        value = value * 10 + (byte - '0');
    }
    // Three digits make at most 999.
    assert(value <= 999);
    if (value > bits) return error.PrefixInvalid;
    return @intCast(value);
}

/// Whether every bit of `address` past the first `prefix` bits is clear.
fn hostBitsClear(address: []const u8, prefix: u8) bool {
    assert(address.len == 4 or address.len == 16);
    assert(prefix <= address.len * 8);
    const whole: u32 = prefix / 8;
    const rest: u3 = @intCast(prefix % 8);
    var start = whole;
    if (rest != 0) {
        // The low bits of the byte the prefix ends inside.
        const host_mask: u8 = @as(u8, 0xff) >> rest;
        if (address[whole] & host_mask != 0) return false;
        start += 1;
    }
    for (address[start..]) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

pub const RenderError = error{OutputTooLarge};

/// Bytes appended into a buffer the caller owns, refusing to run past its end.
const Output = struct {
    buffer: []u8,
    len: u32 = 0,

    fn append(output: *Output, bytes: []const u8) RenderError!void {
        assert(output.len <= output.buffer.len);
        assert(output.buffer.len <= output_size_max);
        if (bytes.len > output.buffer.len - output.len) return error.OutputTooLarge;
        @memcpy(output.buffer[output.len..][0..bytes.len], bytes);
        output.len += @intCast(bytes.len);
    }

    /// `before`, each range's text, and `after`, for every range of `list`.
    fn lines(output: *Output, list: *const List, before: []const u8, after: []const u8) RenderError!void {
        assert(list.len >= 1 and list.len <= ranges_max);
        assert(after.len > 0 and after[after.len - 1] == '\n');
        for (list.slice()) |range| {
            try output.append(before);
            try output.append(range.text);
            try output.append(after);
        }
    }

    fn written(output: *const Output) []const u8 {
        assert(output.len <= output.buffer.len);
        assert(output.len > 0);
        return output.buffer[0..output.len];
    }
};

/// The first line of each nginx file.
const nginx_header = "# Generated by coalition-connection-ranges from Cloudflare's published ranges." ++
    " Don't edit: the next refresh replaces it.\n";

/// nginx's real-IP rules: a `set_real_ip_from` line per range, IPv4 then IPv6.
pub fn renderRealIp(ip4: *const List, ip6: *const List, buffer: []u8) RenderError![]const u8 {
    assert(ip4.family == .ip4 and ip6.family == .ip6);
    assert(ip4.len >= 1 and ip6.len >= 1);
    var output: Output = .{ .buffer = buffer };
    try output.append(nginx_header);
    try output.lines(ip4, "set_real_ip_from ", ";\n");
    try output.lines(ip6, "set_real_ip_from ", ";\n");
    return output.written();
}

/// nginx's peer check: a `<range> 1;` line per range, in the same order as the real-IP
/// rules, for the `geo` map whose default is 0.
pub fn renderGeo(ip4: *const List, ip6: *const List, buffer: []u8) RenderError![]const u8 {
    assert(ip4.family == .ip4 and ip6.family == .ip6);
    assert(ip4.len >= 1 and ip6.len >= 1);
    var output: Output = .{ .buffer = buffer };
    try output.append(nginx_header);
    try output.lines(ip4, "", " 1;\n");
    try output.lines(ip6, "", " 1;\n");
    return output.written();
}

/// The ipset names firewalld knows the lists by, which are also their files' names.
pub fn ipsetName(family: Family) []const u8 {
    const name = switch (family) {
        .ip4 => "cloudflare-ipv4",
        .ip6 => "cloudflare-ipv6",
    };
    // ipset's limit on a set's name, and the family's digit last.
    assert(name.len <= 31);
    assert(name[name.len - 1] == @as(u8, if (family == .ip4) '4' else '6'));
    return name;
}

/// A firewalld ipset of type hash:net holding `list`'s ranges. The ranges are checked
/// text (digits, hex letters, ":", "." and "/"), so none needs escaping.
pub fn renderIpset(list: *const List, buffer: []u8) RenderError![]const u8 {
    assert(list.len >= 1 and list.len <= ranges_max);
    assert(buffer.len > 0);
    const family: []const u8, const description: []const u8 = switch (list.family) {
        .ip4 => .{ "inet", "Cloudflare's published IPv4 ranges" },
        .ip6 => .{ "inet6", "Cloudflare's published IPv6 ranges" },
    };
    var output: Output = .{ .buffer = buffer };
    try output.append("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<ipset type=\"hash:net\">\n  <short>");
    try output.append(ipsetName(list.family));
    try output.append("</short>\n  <description>");
    try output.append(description);
    try output.append(", generated by coalition-connection-ranges. Don't edit: the next refresh replaces it.</description>\n");
    try output.append("  <option name=\"family\" value=\"");
    try output.append(family);
    try output.append("\"/>\n");
    try output.lines(list, "  <entry>", "</entry>\n");
    try output.append("</ipset>\n");
    return output.written();
}

const testing = std.testing;

fn expectRange(text: []const u8, family: Family, prefix: u8) !void {
    const range = try parseRange(text, family);
    try testing.expectEqual(prefix, range.prefix);
    try testing.expectEqualStrings(text, range.text);
}

test "cloudflare_ranges: parseRange takes Cloudflare's own ranges" {
    try expectRange("173.245.48.0/20", .ip4, 20);
    try expectRange("104.16.0.0/13", .ip4, 13);
    try expectRange("131.0.72.0/22", .ip4, 22);
    try expectRange("2400:cb00::/32", .ip6, 32);
    try expectRange("2c0f:f248::/32", .ip6, 32);
    try expectRange("2a06:98c0::/29", .ip6, 29);
    // A single host, and the widest each family allows.
    try expectRange("192.0.2.1/32", .ip4, 32);
    try expectRange("2001:db8::1/128", .ip6, 128);
    try expectRange("16.0.0.0/12", .ip4, 12);
    try expectRange("2400::/24", .ip6, 24);
    // Beside a reserved block, not in it.
    try expectRange("11.0.0.0/16", .ip4, 16);
    try expectRange("2001:1::/32", .ip6, 32);
    const range = try parseRange("198.51.100.0/24", .ip4);
    try testing.expectEqualSlices(u8, &.{ 198, 51, 100, 0 }, range.address[0..4]);
    try testing.expectEqualSlices(u8, &@as([12]u8, @splat(0)), range.address[4..]);
}

test "cloudflare_ranges: parseRange refuses each malformed range with its own error" {
    const cases = [_]struct { text: []const u8, family: Family, err: ParseError }{
        .{ .text = "", .family = .ip4, .err = error.LineEmpty },
        .{ .text = "173.245.48.0", .family = .ip4, .err = error.RangeInvalid },
        .{ .text = "173.245.048.0/20", .family = .ip4, .err = error.RangeInvalid },
        .{ .text = " 173.245.48.0/20", .family = .ip4, .err = error.RangeInvalid },
        .{ .text = "173.245.48.0/20\r", .family = .ip4, .err = error.PrefixInvalid },
        .{ .text = "173.245.48.0/20 ", .family = .ip4, .err = error.PrefixInvalid },
        .{ .text = "173.245.48.0/", .family = .ip4, .err = error.PrefixInvalid },
        .{ .text = "173.245.48.0/020", .family = .ip4, .err = error.PrefixInvalid },
        .{ .text = "173.245.48.0/2a", .family = .ip4, .err = error.PrefixInvalid },
        .{ .text = "173.245.48.0/1000", .family = .ip4, .err = error.PrefixInvalid },
        .{ .text = "192.0.2.0/33", .family = .ip4, .err = error.PrefixInvalid },
        .{ .text = "2001:db8::/129", .family = .ip6, .err = error.PrefixInvalid },
        .{ .text = "192.0.2.0/24/24", .family = .ip4, .err = error.PrefixInvalid },
        .{ .text = "2001:db8::/32", .family = .ip4, .err = error.FamilyWrong },
        .{ .text = "192.0.2.0/24", .family = .ip6, .err = error.FamilyWrong },
        .{ .text = "0.0.0.0/0", .family = .ip4, .err = error.PrefixTooWide },
        .{ .text = "0.0.0.0/7", .family = .ip4, .err = error.PrefixTooWide },
        .{ .text = "::/0", .family = .ip6, .err = error.PrefixTooWide },
        .{ .text = "2000::/15", .family = .ip6, .err = error.PrefixTooWide },
        .{ .text = "16.0.0.0/11", .family = .ip4, .err = error.PrefixTooWide },
        .{ .text = "2400::/23", .family = .ip6, .err = error.PrefixTooWide },
        .{ .text = "10.1.0.0/16", .family = .ip4, .err = error.RangeReserved },
        .{ .text = "172.31.255.0/24", .family = .ip4, .err = error.RangeReserved },
        .{ .text = "239.0.0.0/24", .family = .ip4, .err = error.RangeReserved },
        .{ .text = "::ffff:0.0.0.0/96", .family = .ip6, .err = error.RangeReserved },
        .{ .text = "64:ff9b::/96", .family = .ip6, .err = error.RangeReserved },
        .{ .text = "2001::/32", .family = .ip6, .err = error.RangeReserved },
        .{ .text = "2002:c000:200::/40", .family = .ip6, .err = error.RangeReserved },
        .{ .text = "fd00::/32", .family = .ip6, .err = error.RangeReserved },
        .{ .text = "192.0.2.1/24", .family = .ip4, .err = error.HostBitsSet },
        .{ .text = "104.17.0.0/13", .family = .ip4, .err = error.HostBitsSet },
        .{ .text = "2001:db8::1/127", .family = .ip6, .err = error.HostBitsSet },
        .{ .text = "2a06:98c4::/29", .family = .ip6, .err = error.HostBitsSet },
        .{ .text = "2001:db8::%eth0/32", .family = .ip6, .err = error.RangeInvalid },
        .{ .text = "[2001:db8::]/32", .family = .ip6, .err = error.RangeInvalid },
        .{ .text = "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255/128x", .family = .ip6, .err = error.LineTooLong },
    };
    for (cases) |case| {
        try testing.expectError(case.err, parseRange(case.text, case.family));
    }
}

test "cloudflare_ranges: hostBitsClear checks the bits past the prefix, not before it" {
    try testing.expect(hostBitsClear(&.{ 104, 16, 0, 0 }, 13));
    try testing.expect(hostBitsClear(&.{ 104, 23, 0, 0 }, 16));
    // 104.24.0.0 has bit 13 set: inside a /14, outside a /13.
    try testing.expect(hostBitsClear(&.{ 104, 24, 0, 0 }, 14));
    try testing.expect(!hostBitsClear(&.{ 104, 24, 0, 0 }, 12));
    // The lowest bit of the byte the prefix ends in, and the last byte of all.
    try testing.expect(!hostBitsClear(&.{ 192, 0, 2, 1 }, 31));
    try testing.expect(hostBitsClear(&.{ 192, 0, 2, 1 }, 32));
    try testing.expect(hostBitsClear(&.{ 255, 255, 255, 255 }, 32));
    try testing.expect(hostBitsClear(&.{ 0, 0, 0, 0 }, 0));
    try testing.expect(!hostBitsClear(&.{ 0, 0, 0, 1 }, 0));
    var address: [16]u8 = @splat(0);
    address[15] = 1;
    try testing.expect(!hostBitsClear(&address, 120));
    try testing.expect(hostBitsClear(&address, 128));
}

const sample_ip4 = "173.245.48.0/20\n103.21.244.0/22\n104.16.0.0/13";
const sample_ip6 = "2400:cb00::/32\n2a06:98c0::/29\n";

test "cloudflare_ranges: parseList keeps the list's order, with or without a final newline" {
    var ip4: List = .{ .family = .ip4 };
    var report: Report = .{};
    try parseList(sample_ip4, .ip4, &ip4, &report);
    try testing.expectEqual(@as(u32, 3), ip4.len);
    try testing.expectEqualStrings("173.245.48.0/20", ip4.slice()[0].text);
    try testing.expectEqualStrings("104.16.0.0/13", ip4.slice()[2].text);
    try testing.expectEqual(@as(u32, 0), report.line);
    var ip6: List = .{ .family = .ip6 };
    try parseList(sample_ip6, .ip6, &ip6, &report);
    try testing.expectEqual(@as(u32, 2), ip6.len);
    try testing.expectEqualStrings("2a06:98c0::/29", ip6.slice()[1].text);
}

fn expectListError(text: []const u8, family: Family, err: ParseError, line: u32) !void {
    var list: List = .{ .family = family };
    var report: Report = .{};
    try testing.expectError(err, parseList(text, family, &list, &report));
    try testing.expectEqual(line, report.line);
    // All or nothing: a refused list holds no ranges.
    try testing.expectEqual(@as(u32, 0), list.len);
}

test "cloudflare_ranges: parseList refuses the whole list and names the line" {
    try expectListError("", .ip4, error.ListEmpty, 0);
    try expectListError("\n", .ip4, error.LineEmpty, 1);
    try expectListError("192.0.2.0/24\n\n", .ip4, error.LineEmpty, 2);
    try expectListError("192.0.2.0/24\n\n198.51.100.0/24", .ip4, error.LineEmpty, 2);
    try expectListError("192.0.2.0/24\r\n198.51.100.0/24", .ip4, error.PrefixInvalid, 1);
    try expectListError("192.0.2.0/24\n198.51.100.0/24\n192.0.2.0/24\n", .ip4, error.RangeOverlap, 3);
    // The same network written two ways is still the same network.
    try expectListError("2001:db8::/32\n2001:0db8::/32", .ip6, error.RangeOverlap, 2);
    // One network inside another, whichever comes first.
    try expectListError("192.0.2.0/24\n192.0.2.128/25", .ip4, error.RangeOverlap, 2);
    try expectListError("192.0.2.128/25\n192.0.2.0/24", .ip4, error.RangeOverlap, 2);
    try expectListError("2a06:98c0::/29\n2a06:98c7:ff00::/40", .ip6, error.RangeOverlap, 2);
    try expectListError("2001:db8::/32\n192.0.2.0/24", .ip6, error.FamilyWrong, 2);
    try expectListError("<html>", .ip4, error.RangeInvalid, 1);
    // Neighbours that share every bit but the last of the shorter prefix don't overlap.
    var list: List = .{ .family = .ip4 };
    var report: Report = .{};
    try parseList("192.0.2.0/25\n192.0.2.128/25\n104.16.0.0/13\n104.24.0.0/14", .ip4, &list, &report);
    try testing.expectEqual(@as(u32, 4), list.len);
}

/// `count` distinct IPv4 ranges, one a line, each ending in a newline: 60.<n>.0.0/16.
fn ip4Lines(buffer: []u8, count: u32) ![]const u8 {
    assert(count <= 256);
    assert(buffer.len >= count * "60.255.0.0/16\n".len);
    var len: usize = 0;
    for (0..count) |index| {
        const line = try std.fmt.bufPrint(buffer[len..], "60.{d}.0.0/16\n", .{index});
        len += line.len;
    }
    return buffer[0..len];
}

test "cloudflare_ranges: parseList takes ranges_max ranges and refuses one more" {
    var buffer: [list_size_max]u8 = undefined;
    var list: List = .{ .family = .ip4 };
    var report: Report = .{};
    try parseList(try ip4Lines(&buffer, ranges_max), .ip4, &list, &report);
    try testing.expectEqual(ranges_max, list.len);
    try expectListError(try ip4Lines(&buffer, ranges_max + 1), .ip4, error.ListTooLong, ranges_max + 1);
    // More bytes than any list may hold, whatever they are.
    const long: [list_size_max + 1]u8 = @splat('1');
    try expectListError(&long, .ip4, error.ListTooLong, 0);
    // A line one byte past the longest.
    const line: [range_text_max + 1]u8 = @splat('1');
    try expectListError(&line, .ip4, error.LineTooLong, 1);
}

test "cloudflare_ranges: the files hold every range once, in the list's order" {
    var ip4: List = .{ .family = .ip4 };
    var ip6: List = .{ .family = .ip6 };
    var report: Report = .{};
    try parseList(sample_ip4, .ip4, &ip4, &report);
    try parseList(sample_ip6, .ip6, &ip6, &report);
    var buffer: [output_size_max]u8 = undefined;
    try testing.expectEqualStrings(nginx_header ++
        "set_real_ip_from 173.245.48.0/20;\nset_real_ip_from 103.21.244.0/22;\n" ++
        "set_real_ip_from 104.16.0.0/13;\nset_real_ip_from 2400:cb00::/32;\n" ++
        "set_real_ip_from 2a06:98c0::/29;\n", try renderRealIp(&ip4, &ip6, &buffer));
    try testing.expectEqualStrings(nginx_header ++
        "173.245.48.0/20 1;\n103.21.244.0/22 1;\n104.16.0.0/13 1;\n" ++
        "2400:cb00::/32 1;\n2a06:98c0::/29 1;\n", try renderGeo(&ip4, &ip6, &buffer));
    try testing.expectEqualStrings(
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<ipset type="hash:net">
        \\  <short>cloudflare-ipv6</short>
        \\  <description>Cloudflare's published IPv6 ranges, generated by coalition-connection-ranges. Don't edit: the next refresh replaces it.</description>
        \\  <option name="family" value="inet6"/>
        \\  <entry>2400:cb00::/32</entry>
        \\  <entry>2a06:98c0::/29</entry>
        \\</ipset>
        \\
    , try renderIpset(&ip6, &buffer));
    const xml4 = try renderIpset(&ip4, &buffer);
    try testing.expect(std.mem.find(u8, xml4, "<short>cloudflare-ipv4</short>") != null);
    try testing.expect(std.mem.find(u8, xml4, "<option name=\"family\" value=\"inet\"/>") != null);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, xml4, "<entry>"));
}

test "cloudflare_ranges: output_size_max holds every file at the largest lists, and one byte less doesn't" {
    // ranges_max ranges of each family, each of the longest text its family can have.
    var ip4: List = .{ .family = .ip4, .len = ranges_max };
    var ip6: List = .{ .family = .ip6, .len = ranges_max };
    const long6 = "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255/128";
    comptime assert(long6.len == range_text_max);
    for (&ip4.ranges, &ip6.ranges) |*range4, *range6| {
        range4.* = .{ .text = "255.255.255.255/32", .address = @splat(0), .prefix = 32 };
        range6.* = .{ .text = long6, .address = @splat(0), .prefix = 128 };
    }
    var buffer: [output_size_max]u8 = undefined;
    const real_ip = try renderRealIp(&ip4, &ip6, &buffer);
    const geo_len = (try renderGeo(&ip4, &ip6, &buffer)).len;
    const ipset_len = (try renderIpset(&ip6, &buffer)).len;
    try testing.expect(real_ip.len <= output_size_max);
    try testing.expect(geo_len < real_ip.len and ipset_len <= output_size_max);
    // A buffer one byte short of each file refuses it rather than cut it short.
    try testing.expectError(error.OutputTooLarge, renderRealIp(&ip4, &ip6, buffer[0 .. real_ip.len - 1]));
    try testing.expectError(error.OutputTooLarge, renderGeo(&ip4, &ip6, buffer[0 .. geo_len - 1]));
    try testing.expectError(error.OutputTooLarge, renderIpset(&ip6, buffer[0 .. ipset_len - 1]));
}

test "cloudflare_ranges: each reserved block's address and prefix are what its text says" {
    for ([_][]const Range{ &reserved_ip4, &reserved_ip6 }, [_]u8{ 4, 16 }) |blocks, len| {
        for (blocks) |block| {
            const slash = std.mem.findScalar(u8, block.text, '/').?;
            const parsed = try client_ip.parse(block.text[0..slash]);
            const bytes: []const u8 = switch (parsed) {
                .ip4 => |*four| four,
                .ip6 => |*sixteen| sixteen,
            };
            try testing.expectEqual(@as(usize, len), bytes.len);
            try testing.expectEqualSlices(u8, bytes, block.address[0..len]);
            try testing.expectEqual(block.prefix, try parsePrefix(block.text[slash + 1 ..], len * 8));
            try testing.expect(hostBitsClear(block.address[0..len], block.prefix));
        }
    }
}

test "cloudflare_ranges: overlaps compares the bits of the shorter prefix only" {
    const a = try parseRange("104.16.0.0/13", .ip4);
    const inside = try parseRange("104.23.255.0/24", .ip4);
    const next = try parseRange("104.24.0.0/14", .ip4);
    try testing.expect(overlaps(&a, &inside) and overlaps(&inside, &a));
    try testing.expect(!overlaps(&a, &next) and !overlaps(&next, &a));
    try testing.expect(overlaps(&a, &a));
}
