//! Refreshing a stored token (roadmap core 18, part 3): before an ESI read on a pilot's
//! behalf, trade the character's sealed refresh token at EVE for a new access token.
//!
//! Job:
//!   `start` opens a character's stored row, writes the refresh request (RFC 6749, section
//!   6) with the token percent-encoded, wipes the plain token and hands the request to the
//!   outgoing pool under the caller's tag. `finish` takes the pool's result for that tag and
//!   reads EVE's reply into one of three outcomes:
//!     refreshed: a 200 with both tokens. The new refresh token is sealed under the current
//!       key at once, because EVE may rotate it and the old one may stop working. The access
//!       token is kept only when it checks out (sso/keys.zig); one that can't be checked yet
//!       (no keys, or the clock) is dropped, and the new refresh token still kept. The
//!       caller stores the sealed token with store.Refreshed.
//!     refused: a 400 whose body is EVE's `invalid_grant`: the pilot revoked the grant or
//!       the character changed hands. The caller deletes the row with store.Forget; with no
//!       token stored, the character needs a new login.
//!     failed: SSO down, slow, an unexpected status, an unreadable reply, an access token
//!       that verifies but names another character, or a new token that couldn't be
//!       sealed. The row stays as it was, for a later try.
//!   Store.Refreshed and store.Forget both name the row's `stored_at` as it was read: a
//!   login or a refresh sets it, the re-encrypt sweep leaves it, so a token stored
//!   meanwhile is never overwritten or deleted, and a row the sweep moved still is.
//!   One character has at most one refresh in flight, since a second would send a token
//!   the first may have rotated.
//!
//! Generic over the I/O type (random bytes for nonces) and the outgoing side, `Out`, with
//! `submit(tag: u64, request: tls.Request) !void` (src/live/outgoing.zig), so tests drive
//! it with a scripted SSO.
//!
//! Inputs:
//!   Stored rows (outside data: opening one is a named error); the pool's results; EVE's
//!   replies (outside data: every check is an outcome, never an assertion).
//!
//! Outputs:
//!   Outcomes in fixed slots, read with `result` and freed with `release`. A slot's request
//!   held the client secret and the token, and its reply held new tokens: both are wiped
//!   when `finish` returns, and the access token and the sealed token on `release`.
//!
//! Limits (src/constants.zig):
//!   token_refreshes_max, token_refresh_request_size_max, sso_token_reply_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const tls = @import("../net/tls.zig");
const reply = @import("../net/reply.zig");
const jwt = @import("../sso/jwt.zig");
const sso_keys = @import("../sso/keys.zig");
const endpoint = @import("../sso/token_endpoint.zig");
const keys_file = @import("keys.zig");
const seal = @import("seal.zig");

pub const refreshes_max = constants.token_refreshes_max;
pub const reply_size = constants.sso_token_reply_size_max;
pub const access_size_max = jwt.token_size_max;

const form_refresh = "grant_type=refresh_token&refresh_token=";
const encoded_size_max = form_refresh.len + 3 * seal.token_size_max;

/// The longest request: the longest token, every byte percent-encoded, and five digits of
/// length.
pub const request_size = head_size_max + encoded_size_max;
const head_size_max = endpoint.head.len + endpoint.basic_size_max + endpoint.fields.len + 5 + 4;

comptime {
    assert(request_size <= constants.token_refresh_request_size_max);
    // The body's length is written in at most the five digits `head_size_max` counts.
    assert(encoded_size_max < 100_000);
    assert(refreshes_max > 0 and refreshes_max <= std.math.maxInt(u8));
    assert(reply_size == endpoint.reply_size_max);
    assert(reply_size > access_size_max);
}

pub const Outcome = enum(u8) { refreshed, refused, failed };

/// What the access token's checks say.
const Access = enum(u8) { valid, unverifiable, other_character };

pub const SettingsError = error{ ClientIdInvalid, SecretInvalid };

