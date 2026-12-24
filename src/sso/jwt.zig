//! EVE SSO's access token (roadmap core 19): the only proof of who logged in.
//!
//! Job:
//!   Take the JWT EVE's token endpoint returns and trust nothing in it until it passes
//!   every check EVE documents: three base64url parts; a header naming RS256 (the only
//!   algorithm on the allow list) and a key ID; an RSASSA-PKCS1-v1_5 SHA-256 signature
//!   by the RSA-2048 key with that ID; then the claims: the issuer is EVE's login host,
//!   the audience holds both this app's client ID and "EVE Online", the token hasn't
//!   expired, the subject names a character, a `nbf` (not before) is no later than now
//!   plus `sso_clock_skew_seconds`, and an `azp` (authorized party) is this app's client
//!   ID. Only then return the character's ID, name and owner hash.
//!
//! Inputs:
//!   The token as text; EVE's signing keys, each built by `Key.init` from a JWK's `kid`,
//!   `n` and `e` (fetching EVE's key set comes with outgoing HTTPS); the client ID from
//!   the config; and the current time in Unix seconds from the I/O boundary's clock.
//!
//! Outputs:
//!   A `Character`, or a named error. Every way a token can be wrong is a named error,
//!   never a crash, and `character` is written only when every check passed.
//!
//! The header and claims are JSON, read by the bounded reader in json.zig. A member the
//! checks use may appear once; a second copy refuses the token, so two readers can never
//! disagree about which copy counts. A header with `crit` is refused, since no extension
//! is understood. The claims are checked in a fixed order: the JSON first, then issuer,
//! audience, expiry, subject, name, owner hash, not-before and authorized party; when two
//! are wrong the first one named. `nbf` and `azp` may be left out; the others may not.
//! `scp`, the scopes the token was granted, may be left out (a login that asked for none)
//! and may be one string or an array of strings; the scopes src/sso/scopes.zig knows are
//! kept as bits, and any other is ignored.
//!
//! Limits (src/constants.zig):
//!   sso_jwt_size_max, sso_jwt_keys_max, sso_jwt_key_id_size_max, sso_client_id_size_max,
//!   sso_character_name_size_max, sso_owner_hash_size_max, sso_clock_skew_seconds.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const constants = @import("../constants.zig");
const json = @import("json.zig");
const scopes = @import("scopes.zig");

const rsa = std.crypto.Certificate.rsa;
const Sha256 = std.crypto.hash.sha2.Sha256;
const base64 = std.base64.url_safe_no_pad.Decoder;

/// The one signing algorithm accepted.
pub const algorithm = "RS256";

/// The issuers EVE's tokens carry: the documented URL, and the bare host older tokens used.
pub const issuers = [_][]const u8{ "https://login.eveonline.com", "login.eveonline.com" };

/// The audience every EVE token carries besides the app's client ID.
pub const audience_eve = "EVE Online";

/// What a subject starts with; the character ID follows in decimal.
pub const subject_prefix = "CHARACTER:EVE:";

/// Bytes in an RSA-2048 modulus and signature: the only key size accepted.
pub const modulus_bytes: u32 = 256;

pub const token_size_max = constants.sso_jwt_size_max;
pub const keys_max = constants.sso_jwt_keys_max;
pub const key_id_size_max = constants.sso_jwt_key_id_size_max;
pub const name_size_max = constants.sso_character_name_size_max;
pub const owner_hash_size_max = constants.sso_owner_hash_size_max;
const client_id_size_max = constants.sso_client_id_size_max;
const clock_skew: i64 = constants.sso_clock_skew_seconds;

/// Room for a decoded header or claims: the most a token's base64 can decode to.
const decoded_size_max: u32 = token_size_max / 4 * 3 + 2;

/// Room for a member name or a short value the checks compare: a longer one matches none.
const short_size_max: u32 = 48;

comptime {
    assert(modulus_bytes == 2048 / 8);
    assert((base64.calcSizeUpperBound(token_size_max) catch unreachable) <= decoded_size_max);
    for (issuers) |issuer| assert(issuer.len <= short_size_max);
    assert(audience_eve.len <= client_id_size_max);
    assert(algorithm.len <= short_size_max);
    assert(issuers.len == 2);
    assert(subject_prefix.len + 20 <= short_size_max);
    // u8 lengths.
    assert(key_id_size_max <= 255 and name_size_max <= 255 and owner_hash_size_max <= 255);
    // The scratch value buffer also holds the short values the claims compare.
    assert(client_id_size_max >= short_size_max);
}

pub const Error = error{
    /// Longer than `token_size_max`.
    TokenTooLong,
    /// Not three non-empty base64url parts separated by dots.
    TokenMalformed,
    /// The header isn't a JSON object with a string `alg` and `kid` (and `typ` "JWT" if
    /// any), or names a member twice, or has `crit`.
    HeaderInvalid,
    /// The header names an algorithm other than RS256.
    AlgorithmRefused,
    /// No key handed in has the header's key ID.
    KeyUnknown,
    /// The signature isn't that key's RSASSA-PKCS1-v1_5 SHA-256 signature of the token.
    SignatureInvalid,
    /// The claims aren't a JSON object, name a checked claim twice, give one the wrong
    /// type, or leave one out.
    ClaimsInvalid,
    IssuerWrong,
    /// The audience lacks this app's client ID or "EVE Online".
    AudienceWrong,
    /// The token expired at or before the time given.
    Expired,
    /// The subject isn't "CHARACTER:EVE:" and a character ID.
    SubjectInvalid,
    /// The name is empty, too long, starts or ends with a space, or holds a byte outside
    /// printable ASCII.
    NameInvalid,
    /// The owner hash is empty, too long, or holds a byte outside printable ASCII.
    OwnerInvalid,
    /// `nbf` is later than the time given plus `sso_clock_skew_seconds`.
    NotYetValid,
    /// `azp` names a party other than this app's client ID.
    AuthorizedPartyWrong,
};

pub const KeyError = error{ KeyIdInvalid, ModulusInvalid, ExponentInvalid };

/// One of EVE's RSA signing keys.
pub const Key = struct {
    id: [key_id_size_max]u8,
    id_len: u8,
    public_key: rsa.PublicKey,

    /// A key from a JWK's `kid`, `n` and `e` (base64url, unpadded). Only RSA-2048 keys
    /// are taken, with an odd public exponent of at most four bytes.
    pub fn init(id: []const u8, modulus: []const u8, exponent: []const u8) KeyError!Key {
        if (id.len == 0 or id.len > key_id_size_max) return error.KeyIdInvalid;
        var modulus_raw: [modulus_bytes]u8 = undefined;
        if ((base64.calcSizeForSlice(modulus) catch 0) != modulus_bytes) return error.ModulusInvalid;
        base64.decode(&modulus_raw, modulus) catch return error.ModulusInvalid;
        if (modulus_raw[0] < 0x80) return error.ModulusInvalid;
        if ((modulus_raw[modulus_bytes - 1] & 1) == 0) return error.ModulusInvalid;
        var exponent_raw: [4]u8 = undefined;
        const exponent_len = base64.calcSizeForSlice(exponent) catch return error.ExponentInvalid;
        if (exponent_len == 0 or exponent_len > exponent_raw.len) return error.ExponentInvalid;
        base64.decode(exponent_raw[0..exponent_len], exponent) catch return error.ExponentInvalid;
        if (exponent_raw[0] == 0) return error.ExponentInvalid;
        const public_key = rsa.PublicKey.fromBytes(exponent_raw[0..exponent_len], &modulus_raw) catch
            return error.ExponentInvalid;
        var key: Key = .{ .id = undefined, .id_len = @intCast(id.len), .public_key = public_key };
        @memcpy(key.id[0..id.len], id);
        assert(key.public_key.n.bits() == 2048);
        assert(std.mem.eql(u8, key.idSlice(), id));
        return key;
    }

    pub fn idSlice(key: *const Key) []const u8 {
        assert(key.id_len > 0);
        assert(key.id_len <= key_id_size_max);
        return key.id[0..key.id_len];
    }
};

