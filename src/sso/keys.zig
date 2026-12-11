//! EVE's signing keys, cached (roadmap core 19): what the token check verifies against.
//!
//! Job:
//!   Hold EVE's RS256 signing keys in fixed slots, and say when to fetch them: at
//!   startup, and again when a token names a key the cache doesn't hold (EVE rotated its
//!   keys), but never twice within `fetch_interval_ns`, so a run of tokens naming made-up
//!   keys costs one fetch per interval. While no key is loaded every check fails with
//!   `error.KeysUnavailable`; a failed fetch keeps the keys already loaded and is tried
//!   again once the interval has passed.
//!
//! Inputs:
//!   The monotonic time from the I/O boundary's clock; the fetch's outcome: the reply
//!   bytes the outgoing pool read from EVE's key set address, or its error.
//!
//! Outputs:
//!   `fetchDue` says when to fetch; `verify` checks a token against the keys held. The
//!   cache never fetches by itself: the loop (src/live/outgoing.zig) asks it and submits
//!   `request` to the outgoing pool.
//!
//! The key set is JSON (RFC 7517) read by the bounded reader in json.zig: an object whose
//! `keys` array holds one object per key. Keys that aren't RSA, are marked for another use
//! or algorithm, give a member it reads as something other than a string, or that
//! `jwt.Key.init` refuses are skipped and counted. A set is taken whole or not at all: bad
//! JSON, a member this reader uses named twice in one object, no usable key, more usable
//! keys than the slots, or two usable keys with one ID refuse it, and the keys held stay.
//!
//! Limits (src/constants.zig):
//!   sso_jwt_keys_max, sso_keys_reply_size_max, sso_keys_fetch_interval_ns.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const constants = @import("../constants.zig");
const json = @import("json.zig");
const jwt = @import("jwt.zig");
const reply = @import("../net/reply.zig");
const tls = @import("../net/tls.zig");

pub const keys_max = constants.sso_jwt_keys_max;
pub const reply_size_max = constants.sso_keys_reply_size_max;
pub const fetch_interval_ns = constants.sso_keys_fetch_interval_ns;

/// The request for EVE's key set (its `jwks_uri`). HTTP/1.1 with "Connection: close",
/// since the worker reads the reply until the server closes; no compression is asked for.
pub const request =
    "GET /oauth/jwks HTTP/1.1\r\n" ++
    "Host: login.eveonline.com\r\n" ++
    "Accept: application/json\r\n" ++
    "User-Agent: coalition-connection\r\n" ++
    "Connection: close\r\n\r\n";

/// Room for a JWK's `n`: an RSA-2048 modulus is 342 base64url characters; a longer one is
/// skipped as unusable.
const modulus_text_max: u32 = 344;
/// Room for a JWK's `e`: four bytes are at most six characters.
const exponent_text_max: u32 = 8;
/// Room for a member name or a short value compared: a longer one matches none.
const short_max: u32 = 16;

comptime {
    assert(keys_max > 0 and keys_max <= std.math.maxInt(u8));
    assert(fetch_interval_ns > 0);
    assert(reply_size_max > request.len);
}

pub const VerifyError = jwt.Error || error{
    /// No key set has loaded yet.
    KeysUnavailable,
};

pub const LoadError = reply.Error || error{
    /// The reply's status isn't 200.
    StatusRefused,
    /// The body isn't UTF-8 JSON with a `keys` array of objects, or names a member twice.
    KeySetInvalid,
    /// No key in the set is a usable RS256 key.
    KeySetEmpty,
    /// More usable keys than `keys_max`.
    KeySetTooLarge,
    /// Two usable keys share an ID.
    KeyIdRepeated,
};

pub const Counts = struct {
    fetches: u64 = 0,
    loads: u64 = 0,
    /// Fetches the pool failed (SSO down, a timeout, a bad certificate).
    fetch_failed: u64 = 0,
    /// Replies refused whole (`LoadError`).
    refused: u64 = 0,
    /// Keys skipped in sets that loaded.
    skipped: u64 = 0,
    /// Tokens naming a key the cache didn't hold.
    unknown: u64 = 0,
};

