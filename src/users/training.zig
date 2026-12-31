//! Training plans (roadmap core 88): one plan a character, of skill levels to train for
//! the things its pilot wants it to make, copy, research or invent, or for more slots.
//!
//! Job:
//!   `training_plans` holds each planned level: the skill, the level and the goal it was
//!   added for (a thing and an activity, or slots). `AddPlan` adds a goal's skills with every
//!   prerequisite, by the static data's sde_skills, leaving out what is trained or planned
//!   already, and only while the whole plan stays within `levels_max`. `RemovePlan` takes a
//!   level out with every planned level that needs it. Both act only on a character of the
//!   person's, and return its name; no row means nothing changed. `Plan` reads one plan,
//!   with each skill's rank, attributes and needs, and the character's attributes.
//!
//!   Ordering and times are worked out here, from what `Plan` read and the skills My
//!   characters read: each level after everything it needs, the time for each from the
//!   skill points it lacks and the character's attributes, and the text the game's skill
//!   plans import (a name and a level a line).
//!
//! Inputs: a goal's skills, from a form (untrusted: parsed with named errors); rows read
//! back (untrusted: decoded with named errors).
//!
//! Limits (src/constants.zig): training_plan_levels_max, training_goal_skills_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const parts = @import("../esi/character_parts.zig");

pub const levels_max: u32 = constants.training_plan_levels_max;
pub const seeds_max: u32 = constants.training_goal_skills_max;
pub const id_max: u32 = parts.id_max;
pub const name_size_max: u32 = constants.eve_name_size_max;
/// The most skills one skill needs, as the static data names them (src/sde/tables.zig).
pub const requires_max: u32 = 6;

comptime {
    assert(levels_max >= 1 and levels_max <= std.math.maxInt(u8));
    assert(seeds_max >= 1 and seeds_max <= std.math.maxInt(u8));
}

pub const Error = error{
    /// A value read back or posted that is out of range or of the wrong type.
    ValueInvalid,
    /// A name read back that is too long or not UTF-8.
    TextInvalid,
    /// More rows than a plan may hold.
    RowsTooMany,
};

/// What a goal was added for. The numbers are stored.
pub const Kind = enum(u8) {
    /// Make or react the thing.
    make = 1,
    copy = 2,
    /// Material and time research.
    research = 3,
    invent = 4,
    /// Make every part of the thing's chain.
    chain = 5,
    /// A slot or planet skill from the industry overview: no thing.
    slots = 6,

    pub fn words(kind: Kind) []const u8 {
        const at = @backingInt(kind);
        comptime assert(kind_words.len == kind_max);
        const result = kind_words[at - 1];
        assert(result.len > 0 and result.len <= 24);
        assert(std.mem.findScalar(u8, result, '<') == null);
        return result;
    }
};

/// By `Kind`, from 1.
const kind_words = [_][]const u8{ "make", "copy", "research", "invent", "make the whole chain", "more slots" };

pub const kind_max: u8 = @backingInt(Kind.slots);

/// A skill at a level.
pub const Seed = struct { skill: u32, level: u8 };

/// One goal to add: its kind, its thing (0 for slots) and the skills it needs.
pub const Ask = struct {
    kind: Kind = .make,
    type_id: u32 = 0,
    seeds: [seeds_max]Seed = undefined,
    len: u8 = 0,

    pub fn slice(ask: *const Ask) []const Seed {
        assert(ask.len <= seeds_max);
        assert((ask.kind == .slots) == (ask.type_id == 0));
        return ask.seeds[0..ask.len];
    }
};

/// A form's skills: "<skill>-<level>" joined by dots, as the pages write them, each level 1
/// to 5, at most `seeds_max`, none named twice.
pub fn parseSeeds(text: []const u8, out: *Ask) Error!void {
    assert(out.len == 0);
    assert(text.len <= constants.http_request_size_max);
    if (text.len == 0) return error.ValueInvalid;
    var pieces = std.mem.splitScalar(u8, text, '.');
    var count: u32 = 0;
    while (pieces.next()) |piece| : (count += 1) {
        assert(count <= text.len);
        if (out.len == seeds_max) return error.RowsTooMany;
        const dash = std.mem.findScalar(u8, piece, '-') orelse return error.ValueInvalid;
        const skill = try digitsOf(piece[0..dash], id_max);
        const level = try digitsOf(piece[dash + 1 ..], parts.level_max);
        if (skill == 0 or level == 0) return error.ValueInvalid;
        for (out.seeds[0..out.len]) |seed| if (seed.skill == skill) return error.ValueInvalid;
        out.seeds[out.len] = .{ .skill = skill, .level = @intCast(level) };
        out.len += 1;
    }
    assert(out.len >= 1 and out.len <= seeds_max);
}

