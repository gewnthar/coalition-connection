//! EVE's token endpoint: the parts of a request to it, and the checks on its reply, shared
//! by the login's code exchange (src/live/login.zig) and a stored token's refresh
//! (src/tokens/refresh.zig).
//!
//! Job:
//!   Write a request's fixed head and its Basic authorization, and read a reply's body: the
//!   access token and the refresh token of a 200, or whether a 400 is EVE's
//!   `invalid_grant`. Nothing here does I/O.
//!
//! Inputs:
//!   The application's client ID and secret; a reply's body, which is EVE's, read from the
//!   network, so every check on it is a named error or a false, never an assertion.
//!
//! Outputs:
//!   Bytes in the caller's buffers. The caller wipes every buffer that held a secret.
//!
//! Limits (src/constants.zig):
//!   sso_client_id_size_max, sso_client_secret_size_max, sso_token_reply_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const json = @import("json.zig");

const client_id_size_max = constants.sso_client_id_size_max;
const secret_size_max = constants.sso_client_secret_size_max;
pub const reply_size_max = constants.sso_token_reply_size_max;

/// Bytes of the Basic authorization's value: "Basic " and base64 of "id:secret".
pub const basic_size_max = "Basic ".len +
    std.base64.standard.Encoder.calcSize(client_id_size_max + 1 + secret_size_max);

/// A request up to its Authorization value, and from there up to the body's length.
pub const head = "POST /v2/oauth/token HTTP/1.1\r\n" ++
    "Host: login.eveonline.com\r\n" ++
    "Authorization: ";
pub const fields = "\r\nContent-Type: application/x-www-form-urlencoded\r\n" ++
    "Accept: application/json\r\n" ++
    "User-Agent: coalition-connection\r\n" ++
    "Connection: close\r\n" ++
    "Content-Length: ";

/// The two tokens' lengths in a 200's body, each at least 1.
pub const Tokens = struct { access_len: u32, refresh_len: u32 };

pub const ReplyError = error{TokenReplyInvalid};

/// Writes "Basic " and base64 of "id:secret" (RFC 6749, section 2.3.1: both are unreserved
/// characters only, so form-encoding leaves them as they are); returns the length.
pub fn writeBasic(buffer: *[basic_size_max]u8, client_id: []const u8, secret: []const u8) u32 {
    assert(client_id.len > 0 and client_id.len <= client_id_size_max);
    assert(secret.len > 0 and secret.len <= secret_size_max);
    var plain: [client_id_size_max + 1 + secret_size_max]u8 = undefined;
    defer std.crypto.secureZero(u8, &plain);
    @memcpy(plain[0..client_id.len], client_id);
    plain[client_id.len] = ':';
    @memcpy(plain[client_id.len + 1 ..][0..secret.len], secret);
    const plain_len = client_id.len + 1 + secret.len;
    buffer[0.."Basic ".len].* = "Basic ".*;
    const encoded = std.base64.standard.Encoder.encode(buffer["Basic ".len..], plain[0..plain_len]);
    const len: u32 = @intCast("Basic ".len + encoded.len);
    assert(len <= basic_size_max);
    return len;
}

/// The token reply's `access_token`, copied into `access`, and its `refresh_token`, into
/// `refresh`. Each must be there once, a non-empty string that fits. On an error either
/// buffer may hold part of a token: the caller wipes both.
pub fn tokenFields(body: []const u8, access: []u8, refresh: []u8) ReplyError!Tokens {
    assert(body.len <= reply_size_max);
    assert(access.len > 0 and refresh.len > 0);
    if (!std.unicode.utf8ValidateSlice(body)) return error.TokenReplyInvalid;
    var reader: json.Reader = .init(body);
    reader.objectBegin() catch return error.TokenReplyInvalid;
    var found: Tokens = .{ .access_len = 0, .refresh_len = 0 };
    var first = true;
    var members: u32 = 0;
    var name: ["refresh_token".len + 1]u8 = undefined;
    while (reader.member(first, &name) catch return error.TokenReplyInvalid) |name_len| : (members += 1) {
        assert(members <= body.len);
        first = false;
        const named = if (name_len <= name.len) name[0..name_len] else "";
        const is_access = std.mem.eql(u8, named, "access_token");
        if (!is_access and !std.mem.eql(u8, named, "refresh_token")) {
            reader.skip() catch return error.TokenReplyInvalid;
            continue;
        }
        const out = if (is_access) access else refresh;
        const seen = if (is_access) found.access_len != 0 else found.refresh_len != 0;
        if (seen or !reader.atString()) return error.TokenReplyInvalid;
        const len = reader.string(out) catch return error.TokenReplyInvalid;
        if (len == 0 or len > out.len) return error.TokenReplyInvalid;
        if (is_access) found.access_len = len else found.refresh_len = len;
    }
    reader.end() catch return error.TokenReplyInvalid;
    if (found.access_len == 0 or found.refresh_len == 0) return error.TokenReplyInvalid;
    assert(found.access_len <= access.len and found.refresh_len <= refresh.len);
    return found;
}

