//! A pilot's own characters (roadmap core 59): the parts read with the character's
//! token, when each part is due, and bounded parsers for ESI's answers. Last time in game
//! (core 60) and inventory (core 71, src/esi/inventory.zig) are parts too.
//!
//! Job:
//!   Name the five parts (skills, skill queue, location, ship, wallet), the route and the
//!   scope each needs, and the shortest gap between two reads of it. Say whether a part is
//!   due: never when it was refused, at once when never read, otherwise once its Expires has
//!   passed and its gap since the last read has too. Read each answer into fixed arrays
//!   with named errors: ESI is outside data, so nothing here asserts on it.
//!
//!   The wallet is read from its digits into hundredths of ISK, exactly, never through a
//!   float: decimals past the second are cut, and an exponent is refused.
//!
//! Inputs:
//!   ESI's answer bodies (untrusted); stored read times; the wall clock.
//!
//! Outputs:
//!   Parsed parts, or one of `ParseError`.
//!
//! Limits (src/constants.zig):
//!   character_skills_max, character_queue_max, character_ship_name_size_max,
//!   character_read_fast_gap_s, character_read_slow_gap_s.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const json = @import("../sso/json.zig");
const scopes = @import("../sso/scopes.zig");
const civil = @import("../tz/civil.zig");
const route = @import("route.zig");

pub const skills_max = constants.character_skills_max;
pub const queue_max = constants.character_queue_max;
pub const ship_name_size_max = constants.character_ship_name_size_max;
pub const id_max = route.id_max;
pub const level_max: u8 = 5;

/// Members one object may have, known or not. Reason: ESI's objects here have at most eight.
const members_max: u32 = 32;

comptime {
    assert(skills_max <= std.math.maxInt(u16));
    assert(queue_max <= std.math.maxInt(u16));
    assert(ship_name_size_max <= std.math.maxInt(u16));
}

pub const Part = enum(u8) {
    skills,
    skillqueue,
    location,
    ship,
    wallet,
    /// Attributes: charisma, intelligence, memory, perception and willpower, which set how
    /// fast a skill trains (training plans, roadmap core 88). Read with My characters' tick
    /// and the skills' scope, for the pilot's own pages; never by a sweep. It comes
    /// right after them, before the parts only a sweep or a walk reads.
    attributes,
    /// Fleet participation (roadmap core 93): the fleet the character is in and, when it
    /// is the boss, its members, read once (src/esi/fleet_walk.zig). Read only by the
    /// pilot's own job that a commander's Record starts: the plan ticks it only while an
    /// ask of that character waits (src/esi/character_store.zig), and it keeps no esi_reads
    /// row, so it is always due then.
    fleet,
    /// Last time in game: read once a day by the sweep, never for the pilot's own page.
    online,
    /// Industry jobs: the list as one answer, read for the pilot's own page and by the
    /// industry job alerts' sweep (src/esi/industry_jobs.zig).
    industry_jobs,
    /// A character's own contracts, every page as one read (src/esi/contracts_walk.zig):
    /// read by the contract alerts' sweep alone. Its route's esi_reads row vouches for the
    /// whole read.
    contracts,
    /// The contracts of a character's corporation, with its token, as one read: read by
    /// the corporation contract alerts' sweep alone.
    corp_contracts,
    /// The projects of a character's corporation, with its token, as one read: every page
    /// from the cursor kept, then the details due (src/esi/projects_walk.zig). Read by the
    /// corporation project alerts' sweep alone.
    corp_projects,
    /// Mercenary dens: the operations' list and each one's detail, the dens' list hourly
    /// and the details due, at most `dens_details_max` a round, as one read
    /// (src/esi/dens_walk.zig). Its route is the operations' list, whose esi_reads row
    /// vouches for the whole read.
    dens,
    /// Planets: the list of colonies and each colony's layout, as one read
    /// (src/esi/planets_walk.zig). Its route is the list's, whose esi_reads row vouches for
    /// the whole read.
    planets,
    /// Inventory: every page of the assets and blueprints and the names of ships and
    /// containers, as one read (src/esi/inventory_walk.zig). Its route is the assets', whose
    /// esi_reads row vouches for the whole read.
    inventory,

    pub fn routeOf(part: Part) route.Route {
        return switch (part) {
            .skills => .skills,
            .skillqueue => .skillqueue,
            .location => .location,
            .ship => .ship,
            .wallet => .wallet,
            .online => .online,
            .contracts => .character_contracts,
            .corp_contracts => .corporation_contracts,
            .corp_projects => .corporation_projects,
            .planets => .planets,
            .inventory => .assets,
            .industry_jobs => .industry_jobs,
            .dens => .den_operations,
            .attributes => .attributes,
            .fleet => .fleet,
        };
    }

    /// The feature (src/users/features.zig) whose tick lets the part be read.
    pub fn feature(part: Part) u6 {
        const result: u6 = switch (part) {
            .skills, .skillqueue, .location, .ship, .wallet, .attributes => 1,
            .online => 2,
            .inventory => 3,
            .planets => 4,
            .contracts, .corp_contracts => 5,
            .corp_projects => 6,
            .industry_jobs => 7,
            .dens => 8,
            .fleet => 9,
        };
        assert(result >= 1);
        assert((result == 1) == (@backingInt(part) < 5 or part == .attributes));
        return result;
    }

    /// The scope the token must hold for this part.
    pub fn scope(part: Part) scopes.Mask {
        return switch (part) {
            .skills, .attributes => comptime scopes.bitOf("esi-skills.read_skills.v1").?,
            .skillqueue => comptime scopes.bitOf("esi-skills.read_skillqueue.v1").?,
            .location => comptime scopes.bitOf("esi-location.read_location.v1").?,
            .ship => comptime scopes.bitOf("esi-location.read_ship_type.v1").?,
            .wallet => comptime scopes.bitOf("esi-wallet.read_character_wallet.v1").?,
            .online => comptime scopes.bitOf("esi-location.read_online.v1").?,
            .planets => comptime scopes.bitOf("esi-planets.manage_planets.v1").?,
            .contracts => comptime scopes.bitOf("esi-contracts.read_character_contracts.v1").?,
            .corp_contracts => comptime scopes.bitOf("esi-contracts.read_corporation_contracts.v1").?,
            .corp_projects => comptime scopes.bitOf("esi-corporations.read_projects.v1").?,
            .inventory => comptime scopes.bitOf("esi-assets.read_assets.v1").? | scopes.bitOf("esi-characters.read_blueprints.v1").? |
                scopes.bitOf("esi-universe.read_structures.v1").?,
            .industry_jobs => comptime scopes.bitOf("esi-industry.read_character_jobs.v1").?,
            .dens => comptime scopes.bitOf("esi-structures.read_character.v1").? | scopes.bitOf("esi-activities.read_character.v1").?,
            .fleet => comptime scopes.bitOf("esi-fleets.read_fleet.v1").?,
        };
    }

    /// The fewest seconds between two reads.
    pub fn gap(part: Part) i64 {
        const result: i64 = switch (part) {
            // Never stored, so never held back by it: the ask alone decides.
            .location, .ship, .fleet => constants.character_read_fast_gap_s,
            // ESI keeps the jobs for 5 minutes, as it does skills.
            .skills, .skillqueue, .wallet, .industry_jobs, .attributes => constants.character_read_slow_gap_s,
            .online => constants.character_online_gap_s,
            .inventory => constants.inventory_read_gap_s,
            .planets => constants.planets_read_gap_s,
            // The sweep's round less the judge's wait, so a list is always due when its watch
            // is, however late its last read started within the wait.
            .contracts, .corp_contracts, .corp_projects => constants.contracts_read_gap_s - constants.alerts_judge_wait_s,
            // As those: the operations are read four times an hour.
            .dens => constants.dens_read_gap_s - constants.alerts_judge_wait_s,
        };
        assert(result > 0);
        assert(result >= constants.character_read_fast_gap_s);
        return result;
    }
};

