//! Fuzz target for the contact email's forms (`cc.live.contact_page.parseSetForm` and
//! `parseToken`).
//!
//! Each iteration draws either a set form's body or a confirmation's, as a browser would
//! post it, with at most a few faults, and checks the answer against a model that knows the
//! rules from the doc comments. An address decodes from the form ("+" a space, "%XY" a
//! byte) into at most 254 bytes, loses its outer spaces, and is taken when it is 3 to 254
//! bytes of printable ASCII with none of `"\<>,;()[]:`, one @ with 1 to 64 bytes before it,
//! and a domain of at least 3 bytes with a dot, no empty label and no dot at either end. A
//! token is taken when it is exactly the 43 characters base64url writes for 32 bytes,
//! spare bits zero. A field missing or named twice is refused first. Addresses come from
//! pieces at every length near each limit, sometimes with a refused byte, a second @, a
//! space inside or outside, a dot out of place or a bad escape; tokens are written from
//! random bytes, then sometimes cut, lengthened, given a byte outside the alphabet or
//! spare bits.
//!
//! The run fails with `error.LimitMissed` unless every outcome came up and the longest
//! address was taken. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const contact_page = cc.live.contact_page;
const address_max: u32 = 254;
const local_max: u32 = 64;
const token_bytes: u32 = 32;
const token_text: u32 = 43;
const body_size: u32 = 4096;
const alphabet = std.base64.url_safe_alphabet_chars;

pub const Error = error{ Mismatch, LimitMissed };

const Outcome = enum(u8) { address_taken, address_invalid, set_field_invalid, token_taken, token_invalid, token_field_invalid };

const Counts = struct {
    iterations: u32 = 0,
    outcomes: [std.enums.values(Outcome).len]u32 = @splat(0),
    longest: u32 = 0,
};

const Text = struct {
    bytes: [body_size]u8 = undefined,
    len: u32 = 0,

    fn add(text: *Text, piece: []const u8) void {
        assert(text.len + piece.len <= body_size);
        @memcpy(text.bytes[text.len..][0..piece.len], piece);
        text.len += @intCast(piece.len);
    }

    fn slice(text: *const Text) []const u8 {
        assert(text.len <= body_size);
        return text.bytes[0..text.len];
    }
};

/// The bytes an address may hold, by the model's own list.
fn allowedByte(byte: u8) bool {
    if (byte < 0x21 or byte > 0x7e) return false;
    return std.mem.findScalar(u8, "\"\\<>,;()[]:", byte) == null;
}

/// The model's verdict on a decoded, trimmed address.
fn addressTaken(text: []const u8) bool {
    if (text.len < 3 or text.len > address_max) return false;
    var ats: u32 = 0;
    var at: usize = 0;
    for (text, 0..) |byte, index| {
        if (!allowedByte(byte) and byte != '@') return false;
        if (byte == '@') {
            ats += 1;
            at = index;
        }
    }
    if (ats != 1 or at == 0 or at > local_max) return false;
    const domain = text[at + 1 ..];
    if (domain.len < 3 or domain[0] == '.' or domain[domain.len - 1] == '.') return false;
    var dots: u32 = 0;
    for (domain, 0..) |byte, index| {
        if (byte != '.') continue;
        dots += 1;
        if (index > 0 and domain[index - 1] == '.') return false;
    }
    return dots > 0;
}

/// Draws a decoded address near the limits, with at most one fault.
fn drawAddress(random: std.Random, out: *Text) void {
    const local_len = 1 + random.uintLessThan(u32, local_max + 2);
    const domain_len = 3 + random.uintLessThan(u32, address_max - 2);
    var index: u32 = 0;
    while (index < local_len) : (index += 1) out.add(&.{pick(random)});
    out.add("@");
    index = 0;
    while (index < domain_len) : (index += 1) {
        const after_dot = out.bytes[out.len - 1] == '.';
        const dot = index > 0 and index + 1 < domain_len and !after_dot and random.uintLessThan(u32, 8) == 0;
        out.add(if (dot) "." else &.{pickDomain(random)});
    }
    // A domain always gets its dot, unless the fault takes it away.
    if (std.mem.findScalar(u8, out.slice()[local_len + 1 ..], '.') == null) out.bytes[out.len - 2] = '.';
    switch (random.uintLessThan(u32, 10)) {
        0 => out.bytes[random.uintLessThan(u32, out.len)] = refused(random),
        1 => out.bytes[random.uintLessThan(u32, out.len)] = '@',
        2 => out.bytes[random.uintLessThan(u32, out.len)] = ' ',
        3 => out.bytes[out.len - 1] = '.',
        4 => out.bytes[local_len + 1] = '.',
        else => {},
    }
    assert(out.len >= 5);
}

fn pick(random: std.Random) u8 {
    const chars = "abcXYZ019.!#$%&'*+-/=?^_`{|}~";
    return chars[random.uintLessThan(usize, chars.len)];
}

fn pickDomain(random: std.Random) u8 {
    const chars = "abcdefxyz0189-";
    return chars[random.uintLessThan(usize, chars.len)];
}

