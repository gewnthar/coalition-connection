//! Fuzz target for the parsers of a pilot's own characters (`cc.esi.character_parts`).
//!
//! Each iteration draws one part's answer from a model: skills, a skill queue, a location,
//! a ship, a wallet or attributes, with members in any order, unknown members between them and space
//! anywhere JSON allows. Written clean, the parser must give back exactly the model. Then
//! the same answer is broken one way: a named fault (a level of 6, a skill or position
//! given twice, a required member dropped, a wallet with an exponent or a leading zero)
//! must give its named error, and a cut at any byte or one byte changed must give an error
//! or a result inside every bound. Wallets are drawn as digits with extra decimals, and the
//! model cuts them to hundredths with its own arithmetic.
//!
//! The run fails with `error.LimitMissed` unless each part was read clean and each named
//! fault came up. Every loop is bounded; a failing seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const parts = cc.esi.character_parts;

pub const Error = error{ Mismatch, LimitMissed };

const Kind = enum(u8) { skills, queue, location, ship, wallet, online, attributes };
const Fault = enum(u8) { level, repeated, dropped, exponent, leading_zero };

/// Entries drawn per answer. Reason: the limits themselves are unit-tested; short answers
/// keep 100,000 iterations quick.
const entries_drawn_max: u32 = 12;
const body_size_max: u32 = 8 * 1024;

const Counts = struct {
    iterations: u32 = 0,
    clean: [std.enums.values(Kind).len]u32 = @splat(0),
    faults: [5]u32 = @splat(0),
    broken: u32 = 0,
};

const Body = struct {
    bytes: [body_size_max]u8 = undefined,
    writer: std.Io.Writer = undefined,

    fn start(body: *Body) *std.Io.Writer {
        body.writer = .fixed(&body.bytes);
        assert(body.writer.end == 0);
        assert(body.writer.buffer.len == body_size_max);
        return &body.writer;
    }
};

const Models = struct {
    skills: [parts.skills_max]parts.Skill = undefined,
    queue: [parts.queue_max]parts.QueueEntry = undefined,
};

const Outs = struct {
    skills: [parts.skills_max]parts.Skill = undefined,
    queue: [parts.queue_max]parts.QueueEntry = undefined,
    ship: parts.Ship = undefined,
};

fn space(random: std.Random, w: *std.Io.Writer) !void {
    if (random.uintLessThan(u8, 4) == 0) try w.writeAll(" \n\t"[0..random.uintAtMost(u8, 3)]);
}

fn unknown(random: std.Random, w: *std.Io.Writer) !void {
    const values = [_][]const u8{ "null", "[1,{\"a\":[]}]", "\"x\"", "-3", "true", "{}" };
    try w.print("\"extra_{d}\":{s},", .{ random.uintLessThan(u8, 9), values[random.uintLessThan(usize, values.len)] });
}

/// Writes the members `names[i]: values[i]` in a random order, unknown ones between.
fn object(random: std.Random, w: *std.Io.Writer, names: []const []const u8, values: []const []const u8) !void {
    assert(names.len == values.len and names.len <= 8);
    var order: [8]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
    random.shuffle(u8, order[0..names.len]);
    try w.writeByte('{');
    for (order[0..names.len], 0..) |index, at| {
        if (random.boolean()) try unknown(random, w);
        try space(random, w);
        try w.print("\"{s}\":", .{names[index]});
        try space(random, w);
        try w.writeAll(values[index]);
        if (at + 1 < names.len) try w.writeByte(',');
    }
    try w.writeByte('}');
}

