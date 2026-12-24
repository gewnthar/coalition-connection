//! Fuzz target for EVE SSO's token checks (`cc.sso.jwt`) and their JSON reader.
//!
//! Each iteration does one of four things:
//!   - draws a claims object: every checked claim valid, or one or two of them missing,
//!     repeated, of the wrong type or with a wrong value, plus unknown members nested up
//!     to one level past the reader's depth limit, in a drawn order, with drawn spacing and
//!     escapes. A model that knows what was drawn says what must come back: ClaimsInvalid
//!     for any repeated or mistyped claim, a missing one but `nbf` and `azp`, which may be
//!     left out, or a value nested too deep, else the
//!     first wrong claim's own error in the checks' order, else exactly the character
//!     drawn.
//!   - mutates such an object (a byte changed, dropped or put in). The checks may refuse
//!     it or take it; either way they must not crash, a refusal must leave the character
//!     untouched, and a character taken must hold a name and owner hash that pass the
//!     checks' own rules.
//!   - draws a header the same way: the algorithm, key ID and type valid or not, a `crit`,
//!     a repeated member, unknown members; checked against a model walking the members in
//!     the drawn order.
//!   - changes, drops or puts in one byte of a fixed signed token: it must be refused, and
//!     the token unchanged must pass.
//!
//! The run fails with `error.LimitMissed` unless every claim error, every header outcome,
//! success, mutated objects both taken and refused, and refused tokens all came up. Every
//! loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const jwt = cc.sso.jwt;
const vectors = cc.sso.jwt_vectors;
const depth_max = cc.sso.json.depth_max;

pub const Error = error{ Mismatch, LimitMissed };

const text_size: u32 = 4096;
const now = vectors.now;

/// The checked claims, in the order the checks look at them.
const claim_names = [_][]const u8{ "iss", "aud", "exp", "sub", "name", "owner", "nbf", "azp" };
const claim_errors = [_]jwt.Error{
    error.IssuerWrong,    error.AudienceWrong,        error.Expired,
    error.SubjectInvalid, error.NameInvalid,          error.OwnerInvalid,
    error.NotYetValid,    error.AuthorizedPartyWrong,
};
/// The claims a token may leave out: from here on in `claim_names`.
const optional_first: u32 = 6;
const unknown_names = [_][]const u8{ "scps", "jti", "azp_", "tenant", "iss_", "Name" };
/// Authorized parties the checks refuse, the last longer than their buffer.
const bad_parties = [_][]const u8{ "other", "", vectors.client_id ++ "x", vectors.client_id ++ vectors.client_id ++ "x" };
const spaces = [_][]const u8{ "", "", "", " ", "\n", "\t ", "\r\n" };
/// Pieces of a drawn name: whole UTF-8 sequences, some that must be escaped.
const name_pieces = [_][]const u8{ "a", "Z", "0", " ", "'", "-", "\"", "\\", "/", "ab", "Xy-" };
/// Names the checks refuse: control characters, non-ASCII, a direction override and
/// spaces at the ends.
const bad_names = [_][]const u8{ "a\x07b", "\xc3\xa9", "a\xe2\x80\xaeb", " a", "a ", "\x7f" };
const owner_alphabet = "ABCabc0189+/=\"\\";
const bad_subjects = [_][]const u8{
    "CHARACTER:EVE:",   "CHARACTER:EVE:0",          "CHARACTER:EVE:01", "CHARACTER:EVE:18446744073709551616",
    "CHARACTER:EVE:1a", "CORPORATION:EVE:98000001", "CHARACTER:EVE:-1",
    // Longer than the checks' buffer for a subject.
    "CHARACTER:EVE:1234567890123456789012345678901234567890",
};
/// Issuers the checks refuse, the last longer than their buffer.
const bad_issuers = [_][]const u8{
    "https://login.eveonline.com/",                                           "http://login.eveonline.com",
    "https://login.eveonline.com" ++ "/" ++ "padding-past-the-buffer-length",
};

const Fault = enum { none, missing, repeated, mistyped, wrong };

