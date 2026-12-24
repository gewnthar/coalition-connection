//! Fuzz target for the account page's settings form (`cc.live.account_page.parseForm`).
//!
//! Each iteration draws a form body as a browser would post it, with at most a few faults,
//! and checks the answer against a model that knows the rules from the doc comments. The
//! timezone decodes into at most 64 bytes and is empty or a built-in zone; the mode is
//! "none", "every" or "weekday" as sent, never decoded; a time decodes to "HH:MM" from 00:00
//! to 23:59; a window is two times, refused when only one is given or both are the same
//! minute; a weekday is off when its box says "yes" (as sent) or both its times are empty.
//! A field missing or named twice is refused where the parser meets it: timezone, mode,
//! then the windows the mode reads, Sunday first. Zones are checked by a walk of the zone
//! list, never through `tz.zones.find`. Fields come in any order, each sometimes missing or
//! named twice; times good, at either end of the day, past 23:59, cut, grown, without the
//! colon, with a byte that is no digit, a bad escape or every byte escaped; zones real,
//! with a letter's case changed, made up, one byte too long or with a bad escape; and
//! sometimes padding that takes the body to exactly the request size limit.
//!
//! The run fails with `error.LimitMissed` unless every outcome came up, the longest zone
//! was taken, and 00:00 and 23:59 were each taken. Every loop is bounded; a failing seed
//! replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const account_page = cc.live.account_page;
const account = cc.users.account;
const zones = cc.tz.zones;
const Window = account.Window;
const Availability = account.Availability;
const days: u8 = account.days_per_week;
const minute_last: u16 = account.minutes_per_day - 1;
const timezone_max: u32 = account.timezone_size_max;
const body_size: u32 = cc.constants.http_request_size_max;

pub const Error = error{ Mismatch, LimitMissed };

const Outcome = enum(u8) {
    none,
    every,
    weekday,
    field_missing,
    field_invalid,
    timezone_unknown,
    window_invalid,
};

const Counts = struct {
    iterations: u32 = 0,
    outcomes: [std.enums.values(Outcome).len]u32 = @splat(0),
    longest_zone: u32 = 0,
    first_minute: u32 = 0,
    last_minute: u32 = 0,
    full_bodies: u32 = 0,
};

/// Field indexes: the timezone, the mode, the every-day window, then each weekday's box,
/// start and end.
const field_timezone: u8 = 0;
const field_mode: u8 = 1;
const field_every: u8 = 2;
const field_off: u8 = 4;
const field_start: u8 = field_off + days;
const field_end: u8 = field_start + days;
const field_count: u8 = field_end + days;

const names: [field_count][]const u8 = names: {
    var list: [field_count][]const u8 = undefined;
    list[field_timezone] = "timezone";
    list[field_mode] = "mode";
    list[field_every] = "every_start";
    list[field_every + 1] = "every_end";
    for (0..days) |day| {
        list[field_off + day] = std.fmt.comptimePrint("off{d}", .{day});
        list[field_start + day] = std.fmt.comptimePrint("start{d}", .{day});
        list[field_end + day] = std.fmt.comptimePrint("end{d}", .{day});
    }
    break :names list;
};

/// A field's encoded value as drawn, and what the model takes from it.
const Drawn = struct {
    text: [3 * timezone_max + 16]u8 = undefined,
    len: u32 = 0,
    /// The parser must refuse the value itself.
    bad: bool = false,
    /// A time's minute, null when it is empty.
    minute: ?u16 = null,
    /// A zone's decoded name, when it is good.
    zone: [timezone_max]u8 = undefined,
    zone_len: u32 = 0,

    fn slice(drawn: *const Drawn) []const u8 {
        assert(drawn.len <= drawn.text.len);
        return drawn.text[0..drawn.len];
    }

    fn add(drawn: *Drawn, text: []const u8) void {
        assert(drawn.len + text.len <= drawn.text.len);
        @memcpy(drawn.text[drawn.len..][0..text.len], text);
        drawn.len += @intCast(text.len);
        assert(drawn.len <= drawn.text.len);
    }
};