fn writeSkills(random: std.Random, w: *std.Io.Writer, model: []const parts.Skill, total: i64, fault: ?Fault) !void {
    var list: [entries_drawn_max * 160 + 16]u8 = undefined;
    var lw: std.Io.Writer = .fixed(&list);
    try lw.writeByte('[');
    for (model, 0..) |skill, index| {
        if (index > 0) try lw.writeByte(',');
        var t: [3][24]u8 = undefined;
        const level = if (fault == .level and index == 0) 6 else skill.trained_level;
        const values = [_][]const u8{
            try std.fmt.bufPrint(&t[0], "{d}", .{skill.skill_id}),
            try std.fmt.bufPrint(&t[1], "{d}", .{level}),
            try std.fmt.bufPrint(&t[2], "{d}", .{skill.points}),
            if (skill.active_level == 0) "0" else "1",
        };
        const names = [_][]const u8{ "skill_id", "trained_skill_level", "skillpoints_in_skill", "active_skill_level" };
        const keep: usize = if (fault == .dropped and index == 0) 3 else 4;
        try object(random, &lw, names[0..keep], values[0..keep]);
    }
    try lw.writeByte(']');
    var t: [24]u8 = undefined;
    const names = [_][]const u8{ "skills", "total_sp", "unallocated_sp" };
    const values = [_][]const u8{ lw.buffered(), try std.fmt.bufPrint(&t, "{d}", .{total}), "7" };
    try object(random, w, &names, &values);
}

fn drawSkills(random: std.Random, model: *Models, fault: ?Fault) u32 {
    const count = random.uintAtMost(u32, entries_drawn_max);
    for (model.skills[0..count], 0..) |*skill, index| {
        const level = random.uintAtMost(u8, parts.level_max);
        skill.* = .{
            .skill_id = @intCast(index * 7 + 1 + random.uintLessThan(u32, 7)),
            .trained_level = level,
            .active_level = if (random.boolean()) 0 else 1,
            .points = random.uintAtMost(u32, std.math.maxInt(i32)),
        };
    }
    if (fault == .repeated and count >= 2) model.skills[count - 1].skill_id = model.skills[0].skill_id;
    return count;
}

fn checkSkills(random: std.Random, body: *Body, model: *Models, outs: *Outs, counts: *Counts, fault: ?Fault) Error!void {
    const count = drawSkills(random, model, fault);
    const total: i64 = random.int(u32);
    writeSkills(random, body.start(), model.skills[0..count], total, fault) catch return error.Mismatch;
    const result = parts.parseSkills(body.writer.buffered(), &outs.skills);
    const expected: ?parts.ParseError = if (fault == null or count == 0) null else switch (fault.?) {
        .level => error.LevelInvalid,
        .dropped => error.FieldInvalid,
        .repeated => if (count >= 2) error.Repeated else null,
        else => unreachable,
    };
    if (expected) |err| {
        if (result != err) return error.Mismatch;
        counts.faults[@backingInt(fault.?)] += 1;
        return;
    }
    const skills = result catch return error.Mismatch;
    if (skills.count != count or skills.total_sp != total or skills.unallocated_sp != 7) return error.Mismatch;
    for (model.skills[0..count], outs.skills[0..count]) |want, got| {
        if (!std.meta.eql(want, got)) return error.Mismatch;
    }
    if (fault == null) counts.clean[@backingInt(Kind.skills)] += 1;
}

fn drawDate(random: std.Random, out: *[24]u8) ![]const u8 {
    const seconds = random.intRangeAtMost(i64, 0, 7_289_654_399);
    const days = @divFloor(seconds, 86_400);
    const date = cc.tz.civil.civilFromDays(days);
    const of_day: u32 = @intCast(@mod(seconds, 86_400));
    return std.fmt.bufPrint(out, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        @as(u32, @intCast(date.year)), date.month, date.day, @divTrunc(of_day, 3600), @divTrunc(@mod(of_day, 3600), 60), @mod(of_day, 60),
    });
}