/// The application's client ID, for checking the access token, and its Basic
/// authorization, written once at startup.
pub const Settings = struct {
    client_id: [constants.sso_client_id_size_max]u8,
    client_id_len: u32,
    basic: [endpoint.basic_size_max]u8,
    basic_len: u32,

    /// Both values must be unreserved characters only, as the login requires, so the
    /// Basic authorization is the one EVE expects.
    pub fn init(client_id: []const u8, secret: []const u8) SettingsError!Settings {
        if (client_id.len == 0 or client_id.len > constants.sso_client_id_size_max) return error.ClientIdInvalid;
        if (secret.len == 0 or secret.len > constants.sso_client_secret_size_max) return error.SecretInvalid;
        for (client_id) |byte| if (!endpoint.isUnreserved(byte)) return error.ClientIdInvalid;
        for (secret) |byte| if (!endpoint.isUnreserved(byte)) return error.SecretInvalid;
        var settings: Settings = .{ .client_id = @splat(0), .client_id_len = @intCast(client_id.len), .basic = @splat(0), .basic_len = 0 };
        @memcpy(settings.client_id[0..client_id.len], client_id);
        settings.basic_len = endpoint.writeBasic(&settings.basic, client_id, secret);
        assert(settings.basic_len > "Basic ".len);
        assert(settings.basic_len <= endpoint.basic_size_max);
        return settings;
    }

    pub fn clientId(settings: *const Settings) []const u8 {
        assert(settings.client_id_len > 0);
        assert(settings.client_id_len <= settings.client_id.len);
        return settings.client_id[0..settings.client_id_len];
    }
};

pub const StartError = seal.OpenError || error{
    /// Every slot holds a refresh: try again once one is released.
    Busy,
    /// The outgoing pool has no slot for another request.
    PoolFull,
    /// The character's token is being refreshed already.
    InFlight,
};

/// One slot's outcome, valid until `release`.
pub const Result = struct {
    character_id: u64,
    outcome: Outcome,
    /// The row's `stored_at` as read, in microseconds: the condition of the caller's write.
    stored_at_us: i64,
    /// The new refresh token, sealed: set only when `outcome` is `refreshed`.
    sealed: ?*const seal.Sealed,
    /// The new access token, when it checked out; empty otherwise.
    access: []const u8,
};

pub const Counts = struct {
    started: u64 = 0,
    refreshed: u64 = 0,
    refused: u64 = 0,
    failed: u64 = 0,
    /// Refreshed, but the access token couldn't be checked: the new refresh token is kept.
    access_unverifiable: u64 = 0,
    /// A 200 whose access token verifies but names another character: counted in `failed`.
    other_character: u64 = 0,
    /// A 200 whose new refresh token couldn't be sealed: counted in `failed` too.
    seal_failed: u64 = 0,
};

const State = enum(u8) { free, sending, ended };

const Slot = struct {
    state: State = .free,
    tag: u64 = 0,
    character_id: u64 = 0,
    outcome: Outcome = .failed,
    stored_at_us: i64 = 0,
    access_len: u32 = 0,
    access: [access_size_max]u8 = @splat(0),
    sealed: seal.Sealed = undefined,
    request: [request_size]u8 = @splat(0),
    reply: [reply_size]u8 = @splat(0),
};

