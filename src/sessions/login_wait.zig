//! Waiting logins (roadmap core 21): where a login's state and verifier wait for EVE.
//!
//! Job:
//!   Keep each login's PKCE verifier in Valkey under its `state`, with a short expiry,
//!   from the redirect to EVE until EVE's callback; then hand it to the callback once and
//!   only once. Build the commands for that (SET with login_wait_seconds as its expiry,
//!   GET, DEL) and read their replies. Like session.zig, this does no I/O.
//!
//! Inputs:
//!   The state and verifier `sso.authorize` drew; at the callback, the `state` query
//!   parameter EVE sent back and the request's Cookie header (both untrusted), and the
//!   parsed result of each command.
//!
//! Outputs:
//!   A `Key` for the state; the Set-Cookie values that bind the login to the browser and
//!   clear that binding; `commands.Command` values that point into the caller's key and
//!   verifier; the verifier. Named errors when the callback's state can't be one of ours or
//!   isn't the one this browser started, the login is unknown or already claimed, or its
//!   stored value is not a verifier.
//!
//! The login is bound to the browser that started it: the redirect also sets a
//! short-lived __Host-login cookie holding the state, and the callback goes on only when
//! that cookie equals the state EVE sent back, compared in constant time. Without that, a
//! callback URL someone else started (and signed in to EVE for) would log this browser in
//! as them. The callback clears the cookie either way.
//!
//! The callback runs in two steps: `fetch` reads the verifier, then `claim` deletes the
//! key, and the login goes on only if that delete removed it. Two callbacks with the same
//! state may both read it, but only one delete finds the key, so only one login goes on.
//! A login whose expiry passed, or whose state was never ours, finds nothing.
//!
//! Limits (src/constants.zig):
//!   login_wait_seconds.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const commands = @import("../valkey/commands.zig");
const authorize = @import("../sso/authorize.zig");
const session = @import("session.zig");

/// Characters in a state and in a verifier.
pub const token_len: u32 = authorize.token_len;
pub const Token = [token_len]u8;

pub const key_prefix = "login:";
pub const key_len: u32 = key_prefix.len + token_len;
pub const Key = [key_len]u8;

comptime {
    assert(token_len == 43);
    assert(constants.login_wait_seconds <= constants.valkey_expiry_seconds_max);
}

pub const StateError = error{
    /// The callback's state is not 43 unpadded base64url characters, so no login made it.
    StateInvalid,
    /// The browser holds no login cookie, or one with another state: it didn't start this
    /// login.
    StateNotBound,
    /// The Cookie header holds the login cookie more than once.
    CookieDuplicate,
};

pub const cookie_name = "__Host-login";
const cookie_attributes = "; Path=/; Secure; HttpOnly; SameSite=Lax";
const set_cookie_suffix = std.fmt.comptimePrint("; Max-Age={d}", .{constants.login_wait_seconds}) ++
    cookie_attributes;
/// Characters in the Set-Cookie value that binds a login to the browser.
pub const set_cookie_len: u32 = cookie_name.len + 1 + token_len + set_cookie_suffix.len;
/// The Set-Cookie value the callback sends to end the binding.
pub const clear_cookie = cookie_name ++ "=; Max-Age=0" ++ cookie_attributes;

pub const ClaimError = session.StoreError || error{
    /// No login waits under this state: it expired, was claimed, or was never made.
    LoginUnknown,
    /// The login was there when read but gone at the delete: another callback claimed it,
    /// or its wait ran out in between.
    LoginClaimed,
    /// The stored value is not a verifier.
    StoredValueInvalid,
};

/// The key the login with `state`, as the redirect drew it, waits under.
pub fn keyFor(state: *const Token) Key {
    assert(session.isBase64Url(state));
    var key: Key = undefined;
    key[0..key_prefix.len].* = key_prefix.*;
    key[key_prefix.len..].* = state.*;
    assert(session.isBase64Url(key[key_prefix.len..]));
    return key;
}

