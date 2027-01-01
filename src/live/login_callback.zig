//! The login, EVE's callback, the home page and logout: the code exchange, the token
//! check, the link and the session. Their functions take the login (login.zig) as `self`.
//!
//!   Answer `/login` and EVE's callback. `/login` draws a state and a PKCE verifier, keeps
//!   the verifier in Valkey under the state (sessions/login_wait.zig) and redirects the
//!   browser to EVE, with a cookie that binds the login to it. The callback checks the state
//!   EVE sent back against that cookie, takes the verifier out of Valkey once (GET, then
//!   DEL), exchanges the code and the verifier for tokens at EVE's token endpoint over the
//!   outgoing pool, checks the access token against EVE's signing keys (sso/keys.zig),
//!   seals the reply's refresh token for that character under the token key file's current
//!   key (tokens/seal.zig), links the character to its user in Postgres and stores the
//!   sealed token for it in the same job (src/users/link.zig), starts a session
//!   in Valkey (sessions/session.zig) that names that user and their main, and redirects
//!   home with the session's cookie. When the callback's own cookie names a session, the
//!   callback reads it first: the character is added as an alt of the user it names. That
//!   session is deleted before the new one starts, so a login never leaves an older one
//!   alive beside it. A character another user holds, or one added to a user who already
//!   has as many as one user may, is refused (400), and the session that was there stays,
//!   with no token stored. The exchange's request (the code, the
//!   verifier and the client secret) and its reply (the tokens) are wiped once the reply is
//!   read, on every path, a reply that came after its wait ended included; so are the
//!   login's copies of both tokens taken from it, once the access token is checked and the
//!   refresh token sealed. Only the sealed token is kept, until the job has stored it. A reply with
//!   no refresh token, a seal that can't draw its nonce, or a store that fails answers 503:
//!   a login never ends well without its token stored, and never stores it unsealed.
//!
//!   `/` is the page (core 36, part 1). With no session cookie, or one Valkey no longer
//!   holds, it offers the login button; with a session, it names the character, escaped
//!   (html/render.zig), and offers a logout button. A session cookie that is garbled or
//!   names nothing is cleared. `/logout` takes only a POST, from that button: it is
//!   refused 403 unless its Origin header is the site's (the callback URL's scheme and
//!   host), so another site can't log a pilot out; then it deletes the session (DEL) and
//!   sends the browser home (303) with the cookie cleared. A session's value holds the
//!   user's ID and their main's name at login (sessions/session.zig), so the page needs no
//!   other lookup.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const http_request = @import("http_request.zig");
const http_response = @import("http_response.zig");
const outgoing_type = @import("outgoing.zig");
const authorize = @import("../sso/authorize.zig");
const keys = @import("../sso/keys.zig");
const jwt = @import("../sso/jwt.zig");
const token_endpoint = @import("../sso/token_endpoint.zig");
const reply = @import("../net/reply.zig");
const tls = @import("../net/tls.zig");
const commands = @import("../valkey/commands.zig");
const login_wait = @import("../sessions/login_wait.zig");
const session = @import("../sessions/session.zig");
const pg_driver = @import("../pg/driver.zig");
const link_type = @import("../users/link.zig");
const tokens = @import("../tokens/root.zig");
const account_page = @import("account_page.zig");
const leave_form = @import("leave_form.zig");
const contact_page = @import("contact_page.zig");
const groups_page = @import("groups_page.zig");
const admin = @import("../admin/root.zig");
const html = @import("../html/root.zig");
const features = @import("../users/features.zig");
const setup_type = @import("../users/setup.zig");
const scopes = @import("../sso/scopes.zig");
const code_size_max = constants.sso_code_size_max;
const secret_size_max = constants.sso_client_secret_size_max;
const request_size = constants.sso_exchange_request_size_max;
const reply_size = constants.sso_token_reply_size_max;
const links_max = constants.login_links_max;
const save_account_path = account_page.save_path;
const save_leave_path = leave_form.save_path;
const admin_path = admin.path;
const groups_path = groups_page.path;
const change_groups_path = groups_page.change_path;
const set_contact_path = contact_page.set_path;
const remove_contact_path = contact_page.remove_path;
const confirm_page_path = contact_page.confirm_page_path;
const confirm_contact_path = contact_page.confirm_path;
const privacy_path = contact_page.privacy_path;
const exchange_head = token_endpoint.head;
const exchange_fields = token_endpoint.fields;
const login = @import("login.zig");
const login_setup = @import("login_setup.zig");
const login_today = @import("login_today.zig");
const today_list = @import("today_list.zig");
const tz = @import("../tz/root.zig");

