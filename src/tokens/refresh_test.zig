//! Tests for refresh.zig: the request, each outcome, the start errors, and a seeded
//! simulation with SSO down, refused refreshes and rotated tokens.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const testing = std.testing;
const tls = @import("../net/tls.zig");
const io = @import("../io/root.zig");
const jwt = @import("../sso/jwt.zig");
const sso_keys = @import("../sso/keys.zig");
const vectors = @import("../sso/jwt_vectors.zig");
const keys_file = @import("keys.zig");
const seal = @import("seal.zig");
const store = @import("store.zig");
const refresh = @import("refresh.zig");

comptime {
    assert(builtin.is_test);
}

/// The character `vectors.valid` names.
const character: u64 = 2112625428;
const secret = "s3cret";

/// Random bytes from a seeded stream, failing every draw while `failing` is set.
const TestRandom = struct {
    prng: std.Random.DefaultPrng,
    failing: bool = false,

    pub fn randomBytes(self: *TestRandom, buffer: []u8) io.RandomError!void {
        assert(buffer.len > 0);
        if (self.failing) return error.RandomUnavailable;
        self.prng.random().bytes(buffer);
    }
};

/// Holds every request until the test answers it, in any order.
const HeldOut = struct {
    tags: [refresh.refreshes_max]u64 = undefined,
    requests: [refresh.refreshes_max]tls.Request = undefined,
    count: u32 = 0,
    refusing: bool = false,

    pub fn submit(self: *HeldOut, tag: u64, request: tls.Request) error{PoolFull}!void {
        assert(request.bytes.len > 0);
        assert(request.host == .login);
        if (self.refusing or self.count == self.tags.len) return error.PoolFull;
        self.tags[self.count] = tag;
        self.requests[self.count] = request;
        self.count += 1;
    }

    /// Takes held request `at` out, writing `text` as its reply; returns its tag and length.
    fn answer(self: *HeldOut, at: u32, text: []const u8) struct { tag: u64, len: u32 } {
        assert(at < self.count);
        const request = self.requests[at];
        assert(text.len <= request.response.len);
        @memcpy(request.response[0..text.len], text);
        const tag = self.tags[at];
        self.count -= 1;
        self.tags[at] = self.tags[self.count];
        self.requests[at] = self.requests[self.count];
        return .{ .tag = tag, .len = @intCast(text.len) };
    }
};

const R = refresh.Refresher(TestRandom, HeldOut);

const Fixture = struct {
    random: TestRandom,
    out: HeldOut = .{},
    keys: keys_file.Keys = undefined,
    cache: sso_keys.Cache = .{},
    settings: refresh.Settings = undefined,
    refresher: R = undefined,

    fn init(f: *Fixture, seed: u64) !void {
        f.* = .{ .random = .{ .prng = .init(seed) } };
        const file = keys_file.testFile(1, 1);
        try keys_file.Keys.parse(&file, &f.keys);
        f.cache.keys[0] = try jwt.Key.init(vectors.key_id, vectors.modulus, vectors.exponent);
        f.cache.count = 1;
        f.settings = try refresh.Settings.init(vectors.client_id, secret);
        f.refresher = .{ .io = &f.random, .out = &f.out, .keys = &f.keys, .cache = &f.cache, .settings = &f.settings };
    }

    fn sealFor(f: *Fixture, id: u64, token: []const u8, out: *seal.Sealed) !void {
        try seal.seal(TestRandom, &f.random, &f.keys, .esi_refresh, id, token, out);
    }
};

/// An HTTP reply with `status` and `body`, in `buffer`.
fn httpReply(buffer: []u8, status: []const u8, body: []const u8) []const u8 {
    assert(status.len == 3);
    assert(buffer.len >= 64 + body.len);
    return std.fmt.bufPrint(buffer, "HTTP/1.1 {s} X\r\nContent-Length: {d}\r\n\r\n{s}", .{ status, body.len, body }) catch unreachable;
}

