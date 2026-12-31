//! Email topics and their unsubscribe links (roadmap core 66, choices).
//!
//! Job:
//!   Name the topics a message may carry (`Topic`), and write and check the link that turns
//!   one off without a login: /unsubscribe with the user, the topic, the key's ID and an
//!   HMAC-SHA256 over the three in a fixed layout (`mac_input_length` bytes: the user as
//!   eight bytes big-endian, the topic's number, the key's ID), under a key made from that
//!   token key (src/tokens/keys.zig) with HKDF-SHA256 and a fixed label, so the link key is
//!   never the key that seals tokens. Nothing is stored for a link: all of it is in the URL,
//!   because mail apps post to it with a body of their own (RFC 8058). A link under any key
//!   still in the file checks out; once its key is gone, it never does.
//!
//! Inputs:
//!   The keys; a user and a topic to write a link for; a query string from a request, which
//!   is outside data, parsed strictly.
//!
//! Outputs:
//!   The link's URL in the caller's buffer; a parsed `Link`; whether a link checks out,
//!   compared in constant time. No log line names a user or a MAC.
//!
//! Limits: `url_size_max`, `query_size_max`.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const keys_file = @import("../tokens/keys.zig");

const Keys = keys_file.Keys;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;

/// What a message is about, for the pilot's choices: stored as its number in the queue row
/// (0 for none) and named by its word in a link.
pub const Topic = enum(u8) {
    /// Messages from the coalition's leadership.
    leadership = 1,
    /// Alerts.
    alerts = 2,

    /// A topic's number read back from a row: null for any this build doesn't know.
    pub fn fromInt(value: i16) ?Topic {
        if (value < 1 or value > std.math.maxInt(u8)) return null;
        const byte: u8 = @intCast(value);
        const topic = std.enums.fromInt(Topic, byte) orelse return null;
        assert(value >= @backingInt(Topic.leadership) and value <= @backingInt(Topic.alerts));
        return topic;
    }

    /// The topic named by its word in a link.
    pub fn fromWord(word: []const u8) ?Topic {
        assert(word.len <= query_size_max);
        for (std.enums.values(Topic)) |topic| {
            if (std.mem.eql(u8, word, @tagName(topic))) return topic;
        }
        return null;
    }
};

/// The path a link opens and posts to.
pub const path = "/unsubscribe";

/// The label the link key is made under: a fixed string of this app's own.
const hkdf_label = "coalition-connection unsubscribe link v1";

/// The MAC's input: user (8), topic (1), key ID (1).
pub const mac_input_length: u32 = 10;
pub const mac_length: u32 = Hmac.mac_length;
const mac_hex_length: u32 = 2 * mac_length;

/// The longest topic's name.
const topic_size_max: u32 = longest: {
    var most: u32 = 0;
    for (std.enums.values(Topic)) |topic| most = @max(most, @tagName(topic).len);
    break :longest most;
};
/// The longest query a link carries: the longest user ID, topic word and key ID.
pub const query_size_max: u32 = "u=".len + 19 + "&t=".len + topic_size_max + "&k=".len + 3 + "&m=".len + mac_hex_length;
/// The longest URL: the site's origin at its longest, the path, "?" and the query.
pub const url_size_max: u32 = constants.sso_callback_url_size_max + path.len + 1 + query_size_max;

comptime {
    assert(mac_length == 32);
    for (std.enums.values(Topic)) |topic| assert(@tagName(topic).len <= "leadership".len);
}

/// One link's parts, as parsed: not yet checked.
pub const Link = struct {
    user: u64,
    topic: Topic,
    key_id: u8,
    mac: [mac_length]u8,
};

/// The link key made from the token key `key`.
fn linkKey(key: *const [keys_file.key_length]u8) [Hmac.key_length]u8 {
    assert(!std.mem.allEqual(u8, key, 0));
    const prk = Hkdf.extract("", key);
    var out: [Hmac.key_length]u8 = undefined;
    Hkdf.expand(&out, hkdf_label, prk);
    // The link key is never the token key itself.
    assert(!std.mem.eql(u8, &out, key));
    return out;
}

/// The MAC over `user`, `topic` and `key_id` under the token key `key`.
fn macOf(key: *const [keys_file.key_length]u8, user: u64, topic: Topic, key_id: u8) [mac_length]u8 {
    assert(user > 0 and user <= std.math.maxInt(i64));
    var input: [mac_input_length]u8 = undefined;
    std.mem.writeInt(u64, input[0..8], user, .big);
    input[8] = @backingInt(topic);
    input[9] = key_id;
    var link_key = linkKey(key);
    defer std.crypto.secureZero(u8, &link_key);
    var mac: [mac_length]u8 = undefined;
    Hmac.create(&mac, &input, &link_key);
    assert(!std.mem.allEqual(u8, &mac, 0));
    return mac;
}