const Answer = login.Answer;
const Wait = login.Wait;
const account_path = login.account_path;
const characters_path = login.characters_path;
const choose_path = login.choose_path;
const exchange_size_max = login.exchange_size_max;
const form_code = login.form_code;
const form_verifier = login.form_verifier;
const home_path = login.home_path;
const label_path = login.label_path;
const features_path = login.features_path;
const access_path = login.access_path;
const link_timeout_ns = login.link_timeout_ns;
const login_path = login.login_path;
const logout_path = login.logout_path;
const queryValue = login.queryValue;
const remove_path = login.remove_path;

pub const SettingsError = authorize.SettingsError || error{
    ClientSecretEmpty,
    ClientSecretTooLong,
    /// The secret holds a character other than a letter, a digit, `-`, `.`, `_` or `~`.
    ClientSecretInvalid,
    /// The callback URL's path is "/", "/login", "/logout", "/characters", "/characters/main",
    /// "/characters/remove", "/characters/label", "/characters/features", "/characters/access", "/account", "/account/save", "/admin/", "/groups",
    /// "/groups/change", "/account/contact", "/account/contact/remove", "/contact",
    /// "/contact/confirm", "/privacy", or holds a character other
    /// than a letter, a digit, `/`, `-`, `.`, `_` or `~`, or a "." segment: no request
    /// could reach it.
    CallbackPathInvalid,
};

pub const Settings = struct {
    sso: authorize.Settings,
    client_secret: []const u8,
    /// The callback URL's path: where EVE sends the browser back.
    callback_path: []const u8,
    /// The callback URL's scheme and host ("https://example.org"): the Origin a logout, a
    /// choice of main or a removal must carry.
    origin: []const u8,
    /// Unix seconds when the I/O type's clock read `clock_start_ns`.
    unix_start: i64,
    clock_start_ns: u64,
    timeout_ns: u64 = constants.login_request_timeout_ns,
    /// The characters whose person holds every admin permission (admin/root.zig); none
    /// unless the config names some.
    first_admins: admin.FirstAdmins = .{},
    /// The most emails the install sends a day, which a contact email's confirmation is
    /// queued under; 0 with email off, when no page offers a contact email.
    mail_daily_max: u32 = 0,

    /// Checks every value, so a bad one stops the server before it serves a login.
    pub fn init(
        client_id: []const u8,
        client_secret: []const u8,
        callback_url: []const u8,
        unix_start: i64,
        clock_start_ns: u64,
    ) SettingsError!Settings {
        const sso = try authorize.Settings.init(client_id, callback_url);
        if (client_secret.len == 0) return error.ClientSecretEmpty;
        if (client_secret.len > secret_size_max) return error.ClientSecretTooLong;
        for (client_secret) |byte| if (!isUnreserved(byte)) return error.ClientSecretInvalid;
        const path = try callbackPath(callback_url);
        const settings: Settings = .{
            .sso = sso,
            .client_secret = client_secret,
            .callback_path = path,
            .origin = originOf(callback_url),
            .unix_start = unix_start,
            .clock_start_ns = clock_start_ns,
        };
        assert(settings.callback_path.len > 1 and settings.callback_path[0] == '/');
        assert(path.len < callback_url.len);
        assert(std.mem.startsWith(u8, callback_url, settings.origin));
        return settings;
    }
};

/// The path of a callback URL `authorize.Settings.init` took, if a request can match it.
fn callbackPath(url: []const u8) SettingsError![]const u8 {
    assert(std.mem.startsWith(u8, url, "https://"));
    assert(url.len <= constants.sso_callback_url_size_max);
    const rest = url["https://".len..];
    const start = std.mem.findScalar(u8, rest, '/') orelse return error.CallbackPathInvalid;
    const end = std.mem.findScalar(u8, rest, '?') orelse rest.len;
    if (end < start) return error.CallbackPathInvalid; // A query before any path.
    const path = rest[start..end];
    const taken = [_][]const u8{ home_path, login_path, logout_path, characters_path, choose_path, remove_path, label_path, features_path, access_path, account_path, save_account_path, save_leave_path, admin_path, groups_path, change_groups_path, set_contact_path, remove_contact_path, confirm_page_path, confirm_contact_path, privacy_path };
    for (taken) |route_path| if (std.mem.eql(u8, path, route_path)) return error.CallbackPathInvalid;
    for (path, 0..) |byte, index| {
        if (byte != '/' and !isUnreserved(byte)) return error.CallbackPathInvalid;
        // A "." segment, or "//", which nginx would rewrite before it reached us.
        if (byte == '/' and index + 1 < path.len and (path[index + 1] == '.' or path[index + 1] == '/')) {
            return error.CallbackPathInvalid;
        }
    }
    assert(path.len > 1 and path[0] == '/');
    return path;
}

