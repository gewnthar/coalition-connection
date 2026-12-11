//! The EVE SSO authorization redirect (roadmap core 17): the URL every login starts at.
//!
//! Job:
//!   Build EVE SSO v2's authorization URL for one login: response_type=code, the
//!   configured client ID and callback URL, the scopes asked for, a fresh `state`, and a
//!   PKCE challenge (RFC 7636, method S256). Return the URL together with the two values
//!   the callback must check: the state EVE sends back, and the verifier the token
//!   exchange sends.
//!
//! Inputs:
//!   `Settings`, checked once at startup by `Settings.init`; the scopes; a random source
//!   with the I/O boundary's `randomBytes` method (the OS's CSPRNG in the server, a seeded
//!   one in tests); and a buffer of `sso_authorize_url_size_max` bytes for the URL.
//!
//! Outputs:
//!   An `Authorization`, or a named error: the random source failed, or a scope is not a
//!   valid OAuth scope token. Where the state and verifier are kept until the callback is
//!   the session's choice; no route serves this URL yet.
//!
//! The state and the verifier are each 32 random bytes as unpadded base64url (43
//! characters), the length RFC 7636 recommends. The challenge is the SHA-256 of the
//! verifier's characters, also unpadded base64url. Every parameter value is
//! percent-encoded, leaving only RFC 3986's unreserved characters as they are.
//!
//! Limits (src/constants.zig):
//!   sso_client_id_size_max, sso_callback_url_size_max, sso_scopes_max,
//!   sso_scope_size_max, sso_authorize_url_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const io = @import("../io/root.zig");

const base64 = std.base64.url_safe_no_pad.Encoder;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// EVE SSO v2's authorization endpoint.
pub const endpoint = "https://login.eveonline.com/v2/oauth/authorize";

/// Random bytes behind the state and behind the verifier.
pub const token_bytes: u32 = 32;

/// Characters in the state, the verifier and the challenge.
pub const token_len: u32 = base64.calcSize(token_bytes);

const url_size_max = constants.sso_authorize_url_size_max;

/// The URL's text that holds no configured value: the endpoint, the parameter names and
/// separators, the encoded spaces' room aside, and the state and challenge.
const fixed_text_len = (endpoint ++ "?response_type=code&redirect_uri=" ++ "&client_id=" ++
    "&scope=" ++ "&state=" ++ "&code_challenge=" ++ "&code_challenge_method=S256").len +
    2 * token_len;

comptime {
    // RFC 7636 allows a verifier of 43 to 128 characters.
    assert(token_len == 43);
    assert(Sha256.digest_length == token_bytes);
    assert(token_bytes <= constants.io_random_bytes_max);
    // sso_authorize_url_size_max sets aside 256 bytes for the fixed text.
    assert(fixed_text_len <= 256);
    assert(constants.sso_scopes_max > 0 and constants.sso_scope_size_max > 0);
}

pub const SettingsError = error{
    /// The client ID is the empty string.
    ClientIdEmpty,
    /// The client ID is longer than `sso_client_id_size_max`.
    ClientIdTooLong,
    /// The client ID holds a character other than a letter, a digit, `-`, `.`, `_` or `~`.
    ClientIdInvalid,
    /// The callback URL is longer than `sso_callback_url_size_max`.
    CallbackUrlTooLong,
    /// The callback URL doesn't start with `https://`, so the code would cross the network
    /// in the clear. The scheme must be written in lower case.
    CallbackUrlNotHttps,
    /// The callback URL holds a space, a control character or a byte outside ASCII.
    CallbackUrlInvalid,
    /// The callback URL has a fragment (`#`), which OAuth 2.0 forbids in a redirect URI.
    CallbackUrlHasFragment,
    /// The callback URL names no host, or puts user information (`@`) before it.
    CallbackUrlBadHost,
};

pub const ScopeError = error{
    /// More scopes than `sso_scopes_max`.
    TooManyScopes,
    /// A scope is the empty string.
    ScopeEmpty,
    /// A scope is longer than `sso_scope_size_max`.
    ScopeTooLong,
    /// A scope holds a character an OAuth scope token can't: a space, `"`, `\`, a control
    /// character or a byte outside ASCII.
    ScopeInvalid,
};