pub const all = std.enums.values(Part);
/// The parts a pilot's own page shows and asks for: My characters'. They come first.
pub const mine = all[0..5];

comptime {
    var bits: scopes.Mask = 0;
    for (all) |part| {
        assert(part.routeOf().info().token);
        // Attributes share the skills' scope: every other part has its own.
        if (part == .attributes) continue;
        assert(bits & part.scope() == 0);
        bits |= part.scope();
    }
    assert(bits & ~scopes.known == 0);
    assert(Part.attributes.scope() == Part.skills.scope());
    // My characters' five come first, then attributes, read with the same tick.
    for (all, 0..) |part, index| assert((part.feature() == 1) == (index <= mine.len));
    assert(@backingInt(Part.attributes) == mine.len);
}

/// What is stored about a part's last read.
pub const Stored = struct {
    /// Unix seconds of the last read, a 304 included; null when never read.
    read_at: ?i64 = null,
    /// The stored Expires, in Unix seconds.
    expires_at: i64 = 0,
    /// ESI refused it with a 401 or 403 since the last grant.
    refused: bool = false,
};

/// Whether the part is read at all: its feature ticked and every scope it needs held.
pub fn wanted(part: Part, ticked: bool, held: scopes.Mask) bool {
    assert(held & ~scopes.known == 0);
    assert(part.scope() & scopes.known == part.scope());
    const result = ticked and (held & part.scope()) == part.scope();
    return result;
}

/// Whether the part may be asked for at `now` (Unix seconds).
pub fn due(part: Part, stored: Stored, now: i64) bool {
    assert(part.gap() > 0);
    if (stored.refused) return false;
    const read_at = stored.read_at orelse return true;
    assert(stored.expires_at != std.math.minInt(i64) or read_at != std.math.minInt(i64));
    return now >= stored.expires_at and now >= read_at +| part.gap();
}

pub const ParseError = error{
    /// Not UTF-8, not JSON of the expected shape, or a value of the wrong type.
    AnswerSyntax,
    /// A required member missing, or a member given twice.
    FieldInvalid,
    /// An object with more than `members_max` members.
    MembersTooMany,
    /// An ID outside its range.
    IdInvalid,
    /// A skill level outside 0 to 5.
    LevelInvalid,
    /// Skill points or a queue position outside their range.
    NumberInvalid,
    /// A date that isn't YYYY-MM-DDTHH:MM:SS with an optional fraction and a Z.
    DateInvalid,
    /// More skills or queue entries than the limit.
    TooMany,
    /// A skill or a queue position given twice.
    Repeated,
    /// A ship name longer than `ship_name_size_max`.
    NameTooLong,
    /// A wallet that isn't a plain decimal number within range.
    WalletInvalid,
};

pub const Skill = struct {
    skill_id: u32,
    trained_level: u8,
    active_level: u8,
    points: i64,
};

pub const Skills = struct {
    total_sp: i64,
    unallocated_sp: i64,
    count: u32,
};

pub const QueueEntry = struct {
    position: u16,
    skill_id: u32,
    level: u8,
    /// Unix seconds; null in a paused queue.
    start: ?i64,
    finish: ?i64,
};

pub const Location = struct {
    system_id: u32,
    /// 0 when not docked in a station.
    station_id: u32 = 0,
    /// 0 when not docked in a structure.
    structure_id: u64 = 0,
};

pub const Ship = struct {
    type_id: u32,
    name_len: u16,
    name: [ship_name_size_max]u8,

    pub fn nameSlice(ship: *const Ship) []const u8 {
        assert(ship.name_len <= ship.name.len);
        assert(ship.type_id >= 1);
        return ship.name[0..ship.name_len];
    }
};

