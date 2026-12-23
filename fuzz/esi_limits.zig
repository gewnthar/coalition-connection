//! Fuzz target for ESI's rate-limit headers and the bucket table (`cc.esi.limits`).
//!
//! Each iteration draws one header value and checks the parser against a model that
//! reads the same bytes its own way (digits summed in a u128):
//!
//!   - a Limit ("150/15m"): counts and amounts at 0, 1, nine and ten digits, leading
//!     zeros, units m, h and others, windows at and past a day, and one byte dropped,
//!     doubled or changed;
//!   - a count (Remaining, Used, the error limit): digits, signs, spaces and letters;
//!   - a wait (Retry-After, the error limit's reset): the same, held to 1 second to an
//!     hour, 60 seconds when it isn't plain digits.
//!
//! Every eighth iteration also drives a bucket table with drawn sends and answers: drawn
//! routes, callers, statuses (429, 420 and 520 among them) and headers, in any order,
//! the table's invariants and the charges it holds checked after each step.
//!
//! The run fails with `error.LimitMissed` unless every kind of value, valid and refused,
//! each wait clamp and every stop the table can make came up. Every loop is bounded; a
//! failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const limits = cc.esi.limits;
const route = cc.esi.route;
const answer = cc.esi.answer;

pub const Error = error{ Mismatch, LimitMissed };

const text_max: u32 = 24;
const charges_max: u32 = 16;
const callers: u64 = 5;
const ns = std.time.ns_per_s;

const Counts = struct {
    iterations: u32 = 0,
    limit_valid: u32 = 0,
    limit_refused: u32 = 0,
    count_valid: u32 = 0,
    count_refused: u32 = 0,
    wait_low: u32 = 0,
    wait_high: u32 = 0,
    wait_default: u32 = 0,
    wait_plain: u32 = 0,
    drives: u32 = 0,
};

const Text = struct {
    bytes: [text_max]u8 = undefined,
    len: u32 = 0,

    fn push(t: *Text, byte: u8) void {
        if (t.len == text_max) return;
        t.bytes[t.len] = byte;
        t.len += 1;
    }

    fn digits(t: *Text, random: std.Random, count: u32) void {
        assert(count <= text_max);
        for (0..count) |_| t.push('0' + random.uintLessThan(u8, 10));
    }

    fn slice(t: *const Text) []const u8 {
        return t.bytes[0..t.len];
    }
};

/// The digits' value, or null unless the text is one to nine plain digits.
fn modelCount(text: []const u8) ?u32 {
    if (text.len == 0 or text.len > 9) return null;
    var value: u128 = 0;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
        value = value * 10 + (byte - '0');
    }
    return @intCast(value);
}

fn modelLimit(text: []const u8) ?limits.Window {
    const slash = std.mem.findScalar(u8, text, '/') orelse return null;
    const count = modelCount(text[0..slash]) orelse return null;
    const span = text[slash + 1 ..];
    if (count == 0 or span.len < 2) return null;
    const unit: u64 = switch (span[span.len - 1]) {
        'm' => 60,
        'h' => 3600,
        else => return null,
    };
    const amount = modelCount(span[0 .. span.len - 1]) orelse return null;
    const seconds = @as(u64, amount) * unit;
    if (amount == 0 or seconds > 86_400) return null;
    return .{ .count = count, .window_ns = seconds * ns };
}

fn modelWait(text: ?[]const u8) u64 {
    const bytes = text orelse return 60 * ns;
    if (bytes.len == 0) return 60 * ns;
    var value: u128 = 0;
    for (bytes) |byte| {
        if (!std.ascii.isDigit(byte)) return 60 * ns;
        value = @min(value * 10 + (byte - '0'), 1 << 64);
    }
    return @as(u64, @intCast(std.math.clamp(value, 1, 3600))) * ns;
}

