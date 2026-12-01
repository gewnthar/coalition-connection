//! Fuzz target for the client address parser (`cc.live.client_ip`).
//!
//! Each iteration builds one text and checks the parser against the standard library's
//! address parsers (`std.Io.net.Ip4Address.parse` for text with no colon, and
//! `Ip6Address.parse` for text with one), which must agree on whether the text is an
//! address and, when it is, on every byte. The texts come four ways:
//!
//!   - an IPv4 address the generator made, written as nginx writes one;
//!   - an IPv6 address the generator made, written in any form RFC 4291 allows: groups
//!     padded with leading zeros or not, either case, a "::" over a run of zero groups or
//!     not, and an IPv4 tail or not. The parser must give exactly the bytes made;
//!   - either of those, mutated: a byte changed, put in or taken out, or a run repeated;
//!   - bytes drawn from the address alphabet, plus a few others, at random.
//!
//! The standard library keeps its own checks, so where it differs from RFC 4291 this
//! target finds it as a mismatch, and the difference is then settled by reading the RFC.
//! One is known and allowed for in `stdParse`: the standard library takes a "::" beside
//! eight written groups, standing for none, where the RFC has it stand for at least one.
//! A scope ("%eth0") is refused by both: this parser never takes one, and the standard
//! library's pure parser can't resolve one. Texts are at most `text_max` bytes, past the
//! longest address, so text too long to be an address is tried too.
//!
//! Each text is then also used as an X-Real-IP value, missing, empty, alone, or in a list
//! with another address, and checked through `fromField` and, inside a whole request with
//! the spaces and tabs nginx may put around it and decoy X-Forwarded-For and
//! CF-Connecting-IP fields, through `fromRequest`. Both must give the address or the
//! fallback reason a model judges from the value the parser hands over.
//!
//! The run fails with `error.LimitMissed` unless it reached IPv4 and IPv6 addresses, a
//! compressed and an uncompressed IPv6, an IPv4 tail, mutated texts both accepted and
//! refused, and random texts refused. Every loop is bounded; a failing seed replays
//! exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const client_ip = cc.live.client_ip;
const net = std.Io.net;

pub const Error = error{ Mismatch, LimitMissed };

/// The longest text tried: past the longest address, so the length bound is reached, and
/// well under 255 bytes, past which the standard library's IPv6 parser counts in a u8.
const text_max: u32 = client_ip.address_text_max + 16;
const alphabet = "0123456789abcdefABCDEF:.:.:";
const others = "%[]/ ,-+gx\x00";

const Counts = struct {
    iterations: u32 = 0,
    ip4: u32 = 0,
    ip6_compressed: u32 = 0,
    ip6_full: u32 = 0,
    ip6_tail: u32 = 0,
    mutated_accepted: u32 = 0,
    mutated_refused: u32 = 0,
    random_refused: u32 = 0,
    too_long: u32 = 0,
    /// Requests the HTTP parser accepted, by what their X-Real-IP named.
    field_fallbacks: [4]u32 = @splat(0),
    field_address: u32 = 0,
    field_request_refused: u32 = 0,
};

const Text = struct {
    bytes: [text_max]u8 = undefined,
    len: u32 = 0,

    fn slice(text: *const Text) []const u8 {
        assert(text.len <= text_max);
        return text.bytes[0..text.len];
    }

    fn append(text: *Text, piece: []const u8) void {
        assert(text.len + piece.len <= text_max);
        const before = text.len;
        @memcpy(text.bytes[text.len..][0..piece.len], piece);
        text.len += @intCast(piece.len);
        assert(text.len == before + piece.len);
    }
};

/// What the standard library makes of `text`, as an address or null.
fn stdParse(text: []const u8) ?client_ip.Address {
    assert(text.len <= text_max);
    comptime assert(text_max < 255);
    if (std.mem.findScalar(u8, text, ':') == null) {
        const ip4 = net.Ip4Address.parse(text, 0) catch return null;
        return .{ .ip4 = ip4.bytes };
    }
    const ip6 = net.Ip6Address.parse(text, 0) catch return null;
    // The standard library lets "::" stand for no groups at all beside eight written ones
    // ("1:2:3:4::5:6:7:8"), where RFC 4291, section 2.2, has it stand for one or more.
    if (std.mem.find(u8, text, "::") != null and writtenGroups(text) == 8) return null;
    return .{ .ip6 = ip6.bytes };
}