fn checkQueue(random: std.Random, body: *Body, model: *Models, outs: *Outs, counts: *Counts, fault: ?Fault) Error!void {
    const count = random.uintAtMost(u32, entries_drawn_max);
    const w = body.start();
    w.writeByte('[') catch return error.Mismatch;
    for (model.queue[0..count], 0..) |*entry, index| {
        var t: [5][24]u8 = undefined;
        const dated = random.boolean();
        const start = if (dated) drawDate(random, &t[3]) catch return error.Mismatch else "";
        const finish = if (dated) drawDate(random, &t[4]) catch return error.Mismatch else "";
        entry.* = .{
            .position = @intCast(if (fault == .repeated and index == 1) 0 else index),
            .skill_id = random.intRangeAtMost(u32, 1, parts.id_max),
            .level = random.uintAtMost(u8, parts.level_max),
            .start = if (dated) parts.parseDate(start) catch return error.Mismatch else null,
            .finish = if (dated) parts.parseDate(finish) catch return error.Mismatch else null,
        };
        var q: [2][26]u8 = undefined;
        const level: u8 = if (fault == .level and index == 0) 6 else entry.level;
        const names = [_][]const u8{ "queue_position", "skill_id", "finished_level", "start_date", "finish_date" };
        const values = [_][]const u8{
            std.fmt.bufPrint(&t[0], "{d}", .{entry.position}) catch return error.Mismatch,
            std.fmt.bufPrint(&t[1], "{d}", .{entry.skill_id}) catch return error.Mismatch,
            std.fmt.bufPrint(&t[2], "{d}", .{level}) catch return error.Mismatch,
            std.fmt.bufPrint(&q[0], "\"{s}\"", .{start}) catch return error.Mismatch,
            std.fmt.bufPrint(&q[1], "\"{s}\"", .{finish}) catch return error.Mismatch,
        };
        const keep: usize = if (fault == .dropped and index == 0) 2 else if (dated) 5 else 3;
        if (index > 0) w.writeByte(',') catch return error.Mismatch;
        object(random, w, names[0..keep], values[0..keep]) catch return error.Mismatch;
    }
    w.writeByte(']') catch return error.Mismatch;
    const result = parts.parseQueue(w.buffered(), &outs.queue);
    const expected: ?parts.ParseError = if (fault == null or count == 0) null else switch (fault.?) {
        .level => error.LevelInvalid,
        .dropped => error.FieldInvalid,
        .repeated => if (count >= 2) error.Repeated else null,
        else => unreachable,
    };
    if (expected) |err| {
        if (result != err) return error.Mismatch;
        counts.faults[@backingInt(fault.?)] += 1;
        return;
    }
    const got = result catch return error.Mismatch;
    if (got != count) return error.Mismatch;
    for (model.queue[0..count], outs.queue[0..count]) |want, have| {
        if (!std.meta.eql(want, have)) return error.Mismatch;
    }
    if (fault == null) counts.clean[@backingInt(Kind.queue)] += 1;
}

fn checkLocation(random: std.Random, body: *Body, counts: *Counts, fault: ?Fault) Error!void {
    const want: parts.Location = .{
        .system_id = random.intRangeAtMost(u32, 1, parts.id_max),
        .station_id = if (random.boolean()) random.intRangeAtMost(u32, 1, parts.id_max) else 0,
        .structure_id = if (random.boolean()) random.intRangeAtMost(u64, 1, std.math.maxInt(i64)) else 0,
    };
    var t: [3][24]u8 = undefined;
    var names: [3][]const u8 = undefined;
    var values: [3][]const u8 = undefined;
    var len: usize = 0;
    if (fault != .dropped) {
        names[len] = "solar_system_id";
        values[len] = std.fmt.bufPrint(&t[0], "{d}", .{want.system_id}) catch return error.Mismatch;
        len += 1;
    }
    if (want.station_id != 0) {
        names[len] = "station_id";
        values[len] = std.fmt.bufPrint(&t[1], "{d}", .{want.station_id}) catch return error.Mismatch;
        len += 1;
    }
    if (want.structure_id != 0) {
        names[len] = "structure_id";
        values[len] = std.fmt.bufPrint(&t[2], "{d}", .{want.structure_id}) catch return error.Mismatch;
        len += 1;
    }
    object(random, body.start(), names[0..len], values[0..len]) catch return error.Mismatch;
    const result = parts.parseLocation(body.writer.buffered());
    if (fault == .dropped) {
        if (result != error.FieldInvalid) return error.Mismatch;
        counts.faults[@backingInt(Fault.dropped)] += 1;
        return;
    }
    if (!std.meta.eql(want, result catch return error.Mismatch)) return error.Mismatch;
    counts.clean[@backingInt(Kind.location)] += 1;
}