/// The scheme and host of a callback URL `callbackPath` took: up to its path's '/', less
/// an explicit ":443", which a browser's Origin header leaves out.
fn originOf(url: []const u8) []const u8 {
    assert(std.mem.startsWith(u8, url, "https://"));
    // `callbackPath` found a '/' after the host, before any '?'.
    const host_end = "https://".len + std.mem.findScalar(u8, url["https://".len..], '/').?;
    const with_port = url[0..host_end];
    const origin = if (std.mem.endsWith(u8, with_port, ":443")) with_port[0 .. with_port.len - ":443".len] else with_port;
    assert(origin.len > "https://".len);
    assert(std.mem.findScalar(u8, origin["https://".len..], '?') == null);
    return origin;
}

/// RFC 3986's unreserved characters.
fn isUnreserved(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or byte == '_' or byte == '~';
}

/// One token exchange's buffers, held from its submission until the pool hands its result
/// back, even when its wait has ended since.
pub const Exchange = struct {
    tag: ?u64 = null,
    request: [request_size]u8 = @splat(0),
    reply: [reply_size]u8 = @splat(0),
};

/// One link job, held from its submission until the driver hands its end back and the
/// login's next tick takes it, even when its wait has ended since.
pub const Held = struct {
    tag: ?u64 = null,
    /// The driver's end of the job, until the next tick takes it.
    ended: ?pg_driver.JobError!void = null,
    job: link_type.Link = undefined,
};

/// `/login`, and `/login?features=<set>` from the characters page's Add and Grant
/// buttons: the set (bit n for feature n, in decimal) names the features whose scopes the
/// login asks EVE for; none asks for no scope. A Grant also sends `scopes=<mask>`, the
/// known scopes the character's token holds already, asked for too, so the new token
/// holds every scope the stored one does and replaces it. A set naming a feature the table
/// doesn't, or a mask naming a scope the code doesn't know, is refused (400).
pub fn startLogin(self: anytype, index: u32, request: *const http_request.Request, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .login and wait.step == .free);
    assert(wait.features == 0);
    const end = std.mem.findScalar(u8, request.target, '?') orelse request.target.len;
    const query = request.target[@min(end + 1, request.target.len)..];
    const text = queryValue(query, "features") catch return self.settle(wait, .refused);
    if (text) |digits| wait.features = featuresOf(digits) orelse return self.settle(wait, .refused);
    const kept = queryValue(query, "scopes") catch return self.settle(wait, .refused);
    const extra: u64 = if (kept) |digits| scopesOf(digits) orelse return self.settle(wait, .refused) else 0;
    wait.asked = features.scopesFor(wait.features) | extra;
    assert(wait.asked & ~scopes.known == 0);
    authorize.drawToken(@TypeOf(self.*).Io, self.io, &wait.state) catch return self.settle(wait, .unavailable);
    authorize.drawToken(@TypeOf(self.*).Io, self.io, &wait.verifier) catch return self.settle(wait, .unavailable);
    const key = login_wait.keyFor(&wait.state);
    wait.key[0..key.len].* = key;
    const command = login_wait.store(wait.key[0..login_wait.key_len], &wait.verifier);
    self.send(index, .storing, command, now);
    assert(wait.step == .storing or wait.step == .answered);
}

/// A feature set in decimal, as the characters page writes it, if it names only features
/// the table has.
pub fn featuresOf(text: []const u8) ?features.Set {
    if (text.len == 0 or text.len > 19) return null;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return null;
    const value = std.fmt.parseUnsigned(i64, text, 10) catch return null;
    const set = features.setOf(value) catch return null;
    assert(set & ~features.known == 0);
    assert((set & 1) == 0);
    return set;
}

/// A mask of known scopes in decimal, as a Grant button writes it.
pub fn scopesOf(text: []const u8) ?u64 {
    if (text.len == 0 or text.len > 19) return null;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return null;
    const value = std.fmt.parseUnsigned(u64, text, 10) catch return null;
    if ((value & ~scopes.known) != 0) return null;
    assert(value <= scopes.known);
    return value;
}

pub fn startCallback(self: anytype, index: u32, request: *const http_request.Request, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .callback and wait.step == .free);
    const end = std.mem.findScalar(u8, request.target, '?') orelse request.target.len;
    const query = request.target[@min(end + 1, request.target.len)..];
    const code = queryValue(query, "code") catch return self.settle(wait, .refused);
    const state = queryValue(query, "state") catch return self.settle(wait, .refused);
    const code_text = code orelse return self.settle(wait, .refused);
    if (code_text.len == 0 or code_text.len > code_size_max) return self.settle(wait, .refused);
    for (code_text) |byte| if (!isUnreserved(byte)) return self.settle(wait, .refused);
    const cookies = request.header("Cookie") orelse "";
    const key = login_wait.callbackKey(state orelse "", cookies) catch {
        return self.settle(wait, .refused);
    };
    // A garbled or doubled session cookie names no one session: nothing to delete.
    if (session.idFromCookies(cookies) catch null) |old| {
        wait.old_session = old;
        wait.replaces = true;
    }
    @memcpy(wait.code[0..code_text.len], code_text);
    wait.code_len = @intCast(code_text.len);
    wait.key[0..key.len].* = key;
    self.send(index, .fetching, login_wait.fetch(wait.key[0..login_wait.key_len]), now);
    assert(wait.code_len > 0 and wait.code_len <= code_size_max);
}