fn begin(body: []const u8) ParseError!json.Reader {
    if (body.len >= std.math.maxInt(u32) or !std.unicode.utf8ValidateSlice(body)) return error.AnswerSyntax;
    const reader: json.Reader = .init(body);
    assert(reader.at == 0);
    assert(reader.text.len == body.len);
    return reader;
}

/// Takes the next member's name; null at the object's end. `name` is the field when it is
/// one of `Field`'s, else the member's value is skipped and `.unknown` comes back.
fn nextMember(comptime Field: type, reader: *json.Reader, members: u32) ParseError!?Field {
    assert(members <= members_max);
    assert(reader.at > 0);
    var name: [32]u8 = undefined;
    const len = (reader.member(members == 0, &name) catch return error.AnswerSyntax) orelse return null;
    if (members == members_max) return error.MembersTooMany;
    const field: ?Field = if (len <= name.len) std.meta.stringToEnum(Field, name[0..len]) else null;
    if (field) |known| if (known != .unknown) return known;
    reader.skip() catch return error.AnswerSyntax;
    return .unknown;
}

/// Marks `bit` seen in `seen`; a member given twice is refused.
fn mark(seen: *u32, bit: u5) ParseError!void {
    assert(seen.* < @as(u32, 1) << 8);
    const flag = @as(u32, 1) << bit;
    if (seen.* & flag != 0) return error.FieldInvalid;
    seen.* |= flag;
}

fn readInt(reader: *json.Reader, min: i64, max: i64, invalid: ParseError) ParseError!i64 {
    assert(min <= max);
    const start = reader.at;
    const value = reader.integer() catch return error.AnswerSyntax;
    assert(reader.at > start);
    if (value < min or value > max) return invalid;
    return value;
}

fn readId(reader: *json.Reader) ParseError!u32 {
    const value = try readInt(reader, 1, id_max, error.IdInvalid);
    assert(value >= 1);
    return @intCast(value);
}

fn readLevel(reader: *json.Reader) ParseError!u8 {
    const value = try readInt(reader, 0, level_max, error.LevelInvalid);
    assert(value <= level_max);
    return @intCast(value);
}

/// The fields this parser requires, for tools/esi_spec_check.zig: a dot goes into an
/// object's field, and an array is looked into for its elements.
pub const skills_spec_fields = [_][]const u8{ "skills", "total_sp", "skills.skill_id", "skills.trained_skill_level", "skills.active_skill_level", "skills.skillpoints_in_skill" };

/// Reads `{"skills": [...], "total_sp": n, "unallocated_sp": n}` into `out`; the skills
/// come in the answer's order, each skill once.
pub fn parseSkills(body: []const u8, out: *[skills_max]Skill) ParseError!Skills {
    var reader = try begin(body);
    reader.objectBegin() catch return error.AnswerSyntax;
    const Field = enum { skills, total_sp, unallocated_sp, unknown };
    var result: Skills = .{ .total_sp = 0, .unallocated_sp = 0, .count = 0 };
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(Field, &reader, members)) |field| : (members += 1) {
        switch (field) {
            .skills => {
                try mark(&seen, 0);
                result.count = try parseSkillList(&reader, out);
            },
            .total_sp => {
                try mark(&seen, 1);
                result.total_sp = try readInt(&reader, 0, std.math.maxInt(i63), error.NumberInvalid);
            },
            .unallocated_sp => {
                try mark(&seen, 2);
                result.unallocated_sp = try readInt(&reader, 0, std.math.maxInt(i63), error.NumberInvalid);
            },
            .unknown => {},
        }
    }
    reader.end() catch return error.AnswerSyntax;
    if (seen & 0b11 != 0b11) return error.FieldInvalid;
    assert(result.count <= skills_max);
    return result;
}

fn parseSkillList(reader: *json.Reader, out: *[skills_max]Skill) ParseError!u32 {
    reader.arrayBegin() catch return error.AnswerSyntax;
    var count: u32 = 0;
    while (count <= skills_max) : (count += 1) {
        const more = reader.element(count == 0) catch return error.AnswerSyntax;
        if (!more) break;
        if (count == skills_max) return error.TooMany;
        const skill = try parseSkill(reader);
        for (out[0..count]) |*before| if (before.skill_id == skill.skill_id) return error.Repeated;
        out[count] = skill;
    } else unreachable;
    assert(count <= skills_max);
    return count;
}

fn parseSkill(reader: *json.Reader) ParseError!Skill {
    reader.objectBegin() catch return error.AnswerSyntax;
    const Field = enum { skill_id, trained_skill_level, active_skill_level, skillpoints_in_skill, unknown };
    var skill: Skill = .{ .skill_id = 0, .trained_level = 0, .active_level = 0, .points = 0 };
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(Field, reader, members)) |field| : (members += 1) {
        switch (field) {
            .skill_id => {
                try mark(&seen, 0);
                skill.skill_id = try readId(reader);
            },
            .trained_skill_level => {
                try mark(&seen, 1);
                skill.trained_level = try readLevel(reader);
            },
            .active_skill_level => {
                try mark(&seen, 2);
                skill.active_level = try readLevel(reader);
            },
            .skillpoints_in_skill => {
                try mark(&seen, 3);
                skill.points = try readInt(reader, 0, std.math.maxInt(i32), error.NumberInvalid);
            },
            .unknown => {},
        }
    }
    if (seen != 0b1111) return error.FieldInvalid;
    assert(skill.skill_id >= 1);
    return skill;
}

/// The fields this parser requires, for tools/esi_spec_check.zig: a dot goes into an
/// object's field, and an array is looked into for its elements.
pub const queue_spec_fields = [_][]const u8{ "queue_position", "skill_id", "finished_level" };