comptime {
    assert(claim_names.len == claim_errors.len);
    assert(optional_first < claim_names.len);
    assert(text_size <= cc.constants.sso_jwt_size_max);
    for (name_pieces) |piece| assert(piece.len <= 4);
}

const Counts = struct {
    iterations: u32 = 0,
    taken: u32 = 0,
    claims_invalid: u32 = 0,
    claim_errors: [claim_names.len]u32 = @splat(0),
    mutated_taken: u32 = 0,
    mutated_refused: u32 = 0,
    header_taken: u32 = 0,
    header_invalid: u32 = 0,
    header_refused: u32 = 0,
    tokens_refused: u32 = 0,
    tokens_taken: u32 = 0,
};

/// A JSON text under construction, and what the model expects of it.
const Draw = struct {
    text: [text_size]u8 = undefined,
    len: u32 = 0,
    faults: [claim_names.len]Fault = @splat(.none),
    too_deep: bool = false,
    character: jwt.Character = undefined,

    fn write(draw: *Draw, bytes: []const u8) void {
        assert(draw.len + bytes.len <= text_size);
        @memcpy(draw.text[draw.len..][0..bytes.len], bytes);
        draw.len += @intCast(bytes.len);
        assert(draw.len <= text_size);
    }

    fn space(draw: *Draw, random: std.Random) void {
        const before = draw.len;
        draw.write(spaces[random.uintLessThan(u32, spaces.len)]);
        assert(draw.len >= before);
        assert(draw.len - before <= 2);
    }

    /// Writes `value` as a JSON string, escaping each byte that must be and drawing an
    /// escape for others.
    fn string(draw: *Draw, random: std.Random, value: []const u8) void {
        assert(value.len <= 128);
        const before = draw.len;
        draw.write("\"");
        for (value) |byte| {
            if (byte == '"' or byte == '\\') {
                draw.write(&.{ '\\', byte });
            } else if (byte < 0x20 or (byte < 0x80 and random.uintLessThan(u32, 8) == 0)) {
                var escape: [6]u8 = undefined;
                _ = std.fmt.bufPrint(&escape, "\\u{x:0>4}", .{byte}) catch unreachable;
                draw.write(&escape);
            } else {
                draw.write(&.{byte});
            }
        }
        draw.write("\"");
        assert(draw.len >= before + 2 + value.len);
    }
};

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x6a77_7400_e5e0_0019);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz jwt: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    assert(counts.taken + counts.claims_invalid + counts.mutated_refused <= counts.iterations);
    std.debug.print(
        "fuzz jwt: seed={d} taken={d} invalid={d} mutated taken={d} refused={d} headers={d}/{d}/{d} tokens={d}\n",
        .{
            seed,                   counts.taken,        counts.claims_invalid, counts.mutated_taken,
            counts.mutated_refused, counts.header_taken, counts.header_invalid, counts.header_refused,
            counts.tokens_refused,
        },
    );
    if (!reachedAll(&counts)) return error.LimitMissed;
}

fn reachedAll(counts: *const Counts) bool {
    assert(counts.iterations > 0);
    for (counts.claim_errors) |count| if (count == 0) return false;
    const reached = counts.taken > 0 and counts.claims_invalid > 0 and counts.mutated_taken > 0 and
        counts.mutated_refused > 0 and counts.header_taken > 0 and counts.header_invalid > 0 and
        counts.header_refused > 0 and counts.tokens_refused > 0 and counts.tokens_taken > 0;
    assert(counts.taken + counts.claims_invalid + counts.mutated_taken <= counts.iterations);
    return reached;
}

fn step(random: std.Random, counts: *Counts) Error!void {
    assert(counts.iterations < cc.constants.fuzz_iterations_max);
    const before = counts.*;
    switch (random.uintLessThan(u32, 16)) {
        0 => try checkToken(random, counts),
        1, 2, 3 => try checkHeader(random, counts),
        4, 5, 6, 7 => try checkMutated(random, counts),
        else => try checkClaims(random, counts),
    }
    assert(!std.meta.eql(before, counts.*));
}

/// A character whose every byte is 0xaa, to show a refusal wrote nothing.
fn untouched() jwt.Character {
    var character: jwt.Character = undefined;
    @memset(std.mem.asBytes(&character), 0xaa);
    return character;
}