/// Who logged in, as the checked token says.
pub const Character = struct {
    id: u64,
    name: [name_size_max]u8,
    name_len: u8,
    owner_hash: [owner_hash_size_max]u8,
    owner_hash_len: u8,
    /// The known scopes the token's `scp` claim granted: what was granted, never what was
    /// asked for.
    scopes: scopes.Mask = 0,

    pub fn nameSlice(character: *const Character) []const u8 {
        assert(character.name_len > 0);
        assert(character.name_len <= name_size_max);
        return character.name[0..character.name_len];
    }

    pub fn ownerHashSlice(character: *const Character) []const u8 {
        assert(character.owner_hash_len > 0);
        assert(character.owner_hash_len <= owner_hash_size_max);
        return character.owner_hash[0..character.owner_hash_len];
    }
};

/// Every buffer a token is decoded into while it is checked. The functions that fill it
/// zero all of it before they return, on every path, so nothing read from the claims (the
/// character's ID, name and owner hash, the times) outlives the check on the stack. The
/// header's `alg` and `kid` are copied out by `parseHeader` and left: EVE publishes both.
const Scratch = struct {
    /// The decoded header, then the decoded claims.
    decoded: [decoded_size_max]u8,
    signature: [modulus_bytes]u8,
    /// A member name while it is matched.
    name: [short_size_max]u8,
    /// A string value while it is compared: issuer, subject, audience or authorized party.
    value: [client_id_size_max]u8,
    /// The claims as read, before the checks that compare them.
    claims: Claims,
    /// The character as read, copied out only when every check passed.
    result: Character,
};

/// Checks `token` against `keys`, `client_id` and the time `now` (Unix seconds); on
/// success writes who logged in to `character`, which is left untouched on any error.
pub fn verify(
    token: []const u8,
    keys: []const Key,
    client_id: []const u8,
    now: i64,
    character: *Character,
) Error!void {
    assert(keys.len <= keys_max);
    assert(client_id.len > 0 and client_id.len <= client_id_size_max);
    var scratch: Scratch = undefined;
    return verifyWith(token, keys, client_id, now, character, &scratch);
}

/// `verify`, decoding into `scratch`, which is all zero when this returns.
fn verifyWith(
    token: []const u8,
    keys: []const Key,
    client_id: []const u8,
    now: i64,
    character: *Character,
    scratch: *Scratch,
) Error!void {
    defer std.crypto.secureZero(u8, std.mem.asBytes(scratch));
    assert(keys.len <= keys_max);
    assert(client_id.len > 0 and client_id.len <= client_id_size_max);
    if (token.len > token_size_max) return error.TokenTooLong;
    const parts = try split(token);
    const header_text = decode(parts.header, &scratch.decoded) catch return error.HeaderInvalid;
    const header = try parseHeader(header_text);
    const key = findKey(keys, header.idSlice()) orelse return error.KeyUnknown;
    const signature = &scratch.signature;
    if ((base64.calcSizeForSlice(parts.signature) catch 0) != modulus_bytes) return error.SignatureInvalid;
    base64.decode(signature, parts.signature) catch return error.SignatureInvalid;
    rsa.PKCS1v1_5Signature.verify(modulus_bytes, signature, parts.signed, key.public_key, Sha256) catch
        return error.SignatureInvalid;
    const claims_text = decode(parts.claims, &scratch.decoded) catch return error.ClaimsInvalid;
    try parseClaimsWith(claims_text, client_id, now, character, scratch);
    assert(character.id > 0);
}

const Parts = struct {
    header: []const u8,
    claims: []const u8,
    signature: []const u8,
    /// The header, the dot and the claims: what the signature covers.
    signed: []const u8,
};

fn split(token: []const u8) Error!Parts {
    assert(token.len <= token_size_max);
    const first = std.mem.findScalar(u8, token, '.') orelse return error.TokenMalformed;
    const second_offset = std.mem.findScalar(u8, token[first + 1 ..], '.') orelse return error.TokenMalformed;
    const second = first + 1 + second_offset;
    if (std.mem.findScalar(u8, token[second + 1 ..], '.') != null) return error.TokenMalformed;
    const parts: Parts = .{
        .header = token[0..first],
        .claims = token[first + 1 .. second],
        .signature = token[second + 1 ..],
        .signed = token[0..second],
    };
    if (parts.header.len == 0 or parts.claims.len == 0 or parts.signature.len == 0) {
        return error.TokenMalformed;
    }
    assert(parts.signed.len == parts.header.len + 1 + parts.claims.len);
    assert(parts.signed.len < token.len);
    return parts;
}

/// Decodes one base64url part into `buffer`; the result must be UTF-8.
fn decode(part: []const u8, buffer: *[decoded_size_max]u8) error{Invalid}![]const u8 {
    assert(part.len > 0);
    assert(part.len <= token_size_max);
    const len = base64.calcSizeForSlice(part) catch return error.Invalid;
    assert(len <= decoded_size_max);
    base64.decode(buffer[0..len], part) catch return error.Invalid;
    if (!std.unicode.utf8ValidateSlice(buffer[0..len])) return error.Invalid;
    return buffer[0..len];
}

fn findKey(keys: []const Key, id: []const u8) ?*const Key {
    assert(keys.len <= keys_max);
    assert(id.len > 0);
    for (keys) |*key| {
        if (std.mem.eql(u8, key.idSlice(), id)) return key;
    }
    return null;
}

/// What the checks keep of a header: its key ID.
pub const Header = struct {
    id: [key_id_size_max]u8,
    id_len: u8,

    pub fn idSlice(header: *const Header) []const u8 {
        assert(header.id_len > 0);
        assert(header.id_len <= key_id_size_max);
        return header.id[0..header.id_len];
    }
};

