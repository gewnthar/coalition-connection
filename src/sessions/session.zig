//! Sessions (roadmap core 21): who a request's cookie says is logged in.
//!
//! Job:
//!   Draw a session ID at login, name the Valkey key that holds it, and build the commands
//!   that make, look up and end a session: SET with the session's lifetime as its expiry,
//!   GET, and DEL for logout. Read each reply into what it means for the request. Write the
//!   Set-Cookie value that hands the ID to the browser and the one that clears it, and find
//!   the ID in a request's Cookie header. Like the Valkey command layer, this does no I/O:
//!   the caller sends the commands through the pool and hands back their parsed results.
//!
//! Inputs:
//!   A random source with the I/O boundary's `randomBytes` method; a user's ID and name
//!   at login;
//!   the parsed result of each command; a request's Cookie header value (untrusted).
//!
//! Outputs:
//!   An `Id` and its `Key`; `commands.Command` values that point into the caller's key and
//!   value buffers; the user a session names, with the name, or null for no session; the
//!   Set-Cookie values. Named errors for a refused command, a stored value that isn't a
//!   user ID and a name, two session cookies in one request, and a session cookie that
//!   isn't an ID.
//!
//! A session's value is the user's ID in decimal, one space, and the name ("90000001 Ann
//! Bee"), both from the verified token. It is read back split at the first space, since a
//! name may hold spaces, and the name is checked against EVE's rule again (sso/jwt.zig),
//! since the value comes back from storage.
//!
//! The ID is 32 random bytes as unpadded base64url (43 characters), sent in a cookie named
//! with the __Host- prefix, so a browser takes it only over HTTPS, for the whole site, and
//! from this host alone; it is HttpOnly and SameSite=Lax. Valkey keys a session by the
//! SHA-256 of its ID, not the ID itself, so a copy of Valkey's data logs nobody in. A
//! session ends when its expiry passes or at logout, whichever comes first; it is never
//! extended.
//!
//! Limits (src/constants.zig):
//!   session_lifetime_seconds, http_request_size_max, sso_character_name_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const io = @import("../io/root.zig");
const commands = @import("../valkey/commands.zig");
const jwt = @import("../sso/jwt.zig");

const base64 = std.base64.url_safe_no_pad.Encoder;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Random bytes behind a session ID.
pub const id_bytes: u32 = 32;
/// Characters in a session ID.
pub const id_len: u32 = base64.calcSize(id_bytes);
pub const Id = [id_len]u8;

pub const key_prefix = "session:";
/// Characters in a session's key: the prefix and the ID's SHA-256 as unpadded base64url.
pub const key_len: u32 = key_prefix.len + base64.calcSize(Sha256.digest_length);
pub const Key = [key_len]u8;

/// A user's ID, as the users table numbers them from 1.
pub const UserId = u64;
/// Digits in the largest user ID.
pub const user_id_digits_max: u32 = 20;
pub const UserIdText = [user_id_digits_max]u8;
/// Characters in the longest name.
pub const name_size_max: u32 = constants.sso_character_name_size_max;
/// Characters in the longest session value: the ID, a space and the name.
pub const value_size_max: u32 = user_id_digits_max + 1 + name_size_max;
pub const ValueText = [value_size_max]u8;

/// Whom a session names: the user's ID and name.
pub const Holder = struct {
    user: UserId,
    name: [name_size_max]u8,
    name_len: u8,

    pub fn nameSlice(holder: *const Holder) []const u8 {
        assert(holder.name_len > 0);
        assert(holder.name_len <= name_size_max);
        return holder.name[0..holder.name_len];
    }
};

pub const cookie_name = "__Host-session";
const cookie_attributes = "; Path=/; Secure; HttpOnly; SameSite=Lax";
const set_cookie_suffix = std.fmt.comptimePrint("; Max-Age={d}", .{constants.session_lifetime_seconds}) ++
    cookie_attributes;
/// Characters in the Set-Cookie value that starts a session.
pub const set_cookie_len: u32 = cookie_name.len + 1 + id_len + set_cookie_suffix.len;
/// The Set-Cookie value that ends a session in the browser.
pub const clear_cookie = cookie_name ++ "=; Max-Age=0" ++ cookie_attributes;

comptime {
    assert(id_len == 43);
    assert(std.math.maxInt(UserId) < std.math.pow(u128, 10, user_id_digits_max));
    assert(std.math.maxInt(UserId) >= std.math.pow(u128, 10, user_id_digits_max - 1));
    assert(constants.session_lifetime_seconds <= constants.valkey_expiry_seconds_max);
    assert(name_size_max == jwt.name_size_max and name_size_max <= std.math.maxInt(u8));
}