/// Whether a 400's body is EVE's `invalid_grant` (RFC 6749, section 5.2): the grant was
/// revoked, expired, or isn't this application's. Any other body, readable or not, is
/// false, so only EVE saying so ends a grant.
pub fn isInvalidGrant(body: []const u8) bool {
    assert(body.len <= reply_size_max);
    if (!std.unicode.utf8ValidateSlice(body)) return false;
    var reader: json.Reader = .init(body);
    reader.objectBegin() catch return false;
    var verdict = false;
    var seen = false;
    var first = true;
    var members: u32 = 0;
    var name: ["error".len + 1]u8 = undefined;
    while (reader.member(first, &name) catch return false) |name_len| : (members += 1) {
        assert(members <= body.len);
        first = false;
        if (name_len != "error".len or !std.mem.eql(u8, name[0..name_len], "error")) {
            reader.skip() catch return false;
            continue;
        }
        if (seen or !reader.atString()) return false;
        seen = true;
        var value: ["invalid_grant".len + 1]u8 = undefined;
        const len = reader.string(&value) catch return false;
        verdict = len == "invalid_grant".len and std.mem.eql(u8, value[0..len], "invalid_grant");
    }
    reader.end() catch return false;
    assert(!verdict or seen);
    return verdict;
}

/// RFC 3986's unreserved characters: the only bytes a form value carries as they are, and
/// the only ones a client ID or secret may hold.
pub fn isUnreserved(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or byte == '_' or byte == '~';
}

const testing = std.testing;

test "token endpoint: the reply must hold one non-empty access token and one refresh token" {
    var access: [64]u8 = undefined;
    var refresh: [constants.token_size_max]u8 = undefined;
    const got = try tokenFields("{\"refresh_token\":\"r1\",\"x\":[1],\"access_token\":\"a.b.c\"}", &access, &refresh);
    try testing.expectEqualStrings("a.b.c", access[0..got.access_len]);
    try testing.expectEqualStrings("r1", refresh[0..got.refresh_len]);
    const refused = [_][]const u8{
        "{\"access_token\":\"a\"}",
        "{\"refresh_token\":\"r\"}",
        "{\"access_token\":\"a\",\"refresh_token\":\"\"}",
        "{\"access_token\":\"\",\"refresh_token\":\"r\"}",
        "{\"access_token\":\"a\",\"refresh_token\":\"r\",\"refresh_token\":\"s\"}",
        "{\"access_token\":\"a\",\"access_token\":\"b\",\"refresh_token\":\"r\"}",
        "{\"access_token\":\"a\",\"refresh_token\":7}",
        // Names at and past the name buffer's length are other members, skipped.
        "{\"access_token\":\"a\",\"refresh_tokenX\":\"r\"}",
        "{\"access_token\":\"a\",\"refresh_tokens_and_more\":\"r\"}",
        "{\"access_token\":\"a\",\"refresh_token\":\"" ++ &@as([constants.token_size_max + 1]u8, @splat('r')) ++ "\"}",
        "{\"access_token\":\"a\",\"refresh_token\":\"r\"",
        "\xff",
    };
    for (refused) |body| {
        try testing.expectError(error.TokenReplyInvalid, tokenFields(body, &access, &refresh));
    }
}

test "token endpoint: only an error member of exactly invalid_grant ends a grant" {
    try testing.expect(isInvalidGrant("{\"error\":\"invalid_grant\"}"));
    try testing.expect(isInvalidGrant("{\"error_description\":\"Token revoked\",\"error\":\"invalid_grant\",\"n\":[1]}"));
    const not = [_][]const u8{
        "",
        "{}",
        "{\"error\":\"invalid_request\"}",
        "{\"error\":\"invalid_grant_x\"}",
        "{\"error\":\"invalid_gran\"}",
        "{\"error\":7}",
        "{\"errors\":\"invalid_grant\"}",
        "{\"error\":\"invalid_grant\",\"error\":\"invalid_grant\"}",
        "{\"error\":\"invalid_grant\"",
        "[\"invalid_grant\"]",
        "\xff",
    };
    for (not) |body| try testing.expect(!isInvalidGrant(body));
}

test "token endpoint: Basic is base64 of the ID, a colon and the secret" {
    var buffer: [basic_size_max]u8 = undefined;
    const len = writeBasic(&buffer, "id", "secret");
    try testing.expectEqualStrings("Basic aWQ6c2VjcmV0", buffer[0..len]);
}