/// Writes the link for `user` and `topic` under the current key, for the site at `origin`
/// ("https://host"), into `out`; returns it.
pub fn writeUrl(out: *[url_size_max]u8, keys: *const Keys, origin: []const u8, user: u64, topic: Topic) []const u8 {
    assert(std.mem.startsWith(u8, origin, "https://"));
    assert(origin.len <= constants.sso_callback_url_size_max);
    const key_id = keys.current();
    const link: Link = .{ .user = user, .topic = topic, .key_id = key_id, .mac = macOf(keys.find(key_id).?, user, topic, key_id) };
    var query: [query_size_max]u8 = undefined;
    comptime assert(constants.sso_callback_url_size_max + path.len + 1 + query_size_max <= url_size_max);
    const written = std.fmt.bufPrint(out, "{s}" ++ path ++ "?{s}", .{ origin, writeQuery(&query, &link) }) catch unreachable;
    assert(verify(keys, &link));
    return written;
}

/// The words before the link at the end of a message with a topic, and after it.
const footer_head = "\n\n-- \nTo stop these emails, open this link: ";
const footer_tail = "\nYour other email choices are on your account page.\n";
/// The longest footer.
pub const footer_size_max: u32 = footer_head.len + url_size_max + footer_tail.len;

/// Writes `text` with the link for `user` and `topic` at its end into `out`, for a
/// message with a topic: every one carries its link in its text, so it works even when
/// the sending service drops the List-Unsubscribe header. Returns it, or null when it
/// wouldn't fit.
pub fn withLink(out: []u8, text: []const u8, keys: *const Keys, origin: []const u8, user: u64, topic: Topic) ?[]const u8 {
    assert(text.len > 0);
    assert(out.len >= footer_size_max);
    var url_buffer: [url_size_max]u8 = undefined;
    const url = writeUrl(&url_buffer, keys, origin, user, topic);
    const written = std.fmt.bufPrint(out, "{s}" ++ footer_head ++ "{s}" ++ footer_tail, .{ text, url }) catch return null;
    assert(std.mem.endsWith(u8, written, footer_tail));
    return written;
}

/// Writes `link`'s query, as `parse` reads it, into `out`; returns it.
pub fn writeQuery(out: *[query_size_max]u8, link: *const Link) []const u8 {
    assert(link.user > 0 and link.user <= std.math.maxInt(i64));
    const hex = std.fmt.bytesToHex(link.mac, .lower);
    // The user as an int8 above zero, the longest topic, the key and the MAC.
    comptime assert(fits.longest("u={d}&t=&k={d}&m={s}", struct { u63, u8, @TypeOf(hex) }) + topic_size_max <= query_size_max);
    const written = std.fmt.bufPrint(out, "u={d}&t={s}&k={d}&m={s}", .{
        @as(u63, @intCast(link.user)), @tagName(link.topic), link.key_id, &hex,
    }) catch unreachable;
    // What is written reads back as the same link.
    assert(std.meta.eql(parse(written).?, link.*));
    return written;
}

/// The parts of a link's query, which must be exactly u, t, k and m in that order, each a
/// plain value: a decimal with no leading zero, a topic's word, and 64 lowercase hex
/// digits. Null for anything else.
pub fn parse(query: []const u8) ?Link {
    if (query.len == 0 or query.len > query_size_max) return null;
    var rest = query;
    const user_text = field(&rest, "u=", '&') orelse return null;
    const topic_text = field(&rest, "t=", '&') orelse return null;
    const key_text = field(&rest, "k=", '&') orelse return null;
    if (!std.mem.startsWith(u8, rest, "m=")) return null;
    const mac_text = rest[2..];
    const user = decimal(user_text, std.math.maxInt(i64)) orelse return null;
    if (user == 0) return null;
    const key_id = decimal(key_text, std.math.maxInt(u8)) orelse return null;
    const topic = Topic.fromWord(topic_text) orelse return null;
    if (mac_text.len != mac_hex_length) return null;
    var link: Link = .{ .user = user, .topic = topic, .key_id = @intCast(key_id), .mac = undefined };
    for (&link.mac, 0..) |*byte, index| {
        const high = hexDigit(mac_text[2 * index]) orelse return null;
        const low = hexDigit(mac_text[2 * index + 1]) orelse return null;
        byte.* = (high << 4) | low;
    }
    assert(std.mem.eql(u8, @tagName(link.topic), topic_text));
    return link;
}