/// `/`: the page at once when no session cookie names a session to look up, or
/// else the lookup.
pub fn startHome(self: anytype, index: u32, request: *const http_request.Request, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .home and wait.step == .free);
    const found = session.idFromCookies(request.header("Cookie") orelse "") catch {
        // Garbled or twice: no session, and the browser drops it.
        wait.clear_session = true;
        return self.settle(wait, .page);
    };
    const id = found orelse return self.settle(wait, .page);
    const key = session.keyFor(&id);
    wait.key[0..key.len].* = key;
    self.send(index, .looking_up, session.lookup(wait.key[0..session.key_len]), now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// `/logout`: refused unless the Origin is the site's; home at once when no session
/// cookie names a session, or else the session's deletion.
pub fn startLogout(self: anytype, index: u32, request: *const http_request.Request, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .logout and wait.step == .free);
    assert(request.method == .post);
    if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
    // A garbled or doubled session cookie names no one session to delete: the
    // browser drops it, and any session it held ends at its expiry.
    const found = session.idFromCookies(request.header("Cookie") orelse "") catch null;
    const id = found orelse return self.settle(wait, .redirect_out);
    const key = session.keyFor(&id);
    wait.key[0..key.len].* = key;
    self.send(index, .ending, session.logout(wait.key[0..session.key_len]), now);
    assert(wait.step == .ending or wait.step == .answered);
}

/// The page for the session the lookup found; with none, or a stored value that
/// can't be a session, the page without one, clearing the cookie. With a session, the
/// setup checklist is read first (login_setup.zig); then, when the config names first
/// admins, the user's characters, so the page links the admin space only for a person
/// who may open it.
pub fn onLookup(self: anytype, index: u32, result: commands.Result, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .looking_up and wait.tag == 0);
    assert(wait.name_len == 0);
    const found = session.holderOf(result) catch |err| switch (err) {
        error.StoreRefused => return self.finish(index, .unavailable),
        error.StoredValueInvalid => null,
    };
    const holder = found orelse {
        wait.clear_session = true;
        return self.finish(index, .page);
    };
    const name = holder.nameSlice();
    @memcpy(wait.name[0..name.len], name);
    wait.name_len = holder.name_len;
    assert(!wait.clear_session and wait.name_len > 0);
    wait.user = holder.user;
    login_setup.submitSetup(self, index, now);
}

pub fn claimAnswer(err: login_wait.ClaimError) Answer {
    const answer: Answer = switch (err) {
        error.StoreRefused => .unavailable,
        // Expired, claimed by another callback, or never ours.
        error.LoginUnknown, error.LoginClaimed, error.StoredValueInvalid => .refused,
    };
    assert(answer == .unavailable or answer == .refused);
    assert((answer == .unavailable) == (err == error.StoreRefused));
    return answer;
}

pub fn startExchange(self: anytype, index: u32) void {
    const wait = &self.waits[index];
    assert(wait.step == .claiming and wait.tag == 0);
    const slot = for (self.exchanges, 0..) |exchange, at| {
        if (exchange.tag == null) break at;
    } else return self.finish(index, .unavailable);
    const exchange = &self.exchanges[slot];
    const len = writeExchange(self, wait, &exchange.request);
    const tag = self.nextTag(index);
    const request: tls.Request = .{ .host = .login, .bytes = exchange.request[0..len], .response = &exchange.reply };
    self.outgoing.submit(tag, request) catch |err| switch (err) {
        error.PoolFull => {
            wipeExchange(self, slot);
            return self.finish(index, .unavailable);
        },
    };
    exchange.tag = tag;
    wait.exchange = @intCast(slot);
    wait.step = .exchanging;
    wait.tag = tag;
    // The verifier and the code went out in the request: neither is needed again.
    std.crypto.secureZero(u8, &wait.verifier);
    std.crypto.secureZero(u8, &wait.code);
    assert(exchange.tag == wait.tag);
}