fn drawNumber(random: std.Random, t: *Text) void {
    switch (random.uintLessThan(u8, 6)) {
        0 => t.push('0'),
        1 => t.push('1'),
        2 => t.digits(random, 9),
        3 => t.digits(random, 10),
        4 => {
            t.push('0');
            t.digits(random, 1 + random.uintLessThan(u32, 3));
        },
        else => t.digits(random, 1 + random.uintLessThan(u32, 4)),
    }
}

fn mutate(random: std.Random, t: *Text) void {
    if (t.len == 0 or random.uintLessThan(u8, 4) != 0) return;
    const at = random.uintLessThan(u32, t.len);
    switch (random.uintLessThan(u8, 3)) {
        0 => {
            @memmove(t.bytes[at .. t.len - 1], t.bytes[at + 1 .. t.len]);
            t.len -= 1;
        },
        1 => t.bytes[at] = " +-/ahmsx9"[random.uintLessThan(u32, 10)],
        else => t.push(t.bytes[at]),
    }
}

fn checkLimit(random: std.Random, counts: *Counts) Error!void {
    var t: Text = .{};
    drawNumber(random, &t);
    if (random.uintLessThan(u8, 16) != 0) t.push('/');
    drawNumber(random, &t);
    t.push("mmhhsM"[random.uintLessThan(u32, 6)]);
    mutate(random, &t);
    const want = modelLimit(t.slice());
    const got = limits.parseLimit(t.slice());
    if ((want == null) != (got == null)) return error.Mismatch;
    if (want) |w| {
        if (w.count != got.?.count or w.window_ns != got.?.window_ns) return error.Mismatch;
        counts.limit_valid += 1;
    } else counts.limit_refused += 1;
}

fn drawLoose(random: std.Random, t: *Text) void {
    const length = random.uintLessThan(u32, 13);
    for (0..length) |_| {
        const byte = if (random.uintLessThan(u8, 8) == 0) " +-a.\t"[random.uintLessThan(u32, 6)] else '0' + random.uintLessThan(u8, 10);
        t.push(byte);
    }
}

fn checkCountAndWait(random: std.Random, counts: *Counts) Error!void {
    var t: Text = .{};
    drawLoose(random, &t);
    const want = modelCount(t.slice());
    if (want != limits.parseCount(t.slice())) return error.Mismatch;
    if (want == null) counts.count_refused += 1 else counts.count_valid += 1;
    const text: ?[]const u8 = if (random.uintLessThan(u8, 16) == 0) null else t.slice();
    const wait = modelWait(text);
    if (wait != limits.waitNs(text)) return error.Mismatch;
    if (text == null or !allDigits(text.?)) {
        counts.wait_default += 1;
    } else if (wait == ns) {
        counts.wait_low += 1;
    } else if (wait == 3600 * ns) {
        counts.wait_high += 1;
    } else counts.wait_plain += 1;
}

fn allDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

const Out = struct { charge: limits.Charge, route: route.Route, caller: u64 };

const statuses = [_]u16{ 200, 200, 200, 304, 404, 401, 429, 420, 520, 503, 502 };
const groups = [_]?[]const u8{ null, "char-detail", "char-location", "char-wallet" };
const limit_texts = [_]?[]const u8{ null, "20/1m", "150/15m", "5/1h", "bad" };
const left_texts = [_]?[]const u8{ null, "0", "3", "19", "150", "x" };
const wait_texts = [_]?[]const u8{ null, "0", "2", "99999", "-1" };

fn pickText(random: std.Random, options: []const ?[]const u8) ?[]const u8 {
    return options[random.uintLessThan(usize, options.len)];
}