/// Whether `link` checks out under its key, which must still be in the file. The MAC is
/// compared in constant time.
pub fn verify(keys: *const Keys, link: *const Link) bool {
    assert(link.user > 0 and link.user <= std.math.maxInt(i64));
    assert(keys.count >= 1);
    const key = keys.find(link.key_id) orelse return false;
    var expected = macOf(key, link.user, link.topic, link.key_id);
    defer std.crypto.secureZero(u8, &expected);
    return std.crypto.timing_safe.eql([mac_length]u8, expected, link.mac);
}

/// Takes "name=value" up to `end` off the front of `rest`; null when it isn't there.
fn field(rest: *[]const u8, comptime name: []const u8, end: u8) ?[]const u8 {
    assert(name.len == 2 and name[1] == '=');
    assert(rest.len <= query_size_max);
    if (!std.mem.startsWith(u8, rest.*, name)) return null;
    const after = rest.*[name.len..];
    const stop = std.mem.findScalar(u8, after, end) orelse return null;
    rest.* = after[stop + 1 ..];
    return after[0..stop];
}

/// A decimal of at most `max`, with no sign and no leading zero; null otherwise.
fn decimal(text: []const u8, max: u64) ?u64 {
    assert(max > 0);
    assert(max <= std.math.maxInt(i64));
    if (text.len == 0 or text.len > 19) return null;
    if (text.len > 1 and text[0] == '0') return null;
    var value: u64 = 0;
    for (text) |char| {
        if (char < '0' or char > '9') return null;
        value = value * 10 + (char - '0');
    }
    if (value > max) return null;
    return value;
}

fn hexDigit(char: u8) ?u8 {
    const digit: u8 = switch (char) {
        '0'...'9' => char - '0',
        'a'...'f' => char - 'a' + 10,
        else => return null,
    };
    assert(digit < 16);
    assert(std.fmt.digitToChar(digit, .lower) == char);
    return digit;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// Keys with `ids` in the file, the first current.
fn testKeys(comptime ids: []const u8, out: *Keys) !void {
    var file: [keys_file.record_size * ids.len]u8 = undefined;
    inline for (ids, 0..) |id, index| {
        const one = keys_file.testFile(1, id);
        @memcpy(file[index * keys_file.record_size ..][0..keys_file.record_size], &one);
    }
    try Keys.parse(&file, out);
}

fn queryOf(url: []const u8) []const u8 {
    const at = std.mem.findScalar(u8, url, '?').?;
    return url[at + 1 ..];
}

test "unsubscribe: a link written checks out, and names its user, topic and key" {
    var keys: Keys = undefined;
    try testKeys(&.{ 2, 1 }, &keys);
    var out: [url_size_max]u8 = undefined;
    const url = writeUrl(&out, &keys, "https://auth.example.com", 42, .alerts);
    try testing.expect(std.mem.startsWith(u8, url, "https://auth.example.com/unsubscribe?u=42&t=alerts&k=2&m="));
    const link = parse(queryOf(url)).?;
    var again: [query_size_max]u8 = undefined;
    try testing.expectEqualStrings(queryOf(url), writeQuery(&again, &link));
    try testing.expectEqual(@as(u64, 42), link.user);
    try testing.expectEqual(Topic.alerts, link.topic);
    try testing.expectEqual(@as(u8, 2), link.key_id);
    try testing.expect(verify(&keys, &link));
}

test "unsubscribe: a changed user, topic, key ID or MAC is refused" {
    var keys: Keys = undefined;
    try testKeys(&.{ 2, 1 }, &keys);
    var out: [url_size_max]u8 = undefined;
    const good = parse(queryOf(writeUrl(&out, &keys, "https://a.example", 42, .leadership))).?;
    var changed = good;
    changed.user = 43;
    try testing.expect(!verify(&keys, &changed));
    changed = good;
    changed.topic = .alerts;
    try testing.expect(!verify(&keys, &changed));
    // Key 1 is in the file too, but the MAC was made under key 2.
    changed = good;
    changed.key_id = 1;
    try testing.expect(!verify(&keys, &changed));
    changed = good;
    changed.mac[31] ^= 1;
    try testing.expect(!verify(&keys, &changed));
    try testing.expect(verify(&keys, &good));
}

test "unsubscribe: a link under the previous key works while that key is in the file" {
    var old: Keys = undefined;
    try testKeys(&.{1}, &old);
    var out: [url_size_max]u8 = undefined;
    const link = parse(queryOf(writeUrl(&out, &old, "https://a.example", 7, .alerts))).?;
    var rotated: Keys = undefined;
    try testKeys(&.{ 2, 1 }, &rotated);
    try testing.expect(verify(&rotated, &link));
    var retired: Keys = undefined;
    try testKeys(&.{2}, &retired);
    try testing.expect(!verify(&retired, &link));
}

test "unsubscribe: the link key is made from the token key, never the key itself" {
    var keys: Keys = undefined;
    try testKeys(&.{1}, &keys);
    const key = keys.find(1).?;
    var plain: [mac_length]u8 = undefined;
    var input: [mac_input_length]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 9, 1, 1 };
    Hmac.create(&plain, &input, key);
    try testing.expect(!std.mem.eql(u8, &plain, &macOf(key, 9, .leadership, 1)));
    input[9] = 2;
    try testing.expect(!std.mem.eql(u8, &macOf(key, 9, .leadership, 1), &macOf(key, 9, .leadership, 2)));
}