/// `decoded` as form text: letters and digits as they are or, now and then, escaped; '+'
/// always escaped, since it decodes to a space; anything else raw or escaped.
fn encode(random: std.Random, drawn: *Drawn, decoded: []const u8, escape_all: bool) void {
    const hex_upper = "0123456789ABCDEF";
    const hex_lower = "0123456789abcdef";
    const before = drawn.len;
    for (decoded) |byte| {
        const plain = std.ascii.isAlphanumeric(byte) or byte == ':' or byte == '/' or byte == '_' or byte == '-';
        if (!escape_all and plain and random.uintLessThan(u8, 8) != 0) {
            drawn.add(&.{byte});
        } else {
            const hex = if (random.boolean()) hex_upper else hex_lower;
            drawn.add(&.{ '%', hex[byte >> 4], hex[byte & 0xf] });
        }
    }
    assert(drawn.len - before >= decoded.len);
}

/// A time of day, good or with one fault.
fn drawTime(random: std.Random, drawn: *Drawn) void {
    drawn.* = .{};
    const picks = [_]u16{ 0, minute_last, random.uintAtMost(u16, minute_last) };
    const minute = picks[random.uintLessThan(u32, picks.len)];
    var hours: u32 = minute / 60;
    var minutes: u32 = minute % 60;
    const fault = random.uintLessThan(u8, 64);
    if (fault == 0 or fault >= 60) {
        drawn.minute = null; // Empty.
        return;
    }
    if (fault == 1) hours = random.intRangeAtMost(u32, 24, 99);
    if (fault == 2) minutes = random.intRangeAtMost(u32, 60, 99);
    var buffer: [8]u8 = undefined;
    var text = std.mem.print(&buffer, "{d:0>2}:{d:0>2}", .{ hours, minutes }) catch unreachable;
    assert(text.len == 5);
    switch (fault) {
        3 => {
            // No colon.
            buffer[2] = buffer[3];
            buffer[3] = buffer[4];
            text = buffer[0..4];
        },
        4 => buffer[([_]u8{ 0, 1, 3, 4 })[random.uintLessThan(u8, 4)]] = "a +/x"[random.uintLessThan(u8, 5)],
        5 => {
            buffer[5] = '0'; // One byte past the field's size.
            text = buffer[0..6];
        },
        6 => text = buffer[0 .. 1 + random.uintLessThan(u32, 4)],
        else => {},
    }
    encode(random, drawn, text, random.uintLessThan(u8, 8) == 0);
    if (fault == 7) drawn.add("%G");
    drawn.bad = fault >= 1 and fault <= 7;
    drawn.minute = if (drawn.bad) null else minute;
    assert(drawn.bad or drawn.minute != null);
}

/// Whether `name` is in the zone list, by a walk of every entry.
fn zoneKnown(name: []const u8) bool {
    for (zones.entries) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return true;
    }
    return false;
}

fn longestZone() []const u8 {
    var longest: []const u8 = zones.entries[0].name;
    for (zones.entries) |entry| {
        if (entry.name.len > longest.len) longest = entry.name;
    }
    return longest;
}

/// A timezone: none, a real zone, a near miss, a made-up name, too long or a bad escape.
/// `bad` is a decode failure; an unknown name has `zone_len` set and fails `zoneKnown`.
fn drawZone(random: std.Random, drawn: *Drawn) void {
    drawn.* = .{};
    var name: [timezone_max + 8]u8 = undefined;
    var len: u32 = 0;
    const pick = random.uintLessThan(u8, 12);
    switch (pick) {
        0 => len = 0,
        1 => {
            len = timezone_max + 1 + random.uintLessThan(u32, 4);
            @memset(name[0..len], 'A');
        },
        2 => {
            len = 1 + random.uintLessThan(u32, timezone_max);
            for (name[0..len]) |*byte| byte.* = "abcXYZ/_-"[random.uintLessThan(u8, 9)];
        },
        3 => {
            const longest = longestZone();
            len = @intCast(longest.len);
            @memcpy(name[0..len], longest);
        },
        else => {
            const entry = zones.entries[random.uintLessThan(u32, zones.count)];
            len = @intCast(entry.name.len);
            @memcpy(name[0..len], entry.name);
            if (pick == 4) {
                const at = random.uintLessThan(u32, len);
                if (std.ascii.isAlphabetic(name[at])) name[at] ^= 0x20;
            }
        },
    }
    assert(len <= name.len);
    encode(random, drawn, name[0..len], random.uintLessThan(u8, 8) == 0);
    drawn.bad = len > timezone_max;
    if (random.uintLessThan(u8, 24) == 0) {
        drawn.add(if (random.boolean()) "%G" else "%4");
        drawn.bad = true;
    }
    if (!drawn.bad) {
        @memcpy(drawn.zone[0..len], name[0..len]);
        drawn.zone_len = len;
    }
}

