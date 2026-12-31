//! Fuzz target for the unsubscribe link's query parser and check
//! (`cc.mail.unsubscribe.parse` and `verify`).
//!
//! Each iteration builds one query string, as a mail app or anyone with a browser could send
//! it to /unsubscribe, and checks the parser against a model that knows the rule from the
//! doc comment: exactly the fields u, t, k and m, in that order, split at `&`; the user a
//! decimal from 1 to the largest int8, the key's ID a decimal up to 255, both with no sign
//! and no leading zero; the topic one of `Topic`'s words; the MAC 64 lowercase hex digits.
//! The model checks the numbers and the MAC by printing the value back, never by reading
//! the digits the way the parser does, and looks the topic up with `std.meta.stringToEnum`.
//! Every accepted query must give exactly the model's link and be written back by
//! `writeQuery` byte for byte. Queries come four ways:
//!
//!   - a link written by `writeUrl` under the current key or the previous one, which must
//!     parse and check out, and then fail the check with its user, topic, key ID or one MAC
//!     bit changed, or once its key has left the file;
//!   - a well-formed query with one fault: a byte percent-encoded, a field repeated, dropped,
//!     added or swapped, a name changed, a bad user, topic, key ID or MAC (a wrong length or
//!     a refused digit), or values padded until the query is longer than any link;
//!   - a well-formed query cut at every byte;
//!   - random bytes from the query alphabet, or any byte, up to twice the longest query.
//!
//! The run fails with `error.LimitMissed` unless every verdict the model can give came up
//! (accepted, empty, too long, a wrong field count, a wrong name or order, a percent sign,
//! a bad user, topic, key ID, MAC length and MAC digit) and the check accepted links under
//! the current and the previous key and refused retired keys, unknown key IDs and changed
//! links. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const unsubscribe = cc.mail.unsubscribe;
const Keys = cc.tokens.Keys;
const Topic = unsubscribe.Topic;
const Link = unsubscribe.Link;
const key_length: u32 = cc.tokens.keys.key_length;
const record_size: u32 = cc.tokens.keys.record_size;

pub const Error = error{ Mismatch, LimitMissed };

const query_size_max: u32 = unsubscribe.query_size_max;
const mac_hex_length: u32 = 2 * unsubscribe.mac_length;
/// A field's value runs to twice the MAC, so lengths well past it come up.
const value_max: u32 = 2 * mac_hex_length;
/// A field: a name of up to two bytes, its value, and room for a percent-encoding.
const piece_max: u32 = 2 + value_max + 2;
/// The most fields a faulty query holds: the four and two more.
const pieces_max: u32 = 6;
/// The longest query built from fields, with the `&`s between them.
const text_max: u32 = pieces_max * (piece_max + 1);
/// Random queries run to twice the longest link.
const random_max: u32 = 2 * query_size_max;
const origin = "https://auth.example.com";
const random_alphabet = "utkmx=&%0123456789abcdefABF-+_ .";
const names = [4]*const [2]u8{ "u=", "t=", "k=", "m=" };

comptime {
    // The longest link: 19 digits, "leadership" and a three-digit key ID.
    assert(query_size_max == 107);
    assert(random_max < text_max);
    assert(mac_hex_length == 64);
}

/// What the model makes of a query: the link, or the first rule it breaks.
const Verdict = enum(u8) {
    accepted,
    empty,
    too_long,
    field_count,
    field_name,
    percent,
    user,
    topic,
    key,
    mac_length,
    mac_digit,
};
const verdict_count: u32 = std.enums.values(Verdict).len;

const Judged = union(Verdict) {
    accepted: Link,
    empty,
    too_long,
    field_count,
    field_name,
    percent,
    user,
    topic,
    key,
    mac_length,
    mac_digit,
};

const Counts = struct {
    iterations: u32 = 0,
    verdicts: [verdict_count]u32 = @splat(0),
    verify_current: u32 = 0,
    verify_previous: u32 = 0,
    verify_retired: u32 = 0,
    verify_unknown_key: u32 = 0,
    verify_changed: u32 = 0,
};