test "unsubscribe: queries out of order, with extra fields or odd numbers, don't parse" {
    const mac = "m=" ++ "abababababababababababababababababababababababababababababababab";
    try testing.expect(parse("u=1&t=alerts&k=0&" ++ mac) != null);
    const bad = [_][]const u8{
        "",
        "t=alerts&u=1&k=0&" ++ mac,
        "u=01&t=alerts&k=0&" ++ mac,
        "u=0&t=alerts&k=0&" ++ mac,
        "u=-1&t=alerts&k=0&" ++ mac,
        "u=1&t=Alerts&k=0&" ++ mac,
        "u=1&t=alerts&k=256&" ++ mac,
        "u=9223372036854775808&t=alerts&k=0&" ++ mac,
        "u=1&t=alerts&k=0&" ++ mac ++ "&x=1",
        "u=1&t=alerts&k=0&m=" ++ "ABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABAB",
        "u=1&t=alerts&k=0&m=" ++ "ababababababababababababababababababababababababababababababab",
        "u=1&t=alerts&k=0",
    };
    for (bad) |query| try testing.expect(parse(query) == null);
}

test "unsubscribe: a message's text ends with its link, or doesn't fit" {
    var keys: Keys = undefined;
    try testKeys(&.{1}, &keys);
    var out: [256 + footer_size_max]u8 = undefined;
    const text = withLink(&out, "Fleet at 19:00.", &keys, "https://a.example", 5, .alerts).?;
    try testing.expect(std.mem.startsWith(u8, text, "Fleet at 19:00.\n\n-- \nTo stop these emails, open this link: https://a.example/unsubscribe?u=5&t=alerts&k=1&m="));
    const start = std.mem.find(u8, text, "?").? + 1;
    const end = start + std.mem.findScalar(u8, text[start..], '\n').?;
    try testing.expect(verify(&keys, &parse(text[start..end]).?));
    var tight: [footer_size_max]u8 = undefined;
    const long: [footer_size_max]u8 = @splat('x');
    try testing.expectEqual(@as(?[]const u8, null), withLink(&tight, &long, &keys, "https://a.example", 5, .alerts));
}

test "unsubscribe: topics read back from a row" {
    try testing.expectEqual(@as(?Topic, .leadership), Topic.fromInt(1));
    try testing.expectEqual(@as(?Topic, .alerts), Topic.fromInt(2));
    try testing.expectEqual(@as(?Topic, null), Topic.fromInt(0));
    try testing.expectEqual(@as(?Topic, null), Topic.fromInt(3));
    try testing.expectEqual(@as(?Topic, null), Topic.fromInt(-1));
}

test "unsubscribe: the longest user and topic fit the query" {
    var keys: Keys = undefined;
    try testKeys(&.{ 2, 1 }, &keys);
    var out: [url_size_max]u8 = undefined;
    var longest: Topic = .leadership;
    for (std.enums.values(Topic)) |topic| {
        if (@tagName(topic).len > @tagName(longest).len) longest = topic;
    }
    const origin = "https://" ++ @as([constants.sso_callback_url_size_max - "https://".len]u8, @splat('a'));
    const url = writeUrl(&out, &keys, origin, std.math.maxInt(i64), longest);
    try testing.expectEqual(@as(usize, url_size_max - (3 - 1)), url.len);
    try testing.expectEqual(@as(u64, std.math.maxInt(i64)), parse(queryOf(url)).?.user);
}