pub const StoreError = error{
    /// Valkey refused the command (an error reply).
    StoreRefused,
};

pub const LookupError = StoreError || error{
    /// The stored value is not a user ID, a space and a name: the ID not 1 to 20 digits,
    /// with a leading zero, 0, or more than a u64 holds; or the name empty, too long, or
    /// outside EVE's rule.
    StoredValueInvalid,
};

pub const CookieError = error{
    /// The Cookie header holds the session cookie more than once.
    CookieDuplicate,
    /// The session cookie's value is not a session ID.
    SessionIdInvalid,
};

/// Draws a fresh session ID from `random`.
pub fn newId(comptime Random: type, random: *Random) io.RandomError!Id {
    comptime assert(@TypeOf(Random.randomBytes) == fn (*Random, []u8) io.RandomError!void);
    var bytes: [id_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &bytes);
    try random.randomBytes(&bytes);
    var id: Id = undefined;
    const encoded = base64.encode(&id, &bytes);
    assert(encoded.ptr == &id and encoded.len == id_len);
    assert(isBase64Url(&id));
    return id;
}

/// The Valkey key that holds the session `id` names.
pub fn keyFor(id: *const Id) Key {
    assert(isBase64Url(id));
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(id, &digest, .{});
    var key: Key = undefined;
    key[0..key_prefix.len].* = key_prefix.*;
    const encoded = base64.encode(key[key_prefix.len..], &digest);
    assert(encoded.len == key_len - key_prefix.len);
    assert(isBase64Url(key[key_prefix.len..]));
    return key;
}

/// SET key "user name" EX session_lifetime_seconds: starts the session for `user`, called
/// `name`, which a verified token gave. The command points into `key` and `text`.
pub fn create(key: *const Key, user: UserId, name: []const u8, text: *ValueText) commands.Command {
    assert(user != 0);
    assert(std.mem.startsWith(u8, key, key_prefix));
    assert(name.len > 0 and name.len <= name_size_max and jwt.nameValid(name));
    var digits: UserIdText = undefined;
    const id = userIdText(user, &digits);
    @memcpy(text[0..id.len], id);
    text[id.len] = ' ';
    @memcpy(text[id.len + 1 ..][0..name.len], name);
    const value = text[0 .. id.len + 1 + name.len];
    assert(std.mem.findScalar(u8, value, ' ').? == id.len);
    return .{ .set = .{ .key = key, .value = value, .seconds = constants.session_lifetime_seconds } };
}

/// SET key "user name" XX KEEPTTL: renames the session's main to `name` after the user
/// chose another, keeping its expiry, so a session is never extended; a session that ended
/// meanwhile stays ended. The command points into `key` and `text`.
pub fn rename(key: *const Key, user: UserId, name: []const u8, text: *ValueText) commands.Command {
    assert(user != 0);
    const value = create(key, user, name, text).set.value;
    const command: commands.Command = .{ .replace = .{ .key = key, .value = value } };
    // The value names the new main, after the user's ID and its space.
    assert(std.mem.endsWith(u8, command.replace.value, name) and value.len > name.len + 1);
    return command;
}

/// GET key: whom the session names, if it still exists.
pub fn lookup(key: *const Key) commands.Command {
    assert(std.mem.startsWith(u8, key, key_prefix));
    assert(isBase64Url(key[key_prefix.len..]));
    return .{ .get = key };
}

/// DEL key: logout.
pub fn logout(key: *const Key) commands.Command {
    assert(std.mem.startsWith(u8, key, key_prefix));
    assert(isBase64Url(key[key_prefix.len..]));
    return .{ .del = key };
}

/// Reads the reply to `create`: the session exists once this returns.
pub fn created(result: commands.Result) StoreError!void {
    assert(result == .ok or result == .refused);
    if (result == .refused) return error.StoreRefused;
}

/// Reads the reply to `rename`: whether the session was still there to take the new name.
pub fn renamed(result: commands.Result) StoreError!bool {
    assert(result == .flag or result == .refused);
    const existed = switch (result) {
        .flag => |flag| flag,
        .refused => return error.StoreRefused,
        // A SET XX KEEPTTL's reply parses to a flag or a refusal, never these.
        .ok, .value, .length => unreachable,
    };
    return existed;
}