/// Reads a decoded header: `alg` must be RS256, `kid` a key ID, `typ` (if any) "JWT".
pub fn parseHeader(text: []const u8) Error!Header {
    assert(text.len <= decoded_size_max);
    if (!std.unicode.utf8ValidateSlice(text)) return error.HeaderInvalid;
    var reader = json.Reader.init(text);
    var header: Header = .{ .id = undefined, .id_len = 0 };
    var seen_alg = false;
    var seen_typ = false;
    reader.objectBegin() catch return error.HeaderInvalid;
    var members: u32 = 0;
    while (members < text.len) : (members += 1) {
        var name_buffer: [short_size_max]u8 = undefined;
        const name_len = (reader.member(members == 0, &name_buffer) catch return error.HeaderInvalid) orelse break;
        const name = if (name_len <= short_size_max) name_buffer[0..name_len] else "";
        var value: [key_id_size_max]u8 = undefined;
        if (std.mem.eql(u8, name, "alg")) {
            if (seen_alg) return error.HeaderInvalid;
            seen_alg = true;
            const len = reader.string(&value) catch return error.HeaderInvalid;
            if (len != algorithm.len or !std.mem.eql(u8, value[0..len], algorithm)) return error.AlgorithmRefused;
        } else if (std.mem.eql(u8, name, "kid")) {
            if (header.id_len != 0) return error.HeaderInvalid;
            const len = reader.string(&value) catch return error.HeaderInvalid;
            if (len == 0 or len > key_id_size_max) return error.HeaderInvalid;
            header.id = value;
            header.id_len = @intCast(len);
        } else if (std.mem.eql(u8, name, "typ")) {
            if (seen_typ) return error.HeaderInvalid;
            seen_typ = true;
            const len = reader.string(&value) catch return error.HeaderInvalid;
            if (len != "JWT".len or !std.mem.eql(u8, value[0..len], "JWT")) return error.HeaderInvalid;
        } else if (std.mem.eql(u8, name, "crit")) {
            return error.HeaderInvalid;
        } else {
            reader.skip() catch return error.HeaderInvalid;
        }
    } else unreachable;
    reader.end() catch return error.HeaderInvalid;
    if (!seen_alg or header.id_len == 0) return error.HeaderInvalid;
    assert(header.id_len <= key_id_size_max);
    // Every member takes at least four bytes: two quotes, a colon and a value.
    assert(reader.at >= 4 * members);
    return header;
}

/// The checked claims as read, before the checks that compare them.
const Claims = struct {
    issuer_known: ?bool = null,
    audience_client: bool = false,
    audience_eve: bool = false,
    audience_seen: bool = false,
    expires: ?i64 = null,
    subject: ?u64 = null,
    subject_seen: bool = false,
    name_valid: ?bool = null,
    owner_valid: ?bool = null,
    scopes_seen: bool = false,
    not_before: ?i64 = null,
    /// Null when the token has no `azp`; otherwise whether it is the client ID.
    party_client: ?bool = null,
};

/// Reads decoded claims and checks them against `client_id` and `now`; on success writes
/// who logged in to `character`, which is left untouched on any error.
pub fn parseClaims(text: []const u8, client_id: []const u8, now: i64, character: *Character) Error!void {
    assert(text.len <= decoded_size_max);
    assert(client_id.len > 0 and client_id.len <= client_id_size_max);
    var scratch: Scratch = undefined;
    return parseClaimsWith(text, client_id, now, character, &scratch);
}

/// `parseClaims`, reading into `scratch` (whose `decoded` may hold `text`), which is all
/// zero when this returns.
fn parseClaimsWith(
    text: []const u8,
    client_id: []const u8,
    now: i64,
    character: *Character,
    scratch: *Scratch,
) Error!void {
    defer std.crypto.secureZero(u8, std.mem.asBytes(scratch));
    assert(text.len <= decoded_size_max);
    assert(client_id.len > 0 and client_id.len <= client_id_size_max);
    if (!std.unicode.utf8ValidateSlice(text)) return error.ClaimsInvalid;
    var reader = json.Reader.init(text);
    scratch.claims = .{};
    const claims = &scratch.claims;
    const result = &scratch.result;
    result.name_len = 0;
    result.owner_hash_len = 0;
    result.scopes = 0;
    reader.objectBegin() catch return error.ClaimsInvalid;
    var members: u32 = 0;
    while (members < text.len) : (members += 1) {
        const name_len = (reader.member(members == 0, &scratch.name) catch return error.ClaimsInvalid) orelse break;
        const name = if (name_len <= short_size_max) scratch.name[0..name_len] else "";
        claim(&reader, name, client_id, claims, scratch) catch |err| switch (err) {
            error.Syntax => return error.ClaimsInvalid,
            error.Duplicate => return error.ClaimsInvalid,
        };
    } else unreachable;
    reader.end() catch return error.ClaimsInvalid;
    try checkClaims(claims, now);
    result.id = claims.subject.?;
    assert(result.name_len > 0 and result.owner_hash_len > 0);
    assert(result.id > 0);
    assert(reader.at >= 4 * members);
    character.* = result.*;
}

/// Reads one member's value into `claims` (and the name and owner hash into the scratch
/// `result`), or skips it if the checks don't use it.
fn claim(
    reader: *json.Reader,
    name: []const u8,
    client_id: []const u8,
    claims: *Claims,
    scratch: *Scratch,
) error{ Syntax, Duplicate }!void {
    assert(client_id.len > 0);
    assert(reader.at > 0);
    const result = &scratch.result;
    if (std.mem.eql(u8, name, "iss")) {
        if (claims.issuer_known != null) return error.Duplicate;
        const value = scratch.value[0..short_size_max];
        const len = try reader.string(value);
        claims.issuer_known = len <= value.len and
            (std.mem.eql(u8, value[0..len], issuers[0]) or std.mem.eql(u8, value[0..len], issuers[1]));
    } else if (std.mem.eql(u8, name, "aud")) {
        if (claims.audience_seen) return error.Duplicate;
        claims.audience_seen = true;
        try audience(reader, client_id, claims, &scratch.value);
    } else if (std.mem.eql(u8, name, "exp")) {
        if (claims.expires != null) return error.Duplicate;
        claims.expires = try reader.integer();
    } else if (std.mem.eql(u8, name, "sub")) {
        if (claims.subject_seen) return error.Duplicate;
        claims.subject_seen = true;
        const value = scratch.value[0..short_size_max];
        const len = try reader.string(value);
        claims.subject = if (len <= value.len) subjectId(value[0..len]) else null;
    } else if (std.mem.eql(u8, name, "name")) {
        if (claims.name_valid != null) return error.Duplicate;
        const len = try reader.string(&result.name);
        claims.name_valid = len > 0 and len <= name_size_max and nameValid(result.name[0..len]);
        result.name_len = if (claims.name_valid.?) @intCast(len) else 0;
    } else if (std.mem.eql(u8, name, "nbf")) {
        if (claims.not_before != null) return error.Duplicate;
        claims.not_before = try reader.integer();
    } else if (std.mem.eql(u8, name, "azp")) {
        if (claims.party_client != null) return error.Duplicate;
        const value = &scratch.value;
        const len = try reader.string(value);
        claims.party_client = len <= value.len and std.mem.eql(u8, value[0..len], client_id);
    } else if (std.mem.eql(u8, name, "owner")) {
        if (claims.owner_valid != null) return error.Duplicate;
        const len = try reader.string(&result.owner_hash);
        claims.owner_valid = len > 0 and len <= owner_hash_size_max and ownerValid(result.owner_hash[0..len]);
        result.owner_hash_len = if (claims.owner_valid.?) @intCast(len) else 0;
    } else if (std.mem.eql(u8, name, "scp")) {
        if (claims.scopes_seen) return error.Duplicate;
        claims.scopes_seen = true;
        result.scopes = try grantedScopes(reader, &scratch.value);
    } else {
        try reader.skip();
    }
}