/// Writes the exchange's request; returns its length.
pub fn writeExchange(self: anytype, wait: *const Wait, buffer: *[request_size]u8) u32 {
    assert(wait.code_len > 0 and wait.code_len <= code_size_max);
    assert(self.basic_len > "Basic ".len);
    const body_len = form_code.len + wait.code_len + form_verifier.len + login_wait.token_len;
    // Every part at its longest, the body's length with as many digits as its longest has.
    const body_max = form_code.len + code_size_max + form_verifier.len + login_wait.token_len;
    comptime assert(exchange_head.len + token_endpoint.basic_size_max + exchange_fields.len + std.fmt.count("{d}", .{body_max}) +
        "\r\n\r\n".len + body_max <= request_size);
    assert(body_len <= body_max and self.basic_len <= token_endpoint.basic_size_max);
    var stream: std.Io.Writer = .fixed(buffer);
    stream.print("{s}{s}{s}{d}\r\n\r\n{s}{s}{s}{s}", .{
        exchange_head, self.basic[0..self.basic_len], exchange_fields,
        body_len,      form_code,                     wait.code[0..wait.code_len],
        form_verifier, &wait.verifier,
    }) catch unreachable;
    const len: u32 = @intCast(stream.end);
    assert(len <= exchange_size_max);
    return len;
}

pub fn onExchange(self: anytype, done: outgoing_type.Done, now: u64) void {
    const slot = for (self.exchanges, 0..) |exchange, at| {
        if (exchange.tag == done.tag) break at;
    } else unreachable; // Only exchanges go to the pool with a tag.
    assert(slot < self.exchanges.len);
    self.exchanges[slot].tag = null;
    const exchange = &self.exchanges[slot];
    // The request held the code, the verifier and the client secret, and the reply
    // holds the tokens: none is needed past this call, whatever happens to the wait.
    defer wipeExchange(self, slot);
    const index = self.waitOf(done.tag) orelse return;
    const wait = &self.waits[index];
    assert(wait.step == .exchanging and wait.exchange.? == slot);
    wait.exchange = null;
    wait.tag = 0;
    // SSO down, slow or with a bad certificate: a retry may work.
    const len = done.result catch return self.finish(index, .unavailable);
    const outcome = checkTokens(self, exchange.reply[0..len], now, &wait.sealed);
    // EVE refused the code: this login is over. Anything else may work on a retry.
    const character = outcome catch |err| {
        return self.finish(index, if (err == error.CodeRefused) .refused else .unavailable);
    };
    startSession(self, index, &character, now);
}

pub const ExchangeError = reply.Error || keys.VerifyError || tokens.seal.SealError || error{
    /// EVE refused the code: expired, used, or not this application's.
    CodeRefused,
    /// No token keys yet: `attachStorage` hasn't run.
    KeysMissing,
    StatusUnexpected,
    TokenReplyInvalid,
};

/// Overwrites an exchange's request and reply once the pool is done with them, so
/// the secrets they carried can't outlive their use.
pub fn wipeExchange(self: anytype, slot: usize) void {
    const exchange = &self.exchanges[slot];
    assert(exchange.tag == null); // The pool no longer holds either buffer.
    // No wait still names the slot, so nothing reads the buffers again.
    for (self.waits) |wait| assert(wait.exchange == null or wait.exchange.? != slot);
    std.crypto.secureZero(u8, &exchange.request);
    std.crypto.secureZero(u8, &exchange.reply);
}

/// Reads the exchange's reply and checks its access token: the character it names.
/// Then seals the refresh token for that character into `sealed`. Both tokens' copies
/// are wiped before this returns, on every path.
pub fn checkTokens(self: anytype, bytes: []u8, now: u64, sealed: *tokens.Sealed) ExchangeError!jwt.Character {
    assert(bytes.len <= reply_size);
    assert(now >= self.settings.clock_start_ns);
    const token_keys = self.token_keys orelse return error.KeysMissing;
    const parsed = try reply.parse(bytes);
    // 400 is EVE's invalid_grant: the code is spent or not ours. A 401 is a client
    // secret EVE refuses, the install's fault, not the pilot's.
    if (parsed.status == 400) return error.CodeRefused;
    if (parsed.status != 200) return error.StatusUnexpected;
    var token: [jwt.token_size_max]u8 = undefined;
    defer std.crypto.secureZero(u8, &token);
    var refresh: tokens.Plain = .{};
    defer refresh.wipe();
    const got = try token_endpoint.tokenFields(parsed.body, &token, &refresh.bytes);
    refresh.len = @intCast(got.refresh_len);
    const len = got.access_len;
    const seconds: i64 = @intCast((now - self.settings.clock_start_ns) / std.time.ns_per_s);
    var character: jwt.Character = undefined;
    try self.cache.verify(token[0..len], self.settings.sso.client_id, self.settings.unix_start + seconds, &character);
    try tokens.seal.seal(@TypeOf(self.*).Io, self.io, token_keys, .esi_refresh, character.id, refresh.slice(), sealed);
    assert(character.id != 0 and character.name_len > 0);
    // `tokenFields` found both tokens, each non-empty.
    assert(len > 0 and refresh.len > 0);
    return character;
}