/// Drawn sends and answers on a bucket table, its invariants checked at every step.
fn drive(random: std.Random, table: *limits.Limits) Error!void {
    table.init();
    var outs: [charges_max]Out = undefined;
    var outs_len: u32 = 0;
    var now: u64 = 0;
    const routes = std.enums.values(route.Route);
    for (0..256) |_| {
        now += random.uintLessThan(u64, 4 * ns);
        const send = outs_len < charges_max and (outs_len == 0 or random.boolean());
        if (send) {
            const r = routes[random.uintLessThan(usize, routes.len)];
            const caller = if (r.info().token) 1 + random.uintLessThan(u64, callers) else 0;
            const lane: limits.Lane = if (random.boolean()) .live else .background;
            if (!table.allowed(r, caller, lane, now)) continue;
            outs[outs_len] = .{ .charge = table.onSend(r, caller, now), .route = r, .caller = caller };
            outs_len += 1;
        } else {
            const at = random.uintLessThan(u32, outs_len);
            const out = outs[at];
            outs_len -= 1;
            outs[at] = outs[outs_len];
            if (random.uintLessThan(u8, 8) == 0) {
                table.onFailure(out.charge, out.route, out.caller, now);
            } else {
                const response = drawResponse(random);
                table.onAnswer(out.charge, out.route, out.caller, &response, now);
            }
        }
        table.checkInvariants();
        // Every charge out is held by its bucket or its probe; a route with no bucket holds none.
        var held: u32 = 0;
        for (outs[0..outs_len]) |out| held += @intFromBool(out.charge.probe or out.charge.bucket != limits.Charge.no_bucket);
        if (table.bucketOut() + table.probes_out != held) return error.Mismatch;
    }
}

fn drawResponse(random: std.Random) answer.Response {
    return .{ .status = statuses[random.uintLessThan(usize, statuses.len)], .body = "", .headers = .{
        .ratelimit_group = pickText(random, &groups),
        .ratelimit_limit = pickText(random, &limit_texts),
        .ratelimit_remaining = pickText(random, &left_texts),
        .ratelimit_used = pickText(random, &left_texts),
        .retry_after = pickText(random, &wait_texts),
        .error_limit_remain = pickText(random, &left_texts),
        .error_limit_reset = pickText(random, &wait_texts),
    } };
}

pub fn run(seed: u64) Error!void {
    const static = struct {
        var table: limits.Limits = undefined;
    };
    var prng = std.Random.DefaultPrng.init(seed ^ 0x6c69_6d69_7473_e51a);
    const random = prng.random();
    var counts: Counts = .{};
    var stops: limits.Counts = .{};
    const iterations = cc.constants.fuzz_iterations_max / 4;
    while (counts.iterations < iterations) : (counts.iterations += 1) {
        const result = if (counts.iterations % 8 == 0) blk: {
            counts.drives += 1;
            const driven = drive(random, &static.table);
            stops.closed += static.table.counts.closed;
            stops.error_stops += static.table.counts.error_stops;
            stops.route_waits += static.table.counts.route_waits;
            stops.header_missing += static.table.counts.header_missing;
            stops.header_bad += static.table.counts.header_bad;
            break :blk driven;
        } else if (random.boolean()) checkLimit(random, &counts) else checkCountAndWait(random, &counts);
        result catch |err| {
            std.debug.print("fuzz esi_limits: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    std.debug.print("fuzz esi_limits: seed={d} limit valid={d} refused={d} count valid={d} refused={d} wait low={d} high={d} default={d} drives={d} closed={d} error stops={d} route waits={d}\n", .{
        seed,             counts.limit_valid,  counts.limit_refused, counts.count_valid, counts.count_refused, counts.wait_low,
        counts.wait_high, counts.wait_default, counts.drives,        stops.closed,       stops.error_stops,    stops.route_waits,
    });
    const all = counts.limit_valid > 0 and counts.limit_refused > 0 and counts.count_valid > 0 and
        counts.count_refused > 0 and counts.wait_low > 0 and counts.wait_high > 0 and counts.wait_default > 0 and
        counts.wait_plain > 0 and stops.closed > 0 and stops.error_stops > 0 and stops.route_waits > 0 and
        stops.header_missing > 0 and stops.header_bad > 0;
    if (!all) return error.LimitMissed;
}