/// Reads `scp`: one string or an array of strings, keeping the bit of each scope the app
/// knows. A name too long for `value` is no scope the app knows.
fn grantedScopes(reader: *json.Reader, value: []u8) json.Error!scopes.Mask {
    assert(value.len >= constants.sso_scope_size_max);
    // A value follows the member's colon, so text is left to read.
    assert(reader.at < reader.text.len);
    const array = reader.atArray();
    if (array) try reader.arrayBegin();
    var mask: scopes.Mask = 0;
    assert(reader.at <= reader.text.len);
    var count: u32 = 0;
    while (count < reader.text.len) : (count += 1) {
        if (array and !try reader.element(count == 0)) break;
        if (!array and count == 1) break;
        const len = try reader.string(value);
        if (len > value.len) continue;
        mask |= scopes.bitOf(value[0..len]) orelse 0;
    } else unreachable;
    assert(mask & ~scopes.known == 0);
    assert(reader.at >= 2 * count);
    return mask;
}

/// Reads `aud`: one string or an array of strings, noting whether it holds this app's
/// client ID and "EVE Online".
fn audience(
    reader: *json.Reader,
    client_id: []const u8,
    claims: *Claims,
    value: *[client_id_size_max]u8,
) json.Error!void {
    assert(client_id.len > 0);
    assert(claims.audience_seen);
    const array = reader.atArray();
    if (array) try reader.arrayBegin();
    var count: u32 = 0;
    while (count < reader.text.len) : (count += 1) {
        if (array and !try reader.element(count == 0)) break;
        if (!array and count == 1) break;
        const len = try reader.string(value);
        if (len > value.len) continue;
        if (std.mem.eql(u8, value[0..len], client_id)) claims.audience_client = true;
        if (std.mem.eql(u8, value[0..len], audience_eve)) claims.audience_eve = true;
    } else unreachable;
    // Every string read takes at least its two quotes.
    assert(reader.at >= 2 * count);
}

/// The checks after reading, in the order the module comment names.
fn checkClaims(claims: *const Claims, now: i64) Error!void {
    assert(claims.audience_seen or !(claims.audience_client or claims.audience_eve));
    const issuer_known = claims.issuer_known orelse return error.ClaimsInvalid;
    const expires = claims.expires orelse return error.ClaimsInvalid;
    const name_valid = claims.name_valid orelse return error.ClaimsInvalid;
    const owner_valid = claims.owner_valid orelse return error.ClaimsInvalid;
    if (!claims.audience_seen or !claims.subject_seen) return error.ClaimsInvalid;
    if (!issuer_known) return error.IssuerWrong;
    if (!claims.audience_client or !claims.audience_eve) return error.AudienceWrong;
    if (expires <= now) return error.Expired;
    if (claims.subject == null) return error.SubjectInvalid;
    if (!name_valid) return error.NameInvalid;
    if (!owner_valid) return error.OwnerInvalid;
    if (claims.not_before) |not_before| {
        // The skew is small, so the sum can't overflow for any `now` a clock gives.
        assert(now <= std.math.maxInt(i64) - clock_skew);
        if (not_before > now + clock_skew) return error.NotYetValid;
    }
    if (claims.party_client) |party_client| {
        if (!party_client) return error.AuthorizedPartyWrong;
    }
    assert(claims.subject.? > 0);
}

/// The character ID in a subject: the prefix, then a decimal u64 above zero with no
/// leading zero; null for anything else.
pub fn subjectId(subject: []const u8) ?u64 {
    assert(subject.len <= short_size_max);
    if (!std.mem.startsWith(u8, subject, subject_prefix)) return null;
    const digits = subject[subject_prefix.len..];
    if (digits.len == 0 or digits.len > 20 or digits[0] == '0') return null;
    var id: u64 = 0;
    for (digits) |digit| {
        if (digit < '0' or digit > '9') return null;
        const scaled = std.math.mul(u64, id, 10) catch return null;
        id = std.math.add(u64, scaled, digit - '0') catch return null;
    }
    assert(id > 0);
    assert(subject.len > subject_prefix.len);
    return id;
}

/// EVE's character names are printable ASCII, never starting or ending with a space; a
/// name outside that (a control character, a direction override, any non-ASCII) is refused
/// before it can reach a page. Sessions check a stored name against the same rule.
pub fn nameValid(name: []const u8) bool {
    assert(name.len > 0);
    assert(name.len <= name_size_max);
    if (name[0] == ' ' or name[name.len - 1] == ' ') return false;
    for (name) |byte| {
        if (byte < 0x20 or byte >= 0x7f) return false;
    }
    return true;
}

/// An owner hash is printable ASCII without spaces.
pub fn ownerValid(owner: []const u8) bool {
    assert(owner.len > 0);
    assert(owner.len <= owner_hash_size_max);
    for (owner) |byte| {
        if (byte <= 0x20 or byte >= 0x7f) return false;
    }
    return true;
}

/// `text` written `count` times, for tests.
fn repeat(comptime text: []const u8, comptime count: usize) *const [text.len * count]u8 {
    const result = comptime written: {
        @setEvalBranchQuota(4 * count + 1000);
        var out: [text.len * count]u8 = undefined;
        for (0..count) |index| @memcpy(out[index * text.len ..][0..text.len], text);
        break :written out;
    };
    return &result;
}

const vectors = @import("jwt_vectors.zig");

fn testKeys() [2]Key {
    return .{
        Key.init(vectors.key_id, vectors.modulus, vectors.exponent) catch unreachable,
        Key.init("other", vectors.modulus_other, vectors.exponent) catch unreachable,
    };
}

/// A character whose every byte is 0xaa, to show a failed check wrote nothing.
fn untouched() Character {
    var character: Character = undefined;
    @memset(std.mem.asBytes(&character), 0xaa);
    return character;
}

test "jwt: a token shaped like EVE's passes and names its character" {
    const keys = testKeys();
    var character: Character = undefined;
    try verify(vectors.valid, &keys, vectors.client_id, vectors.now, &character);
    try testing.expectEqual(@as(u64, 2112625428), character.id);
    try testing.expectEqualStrings("Gewnthar Test", character.nameSlice());
    try testing.expectEqualStrings("8PmzCeTKb4VFUDrHLc/AeZXDSWM=", character.ownerHashSlice());
    // Its scp grants publicData, which the app doesn't know, and one skills scope.
    try testing.expectEqual(@as(scopes.Mask, 1), character.scopes);
    // The last second before expiry passes; the expiry itself doesn't.
    try verify(vectors.valid, &keys, vectors.client_id, vectors.now + 1199, &character);
    var kept = untouched();
    try testing.expectError(error.Expired, verify(vectors.valid, &keys, vectors.client_id, vectors.now + 1200, &kept));
    try testing.expectEqualSlices(u8, std.mem.asBytes(&untouched()), std.mem.asBytes(&kept));
}

test "jwt: escapes, spacing and an unknown nested claim are read" {
    const keys = testKeys();
    var character: Character = undefined;
    try verify(vectors.escaped, keys[0..1], vectors.client_id, vectors.now, &character);
    try testing.expectEqual(@as(u64, 90000001), character.id);
    try testing.expectEqualStrings("O'Neil-Smith A/b", character.nameSlice());
    try testing.expectEqualStrings("ab/cd=", character.ownerHashSlice());
    try testing.expectError(error.AudienceWrong, verify(vectors.escaped, keys[0..1], "another-client", vectors.now, &character));
}