fn refused(random: std.Random) u8 {
    const chars = "\"\\<>,;()[]:\x00\x1f\x7f\x80\xff\t";
    return chars[random.uintLessThan(usize, chars.len)];
}

/// Writes `decoded` as a browser encodes a form value: some bytes as "%XY", a space as
/// "+", the rest as they are when they need no escape.
fn encode(random: std.Random, decoded: []const u8, out: *Text) void {
    for (decoded) |byte| {
        const plain = std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '-' or byte == '_';
        if (byte == ' ' and random.boolean()) {
            out.add("+");
        } else if (plain and random.uintLessThan(u32, 4) != 0) {
            out.add(&.{byte});
        } else {
            var hex: [3]u8 = undefined;
            _ = std.fmt.bufPrint(&hex, "%{X:0>2}", .{byte}) catch unreachable;
            out.add(&hex);
        }
    }
}

fn stepSet(random: std.Random, counts: *Counts) Error!void {
    var decoded: Text = .{};
    // Outer spaces, which the form trims.
    const pad = random.uintLessThan(u32, 3);
    var index: u32 = 0;
    while (index < pad) : (index += 1) decoded.add(" ");
    drawAddress(random, &decoded);
    index = 0;
    while (index < pad) : (index += 1) decoded.add(" ");
    var body: Text = .{};
    const shape = random.uintLessThan(u32, 16);
    if (shape == 0) body.add("other=1") else body.add("address=");
    if (shape != 0) encode(random, decoded.slice(), &body);
    const bad_escape = shape == 1;
    if (bad_escape) body.add("%Z1");
    const twice = shape == 2;
    if (twice) body.add("&address=a%40b.co");
    const trimmed = std.mem.trim(u8, decoded.slice(), " ");
    const expected: Outcome = if (shape == 0 or twice)
        .set_field_invalid
    else if (bad_escape or decoded.len > address_max or !addressTaken(trimmed))
        .address_invalid
    else
        .address_taken;
    const got: Outcome = if (contact_page.parseSetForm(body.slice())) |address| taken: {
        if (!std.mem.eql(u8, address.slice(), trimmed)) return error.Mismatch;
        counts.longest = @max(counts.longest, address.len);
        break :taken .address_taken;
    } else |err| switch (err) {
        error.FieldInvalid => .set_field_invalid,
        error.AddressInvalid => .address_invalid,
        error.NotConfirmed, error.TokenInvalid => return error.Mismatch,
    };
    if (got != expected) return error.Mismatch;
    counts.outcomes[@backingInt(got)] += 1;
}

fn stepToken(random: std.Random, counts: *Counts) Error!void {
    var token: [token_bytes]u8 = undefined;
    random.bytes(&token);
    var text: [token_text + 2]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(text[0..token_text], &token);
    var len: u32 = token_text;
    var good = true;
    switch (random.uintLessThan(u32, 8)) {
        0 => {
            len = random.uintLessThan(u32, token_text);
            good = false;
        },
        1 => {
            text[token_text] = alphabet[random.uintLessThan(usize, alphabet.len)];
            len = token_text + 1;
            good = false;
        },
        2 => {
            text[random.uintLessThan(u32, token_text)] = "+/=%.~ "[random.uintLessThan(usize, 7)];
            good = false;
        },
        3 => {
            // Spare bits set: the last character's low two bits.
            const last = std.mem.findScalar(u8, &alphabet, text[token_text - 1]).?;
            text[token_text - 1] = alphabet[last | (1 + random.uintLessThan(usize, 3))];
            good = false;
        },
        else => {},
    }
    var body: Text = .{};
    const shape = random.uintLessThan(u32, 12);
    if (shape == 0) body.add("x=1") else body.add("t=");
    if (shape != 0) body.add(text[0..len]);
    const twice = shape == 1;
    if (twice) body.add("&t=a");
    const expected: Outcome = if (shape == 0) .token_invalid else if (twice) .token_field_invalid else if (good) .token_taken else .token_invalid;
    const got: Outcome = if (contact_page.parseToken(body.slice())) |parsed| taken: {
        if (!std.mem.eql(u8, &parsed, &token)) return error.Mismatch;
        break :taken .token_taken;
    } else |err| switch (err) {
        error.TokenInvalid => .token_invalid,
        error.FieldInvalid => .token_field_invalid,
        error.AddressInvalid, error.NotConfirmed => return error.Mismatch,
    };
    if (got != expected) return error.Mismatch;
    counts.outcomes[@backingInt(got)] += 1;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0xc0_47ac_7000_e3a1);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        const result = if (random.boolean()) stepSet(random, &counts) else stepToken(random, &counts);
        result catch |err| {
            std.debug.print("fuzz contact_form: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    var total: u32 = 0;
    for (counts.outcomes) |count| total += count;
    // Every iteration ended in exactly one outcome.
    assert(total == counts.iterations);
    std.debug.print("fuzz contact_form: seed={d} outcomes={any} longest={d}\n", .{ seed, counts.outcomes, counts.longest });
    for (counts.outcomes) |count| if (count == 0) return error.LimitMissed;
    if (counts.longest != address_max) return error.LimitMissed;
}