/// The keys a run draws: `both` holds `a` (current) and `b`, `old` holds `b` (current) and
/// `a`, and `retired` holds only `a`, as after `b` left the file.
const KeySet = struct {
    a: u8,
    b: u8,
    both: Keys,
    old: Keys,
    retired: Keys,
};

const Text = struct {
    bytes: [text_max]u8 = undefined,
    len: u32 = 0,

    fn slice(text: *const Text) []const u8 {
        assert(text.len <= text_max);
        return text.bytes[0..text.len];
    }

    fn append(text: *Text, bytes: []const u8) void {
        assert(text.len + bytes.len <= text_max);
        @memcpy(text.bytes[text.len..][0..bytes.len], bytes);
        text.len += @intCast(bytes.len);
    }
};

/// One "name=value" field of a query being built.
const Piece = struct {
    bytes: [piece_max]u8 = undefined,
    len: u32 = 0,

    fn slice(piece: *const Piece) []const u8 {
        assert(piece.len <= piece_max);
        return piece.bytes[0..piece.len];
    }

    fn set(piece: *Piece, name: []const u8, value: []const u8) void {
        assert(name.len <= 2);
        assert(value.len <= value_max);
        @memcpy(piece.bytes[0..name.len], name);
        @memcpy(piece.bytes[name.len..][0..value.len], value);
        piece.len = @intCast(name.len + value.len);
    }

    /// Writes the byte at `at` as "%XX".
    fn percentEncode(piece: *Piece, at: u32, case: std.fmt.Case) void {
        assert(at < piece.len);
        assert(piece.len + 2 <= piece_max);
        const encoded = std.fmt.bytesToHex([1]u8{piece.bytes[at]}, case);
        @memmove(piece.bytes[at + 3 .. piece.len + 2], piece.bytes[at + 1 .. piece.len]);
        piece.bytes[at] = '%';
        @memcpy(piece.bytes[at + 1 .. at + 3], &encoded);
        piece.len += 2;
    }
};

const Pieces = struct {
    items: [pieces_max]Piece = undefined,
    count: u32 = 0,

    fn insert(pieces: *Pieces, at: u32, piece: *const Piece) void {
        assert(pieces.count < pieces_max);
        assert(at <= pieces.count);
        var index: u32 = pieces.count;
        while (index > at) : (index -= 1) pieces.items[index] = pieces.items[index - 1];
        pieces.items[at] = piece.*;
        pieces.count += 1;
    }

    fn remove(pieces: *Pieces, at: u32) void {
        assert(at < pieces.count);
        var index: u32 = at;
        while (index + 1 < pieces.count) : (index += 1) pieces.items[index] = pieces.items[index + 1];
        pieces.count -= 1;
    }

    fn join(pieces: *const Pieces, text: *Text) void {
        assert(text.len == 0);
        assert(pieces.count <= pieces_max);
        for (pieces.items[0..pieces.count], 0..) |*piece, index| {
            if (index > 0) text.append("&");
            text.append(piece.slice());
        }
    }
};

/// A decimal written exactly as `{d}` writes it, at most `max`; null otherwise.
fn canonical(text: []const u8, max: u64) ?u64 {
    if (text.len == 0 or text.len > 20) return null;
    // parseInt takes a sign and underscores, so printing the value back is the real check.
    const value = std.fmt.parseInt(u64, text, 10) catch return null;
    if (value > max) return null;
    var printed: [20]u8 = undefined;
    const back = std.fmt.bufPrint(&printed, "{d}", .{value}) catch unreachable;
    if (!std.mem.eql(u8, back, text)) return null;
    return value;
}