test "jwt: the header's algorithm, key ID and the signing key must match" {
    const keys = testKeys();
    var character = untouched();
    try testing.expectError(error.AlgorithmRefused, verify(vectors.alg_rs512, &keys, vectors.client_id, vectors.now, &character));
    try testing.expectError(error.KeyUnknown, verify(vectors.kid_other, &keys, vectors.client_id, vectors.now, &character));
    try testing.expectError(error.SignatureInvalid, verify(vectors.other_key, &keys, vectors.client_id, vectors.now, &character));
    try testing.expectError(error.KeyUnknown, verify(vectors.valid, keys[1..], vectors.client_id, vectors.now, &character));
    try testing.expectEqualSlices(u8, std.mem.asBytes(&untouched()), std.mem.asBytes(&character));
}

test "jwt: every changed character of a token is refused" {
    const keys = testKeys();
    var token: [vectors.valid.len]u8 = vectors.valid.*;
    var character = untouched();
    var at: u32 = 0;
    // A stride keeps the test quick; it still lands in every part.
    while (at < token.len) : (at += 13) {
        const original = token[at];
        token[at] = if (original == 'A') 'B' else 'A';
        if (verify(&token, &keys, vectors.client_id, vectors.now, &character)) |_| {
            return error.TestUnexpectedResult;
        } else |_| {}
        token[at] = original;
    }
    try testing.expectEqualSlices(u8, std.mem.asBytes(&untouched()), std.mem.asBytes(&character));
    // The signature's last character carries spare bits; a non-canonical one is refused.
    token[token.len - 1] ^= 1;
    try testing.expectError(error.SignatureInvalid, verify(&token, &keys, vectors.client_id, vectors.now, &character));
}

test "jwt: a token must be three non-empty parts within the size limit" {
    const keys = testKeys();
    var character: Character = undefined;
    const malformed = [_][]const u8{ "", "abc", "a.b", "a.b.c.d", ".b.c", "a..c", "a.b.", "..", "a.b.c." };
    for (malformed) |token| {
        try testing.expectError(error.TokenMalformed, verify(token, &keys, vectors.client_id, vectors.now, &character));
    }
    const long = repeat("a", (token_size_max + 1));
    try testing.expectError(error.TokenTooLong, verify(long, &keys, vectors.client_id, vectors.now, &character));
    try testing.expectError(error.HeaderInvalid, verify("a=.b.c", &keys, vectors.client_id, vectors.now, &character));
    try testing.expectError(error.SignatureInvalid, verify("eyJhbGciOiJSUzI1NiIsImtpZCI6IkpXVC1TaWduYXR1cmUtS2V5In0.e30.AAAA", &keys, vectors.client_id, vectors.now, &character));
}

test "jwt: keys are RSA-2048 with a small odd exponent" {
    try testing.expectError(error.KeyIdInvalid, Key.init("", vectors.modulus, vectors.exponent));
    try testing.expectError(error.KeyIdInvalid, Key.init(repeat("k", (key_id_size_max + 1)), vectors.modulus, vectors.exponent));
    try testing.expectError(error.ModulusInvalid, Key.init("k", vectors.modulus[4..], vectors.exponent));
    try testing.expectError(error.ModulusInvalid, Key.init("k", vectors.modulus ++ "AAAA", vectors.exponent));
    // 256 bytes whose top bit is clear: a 2047-bit modulus.
    try testing.expectError(error.ModulusInvalid, Key.init("k", "AA" ++ vectors.modulus[2..], vectors.exponent));
    try testing.expectError(error.ModulusInvalid, Key.init("k", vectors.modulus[0 .. vectors.modulus.len - 1] ++ "=", vectors.exponent));
    const exponents = [_][]const u8{ "", "AAEAAQ", "AQAA", "AAAB", "AQABAQAB", "AQ" };
    for (exponents) |exponent| {
        try testing.expectError(error.ExponentInvalid, Key.init("k", vectors.modulus, exponent));
    }
    const key = try Key.init(repeat("k", key_id_size_max), vectors.modulus, "Aw");
    try testing.expectEqual(@as(usize, key_id_size_max), key.idSlice().len);
}

test "jwt: the header must name RS256 and a key ID, once each" {
    const header = try parseHeader("{\"typ\":\"JWT\",\"x\":[{}],\"kid\":\"k1\",\"alg\":\"RS256\"}");
    try testing.expectEqualStrings("k1", header.idSlice());
    _ = try parseHeader("{\"alg\":\"RS256\",\"kid\":\"" ++ repeat("k", key_id_size_max) ++ "\"}");
    const refused_algorithm = [_][]const u8{
        "{\"alg\":\"none\",\"kid\":\"k\"}",        "{\"alg\":\"HS256\",\"kid\":\"k\"}",
        "{\"alg\":\"RS256x\",\"kid\":\"k\"}",      "{\"alg\":\"rs256\",\"kid\":\"k\"}",
        "{\"alg\":\"" ++ repeat("R", 80) ++ "\"}",
    };
    for (refused_algorithm) |text| try testing.expectError(error.AlgorithmRefused, parseHeader(text));
    const invalid = [_][]const u8{
        "{\"kid\":\"k\"}",                                     "{\"alg\":\"RS256\"}",
        "{\"alg\":\"RS256\",\"kid\":\"\"}",                    "{\"alg\":\"RS256\",\"kid\":\"" ++ repeat("k", (key_id_size_max + 1)) ++ "\"}",
        "{\"alg\":\"RS256\",\"alg\":\"RS256\",\"kid\":\"k\"}", "{\"alg\":\"RS256\",\"kid\":\"k\",\"kid\":\"k\"}",
        "{\"alg\":\"RS256\",\"kid\":\"k\",\"typ\":\"JOSE\"}",  "{\"alg\":\"RS256\",\"kid\":\"k\",\"typ\":\"JWT\",\"typ\":\"JWT\"}",
        "{\"alg\":\"RS256\",\"kid\":\"k\",\"crit\":[]}",       "{\"alg\":256,\"kid\":\"k\"}",
        "{\"alg\":\"RS256\",\"kid\":7}",                       "[\"alg\"]",
        "{\"alg\":\"RS256\",\"kid\":\"k\"} x",                 "{\"alg\":\"RS256\",\"kid\":\"k\"",
        "{\"alg\":\"RS256\",\"kid\":\"\xff\"}",
    };
    for (invalid) |text| try testing.expectError(error.HeaderInvalid, parseHeader(text));
}

/// One claim's JSON for `claimsText`, or null to leave it out.
const Fields = struct {
    iss: ?[]const u8 = "\"https://login.eveonline.com\"",
    aud: ?[]const u8 = "[\"" ++ vectors.client_id ++ "\",\"EVE Online\"]",
    exp: ?[]const u8 = "1765000060",
    sub: ?[]const u8 = "\"CHARACTER:EVE:93265215\"",
    name: ?[]const u8 = "\"Pilot\"",
    owner: ?[]const u8 = "\"owner+hash/1=\"",
    extra: []const u8 = "",
};