/// Plain decimal digits, 1 to 10 of them, no more than `max`.
pub fn digitsOf(text: []const u8, max: u32) Error!u32 {
    assert(max > 0);
    if (text.len == 0 or text.len > 10) return error.ValueInvalid;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return error.ValueInvalid;
    const value = std.fmt.parseUnsigned(u64, text, 10) catch return error.ValueInvalid;
    if (value > max) return error.ValueInvalid;
    const result: u32 = @intCast(value);
    assert(std.fmt.count("{d}", .{result}) <= text.len);
    return result;
}

/// Migration 36's table of planned levels. A character's rows go with it.
pub const schema_sql = std.fmt.comptimePrint(
    \\CREATE TABLE training_plans (
    \\    character_id int8 NOT NULL REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    skill_id int4 NOT NULL CHECK (skill_id BETWEEN 1 AND {[id]d}),
    \\    level int2 NOT NULL CHECK (level BETWEEN 1 AND 5),
    \\    goal_type_id int4 CHECK (goal_type_id BETWEEN 1 AND {[id]d}),
    \\    goal_kind int2 NOT NULL CHECK (goal_kind BETWEEN 1 AND {[kind]d}),
    \\    PRIMARY KEY (character_id, skill_id, level)
    \\);
    \\CREATE FUNCTION training_plan_left(c int8) RETURNS int8 LANGUAGE sql VOLATILE AS $left$
    \\    SELECT count(*) FROM training_plans p LEFT JOIN character_skills cs
    \\        ON cs.character_id = p.character_id AND cs.skill_id = p.skill_id
    \\    WHERE p.character_id = c AND p.level > coalesce(cs.trained_level, 0)
    \\$left$
, .{ .id = id_max, .kind = kind_max });

/// Person $1's character $2: the goal's skills $3 and levels $4 (comma lists), its thing
/// $5 (null for slots) and kind $6. Every level up to each, and every prerequisite's,
/// through sde_skills, goes in unless trained or planned; nothing goes in when the plan's
/// levels left to train would pass `levels_max`, and levels trained since leave it. Each
/// level is looked up in the plan through its key, never by reading every plan. Returns
/// the character's name when the plan had room and the static data knows one of the
/// goal's skills, else no row.
///
/// Two adds at once: the character's row is locked first, and the levels left are counted
/// by `training_plan_left`, a volatile function, which reads with a snapshot of its own
/// taken once the lock is held, so the second add sees the first one's rows. Its own new
/// levels were picked on the statement's older snapshot: a level the first add put in is
/// skipped on conflict, and counted as new, so the check only ever errs on refusing.
pub const AddPlan = query.Statement(std.fmt.comptimePrint(
    "WITH RECURSIVE own AS (SELECT character_id, name FROM characters WHERE user_id = $1 AND character_id = $2 FOR UPDATE), " ++
        "seed AS (SELECT s.id, s.level FROM unnest(string_to_array($3, ',')::int4[], string_to_array($4, ',')::int2[]) AS s(id, level)), " ++
        "need(skill_id, level) AS (SELECT id, level FROM seed UNION SELECT (r ->> 'type_id')::int4, (r ->> 'level')::int2 " ++
        "FROM need JOIN sde_skills k ON k.id = need.skill_id CROSS JOIN LATERAL jsonb_array_elements(k.requires) r), " ++
        "wanted AS (SELECT n.skill_id, generate_series(1, max(n.level)::int4)::int2 AS level FROM need n " ++
        "JOIN sde_skills k ON k.id = n.skill_id GROUP BY n.skill_id), " ++
        "fresh AS (SELECT w.skill_id, w.level FROM wanted w CROSS JOIN own LEFT JOIN LATERAL (SELECT 1 AS planned FROM training_plans p " ++
        "WHERE p.character_id = own.character_id AND p.skill_id = w.skill_id AND p.level = w.level LIMIT 1) x ON true " ++
        "WHERE x.planned IS NULL AND w.level > coalesce((SELECT cs.trained_level FROM character_skills cs " ++
        "WHERE cs.character_id = own.character_id AND cs.skill_id = w.skill_id), 0)), " ++
        "room AS (SELECT training_plan_left(own.character_id) + (SELECT count(*) FROM fresh) <= {d} " ++
        "AND EXISTS (SELECT 1 FROM seed JOIN sde_skills k ON k.id = seed.id) AS fits FROM own), " ++
        "trained AS (DELETE FROM training_plans p USING own, character_skills cs WHERE p.character_id = own.character_id " ++
        "AND cs.character_id = p.character_id AND cs.skill_id = p.skill_id AND p.level <= cs.trained_level RETURNING 1), " ++
        "added AS (INSERT INTO training_plans (character_id, skill_id, level, goal_type_id, goal_kind) " ++
        "SELECT own.character_id, f.skill_id, f.level, $5, $6 FROM own, fresh f, room WHERE room.fits " ++
        "ON CONFLICT (character_id, skill_id, level) DO NOTHING RETURNING 1) " ++
        "SELECT own.name FROM own, room WHERE room.fits AND (SELECT count(*) FROM added) + (SELECT count(*) FROM trained) >= 0",
    .{levels_max},
), &.{ .int8, .int8, .text, .text, .int4, .int2 }, &.{.text});

