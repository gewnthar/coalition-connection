//! Fuzz target for the Discord webhook address check (`cc.alerts.hook.parseWebhook`) and
//! the reading of Discord's answers (`cc.alerts.hook.classify`).
//!
//! Each iteration draws an address as a pilot might paste it, with at most a few faults,
//! and checks the answer against a model that knows the rules from the doc comments: after
//! outer spaces, tabs and line ends are trimmed, "https://", then discord.com, ptb.discord.com or
//! canary.discord.com, then "/api/webhooks/", an ID of 17 to 20 digits with no leading
//! zero that fits in 64 bits, "/", and a token of 1 to 100 letters, digits, - and _, and
//! nothing after; at most 256 bytes in all. A taken address keeps exactly "id/token". The
//! faults: another scheme or host, a host with more around it, another path, an ID or a
//! token one past each limit, a leading zero, an ID past 64 bits, a byte outside the
//! token's alphabet, a trailing slash or query, and spaces inside. Then a reply is drawn
//! as Discord might send it, its status, rate-limit headers and body at random, and the
//! answer's outcome and wait are checked: a wait is 0 or within 1 to 3600 seconds, a 429
//! always waits, and only 2xx posts.
//!
//! The run fails with `error.LimitMissed` unless every outcome came up, an address at each
//! length limit was taken, and every fault was drawn. Every loop is bounded; a failing seed
//! replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const hook = cc.alerts.hook;
const url_max: u32 = cc.constants.alert_hook_url_size_max;
const token_max: u32 = 100;
const hosts = [_][]const u8{ "discord.com", "ptb.discord.com", "canary.discord.com" };
const wrong_hosts = [_][]const u8{ "discordapp.com", "evil.com", "discord.com.evil.com", "discord.co", "DISCORD.COM", "x.discord.com" };

pub const Error = error{ Mismatch, LimitMissed };

const Fault = enum(u8) { scheme, host, path, id_short, id_long, id_zero, id_wide, token_empty, token_long, token_byte, trailing, space };

const Counts = struct {
    iterations: u32 = 0,
    taken: u32 = 0,
    refused: u32 = 0,
    longest_id: bool = false,
    longest_token: bool = false,
    faults: [std.enums.values(Fault).len]u32 = @splat(0),
    outcomes: [std.enums.values(hook.Outcome).len]u32 = @splat(0),
};

const Text = struct {
    bytes: [url_max + 64]u8 = undefined,
    len: u32 = 0,

    fn add(text: *Text, piece: []const u8) void {
        assert(text.len + piece.len <= text.bytes.len);
        @memcpy(text.bytes[text.len..][0..piece.len], piece);
        text.len += @intCast(piece.len);
    }

    fn slice(text: *const Text) []const u8 {
        assert(text.len <= text.bytes.len);
        return text.bytes[0..text.len];
    }
};

fn tokenByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_';
}

/// The model's verdict: the "id/token" a pasted address gives, or null.
fn model(pasted: []const u8) ?[]const u8 {
    if (pasted.len > url_max) return null;
    const text = std.mem.trim(u8, pasted, " \t\r\n");
    if (!std.mem.startsWith(u8, text, "https://")) return null;
    const rest = text[8..];
    const prefix = for (hosts) |host| {
        if (std.mem.startsWith(u8, rest, host) and std.mem.startsWith(u8, rest[host.len..], "/api/webhooks/")) break host.len + 14;
    } else return null;
    const stored = rest[prefix..];
    var at: usize = 0;
    while (at < stored.len and std.ascii.isDigit(stored[at])) : (at += 1) {}
    if (at < 17 or at > 20 or stored[0] == '0') return null;
    _ = std.fmt.parseUnsigned(u64, stored[0..at], 10) catch return null;
    if (at == stored.len or stored[at] != '/') return null;
    const token = stored[at + 1 ..];
    if (token.len == 0 or token.len > token_max) return null;
    for (token) |byte| if (!tokenByte(byte)) return null;
    return stored;
}

fn pickFault(random: std.Random, counts: *Counts) ?Fault {
    assert(counts.iterations < cc.constants.fuzz_iterations_max);
    if (random.uintLessThan(u8, 3) != 0) return null;
    const fault = random.enumValue(Fault);
    counts.faults[@backingInt(fault)] += 1;
    return fault;
}