/// What the parser must make of `bytes`.
fn model(bytes: []const u8) Judged {
    if (bytes.len == 0) return .empty;
    if (bytes.len > query_size_max) return .too_long;
    var parts: [names.len][]const u8 = undefined;
    var count: u32 = 0;
    var start: u32 = 0;
    var index: u32 = 0;
    while (index <= bytes.len) : (index += 1) {
        if (index < bytes.len and bytes[index] != '&') continue;
        if (count == parts.len) return .field_count;
        parts[count] = bytes[start..index];
        count += 1;
        start = index + 1;
    }
    if (count != parts.len) return .field_count;
    var values: [names.len][]const u8 = undefined;
    for (parts, names, &values) |part, name, *value| {
        if (part.len < name.len or !std.mem.eql(u8, part[0..name.len], name)) return .field_name;
        value.* = part[name.len..];
    }
    for (values) |value| {
        for (value) |char| if (char == '%') return .percent;
    }
    const user = canonical(values[0], std.math.maxInt(i64)) orelse return .user;
    if (user == 0) return .user;
    const topic = std.meta.stringToEnum(Topic, values[1]) orelse return .topic;
    const key_id = canonical(values[2], std.math.maxInt(u8)) orelse return .key;
    if (values[3].len != mac_hex_length) return .mac_length;
    var link: Link = .{ .user = user, .topic = topic, .key_id = @intCast(key_id), .mac = undefined };
    for (&link.mac, 0..) |*byte, at| {
        byte.* = std.fmt.parseInt(u8, values[3][2 * at ..][0..2], 16) catch return .mac_digit;
    }
    const hex = std.fmt.bytesToHex(link.mac, .lower);
    if (!std.mem.eql(u8, &hex, values[3])) return .mac_digit;
    return .{ .accepted = link };
}

/// Parses `bytes` and checks the answer against the model; returns the link when accepted.
fn check(bytes: []const u8, counts: *Counts) Error!?Link {
    const want = model(bytes);
    counts.verdicts[@backingInt(std.meta.activeTag(want))] += 1;
    const got = unsubscribe.parse(bytes);
    switch (want) {
        .accepted => |link| {
            const parsed = got orelse return mismatch(bytes, "refused, but the model accepts it");
            if (!std.meta.eql(parsed, link)) return mismatch(bytes, "a link other than the model's");
            var again: [query_size_max]u8 = undefined;
            if (!std.mem.eql(u8, unsubscribe.writeQuery(&again, &parsed), bytes)) {
                return mismatch(bytes, "written back differently");
            }
            return parsed;
        },
        else => {
            if (got != null) return mismatch(bytes, @tagName(std.meta.activeTag(want)));
            return null;
        },
    }
}

fn mismatch(bytes: []const u8, why: []const u8) Error {
    std.debug.print("fuzz unsubscribe: {s}: \"{f}\"\n", .{ why, std.zig.fmtString(bytes) });
    return error.Mismatch;
}

/// A user near either end as often as anywhere.
fn drawUser(random: std.Random) u64 {
    return switch (random.uintLessThan(u8, 4)) {
        0 => 1 + random.uintAtMost(u64, 9),
        1 => std.math.maxInt(i64) - random.uintAtMost(u64, 9),
        2 => random.intRangeAtMost(u64, 1, std.math.maxInt(i64)),
        else => 1 + random.uintAtMost(u64, 999_999),
    };
}

fn drawTopic(random: std.Random) Topic {
    const topics = comptime std.enums.values(Topic);
    return topics[random.uintLessThan(u32, topics.len)];
}