/// Person $1's character $2: skill $3 at level $4 leaves the plan, with every planned
/// level that needs it: the skill's higher levels, and any skill whose needs name it at
/// that level or above, and so on. Returns the character's name, or no row when it isn't
/// the person's.
pub const RemovePlan = query.Statement(
    "WITH RECURSIVE own AS (SELECT character_id, name FROM characters WHERE user_id = $1 AND character_id = $2 FOR UPDATE), " ++
        "gone(skill_id, level) AS (SELECT $3::int4, $4::int2 UNION SELECT p.skill_id, p.level FROM gone g " ++
        "JOIN training_plans p ON p.character_id = $2 LEFT JOIN sde_skills k ON k.id = p.skill_id " ++
        "WHERE (p.skill_id = g.skill_id AND p.level > g.level) OR (p.level = 1 AND k.requires IS NOT NULL AND " ++
        "jsonb_path_exists(k.requires, '$[*] ? (@.type_id == $s && @.level >= $l)', jsonb_build_object('s', g.skill_id, 'l', g.level)))), " ++
        "dropped AS (DELETE FROM training_plans p USING own, gone g WHERE p.character_id = own.character_id " ++
        "AND p.skill_id = g.skill_id AND p.level = g.level RETURNING 1) " ++
        "SELECT own.name FROM own WHERE (SELECT count(*) FROM dropped) >= 0",
    &.{ .int8, .int8, .int4, .int2 },
    &.{.text},
);

/// Bytes of one of `AddPlan`'s lists: every skill as its longest decimal and a comma.
pub const list_size_max: u32 = seeds_max * ("2147483647".len + 1);

/// `AddPlan`'s two lists, written from an ask.
pub const Lists = struct {
    skills: [list_size_max]u8 = undefined,
    skills_len: u32 = 0,
    levels: [list_size_max]u8 = undefined,
    levels_len: u32 = 0,
};

/// `AddPlan`'s parameters; the lists are written into `lists`, which must stay put.
pub fn addParameters(user: u64, character: u32, ask: *const Ask, lists: *Lists) AddPlan.Parameters {
    assert(user >= 1 and user <= std.math.maxInt(i64));
    assert(character >= 1 and character <= id_max and ask.len >= 1);
    var skills: std.Io.Writer = .fixed(&lists.skills);
    var levels: std.Io.Writer = .fixed(&lists.levels);
    for (ask.slice(), 0..) |seed, at| {
        // Each entry fits its share of the list (`list_size_max`), so neither write fails.
        comptime assert(std.fmt.count(",{d}", .{id_max}) * seeds_max <= list_size_max);
        skills.print("{s}{d}", .{ if (at == 0) "" else ",", seed.skill }) catch unreachable;
        levels.print("{s}{d}", .{ if (at == 0) "" else ",", seed.level }) catch unreachable;
    }
    lists.skills_len = @intCast(skills.end);
    lists.levels_len = @intCast(levels.end);
    return .{
        .{ .int8 = @intCast(user) },
        .{ .int8 = character },
        .{ .text = lists.skills[0..lists.skills_len] },
        .{ .text = lists.levels[0..lists.levels_len] },
        if (ask.type_id == 0) null else .{ .int4 = @intCast(ask.type_id) },
        .{ .int2 = @backingInt(ask.kind) },
    };
}