fn claimsText(buffer: []u8, fields: Fields) []const u8 {
    const names = [_][]const u8{ "iss", "aud", "exp", "sub", "name", "owner" };
    const values = [_]?[]const u8{ fields.iss, fields.aud, fields.exp, fields.sub, fields.name, fields.owner };
    var writer: std.Io.Writer = .fixed(buffer);
    writer.writeAll("{\"scp\":[\"publicData\"]") catch unreachable;
    for (names, values) |name, value| {
        if (value) |text| writer.print(",\"{s}\":{s}", .{ name, text }) catch unreachable;
    }
    writer.print("{s}}}", .{fields.extra}) catch unreachable;
    return writer.buffered();
}

fn expectClaims(expected: Error, fields: Fields) !void {
    var buffer: [1024]u8 = undefined;
    var character = untouched();
    try testing.expectError(expected, parseClaims(claimsText(&buffer, fields), vectors.client_id, vectors.now, &character));
    try testing.expectEqualSlices(u8, std.mem.asBytes(&untouched()), std.mem.asBytes(&character));
}

/// Claims that pass every check, with `scp` as given (or left out when null).
fn claimsWithScopes(buffer: []u8, scp: ?[]const u8) []const u8 {
    const text = claimsText(buffer, .{});
    const prefix = "{\"scp\":[\"publicData\"],";
    assert(std.mem.startsWith(u8, text, prefix));
    var rest: [1024]u8 = undefined;
    const tail = rest[0 .. text.len - prefix.len];
    @memcpy(tail, text[prefix.len..]);
    var writer: std.Io.Writer = .fixed(buffer);
    writer.writeAll("{") catch unreachable;
    if (scp) |value| writer.print("\"scp\":{s},", .{value}) catch unreachable;
    writer.writeAll(tail) catch unreachable;
    return writer.buffered();
}

test "jwt: the granted scopes are read from scp, one string or a list, unknown ones ignored" {
    var buffer: [1024]u8 = undefined;
    var character: Character = undefined;
    const cases = [_]struct { scp: ?[]const u8, mask: scopes.Mask }{
        .{ .scp = null, .mask = 0 },
        .{ .scp = "\"publicData\"", .mask = 0 },
        .{ .scp = "\"esi-skills.read_skills.v1\"", .mask = 0b1 },
        .{ .scp = "[]", .mask = 0 },
        .{ .scp = "[\"esi-wallet.read_character_wallet.v1\",\"publicData\",\"esi-skills.read_skillqueue.v1\"]", .mask = 0b10010 },
        .{ .scp = "[\"esi-skills.read_skills.v1\",\"esi-skills.read_skills.v1\"]", .mask = 0b1 },
        .{ .scp = "[\"" ++ repeat("x", 200) ++ "\",\"esi-location.read_location.v1\"]", .mask = 0b100 },
    };
    for (cases) |case| {
        character.scopes = 0xff;
        try parseClaims(claimsWithScopes(&buffer, case.scp), vectors.client_id, vectors.now, &character);
        try testing.expectEqual(case.mask, character.scopes);
    }
    const refused = [_][]const u8{ "7", "[7]", "{}", "[\"a\",]" };
    for (refused) |scp| {
        var kept = untouched();
        try testing.expectError(error.ClaimsInvalid, parseClaims(claimsWithScopes(&buffer, scp), vectors.client_id, vectors.now, &kept));
    }
    // A second scp refuses the token, as any checked claim named twice does.
    try expectClaims(error.ClaimsInvalid, .{ .extra = ",\"scp\":\"esi-skills.read_skills.v1\"" });
}

test "jwt: claims pass with every check met" {
    var buffer: [1024]u8 = undefined;
    var character: Character = undefined;
    try parseClaims(claimsText(&buffer, .{}), vectors.client_id, vectors.now, &character);
    try testing.expectEqual(@as(u64, 93265215), character.id);
    try testing.expectEqualStrings("Pilot", character.nameSlice());
    try testing.expectEqualStrings("owner+hash/1=", character.ownerHashSlice());
    const name_longest = "\"" ++ repeat("n", name_size_max) ++ "\"";
    const owner_longest = "\"" ++ repeat("o", owner_hash_size_max) ++ "\"";
    try parseClaims(claimsText(&buffer, .{
        .iss = "\"login.eveonline.com\"",
        .aud = "[\"other\", \"EVE Online\", \"" ++ vectors.client_id ++ "\", \"" ++ repeat("x", 80) ++ "\"]",
        .sub = "\"CHARACTER:EVE:18446744073709551615\"",
        .name = name_longest,
        .owner = owner_longest,
        .extra = ",\"iss2\":{\"exp\":0},\"exp_\":null",
    }), vectors.client_id, vectors.now, &character);
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), character.id);
    try testing.expectEqual(@as(usize, name_size_max), character.nameSlice().len);
}

test "jwt: a missing, repeated or mistyped claim is refused" {
    try expectClaims(error.ClaimsInvalid, .{ .iss = null });
    try expectClaims(error.ClaimsInvalid, .{ .aud = null });
    try expectClaims(error.ClaimsInvalid, .{ .exp = null });
    try expectClaims(error.ClaimsInvalid, .{ .sub = null });
    try expectClaims(error.ClaimsInvalid, .{ .name = null });
    try expectClaims(error.ClaimsInvalid, .{ .owner = null });
    const repeats = [_][]const u8{
        ",\"iss\":\"https://login.eveonline.com\"", ",\"aud\":\"EVE Online\"", ",\"exp\":1765000060",
        ",\"sub\":\"CHARACTER:EVE:1\"",             ",\"name\":\"Pilot\"",     ",\"owner\":\"o\"",
    };
    for (repeats) |extra| try expectClaims(error.ClaimsInvalid, .{ .extra = extra });
    try expectClaims(error.ClaimsInvalid, .{ .iss = "7" });
    try expectClaims(error.ClaimsInvalid, .{ .aud = "[\"EVE Online\", 7]" });
    try expectClaims(error.ClaimsInvalid, .{ .aud = "{}" });
    try expectClaims(error.ClaimsInvalid, .{ .exp = "1765000060.0" });
    try expectClaims(error.ClaimsInvalid, .{ .exp = "1.76500006e9" });
    try expectClaims(error.ClaimsInvalid, .{ .exp = "\"1765000060\"" });
    try expectClaims(error.ClaimsInvalid, .{ .sub = "93265215" });
    try expectClaims(error.ClaimsInvalid, .{ .name = "null" });
    try expectClaims(error.ClaimsInvalid, .{ .owner = "[\"o\"]" });
    try expectClaims(error.ClaimsInvalid, .{ .name = "\"\\ud800\"" });
    try expectClaims(error.ClaimsInvalid, .{ .extra = ",\"deep\":" ++ repeat("[", (json.depth_max + 1)) ++ repeat("]", (json.depth_max + 1)) });
}