/// Reads the skill queue, an array of entries, into `out`; each position once.
pub fn parseQueue(body: []const u8, out: *[queue_max]QueueEntry) ParseError!u32 {
    var reader = try begin(body);
    reader.arrayBegin() catch return error.AnswerSyntax;
    var count: u32 = 0;
    while (count <= queue_max) : (count += 1) {
        const more = reader.element(count == 0) catch return error.AnswerSyntax;
        if (!more) break;
        if (count == queue_max) return error.TooMany;
        const entry = try parseQueueEntry(&reader);
        for (out[0..count]) |*before| if (before.position == entry.position) return error.Repeated;
        out[count] = entry;
    } else unreachable;
    reader.end() catch return error.AnswerSyntax;
    assert(count <= queue_max);
    return count;
}

fn parseQueueEntry(reader: *json.Reader) ParseError!QueueEntry {
    reader.objectBegin() catch return error.AnswerSyntax;
    const Field = enum { queue_position, skill_id, finished_level, start_date, finish_date, unknown };
    var entry: QueueEntry = .{ .position = 0, .skill_id = 0, .level = 0, .start = null, .finish = null };
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(Field, reader, members)) |field| : (members += 1) {
        switch (field) {
            .queue_position => {
                try mark(&seen, 0);
                entry.position = @intCast(try readInt(reader, 0, queue_max - 1, error.NumberInvalid));
            },
            .skill_id => {
                try mark(&seen, 1);
                entry.skill_id = try readId(reader);
            },
            .finished_level => {
                try mark(&seen, 2);
                entry.level = try readLevel(reader);
            },
            .start_date => {
                try mark(&seen, 3);
                entry.start = try readDate(reader);
            },
            .finish_date => {
                try mark(&seen, 4);
                entry.finish = try readDate(reader);
            },
            .unknown => {},
        }
    }
    if (seen & 0b111 != 0b111) return error.FieldInvalid;
    assert(entry.skill_id >= 1 and entry.position < queue_max);
    return entry;
}

fn readDate(reader: *json.Reader) ParseError!i64 {
    if (!reader.atString()) return error.AnswerSyntax;
    var text: [32]u8 = undefined;
    const len = reader.string(&text) catch return error.AnswerSyntax;
    if (len > text.len) return error.DateInvalid;
    const result = try parseDate(text[0..len]);
    assert(result >= civil.time_min and result <= civil.time_max);
    return result;
}

/// Reads "YYYY-MM-DDTHH:MM:SSZ", with an optional fraction of seconds before the Z, as Unix
/// seconds; the fraction is cut.
pub fn parseDate(text: []const u8) ParseError!i64 {
    if (text.len < 20 or text.len > 30 or text[text.len - 1] != 'Z') return error.DateInvalid;
    const shape = "dddd-dd-ddTdd:dd:dd";
    for (shape, text[0..shape.len]) |want, byte| {
        const ok = if (want == 'd') std.ascii.isDigit(byte) else byte == want;
        if (!ok) return error.DateInvalid;
    }
    const rest = text[shape.len .. text.len - 1];
    if (rest.len > 0) {
        if (rest[0] != '.' or rest.len == 1) return error.DateInvalid;
        for (rest[1..]) |byte| if (!std.ascii.isDigit(byte)) return error.DateInvalid;
    }
    const year = digits(text[0..4]);
    const month = digits(text[5..7]);
    const day = digits(text[8..10]);
    const hour = digits(text[11..13]);
    const minute = digits(text[14..16]);
    const second = digits(text[17..19]);
    // Nothing in a skill queue is from before 1970: an earlier year is refused.
    if (year < 1970 or year > civil.year_max or month < 1 or month > 12) return error.DateInvalid;
    if (day < 1 or day > civil.monthLength(@intCast(year), @intCast(month))) return error.DateInvalid;
    if (hour > 23 or minute > 59 or second > 59) return error.DateInvalid;
    const days = civil.daysFromCivil(.{ .year = @intCast(year), .month = @intCast(month), .day = @intCast(day) });
    const result = days * civil.seconds_per_day + hour * 3600 + minute * 60 + second;
    assert(result >= 0 and result <= civil.time_max);
    return result;
}

fn digits(text: []const u8) i64 {
    assert(text.len >= 1 and text.len <= 4);
    var value: i64 = 0;
    for (text) |byte| {
        assert(std.ascii.isDigit(byte));
        value = value * 10 + (byte - '0');
    }
    return value;
}

/// The fields this parser requires, for tools/esi_spec_check.zig: a dot goes into an
/// object's field, and an array is looked into for its elements.
pub const location_spec_fields = [_][]const u8{"solar_system_id"};

/// Reads `{"solar_system_id": n, "station_id": n, "structure_id": n}`; the last two may be
/// missing.
pub fn parseLocation(body: []const u8) ParseError!Location {
    var reader = try begin(body);
    reader.objectBegin() catch return error.AnswerSyntax;
    const Field = enum { solar_system_id, station_id, structure_id, unknown };
    var location: Location = .{ .system_id = 0 };
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(Field, &reader, members)) |field| : (members += 1) {
        switch (field) {
            .solar_system_id => {
                try mark(&seen, 0);
                location.system_id = try readId(&reader);
            },
            .station_id => {
                try mark(&seen, 1);
                location.station_id = try readId(&reader);
            },
            .structure_id => {
                try mark(&seen, 2);
                location.structure_id = @intCast(try readInt(&reader, 1, std.math.maxInt(i64), error.IdInvalid));
            },
            .unknown => {},
        }
    }
    reader.end() catch return error.AnswerSyntax;
    if ((seen & 1) == 0) return error.FieldInvalid;
    assert(location.system_id >= 1);
    return location;
}