fn drawKeys(random: std.Random, out: *KeySet) Error!void {
    out.a = random.int(u8);
    out.b = out.a +% 1 +% random.uintLessThan(u8, 255);
    assert(out.a != out.b);
    var key_a: [key_length]u8 = undefined;
    var key_b: [key_length]u8 = undefined;
    random.bytes(&key_a);
    random.bytes(&key_b);
    // Never all zero, and never the same key twice.
    key_a[0] = 0x5a;
    key_b[0] = 0xa5;
    var file: [2 * record_size]u8 = undefined;
    const records = [_]struct { u8, u8, *const [key_length]u8, *const [key_length]u8, *Keys, u32 }{
        .{ out.a, out.b, &key_a, &key_b, &out.both, 2 },
        .{ out.b, out.a, &key_b, &key_a, &out.old, 2 },
        .{ out.a, out.b, &key_a, &key_b, &out.retired, 1 },
    };
    for (records) |record| {
        file[0] = record[0];
        @memcpy(file[1..record_size], record[2]);
        file[record_size] = record[1];
        @memcpy(file[record_size + 1 ..], record[3]);
        Keys.parse(file[0 .. record[5] * record_size], record[4]) catch |err| {
            std.debug.print("fuzz unsubscribe: key file refused: {t}\n", .{err});
            return error.Mismatch;
        };
    }
    assert(out.both.current() == out.a and out.old.current() == out.b);
}

/// A link written by `writeUrl`, which must parse, check out, and fail once changed.
fn stepWritten(random: std.Random, keys: *const KeySet, counts: *Counts) Error!void {
    const previous = random.boolean();
    const writer = if (previous) &keys.old else &keys.both;
    const user = drawUser(random);
    const topic = drawTopic(random);
    var url_buffer: [unsubscribe.url_size_max]u8 = undefined;
    const url = unsubscribe.writeUrl(&url_buffer, writer, origin, user, topic);
    const head = origin ++ unsubscribe.path ++ "?";
    if (!std.mem.startsWith(u8, url, head)) return mismatch(url, "a URL off the site's path");
    const link = (try check(url[head.len..], counts)) orelse return mismatch(url, "a written link refused");
    if (link.user != user or link.topic != topic) return mismatch(url, "a written link names another user or topic");
    if (link.key_id != writer.current()) return mismatch(url, "a written link names another key");
    if (!unsubscribe.verify(&keys.both, &link)) return mismatch(url, "a written link fails the check");
    if (previous) counts.verify_previous += 1 else counts.verify_current += 1;
    if (unsubscribe.verify(&keys.retired, &link) == previous) return mismatch(url, "the check with the previous key gone");
    if (previous) counts.verify_retired += 1;
    var changed = link;
    switch (random.uintLessThan(u8, 5)) {
        0 => changed.user = if (link.user == std.math.maxInt(i64)) link.user - 1 else link.user + 1,
        1 => changed.topic = if (link.topic == .alerts) .leadership else .alerts,
        2 => changed.key_id = if (link.key_id == keys.a) keys.b else keys.a,
        3 => {
            changed.key_id = keys.b +% 1 +% random.uintLessThan(u8, 254);
            if (changed.key_id == keys.a) changed.key_id = keys.b +% 255;
            assert(changed.key_id != keys.a and changed.key_id != keys.b);
            counts.verify_unknown_key += 1;
        },
        else => changed.mac[random.uintLessThan(u32, unsubscribe.mac_length)] ^= @as(u8, 1) << random.int(u3),
    }
    assert(!std.meta.eql(changed, link));
    if (unsubscribe.verify(&keys.both, &changed)) return mismatch(url, "a changed link checks out");
    counts.verify_changed += 1;
}

/// The four fields of a link with a random MAC, in order.
fn wellFormed(random: std.Random, pieces: *Pieces, long: bool) void {
    assert(pieces.count == 0);
    var buffer: [value_max]u8 = undefined;
    const user: u64 = if (long) std.math.maxInt(i64) else drawUser(random);
    pieces.items[0].set(names[0], std.fmt.bufPrint(&buffer, "{d}", .{user}) catch unreachable);
    pieces.items[1].set(names[1], if (long) "leadership" else @tagName(drawTopic(random)));
    const key_id: u8 = if (long) random.intRangeAtMost(u8, 100, 255) else random.int(u8);
    pieces.items[2].set(names[2], std.fmt.bufPrint(&buffer, "{d}", .{key_id}) catch unreachable);
    var mac: [unsubscribe.mac_length]u8 = undefined;
    random.bytes(&mac);
    pieces.items[3].set(names[3], &std.fmt.bytesToHex(mac, .lower));
    pieces.count = 4;
}