fn checkClaims(random: std.Random, counts: *Counts) Error!void {
    assert(counts.iterations < cc.constants.fuzz_iterations_max);
    var draw: Draw = .{};
    drawClaims(random, &draw);
    var character = untouched();
    const result = jwt.parseClaims(draw.text[0..draw.len], vectors.client_id, now, &character);
    const expected = expectedError(&draw);
    result catch |err| {
        if (expected == null or err != expected.?) return error.Mismatch;
        if (!std.meta.eql(character, untouched())) return error.Mismatch;
        if (err == error.ClaimsInvalid) {
            counts.claims_invalid += 1;
        } else for (claim_errors, 0..) |claim_error, index| {
            if (err == claim_error) counts.claim_errors[index] += 1;
        }
        return;
    };
    if (expected != null) return error.Mismatch;
    if (character.id != draw.character.id) return error.Mismatch;
    if (!std.mem.eql(u8, character.nameSlice(), draw.character.nameSlice())) return error.Mismatch;
    if (!std.mem.eql(u8, character.ownerHashSlice(), draw.character.ownerHashSlice())) return error.Mismatch;
    assert(expected == null);
    counts.taken += 1;
}

/// The model: any structural fault first, then the first wrong claim in the checks' order.
fn expectedError(draw: *const Draw) ?jwt.Error {
    assert(draw.len > 0);
    if (draw.too_deep) return error.ClaimsInvalid;
    for (draw.faults, 0..) |fault, claim| switch (fault) {
        // An optional claim left out is no fault.
        .missing => if (claim < optional_first) return error.ClaimsInvalid,
        .repeated, .mistyped => return error.ClaimsInvalid,
        .none, .wrong => {},
    };
    for (draw.faults, claim_errors) |fault, claim_error| {
        if (fault == .wrong) return claim_error;
    }
    assert(draw.character.id > 0);
    return null;
}

fn drawClaims(random: std.Random, draw: *Draw) void {
    const fault_count = random.uintLessThan(u32, 3);
    var fault_index: u32 = 0;
    while (fault_index < fault_count) : (fault_index += 1) {
        const claim = random.uintLessThan(u32, claim_names.len);
        draw.faults[claim] = random.enumValueWithIndex(Fault, u32);
    }
    draw.character.id = random.intRangeAtMost(u64, 1, std.math.maxInt(u64));
    drawText(random, &draw.character.name, &draw.character.name_len, &name_pieces);
    drawOwner(random, &draw.character);
    var order: [claim_names.len + 2]u32 = undefined;
    for (&order, 0..) |*slot, index| slot.* = @intCast(index);
    random.shuffle(u32, &order);
    draw.space(random);
    draw.write("{");
    for (order, 0..) |member, index| {
        if (index > 0) draw.write(",");
        draw.space(random);
        if (member < claim_names.len) {
            writeClaim(random, draw, member);
        } else {
            writeUnknown(random, draw);
        }
        draw.space(random);
    }
    draw.write("}");
    draw.space(random);
    assert(draw.len > claim_names.len);
    assert(draw.text[0] == '{' or draw.text[0] <= ' ');
}

fn drawText(random: std.Random, out: []u8, len: *u8, pieces: []const []const u8) void {
    assert(out.len >= 4);
    const target = random.intRangeAtMost(u32, 1, @intCast(out.len));
    var at: u32 = 0;
    while (at < target) {
        const piece = pieces[random.uintLessThan(u32, @intCast(pieces.len))];
        if (at + piece.len > target) break;
        @memcpy(out[at..][0..piece.len], piece);
        at += @intCast(piece.len);
    }
    if (at == 0) {
        out[0] = 'a';
        at = 1;
    }
    // EVE's names never start or end with a space.
    if (out[0] == ' ') out[0] = 'a';
    if (out[at - 1] == ' ') out[at - 1] = 'z';
    len.* = @intCast(at);
    assert(len.* > 0);
    assert(len.* <= out.len);
}