pub fn removeParameters(user: u64, character: u32, seed: Seed) RemovePlan.Parameters {
    assert(user >= 1 and user <= std.math.maxInt(i64));
    assert(character >= 1 and seed.skill >= 1 and seed.level >= 1 and seed.level <= parts.level_max);
    return .{ .{ .int8 = @intCast(user) }, .{ .int8 = character }, .{ .int4 = @intCast(seed.skill) }, .{ .int2 = seed.level } };
}

/// Person $1's character $2's plan, one row a level: skill, level, goal thing (0 for
/// slots) and kind, the skill's rank and attributes (0 when the static data hasn't it),
/// its needs as "<skill>-<level>" joined by dots, the skill's and the goal's names, and
/// the character's five attributes (null when not read yet). One past the limit at most.
pub const Plan = query.Statement(std.fmt.comptimePrint(
    "SELECT p.skill_id::int8, p.level, coalesce(p.goal_type_id, 0)::int8, p.goal_kind, coalesce(k.rank, 0)::int2, " ++
        "coalesce(k.primary_attribute, 0)::int2, coalesce(k.secondary_attribute, 0)::int2, " ++
        "coalesce((SELECT string_agg((r ->> 'type_id') || '-' || (r ->> 'level'), '.') FROM jsonb_array_elements(k.requires) r), ''), " ++
        "n.name, g.name, a.charisma, a.intelligence, a.memory, a.perception, a.willpower " ++
        "FROM training_plans p JOIN characters c ON c.character_id = p.character_id " ++
        "LEFT JOIN sde_skills k ON k.id = p.skill_id LEFT JOIN sde_types n ON n.id = p.skill_id " ++
        "LEFT JOIN sde_types g ON g.id = p.goal_type_id LEFT JOIN character_attributes a ON a.character_id = p.character_id " ++
        "WHERE c.user_id = $1 AND c.character_id = $2 ORDER BY p.skill_id, p.level LIMIT {d}",
    .{levels_max + 1},
), &.{ .int8, .int8 }, &.{ .int8, .int2, .int8, .int2, .int2, .int2, .int2, .text, .text, .text, .int2, .int2, .int2, .int2, .int2 });

/// A name from the static data; empty while it hasn't been read.
pub const Name = struct {
    bytes: [name_size_max]u8 = undefined,
    len: u8 = 0,

    pub fn slice(name: *const Name) []const u8 {
        assert(name.len <= name_size_max);
        return name.bytes[0..name.len];
    }
};

/// One planned level, as `Plan` reads it.
pub const Item = struct {
    skill: u32,
    level: u8,
    goal_type: u32,
    goal_kind: Kind,
    /// 0 when the static data hasn't the skill.
    rank: u8,
    primary: u16,
    secondary: u16,
    requires: [requires_max]Seed,
    requires_len: u8,
    name: Name,
    goal_name: Name,

    pub fn requiresSlice(item: *const Item) []const Seed {
        assert(item.requires_len <= requires_max);
        assert(item.level >= 1 and item.level <= parts.level_max);
        return item.requires[0..item.requires_len];
    }
};

/// Reads one `Plan` row into `item`, and the character's attributes into `attributes`
/// (null when not read). The fields come in `Plan`'s order.
/// What decoding a row may fail with: the row's own framing, or a value out of range.
pub const DecodeError = Error || query.Error;