/// Reads the reply to `lookup`: the session's user and name, or null when there is no
/// session (never made, expired, or logged out).
pub fn holderOf(result: commands.Result) LookupError!?Holder {
    assert(result == .value or result == .refused);
    const text = switch (result) {
        .value => |value| value orelse return null,
        .refused => return error.StoreRefused,
        // A GET's reply parses to a value or a refusal, never these.
        .ok, .flag, .length => unreachable,
    };
    const space = std.mem.findScalar(u8, text, ' ') orelse return error.StoredValueInvalid;
    const user = try parseUserId(text[0..space]);
    const name = text[space + 1 ..];
    if (name.len == 0 or name.len > name_size_max) return error.StoredValueInvalid;
    if (!jwt.nameValid(name)) return error.StoredValueInvalid;
    var holder: Holder = .{ .user = user, .name = undefined, .name_len = @intCast(name.len) };
    @memcpy(holder.name[0..name.len], name);
    assert(holder.user != 0);
    assert(std.mem.eql(u8, holder.nameSlice(), name));
    return holder;
}

/// Reads the reply to `logout`: whether a session was there to end. Either way none is now.
pub fn loggedOut(result: commands.Result) StoreError!bool {
    assert(result == .flag or result == .refused);
    const existed = switch (result) {
        .flag => |flag| flag,
        .refused => return error.StoreRefused,
        // A DEL's reply parses to a flag or a refusal, never these.
        .ok, .value, .length => unreachable,
    };
    return existed;
}

/// Writes the Set-Cookie value that hands `id` to the browser into `buffer`.
pub fn setCookie(id: *const Id, buffer: *[set_cookie_len]u8) []const u8 {
    assert(isBase64Url(id));
    const prefix = cookie_name ++ "=";
    buffer[0..prefix.len].* = prefix.*;
    buffer[prefix.len..][0..id_len].* = id.*;
    buffer[prefix.len + id_len ..].* = set_cookie_suffix.*;
    assert(std.mem.endsWith(u8, buffer, "SameSite=Lax"));
    assert(std.mem.findScalar(u8, buffer, ';').? == prefix.len + id_len);
    return buffer;
}

/// Finds the session ID in a Cookie header's value ("a=1; b=2"): null when no cookie
/// there is the session's. A caller treats an error as no session, and sends
/// `clear_cookie` so a garbled cookie doesn't stay in the browser.
pub fn idFromCookies(header: []const u8) CookieError!?Id {
    assert(header.len <= constants.http_request_size_max);
    const value = try cookieValue(header, cookie_name) orelse return null;
    if (value.len != id_len or !isBase64Url(value)) return error.SessionIdInvalid;
    const id: Id = value[0..id_len].*;
    assert(std.mem.eql(u8, &id, value));
    return id;
}

/// The value of the cookie called `name` in a Cookie header's value, or null when there
/// is none. Other cookies are skipped whatever they hold; `name` twice is an error, found
/// before any value is read.
pub fn cookieValue(header: []const u8, comptime name: []const u8) error{CookieDuplicate}!?[]const u8 {
    comptime assert(name.len > 0 and std.mem.startsWith(u8, name, "__Host-"));
    assert(header.len <= constants.http_request_size_max);
    var found: ?[]const u8 = null;
    var rest = header;
    var pairs: u32 = 0;
    // Each pass takes at least one byte off `rest`, so there are at most header.len.
    while (rest.len > 0) : (pairs += 1) {
        assert(pairs < header.len);
        const end = std.mem.findScalar(u8, rest, ';') orelse rest.len;
        const pair = std.mem.trim(u8, rest[0..end], " \t");
        rest = rest[@min(end + 1, rest.len)..];
        const equals = std.mem.findScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..equals], name)) continue;
        if (found != null) return error.CookieDuplicate;
        found = pair[equals + 1 ..];
    }
    assert(rest.len == 0);
    return found;
}