pub const Cache = struct {
    keys: [keys_max]jwt.Key = undefined,
    count: u8 = 0,
    /// A fetch is in the pool; its reply lands in `reply`.
    fetching: bool = false,
    /// A token named a key not held since the last fetch started.
    wanted: bool = false,
    /// When the last fetch started, on the monotonic clock.
    started_ns: ?u64 = null,
    /// What the last load or fetch failed with, for the log.
    last_error: ?LoadError = null,
    counts: Counts = .{},
    reply: [reply_size_max]u8 = undefined,

    /// Whether a fetch should start now: none in flight, keys missing or a token named one
    /// not held, and the interval passed since the last start.
    pub fn fetchDue(cache: *const Cache, now: u64) bool {
        assert(cache.count <= keys_max);
        assert(!cache.fetching or cache.started_ns != null);
        if (cache.fetching) return false;
        if (cache.count > 0 and !cache.wanted) return false;
        const started = cache.started_ns orelse return true;
        assert(now >= started);
        return now - started >= fetch_interval_ns;
    }

    /// The pool took the request; its reply goes into `cache.reply`.
    pub fn fetchStarted(cache: *Cache, now: u64) void {
        assert(cache.fetchDue(now));
        cache.fetching = true;
        cache.wanted = false;
        const fetches = cache.counts.fetches;
        cache.started_ns = now;
        cache.counts.fetches += 1;
        assert(cache.counts.fetches == fetches + 1);
    }

    /// The fetch ended: `result` is the pool's, the reply's length or its error. A reply
    /// that loads replaces every key; anything else keeps the keys held.
    pub fn fetchEnded(cache: *Cache, result: tls.FetchError!u32) void {
        assert(cache.fetching);
        assert(cache.started_ns != null);
        cache.fetching = false;
        // A failed fetch asks again, after the interval.
        const len = result catch {
            cache.counts.fetch_failed += 1;
            cache.wanted = true;
            return;
        };
        assert(len <= reply_size_max);
        cache.load(cache.reply[0..len]) catch |err| {
            cache.counts.refused += 1;
            cache.last_error = err;
            cache.wanted = true;
            return;
        };
        // Tokens that named the new keys while the fetch was out are answered now.
        cache.wanted = false;
        cache.last_error = null;
        cache.counts.loads += 1;
    }

    /// Loads a whole reply: status 200 and a key set that `parseKeySet` takes.
    pub fn load(cache: *Cache, bytes: []u8) LoadError!void {
        assert(bytes.len <= reply_size_max);
        const parsed = try reply.parse(bytes);
        if (parsed.status != 200) return error.StatusRefused;
        var keys: [keys_max]jwt.Key = undefined;
        const set = try parseKeySet(parsed.body, &keys);
        assert(set.count > 0 and set.count <= keys_max);
        cache.keys = keys;
        cache.count = set.count;
        cache.counts.skipped += set.skipped;
    }

    /// Checks `token` (see `jwt.verify`). A token naming a key not held asks for a fetch.
    pub fn verify(
        cache: *Cache,
        token: []const u8,
        client_id: []const u8,
        now_unix: i64,
        character: *jwt.Character,
    ) VerifyError!void {
        assert(cache.count <= keys_max);
        assert(client_id.len > 0);
        if (cache.count == 0) return error.KeysUnavailable;
        jwt.verify(token, cache.keys[0..cache.count], client_id, now_unix, character) catch |err| {
            if (err == error.KeyUnknown) {
                cache.wanted = true;
                cache.counts.unknown += 1;
            }
            return err;
        };
    }

    /// The key with this ID, if held.
    pub fn find(cache: *const Cache, id: []const u8) ?*const jwt.Key {
        assert(cache.count <= keys_max);
        assert(id.len > 0);
        for (cache.keys[0..cache.count]) |*key| {
            if (std.mem.eql(u8, key.idSlice(), id)) return key;
        }
        return null;
    }
};

pub const KeySet = struct {
    count: u8,
    skipped: u32,
};