/// At the callback: the key for the `state` EVE sent back, once it is checked to be a
/// state and to be the one in this browser's login cookie (`cookies` is the request's
/// Cookie header).
pub fn callbackKey(state: []const u8, cookies: []const u8) StateError!Key {
    assert(state.len <= constants.http_request_size_max);
    assert(cookies.len <= constants.http_request_size_max);
    if (state.len != token_len or !session.isBase64Url(state)) return error.StateInvalid;
    const bound = try session.cookieValue(cookies, cookie_name) orelse return error.StateNotBound;
    if (bound.len != token_len) return error.StateNotBound;
    const token: Token = state[0..token_len].*;
    if (!std.crypto.timing_safe.eql(Token, token, bound[0..token_len].*)) return error.StateNotBound;
    return keyFor(&token);
}

/// Writes the Set-Cookie value that binds the login with `state` to this browser.
pub fn setCookie(state: *const Token, buffer: *[set_cookie_len]u8) []const u8 {
    assert(session.isBase64Url(state));
    const prefix = cookie_name ++ "=";
    buffer[0..prefix.len].* = prefix.*;
    buffer[prefix.len..][0..token_len].* = state.*;
    buffer[prefix.len + token_len ..].* = set_cookie_suffix.*;
    assert(std.mem.endsWith(u8, buffer, "SameSite=Lax"));
    assert(std.mem.findScalar(u8, buffer, ';').? == prefix.len + token_len);
    return buffer;
}

/// SET key verifier EX login_wait_seconds: the login waits for its callback.
pub fn store(key: *const Key, verifier: *const Token) commands.Command {
    assert(std.mem.startsWith(u8, key, key_prefix));
    assert(session.isBase64Url(verifier));
    return .{ .set = .{ .key = key, .value = verifier, .seconds = constants.login_wait_seconds } };
}

/// GET key: the callback's first step.
pub fn fetch(key: *const Key) commands.Command {
    assert(std.mem.startsWith(u8, key, key_prefix));
    assert(session.isBase64Url(key[key_prefix.len..]));
    return .{ .get = key };
}

/// DEL key: the callback's second step, which claims the login.
pub fn claim(key: *const Key) commands.Command {
    assert(std.mem.startsWith(u8, key, key_prefix));
    assert(session.isBase64Url(key[key_prefix.len..]));
    return .{ .del = key };
}

/// Reads the reply to `store`: the login waits once this returns.
pub fn stored(result: commands.Result) session.StoreError!void {
    assert(result == .ok or result == .refused);
    if (result == .refused) return error.StoreRefused;
}

/// Reads the reply to `fetch`: the verifier, still to be claimed.
pub fn verifierOf(result: commands.Result) ClaimError!Token {
    assert(result == .value or result == .refused);
    const text = switch (result) {
        .value => |value| value orelse return error.LoginUnknown,
        .refused => return error.StoreRefused,
        // A GET's reply parses to a value or a refusal, never these.
        .ok, .flag, .length => unreachable,
    };
    if (text.len != token_len or !session.isBase64Url(text)) return error.StoredValueInvalid;
    const token: Token = text[0..token_len].*;
    assert(session.isBase64Url(&token));
    return token;
}