/// Last time in game: `online` always, each time maybe; dropped, `online` is missing, and
/// repeated, it comes twice.
fn checkOnline(random: std.Random, body: *Body, counts: *Counts, fault: ?Fault) Error!void {
    var want: parts.Online = .{ .online = random.boolean() };
    var dates: [2][24]u8 = undefined;
    var quoted: [2][28]u8 = undefined;
    var names: [4][]const u8 = undefined;
    var values: [4][]const u8 = undefined;
    var len: usize = 0;
    if (fault != .dropped) {
        names[len] = "online";
        values[len] = if (want.online) "true" else "false";
        len += 1;
    }
    if (fault == .repeated) {
        names[len] = "online";
        values[len] = "false";
        len += 1;
    }
    for ([_][]const u8{ "last_login", "last_logout" }, 0..) |name, at| {
        if (random.boolean()) continue;
        const date = drawDate(random, &dates[at]) catch return error.Mismatch;
        const time = parts.parseDate(date) catch return error.Mismatch;
        if (at == 0) want.last_login = time else want.last_logout = time;
        names[len] = name;
        values[len] = std.fmt.bufPrint(&quoted[at], "\"{s}\"", .{date}) catch return error.Mismatch;
        len += 1;
    }
    object(random, body.start(), names[0..len], values[0..len]) catch return error.Mismatch;
    const result = parts.parseOnline(body.writer.buffered());
    if (fault) |kind| {
        if (result != error.FieldInvalid) return error.Mismatch;
        counts.faults[@backingInt(kind)] += 1;
        return;
    }
    const got = result catch return error.Mismatch;
    if (!std.meta.eql(want, got)) return error.Mismatch;
    // The time kept is never ahead of the clock, and is the clock when online.
    const now = random.intRangeAtMost(i64, 0, 7_289_654_399);
    if (got.seenAt(now)) |seen| {
        if (seen > now or (got.online and seen != now)) return error.Mismatch;
    } else if (got.online or got.last_login != null or got.last_logout != null) return error.Mismatch;
    try checkSession(got, now);
    counts.clean[@backingInt(Kind.online)] += 1;
}

/// Time in game's session from a parsed answer (src/esi/time_in_game.zig): never ahead of
/// the clock, from the login, and to ESI's cache time before the clock while online; or the named error its
/// times call for, the login ahead of the clock told first.
fn checkSession(online: parts.Online, now: i64) Error!void {
    const tig = cc.esi.time_in_game;
    const session = tig.sessionOf(online, now) catch |err| {
        const login = online.last_login orelse return if (err == error.LoginMissing) {} else error.Mismatch;
        if (login > now) return if (err == error.LoginAhead) {} else error.Mismatch;
        if (online.online) return error.Mismatch;
        const logout = online.last_logout orelse return if (err == error.LogoutMissing) {} else error.Mismatch;
        return if (err == error.LogoutBeforeLogin and logout < login) {} else error.Mismatch;
    };
    if (session.start != online.last_login.? or session.end > now or session.start > session.end) return error.Mismatch;
    if (online.online and session.end != @max(session.start, now - tig.online_cache_s)) return error.Mismatch;
}

fn checkShip(random: std.Random, body: *Body, outs: *Outs, counts: *Counts) Error!void {
    const alphabet = "abcXYZ 019<>&'-";
    var name: [64]u8 = undefined;
    const name_len = random.uintAtMost(u32, name.len);
    for (name[0..name_len]) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
    const type_id = random.intRangeAtMost(u32, 1, parts.id_max);
    var t: [2][80]u8 = undefined;
    const names = [_][]const u8{ "ship_type_id", "ship_name", "ship_item_id" };
    const values = [_][]const u8{
        std.fmt.bufPrint(&t[0], "{d}", .{type_id}) catch return error.Mismatch,
        std.fmt.bufPrint(&t[1], "\"{s}\"", .{name[0..name_len]}) catch return error.Mismatch,
        "1000000016991",
    };
    object(random, body.start(), &names, &values) catch return error.Mismatch;
    parts.parseShip(body.writer.buffered(), &outs.ship) catch return error.Mismatch;
    if (outs.ship.type_id != type_id or !std.mem.eql(u8, outs.ship.nameSlice(), name[0..name_len])) return error.Mismatch;
    counts.clean[@backingInt(Kind.ship)] += 1;
}