/// Keeps the checked character, then reads the session the request named, if any,
/// for the user it names, before linking.
pub fn startSession(self: anytype, index: u32, character: *const jwt.Character, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .exchanging and wait.tag == 0);
    assert(character.id != 0);
    wait.character = character.*;
    if (!wait.replaces) return startLink(self, index, null, now);
    const key = session.keyFor(&wait.old_session);
    wait.key[0..key.len].* = key;
    self.send(index, .reading, session.lookup(wait.key[0..session.key_len]), now);
    if (wait.step == .answered) self.queue(index);
}

/// Submits the job that links the wait's character to `session_user`'s user, or to
/// one of its own.
pub fn startLink(self: anytype, index: u32, session_user: ?session.UserId, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .exchanging or wait.step == .reading);
    assert(wait.tag == 0 and wait.character.id != 0);
    const storage = self.storage orelse return self.finish(index, .unavailable);
    if (storage.stopping) return self.finish(index, .unavailable);
    const slot = for (self.links, 0..) |held, at| {
        if (held.tag == null) break at;
    } else return self.finish(index, .unavailable);
    const held = &self.links[slot];
    held.job = .init(&wait.character, session_user, &wait.sealed);
    const tag = self.nextTag(index);
    storage.submitTimed(tag, held.job.exchange(), now, link_timeout_ns) catch |err| switch (err) {
        error.QueueFull => return self.finish(index, .unavailable),
    };
    held.tag = tag;
    wait.step = .linking;
    wait.tag = tag;
    assert(held.ended == null);
}

/// Hands the end of the link job in `slot` to its wait, if it still waits: the
/// user and their main for the new session, a refusal, or a retry.
pub fn onLinked(self: anytype, slot: usize, now: u64) void {
    const held = &self.links[slot];
    const tag = held.tag.?;
    // A job that ended well holds its result; one that didn't, why not.
    // A job that ended at a refusal or a lost race holds its failure, not a result.
    const result: ?link_type.Result = if (held.ended.?) |_| held.job.result else |_| null;
    if (held.ended.?) |_| assert((result == null) == (held.job.failure != null)) else |_| {}
    // The job's copy of the sealed token is stored or given up: nothing reads it again.
    std.crypto.secureZero(u8, std.mem.asBytes(&held.job.sealed));
    held.* = .{};
    const index = self.waitOf(tag) orelse return;
    const wait = &self.waits[index];
    assert(wait.step == .linking and wait.exchange == null);
    wait.tag = 0;
    // Postgres down, slow or refusing, or a race lost: a retry may work.
    const linked = switch (result orelse return self.finish(index, .unavailable)) {
        // Another user holds the character, or the session's user is full.
        .elsewhere, .full => return self.finish(index, .refused),
        .linked => |linked| linked,
    };
    const name = linked.nameSlice();
    @memcpy(wait.name[0..name.len], name);
    wait.name_len = linked.name_len;
    wait.user = linked.user;
    if (!wait.replaces) return createSession(self, index, now);
    const key = session.keyFor(&wait.old_session);
    wait.key[0..key.len].* = key;
    self.send(index, .replacing, session.logout(wait.key[0..session.key_len]), now);
    if (wait.step == .answered) self.queue(index);
}

pub fn createSession(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .linking or wait.step == .replacing);
    assert(wait.tag == 0);
    assert(wait.user != 0 and wait.name_len > 0);
    wait.session_id = session.newId(@TypeOf(self.*).Io, self.io) catch return self.finish(index, .unavailable);
    const key = session.keyFor(&wait.session_id);
    wait.key[0..key.len].* = key;
    // The user and their main's name: the page reads both back from the session.
    const command = session.create(wait.key[0..session.key_len], wait.user, wait.name[0..wait.name_len], &wait.value_text);
    self.send(index, .creating, command, now);
    if (wait.step == .answered) self.queue(index);
}