fn drawOwner(random: std.Random, character: *jwt.Character) void {
    const len = random.intRangeAtMost(u32, 1, jwt.owner_hash_size_max);
    for (character.owner_hash[0..len]) |*byte| {
        byte.* = owner_alphabet[random.uintLessThan(u32, owner_alphabet.len)];
    }
    character.owner_hash_len = @intCast(len);
    assert(character.owner_hash_len > 0);
    assert(character.owner_hash_len <= jwt.owner_hash_size_max);
}

/// One checked claim as its fault says: left out, written twice, mistyped, wrong or valid.
fn writeClaim(random: std.Random, draw: *Draw, claim: u32) void {
    assert(claim < claim_names.len);
    const fault = draw.faults[claim];
    const copies: u32 = switch (fault) {
        .missing => 0,
        .repeated => 2,
        else => 1,
    };
    // A left-out claim still needs a member here: an unknown one keeps the commas right.
    if (copies == 0) return writeUnknown(random, draw);
    var copy: u32 = 0;
    while (copy < copies) : (copy += 1) {
        if (copy > 0) draw.write(",");
        draw.string(random, claim_names[claim]);
        draw.space(random);
        draw.write(":");
        draw.space(random);
        if (fault == .mistyped) {
            draw.write(if (claim == 1) "[7]" else if (claim == 2 or claim == 6) "1.5" else "null");
        } else {
            writeValue(random, draw, claim, fault == .wrong and copy == 0);
        }
    }
    assert(copy == copies);
    assert(draw.len > 0);
}

fn writeValue(random: std.Random, draw: *Draw, claim: u32, wrong: bool) void {
    assert(claim < claim_names.len);
    const before = draw.len;
    var number: [24]u8 = undefined;
    switch (claim) {
        0 => draw.string(random, if (wrong)
            bad_issuers[random.uintLessThan(u32, bad_issuers.len)]
        else
            jwt.issuers[random.uintLessThan(u32, 2)]),
        1 => writeAudience(random, draw, wrong),
        2 => {
            const offset = random.intRangeAtMost(i64, 0, 1_000_000);
            const exp = if (wrong) now - offset else now + 1 + offset;
            draw.write(std.fmt.bufPrint(&number, "{d}", .{exp}) catch unreachable);
        },
        3 => if (wrong) {
            draw.string(random, bad_subjects[random.uintLessThan(u32, bad_subjects.len)]);
        } else {
            const digits = std.fmt.bufPrint(&number, "{d}", .{draw.character.id}) catch unreachable;
            var subject: [jwt.subject_prefix.len + 24]u8 = undefined;
            const text = std.fmt.bufPrint(&subject, "{s}{s}", .{ jwt.subject_prefix, digits }) catch unreachable;
            draw.string(random, text);
        },
        4 => draw.string(random, if (wrong) bad_names[random.uintLessThan(u32, bad_names.len)] else draw.character.nameSlice()),
        5 => draw.string(random, if (wrong) "a b" else draw.character.ownerHashSlice()),
        6 => {
            // Up to the skew past now passes, to the second; a second later is refused.
            const offset = random.intRangeAtMost(i64, 0, 1_000_000);
            const latest = now + cc.constants.sso_clock_skew_seconds;
            const nbf = if (wrong) latest + 1 + offset else latest - offset;
            draw.write(std.fmt.bufPrint(&number, "{d}", .{nbf}) catch unreachable);
        },
        else => draw.string(random, if (wrong) bad_parties[random.uintLessThan(u32, bad_parties.len)] else vectors.client_id),
    }
    assert(draw.len > before);
    assert(draw.len <= text_size);
}

/// An array holding the client ID and "EVE Online" among others; a wrong one lacks one.
fn writeAudience(random: std.Random, draw: *Draw, wrong: bool) void {
    // The last is longer than the checks' buffer for an audience.
    const members = [_][]const u8{ vectors.client_id, jwt.audience_eve, "other", "EVE Online ", vectors.client_id ++ vectors.client_id ++ "x" };
    const left_out: u32 = if (wrong) random.uintLessThan(u32, 2) else members.len;
    var order: [members.len]u32 = .{ 0, 1, 2, 3, 4 };
    random.shuffle(u32, &order);
    draw.write("[");
    var written: u32 = 0;
    for (order) |index| {
        if (index == left_out) continue;
        if (written > 0) draw.write(",");
        draw.space(random);
        draw.string(random, members[index]);
        written += 1;
    }
    draw.write("]");
    assert(written >= members.len - 1);
    assert(draw.len > 2);
}