/// Reads a JWK set into `keys`: every usable RS256 key, in order.
pub fn parseKeySet(text: []const u8, keys: *[keys_max]jwt.Key) LoadError!KeySet {
    assert(text.len <= reply_size_max);
    if (!std.unicode.utf8ValidateSlice(text)) return error.KeySetInvalid;
    var reader = json.Reader.init(text);
    var set: KeySet = .{ .count = 0, .skipped = 0 };
    var seen_keys = false;
    reader.objectBegin() catch return error.KeySetInvalid;
    var members: u32 = 0;
    while (members < text.len) : (members += 1) {
        var name: [short_max]u8 = undefined;
        const name_len = (reader.member(members == 0, &name) catch return error.KeySetInvalid) orelse break;
        if (name_len == "keys".len and std.mem.eql(u8, name[0..name_len], "keys")) {
            if (seen_keys) return error.KeySetInvalid;
            seen_keys = true;
            try keyArray(&reader, keys, &set);
        } else {
            reader.skip() catch return error.KeySetInvalid;
        }
    } else unreachable;
    reader.end() catch return error.KeySetInvalid;
    if (!seen_keys) return error.KeySetInvalid;
    if (set.count == 0) return error.KeySetEmpty;
    assert(set.count <= keys_max);
    return set;
}

fn keyArray(reader: *json.Reader, keys: *[keys_max]jwt.Key, set: *KeySet) LoadError!void {
    assert(set.count == 0);
    assert(reader.at > 0);
    reader.arrayBegin() catch return error.KeySetInvalid;
    var index: u32 = 0;
    while (index < reader.text.len) : (index += 1) {
        if (!(reader.element(index == 0) catch return error.KeySetInvalid)) break;
        const key = try keyObject(reader) orelse {
            set.skipped += 1;
            continue;
        };
        for (keys[0..set.count]) |*held| {
            if (std.mem.eql(u8, held.idSlice(), key.idSlice())) return error.KeyIdRepeated;
        }
        if (set.count == keys_max) return error.KeySetTooLarge;
        keys[set.count] = key;
        set.count += 1;
    } else unreachable;
    assert(set.count <= keys_max);
}

/// One JWK's members as read.
const Jwk = struct {
    rsa: ?bool = null,
    usable: bool = true,
    id: [jwt.key_id_size_max]u8 = undefined,
    id_len: ?u32 = null,
    modulus: [modulus_text_max]u8 = undefined,
    modulus_len: ?u32 = null,
    exponent: [exponent_text_max]u8 = undefined,
    exponent_len: ?u32 = null,
    seen_alg: bool = false,
    seen_use: bool = false,
};

/// Reads one key object: the key if it is a usable RS256 key, null to skip it.
fn keyObject(reader: *json.Reader) LoadError!?jwt.Key {
    assert(reader.at > 0);
    var jwk: Jwk = .{};
    reader.objectBegin() catch return error.KeySetInvalid;
    const start = reader.at;
    var members: u32 = 0;
    while (members < reader.text.len) : (members += 1) {
        var name: [short_max]u8 = undefined;
        const name_len = (reader.member(members == 0, &name) catch return error.KeySetInvalid) orelse break;
        const known = if (name_len <= short_max) name[0..name_len] else "";
        keyMember(reader, known, &jwk) catch return error.KeySetInvalid;
    } else unreachable;
    assert(reader.at > start);
    const rsa = jwk.rsa orelse return null;
    if (!rsa or !jwk.usable) return null;
    const id_len = jwk.id_len orelse return null;
    const modulus_len = jwk.modulus_len orelse return null;
    const exponent_len = jwk.exponent_len orelse return null;
    if (id_len > jwk.id.len or modulus_len > jwk.modulus.len or exponent_len > jwk.exponent.len) return null;
    return jwt.Key.init(jwk.id[0..id_len], jwk.modulus[0..modulus_len], jwk.exponent[0..exponent_len]) catch null;
}

/// The members `keyMember` reads; any other is skipped.
const read_members = [_][]const u8{ "kty", "alg", "use", "kid", "n", "e" };

/// Refuses a second copy of a member `keyMember` reads, and notes the first.
fn repeated(name: []const u8, jwk: *Jwk) error{Duplicate}!void {
    assert(name.len > 0);
    assert(name.len <= short_max);
    if (std.mem.eql(u8, name, "kty")) {
        if (jwk.rsa != null) return error.Duplicate;
        jwk.rsa = false;
    } else if (std.mem.eql(u8, name, "alg")) {
        if (jwk.seen_alg) return error.Duplicate;
        jwk.seen_alg = true;
    } else if (std.mem.eql(u8, name, "use")) {
        if (jwk.seen_use) return error.Duplicate;
        jwk.seen_use = true;
    } else if (std.mem.eql(u8, name, "kid")) {
        if (jwk.id_len != null) return error.Duplicate;
        jwk.id_len = 0;
    } else if (std.mem.eql(u8, name, "n")) {
        if (jwk.modulus_len != null) return error.Duplicate;
        jwk.modulus_len = 0;
    } else {
        if (jwk.exponent_len != null) return error.Duplicate;
        jwk.exponent_len = 0;
    }
}