/// Whether every byte of `text` is an unpadded base64url character, and there is one.
pub fn isBase64Url(text: []const u8) bool {
    assert(text.len <= constants.http_request_size_max);
    if (text.len == 0) return false;
    for (text) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

/// Writes `id` in decimal into the end of `text` and returns the digits.
fn userIdText(id: UserId, text: *UserIdText) []const u8 {
    assert(id != 0);
    var rest = id;
    var start: u32 = user_id_digits_max;
    while (rest > 0) : (rest /= 10) {
        assert(start > 0);
        start -= 1;
        text[start] = '0' + @as(u8, @intCast(rest % 10));
    }
    assert(text[start] != '0');
    return text[start..];
}

/// Reads a user ID stored as decimal text: 1 to 20 digits, no leading zero, not 0, and
/// at most a u64's largest value.
fn parseUserId(text: []const u8) LookupError!UserId {
    if (text.len == 0 or text.len > user_id_digits_max) return error.StoredValueInvalid;
    if (text[0] == '0') return error.StoredValueInvalid;
    var id: UserId = 0;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return error.StoredValueInvalid;
        const shifted = std.math.mul(UserId, id, 10) catch return error.StoredValueInvalid;
        id = std.math.add(UserId, shifted, byte - '0') catch return error.StoredValueInvalid;
    }
    // No leading zero, so the digits round-trip: the value has exactly text.len digits.
    assert(id >= std.math.pow(UserId, 10, @intCast(text.len - 1)));
    assert(text.len == user_id_digits_max or id < std.math.pow(UserId, 10, @intCast(text.len)));
    return id;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// `count` copies of `byte`, known at compile time.
fn repeat(comptime byte: u8, comptime count: u32) *const [count]u8 {
    return comptime &@as([count]u8, @splat(byte));
}

/// Hands out one fixed draw, then fails.
const FixedRandom = struct {
    draw: [id_bytes]u8,
    taken: bool = false,

    pub fn randomBytes(self: *FixedRandom, buffer: []u8) io.RandomError!void {
        assert(buffer.len == id_bytes);
        assert(self.draw.len == id_bytes);
        if (self.taken) return error.RandomUnavailable;
        @memcpy(buffer, &self.draw);
        self.taken = true;
    }
};

test "sessions: an ID is its 32 random bytes as unpadded base64url, and a failed draw is an error" {
    var random: FixedRandom = .{ .draw = @splat(0xff) };
    const id = try newId(FixedRandom, &random);
    try testing.expectEqualStrings("__________________________________________8", &id);
    try testing.expectError(error.RandomUnavailable, newId(FixedRandom, &random));
    var zeros: FixedRandom = .{ .draw = @splat(0) };
    try testing.expectEqualStrings("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", &(try newId(FixedRandom, &zeros)));
}

test "sessions: the key is the SHA-256 of the ID, never the ID itself" {
    const id: Id = @splat('A');
    const key = keyFor(&id);
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&id, &digest, .{});
    var expected: [base64.calcSize(Sha256.digest_length)]u8 = undefined;
    _ = base64.encode(&expected, &digest);
    try testing.expectEqualStrings(key_prefix, key[0..key_prefix.len]);
    try testing.expectEqualStrings(&expected, key[key_prefix.len..]);
    try testing.expect(std.mem.find(u8, &key, &id) == null);
    var other = id;
    other[42] = 'B';
    try testing.expect(!std.mem.eql(u8, &key, &keyFor(&other)));
}

test "sessions: create, lookup and logout build their commands" {
    const key = keyFor(&@as(Id, @splat('x')));
    var text: ValueText = undefined;
    const longest = repeat('n', name_size_max);
    const set = create(&key, 18_446_744_073_709_551_615, longest, &text).set;
    try testing.expectEqualStrings(&key, set.key);
    try testing.expectEqualStrings("18446744073709551615 " ++ longest, set.value);
    try testing.expectEqual(@as(usize, value_size_max), set.value.len);
    try testing.expectEqual(constants.session_lifetime_seconds, set.seconds);
    try testing.expectEqualStrings("7 Ann Bee", create(&key, 7, "Ann Bee", &text).set.value);
    try testing.expectEqualStrings("10 x", create(&key, 10, "x", &text).set.value);
    try testing.expectEqualStrings(&key, lookup(&key).get);
    try testing.expectEqualStrings(&key, logout(&key).del);
    const replace = rename(&key, 7, "Moe Main", &text).replace;
    try testing.expectEqualStrings(&key, replace.key);
    try testing.expectEqualStrings("7 Moe Main", replace.value);
    try testing.expect(try renamed(.{ .flag = true }));
    try testing.expect(!try renamed(.{ .flag = false }));
    try testing.expectError(error.StoreRefused, renamed(.{ .refused = "ERR" }));
    // Each encodes as a valid command.
    var buffer: [256]u8 = undefined;
    _ = try commands.encode(&buffer, rename(&key, 1, longest, &text));
    _ = try commands.encode(&buffer, create(&key, 1, longest, &text));
    _ = try commands.encode(&buffer, lookup(&key));
    _ = try commands.encode(&buffer, logout(&key));
}