/// An unknown member whose value is a drawn number of nested containers around a scalar.
fn writeUnknown(random: std.Random, draw: *Draw) void {
    const before = draw.len;
    draw.string(random, unknown_names[random.uintLessThan(u32, unknown_names.len)]);
    draw.write(":");
    const depth = random.uintAtMost(u32, depth_max + 1);
    if (depth > depth_max) draw.too_deep = true;
    var objects: u32 = 0;
    var level: u32 = 0;
    while (level < depth) : (level += 1) {
        const object = random.boolean();
        if (object) objects |= @as(u32, 1) << @intCast(level);
        draw.write(if (object) "{\"k\":" else "[");
    }
    draw.write(switch (random.uintLessThan(u32, 5)) {
        0 => "\"v\"",
        1 => "-0.5e+3",
        2 => "true",
        3 => "null",
        else => "12",
    });
    while (level > 0) : (level -= 1) {
        draw.write(if (((objects >> @intCast(level - 1)) & 1) == 1) "}" else "]");
    }
    assert(level == 0);
    assert(draw.len > before);
}

fn checkMutated(random: std.Random, counts: *Counts) Error!void {
    assert(counts.iterations < cc.constants.fuzz_iterations_max);
    var draw: Draw = .{};
    drawClaims(random, &draw);
    const drawn_len = draw.len;
    mutate(random, &draw.text, &draw.len);
    assert(draw.len + 1 >= drawn_len and draw.len <= drawn_len + 1);
    var character = untouched();
    jwt.parseClaims(draw.text[0..draw.len], vectors.client_id, now, &character) catch {
        if (!std.meta.eql(character, untouched())) return error.Mismatch;
        counts.mutated_refused += 1;
        return;
    };
    const name = character.nameSlice();
    const owner = character.ownerHashSlice();
    if (name[0] == ' ' or name[name.len - 1] == ' ') return error.Mismatch;
    for (name) |byte| if (byte < 0x20 or byte >= 0x7f) return error.Mismatch;
    for (owner) |byte| if (byte <= 0x20 or byte >= 0x7f) return error.Mismatch;
    if (character.id == 0) return error.Mismatch;
    counts.mutated_taken += 1;
}

/// Changes, drops or puts in one byte.
fn mutate(random: std.Random, text: []u8, len: *u32) void {
    assert(len.* > 0);
    assert(len.* < text.len);
    const at = random.uintLessThan(u32, len.*);
    switch (random.uintLessThan(u32, 3)) {
        // Never the same byte again, so the text always changes.
        0 => text[at] ^= random.intRangeAtMost(u8, 1, 255),
        1 => {
            @memmove(text[at .. len.* - 1], text[at + 1 .. len.*]);
            len.* -= 1;
        },
        else => {
            @memmove(text[at + 1 .. len.* + 1], text[at..len.*]);
            text[at] = random.int(u8);
            len.* += 1;
        },
    }
    assert(len.* > 0 or at == 0);
}

fn checkToken(random: std.Random, counts: *Counts) Error!void {
    assert(counts.iterations < cc.constants.fuzz_iterations_max);
    const keys = [_]jwt.Key{jwt.Key.init(vectors.key_id, vectors.modulus, vectors.exponent) catch return error.Mismatch};
    const source: []const u8 = if (random.boolean()) vectors.valid else vectors.escaped;
    var token: [jwt.token_size_max]u8 = undefined;
    @memcpy(token[0..source.len], source);
    var len: u32 = @intCast(source.len);
    var character = untouched();
    if (random.uintLessThan(u32, 8) == 0) {
        jwt.verify(token[0..len], &keys, vectors.client_id, now, &character) catch return error.Mismatch;
        counts.tokens_taken += 1;
        return;
    }
    mutate(random, &token, &len);
    assert(!std.mem.eql(u8, token[0..len], source));
    if (jwt.verify(token[0..len], &keys, vectors.client_id, now, &character)) |_| {
        return error.Mismatch;
    } else |_| {}
    if (!std.meta.eql(character, untouched())) return error.Mismatch;
    assert(len + 1 >= source.len);
    counts.tokens_refused += 1;
}