/// Reads the reply to `claim`: the login is this callback's alone once this returns.
pub fn claimed(result: commands.Result) ClaimError!void {
    assert(result == .flag or result == .refused);
    const removed = switch (result) {
        .flag => |flag| flag,
        .refused => return error.StoreRefused,
        // A DEL's reply parses to a flag or a refusal, never these.
        .ok, .value, .length => unreachable,
    };
    if (!removed) return error.LoginClaimed;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// `count` copies of `byte`, known at compile time.
fn repeat(comptime byte: u8, comptime count: u32) *const [count]u8 {
    return comptime &@as([count]u8, @splat(byte));
}

test "login wait: a state from authorize names its key" {
    const state = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNO-_";
    try testing.expectEqualStrings("login:" ++ state, &keyFor(state));
}

test "login wait: the callback goes on only with a state this browser's cookie holds" {
    const state = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNO-_";
    const cookies = "a=1; __Host-login=" ++ state ++ "; b=2";
    try testing.expectEqualStrings("login:" ++ state, &(try callbackKey(state, cookies)));
    const invalid = [_][]const u8{ "", repeat('A', 42), repeat('A', 44), repeat('A', 42) ++ "=", repeat('A', 42) ++ "%", repeat('A', 42) ++ ":", repeat('A', 42) ++ "\x00" };
    for (invalid) |text| try testing.expectError(error.StateInvalid, callbackKey(text, cookies));
    // Another login's state, no cookie, an empty one, a cut one, or another name.
    const other = "bbcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNO-_";
    try testing.expectError(error.StateNotBound, callbackKey(other, cookies));
    const unbound = [_][]const u8{ "", "a=1", "__Host-login=", "__Host-login=" ++ state[0..42], "__Host-login=" ++ state ++ "x", "login=" ++ state, "__Host-session=" ++ state };
    for (unbound) |header| try testing.expectError(error.StateNotBound, callbackKey(state, header));
    try testing.expectError(error.CookieDuplicate, callbackKey(state, cookies ++ "; __Host-login=" ++ state));
    // A state that can't be one of ours is refused before the cookie is looked at.
    try testing.expectError(error.StateInvalid, callbackKey("x", cookies ++ "; __Host-login=" ++ state));
}

test "login wait: the Set-Cookie values bind and clear a __Host- cookie" {
    var buffer: [set_cookie_len]u8 = undefined;
    try testing.expectEqualStrings("__Host-login=" ++ repeat('S', 43) ++
        "; Max-Age=600; Path=/; Secure; HttpOnly; SameSite=Lax", setCookie(repeat('S', 43), &buffer));
    try testing.expectEqualStrings("__Host-login=; Max-Age=0; Path=/; Secure; HttpOnly; SameSite=Lax", clear_cookie);
}

test "login wait: store, fetch and claim build their commands" {
    const key = keyFor(repeat('S', 43));
    const verifier_text: Token = @splat('V');
    const set = store(&key, &verifier_text).set;
    try testing.expectEqualStrings(&key, set.key);
    try testing.expectEqualStrings(&verifier_text, set.value);
    try testing.expectEqual(constants.login_wait_seconds, set.seconds);
    try testing.expectEqualStrings(&key, fetch(&key).get);
    try testing.expectEqualStrings(&key, claim(&key).del);
    var buffer: [256]u8 = undefined;
    _ = try commands.encode(&buffer, store(&key, &verifier_text));
    _ = try commands.encode(&buffer, fetch(&key));
    _ = try commands.encode(&buffer, claim(&key));
}

test "login wait: replies read as the verifier, a claim, or a named error" {
    try stored(.ok);
    try testing.expectError(error.StoreRefused, stored(.{ .refused = "OOM" }));
    try testing.expectEqualStrings(repeat('v', 43), &(try verifierOf(.{ .value = repeat('v', 43) })));
    try testing.expectError(error.LoginUnknown, verifierOf(.{ .value = null }));
    try testing.expectError(error.StoreRefused, verifierOf(.{ .refused = "ERR" }));
    const invalid = [_][]const u8{ "", repeat('v', 42), repeat('v', 44), repeat('v', 42) ++ "=", repeat('v', 42) ++ "\n" };
    for (invalid) |text| try testing.expectError(error.StoredValueInvalid, verifierOf(.{ .value = text }));
    try claimed(.{ .flag = true });
    try testing.expectError(error.LoginClaimed, claimed(.{ .flag = false }));
    try testing.expectError(error.StoreRefused, claimed(.{ .refused = "ERR" }));
}