pub const Error = ScopeError || io.RandomError;

/// The application's EVE SSO registration. The slices point at the config's memory, which
/// lives as long as the server.
pub const Settings = struct {
    client_id: []const u8,
    callback_url: []const u8,

    /// Checks both values, so a bad config stops the server before it serves a login.
    pub fn init(client_id: []const u8, callback_url: []const u8) SettingsError!Settings {
        try checkClientId(client_id);
        try checkCallbackUrl(callback_url);
        const settings: Settings = .{ .client_id = client_id, .callback_url = callback_url };
        assert(settings.valid());
        // A host follows the scheme.
        assert(settings.callback_url.len > "https://".len);
        return settings;
    }

    /// Whether `init` would accept these values: a `Settings` built some other way is a bug.
    fn valid(self: *const Settings) bool {
        assert(self.client_id.len <= std.math.maxInt(u32));
        assert(self.callback_url.len <= std.math.maxInt(u32));
        checkClientId(self.client_id) catch return false;
        checkCallbackUrl(self.callback_url) catch return false;
        return true;
    }
};

/// One login's start: the URL to send the browser to, and what its callback checks.
pub const Authorization = struct {
    /// Must come back unchanged in the callback's `state` parameter.
    state: [token_len]u8,
    /// Secret until the token exchange sends it as `code_verifier`.
    verifier: [token_len]u8,
    /// The authorization URL, a slice of the caller's buffer.
    url: []const u8,
};

/// Builds one login's authorization URL in `url_buffer`, drawing the state and the
/// verifier from `random`. `Random` has the I/O boundary's `randomBytes` method.
pub fn authorize(
    comptime Random: type,
    random: *Random,
    settings: *const Settings,
    scopes: []const []const u8,
    url_buffer: *[url_size_max]u8,
) Error!Authorization {
    comptime assert(@TypeOf(Random.randomBytes) == fn (*Random, []u8) io.RandomError!void);
    assert(settings.valid());
    assert(scopes.len <= std.math.maxInt(u32));
    try checkScopes(scopes);

    var result: Authorization = undefined;
    try drawToken(Random, random, &result.state);
    drawToken(Random, random, &result.verifier) catch |err| {
        @memset(&result.state, 0);
        return err;
    };
    const challenge = challengeFor(&result.verifier);
    result.url = writeUrl(settings, scopes, &result.state, &challenge, url_buffer);
    assert(std.mem.startsWith(u8, result.url, endpoint ++ "?"));
    assert(result.url.len >= fixed_text_len - "&scope=".len);
    return result;
}

/// The authorization URL for a login whose state and verifier were drawn already: the
/// same bytes `authorize` wrote when it drew them. The login keeps only the two tokens
/// while it waits, and writes its redirect from them.
pub fn urlFor(
    settings: *const Settings,
    scopes: []const []const u8,
    state: *const [token_len]u8,
    verifier: *const [token_len]u8,
    url_buffer: *[url_size_max]u8,
) ScopeError![]const u8 {
    assert(settings.valid());
    assert(!std.mem.eql(u8, state, verifier)); // Two draws of 32 random bytes.
    try checkScopes(scopes);
    const challenge = challengeFor(verifier);
    const url = writeUrl(settings, scopes, state, &challenge, url_buffer);
    assert(std.mem.startsWith(u8, url, endpoint ++ "?"));
    return url;
}

fn checkClientId(client_id: []const u8) SettingsError!void {
    if (client_id.len == 0) return error.ClientIdEmpty;
    if (client_id.len > constants.sso_client_id_size_max) return error.ClientIdTooLong;
    var checked: u32 = 0;
    for (client_id) |byte| {
        if (!isUnreserved(byte)) return error.ClientIdInvalid;
        checked += 1;
    }
    assert(checked == client_id.len);
    assert(checked <= constants.sso_client_id_size_max);
}