const Member = enum { alg, kid, typ, crit, unknown };

/// The header members drawn, in order: usually an algorithm and a key ID, sometimes a type,
/// a `crit`, unknown members and one member repeated.
fn drawMembers(random: std.Random, members: *[8]Member) u32 {
    var count: u32 = 0;
    if (random.uintLessThan(u32, 16) != 0) count = append(members, count, .alg);
    if (random.uintLessThan(u32, 16) != 0) count = append(members, count, .kid);
    if (random.boolean()) count = append(members, count, .typ);
    if (random.uintLessThan(u32, 16) == 0) count = append(members, count, .crit);
    const unknown = random.uintAtMost(u32, 2);
    var index: u32 = 0;
    while (index < unknown) : (index += 1) count = append(members, count, .unknown);
    // Each of the four named members at most once so far.
    assert(count <= 4 + unknown);
    if (count > 0 and random.uintLessThan(u32, 16) == 0) {
        count = append(members, count, members[random.uintLessThan(u32, count)]);
    }
    random.shuffle(Member, members[0..count]);
    // At most alg, kid, typ, crit, two unknown members and one repeat.
    assert(count <= 7);
    return count;
}

fn append(members: *[8]Member, count: u32, member: Member) u32 {
    assert(count < members.len);
    members[count] = member;
    assert(members[count] == member);
    return count + 1;
}

fn checkHeader(random: std.Random, counts: *Counts) Error!void {
    assert(counts.iterations < cc.constants.fuzz_iterations_max);
    var members: [8]Member = undefined;
    const count = drawMembers(random, &members);
    assert(count <= members.len);
    var draw: Draw = .{};
    var expected: ?jwt.Error = null;
    var seen: [5]bool = @splat(false);
    const algorithms = [_][]const u8{ "RS256", "RS256", "RS256", "none", "RS512", "rs256" };
    const key_ids = [_][]const u8{ vectors.key_id, "k1", "" };
    const types = [_][]const u8{ "JWT", "JWT", "JOSE" };
    draw.write("{");
    for (members[0..count], 0..) |member, index| {
        if (index > 0) draw.write(",");
        draw.space(random);
        const repeated = seen[@backingInt(member)];
        seen[@backingInt(member)] = true;
        const too_deep = draw.too_deep;
        var fault = false;
        if (member == .unknown) {
            writeUnknown(random, &draw);
            fault = draw.too_deep and !too_deep;
        } else {
            draw.string(random, @tagName(member));
            draw.write(":");
            const value = switch (member) {
                .alg => algorithms[random.uintLessThan(u32, algorithms.len)],
                .kid => key_ids[random.uintLessThan(u32, key_ids.len)],
                .typ => types[random.uintLessThan(u32, types.len)],
                else => "",
            };
            draw.string(random, value);
            fault = repeated or member == .crit or value.len == 0 or std.mem.eql(u8, value, "JOSE");
            if (expected == null and !fault and member == .alg and !std.mem.eql(u8, value, jwt.algorithm)) {
                expected = error.AlgorithmRefused;
            }
        }
        if (expected == null and fault) expected = error.HeaderInvalid;
    }
    draw.write("}");
    if (expected == null and !(seen[@backingInt(Member.alg)] and seen[@backingInt(Member.kid)])) {
        expected = error.HeaderInvalid;
    }
    try compareHeader(draw.text[0..draw.len], expected, counts);
}

fn compareHeader(text: []const u8, expected: ?jwt.Error, counts: *Counts) Error!void {
    assert(text.len >= 2);
    assert(text[0] == '{');
    const header = jwt.parseHeader(text) catch |err| {
        if (expected == null or err != expected.?) return error.Mismatch;
        if (err == error.AlgorithmRefused) counts.header_refused += 1 else counts.header_invalid += 1;
        return;
    };
    if (expected != null) return error.Mismatch;
    if (header.idSlice().len == 0) return error.Mismatch;
    counts.header_taken += 1;
}