/// The fields this parser requires, for tools/esi_spec_check.zig: a dot goes into an
/// object's field, and an array is looked into for its elements.
pub const ship_spec_fields = [_][]const u8{ "ship_type_id", "ship_name" };

/// Reads `{"ship_type_id": n, "ship_name": "...", "ship_item_id": n}` into `out`; the item
/// ID isn't kept.
pub fn parseShip(body: []const u8, out: *Ship) ParseError!void {
    var reader = try begin(body);
    reader.objectBegin() catch return error.AnswerSyntax;
    const Field = enum { ship_type_id, ship_name, unknown };
    out.type_id = 0;
    out.name_len = 0;
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(Field, &reader, members)) |field| : (members += 1) {
        switch (field) {
            .ship_type_id => {
                try mark(&seen, 0);
                out.type_id = try readId(&reader);
            },
            .ship_name => {
                try mark(&seen, 1);
                if (!reader.atString()) return error.AnswerSyntax;
                const len = reader.string(&out.name) catch return error.AnswerSyntax;
                if (len > out.name.len) return error.NameTooLong;
                out.name_len = @intCast(len);
            },
            .unknown => {},
        }
    }
    reader.end() catch return error.AnswerSyntax;
    if (seen != 0b11) return error.FieldInvalid;
    assert(out.type_id >= 1 and out.name_len <= out.name.len);
}

/// What `/characters/{id}/online` says. Either time may be missing.
pub const Online = struct {
    online: bool,
    last_login: ?i64 = null,
    last_logout: ?i64 = null,

    /// The one time kept: `now` when online, else the later of the last login and logout;
    /// null when neither is known. A time ahead of `now` is cut to it.
    pub fn seenAt(online: Online, now: i64) ?i64 {
        assert(now >= 0);
        assert(online.last_login == null or online.last_login.? >= 0);
        if (online.online) return now;
        const login = online.last_login orelse -1;
        const logout = online.last_logout orelse -1;
        const later = @max(login, logout);
        if (later < 0) return null;
        return @min(later, now);
    }
};

/// The fields this parser requires, for tools/esi_spec_check.zig: a dot goes into an
/// object's field, and an array is looked into for its elements.
pub const online_spec_fields = [_][]const u8{"online"};

/// Reads `{"online": b, "last_login": "...", "last_logout": "...", "logins": n}`; only
/// `online` is required.
pub fn parseOnline(body: []const u8) ParseError!Online {
    var reader = try begin(body);
    reader.objectBegin() catch return error.AnswerSyntax;
    const Field = enum { online, last_login, last_logout, unknown };
    var result: Online = .{ .online = false };
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(Field, &reader, members)) |field| : (members += 1) {
        switch (field) {
            .online => {
                try mark(&seen, 0);
                result.online = reader.boolean() catch return error.AnswerSyntax;
            },
            .last_login => {
                try mark(&seen, 1);
                result.last_login = try readDate(&reader);
            },
            .last_logout => {
                try mark(&seen, 2);
                result.last_logout = try readDate(&reader);
            },
            .unknown => {},
        }
    }
    reader.end() catch return error.AnswerSyntax;
    if ((seen & 1) == 0) return error.FieldInvalid;
    assert(result.last_login == null or result.last_login.? >= 0);
    return result;
}

/// Digits the wallet's whole part may have. Reason: far above any wallet, and any value
/// that long fits an i64 in hundredths.
const wallet_digits_max: u32 = 15;

comptime {
    assert(std.math.pow(i64, 10, wallet_digits_max + 2) < std.math.maxInt(i64));
}

/// What `/characters/{id}/attributes` says, as the app keeps it.
pub const Attributes = struct {
    charisma: u8 = 0,
    intelligence: u8 = 0,
    memory: u8 = 0,
    perception: u8 = 0,
    willpower: u8 = 0,
};

/// The highest attribute kept. Reason: a character's are some 17 to 32 with implants; one
/// past this is refused, so the store's columns and a plan's arithmetic stay small.
pub const attribute_max: u8 = 100;

pub const attributes_spec_fields = [_][]const u8{ "charisma", "intelligence", "memory", "perception", "willpower" };

/// Reads the five attributes, each a whole number from 1 to `attribute_max`; the remaps
/// and other members are skipped.
pub fn parseAttributes(body: []const u8) ParseError!Attributes {
    var reader = try begin(body);
    reader.objectBegin() catch return error.AnswerSyntax;
    const Field = enum { charisma, intelligence, memory, perception, willpower, unknown };
    var out: Attributes = .{};
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(Field, &reader, members)) |field| : (members += 1) {
        if (field == .unknown) continue;
        try mark(&seen, @intCast(@backingInt(field)));
        const value = reader.integer() catch return error.AnswerSyntax;
        if (value < 1 or value > attribute_max) return error.NumberInvalid;
        const kept: u8 = @intCast(value);
        switch (field) {
            .charisma => out.charisma = kept,
            .intelligence => out.intelligence = kept,
            .memory => out.memory = kept,
            .perception => out.perception = kept,
            .willpower => out.willpower = kept,
            .unknown => unreachable, // Skipped above.
        }
    }
    reader.end() catch return error.AnswerSyntax;
    if (seen != 0b11111) return error.FieldInvalid;
    assert(out.charisma >= 1 and out.willpower >= 1);
    assert(out.memory <= attribute_max and out.perception <= attribute_max);
    return out;
}

/// The wallet is a bare number: no field.
pub const wallet_spec_fields = [_][]const u8{};