fn checkCallbackUrl(url: []const u8) SettingsError!void {
    const scheme = "https://";
    if (url.len > constants.sso_callback_url_size_max) return error.CallbackUrlTooLong;
    if (!std.mem.startsWith(u8, url, scheme)) return error.CallbackUrlNotHttps;
    var authority_end: usize = url.len;
    for (url, 0..) |byte, index| {
        if (byte <= 0x20 or byte >= 0x7f) return error.CallbackUrlInvalid;
        if (byte == '#') return error.CallbackUrlHasFragment;
        if (index >= scheme.len and authority_end == url.len and (byte == '/' or byte == '?')) {
            authority_end = index;
        }
    }
    assert(authority_end >= scheme.len and authority_end <= url.len);
    const authority = url[scheme.len..authority_end];
    if (authority.len == 0 or authority[0] == ':') return error.CallbackUrlBadHost;
    if (std.mem.findScalar(u8, authority, '@') != null) return error.CallbackUrlBadHost;
    assert(authority.len > 0);
}

fn checkScopes(scopes: []const []const u8) ScopeError!void {
    if (scopes.len > constants.sso_scopes_max) return error.TooManyScopes;
    var checked: u32 = 0;
    for (scopes) |scope| {
        if (scope.len == 0) return error.ScopeEmpty;
        if (scope.len > constants.sso_scope_size_max) return error.ScopeTooLong;
        for (scope) |byte| {
            if (!isScopeChar(byte)) return error.ScopeInvalid;
        }
        checked += 1;
    }
    assert(checked == scopes.len);
    assert(checked <= constants.sso_scopes_max);
}

/// RFC 6749's scope-token characters: %x21, %x23-5B and %x5D-7E.
fn isScopeChar(byte: u8) bool {
    return byte == 0x21 or (byte >= 0x23 and byte <= 0x5b) or (byte >= 0x5d and byte <= 0x7e);
}

/// RFC 3986's unreserved characters, which percent-encoding leaves as they are.
fn isUnreserved(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or byte == '_' or byte == '~';
}

/// Draws one state or verifier: 32 random bytes as unpadded base64url. On an error the
/// token is zeroed.
pub fn drawToken(comptime Random: type, random: *Random, token: *[token_len]u8) io.RandomError!void {
    var bytes: [token_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &bytes);
    random.randomBytes(&bytes) catch |err| {
        @memset(token, 0);
        return err;
    };
    const encoded = base64.encode(token, &bytes);
    assert(encoded.len == token_len);
    assert(encoded.ptr == token);
}

/// RFC 7636's S256 challenge: the SHA-256 of the verifier's characters, unpadded base64url.
fn challengeFor(verifier: *const [token_len]u8) [token_len]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(verifier, &digest, .{});
    var challenge: [token_len]u8 = undefined;
    const encoded = base64.encode(&challenge, &digest);
    assert(encoded.len == token_len);
    assert(!std.mem.eql(u8, &challenge, verifier));
    return challenge;
}

fn writeUrl(
    settings: *const Settings,
    scopes: []const []const u8,
    state: *const [token_len]u8,
    challenge: *const [token_len]u8,
    buffer: *[url_size_max]u8,
) []const u8 {
    assert(settings.client_id.len > 0);
    assert(scopes.len <= constants.sso_scopes_max);
    var cursor: Cursor = .{ .buffer = buffer };
    cursor.append(endpoint ++ "?response_type=code&redirect_uri=");
    cursor.appendEncoded(settings.callback_url);
    cursor.append("&client_id=");
    cursor.appendEncoded(settings.client_id);
    if (scopes.len > 0) {
        cursor.append("&scope=");
        for (scopes, 0..) |scope, index| {
            if (index > 0) cursor.append("%20");
            cursor.appendEncoded(scope);
        }
    }
    cursor.append("&state=");
    cursor.appendEncoded(state);
    cursor.append("&code_challenge=");
    cursor.appendEncoded(challenge);
    cursor.append("&code_challenge_method=S256");
    assert(std.mem.endsWith(u8, buffer[0..cursor.len], "&code_challenge_method=S256"));
    return buffer[0..cursor.len];
}