pub fn decodeItem(item: *Item, attributes: *?parts.Attributes, row: *query.Row) DecodeError!void {
    assert(attributes.* == null or attributes.*.?.charisma >= 1);
    item.skill = try idOf(try row.field());
    const level = try intOf(i16, try row.field());
    if (level < 1 or level > parts.level_max) return error.ValueInvalid;
    item.level = @intCast(level);
    const goal = try intOf(i64, try row.field());
    if (goal < 0 or goal > id_max) return error.ValueInvalid;
    item.goal_type = @intCast(goal);
    const kind = try intOf(i16, try row.field());
    if (kind < 1 or kind > kind_max) return error.ValueInvalid;
    item.goal_kind = @fromBackingInt(@intCast(kind));
    if ((item.goal_kind == .slots) != (item.goal_type == 0)) return error.ValueInvalid;
    item.rank = @intCast(try smallOf(try row.field(), 0, 16));
    item.primary = try smallOf(try row.field(), 0, 168);
    item.secondary = try smallOf(try row.field(), 0, 168);
    try decodeRequires(item, try row.field());
    try decodeName(&item.name, try row.field());
    try decodeName(&item.goal_name, try row.field());
    var read: [5]u8 = undefined;
    var nulls: u32 = 0;
    for (&read) |*value| {
        const field = try row.field();
        if (field == null) {
            nulls += 1;
            value.* = 0;
        } else value.* = @intCast(try smallOf(field, 1, parts.attribute_max));
    }
    if (nulls != 0 and nulls != read.len) return error.ValueInvalid;
    attributes.* = if (nulls == 0) .{ .charisma = read[0], .intelligence = read[1], .memory = read[2], .perception = read[3], .willpower = read[4] } else null;
    assert(item.level >= 1 and item.requires_len <= requires_max);
}

fn decodeRequires(item: *Item, field: ?[]const u8) Error!void {
    assert(item.level >= 1);
    const text = field orelse return error.ValueInvalid;
    item.requires_len = 0;
    if (text.len == 0) return;
    var pieces = std.mem.splitScalar(u8, text, '.');
    var count: u32 = 0;
    while (pieces.next()) |piece| : (count += 1) {
        assert(count <= text.len);
        if (item.requires_len == requires_max) return error.ValueInvalid;
        const dash = std.mem.findScalar(u8, piece, '-') orelse return error.ValueInvalid;
        const skill = try digitsOf(piece[0..dash], id_max);
        const level = try digitsOf(piece[dash + 1 ..], parts.level_max);
        if (skill == 0 or level == 0) return error.ValueInvalid;
        item.requires[item.requires_len] = .{ .skill = skill, .level = @intCast(level) };
        item.requires_len += 1;
    }
    assert(item.requires_len <= requires_max);
}

fn decodeName(name: *Name, field: ?[]const u8) Error!void {
    assert(name.len <= name_size_max);
    defer assert(name.len == 0 or std.unicode.utf8ValidateSlice(name.slice()));
    const bytes = field orelse {
        name.len = 0;
        return;
    };
    if (bytes.len == 0 or bytes.len > name_size_max) return error.TextInvalid;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.TextInvalid;
    @memcpy(name.bytes[0..bytes.len], bytes);
    name.len = @intCast(bytes.len);
}

fn intOf(comptime T: type, field: ?[]const u8) Error!T {
    const bytes = field orelse return error.ValueInvalid;
    return query.decodeInt(T, bytes) catch return error.ValueInvalid;
}

fn idOf(field: ?[]const u8) Error!u32 {
    const value = try intOf(i64, field);
    if (value < 1 or value > id_max) return error.ValueInvalid;
    return @intCast(value);
}

fn smallOf(field: ?[]const u8, low: i16, high: i16) Error!u16 {
    assert(low >= 0 and low <= high);
    const value = try intOf(i16, field);
    if (value < low or value > high) return error.ValueInvalid;
    return @intCast(value);
}

// ---- Working out a plan ------------------------------------------------------------------

/// Skill points a rank-1 skill holds at each level, 0 to 5: 250 times the square root of 32
/// to the level less one, as the game rounds it (EVE University, "Skill points").
pub const points_rank_1 = [_]u32{ 0, 250, 1415, 8000, 45255, 256000 };

/// The skill points a skill of `rank` holds at `level`.
pub fn pointsAt(rank: u8, level: u8) u64 {
    assert(rank >= 1 and rank <= 16);
    assert(level <= parts.level_max);
    return @as(u64, points_rank_1[level]) * rank;
}