/// Draws an address, with `fault` when one is given.
fn draw(random: std.Random, fault: ?Fault, text: *Text) void {
    assert(text.len == 0);
    const spaces = random.uintLessThan(u8, 3);
    for (0..spaces) |_| text.add(" ");
    text.add(if (fault == .scheme) (if (random.boolean()) "http://" else "https:/") else "https://");
    text.add(if (fault == .host) wrong_hosts[random.uintLessThan(usize, wrong_hosts.len)] else hosts[random.uintLessThan(usize, hosts.len)]);
    text.add(if (fault == .path) (if (random.boolean()) "/api/v10/webhooks/" else "/webhooks/") else "/api/webhooks/");
    var digits: [24]u8 = undefined;
    const id_len: u32 = switch (fault orelse .space) {
        .id_short => 16,
        .id_long => 21,
        else => 17 + random.uintLessThan(u32, 4),
    };
    for (digits[0..id_len]) |*byte| byte.* = '0' + random.uintLessThan(u8, 10);
    digits[0] = if (fault == .id_zero) '0' else '1' + random.uintLessThan(u8, 9);
    if (fault == .id_wide) @memcpy(digits[0..20], "99999999999999999999");
    text.add(digits[0..id_len]);
    text.add("/");
    const token_len: u32 = switch (fault orelse .space) {
        .token_empty => 0,
        .token_long => token_max + 1,
        else => if (random.boolean()) token_max else 1 + random.uintLessThan(u32, token_max),
    };
    const alphabet = "abcXYZ019-_";
    var token: [token_max + 1]u8 = undefined;
    for (token[0..token_len]) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
    if (fault == .token_byte and token_len > 0) token[random.uintLessThan(u32, token_len)] = "%/.+*?"[random.uintLessThan(usize, 6)];
    text.add(token[0..token_len]);
    if (fault == .trailing) text.add(if (random.boolean()) "/" else "?wait=true");
    if (fault == .space) {
        // A space inside, between two pieces already written.
        const at = 9 + random.uintLessThan(u32, text.len - 9);
        @memmove(text.bytes[at + 1 .. text.len + 1], text.bytes[at..text.len]);
        text.bytes[at] = ' ';
        text.len += 1;
    }
    for (0..spaces) |_| text.add(" ");
}

fn stepAddress(random: std.Random, counts: *Counts) Error!void {
    var text: Text = .{};
    const fault = pickFault(random, counts);
    draw(random, fault, &text);
    var webhook: hook.Webhook = .{};
    const expected = model(text.slice());
    hook.parseWebhook(text.slice(), &webhook) catch {
        if (expected != null) {
            std.debug.print("fuzz webhook: refused {s}\n", .{text.slice()});
            return error.Mismatch;
        }
        if (webhook.len != 0) return error.Mismatch;
        counts.refused += 1;
        return;
    };
    const kept = expected orelse {
        std.debug.print("fuzz webhook: took {s}\n", .{text.slice()});
        return error.Mismatch;
    };
    if (!std.mem.eql(u8, webhook.slice(), kept)) return error.Mismatch;
    const slash = std.mem.findScalar(u8, kept, '/').?;
    counts.longest_id = counts.longest_id or slash == 20;
    counts.longest_token = counts.longest_token or kept.len - slash - 1 == token_max;
    counts.taken += 1;
}

fn stepAnswer(random: std.Random, counts: *Counts) Error!void {
    const statuses = [_]u16{ 200, 204, 400, 401, 403, 404, 429, 500, 502 };
    const status = statuses[random.uintLessThan(usize, statuses.len)];
    var reply: [hook.reply_size_max]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&reply);
    const body = switch (random.uintLessThan(u8, 4)) {
        0 => "",
        1 => "{\"retry_after\": 1.5, \"global\": false}",
        2 => "{\"retry_after\": 99999999999}",
        else => "{\"message\": \"x\", \"retry_after\": -3}",
    };
    writer.print("HTTP/1.1 {d} X\r\n", .{status}) catch return error.Mismatch;
    if (random.boolean()) writer.print("X-RateLimit-Remaining: {d}\r\n", .{random.uintLessThan(u8, 3)}) catch return error.Mismatch;
    if (random.boolean()) writer.print("X-RateLimit-Reset-After: {d}.{d}\r\n", .{ random.uintLessThan(u32, 5000), random.uintLessThan(u8, 10) }) catch return error.Mismatch;
    if (random.boolean()) writer.print("Retry-After: {d}\r\n", .{random.uintLessThan(u32, 9000)}) catch return error.Mismatch;
    if (random.boolean()) writer.writeAll("X-RateLimit-Global: true\r\n") catch return error.Mismatch;
    writer.print("Content-Length: {d}\r\n\r\n{s}", .{ body.len, body }) catch return error.Mismatch;
    // Sometimes cut short, as a lost connection leaves it.
    const len: u32 = if (random.uintLessThan(u8, 8) == 0) random.uintLessThan(u32, @intCast(writer.end)) else @intCast(writer.end);
    const answer = hook.classify(len, &reply);
    counts.outcomes[@backingInt(answer.outcome)] += 1;
    if (answer.wait_s != 0 and (answer.wait_s < hook.wait_min_s or answer.wait_s > hook.wait_max_s)) return error.Mismatch;
    if (answer.outcome == .limited and answer.wait_s == 0) return error.Mismatch;
    if (answer.outcome == .posted and (answer.status < 200 or answer.status > 299)) return error.Mismatch;
    if (answer.outcome != .limited and answer.global) return error.Mismatch;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0xd15c_0a4d);
    const random = prng.random();
    var counts: Counts = .{};
    const iterations = cc.constants.fuzz_iterations_max / 8;
    while (counts.iterations < iterations) : (counts.iterations += 1) {
        try stepAddress(random, &counts);
        try stepAnswer(random, &counts);
    }
    if (counts.taken == 0 or counts.refused == 0 or !counts.longest_id or !counts.longest_token) return error.LimitMissed;
    for (counts.faults) |fault| if (fault == 0) return error.LimitMissed;
    for (counts.outcomes) |outcome| if (outcome == 0) return error.LimitMissed;
    std.debug.print("fuzz webhook: {d} iterations, {d} taken, {d} refused\n", .{ counts.iterations, counts.taken, counts.refused });
}