/// The groups `text` writes out: its pieces between colons, an IPv4 tail counting two.
fn writtenGroups(text: []const u8) u32 {
    assert(text.len <= text_max);
    var count: u32 = 0;
    var pieces = std.mem.splitScalar(u8, text, ':');
    var seen: u32 = 0;
    while (pieces.next()) |piece| : (seen += 1) {
        // One piece more than the colons, at most.
        assert(seen <= text.len);
        if (piece.len == 0) continue;
        count += if (std.mem.findScalar(u8, piece, '.') == null) 1 else 2;
    }
    assert(count <= text.len + 1);
    return count;
}

fn same(a: ?client_ip.Address, b: ?client_ip.Address) bool {
    if (a == null or b == null) return a == null and b == null;
    const result = switch (a.?) {
        .ip4 => |bytes| b.? == .ip4 and std.mem.eql(u8, &bytes, &b.?.ip4),
        .ip6 => |bytes| b.? == .ip6 and std.mem.eql(u8, &bytes, &b.?.ip6),
    };
    // Sameness goes both ways.
    assert(result == std.meta.eql(b.?, a.?));
    assert(!result or std.meta.activeTag(a.?) == std.meta.activeTag(b.?));
    return result;
}

fn writeIp4(text: *Text, bytes: [4]u8) void {
    assert(text.len + 15 <= text_max);
    const before = text.len;
    for (bytes, 0..) |byte, index| {
        var digits: [3]u8 = undefined;
        const written = std.fmt.printInt(&digits, byte, 10, .lower, .{});
        text.append(digits[0..written]);
        if (index < 3) text.append(".");
    }
    assert(text.len - before >= 7 and text.len - before <= 15);
}

/// An IPv6 group: `value` in hex, padded to a width from its own up to four, in either case.
fn writeGroup(random: std.Random, text: *Text, value: u16) void {
    assert(text.len + 4 <= text_max);
    var digits: [4]u8 = undefined;
    const case: std.fmt.Case = if (random.boolean()) .lower else .upper;
    const written = std.fmt.printInt(&digits, value, 16, case, .{});
    assert(written >= 1 and written <= 4);
    const shortest: u32 = @intCast(written);
    const width = random.intRangeAtMost(u32, shortest, 4);
    var pad: u32 = 0;
    while (pad < width - shortest) : (pad += 1) {
        assert(pad < 3);
        text.append("0");
    }
    text.append(digits[0..written]);
}

/// A random IPv6 address in a random text form, written into `text`; returns its bytes.
fn generateIp6(random: std.Random, text: *Text, counts: *Counts) [16]u8 {
    assert(text.len == 0);
    var words: [8]u16 = undefined;
    for (&words) |*word| word.* = if (random.uintLessThan(u8, 3) == 0) 0 else random.int(u16);
    const tail = random.uintLessThan(u8, 4) == 0;
    // Groups written as hex: all eight, or six before an IPv4 tail.
    const hex_groups: u32 = if (tail) 6 else 8;
    // A run of zeros to compress, of one or more groups inside the hex ones, or none.
    var run_start: u32 = hex_groups;
    var run_len: u32 = 0;
    if (random.boolean()) {
        run_start = random.uintLessThan(u32, hex_groups);
        run_len = random.intRangeAtMost(u32, 1, hex_groups - run_start);
        // "::" standing for every group but an IPv4 tail is still one run.
        @memset(words[run_start..][0..run_len], 0);
    }
    var index: u32 = 0;
    while (index < hex_groups) : (index += 1) {
        if (index == run_start) {
            text.append("::");
            index += run_len - 1;
            continue;
        }
        if (index > 0 and index != run_start + run_len) text.append(":");
        writeGroup(random, text, words[index]);
    }
    var bytes: [16]u8 = undefined;
    for (words, 0..) |word, at| std.mem.writeInt(u16, bytes[at * 2 ..][0..2], word, .big);
    if (tail) {
        // A "::" just before the tail already ends in a colon.
        if (run_len == 0 or run_start + run_len != hex_groups) text.append(":");
        writeIp4(text, bytes[12..16].*);
        counts.ip6_tail += 1;
    }
    if (run_len > 0) counts.ip6_compressed += 1 else counts.ip6_full += 1;
    assert(text.len <= client_ip.address_text_max);
    return bytes;
}