/// Appends to a fixed buffer. The buffer holds the worst case, so running out is a bug.
const Cursor = struct {
    buffer: []u8,
    len: u32 = 0,

    fn append(self: *Cursor, bytes: []const u8) void {
        assert(self.len <= self.buffer.len);
        assert(bytes.len <= self.buffer.len - self.len);
        @memcpy(self.buffer[self.len..][0..bytes.len], bytes);
        self.len += @intCast(bytes.len);
    }

    /// Appends `bytes` percent-encoded: unreserved characters as they are, every other
    /// byte as `%` and two upper-case hex digits.
    fn appendEncoded(self: *Cursor, bytes: []const u8) void {
        const len_before = self.len;
        assert(3 * bytes.len <= self.buffer.len - len_before);
        for (bytes) |byte| {
            if (isUnreserved(byte)) {
                self.append(&.{byte});
            } else {
                const hex = "0123456789ABCDEF";
                self.append(&.{ '%', hex[byte >> 4], hex[byte & 0x0f] });
            }
        }
        assert(self.len - len_before >= bytes.len);
        assert(self.len - len_before <= 3 * bytes.len);
    }
};

// ---- Tests ---------------------------------------------------------------------------

const testing = std.testing;

/// A seeded random source, standing in for the OS's CSPRNG.
const SeededRandom = struct {
    prng: std.Random.DefaultPrng,

    pub fn randomBytes(self: *SeededRandom, buffer: []u8) io.RandomError!void {
        assert(buffer.len > 0);
        assert(buffer.len <= constants.io_random_bytes_max);
        self.prng.random().bytes(buffer);
    }
};

/// Hands out fixed draws in order, then fails once the draws run out.
const FixedRandom = struct {
    draws: []const [token_bytes]u8,
    taken: u32 = 0,

    pub fn randomBytes(self: *FixedRandom, buffer: []u8) io.RandomError!void {
        assert(buffer.len == token_bytes);
        assert(self.taken <= self.draws.len);
        if (self.taken == self.draws.len) return error.RandomUnavailable;
        @memcpy(buffer, &self.draws[self.taken]);
        self.taken += 1;
    }
};

const test_settings_client_id = "0123456789abcdef0123456789abcdef";
const test_settings_callback = "https://auth.example.org/sso/callback";

/// RFC 7636 appendix B's 32 verifier bytes.
const rfc7636_verifier_bytes = [token_bytes]u8{
    116, 24,  223, 180, 151, 153, 224, 37,  79, 250, 96, 125, 216, 173, 187, 186,
    22,  212, 37,  77,  105, 214, 191, 240, 91, 88,  5,  88,  83,  132, 141, 121,
};

/// The value of `name` in `url`'s query, percent-decoded into `out`.
fn queryValue(url: []const u8, name: []const u8, out: []u8) error{InvalidCharacter}!?[]const u8 {
    assert(name.len > 0);
    assert(out.len >= url.len);
    const query_start = (std.mem.findScalar(u8, url, '?') orelse return null) + 1;
    var pairs = std.mem.splitScalar(u8, url[query_start..], '&');
    while (pairs.next()) |pair| {
        const equals = std.mem.findScalar(u8, pair, '=') orelse return null;
        if (!std.mem.eql(u8, pair[0..equals], name)) continue;
        return try percentDecode(pair[equals + 1 ..], out);
    }
    return null;
}

/// Decodes `%XX` escapes; the tests only decode what `authorize` wrote.
fn percentDecode(encoded: []const u8, out: []u8) error{InvalidCharacter}![]const u8 {
    assert(out.len >= encoded.len);
    var read: usize = 0;
    var written: usize = 0;
    while (read < encoded.len) : (written += 1) {
        if (encoded[read] == '%') {
            if (encoded.len - read < 3) return error.InvalidCharacter;
            const high = try std.fmt.charToDigit(encoded[read + 1], 16);
            const low = try std.fmt.charToDigit(encoded[read + 2], 16);
            out[written] = (high << 4) | low;
            read += 3;
        } else {
            out[written] = encoded[read];
            read += 1;
        }
    }
    assert(written <= read);
    return out[0..written];
}