/// Reads the wallet, a bare JSON number, as hundredths of ISK, from its digits. Decimals
/// past the second are cut toward zero; an exponent, a leading zero or a sign other than
/// a leading minus is refused.
pub fn parseWallet(body: []const u8) ParseError!i64 {
    const text = std.mem.trim(u8, body, " \t\r\n");
    if (text.len == 0 or text.len > 64) return error.WalletInvalid;
    const negative = text[0] == '-';
    var at: u32 = @intFromBool(negative);
    const whole_start = at;
    var cents: i64 = 0;
    while (at < text.len and std.ascii.isDigit(text[at])) : (at += 1) {
        if (at - whole_start == wallet_digits_max) return error.WalletInvalid;
        cents = cents * 10 + (text[at] - '0');
    }
    const whole_len = at - whole_start;
    if (whole_len == 0 or (whole_len > 1 and text[whole_start] == '0')) return error.WalletInvalid;
    cents *= 100;
    if (at < text.len and text[at] == '.') {
        at += 1;
        const fraction_start = at;
        while (at < text.len and std.ascii.isDigit(text[at])) : (at += 1) {
            const place = at - fraction_start;
            if (place == 0) cents += 10 * @as(i64, text[at] - '0');
            if (place == 1) cents += text[at] - '0';
        }
        if (at == fraction_start) return error.WalletInvalid;
    }
    if (at != text.len) return error.WalletInvalid;
    assert(cents >= 0 and cents < std.math.pow(i64, 10, wallet_digits_max + 2));
    return if (negative) -cents else cents;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "character parts: attributes are read whole, and each bad one refused" {
    const read = try parseAttributes("{\"accrued_remap_cooldown_date\":\"2026-01-01T00:00:00Z\",\"bonus_remaps\":2,\"charisma\":17,\"intelligence\":27," ++
        "\"memory\":21,\"perception\":20,\"willpower\":100}");
    try testing.expectEqual(Attributes{ .charisma = 17, .intelligence = 27, .memory = 21, .perception = 20, .willpower = 100 }, read);
    try testing.expectError(error.FieldInvalid, parseAttributes("{\"charisma\":17,\"intelligence\":27,\"memory\":21,\"perception\":20}"));
    try testing.expectError(error.FieldInvalid, parseAttributes("{\"charisma\":17,\"charisma\":17,\"intelligence\":27,\"memory\":21,\"perception\":20,\"willpower\":1}"));
    try testing.expectError(error.NumberInvalid, parseAttributes("{\"charisma\":0,\"intelligence\":27,\"memory\":21,\"perception\":20,\"willpower\":1}"));
    try testing.expectError(error.NumberInvalid, parseAttributes("{\"charisma\":101,\"intelligence\":27,\"memory\":21,\"perception\":20,\"willpower\":1}"));
    try testing.expectError(error.AnswerSyntax, parseAttributes("{\"charisma\":\"17\",\"intelligence\":27,\"memory\":21,\"perception\":20,\"willpower\":1}"));
    try testing.expectError(error.AnswerSyntax, parseAttributes("[]"));
}

test "character parts: each part's route, scope and gap" {
    try testing.expectEqual(route.Route.skillqueue, Part.skillqueue.routeOf());
    try testing.expectEqual(scopes.bitOf("esi-location.read_ship_type.v1").?, Part.ship.scope());
    try testing.expectEqual(@as(i64, 60), Part.location.gap());
    try testing.expectEqual(@as(i64, 300), Part.wallet.gap());
    try testing.expect(wanted(.wallet, true, scopes.known));
    try testing.expect(!wanted(.wallet, false, scopes.known));
    try testing.expect(!wanted(.wallet, true, scopes.known & ~Part.wallet.scope()));
    // Inventory needs all three of its scopes: a token from before structures' names
    // were read, with only the first two, reads nothing.
    try testing.expect(wanted(.inventory, true, Part.inventory.scope()));
    try testing.expect(!wanted(.inventory, true, scopes.bitOf("esi-assets.read_assets.v1").? | scopes.bitOf("esi-characters.read_blueprints.v1").?));
    try testing.expect(!wanted(.inventory, true, scopes.bitOf("esi-assets.read_assets.v1").?));
    try testing.expect(!wanted(.inventory, true, scopes.bitOf("esi-characters.read_blueprints.v1").?));
    try testing.expectEqual(route.Route.assets, Part.inventory.routeOf());
    try testing.expectEqual(@as(i64, 3_600), Part.inventory.gap());
    try testing.expectEqual(route.Route.planets, Part.planets.routeOf());
    try testing.expectEqual(@as(u6, 4), Part.planets.feature());
    try testing.expect(wanted(.planets, true, Part.planets.scope()) and !wanted(.planets, false, Part.planets.scope()));
}

test "character parts: due once Expires and the gap have passed, never when refused" {
    const now: i64 = 1_800_000_000;
    try testing.expect(due(.skills, .{}, now));
    try testing.expect(!due(.skills, .{ .refused = true }, now));
    try testing.expect(!due(.skills, .{ .read_at = now - 10, .expires_at = now - 1, .refused = true }, now));
    // Expired, but inside the gap.
    try testing.expect(!due(.skills, .{ .read_at = now - 299, .expires_at = now - 1 }, now));
    try testing.expect(due(.skills, .{ .read_at = now - 300, .expires_at = now }, now));
    // Past the gap, but not expired.
    try testing.expect(!due(.location, .{ .read_at = now - 600, .expires_at = now + 1 }, now));
    try testing.expect(due(.location, .{ .read_at = now - 60, .expires_at = now - 30 }, now));
    try testing.expect(!due(.location, .{ .read_at = now - 59, .expires_at = now - 30 }, now));
}

test "character parts: skills read with levels and points, and every refusal named" {
    var out: [skills_max]Skill = undefined;
    const skills = try parseSkills(
        \\{"skills":[{"active_skill_level":4,"skill_id":3300,"skillpoints_in_skill":45255,"trained_skill_level":5},
        \\{"skill_id":3301,"trained_skill_level":0,"active_skill_level":0,"skillpoints_in_skill":0,"extra":[1]}],
        \\"total_sp":45255,"unallocated_sp":12}
    , &out);
    try testing.expectEqual(@as(u32, 2), skills.count);
    try testing.expectEqual(@as(i64, 45255), skills.total_sp);
    try testing.expectEqual(@as(i64, 12), skills.unallocated_sp);
    try testing.expectEqual(Skill{ .skill_id = 3300, .trained_level = 5, .active_level = 4, .points = 45255 }, out[0]);
    try testing.expectEqual(@as(u32, 3301), out[1].skill_id);
    const none = try parseSkills("{\"skills\":[],\"total_sp\":0}", &out);
    try testing.expectEqual(@as(u32, 0), none.count);
    const one = "{\"skill_id\":1,\"trained_skill_level\":1,\"active_skill_level\":1,\"skillpoints_in_skill\":1}";
    try testing.expectError(error.FieldInvalid, parseSkills("{\"skills\":[]}", &out));
    try testing.expectError(error.FieldInvalid, parseSkills("{\"skills\":[],\"total_sp\":1,\"total_sp\":1}", &out));
    try testing.expectError(error.Repeated, parseSkills("{\"total_sp\":1,\"skills\":[" ++ one ++ "," ++ one ++ "]}", &out));
    try testing.expectError(error.LevelInvalid, parseSkills("{\"total_sp\":1,\"skills\":[{\"skill_id\":1,\"trained_skill_level\":6}]}", &out));
    try testing.expectError(error.IdInvalid, parseSkills("{\"total_sp\":1,\"skills\":[{\"skill_id\":0}]}", &out));
    try testing.expectError(error.NumberInvalid, parseSkills("{\"skills\":[],\"total_sp\":-1}", &out));
    try testing.expectError(error.FieldInvalid, parseSkills("{\"total_sp\":1,\"skills\":[{\"skill_id\":1}]}", &out));
    try testing.expectError(error.AnswerSyntax, parseSkills("{\"skills\":[],\"total_sp\":1.5}", &out));
    try testing.expectError(error.AnswerSyntax, parseSkills("[]", &out));
    try testing.expectError(error.AnswerSyntax, parseSkills("{\"skills\":[],\"total_sp\":1} x", &out));
    try testing.expectError(error.AnswerSyntax, parseSkills("\xff", &out));
    // A member named like the catch-all is skipped as unknown.
    try testing.expectEqual(@as(u32, 0), (try parseSkills("{\"unknown\":[1],\"skills\":[],\"total_sp\":3}", &out)).count);
}

test "character parts: the skills limit is exact" {
    const static = struct {
        var body: [skills_max * 120 + 64]u8 = undefined;
        var out: [skills_max]Skill = undefined;
    };
    inline for (.{ skills_max, skills_max + 1 }) |count| {
        var writer: std.Io.Writer = .fixed(&static.body);
        try writer.writeAll("{\"total_sp\":1,\"skills\":[");
        for (0..count) |index| {
            if (index > 0) try writer.writeByte(',');
            try writer.print("{{\"skill_id\":{d},\"trained_skill_level\":1,\"active_skill_level\":1,\"skillpoints_in_skill\":250}}", .{index + 1});
        }
        try writer.writeAll("]}");
        if (count == skills_max) {
            try testing.expectEqual(skills_max, (try parseSkills(writer.buffered(), &static.out)).count);
        } else {
            try testing.expectError(error.TooMany, parseSkills(writer.buffered(), &static.out));
        }
    }
}

test "character parts: a queue with dates, a paused one, and its refusals" {
    var out: [queue_max]QueueEntry = undefined;
    const count = try parseQueue(
        \\[{"finish_date":"2026-12-24T10:00:00Z","finished_level":3,"queue_position":0,"skill_id":3300,
        \\"start_date":"2026-12-24T03:57:00.123Z","level_end_sp":1},{"queue_position":1,"skill_id":3301,"finished_level":0}]
    , &out);
    try testing.expectEqual(@as(u32, 2), count);
    try testing.expectEqual(@as(?i64, 1_798_084_620), out[0].start);
    try testing.expectEqual(@as(?i64, 1_798_106_400), out[0].finish);
    try testing.expectEqual(@as(u8, 3), out[0].level);
    try testing.expectEqual(@as(?i64, null), out[1].start);
    try testing.expectEqual(@as(?i64, null), out[1].finish);
    try testing.expectEqual(@as(u32, 0), try parseQueue(" [ ] ", &out));
    const entry = "{\"queue_position\":0,\"skill_id\":1,\"finished_level\":1}";
    try testing.expectError(error.Repeated, parseQueue("[" ++ entry ++ "," ++ entry ++ "]", &out));
    try testing.expectError(error.NumberInvalid, parseQueue("[{\"queue_position\":256}]", &out));
    try testing.expectError(error.LevelInvalid, parseQueue("[{\"finished_level\":6}]", &out));
    try testing.expectError(error.FieldInvalid, parseQueue("[{\"queue_position\":0,\"skill_id\":1}]", &out));
    try testing.expectError(error.DateInvalid, parseQueue("[{\"start_date\":\"2026-12-24 10:00:00Z\"}]", &out));
    try testing.expectError(error.AnswerSyntax, parseQueue("[{\"start_date\":null}]", &out));
    try testing.expectError(error.AnswerSyntax, parseQueue("{}", &out));
}

test "character parts: dates are exact, and only one shape reads" {
    try testing.expectEqual(@as(i64, 0), try parseDate("1970-01-01T00:00:00Z"));
    try testing.expectEqual(@as(i64, 951_782_400), try parseDate("2000-02-29T00:00:00Z"));
    try testing.expectEqual(@as(i64, 951_782_400), try parseDate("2000-02-29T00:00:00.999999Z"));
    const bad = [_][]const u8{
        "",                        "2026-12-24T10:00:00",             "2026-12-24T10:00:00+00:00",
        "2026-13-01T00:00:00Z",    "2026-02-29T00:00:00Z",            "2026-12-24T24:00:00Z",
        "2026-12-24T10:60:00Z",    "2026-12-24T10:00:60Z",            "2026-12-24T10:00:00.Z",
        "2026-12-24T10:00:00.1xZ", "1969-12-31T23:59:59Z",            "2201-01-01T00:00:00Z",
        "2026-12-00T00:00:00Z",    "2026-12-24T10:00:00.1234567890Z",
    };
    for (bad) |text| try testing.expectError(error.DateInvalid, parseDate(text));
}

test "character parts: location in space, in a station and in a structure" {
    try testing.expectEqual(Location{ .system_id = 30000142 }, try parseLocation("{\"solar_system_id\":30000142}"));
    try testing.expectEqual(Location{ .system_id = 30000142, .station_id = 60003760 }, try parseLocation("{\"solar_system_id\":30000142,\"station_id\":60003760}"));
    try testing.expectEqual(Location{ .system_id = 1, .structure_id = 1035466617946 }, try parseLocation("{\"structure_id\":1035466617946,\"solar_system_id\":1}"));
    try testing.expectError(error.FieldInvalid, parseLocation("{\"station_id\":1}"));
    try testing.expectError(error.FieldInvalid, parseLocation("{\"solar_system_id\":1,\"solar_system_id\":1}"));
    try testing.expectError(error.IdInvalid, parseLocation("{\"solar_system_id\":2147483648}"));
    try testing.expectError(error.IdInvalid, parseLocation("{\"solar_system_id\":1,\"structure_id\":0}"));
}

test "character parts: ship name unescaped, and a long one refused" {
    var ship: Ship = undefined;
    try parseShip("{\"ship_item_id\":1000000016991,\"ship_name\":\"Mo\\u00efra \\\"<b>\\\"\",\"ship_type_id\":670}", &ship);
    try testing.expectEqual(@as(u32, 670), ship.type_id);
    try testing.expectEqualStrings("Mo\u{ef}ra \"<b>\"", ship.nameSlice());
    try parseShip("{\"ship_name\":\"\",\"ship_type_id\":1}", &ship);
    try testing.expectEqual(@as(u16, 0), ship.name_len);
    const long = "{\"ship_type_id\":1,\"ship_name\":\"" ++ &@as([ship_name_size_max + 1]u8, @splat('a')) ++ "\"}";
    try testing.expectError(error.NameTooLong, parseShip(long, &ship));
    const longest = "{\"ship_type_id\":1,\"ship_name\":\"" ++ &@as([ship_name_size_max]u8, @splat('a')) ++ "\"}";
    try parseShip(longest, &ship);
    try testing.expectEqual(@as(u16, ship_name_size_max), ship.name_len);
    try testing.expectError(error.FieldInvalid, parseShip("{\"ship_type_id\":1}", &ship));
    try testing.expectError(error.AnswerSyntax, parseShip("{\"ship_type_id\":1,\"ship_name\":5}", &ship));
}

test "character parts: the wallet reads in hundredths from its digits" {
    try testing.expectEqual(@as(i64, 12345678), try parseWallet("123456.78"));
    try testing.expectEqual(@as(i64, 12345670), try parseWallet("123456.7"));
    try testing.expectEqual(@as(i64, 12345679), try parseWallet(" 123456.799999 \n"));
    try testing.expectEqual(@as(i64, 0), try parseWallet("0"));
    try testing.expectEqual(@as(i64, 5), try parseWallet("0.05"));
    try testing.expectEqual(@as(i64, -150), try parseWallet("-1.5"));
    try testing.expectEqual(@as(i64, 99999999999999999), try parseWallet("999999999999999.99"));
    const bad = [_][]const u8{ "", "-", "1e5", "1.5E2", "01", "+1", "1.", ".5", "1.5.5", "\"1\"", "1 2", "1000000000000000", "null", "--1" };
    for (bad) |text| try testing.expectError(error.WalletInvalid, parseWallet(text));
}

test "character parts: last time in game reads its three members and keeps the later time" {
    const both = try parseOnline("{\"online\":false,\"last_login\":\"2026-12-20T10:00:00Z\",\"last_logout\":\"2026-12-20T12:30:00Z\",\"logins\":9}");
    try testing.expect(!both.online);
    try testing.expectEqual(@as(?i64, 1_797_769_800), both.seenAt(1_797_940_800));
    const on = try parseOnline(" { \"online\" : true } ");
    try testing.expectEqual(@as(?i64, 5), on.seenAt(5));
    try testing.expectEqual(@as(?i64, null), (try parseOnline("{\"online\":false}")).seenAt(5));
    // A login after the logout counts, and a time ahead of the clock is cut to it.
    const later: Online = .{ .online = false, .last_login = 90, .last_logout = 40 };
    try testing.expectEqual(@as(?i64, 90), later.seenAt(100));
    try testing.expectEqual(@as(?i64, 60), later.seenAt(60));
    try testing.expectError(error.FieldInvalid, parseOnline("{\"last_login\":\"2026-12-20T10:00:00Z\"}"));
    try testing.expectError(error.FieldInvalid, parseOnline("{\"online\":true,\"online\":false}"));
    try testing.expectError(error.AnswerSyntax, parseOnline("{\"online\":1}"));
    try testing.expectError(error.AnswerSyntax, parseOnline("{\"online\":truex}"));
    try testing.expectError(error.DateInvalid, parseOnline("{\"online\":false,\"last_logout\":\"yesterday\"}"));
}