/// Changes `text` once: a byte changed, put in or taken out, or a run of it repeated.
fn mutate(random: std.Random, text: *Text) void {
    assert(text.len > 0 and text.len <= client_ip.address_text_max);
    const before = text.len;
    const at = random.uintLessThan(u32, text.len);
    const pool = if (random.uintLessThan(u8, 8) == 0) others else alphabet;
    switch (random.uintLessThan(u8, 4)) {
        0 => text.bytes[at] = pool[random.uintLessThan(u32, @intCast(pool.len))],
        1 => {
            @memmove(text.bytes[at + 1 .. text.len + 1], text.bytes[at..text.len]);
            text.bytes[at] = pool[random.uintLessThan(u32, @intCast(pool.len))];
            text.len += 1;
        },
        2 => {
            @memmove(text.bytes[at .. text.len - 1], text.bytes[at + 1 .. text.len]);
            text.len -= 1;
        },
        else => {
            const repeat = @min(text.len - at, text_max - text.len, 6);
            @memmove(text.bytes[at + repeat .. text.len + repeat], text.bytes[at..text.len]);
            text.len += repeat;
        },
    }
    assert(text.len + 1 >= before and text.len <= text_max);
}

fn generateRandom(random: std.Random, text: *Text) void {
    assert(text.len == 0);
    text.len = random.intRangeAtMost(u32, 1, text_max);
    for (text.bytes[0..text.len]) |*byte| {
        const pool = if (random.uintLessThan(u8, 16) == 0) others else alphabet;
        byte.* = pool[random.uintLessThan(u32, @intCast(pool.len))];
    }
    assert(text.len > 0 and text.len <= text_max);
}

/// Builds one text, checks the parser against the standard library on it, and against the
/// bytes made when the generator made an address.
fn step(random: std.Random, counts: *Counts) Error!void {
    assert(counts.iterations < cc.constants.fuzz_iterations_max);
    const checked_before = counts.mutated_accepted + counts.mutated_refused + counts.random_refused;
    var text: Text = .{};
    var made: ?client_ip.Address = null;
    const kind = random.uintLessThan(u8, 4);
    if (kind == 3) {
        generateRandom(random, &text);
    } else if (random.boolean()) {
        const bytes: [4]u8 = @bitCast(random.int(u32));
        writeIp4(&text, bytes);
        made = .{ .ip4 = bytes };
    } else {
        made = .{ .ip6 = generateIp6(random, &text, counts) };
    }
    const mutated = kind == 2;
    if (mutated) mutate(random, &text);
    const got: ?client_ip.Address = client_ip.parse(text.slice()) catch null;
    const want = stdParse(text.slice());
    if (!same(got, want) or (!mutated and made != null and !same(got, made))) {
        std.debug.print("fuzz client_ip: \"{s}\" gave {any}, the standard library {any}, made {any}\n", .{ text.slice(), got, want, made });
        return error.Mismatch;
    }
    if (text.len > client_ip.address_text_max) counts.too_long += 1;
    if (got != null and got.? == .ip4 and !mutated) counts.ip4 += 1;
    if (mutated) {
        if (got == null) counts.mutated_refused += 1 else counts.mutated_accepted += 1;
    }
    if (kind == 3 and got == null) counts.random_refused += 1;
    try checkField(random, text.slice(), counts);
    // A mutated or random text is counted at most once.
    const checked = counts.mutated_accepted + counts.mutated_refused + counts.random_refused;
    assert(checked <= checked_before + 1);
}

/// What a value of X-Real-IP names, judged in the order the module's comment gives:
/// missing, empty, a list, then one address or not.
fn modelClient(value: ?[]const u8) client_ip.Client {
    const text = value orelse return .{ .peer = .missing };
    if (text.len == 0) return .{ .peer = .empty };
    if (std.mem.findAny(u8, text, ", \t") != null) return .{ .peer = .list };
    if (text.len > client_ip.address_text_max) return .{ .peer = .invalid };
    const address = stdParse(text) orelse return .{ .peer = .invalid };
    return .{ .address = address };
}

/// The longest field value built: a text, a separator and a second address.
const field_max: u32 = text_max + 2 + "192.0.2.1".len;
const request_max: u32 = 512;

/// `text` as an X-Real-IP value: missing, empty, alone or in a list; null when missing.
fn buildField(random: std.Random, text: []const u8, field: *[field_max]u8) ?[]const u8 {
    assert(text.len <= text_max);
    const separators = [_][]const u8{ ",", ", ", " ", "\t" };
    switch (random.uintLessThan(u8, 8)) {
        0 => return null,
        1 => return field[0..0],
        2 => {
            const separator = separators[random.uintLessThan(usize, separators.len)];
            const written = std.fmt.bufPrint(field, "{s}{s}192.0.2.1", .{ text, separator }) catch unreachable;
            assert(written.len <= field_max);
            return written;
        },
        else => {
            @memcpy(field[0..text.len], text);
            return field[0..text.len];
        },
    }
}