const Fields = struct {
    values: [field_count]Drawn = @splat(.{}),
    /// For each field: 0 missing, 1 once, 2 named twice.
    times: [field_count]u8 = @splat(1),
};

const Expected = struct {
    outcome: Outcome,
    availability: Availability = .unset,
};

/// A window from the model: null when both times are empty, or the error the parser names.
const WindowModel = union(enum) { empty, window: Window, refused: Outcome };

fn expectWindow(fields: *const Fields, start: u8, end: u8) WindowModel {
    var minutes: [2]?u16 = .{ null, null };
    for ([2]u8{ start, end }, 0..) |which, index| {
        assert(fields.times[which] <= 2);
        if (fields.times[which] == 2) return .{ .refused = .field_invalid };
        if (fields.times[which] == 1) {
            if (fields.values[which].bad) return .{ .refused = .field_invalid };
            minutes[index] = fields.values[which].minute;
        }
    }
    if (minutes[0] == null and minutes[1] == null) return .empty;
    if (minutes[0] == null or minutes[1] == null) return .{ .refused = .field_missing };
    if (minutes[0].? == minutes[1].?) return .{ .refused = .window_invalid };
    return .{ .window = .{ .start = minutes[0].?, .end = minutes[1].? } };
}

/// The answer the rules give for `fields`, checked in the parser's order.
fn expect(fields: *const Fields, mode: []const u8) Expected {
    const timezone = &fields.values[field_timezone];
    if (fields.times[field_timezone] == 0) return .{ .outcome = .field_missing };
    if (fields.times[field_timezone] == 2 or timezone.bad) return .{ .outcome = .field_invalid };
    if (timezone.zone_len > 0 and !zoneKnown(timezone.zone[0..timezone.zone_len])) return .{ .outcome = .timezone_unknown };
    if (fields.times[field_mode] == 0) return .{ .outcome = .field_missing };
    if (fields.times[field_mode] == 2) return .{ .outcome = .field_invalid };
    if (std.mem.eql(u8, mode, "none")) return .{ .outcome = .none };
    if (std.mem.eql(u8, mode, "every")) {
        return switch (expectWindow(fields, field_every, field_every + 1)) {
            .empty => .{ .outcome = .field_missing },
            .refused => |outcome| .{ .outcome = outcome },
            .window => |window| .{ .outcome = .every, .availability = .{ .every_day = window } },
        };
    }
    if (!std.mem.eql(u8, mode, "weekday")) return .{ .outcome = .field_invalid };
    var week: [days]?Window = @splat(null);
    for (0..days) |day| {
        const off = field_off + @as(u8, @intCast(day));
        if (fields.times[off] == 2) return .{ .outcome = .field_invalid };
        if (fields.times[off] == 1) {
            if (fields.values[off].bad) return .{ .outcome = .field_invalid };
            continue;
        }
        switch (expectWindow(fields, field_start + @as(u8, @intCast(day)), field_end + @as(u8, @intCast(day)))) {
            .empty => {},
            .refused => |outcome| return .{ .outcome = outcome },
            .window => |window| week[day] = window,
        }
    }
    return .{ .outcome = .weekday, .availability = .{ .per_weekday = week } };
}

fn windowEql(a: ?Window, b: ?Window) bool {
    if (a == null or b == null) return a == null and b == null;
    return a.?.start == b.?.start and a.?.end == b.?.end;
}

fn availabilityEql(a: *const Availability, b: *const Availability) bool {
    if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
    return switch (a.*) {
        .unset => true,
        .every_day => |window| windowEql(window, b.every_day),
        .per_weekday => |week| for (week, b.per_weekday) |x, y| {
            if (!windowEql(x, y)) break false;
        } else true,
    };
}

const Body = struct {
    bytes: [body_size]u8 = undefined,
    len: u32 = 0,

    fn add(body: *Body, text: []const u8) void {
        assert(body.len + text.len <= body_size);
        @memcpy(body.bytes[body.len..][0..text.len], text);
        body.len += @intCast(text.len);
    }
};