/// Renders the page for the wait into this login's buffer, with its headers.
pub fn page(self: anytype, wait: *const Wait, count: *u32) []const u8 {
    assert(wait.route == .home and count.* == 1);
    assert(wait.name_len <= session.name_size_max);
    self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
    count.* = 2;
    if (wait.clear_session) {
        self.headers[2] = .{ .name = "Set-Cookie", .value = session.clear_cookie };
        count.* = 3;
    }
    const name: ?[]const u8 = if (wait.name_len > 0) wait.name[0..wait.name_len] else null;
    const admin_link = name != null and admin.mayEnter(wait.permissions);
    // The setup line only while something is missing, and only with a session.
    assert(wait.setup_done <= wait.setup_total);
    const missing: ?today_list.Setup = if (name != null and wait.setup_done < wait.setup_total)
        .{ .done = wait.setup_done, .total = wait.setup_total }
    else
        null;
    // The list of what needs the pilot, in their timezone; a read that failed says so.
    const job = if (wait.today) |slot| login_today.jobOf(self, slot) else null;
    var zone: tz.Zone = undefined;
    const zoned = if (job) |read| read.head.timezone.len > 0 and
        (if (tz.load(read.head.timezone.slice(), &zone)) |_| true else |_| false) else false;
    const view: today_list.View = .{ .job = job, .setup = missing, .zone = if (zoned) &zone else null };
    // The page's fixed parts, the longest name, escaped, and the longest list fit
    // (`page_size_max`).
    const alerts_new: u8 = if (name != null) wait.alerts_new else 0;
    comptime assert(page_size_max <= @typeInfo(@FieldType(@TypeOf(self.*), "page_buffer")).array.len);
    const written = renderPage(&self.page_buffer, name, if (name != null) &view else null, alerts_new, admin_link) catch unreachable;
    assert(written.len > 0 and written.ptr == &self.page_buffer);
    return written;
}

pub fn redirectEve(self: anytype, wait: *const Wait, count: *u32) http_response.Status {
    assert(wait.route == .login and count.* == 1);
    const settings = &self.settings;
    // The scopes the chosen features read with: names from the code's own list, every one
    // of which was checked when the server started (`checkRedirect`).
    var names: [scopes.all.len][]const u8 = undefined;
    assert(wait.asked & ~scopes.known == 0);
    const asked = scopes.names(wait.asked, &names);
    const url = authorize.urlFor(&settings.sso, asked, &wait.state, &wait.verifier, &self.url_buffer) catch unreachable;
    const cookie = login_wait.setCookie(&wait.state, self.cookie_buffer[0..login_wait.set_cookie_len]);
    self.headers[1] = .{ .name = "Location", .value = url };
    self.headers[2] = .{ .name = "Set-Cookie", .value = cookie };
    count.* = 3;
    assert(std.mem.startsWith(u8, url, authorize.endpoint));
    return .found;
}

pub fn redirectHome(self: anytype, wait: *const Wait, count: *u32) http_response.Status {
    assert(wait.route == .callback and count.* == 2);
    const cookie = session.setCookie(&wait.session_id, self.cookie_buffer[0..session.set_cookie_len]);
    self.headers[2] = .{ .name = "Location", .value = "/" };
    self.headers[3] = .{ .name = "Set-Cookie", .value = cookie };
    count.* = 4;
    assert(std.mem.startsWith(u8, cookie, session.cookie_name ++ "="));
    return .found;
}

const page_start = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Coalition Connection</title>
    \\</head>
    \\<body>
    \\<h1>Coalition Connection</h1>
    \\
);
const page_logged_out = html.markup(
    \\<p><a href="/login">Log in with EVE Online</a></p>
    \\<p><a href="/privacy">Privacy: what this site keeps about you</a></p>
    \\
);
const page_name_start = html.markup("<p>Logged in as <strong>");
const page_name_end = html.markup("</strong>.</p>\n");
const page_logout = html.markup(
    \\<form method="post" action="/logout"><button type="submit">Log out</button></form>
    \\
);
const page_links_heading = html.markup("<h2>Pages</h2>\n");
const page_links = html.markup(
    \\<p><a href="/characters">Your characters</a></p>
    \\<p><a href="/my-characters">My characters: skills, places, ships and wallets</a></p>
    \\<p><a href="/inventory">Inventory: everything your characters own, and where</a></p>
    \\<p><a href="/blueprints">Blueprints: every original and copy you own, and its research</a></p>
    \\<p><a href="/build">Build: can I build it, and what does it take</a></p>
    \\<p><a href="/industry">Industry: slots, planets, jobs and colonies of every character</a></p>
    \\<p><a href="/planets">Planets: your colonies, and the planners</a></p>
    \\<p><a href="/dens">Mercenary dens: your dens and the operations they offer</a></p>
    \\<p><a href="/contracts">Contracts: yours and your corporations'</a></p>
    \\<p><a href="/projects">Projects: your corporations' projects and their pay</a></p>
    \\<p><a href="/notifications">Notifications</a>
);
const page_notes_new = html.markup(" (");
const page_notes_new_end = html.markup(" new)");
const page_notes_many = html.markup(" (more than " ++ std.fmt.comptimePrint("{d}", .{setup_type.alerts_new_max}) ++ " new)");
const page_links_rest = html.markup(
    \\</p>
    \\<p><a href="/account">Your account: timezone and when you play</a></p>
    \\<p><a href="/groups">Your groups</a></p>
    \\
);
/// Digits of the new alerts' count at its longest.
const digits_max: u32 = 3;
const page_admin_link = html.markup(
    \\<p><a href="/admin/">Admin</a></p>
    \\
);
const page_end = html.markup(
    \\</body>
    \\</html>
    \\
);
/// The longest page: its fixed parts with the logged-in lines, and the longest name with
/// every byte escaped at its longest.
pub const page_size_max: u32 = page_start.trusted_bytes.len + page_name_start.trusted_bytes.len +
    session.name_size_max * html.render.escape_expansion_max + page_name_end.trusted_bytes.len + page_logout.trusted_bytes.len +
    page_links_heading.trusted_bytes.len + page_links.trusted_bytes.len +
    page_notes_many.trusted_bytes.len + page_links_rest.trusted_bytes.len +
    today_list.size_max + digits_max + page_admin_link.trusted_bytes.len + page_end.trusted_bytes.len;