/// Reads one member of a key object into `jwk`, or skips it.
fn keyMember(reader: *json.Reader, name: []const u8, jwk: *Jwk) error{ Syntax, Duplicate }!void {
    assert(reader.at > 0);
    assert(name.len <= short_max);
    var value: [short_max]u8 = undefined;
    const read = for (read_members) |known| {
        if (std.mem.eql(u8, name, known)) break true;
    } else false;
    if (read and !reader.atString()) {
        // A member this reader uses, but not a string: the key is unusable, not the set.
        try repeated(name, jwk);
        jwk.usable = false;
        return reader.skip();
    }
    if (std.mem.eql(u8, name, "kty")) {
        if (jwk.rsa != null) return error.Duplicate;
        const len = try reader.string(&value);
        jwk.rsa = len == "RSA".len and std.mem.eql(u8, value[0..len], "RSA");
    } else if (std.mem.eql(u8, name, "alg")) {
        if (jwk.seen_alg) return error.Duplicate;
        jwk.seen_alg = true;
        const len = try reader.string(&value);
        if (len != jwt.algorithm.len or !std.mem.eql(u8, value[0..len], jwt.algorithm)) jwk.usable = false;
    } else if (std.mem.eql(u8, name, "use")) {
        if (jwk.seen_use) return error.Duplicate;
        jwk.seen_use = true;
        const len = try reader.string(&value);
        if (len != "sig".len or !std.mem.eql(u8, value[0..len], "sig")) jwk.usable = false;
    } else if (std.mem.eql(u8, name, "kid")) {
        if (jwk.id_len != null) return error.Duplicate;
        jwk.id_len = try reader.string(&jwk.id);
    } else if (std.mem.eql(u8, name, "n")) {
        if (jwk.modulus_len != null) return error.Duplicate;
        jwk.modulus_len = try reader.string(&jwk.modulus);
    } else if (std.mem.eql(u8, name, "e")) {
        if (jwk.exponent_len != null) return error.Duplicate;
        jwk.exponent_len = try reader.string(&jwk.exponent);
    } else {
        try reader.skip();
    }
}

// ---- Tests -------------------------------------------------------------------------------

const vectors = @import("jwt_vectors.zig");

/// The test key as a JWK, under `id`.
inline fn rsaJwk(comptime id: []const u8, comptime modulus: []const u8) []const u8 {
    return "{\"kty\":\"RSA\",\"alg\":\"RS256\",\"use\":\"sig\",\"kid\":\"" ++ id ++
        "\",\"e\":\"AQAB\",\"n\":\"" ++ modulus ++ "\"}";
}

/// An EC key like the one EVE publishes beside its RSA key.
const ec_jwk = "{\"alg\":\"ES256\",\"crv\":\"P-256\",\"kid\":\"8878a23f\",\"kty\":\"EC\",\"use\":\"sig\",\"x\":\"a\",\"y\":\"b\"}";

/// A key set shaped like EVE's: the RSA key, the EC key and a member besides `keys`.
const eve_set = "{\"keys\":[" ++ rsaJwk(vectors.key_id, vectors.modulus) ++ "," ++ ec_jwk ++
    "],\"SkipUnresolvedJsonWebKeys\":true}";

inline fn ok(comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{body.len}) ++ body;
}

fn loadText(cache: *Cache, text: []const u8) LoadError!void {
    var bytes: [reply_size_max]u8 = undefined;
    @memcpy(bytes[0..text.len], text);
    return cache.load(bytes[0..text.len]);
}

/// Runs one fetch that ends with `text` as its reply.
fn fetch(cache: *Cache, now: u64, text: []const u8) void {
    cache.fetchStarted(now);
    @memcpy(cache.reply[0..text.len], text);
    cache.fetchEnded(@intCast(text.len));
}