test "sso authorize: RFC 7636 appendix B's verifier and challenge" {
    var random: FixedRandom = .{ .draws = &.{ @splat(7), rfc7636_verifier_bytes } };
    const settings = try Settings.init(test_settings_client_id, test_settings_callback);
    var buffer: [url_size_max]u8 = undefined;
    const login = try authorize(FixedRandom, &random, &settings, &.{"publicData"}, &buffer);
    try testing.expectEqualStrings("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", &login.verifier);
    var decoded: [url_size_max]u8 = undefined;
    const challenge = (try queryValue(login.url, "code_challenge", &decoded)).?;
    try testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", challenge);
    try testing.expectEqualStrings("S256", (try queryValue(login.url, "code_challenge_method", &decoded)).?);
    try testing.expectEqualStrings(&login.state, (try queryValue(login.url, "state", &decoded)).?);
}

test "sso authorize: the whole URL, in order" {
    var random: FixedRandom = .{ .draws = &.{ @splat(0), rfc7636_verifier_bytes } };
    const settings = try Settings.init("abc~123", "https://auth.example.org/cb");
    var buffer: [url_size_max]u8 = undefined;
    const scopes: []const []const u8 = &.{ "publicData", "esi-skills.read_skills.v1" };
    const login = try authorize(FixedRandom, &random, &settings, scopes, &buffer);
    try testing.expectEqualStrings("https://login.eveonline.com/v2/oauth/authorize" ++
        "?response_type=code&redirect_uri=https%3A%2F%2Fauth.example.org%2Fcb&client_id=abc~123" ++
        "&scope=publicData%20esi-skills.read_skills.v1" ++
        "&state=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" ++
        "&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM&code_challenge_method=S256", login.url);
    try testing.expectEqual(@as(u32, 2), random.taken);
}

test "sso authorize: every parameter is percent-encoded and decodes back" {
    var random: SeededRandom = .{ .prng = .init(1) };
    const callback = "https://auth.example.org:8443/sso/cb?x=1&y=a~b%20c+d";
    const settings = try Settings.init("Ab-._~9", callback);
    var buffer: [url_size_max]u8 = undefined;
    const scopes: []const []const u8 = &.{ "publicData", "a&b=c+d%e", "!$'()*,/:;<>?@[]^`{|}" };
    const login = try authorize(SeededRandom, &random, &settings, scopes, &buffer);
    // Only unreserved characters, `%XX` escapes and the query's own separators remain.
    const query = login.url[endpoint.len + 1 ..];
    for (query, 0..) |byte, index| {
        const escape = byte == '%' and std.ascii.isHex(query[index + 1]) and std.ascii.isHex(query[index + 2]);
        try testing.expect(isUnreserved(byte) or byte == '&' or byte == '=' or escape);
    }
    var decoded: [url_size_max]u8 = undefined;
    try testing.expectEqualStrings("code", (try queryValue(login.url, "response_type", &decoded)).?);
    try testing.expectEqualStrings(callback, (try queryValue(login.url, "redirect_uri", &decoded)).?);
    try testing.expectEqualStrings("Ab-._~9", (try queryValue(login.url, "client_id", &decoded)).?);
    try testing.expectEqualStrings(
        "publicData a&b=c+d%e !$'()*,/:;<>?@[]^`{|}",
        (try queryValue(login.url, "scope", &decoded)).?,
    );
    try testing.expectEqualStrings(&login.state, (try queryValue(login.url, "state", &decoded)).?);
    const challenge = challengeFor(&login.verifier);
    try testing.expectEqualStrings(&challenge, (try queryValue(login.url, "code_challenge", &decoded)).?);
}

test "sso authorize: no scopes leaves the scope parameter out" {
    var random: SeededRandom = .{ .prng = .init(2) };
    const settings = try Settings.init(test_settings_client_id, test_settings_callback);
    var buffer: [url_size_max]u8 = undefined;
    const login = try authorize(SeededRandom, &random, &settings, &.{}, &buffer);
    var decoded: [url_size_max]u8 = undefined;
    try testing.expect((try queryValue(login.url, "scope", &decoded)) == null);
    try testing.expect(std.mem.find(u8, login.url, "scope") == null);
    try testing.expect((try queryValue(login.url, "state", &decoded)) != null);
}