fn checkWallet(random: std.Random, body: *Body, counts: *Counts, fault: ?Fault) Error!void {
    const whole = random.uintAtMost(u64, 999_999_999_999_999) >> random.uintAtMost(u6, 49);
    const decimals = random.uintAtMost(u32, 6);
    var fraction: [6]u8 = undefined;
    for (fraction[0..decimals]) |*byte| byte.* = '0' + random.uintAtMost(u8, 9);
    const negative = random.uintLessThan(u8, 8) == 0;
    // The model: hundredths from the first two decimals, the rest cut.
    var cents: i64 = @as(i64, @intCast(whole)) * 100;
    if (decimals >= 1) cents += 10 * @as(i64, fraction[0] - '0');
    if (decimals >= 2) cents += fraction[1] - '0';
    if (negative) cents = -cents;
    const w = body.start();
    const sign: []const u8 = if (negative) "-" else "";
    const zero: []const u8 = if (fault == .leading_zero) "0" else "";
    w.print(" {s}{s}{d}", .{ sign, zero, whole }) catch return error.Mismatch;
    if (decimals > 0) w.print(".{s}", .{fraction[0..decimals]}) catch return error.Mismatch;
    if (fault == .exponent) w.writeAll("e2") catch return error.Mismatch;
    const result = parts.parseWallet(w.buffered());
    if (fault != null) {
        if (result != error.WalletInvalid) return error.Mismatch;
        counts.faults[@backingInt(fault.?)] += 1;
        return;
    }
    if ((result catch return error.Mismatch) != cents) return error.Mismatch;
    counts.clean[@backingInt(Kind.wallet)] += 1;
}

/// The five attributes in any order among unknown members (remaps and dates); a dropped or
/// repeated one is refused, as is one outside 1 to `attribute_max`.
fn checkAttributes(random: std.Random, body: *Body, counts: *Counts, fault: ?Fault) Error!void {
    var want: [5]u8 = undefined;
    for (&want) |*value| value.* = random.intRangeAtMost(u8, 1, parts.attribute_max);
    var text: [6][4]u8 = undefined;
    var names: [6][]const u8 = undefined;
    var values: [6][]const u8 = undefined;
    var len: usize = 0;
    for (parts.attributes_spec_fields, want, 0..) |name, value, at| {
        if (fault == .dropped and at == 0) continue;
        names[len] = name;
        values[len] = std.fmt.bufPrint(&text[at], "{d}", .{if (fault == .level and at == 1) parts.attribute_max + 1 else value}) catch return error.Mismatch;
        len += 1;
    }
    if (fault == .repeated) {
        names[len] = parts.attributes_spec_fields[4];
        values[len] = "7";
        len += 1;
    }
    object(random, body.start(), names[0..len], values[0..len]) catch return error.Mismatch;
    const result = parts.parseAttributes(body.writer.buffered());
    if (fault) |kind| {
        const expected: parts.ParseError = if (kind == .level) error.NumberInvalid else error.FieldInvalid;
        if (result != expected) return error.Mismatch;
        counts.faults[@backingInt(kind)] += 1;
        return;
    }
    const got = result catch return error.Mismatch;
    const read = [5]u8{ got.charisma, got.intelligence, got.memory, got.perception, got.willpower };
    if (!std.mem.eql(u8, &read, &want)) return error.Mismatch;
    counts.clean[@backingInt(Kind.attributes)] += 1;
}