/// The attribute that `id` names (164 charisma to 168 willpower); 0 for any other.
pub fn attributeOf(attributes: parts.Attributes, id: u16) u32 {
    assert(attributes.charisma <= parts.attribute_max and attributes.willpower <= parts.attribute_max);
    assert(attributes.memory <= parts.attribute_max and attributes.perception <= parts.attribute_max);
    return switch (id) {
        164 => attributes.charisma,
        165 => attributes.intelligence,
        166 => attributes.memory,
        167 => attributes.perception,
        168 => attributes.willpower,
        else => 0,
    };
}

/// Seconds to train `points` skill points with these two attributes: the game trains a
/// skill at its primary plus half its secondary a minute. Rounded up.
pub fn secondsFor(points: u64, primary: u32, secondary: u32) u64 {
    assert(primary <= parts.attribute_max and secondary <= parts.attribute_max);
    assert(points <= pointsAt(16, 5));
    const half_rate = 2 * @as(u64, primary) + secondary;
    if (half_rate == 0) return 0;
    // points / (p + s/2) minutes = points * 120 / (2p + s) seconds.
    return (points * 120 + half_rate - 1) / half_rate;
}

/// What a character holds of one skill, from My characters' read.
pub const Held = struct { level: u8 = 0, points: i64 = 0, queued: u8 = 0 };

/// The order to train `items` in: each after every level it needs that is planned, then by
/// skill and level. A level's needs are its skill's level below and, for level 1, each
/// skill the static data says it needs, at every planned level up to the one needed.
/// Writes the indices into `out` and returns them. Bounded: a loop in the data (which
/// the game has none of) stops after `items.len` rounds, leaving some order.
pub fn order(items: []const Item, out: *[levels_max]u8) []const u8 {
    assert(items.len <= levels_max);
    var depth: [levels_max]u8 = @splat(0);
    var round: u32 = 0;
    while (round <= items.len) : (round += 1) {
        var changed = false;
        for (items, 0..) |*item, at| {
            for (items, 0..) |*other, from| {
                if (!needs(item, other)) continue;
                if (depth[at] <= depth[from]) {
                    depth[at] = depth[from] +| 1;
                    changed = true;
                }
            }
        }
        if (!changed) break;
    }
    for (out[0..items.len], 0..) |*slot, at| slot.* = @intCast(at);
    const Context = struct {
        items: []const Item,
        depth: *const [levels_max]u8,
        fn less(context: @This(), a: u8, b: u8) bool {
            if (context.depth[a] != context.depth[b]) return context.depth[a] < context.depth[b];
            const x = &context.items[a];
            const y = &context.items[b];
            if (x.skill != y.skill) return x.skill < y.skill;
            return x.level < y.level;
        }
    };
    std.sort.insertion(u8, out[0..items.len], Context{ .items = items, .depth = &depth }, Context.less);
    assert(items.len == 0 or out[0] < items.len);
    return out[0..items.len];
}

/// Whether `item` needs `other` first.
fn needs(item: *const Item, other: *const Item) bool {
    assert(item.level >= 1 and other.level >= 1);
    assert(item.requires_len <= requires_max);
    if (item == other) return false;
    if (other.skill == item.skill) return other.level < item.level;
    if (item.level != 1) return false;
    for (item.requiresSlice()) |need| {
        if (need.skill == other.skill and other.level <= need.level) return true;
    }
    return false;
}

/// The skill points `item` still lacks, given what is held of its skill; null when the
/// static data hasn't the skill.
pub fn pointsLeft(item: *const Item, held: Held) ?u64 {
    assert(item.level >= 1 and item.level <= parts.level_max);
    assert(held.level <= parts.level_max);
    if (item.rank == 0) return null;
    if (held.level >= item.level) return 0;
    const end = pointsAt(item.rank, item.level);
    const start = pointsAt(item.rank, item.level - 1);
    // The level being trained counts what is in it already; points read back past the
    // level's end count it as done.
    const from: u64 = if (held.level == item.level - 1 and held.points > 0) @max(start, @as(u64, @intCast(held.points))) else start;
    return end -| from;
}

/// The seconds `item` takes, or null when its rank or the attributes aren't known.
pub fn secondsOf(item: *const Item, held: Held, attributes: ?parts.Attributes) ?u64 {
    assert(item.level >= 1);
    assert(held.level <= parts.level_max);
    const read = attributes orelse return null;
    const points = pointsLeft(item, held) orelse return null;
    return secondsFor(points, attributeOf(read, item.primary), attributeOf(read, item.secondary));
}