test "keys: EVE's key set loads its RSA key and skips the EC key" {
    var cache: Cache = .{};
    try loadText(&cache, ok(eve_set));
    try testing.expectEqual(@as(u8, 1), cache.count);
    try testing.expectEqual(@as(u64, 1), cache.counts.skipped);
    try testing.expect(cache.find(vectors.key_id) != null);
    try testing.expect(cache.find("8878a23f") == null);
    var character: jwt.Character = undefined;
    try cache.verify(vectors.valid, vectors.client_id, vectors.now, &character);
    try testing.expectEqualStrings("Gewnthar Test", character.nameSlice());
}

test "keys: no check passes before a key set loads" {
    var cache: Cache = .{};
    var character: jwt.Character = undefined;
    try testing.expectError(error.KeysUnavailable, cache.verify(vectors.valid, vectors.client_id, vectors.now, &character));
    try testing.expect(cache.fetchDue(0));
    cache.fetchStarted(0);
    cache.fetchEnded(error.ConnectFailed);
    try testing.expectEqual(@as(u64, 1), cache.counts.fetch_failed);
    try testing.expectError(error.KeysUnavailable, cache.verify(vectors.valid, vectors.client_id, vectors.now, &character));
    // SSO down: the next try waits out the interval.
    try testing.expect(!cache.fetchDue(fetch_interval_ns - 1));
    try testing.expect(cache.fetchDue(fetch_interval_ns));
}

test "keys: an unknown key asks for one fetch per interval, and a rotation loads" {
    var cache: Cache = .{};
    fetch(&cache, 0, ok(eve_set));
    try testing.expect(!cache.fetchDue(fetch_interval_ns * 10));
    var character: jwt.Character = undefined;
    // A run of tokens naming a key not held: each is refused, and asks for a fetch.
    for (0..5) |_| {
        try testing.expectError(error.KeyUnknown, cache.verify(vectors.kid_other, vectors.client_id, vectors.now, &character));
    }
    try testing.expectEqual(@as(u64, 5), cache.counts.unknown);
    try testing.expect(!cache.fetchDue(fetch_interval_ns - 1));
    try testing.expect(cache.fetchDue(fetch_interval_ns));
    // EVE rotated: the new set holds only the new key, so the old one is gone.
    fetch(&cache, fetch_interval_ns, ok("{\"keys\":[" ++ rsaJwk("JWT-Signature-Key-2", vectors.modulus) ++ "]}"));
    try testing.expectEqual(@as(u64, 2), cache.counts.loads);
    try cache.verify(vectors.kid_other, vectors.client_id, vectors.now, &character);
    try testing.expectError(error.KeyUnknown, cache.verify(vectors.valid, vectors.client_id, vectors.now, &character));
    // The run asking again in the same interval doesn't fetch again.
    try testing.expect(!cache.fetchDue(2 * fetch_interval_ns - 1));
    try testing.expect(!cache.fetching);
}

test "keys: a refused reply keeps the keys held" {
    var cache: Cache = .{};
    fetch(&cache, 0, ok(eve_set));
    const refused = [_][]const u8{
        "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n",
        ok("{\"keys\":[" ++ ec_jwk ++ "]}"),
        ok(eve_set ++ " x"),
        "HTTP/1.1 200 OK\r\nContent-Length: 99\r\n\r\n{}",
    };
    for (refused, 1..) |text, round| {
        if (round == 1) cache.wanted = true;
        fetch(&cache, round * fetch_interval_ns, text);
        try testing.expectEqual(@as(u8, 1), cache.count);
        const want: LoadError = switch (round) {
            1 => error.StatusRefused,
            2 => error.KeySetEmpty,
            3 => error.KeySetInvalid,
            else => error.BodyMalformed,
        };
        try testing.expectEqual(want, cache.last_error.?);
    }
    try testing.expectEqual(@as(u64, refused.len), cache.counts.refused);
    try testing.expectEqual(error.BodyMalformed, cache.last_error.?);
    var character: jwt.Character = undefined;
    try cache.verify(vectors.valid, vectors.client_id, vectors.now, &character);
}