fn tokensBody(buffer: []u8, access: []const u8, token: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{{\"access_token\":\"{s}\",\"expires_in\":1199,\"refresh_token\":\"{s}\"}}", .{ access, token }) catch unreachable;
}

fn expectOpens(f: *Fixture, sealed: *const seal.Sealed, id: u64, token: []const u8) !void {
    var plain: seal.Plain = .{};
    defer plain.wipe();
    try seal.open(&f.keys, sealed.stored(), .esi_refresh, id, &plain);
    try testing.expectEqualStrings(token, plain.slice());
}

test "refresh: the request carries the grant, the token percent-encoded and the client's Basic" {
    var f: Fixture = undefined;
    try f.init(1);
    var row: seal.Sealed = undefined;
    try f.sealFor(character, "ab+/=~-._9", &row);
    _ = try f.refresher.start(5, character, row.stored(), 1);
    try testing.expectEqual(@as(u32, 1), f.out.count);
    const sent = f.out.requests[0].bytes;
    const body = "grant_type=refresh_token&refresh_token=ab%2B%2F%3D~-._9";
    try testing.expect(std.mem.startsWith(u8, sent, "POST /v2/oauth/token HTTP/1.1\r\nHost: login.eveonline.com\r\n"));
    var basic: [64]u8 = undefined;
    const encoded = std.base64.standard.Encoder.encode(&basic, vectors.client_id ++ ":" ++ secret);
    try testing.expect(std.mem.find(u8, sent, encoded) != null);
    var length: [32]u8 = undefined;
    try testing.expect(std.mem.find(u8, sent, try std.fmt.bufPrint(&length, "Content-Length: {d}\r\n\r\n", .{body.len})) != null);
    try testing.expect(std.mem.endsWith(u8, sent, "\r\n\r\n" ++ body));
    try testing.expectEqual(@as(u64, 5), f.out.tags[0]);
    f.refresher.checkInvariants();
}

test "refresh: a 200 seals the rotated token, keeps the access token and frees the buffers" {
    var f: Fixture = undefined;
    try f.init(2);
    var row: seal.Sealed = undefined;
    try f.sealFor(character, "old-token", &row);
    const index = try f.refresher.start(7, character, row.stored(), 1234);
    var body_buffer: [8192]u8 = undefined;
    var text_buffer: [8192]u8 = undefined;
    const text = httpReply(&text_buffer, "200", tokensBody(&body_buffer, vectors.valid, "new-token"));
    const done = f.out.answer(0, text);
    try testing.expectEqual(@as(?u32, null), f.refresher.finish(8, done.len, vectors.now));
    try testing.expectEqual(@as(?u32, index), f.refresher.finish(done.tag, done.len, vectors.now));
    const slot = &f.refresher.slots[index];
    try testing.expect(std.mem.allEqual(u8, &slot.request, 0));
    try testing.expect(std.mem.allEqual(u8, &slot.reply, 0));
    const result = f.refresher.result(index);
    try testing.expectEqual(refresh.Outcome.refreshed, result.outcome);
    try testing.expectEqualStrings(vectors.valid, result.access);
    try testing.expectEqual(@as(i64, 1234), result.stored_at_us);
    try expectOpens(&f, result.sealed.?, character, "new-token");
    // The write that stores it names the token read, and only that one.
    const parameters = store.refreshedParameters(character, result.sealed.?, result.stored_at_us);
    try testing.expectEqual(@as(i64, 1234), parameters[6].?.int8);
    f.refresher.release(index);
    try testing.expect(std.mem.allEqual(u8, &slot.access, 0));
    try testing.expectEqual(@as(u64, 1), f.refresher.counts.refreshed);
    // The slot takes the next refresh.
    try testing.expectEqual(index, try f.refresher.start(7, character, row.stored(), 1234));
    f.refresher.checkInvariants();
}

test "refresh: an access token that can't be checked is dropped, and the new refresh token kept" {
    var f: Fixture = undefined;
    try f.init(3);
    var body_buffer: [8192]u8 = undefined;
    var text_buffer: [8192]u8 = undefined;
    const text = httpReply(&text_buffer, "200", tokensBody(&body_buffer, vectors.valid, "new"));
    var row: seal.Sealed = undefined;
    try f.sealFor(character, "old", &row);
    // Expired by EVE's clock, then with no signing keys held.
    const nows = [_]i64{ vectors.now + 100_000, vectors.now };
    for (nows, 0..) |now, n| {
        if (n == 1) f.cache.count = 0;
        const index = try f.refresher.start(n, character, row.stored(), 1);
        const done = f.out.answer(0, text);
        _ = f.refresher.finish(done.tag, done.len, now).?;
        const result = f.refresher.result(index);
        try testing.expectEqual(refresh.Outcome.refreshed, result.outcome);
        try testing.expectEqual(@as(usize, 0), result.access.len);
        try expectOpens(&f, result.sealed.?, character, "new");
        try testing.expect(std.mem.allEqual(u8, &f.refresher.slots[index].access, 0));
        f.refresher.release(index);
    }
    try testing.expectEqual(@as(u64, 2), f.refresher.counts.access_unverifiable);
}

test "refresh: an access token for another character fails, and nothing is sealed for this one" {
    var f: Fixture = undefined;
    try f.init(9);
    var body_buffer: [8192]u8 = undefined;
    var text_buffer: [8192]u8 = undefined;
    var row: seal.Sealed = undefined;
    // The token names 2112625428.
    try f.sealFor(character + 1, "old", &row);
    const index = try f.refresher.start(1, character + 1, row.stored(), 1);
    const done = f.out.answer(0, httpReply(&text_buffer, "200", tokensBody(&body_buffer, vectors.valid, "new")));
    const draws_before = f.random.prng.s;
    _ = f.refresher.finish(done.tag, done.len, vectors.now).?;
    const result = f.refresher.result(index);
    try testing.expectEqual(refresh.Outcome.failed, result.outcome);
    try testing.expectEqual(@as(?*const seal.Sealed, null), result.sealed);
    try testing.expect(std.mem.allEqual(u8, &f.refresher.slots[index].access, 0));
    // No nonce was drawn: nothing was sealed.
    try testing.expectEqual(draws_before, f.random.prng.s);
    try testing.expectEqual(@as(u64, 1), f.refresher.counts.other_character);
}

test "refresh: only EVE's invalid_grant is refused; every other answer fails and keeps the row" {
    var f: Fixture = undefined;
    try f.init(4);
    var buffers: [5][8192]u8 = undefined;
    const Case = struct { text: ?[]const u8, outcome: refresh.Outcome };
    const cases = [_]Case{
        .{ .text = httpReply(&buffers[0], "400", "{\"error\":\"invalid_grant\",\"error_description\":\"revoked\"}"), .outcome = .refused },
        .{ .text = httpReply(&buffers[1], "400", "{\"error\":\"invalid_request\"}"), .outcome = .failed },
        .{ .text = httpReply(&buffers[2], "401", "{\"error\":\"invalid_grant\"}"), .outcome = .failed },
        .{ .text = httpReply(&buffers[3], "500", ""), .outcome = .failed },
        // An access token copied before the reply proved bad: wiped.
        .{ .text = httpReply(&buffers[4], "200", "{\"access_token\":\"a\"}"), .outcome = .failed },
        .{ .text = "garbage", .outcome = .failed },
        .{ .text = null, .outcome = .failed },
    };
    for (cases, 0..) |case, n| {
        var row: seal.Sealed = undefined;
        try f.sealFor(character, "old", &row);
        const index = try f.refresher.start(n, character, row.stored(), 77);
        const done = f.out.answer(0, case.text orelse "");
        const fetched: tls.FetchError!u32 = if (case.text == null) error.Timeout else done.len;
        _ = f.refresher.finish(done.tag, fetched, vectors.now).?;
        const result = f.refresher.result(index);
        try testing.expectEqual(case.outcome, result.outcome);
        try testing.expectEqual(@as(?*const seal.Sealed, null), result.sealed);
        try testing.expectEqual(@as(usize, 0), result.access.len);
        try testing.expect(std.mem.allEqual(u8, &f.refresher.slots[index].access, 0));
        if (case.outcome == .refused) {
            try testing.expectEqual(@as(i64, 77), store.forgetParameters(character, result.stored_at_us)[1].?.int8);
        }
        f.refresher.release(index);
    }
    try testing.expectEqual(@as(u64, 1), f.refresher.counts.refused);
    try testing.expectEqual(@as(u64, cases.len - 1), f.refresher.counts.failed);
}

test "refresh: a rotated token that can't be sealed fails, and leaves no access token" {
    var f: Fixture = undefined;
    try f.init(5);
    var row: seal.Sealed = undefined;
    try f.sealFor(character, "old", &row);
    const index = try f.refresher.start(1, character, row.stored(), 1);
    var body_buffer: [8192]u8 = undefined;
    var text_buffer: [8192]u8 = undefined;
    const done = f.out.answer(0, httpReply(&text_buffer, "200", tokensBody(&body_buffer, vectors.valid, "new")));
    f.random.failing = true;
    _ = f.refresher.finish(done.tag, done.len, vectors.now).?;
    try testing.expectEqual(refresh.Outcome.failed, f.refresher.result(index).outcome);
    try testing.expect(std.mem.allEqual(u8, &f.refresher.slots[index].access, 0));
    try testing.expectEqual(@as(u64, 1), f.refresher.counts.seal_failed);
}

test "refresh: start refuses a bad row, a second refresh of a character, a full table and a full pool" {
    var f: Fixture = undefined;
    try f.init(6);
    var rows: [refresh.refreshes_max + 1]seal.Sealed = undefined;
    for (&rows, 0..) |*row, n| try f.sealFor(character + n, "old", row);
    // Opened as another character's, the row fails its tag check.
    try testing.expectError(error.AuthenticationFailed, f.refresher.start(1, character + 1, rows[0].stored(), 1));
    f.out.refusing = true;
    try testing.expectError(error.PoolFull, f.refresher.start(1, character, rows[0].stored(), 1));
    try testing.expect(std.mem.allEqual(u8, &f.refresher.slots[0].request, 0));
    try testing.expectEqual(@as(u32, 0), f.out.count);
    f.out.refusing = false;
    _ = try f.refresher.start(0, character, rows[0].stored(), 1);
    // In flight is checked before the room: both would refuse with the table full.
    for (1..refresh.refreshes_max) |n| _ = try f.refresher.start(n, character + n, rows[n].stored(), 1);
    try testing.expectError(error.InFlight, f.refresher.start(98, character, rows[0].stored(), 1));
    const last = refresh.refreshes_max;
    try testing.expectError(error.Busy, f.refresher.start(99, character + last, rows[last].stored(), 1));
    try testing.expectEqual(refresh.refreshes_max, f.out.count);
    try testing.expectEqual(@as(u64, refresh.refreshes_max), f.refresher.counts.started);
    f.refresher.checkInvariants();
}

test "refresh: settings refuse a client ID or secret the Basic authorization can't carry" {
    try testing.expectError(error.SecretInvalid, refresh.Settings.init(vectors.client_id, "a+b"));
    try testing.expectError(error.SecretInvalid, refresh.Settings.init(vectors.client_id, ""));
    try testing.expectError(error.ClientIdInvalid, refresh.Settings.init("id/1", secret));
    const settings = try refresh.Settings.init(vectors.client_id, "a-b._~9");
    try testing.expectEqualStrings(vectors.client_id, settings.clientId());
}

/// The database's side of the simulation: each character's row, the time it was stored,
/// and the number of the token it holds.
const Model = struct {
    const characters = 6;
    rows: [characters]?seal.Sealed = @splat(null),
    stored_at: [characters]i64 = @splat(0),
    versions: [characters]u32 = @splat(0),
    clock: i64 = 0,

    /// A login stores a new token, as store.Store does.
    fn login(m: *Model, f: *Fixture, n: u32) !void {
        var row: seal.Sealed = undefined;
        m.versions[n] += 1;
        var text: [16]u8 = undefined;
        try f.sealFor(character + n, try std.fmt.bufPrint(&text, "t{d}", .{m.versions[n]}), &row);
        m.rows[n] = row;
        m.clock += 1;
        m.stored_at[n] = m.clock;
    }

    /// The sweep reseals a row: a new nonce, the same token and time.
    fn sweep(m: *Model, f: *Fixture, n: u32) !void {
        var moved: seal.Sealed = undefined;
        try seal.reseal(TestRandom, &f.random, &f.keys, m.rows[n].?.stored(), .esi_refresh, character + n, &moved);
        m.rows[n] = moved;
    }
};

test "refresh: simulation with SSO down, refused and rotated tokens, logins and the sweep meanwhile" {
    var f: Fixture = undefined;
    try f.init(0x5eed_0197);
    var prng: std.Random.DefaultPrng = .init(0x0197_5eed);
    const random = prng.random();
    var m: Model = .{};
    for (0..Model.characters) |n| try m.login(&f, @intCast(n));
    var tags: u64 = 0;
    var ended: u64 = 0;
    var landed: [2]u64 = @splat(0);
    var missed: [2]u64 = @splat(0);
    var body_buffer: [8192]u8 = undefined;
    var text_buffer: [8192]u8 = undefined;
    var step: u32 = 0;
    while (step < 6000) : (step += 1) {
        f.refresher.checkInvariants();
        const n = random.uintLessThan(u32, Model.characters);
        const action = random.uintLessThan(u32, 8);
        if (m.rows[n] == null or action == 0) {
            try m.login(&f, n);
            continue;
        }
        if (action == 1) {
            try m.sweep(&f, n);
            continue;
        }
        if (action < 5) {
            tags += 1;
            _ = f.refresher.start(tags, character + n, m.rows[n].?.stored(), m.stored_at[n]) catch |err| {
                try testing.expect(err == error.Busy or err == error.InFlight);
                continue;
            };
            continue;
        }
        if (f.out.count == 0) continue;
        const at = random.uintLessThan(u32, f.out.count);
        const answer = random.uintLessThan(u32, 4);
        const which: u32 = @intCast(f.refresher.slots[slotOf(&f.refresher, f.out.tags[at])].character_id - character);
        var token_text: [16]u8 = undefined;
        const next = try std.fmt.bufPrint(&token_text, "r{d}", .{step});
        const text = switch (answer) {
            0 => httpReply(&text_buffer, "200", tokensBody(&body_buffer, vectors.valid, next)),
            1 => httpReply(&text_buffer, "400", "{\"error\":\"invalid_grant\"}"),
            2 => httpReply(&text_buffer, "503", ""),
            else => "",
        };
        const done = f.out.answer(at, text);
        const fetched: tls.FetchError!u32 = if (answer == 3) error.ConnectFailed else done.len;
        const index = f.refresher.finish(done.tag, fetched, vectors.now).?;
        const result = f.refresher.result(index);
        ended += 1;
        try testing.expectEqual(character + which, result.character_id);
        // The write lands only while the row holds the token read: as store.Refreshed and
        // store.Forget decide.
        const holds = m.rows[which] != null and m.stored_at[which] == result.stored_at_us;
        switch (answer) {
            // The access token names character 0: any other's is a grant for someone else.
            0 => if (which != 0) {
                try testing.expectEqual(refresh.Outcome.failed, result.outcome);
            } else {
                try testing.expectEqual(refresh.Outcome.refreshed, result.outcome);
                try testing.expect(result.access.len > 0);
                try expectOpens(&f, result.sealed.?, result.character_id, next);
                if (holds) {
                    m.rows[which] = result.sealed.?.*;
                    m.clock += 1;
                    m.stored_at[which] = m.clock;
                }
                if (holds) landed[0] += 1 else missed[0] += 1;
            },
            1 => {
                try testing.expectEqual(refresh.Outcome.refused, result.outcome);
                if (holds) m.rows[which] = null;
                if (holds) landed[1] += 1 else missed[1] += 1;
            },
            else => try testing.expectEqual(refresh.Outcome.failed, result.outcome),
        }
        f.refresher.release(index);
    }
    const counts = f.refresher.counts;
    try testing.expectEqual(counts.started, ended + f.out.count);
    try testing.expectEqual(ended, counts.refreshed + counts.refused + counts.failed);
    // Every path was taken: writes that land, writes a login got ahead of, and refreshes
    // a character couldn't start twice.
    try testing.expect(counts.refreshed > 0 and counts.refused > 0 and counts.failed > 0);
    try testing.expect(counts.access_unverifiable == 0 and counts.other_character > 0);
    try testing.expect(landed[0] > 0 and landed[1] > 0 and missed[0] > 0 and missed[1] > 0);
}

fn slotOf(refresher: *const R, tag: u64) u32 {
    for (&refresher.slots, 0..) |*slot, at| {
        if (slot.tag == tag and slot.state != .free) return @intCast(at);
    }
    unreachable;
}