test "jwt: each claim check refuses with its own error" {
    try expectClaims(error.IssuerWrong, .{ .iss = "\"https://login.eveonline.com/\"" });
    try expectClaims(error.IssuerWrong, .{ .iss = "\"http://login.eveonline.com\"" });
    try expectClaims(error.IssuerWrong, .{ .iss = "\"" ++ repeat("h", 40) ++ "\"" });
    try expectClaims(error.AudienceWrong, .{ .aud = "\"EVE Online\"" });
    try expectClaims(error.AudienceWrong, .{ .aud = "\"" ++ vectors.client_id ++ "\"" });
    try expectClaims(error.AudienceWrong, .{ .aud = "[\"" ++ vectors.client_id ++ "\"]" });
    try expectClaims(error.AudienceWrong, .{ .aud = "[\"EVE Online\", \"" ++ vectors.client_id ++ "x\"]" });
    try expectClaims(error.AudienceWrong, .{ .aud = "[]" });
    try expectClaims(error.Expired, .{ .exp = "1765000000" });
    try expectClaims(error.Expired, .{ .exp = "-1" });
    const skew = constants.sso_clock_skew_seconds;
    try expectClaims(error.NotYetValid, .{ .extra = std.fmt.comptimePrint(",\"nbf\":{d}", .{vectors.now + skew + 1}) });
    try expectClaims(error.NotYetValid, .{ .extra = ",\"nbf\":9223372036854775807" });
    try expectClaims(error.AuthorizedPartyWrong, .{ .extra = ",\"azp\":\"other\"" });
    try expectClaims(error.AuthorizedPartyWrong, .{ .extra = ",\"azp\":\"" ++ vectors.client_id ++ "x\"" });
    try expectClaims(error.AuthorizedPartyWrong, .{ .extra = ",\"azp\":\"" ++ repeat("c", client_id_size_max + 1) ++ "\"" });
    try expectClaims(error.AuthorizedPartyWrong, .{ .extra = ",\"azp\":\"\"" });
    const subjects = [_][]const u8{
        "\"CHARACTER:EVE:\"",                          "\"CHARACTER:EVE:0\"",  "\"CHARACTER:EVE:0123\"",
        "\"CHARACTER:EVE:18446744073709551616\"",      "\"CHARACTER:EVE:1a\"", "\"CHARACTER:EVE:+1\"",
        "\"CORPORATION:EVE:98000001\"",                "\"character:eve:1\"",  "\"CHARACTER:EVE:1_0\"",
        "\"CHARACTER:EVE:" ++ repeat("1", 30) ++ "\"",
    };
    for (subjects) |sub| try expectClaims(error.SubjectInvalid, .{ .sub = sub });
    try expectClaims(error.NameInvalid, .{ .name = "\"\"" });
    try expectClaims(error.NameInvalid, .{ .name = "\"a\\u0007b\"" });
    try expectClaims(error.NameInvalid, .{ .name = "\"a\\nb\"" });
    try expectClaims(error.NameInvalid, .{ .name = "\"\x7f\"" });
    try expectClaims(error.NameInvalid, .{ .name = "\"\xc3\xa9\"" });
    try expectClaims(error.NameInvalid, .{ .name = "\"a\\u202eb\"" });
    try expectClaims(error.NameInvalid, .{ .name = "\"a\\u0085b\"" });
    try expectClaims(error.NameInvalid, .{ .name = "\" \"" });
    try expectClaims(error.NameInvalid, .{ .name = "\" a\"" });
    try expectClaims(error.NameInvalid, .{ .name = "\"a \"" });
    try expectClaims(error.NameInvalid, .{ .name = "\"" ++ repeat("n", (name_size_max + 1)) ++ "\"" });
    try expectClaims(error.OwnerInvalid, .{ .owner = "\"\"" });
    try expectClaims(error.OwnerInvalid, .{ .owner = "\"a b\"" });
    try expectClaims(error.OwnerInvalid, .{ .owner = "\"\xc3\xa9\"" });
    try expectClaims(error.OwnerInvalid, .{ .owner = "\"" ++ repeat("o", (owner_hash_size_max + 1)) ++ "\"" });
}

test "jwt: nbf and azp may be left out, and pass when met" {
    var buffer: [1024]u8 = undefined;
    var character: Character = undefined;
    const skew = constants.sso_clock_skew_seconds;
    const passing = [_][]const u8{
        "",
        std.fmt.comptimePrint(",\"nbf\":{d}", .{vectors.now + skew}),
        std.fmt.comptimePrint(",\"nbf\":{d}", .{vectors.now}),
        ",\"nbf\":-9223372036854775808",
        ",\"azp\":\"" ++ vectors.client_id ++ "\"",
        std.fmt.comptimePrint(",\"azp\":\"{s}\",\"nbf\":{d}", .{ vectors.client_id, vectors.now - 5 }),
    };
    for (passing) |extra| {
        try parseClaims(claimsText(&buffer, .{ .extra = extra }), vectors.client_id, vectors.now, &character);
        try testing.expectEqual(@as(u64, 93265215), character.id);
    }
    // Twice, or of the wrong type, they are refused like any other checked claim.
    const invalid = [_][]const u8{
        ",\"nbf\":1,\"nbf\":1", ",\"azp\":\"" ++ vectors.client_id ++ "\",\"azp\":\"x\"",
        ",\"nbf\":\"1\"",       ",\"nbf\":1.5",
        ",\"azp\":null",        ",\"azp\":[\"" ++ vectors.client_id ++ "\"]",
    };
    for (invalid) |extra| try expectClaims(error.ClaimsInvalid, .{ .extra = extra });
    // They come last in the checks' order.
    try expectClaims(error.OwnerInvalid, .{ .owner = "\"\"", .extra = ",\"nbf\":9223372036854775807" });
    try expectClaims(error.NotYetValid, .{ .extra = ",\"azp\":\"x\",\"nbf\":9223372036854775807" });
}

test "jwt: when two claims are wrong the earlier check names the error" {
    try expectClaims(error.ClaimsInvalid, .{ .iss = "\"x\"", .owner = null });
    try expectClaims(error.IssuerWrong, .{ .iss = "\"x\"", .aud = "[]" });
    try expectClaims(error.AudienceWrong, .{ .aud = "[]", .exp = "0" });
    try expectClaims(error.Expired, .{ .exp = "0", .sub = "\"x\"" });
    try expectClaims(error.SubjectInvalid, .{ .sub = "\"x\"", .name = "\"\"" });
    try expectClaims(error.NameInvalid, .{ .name = "\"\"", .owner = "\"\"" });
}

test "jwt: claims must be one UTF-8 JSON object" {
    var character = untouched();
    const refused = [_][]const u8{ "", "[]", "{", "{}", "{} {}", "{\"name\":\"\xff\"}", "\"x\"" };
    for (refused) |text| {
        try testing.expectError(error.ClaimsInvalid, parseClaims(text, vectors.client_id, vectors.now, &character));
    }
    try testing.expectEqualSlices(u8, std.mem.asBytes(&untouched()), std.mem.asBytes(&character));
}

/// A scratch whose every byte is 0xaa, so a test sees whether the wipe reached all of it.
fn scratchFilled() Scratch {
    var scratch: Scratch = undefined;
    @memset(std.mem.asBytes(&scratch), 0xaa);
    return scratch;
}

fn expectWiped(scratch: *const Scratch) !void {
    try testing.expect(std.mem.allEqual(u8, std.mem.asBytes(scratch), 0));
}