test "keys: a key set is taken whole or refused with its own error" {
    var keys: [keys_max]jwt.Key = undefined;
    const rsa = rsaJwk(vectors.key_id, vectors.modulus);
    const other = rsaJwk("JWT-Signature-Key-2", vectors.modulus_other);
    try testing.expectError(error.KeySetInvalid, parseKeySet("{}", &keys));
    try testing.expectError(error.KeySetInvalid, parseKeySet("{\"keys\":{}}", &keys));
    try testing.expectError(error.KeySetInvalid, parseKeySet("{\"keys\":[],\"keys\":[]}", &keys));
    try testing.expectError(error.KeySetInvalid, parseKeySet("{\"keys\":[1]}", &keys));
    try testing.expectError(error.KeySetInvalid, parseKeySet("{\"keys\":[{\"kid\":\"a\",\"kid\":\"b\"}]}", &keys));
    try testing.expectError(error.KeySetInvalid, parseKeySet("{\"keys\":[{\"use\":null,\"use\":\"sig\"}]}", &keys));
    try testing.expectError(error.KeySetInvalid, parseKeySet("{\"keys\":[\xff]}", &keys));
    try testing.expectError(error.KeySetEmpty, parseKeySet("{\"keys\":[]}", &keys));
    try testing.expectError(error.KeyIdRepeated, parseKeySet("{\"keys\":[" ++ rsa ++ "," ++ rsa ++ "]}", &keys));
    const five = "{\"keys\":[" ++ rsa ++ "," ++ other ++ "," ++ rsaJwk("c", vectors.modulus) ++ "," ++
        rsaJwk("d", vectors.modulus) ++ "," ++ rsaJwk("e", vectors.modulus) ++ "]}";
    comptime assert(keys_max == 4);
    try testing.expectError(error.KeySetTooLarge, parseKeySet(five, &keys));
    const two = try parseKeySet("{\"keys\":[" ++ rsa ++ "," ++ other ++ "]}", &keys);
    try testing.expectEqual(@as(u8, 2), two.count);
    try testing.expectEqualStrings("JWT-Signature-Key-2", keys[1].idSlice());
}

test "keys: keys that aren't usable RS256 keys are skipped" {
    var keys: [keys_max]jwt.Key = undefined;
    const m = vectors.modulus;
    const skipped = [_][]const u8{
        "{\"kty\":\"RSA\",\"alg\":\"RS512\",\"kid\":\"a\",\"e\":\"AQAB\",\"n\":\"" ++ m ++ "\"}",
        "{\"kty\":\"RSA\",\"use\":\"enc\",\"kid\":\"a\",\"e\":\"AQAB\",\"n\":\"" ++ m ++ "\"}",
        "{\"kty\":\"RSA\",\"e\":\"AQAB\",\"n\":\"" ++ m ++ "\"}",
        "{\"kty\":\"RSA\",\"kid\":\"a\",\"n\":\"" ++ m ++ "\"}",
        "{\"kty\":\"RSA\",\"kid\":\"a\",\"e\":\"AQAB\",\"n\":\"AQAB\"}",
        "{\"kty\":\"RSA\",\"kid\":\"a\",\"e\":\"AQAB\",\"n\":\"" ++ m ++ "AAAA\"}",
        "{\"kid\":\"a\",\"e\":\"AQAB\",\"n\":\"" ++ m ++ "\"}",
        "{\"kty\":\"EC\",\"use\":null}",
        "{\"kty\":\"RSA\",\"kid\":7,\"e\":\"AQAB\",\"n\":\"" ++ m ++ "\"}",
        "{\"kty\":[\"RSA\"],\"kid\":\"a\",\"e\":\"AQAB\",\"n\":\"" ++ m ++ "\"}",
    };
    inline for (skipped) |jwk| {
        const set = "{\"keys\":[" ++ jwk ++ "," ++ rsaJwk("kept", vectors.modulus) ++ "]}";
        const result = try parseKeySet(set, &keys);
        try testing.expectEqual(@as(u8, 1), result.count);
        try testing.expectEqual(@as(u32, 1), result.skipped);
        try testing.expectEqualStrings("kept", keys[0].idSlice());
    }
    // A minimal key with neither `alg` nor `use` is taken.
    const bare = "{\"keys\":[{\"kty\":\"RSA\",\"kid\":\"a\",\"e\":\"AQAB\",\"n\":\"" ++ m ++ "\"}]}";
    try testing.expectEqual(@as(u8, 1), (try parseKeySet(bare, &keys)).count);
}