test "sso authorize: states differ across many seeded draws" {
    const draws = 512;
    var states: [draws][token_len]u8 = undefined;
    var random: SeededRandom = .{ .prng = .init(0x5eed) };
    const settings = try Settings.init(test_settings_client_id, test_settings_callback);
    var buffer: [url_size_max]u8 = undefined;
    for (&states) |*state| {
        const login = try authorize(SeededRandom, &random, &settings, &.{}, &buffer);
        try testing.expect(!std.mem.eql(u8, &login.state, &login.verifier));
        state.* = login.state;
    }
    std.mem.sortUnstable([token_len]u8, &states, {}, struct {
        fn lessThan(_: void, a: [token_len]u8, b: [token_len]u8) bool {
            return std.mem.order(u8, &a, &b) == .lt;
        }
    }.lessThan);
    for (states[1..], states[0 .. draws - 1]) |state, previous| {
        try testing.expect(!std.mem.eql(u8, &state, &previous));
    }
}

test "sso authorize: a failed draw returns RandomUnavailable" {
    const settings = try Settings.init(test_settings_client_id, test_settings_callback);
    var buffer: [url_size_max]u8 = undefined;
    var none: FixedRandom = .{ .draws = &.{} };
    try testing.expectError(error.RandomUnavailable, authorize(FixedRandom, &none, &settings, &.{}, &buffer));
    var one: FixedRandom = .{ .draws = &.{@splat(1)} };
    try testing.expectError(error.RandomUnavailable, authorize(FixedRandom, &one, &settings, &.{}, &buffer));
    try testing.expectEqual(@as(u32, 1), one.taken);
}

test "sso authorize: bad scopes are refused before any draw" {
    const settings = try Settings.init(test_settings_client_id, test_settings_callback);
    var buffer: [url_size_max]u8 = undefined;
    var random: FixedRandom = .{ .draws = &.{} };
    const too_many: [constants.sso_scopes_max + 1][]const u8 = @splat("publicData");
    var too_many_one_empty = too_many;
    too_many_one_empty[0] = "";
    const long: [constants.sso_scope_size_max + 1]u8 = @splat('a');
    const cases = [_]struct { scopes: []const []const u8, expected: ScopeError }{
        .{ .scopes = &too_many, .expected = error.TooManyScopes },
        .{ .scopes = &too_many_one_empty, .expected = error.TooManyScopes },
        .{ .scopes = &.{ "publicData", "" }, .expected = error.ScopeEmpty },
        .{ .scopes = &.{&long}, .expected = error.ScopeTooLong },
        .{ .scopes = &.{"a b"}, .expected = error.ScopeInvalid },
        .{ .scopes = &.{"a\"b"}, .expected = error.ScopeInvalid },
        .{ .scopes = &.{"a\\b"}, .expected = error.ScopeInvalid },
        .{ .scopes = &.{"a\x7fb"}, .expected = error.ScopeInvalid },
        .{ .scopes = &.{"caf\xc3\xa9"}, .expected = error.ScopeInvalid },
    };
    for (cases) |case| {
        try testing.expectError(case.expected, authorize(FixedRandom, &random, &settings, case.scopes, &buffer));
    }
    try testing.expectEqual(@as(u32, 0), random.taken);
    const longest: [constants.sso_scope_size_max]u8 = @splat('a');
    try checkScopes(too_many[0..constants.sso_scopes_max]);
    try checkScopes(&.{&longest});
}