/// Writes one line for the game's skill plan import: "<name> <level>". A skill with no
/// name yet is written by its ID, which the game won't take, so the page says so.
pub fn writeImportLine(writer: *std.Io.Writer, item: *const Item) std.Io.Writer.Error!void {
    assert(item.level >= 1 and item.level <= parts.level_max);
    assert(item.name.len <= name_size_max);
    if (item.name.len > 0) try writer.writeAll(item.name.slice()) else try writer.print("{d}", .{item.skill});
    try writer.print(" {d}\n", .{item.level});
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn testItem(skill: u32, level: u8, requires: []const Seed) Item {
    var item: Item = .{ .skill = skill, .level = level, .goal_type = 1, .goal_kind = .make, .rank = 1, .primary = 165, .secondary = 166, .requires = undefined, .requires_len = @intCast(requires.len), .name = .{}, .goal_name = .{} };
    @memcpy(item.requires[0..requires.len], requires);
    return item;
}

test "training: seeds are read as the pages write them, and each bad list refused" {
    var ask: Ask = .{};
    try parseSeeds("3380-5.3387-4", &ask);
    try testing.expectEqual(@as(u8, 2), ask.len);
    try testing.expectEqual(Seed{ .skill = 3387, .level = 4 }, ask.seeds[1]);
    const bad = [_][]const u8{ "", "3380", "3380-6", "3380-0", "0-1", "3380-5.3380-4", "3380-5.", "x-1", "2147483648-1", "3380-5,3387-4" };
    for (bad) |text| {
        var each: Ask = .{};
        try testing.expectError(error.ValueInvalid, parseSeeds(text, &each));
    }
    var full: Ask = .{};
    var text: [seeds_max * 8]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&text);
    for (0..seeds_max) |n| try writer.print("{s}{d}-1", .{ if (n == 0) "" else ".", n + 1 });
    try parseSeeds(writer.buffered(), &full);
    try testing.expectEqual(@as(u8, seeds_max), full.len);
    try writer.writeAll(".999-1");
    var over: Ask = .{};
    try testing.expectError(error.RowsTooMany, parseSeeds(writer.buffered(), &over));
}

test "training: skill points and times are the game's" {
    try testing.expectEqual(@as(u64, 256000 * 8), pointsAt(8, 5));
    try testing.expectEqual(@as(u64, 1415 * 3), pointsAt(3, 2));
    // Intelligence 27 and memory 21 train 37.5 points a minute: 250 points in 400 s.
    try testing.expectEqual(@as(u64, 400), secondsFor(250, 27, 21));
    // Rounded up: 251 points take 401.6 s.
    try testing.expectEqual(@as(u64, 402), secondsFor(251, 27, 21));
    const read: parts.Attributes = .{ .charisma = 17, .intelligence = 27, .memory = 21, .perception = 20, .willpower = 19 };
    try testing.expectEqual(@as(u32, 21), attributeOf(read, 166));
    try testing.expectEqual(@as(u32, 0), attributeOf(read, 169));
    var item = testItem(3380, 2, &.{});
    try testing.expectEqual(@as(?u64, 1165), pointsLeft(&item, .{ .level = 1, .points = 250 }));
    // Part of the level trained already counts.
    try testing.expectEqual(@as(?u64, 415), pointsLeft(&item, .{ .level = 1, .points = 1000 }));
    try testing.expectEqual(@as(?u64, 0), pointsLeft(&item, .{ .level = 2, .points = 1415 }));
    try testing.expectEqual(@as(?u64, 1165), pointsLeft(&item, .{}));
    try testing.expectEqual(@as(?u64, 1864), secondsOf(&item, .{ .level = 1 }, read));
    try testing.expectEqual(@as(?u64, null), secondsOf(&item, .{}, null));
    item.rank = 0;
    try testing.expectEqual(@as(?u64, null), pointsLeft(&item, .{}));
}