/// Builds a request around `value`, with decoy fields and the name in either case.
fn buildRequest(random: std.Random, value: ?[]const u8, buffer: *[request_max]u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    const spaces = [_][]const u8{ "", " ", "\t", " \t ", "  " };
    writer.writeAll("GET / HTTP/1.1\r\nHost: a\r\n") catch unreachable;
    if (random.boolean()) writer.writeAll("X-Forwarded-For: 203.0.113.5\r\n") catch unreachable;
    if (value) |text| {
        const names = [_][]const u8{ "X-Real-IP", "x-real-ip", "X-REAL-IP" };
        const name = names[random.uintLessThan(usize, names.len)];
        const before = spaces[random.uintLessThan(usize, spaces.len)];
        const after = spaces[random.uintLessThan(usize, spaces.len)];
        writer.print("{s}:{s}{s}{s}\r\n", .{ name, before, text, after }) catch unreachable;
    }
    if (random.boolean()) writer.writeAll("CF-Connecting-IP: 203.0.113.6\r\n") catch unreachable;
    writer.writeAll("\r\n") catch unreachable;
    assert(writer.end <= request_max);
    return writer.buffered();
}

/// `fromField` and `fromRequest` against the model for one value built from `text`.
fn checkField(random: std.Random, text: []const u8, counts: *Counts) Error!void {
    comptime assert(std.enums.values(client_ip.Fallback).len == 4);
    assert(text.len <= text_max);
    var field: [field_max]u8 = undefined;
    const value = buildField(random, text, &field);
    const want = modelClient(value);
    const direct = client_ip.fromField(value);
    if (!std.meta.eql(direct, want)) {
        std.debug.print("fuzz client_ip: field \"{?s}\" gave {any}, the model {any}\n", .{ value, direct, want });
        return error.Mismatch;
    }
    var buffer: [request_max]u8 = undefined;
    const request_text = buildRequest(random, value, &buffer);
    var scan: cc.live.http_request.HeadScan = .{};
    const request = cc.live.http_request.parse(request_text, &scan) catch {
        // Bytes a field value can't hold; the parser refuses the request whole.
        counts.field_request_refused += 1;
        return;
    };
    // The parser hands over the value without the spaces and tabs around it.
    const trimmed: ?[]const u8 = if (value) |bytes| std.mem.trim(u8, bytes, " \t") else null;
    const want_trimmed = modelClient(trimmed);
    const got = client_ip.fromRequest(&request);
    if (!std.meta.eql(got, want_trimmed)) {
        std.debug.print("fuzz client_ip: request \"{s}\" gave {any}, the model {any}\n", .{ request_text, got, want_trimmed });
        return error.Mismatch;
    }
    switch (got) {
        .address => counts.field_address += 1,
        .peer => |reason| counts.field_fallbacks[@backingInt(reason)] += 1,
    }
}

fn reachedAll(counts: *const Counts) bool {
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    assert(counts.mutated_accepted + counts.mutated_refused <= counts.iterations);
    return counts.ip4 > 0 and counts.ip6_compressed > 0 and counts.ip6_full > 0 and
        counts.ip6_tail > 0 and counts.mutated_accepted > 0 and counts.mutated_refused > 0 and
        counts.random_refused > 0 and counts.too_long > 0 and counts.field_address > 0 and
        std.mem.findScalar(u32, &counts.field_fallbacks, 0) == null and
        counts.field_request_refused > 0;
}

pub fn run(seed: u64) Error!void {
    comptime assert(text_max > client_ip.address_text_max);
    var prng = std.Random.DefaultPrng.init(seed ^ 0xc11e_47_1d);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        assert(counts.mutated_accepted + counts.mutated_refused <= counts.iterations);
        step(random, &counts) catch |err| {
            std.debug.print("fuzz client_ip: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    std.debug.print("fuzz client_ip: seed={d} field address={d} missing, empty, list, invalid={any} request refused={d}\n", .{
        seed, counts.field_address, counts.field_fallbacks, counts.field_request_refused,
    });
    std.debug.print("fuzz client_ip: seed={d} ip4={d} ip6 compressed={d} full={d} tail={d} mutated accepted={d} refused={d} random refused={d} too long={d}\n", .{
        seed,                    counts.ip4,             counts.ip6_compressed, counts.ip6_full, counts.ip6_tail,
        counts.mutated_accepted, counts.mutated_refused, counts.random_refused, counts.too_long,
    });
    if (!reachedAll(&counts)) return error.LimitMissed;
}