pub fn Refresher(comptime IO: type, comptime Out: type) type {
    return struct {
        const Self = @This();

        io: *IO,
        out: *Out,
        keys: *const keys_file.Keys,
        cache: *sso_keys.Cache,
        settings: *const Settings,
        slots: [refreshes_max]Slot = @splat(.{}),
        counts: Counts = .{},

        /// Opens `stored`, the row of `character_id` read with `stored_at_us`, and sends
        /// its refresh to EVE; the result comes back through `finish` under `tag`, which no
        /// other slot may hold. Returns the slot.
        pub fn start(self: *Self, tag: u64, character_id: u64, stored: seal.Stored, stored_at_us: i64) StartError!u32 {
            assert(character_id != 0);
            for (&self.slots) |*slot| {
                if (slot.state == .free) continue;
                assert(slot.tag != tag);
                if (slot.character_id == character_id) return error.InFlight;
            }
            const index = for (&self.slots, 0..) |*slot, at| {
                if (slot.state == .free) break at;
            } else return error.Busy;
            const slot = &self.slots[index];
            var plain: seal.Plain = .{};
            defer plain.wipe();
            try seal.open(self.keys, stored, .esi_refresh, character_id, &plain);
            assert(std.mem.allEqual(u8, &slot.request, 0));
            const len = writeRequest(self.settings, plain.slice(), &slot.request);
            const request: tls.Request = .{ .host = .login, .bytes = slot.request[0..len], .response = &slot.reply };
            self.out.submit(tag, request) catch |err| {
                std.crypto.secureZero(u8, &slot.request);
                return err;
            };
            slot.state = .sending;
            slot.tag = tag;
            slot.character_id = character_id;
            slot.outcome = .failed;
            slot.access_len = 0;
            slot.stored_at_us = stored_at_us;
            self.counts.started += 1;
            return @intCast(index);
        }

        /// Takes the pool's result for `tag`; returns its slot, or null when no refresh was
        /// sent under it (the tag is another component's). `now_unix` is EVE's clock, for
        /// the access token's expiry.
        pub fn finish(self: *Self, tag: u64, fetched: tls.FetchError!u32, now_unix: i64) ?u32 {
            const index = for (&self.slots, 0..) |*slot, at| {
                if (slot.state == .sending and slot.tag == tag) break at;
            } else return null;
            const slot = &self.slots[index];
            assert(slot.access_len == 0);
            slot.state = .ended;
            // The request held the client secret and the token, the reply the new tokens:
            // the pool is done with both, and nothing reads them past this call.
            defer std.crypto.secureZero(u8, &slot.request);
            defer std.crypto.secureZero(u8, &slot.reply);
            slot.outcome = if (fetched) |len| self.readReply(slot, len, now_unix) else |_| .failed;
            switch (slot.outcome) {
                .refreshed => self.counts.refreshed += 1,
                .refused => self.counts.refused += 1,
                .failed => self.counts.failed += 1,
            }
            assert(slot.outcome == .refreshed or slot.access_len == 0);
            return @intCast(index);
        }

        /// The outcome of an ended slot.
        pub fn result(self: *const Self, index: u32) Result {
            assert(index < refreshes_max);
            const slot = &self.slots[index];
            assert(slot.state == .ended);
            assert(slot.outcome == .refreshed or slot.access_len == 0);
            return .{
                .character_id = slot.character_id,
                .outcome = slot.outcome,
                .stored_at_us = slot.stored_at_us,
                .sealed = if (slot.outcome == .refreshed) &slot.sealed else null,
                .access = slot.access[0..slot.access_len],
            };
        }

        /// Frees an ended slot, wiping its access token and sealed token.
        pub fn release(self: *Self, index: u32) void {
            assert(index < refreshes_max);
            const slot = &self.slots[index];
            assert(slot.state == .ended);
            // `finish` wiped the request and the reply, and any access token not kept.
            assert(std.mem.allEqual(u8, &slot.request, 0));
            assert(std.mem.allEqual(u8, slot.access[slot.access_len..], 0));
            std.crypto.secureZero(u8, &slot.access);
            std.crypto.secureZero(u8, std.mem.asBytes(&slot.sealed));
            slot.* = .{};
        }

        /// Reads EVE's reply of `len` bytes in `slot`'s buffer into an outcome.
        fn readReply(self: *Self, slot: *Slot, len: u32, now_unix: i64) Outcome {
            assert(slot.state == .ended);
            assert(len <= slot.reply.len);
            const parsed = reply.parse(slot.reply[0..len]) catch return .failed;
            // Only EVE's invalid_grant ends a grant: a 400 for anything else (a request it
            // can't read) is this code's fault, and the token stays.
            if (parsed.status == 400) return if (endpoint.isInvalidGrant(parsed.body)) .refused else .failed;
            if (parsed.status != 200) return .failed;
            var refresh: seal.Plain = .{};
            defer refresh.wipe();
            const tokens = endpoint.tokenFields(parsed.body, &slot.access, &refresh.bytes) catch {
                std.crypto.secureZero(u8, &slot.access);
                return .failed;
            };
            refresh.len = @intCast(tokens.refresh_len);
            const access = self.accessChecks(slot.access[0..tokens.access_len], slot.character_id, now_unix);
            if (access != .valid) std.crypto.secureZero(u8, &slot.access);
            // A grant for someone else is never stored as this character's.
            if (access == .other_character) {
                self.counts.other_character += 1;
                return .failed;
            }
            seal.seal(IO, self.io, self.keys, .esi_refresh, slot.character_id, refresh.slice(), &slot.sealed) catch {
                std.crypto.secureZero(u8, &slot.access);
                self.counts.seal_failed += 1;
                return .failed;
            };
            if (access == .valid) slot.access_len = tokens.access_len else self.counts.access_unverifiable += 1;
            assert(slot.access_len == 0 or slot.access_len == tokens.access_len);
            return .refreshed;
        }

        /// Whether the access token verifies, and whether it names the character refreshed.
        fn accessChecks(self: *Self, access: []const u8, character_id: u64, now_unix: i64) Access {
            assert(access.len > 0 and access.len <= access_size_max);
            assert(character_id != 0);
            var character: jwt.Character = undefined;
            self.cache.verify(access, self.settings.clientId(), now_unix, &character) catch return .unverifiable;
            assert(character.id != 0);
            return if (character.id == character_id) .valid else .other_character;
        }

        /// Checks every slot's state against its fields. Tests call it.
        pub fn checkInvariants(self: *const Self) void {
            var sending: u64 = 0;
            for (&self.slots, 0..) |*slot, at| {
                if (slot.state == .sending) sending += 1;
                if (slot.state != .ended) assert(slot.access_len == 0);
                if (slot.state == .free) continue;
                assert(slot.character_id != 0);
                // One refresh a character, one slot a tag.
                for (self.slots[at + 1 ..]) |*other| {
                    if (other.state == .free) continue;
                    assert(other.character_id != slot.character_id and other.tag != slot.tag);
                }
            }
            const ended = self.counts.refreshed + self.counts.refused + self.counts.failed;
            assert(ended + sending == self.counts.started);
        }
    };
}