test "jwt: verify leaves no decoded part of the token behind, passed or refused" {
    const keys = testKeys();
    var scratch = scratchFilled();
    var character: Character = undefined;
    try verifyWith(vectors.valid, &keys, vectors.client_id, vectors.now, &character, &scratch);
    try testing.expectEqualStrings("Gewnthar Test", character.nameSlice());
    try expectWiped(&scratch);
    var header_buffer: [token_size_max]u8 = undefined;
    const Case = struct { token: []const u8, client_id: []const u8 = vectors.client_id, now: i64 = vectors.now, expected: Error };
    const cases = [_]Case{
        .{ .token = repeat("a", (token_size_max + 1)), .expected = error.TokenTooLong },
        .{ .token = "a.b", .expected = error.TokenMalformed },
        .{ .token = "a=.b.c", .expected = error.HeaderInvalid },
        .{ .token = swapPart(&header_buffer, 0, "{\"kid\":\"nobody\"}"), .expected = error.HeaderInvalid },
        .{ .token = vectors.alg_rs512, .expected = error.AlgorithmRefused },
        .{ .token = vectors.kid_other, .expected = error.KeyUnknown },
        .{ .token = vectors.other_key, .expected = error.SignatureInvalid },
        .{ .token = "eyJhbGciOiJSUzI1NiIsImtpZCI6IkpXVC1TaWduYXR1cmUtS2V5In0.e30.AAAA", .expected = error.SignatureInvalid },
        .{ .token = vectors.valid, .now = vectors.now + 1200, .expected = error.Expired },
        .{ .token = vectors.escaped, .client_id = "another-client", .expected = error.AudienceWrong },
    };
    for (cases) |case| {
        scratch = scratchFilled();
        var kept = untouched();
        try testing.expectError(case.expected, verifyWith(case.token, &keys, case.client_id, case.now, &kept, &scratch));
        try expectWiped(&scratch);
        try testing.expectEqualSlices(u8, std.mem.asBytes(&untouched()), std.mem.asBytes(&kept));
    }
}

test "jwt: reading claims leaves no name, owner hash or value behind" {
    var buffer: [1024]u8 = undefined;
    var scratch = scratchFilled();
    var character: Character = undefined;
    const azp = ",\"azp\":\"" ++ vectors.client_id ++ "\"";
    try parseClaimsWith(claimsText(&buffer, .{ .extra = azp }), vectors.client_id, vectors.now, &character, &scratch);
    try testing.expectEqualStrings("Pilot", character.nameSlice());
    try expectWiped(&scratch);
    const refused = [_]struct { fields: Fields, expected: Error }{
        .{ .fields = .{ .iss = "\"x\"" }, .expected = error.IssuerWrong },
        .{ .fields = .{ .sub = "\"CHARACTER:EVE:0\"" }, .expected = error.SubjectInvalid },
        .{ .fields = .{ .name = "\"\"" }, .expected = error.NameInvalid },
        .{ .fields = .{ .owner = "\"a b\"" }, .expected = error.OwnerInvalid },
        .{ .fields = .{ .extra = ",\"nbf\":9223372036854775807" }, .expected = error.NotYetValid },
        .{ .fields = .{ .name = "\"\xff\"" }, .expected = error.ClaimsInvalid },
        .{ .fields = .{ .exp = "[" }, .expected = error.ClaimsInvalid },
        .{ .fields = .{ .exp = "0" }, .expected = error.Expired },
        .{ .fields = .{ .extra = ",\"azp\":\"other\"" }, .expected = error.AuthorizedPartyWrong },
        .{ .fields = .{ .extra = ",\"name\":\"Pilot\"" }, .expected = error.ClaimsInvalid },
    };
    for (refused) |case| {
        scratch = scratchFilled();
        var kept = untouched();
        const text = claimsText(&buffer, case.fields);
        try testing.expectError(case.expected, parseClaimsWith(text, vectors.client_id, vectors.now, &kept, &scratch));
        try expectWiped(&scratch);
        try testing.expectEqualSlices(u8, std.mem.asBytes(&untouched()), std.mem.asBytes(&kept));
    }
}

/// `vectors.valid` with one part swapped for `replacement`'s base64url.
fn swapPart(buffer: []u8, part: u32, replacement: []const u8) []const u8 {
    assert(part < 3);
    assert(buffer.len >= token_size_max);
    var parts = std.mem.splitScalar(u8, vectors.valid, '.');
    var len: u32 = 0;
    var index: u32 = 0;
    while (parts.next()) |original| : (index += 1) {
        if (index > 0) {
            buffer[len] = '.';
            len += 1;
        }
        if (index == part) {
            const encoded = std.base64.url_safe_no_pad.Encoder.encode(buffer[len..], replacement);
            len += @intCast(encoded.len);
        } else {
            @memcpy(buffer[len..][0..original.len], original);
            len += @intCast(original.len);
        }
    }
    return buffer[0..len];
}

test "jwt: the header is checked before the key, and the signature before the claims" {
    const keys = testKeys();
    var character = untouched();
    var buffer: [token_size_max]u8 = undefined;
    // No algorithm and an unknown key: the header's own fault is named.
    const header_and_key = swapPart(&buffer, 0, "{\"kid\":\"nobody\"}");
    try testing.expectError(error.HeaderInvalid, verify(header_and_key, &keys, vectors.client_id, vectors.now, &character));
    // Claims that are expired and malformed under the original signature: the signature is
    // named, so no claim is read from unsigned bytes.
    const claims_and_signature = swapPart(&buffer, 1, "{\"exp\":0,");
    try testing.expectError(error.SignatureInvalid, verify(claims_and_signature, &keys, vectors.client_id, vectors.now, &character));
    // A signature at or above the modulus.
    const all_ones: [modulus_bytes]u8 = @splat(0xff);
    const high = swapPart(&buffer, 2, &all_ones);
    try testing.expectError(error.SignatureInvalid, verify(high, &keys, vectors.client_id, vectors.now, &character));
    try testing.expectEqualSlices(u8, std.mem.asBytes(&untouched()), std.mem.asBytes(&character));
}

test "jwt: a header or claim member repeated through an escape is still a repeat" {
    try testing.expectError(error.HeaderInvalid, parseHeader("{\"alg\":\"RS256\",\"\\u0061lg\":\"none\",\"kid\":\"k\"}"));
    try testing.expectError(error.HeaderInvalid, parseHeader("{\"kid\":\"k\",\"alg\":\"RS256\",\"ki\\u0064\":\"j\"}"));
    try expectClaims(error.ClaimsInvalid, .{ .extra = ",\"\\u0069ss\":\"login.eveonline.com\"" });
    try expectClaims(error.ClaimsInvalid, .{ .extra = ",\"su\\u0062\":\"CHARACTER:EVE:1\"" });
}

test "jwt: a key with an even modulus is refused as a modulus fault" {
    var raw: [modulus_bytes]u8 = undefined;
    try std.base64.url_safe_no_pad.Decoder.decode(&raw, vectors.modulus);
    raw[modulus_bytes - 1] &= 0xfe;
    var even: [vectors.modulus.len]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&even, &raw);
    try testing.expectError(error.ModulusInvalid, Key.init("k", &even, vectors.exponent));
}