test "sso settings: a callback that isn't https is refused" {
    const id = test_settings_client_id;
    const long: [constants.sso_callback_url_size_max + 1]u8 = @splat('a');
    const cases = [_]struct { url: []const u8, expected: SettingsError }{
        .{ .url = "http://auth.example.org/cb", .expected = error.CallbackUrlNotHttps },
        .{ .url = "HTTPS://auth.example.org/cb", .expected = error.CallbackUrlNotHttps },
        .{ .url = "", .expected = error.CallbackUrlNotHttps },
        .{ .url = "auth.example.org/cb", .expected = error.CallbackUrlNotHttps },
        .{ .url = "https:/auth.example.org/cb", .expected = error.CallbackUrlNotHttps },
        .{ .url = &long, .expected = error.CallbackUrlTooLong },
        .{ .url = "https://auth.example.org/c b", .expected = error.CallbackUrlInvalid },
        .{ .url = "https://auth.example.org/cb\n", .expected = error.CallbackUrlInvalid },
        .{ .url = "https://auth.example.org/caf\xc3\xa9", .expected = error.CallbackUrlInvalid },
        .{ .url = "https://auth.example.org/cb#top", .expected = error.CallbackUrlHasFragment },
        .{ .url = "https://", .expected = error.CallbackUrlBadHost },
        .{ .url = "https:///cb", .expected = error.CallbackUrlBadHost },
        .{ .url = "https://?x=1", .expected = error.CallbackUrlBadHost },
        .{ .url = "https://:443/cb", .expected = error.CallbackUrlBadHost },
        .{ .url = "https://evil@auth.example.org/cb", .expected = error.CallbackUrlBadHost },
    };
    for (cases) |case| {
        try testing.expectError(case.expected, Settings.init(id, case.url));
    }
    _ = try Settings.init(id, "https://auth.example.org");
    _ = try Settings.init(id, "https://auth.example.org:8443/cb?next=/x@y");
    var longest: [constants.sso_callback_url_size_max]u8 = @splat('a');
    @memcpy(longest[0.."https://".len], "https://");
    _ = try Settings.init(id, &longest);
}

test "sso settings: a bad client ID is refused" {
    const callback = test_settings_callback;
    const long: [constants.sso_client_id_size_max + 1]u8 = @splat('a');
    const longest: [constants.sso_client_id_size_max]u8 = @splat('a');
    try testing.expectError(error.ClientIdEmpty, Settings.init("", callback));
    try testing.expectError(error.ClientIdTooLong, Settings.init(&long, callback));
    try testing.expectError(error.ClientIdInvalid, Settings.init("abc&def", callback));
    try testing.expectError(error.ClientIdInvalid, Settings.init("abc def", callback));
    try testing.expectError(error.ClientIdInvalid, Settings.init("abc%20", callback));
    _ = try Settings.init(&longest, callback);
}

test "sso authorize: the worst case fits the buffer" {
    var callback: [constants.sso_callback_url_size_max]u8 = @splat('%');
    @memcpy(callback[0.."https://a".len], "https://a");
    const client_id: [constants.sso_client_id_size_max]u8 = @splat('a');
    const scope: [constants.sso_scope_size_max]u8 = @splat('%');
    const scopes: [constants.sso_scopes_max][]const u8 = @splat(&scope);
    const settings = try Settings.init(&client_id, &callback);
    var random: SeededRandom = .{ .prng = .init(3) };
    var buffer: [url_size_max]u8 = undefined;
    const login = try authorize(SeededRandom, &random, &settings, &scopes, &buffer);
    // Every callback byte after "https://a" and every scope byte is encoded as three.
    const callback_len = "https%3A%2F%2Fa".len + 3 * (callback.len - "https://a".len);
    const scopes_len = scopes.len * 3 * scope.len + (scopes.len - 1) * "%20".len;
    try testing.expectEqual(fixed_text_len + callback_len + client_id.len + scopes_len, login.url.len);
    try testing.expect(login.url.len <= url_size_max);
}

test "sso authorize: urlFor writes the URL authorize wrote, from the same two tokens" {
    var random: SeededRandom = .{ .prng = .init(3) };
    const settings = try Settings.init(test_settings_client_id, test_settings_callback);
    var first: [url_size_max]u8 = undefined;
    const scopes: []const []const u8 = &.{"publicData"};
    const login = try authorize(SeededRandom, &random, &settings, scopes, &first);
    var second: [url_size_max]u8 = undefined;
    const url = try urlFor(&settings, scopes, &login.state, &login.verifier, &second);
    try testing.expectEqualStrings(login.url, url);
    // Another verifier gives another challenge, so the URL differs.
    var other = login.verifier;
    other[0] = if (other[0] == 'A') 'B' else 'A';
    try testing.expect(!std.mem.eql(u8, login.url, try urlFor(&settings, scopes, &login.state, &other, &second)));
    try testing.expectError(error.ScopeEmpty, urlFor(&settings, &.{""}, &login.state, &login.verifier, &second));
}