/// Parses `bytes` as `kind`; any error is fine, and a result must be inside every bound.
fn checkBroken(kind: Kind, bytes: []const u8, outs: *Outs) Error!void {
    switch (kind) {
        .skills => if (parts.parseSkills(bytes, &outs.skills)) |skills| {
            if (skills.count > parts.skills_max or skills.total_sp < 0) return error.Mismatch;
            for (outs.skills[0..skills.count]) |skill| {
                if (skill.skill_id == 0 or skill.trained_level > 5 or skill.active_level > 5) return error.Mismatch;
            }
        } else |_| {},
        .queue => if (parts.parseQueue(bytes, &outs.queue)) |count| {
            for (outs.queue[0..count]) |entry| {
                if (entry.skill_id == 0 or entry.level > 5 or entry.position >= parts.queue_max) return error.Mismatch;
            }
        } else |_| {},
        .location => if (parts.parseLocation(bytes)) |location| {
            if (location.system_id == 0 or location.system_id > parts.id_max) return error.Mismatch;
        } else |_| {},
        .ship => if (parts.parseShip(bytes, &outs.ship)) |_| {
            if (outs.ship.type_id == 0 or outs.ship.name_len > parts.ship_name_size_max) return error.Mismatch;
        } else |_| {},
        .wallet => _ = parts.parseWallet(bytes) catch {},
        .online => if (parts.parseOnline(bytes)) |online| {
            if (online.seenAt(100)) |seen| if (seen > 100 or seen < 0) return error.Mismatch;
            try checkSession(online, 100);
        } else |_| {},
        .attributes => if (parts.parseAttributes(bytes)) |read| {
            for ([_]u8{ read.charisma, read.intelligence, read.memory, read.perception, read.willpower }) |value| {
                if (value < 1 or value > parts.attribute_max) return error.Mismatch;
            }
        } else |_| {},
    }
}

fn step(random: std.Random, body: *Body, model: *Models, outs: *Outs, counts: *Counts) Error!void {
    const kind = random.enumValue(Kind);
    const fault: ?Fault = if (random.uintLessThan(u8, 3) != 0) null else switch (kind) {
        .skills, .queue => @fromBackingInt(@intCast(random.uintAtMost(u8, 2))),
        .location => .dropped,
        .ship => null,
        .wallet => if (random.boolean()) .exponent else .leading_zero,
        .online => if (random.boolean()) .dropped else .repeated,
        .attributes => @fromBackingInt(@intCast(random.uintAtMost(u8, 2))),
    };
    switch (kind) {
        .skills => try checkSkills(random, body, model, outs, counts, fault),
        .queue => try checkQueue(random, body, model, outs, counts, fault),
        .location => try checkLocation(random, body, counts, fault),
        .ship => try checkShip(random, body, outs, counts),
        .wallet => try checkWallet(random, body, counts, fault),
        .online => try checkOnline(random, body, counts, fault),
        .attributes => try checkAttributes(random, body, counts, fault),
    }
    // The same answer, cut or with one byte changed.
    const len: u32 = @intCast(body.writer.end);
    assert(len > 0 and len <= body_size_max);
    if (random.boolean()) {
        try checkBroken(kind, body.bytes[0..random.uintLessThan(u32, len)], outs);
    } else {
        body.bytes[random.uintLessThan(u32, len)] = random.int(u8);
        try checkBroken(kind, body.bytes[0..len], outs);
    }
    counts.broken += 1;
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0xc4a2_9a27_c4a2_9a27);
    const random = prng.random();
    const static = struct {
        var body: Body = .{};
        var model: Models = .{};
        var outs: Outs = .{};
    };
    var counts: Counts = .{};
    while (counts.iterations < cc.constants.fuzz_iterations_max) : (counts.iterations += 1) {
        step(random, &static.body, &static.model, &static.outs, &counts) catch |err| {
            std.debug.print("fuzz character_parts: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == cc.constants.fuzz_iterations_max);
    assert(counts.broken == counts.iterations);
    std.debug.print("fuzz character_parts: seed={d} clean={any} faults={any}\n", .{ seed, counts.clean, counts.faults });
    for (counts.clean) |clean| if (clean == 0) return error.LimitMissed;
    for (counts.faults) |faults| if (faults == 0) return error.LimitMissed;
}