comptime {
    assert(page_logged_out.trusted_bytes.len <= page_name_start.trusted_bytes.len + page_name_end.trusted_bytes.len +
        page_logout.trusted_bytes.len + page_links.trusted_bytes.len);
    // The page and its head fit one response buffer.
    assert(page_size_max + constants.http_response_head_room <= constants.http_response_size_max);
}

/// Writes the page into `buffer`: who `name` is, escaped, with the logout button, the list
/// of what needs them (with the setup line while something is missing) and, when
/// `admin_link`, a link to the admin space; or with no name the login button.
fn renderPage(buffer: *[page_size_max]u8, name: ?[]const u8, list: ?*const today_list.View, alerts_new: u8, admin_link: bool) html.render.Error![]const u8 {
    assert(name == null or (name.?.len > 0 and name.?.len <= session.name_size_max));
    assert(alerts_new <= setup_type.alerts_new_max + 1 and (alerts_new == 0 or name != null));
    assert(!admin_link or name != null);
    assert((list == null) == (name == null));
    var writer: html.Writer = .init(buffer);
    try writer.raw(page_start);
    if (name) |text| {
        try writer.raw(page_name_start);
        try writer.text(text);
        try writer.raw(page_name_end);
        try writer.raw(page_logout);
        try today_list.write(&writer, list.?);
        try writer.raw(page_links_heading);
        try writer.raw(page_links);
        try writeNew(&writer, alerts_new);
        try writer.raw(page_links_rest);
        if (admin_link) try writer.raw(page_admin_link);
    } else {
        try writer.raw(page_logged_out);
    }
    try writer.raw(page_end);
    const written = writer.written();
    assert(std.mem.endsWith(u8, written, "</html>\n"));
    return written;
}

/// After the notifications link: how many alerts are new, when any are.
fn writeNew(writer: *html.Writer, alerts_new: u8) html.render.Error!void {
    assert(alerts_new <= setup_type.alerts_new_max + 1);
    assert(writer.context == .text);
    if (alerts_new == 0) return;
    if (alerts_new > setup_type.alerts_new_max) return writer.raw(page_notes_many);
    var digits: [digits_max]u8 = undefined;
    try writer.raw(page_notes_new);
    try writer.text(fits.print(&digits, "{d}", .{alerts_new}));
    try writer.raw(page_notes_new_end);
}

comptime {
    assert(@sizeOf(Held) <= constants.login_link_size_max);
    assert(links_max > 0 and links_max <= constants.postgres_jobs_max);
    // The cap still leaves the usual longest job, which runs `NameMain` once, its time.
    assert(link_timeout_ns >= (link_type.statements_max - 1) * constants.postgres_query_timeout_ns);
}

test "home page: the notifications link says how many alerts are new, when any are" {
    const static = struct {
        var buffer: [page_size_max]u8 = undefined;
    };
    const list: today_list.View = .{ .job = null, .setup = null, .zone = null };
    const none = try renderPage(&static.buffer, "Ann Bee", &list, 0, false);
    try std.testing.expect(std.mem.find(u8, none, "<a href=\"/notifications\">Notifications</a></p>") != null);
    const some = try renderPage(&static.buffer, "Ann Bee", &list, 7, false);
    try std.testing.expect(std.mem.find(u8, some, "<a href=\"/notifications\">Notifications</a> (7 new)</p>") != null);
    const most = try renderPage(&static.buffer, "Ann Bee", &list, setup_type.alerts_new_max, false);
    try std.testing.expect(std.mem.find(u8, most, "Notifications</a> (100 new)</p>") != null);
    const many = try renderPage(&static.buffer, "Ann Bee", &list, setup_type.alerts_new_max + 1, false);
    try std.testing.expect(std.mem.find(u8, many, "Notifications</a> (more than 100 new)</p>") != null);
    const out = try renderPage(&static.buffer, null, null, 0, false);
    try std.testing.expect(std.mem.find(u8, out, "/notifications") == null);
}