const user_faults = [_][]const u8{
    "0",                    "01",                    "007", "9223372036854775808", "18446744073709551615",
    "18446744073709551616", "123456789012345678901", "-1",  "+1",                  "1_0",
    "",                     "1a",                    " 1",  "1 ",                  "0x1",
};
const topic_faults = [_][]const u8{
    "Alerts", "ALERTS", "alert", "alertss", "", "leadershi", "leadershipp", "Leadership", "none", "alerts ", "1",
};
const key_faults = [_][]const u8{ "256", "999", "1000", "65536", "00", "01", "", "-1", "+1", "1_0", "a" };
const mac_refused = "ABCDEFGgz-+_ .";
/// The kinds of fault `applyFault` puts in; the last pads the longest link.
const faults_count: u8 = 12;
const fault_padded: u8 = faults_count - 1;

/// Puts fault number `fault` into the well-formed fields `pieces`.
fn applyFault(random: std.Random, pieces: *Pieces, fault: u8) void {
    assert(pieces.count == 4);
    assert(fault < faults_count);
    var buffer: [value_max]u8 = undefined;
    switch (fault) {
        // A byte percent-encoded, most often inside a value.
        0 => {
            const piece = &pieces.items[random.uintLessThan(u32, pieces.count)];
            const at: u32 = if (random.uintLessThan(u8, 4) == 0 or piece.len <= 2) random.uintLessThan(u32, piece.len) else 2 + random.uintLessThan(u32, piece.len - 2);
            piece.percentEncode(at, if (random.boolean()) .lower else .upper);
        },
        // A field repeated.
        1 => {
            const copy = pieces.items[random.uintLessThan(u32, pieces.count)];
            pieces.insert(random.uintAtMost(u32, pieces.count), &copy);
        },
        // A field dropped.
        2 => pieces.remove(random.uintLessThan(u32, pieces.count)),
        // A field added: unknown, empty or one of the four with a good value.
        3 => {
            var extra: Piece = .{};
            switch (random.uintLessThan(u8, 3)) {
                0 => extra.set("x=", "1"),
                1 => extra.set("", ""),
                else => extra = pieces.items[random.uintLessThan(u32, pieces.count)],
            }
            pieces.insert(random.uintAtMost(u32, pieces.count), &extra);
        },
        // Two fields swapped.
        4 => {
            const first = random.uintLessThan(u32, pieces.count);
            const second = (first + 1 + random.uintLessThan(u32, pieces.count - 1)) % pieces.count;
            assert(first != second);
            std.mem.swap(Piece, &pieces.items[first], &pieces.items[second]);
        },
        // A name changed: another letter, upper case, or no `=`.
        5 => {
            const piece = &pieces.items[random.uintLessThan(u32, pieces.count)];
            switch (random.uintLessThan(u8, 3)) {
                0 => piece.bytes[0] = if (piece.bytes[0] == 'x') 'y' else 'x',
                1 => piece.bytes[0] = std.ascii.toUpper(piece.bytes[0]),
                else => piece.bytes[1] = ':',
            }
        },
        6 => pieces.items[0].set(names[0], user_faults[random.uintLessThan(u32, user_faults.len)]),
        7 => pieces.items[1].set(names[1], topic_faults[random.uintLessThan(u32, topic_faults.len)]),
        8 => pieces.items[2].set(names[2], key_faults[random.uintLessThan(u32, key_faults.len)]),
        // A MAC of the wrong length.
        9 => {
            var len = random.uintAtMost(u32, value_max);
            if (len == mac_hex_length) len += 1 + random.uintLessThan(u32, 2);
            for (buffer[0..len]) |*char| char.* = "0123456789abcdef"[random.uintLessThan(u32, 16)];
            pieces.items[3].set(names[3], buffer[0..len]);
        },
        // A MAC with a refused digit.
        10 => {
            const mac = &pieces.items[3];
            mac.bytes[2 + random.uintLessThan(u32, mac_hex_length)] = mac_refused[random.uintLessThan(u32, mac_refused.len)];
        },
        // The longest link, its MAC padded past the longest query.
        else => {
            const mac = &pieces.items[3];
            const pad = 1 + random.uintLessThan(u32, mac_hex_length);
            for (mac.bytes[mac.len..][0..pad]) |*char| char.* = "0123456789abcdef"[random.uintLessThan(u32, 16)];
            mac.len += pad;
        },
    }
}