/// Expects `text`, read back as a session's value, to name `user` called `name`.
fn expectHolder(text: []const u8, user: UserId, name: []const u8) !void {
    const holder = (try holderOf(.{ .value = text })).?;
    try testing.expectEqual(user, holder.user);
    try testing.expectEqualStrings(name, holder.nameSlice());
}

test "sessions: replies read as the session's user and name, no session, or a named error" {
    try created(.ok);
    try testing.expectError(error.StoreRefused, created(.{ .refused = "OOM" }));
    try expectHolder("42 Ann", 42, "Ann");
    // Split at the first space: the name keeps its own.
    try expectHolder("42 Ann Bee  Cee", 42, "Ann Bee  Cee");
    try expectHolder("18446744073709551615 " ++ repeat('n', name_size_max), std.math.maxInt(u64), repeat('n', name_size_max));
    try expectHolder("1 ~", 1, "~");
    try testing.expectEqual(@as(?Holder, null), try holderOf(.{ .value = null }));
    try testing.expectError(error.StoreRefused, holderOf(.{ .refused = "ERR" }));
    // No name, or none after the space; the ID wrong; the name outside EVE's rule or too
    // long.
    const invalid = [_][]const u8{
        "",
        "42",
        "42 ",
        "0 Ann",
        "042 Ann",
        "-1 Ann",
        "+1 Ann",
        "1.0 Ann",
        " 1 Ann",
        "abc Ann",
        "18446744073709551616 Ann",
        "99999999999999999999 Ann",
        "123456789012345678901 Ann",
        "42  Ann",
        "42 Ann ",
        "42 Ann\x07",
        "42 \xc3\xa9",
        "42 Ann\x7f",
        "42 " ++ repeat('n', name_size_max + 1),
    };
    for (invalid) |text| try testing.expectError(error.StoredValueInvalid, holderOf(.{ .value = text }));
    try testing.expect(try loggedOut(.{ .flag = true }));
    try testing.expect(!try loggedOut(.{ .flag = false }));
    try testing.expectError(error.StoreRefused, loggedOut(.{ .refused = "ERR" }));
}

test "sessions: the Set-Cookie values start and clear a __Host- cookie" {
    const id: Id = @splat('Z');
    var buffer: [set_cookie_len]u8 = undefined;
    const value = setCookie(&id, &buffer);
    try testing.expectEqualStrings("__Host-session=" ++ repeat('Z', 43) ++
        "; Max-Age=604800; Path=/; Secure; HttpOnly; SameSite=Lax", value);
    try testing.expectEqualStrings("__Host-session=; Max-Age=0; Path=/; Secure; HttpOnly; SameSite=Lax", clear_cookie);
}

test "sessions: the session ID is found among other cookies" {
    const id = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNO-_";
    try testing.expectEqualStrings(id, &(try idFromCookies("__Host-session=" ++ id)).?);
    try testing.expectEqualStrings(id, &(try idFromCookies("a=1; __Host-session=" ++ id ++ "; b=2")).?);
    try testing.expectEqualStrings(id, &(try idFromCookies("a=1;__Host-session=" ++ id ++ " ;;")).?);
    // Other cookies may hold anything, even a value that looks like a session.
    try testing.expectEqualStrings(id, &(try idFromCookies("x; session=bad; __Host-session=" ++ id ++ "; y==;")).?);
}

test "sessions: no session cookie is no session; a duplicate or malformed one is an error" {
    const id = repeat('A', 43);
    const absent = [_][]const u8{ "", ";", " ", "a=1", "__Host-session", "__Host-sessionx=" ++ id, "__host-session=" ++ id, "session=" ++ id };
    for (absent) |header| try testing.expectEqual(@as(?Id, null), try idFromCookies(header));
    try testing.expectError(error.CookieDuplicate, idFromCookies("__Host-session=" ++ id ++ "; __Host-session=" ++ id));
    // A duplicate is found before either value is checked, even a malformed first one.
    try testing.expectError(error.CookieDuplicate, idFromCookies("__Host-session=bad; __Host-session=" ++ id));
    try testing.expectError(error.CookieDuplicate, idFromCookies("__Host-session=" ++ id ++ "; __Host-session=bad"));
    const invalid = [_][]const u8{ "", repeat('A', 42), repeat('A', 44), repeat('A', 42) ++ "=", repeat('A', 42) ++ "+", repeat('A', 42) ++ "/", repeat('A', 21) ++ " " ++ repeat('A', 21) };
    for (invalid) |value| {
        var header: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&header, "__Host-session={s}", .{value});
        try testing.expectError(error.SessionIdInvalid, idFromCookies(text));
    }
}