/// Writes the refresh request for `token`; returns its length.
fn writeRequest(settings: *const Settings, token: []const u8, buffer: *[request_size]u8) u32 {
    assert(token.len > 0 and token.len <= seal.token_size_max);
    assert(settings.basic_len > "Basic ".len and settings.basic_len <= endpoint.basic_size_max);
    var encoded_len: u32 = 0;
    for (token) |byte| encoded_len += if (endpoint.isUnreserved(byte)) 1 else 3;
    // Every part at its longest: the body's length with as many digits as its longest has,
    // and every byte of the token percent-encoded.
    comptime assert(endpoint.head.len + endpoint.basic_size_max + endpoint.fields.len +
        std.fmt.count("{d}\r\n\r\n", .{encoded_size_max}) + encoded_size_max <= request_size);
    assert(form_refresh.len + encoded_len <= encoded_size_max);
    var stream: std.Io.Writer = .fixed(buffer);
    stream.print("{s}{s}{s}{d}\r\n\r\n{s}", .{
        endpoint.head,                  settings.basic[0..settings.basic_len], endpoint.fields,
        form_refresh.len + encoded_len, form_refresh,
    }) catch unreachable;
    for (token) |byte| {
        if (endpoint.isUnreserved(byte)) {
            stream.writeByte(byte) catch unreachable;
        } else {
            stream.print("%{X:0>2}", .{byte}) catch unreachable;
        }
    }
    const len: u32 = @intCast(stream.end);
    assert(len <= request_size);
    return len;
}

test {
    _ = @import("refresh_test.zig");
}