/// A well-formed query with one fault.
fn stepFault(random: std.Random, counts: *Counts) Error!void {
    var pieces: Pieces = .{};
    const fault = random.uintLessThan(u8, faults_count);
    wellFormed(random, &pieces, fault == fault_padded);
    applyFault(random, &pieces, fault);
    var text: Text = .{};
    pieces.join(&text);
    if (fault == fault_padded and text.len <= query_size_max) return mismatch(text.slice(), "a padded query inside the limit");
    if ((try check(text.slice(), counts)) != null) return mismatch(text.slice(), "a faulty query accepted");
}

/// A well-formed query cut at every byte.
fn stepCut(random: std.Random, counts: *Counts) Error!void {
    var pieces: Pieces = .{};
    wellFormed(random, &pieces, false);
    var text: Text = .{};
    pieces.join(&text);
    if ((try check(text.slice(), counts)) == null) return mismatch(text.slice(), "a well-formed query refused");
    var len: u32 = 0;
    while (len < text.len) : (len += 1) {
        if ((try check(text.bytes[0..len], counts)) != null) return mismatch(text.bytes[0..len], "a cut query accepted");
    }
}

/// Random bytes from the query alphabet, or any byte.
fn stepRandom(random: std.Random, keys: *const KeySet, counts: *Counts) Error!void {
    var text: Text = .{};
    const len = random.uintAtMost(u32, random_max);
    const any = random.uintLessThan(u8, 4) == 0;
    while (text.len < len) {
        const byte = if (any) random.int(u8) else random_alphabet[random.uintLessThan(u32, random_alphabet.len)];
        text.append(&.{byte});
    }
    if (try check(text.slice(), counts)) |link| {
        if (unsubscribe.verify(&keys.both, &link)) return mismatch(text.slice(), "a random query checks out");
    }
}

fn step(random: std.Random, keys: *const KeySet, counts: *Counts) Error!void {
    switch (random.uintLessThan(u8, 16)) {
        0...3 => try stepWritten(random, keys, counts),
        4...11 => try stepFault(random, counts),
        12 => try stepCut(random, counts),
        else => try stepRandom(random, keys, counts),
    }
}

fn reachedAll(counts: *const Counts) bool {
    for (counts.verdicts) |count| if (count == 0) return false;
    return counts.verify_current > 0 and counts.verify_previous > 0 and counts.verify_retired > 0 and
        counts.verify_unknown_key > 0 and counts.verify_changed > 0;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x0b5c_71be_0b5c_71be);
    const random = prng.random();
    var keys: KeySet = undefined;
    try drawKeys(random, &keys);
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &keys, &counts) catch |err| {
            std.debug.print("fuzz unsubscribe: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    std.debug.print("fuzz unsubscribe: seed={d}", .{seed});
    for (std.enums.values(Verdict)) |verdict| {
        std.debug.print(" {t}={d}", .{ verdict, counts.verdicts[@backingInt(verdict)] });
    }
    std.debug.print(" verify current={d} previous={d} retired={d} unknown key={d} changed={d}\n", .{
        counts.verify_current,     counts.verify_previous, counts.verify_retired,
        counts.verify_unknown_key, counts.verify_changed,
    });
    if (!reachedAll(&counts)) return error.LimitMissed;
}