test "training: each level comes after everything it needs" {
    // Advanced Mass Production 1 needs Mass Production 4, which needs Industry 2. The plan
    // holds them out of order.
    const items = [_]Item{
        testItem(24625, 1, &.{.{ .skill = 3387, .level = 4 }}),
        testItem(3387, 4, &.{.{ .skill = 3380, .level = 2 }}),
        testItem(3387, 1, &.{.{ .skill = 3380, .level = 2 }}),
        testItem(3380, 2, &.{}),
        testItem(3387, 3, &.{.{ .skill = 3380, .level = 2 }}),
        testItem(3380, 1, &.{}),
        testItem(3387, 2, &.{.{ .skill = 3380, .level = 2 }}),
        testItem(24625, 2, &.{.{ .skill = 3387, .level = 4 }}),
    };
    var out: [levels_max]u8 = undefined;
    const sorted = order(&items, &out);
    try testing.expectEqual(items.len, sorted.len);
    const expected = [_]Seed{
        .{ .skill = 3380, .level = 1 }, .{ .skill = 3380, .level = 2 }, .{ .skill = 3387, .level = 1 },  .{ .skill = 3387, .level = 2 },
        .{ .skill = 3387, .level = 3 }, .{ .skill = 3387, .level = 4 }, .{ .skill = 24625, .level = 1 }, .{ .skill = 24625, .level = 2 },
    };
    for (sorted, expected) |at, want| {
        try testing.expectEqual(want.skill, items[at].skill);
        try testing.expectEqual(want.level, items[at].level);
    }
}

test "training: a skill comes after the needed skill's last needed level, whatever the IDs" {
    // Skill 100 needs skill 5000 at level 2: both of 5000's levels come first, though 100
    // sorts before 5000 and would tie with level 2 on depth if only level 1 were needed.
    const items = [_]Item{
        testItem(100, 1, &.{.{ .skill = 5000, .level = 2 }}),
        testItem(5000, 2, &.{}),
        testItem(5000, 1, &.{}),
    };
    var out: [levels_max]u8 = undefined;
    const sorted = order(&items, &out);
    try testing.expectEqual(@as(u8, 2), sorted[0]);
    try testing.expectEqual(@as(u8, 1), sorted[1]);
    try testing.expectEqual(@as(u8, 0), sorted[2]);
}

test "training: a loop in the data still ends, with every level placed once" {
    const items = [_]Item{
        testItem(1, 1, &.{.{ .skill = 2, .level = 1 }}),
        testItem(2, 1, &.{.{ .skill = 1, .level = 1 }}),
    };
    var out: [levels_max]u8 = undefined;
    const sorted = order(&items, &out);
    try testing.expectEqual(@as(usize, 2), sorted.len);
    try testing.expect(sorted[0] != sorted[1]);
}

test "training: an import line is the name and the level, or the ID without a name" {
    var item = testItem(3387, 4, &.{});
    var text: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&text);
    try writeImportLine(&writer, &item);
    @memcpy(item.name.bytes[0..15], "Mass Production");
    item.name.len = 15;
    try writeImportLine(&writer, &item);
    try testing.expectEqualStrings("3387 4\nMass Production 4\n", writer.buffered());
}

test "training: the add's lists and parameters, and the statements' shape" {
    var ask: Ask = .{ .kind = .chain, .type_id = 587 };
    try parseSeeds("3380-5.3387-4", &ask);
    var lists: Lists = .{};
    const parameters = addParameters(4, 90_000_001, &ask, &lists);
    try testing.expectEqualStrings("3380,3387", parameters[2].?.text);
    try testing.expectEqualStrings("5,4", parameters[3].?.text);
    try testing.expectEqual(@as(i32, 587), parameters[4].?.int4);
    try testing.expectEqual(@as(i16, 5), parameters[5].?.int2);
    var slots: Ask = .{ .kind = .slots };
    try parseSeeds("24625-4", &slots);
    try testing.expect(addParameters(4, 1, &slots, &lists)[4] == null);
    try testing.expect(std.mem.find(u8, AddPlan.text, "training_plan_left(own.character_id) + (SELECT count(*) FROM fresh) <= 150 ") != null);
    try testing.expect(std.mem.find(u8, Plan.text, "LIMIT 151") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "goal_kind BETWEEN 1 AND 6") != null);
    const removed = removeParameters(4, 9, .{ .skill = 3380, .level = 2 });
    try testing.expectEqual(@as(i16, 2), removed[3].?.int2);
}