fn writeBody(random: std.Random, fields: *const Fields, mode: []const u8, body: *Body) bool {
    var order: [field_count]u8 = undefined;
    for (&order, 0..) |*slot, index| slot.* = @intCast(index);
    random.shuffle(u8, &order);
    for (order) |which| {
        var time: u8 = 0;
        while (time < fields.times[which]) : (time += 1) {
            assert(time < 2);
            if (body.len > 0) body.add("&");
            body.add(names[which]);
            body.add("=");
            body.add(if (which == field_mode) mode else fields.values[which].slice());
        }
    }
    // Fields the form never sends are passed over, up to the request's size limit.
    if (random.uintLessThan(u8, 8) == 0) body.add("&other=1");
    if (random.uintLessThan(u8, 16) == 0 and body.len + "&pad=".len < body_size) {
        body.add("&pad=");
        const room = body_size - body.len;
        @memset(body.bytes[body.len..][0..room], 'p');
        body.len += room;
        assert(body.len == body_size);
        return true;
    }
    return false;
}

fn step(random: std.Random, counts: *Counts) Error!void {
    var fields: Fields = .{};
    drawZone(random, &fields.values[field_timezone]);
    const modes = [_][]const u8{ "none", "none", "every", "every", "every", "every", "weekday", "weekday", "weekday", "weekday", "weekday", "weekday", "weekday", "weekday", "", "Every", "%65very", "weekday+", "nonee" };
    const mode = modes[random.uintLessThan(u32, modes.len)];
    for (field_every..field_off) |which| drawTime(random, &fields.values[which]);
    for (field_start..field_count) |which| drawTime(random, &fields.values[which]);
    const offs = [_][]const u8{ "yes", "yes", "yes", "yes", "yes", "yes", "yes", "yes", "on", "YES", "%79es", "yes+", "" };
    for (field_off..field_start) |which| {
        const value = offs[random.uintLessThan(u32, offs.len)];
        fields.values[which].add(value);
        fields.values[which].bad = !std.mem.eql(u8, value, "yes");
    }
    for (&fields.times, 0..) |*times, which| {
        const draw = random.uintLessThan(u8, 48);
        const is_off = which >= field_off and which < field_start;
        times.* = if (draw == 0) 2 else if (draw <= 2 or (is_off and draw < 36)) 0 else 1;
    }
    var body: Body = .{};
    const full = writeBody(random, &fields, mode, &body);
    const wanted = expect(&fields, mode);
    const got: Outcome = if (account_page.parseForm(body.bytes[0..body.len])) |settings| outcome: {
        const timezone = &fields.values[field_timezone];
        if (!std.mem.eql(u8, settings.timezone.slice(), timezone.zone[0..timezone.zone_len])) return error.Mismatch;
        if (!availabilityEql(&settings.availability, &wanted.availability)) return error.Mismatch;
        counts.longest_zone = @max(counts.longest_zone, settings.timezone.len);
        if (full) counts.full_bodies += 1;
        for (0..days) |day| {
            const window = settings.availability.windowOn(@intCast(day)) orelse continue;
            if (window.start == 0 or window.end == 0) counts.first_minute += 1;
            if (window.start == minute_last or window.end == minute_last) counts.last_minute += 1;
        }
        break :outcome switch (settings.availability) {
            .unset => .none,
            .every_day => .every,
            .per_weekday => .weekday,
        };
    } else |err| switch (err) {
        error.FieldMissing => .field_missing,
        error.FieldInvalid => .field_invalid,
        error.TimezoneUnknown => .timezone_unknown,
        error.WindowInvalid => .window_invalid,
    };
    if (got != wanted.outcome) {
        std.debug.print("fuzz account_form: wanted {t}, got {t} for \"{s}\"\n", .{ wanted.outcome, got, body.bytes[0..body.len] });
        return error.Mismatch;
    }
    counts.outcomes[@backingInt(got)] += 1;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0xacc0_f0a3_acc0_f0a3);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz account_form: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    var total: u32 = 0;
    for (counts.outcomes) |count| total += count;
    // Every iteration ended in exactly one outcome.
    assert(total == counts.iterations);
    std.debug.print("fuzz account_form: seed={d} outcomes={any} longest zone={d} 00:00={d} 23:59={d} full bodies={d}\n", .{
        seed, counts.outcomes, counts.longest_zone, counts.first_minute, counts.last_minute, counts.full_bodies,
    });
    for (counts.outcomes) |count| if (count == 0) return error.LimitMissed;
    if (counts.longest_zone != longestZone().len) return error.LimitMissed;
    if (counts.first_minute == 0 or counts.last_minute == 0 or counts.full_bodies == 0) return error.LimitMissed;
}
