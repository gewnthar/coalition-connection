//! What the Build page reads of one person (roadmap core 84): one Postgres job, nothing
//! stored.
//!
//! Job:
//!   `Who` reads the person's characters by name, whether their inventory read is shown,
//!   and whether the person ticked Inventory and My characters. Then, each only when the
//!   page needs it: `Best`, the person's own best blueprint of the thing (highest
//!   efficiency, then an original over a copy, then the most runs) among their characters'
//!   shown inventory reads; `Held`, how many of each material those reads hold, leaving
//!   out what is fitted to a ship; `Skills`, each character's active level of each skill
//!   the recipe names; and `System`, the solar system named, in any case, with its
//!   security and its cost indexes. For the whole chain (roadmap core 85): `Owned`, the
//!   person's best efficiency of each blueprint or formula the chain may use, and `Stock`,
//!   how many of each item the chain may name they hold, again leaving out what is fitted;
//!   `Stock` only when they ticked Inventory. Every statement filters on the session's
//!   user, a parameter: another person's characters read as no rows at all.
//!
//!   Rows read back are untrusted: each value is checked against what the tables allow,
//!   with a named error; a row past a limit fails the job.
//!
//! Inputs:
//!   The session's user, the recipe (copied from the book when the job starts) and the
//!   system's name.
//!
//! Limits (src/constants.zig):
//!   characters_per_user_max, sde_activity_materials_max, sde_activity_skills_max.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const users = @import("../users/root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const features = @import("../users/features.zig");
const book_type = @import("book.zig");
const planner = @import("planner.zig");

pub const who_max = users.characters_per_user_max;
pub const inputs_max = book_type.recipe_inputs_max;
pub const skills_max = book_type.recipe_skills_max;
pub const system_name_size_max: u32 = 64;
/// Most items, and most blueprints, one chain may name.
pub const chain_max = planner.parts_max;
const id_max = book_type.id_max;
const inventory_feature = 3;
const mine_feature = 1;

comptime {
    assert(who_max <= std.math.maxInt(u16));
    assert(system_name_size_max <= std.math.maxInt(u8));
    assert(chain_max >= inputs_max and chain_max <= std.math.maxInt(u16));
}

pub const Error = users.Error || query.Error || error{
    RowsTooMany,
    ValueInvalid,
    TextInvalid,
    QueryRefused,
};

/// Flags of an item fitted to a ship: a slot of any kind, numbered.
const fitted = "'^(Hi|Med|Lo|Rig|SubSystem|Service)Slot[0-9]$'";

/// Person $1's characters by name: ID, name, inventory shown, and the person's two ticks.
pub const Who = query.Statement(
    std.fmt.comptimePrint("SELECT c.character_id, c.name, i.shown_at IS NOT NULL, " ++
        "EXISTS (SELECT 1 FROM user_features f WHERE f.user_id = c.user_id AND f.feature = {[inventory]d}), " ++
        "EXISTS (SELECT 1 FROM user_features f WHERE f.user_id = c.user_id AND f.feature = {[mine]d}) " ++
        "FROM characters c LEFT JOIN character_inventory i ON i.character_id = c.character_id " ++
        "WHERE c.user_id = $1 ORDER BY c.name COLLATE \"C\", c.character_id LIMIT {[limit]d}", .{
        .inventory = inventory_feature,
        .mine = mine_feature,
        .limit = who_max + 1,
    }),
    &.{.int8},
    &.{ .int8, .text, .bool, .bool, .bool },
);

/// Person $1's best blueprint of type $2 in their shown reads: character, runs (-1 an
/// original) and material efficiency.
pub const Best = query.Statement(
    "SELECT b.character_id, b.runs::int8, b.material_efficiency FROM characters c " ++
        "JOIN character_inventory i ON i.character_id = c.character_id " ++
        "JOIN character_blueprints b ON b.character_id = c.character_id AND b.read = i.shown AND b.type_id = $2 " ++
        "WHERE c.user_id = $1 ORDER BY b.material_efficiency DESC, (b.runs = -1) DESC, b.runs DESC, b.character_id LIMIT 1",
    &.{ .int8, .int4 },
    &.{ .int8, .int8, .int2 },
);

/// How many of each type in list $2 person $1's shown reads hold, fitted items left out.
pub const Held = query.Statement(
    "SELECT it.type_id::int8, sum(greatest(it.quantity, 0))::int8 FROM characters c " ++
        "JOIN character_inventory i ON i.character_id = c.character_id " ++
        "JOIN character_items it ON it.character_id = c.character_id AND it.read = i.shown " ++
        "AND it.type_id = ANY (string_to_array($2, ',')::int4[]) " ++
        "WHERE c.user_id = $1 AND it.flag !~ " ++ fitted ++ " GROUP BY it.type_id",
    &.{ .int8, .text },
    &.{ .int8, .int8 },
);

/// Each of person $1's characters' active level of each skill in list $2.
pub const Skills = query.Statement(
    "SELECT k.character_id, k.skill_id, k.active_level FROM characters c " ++
        "JOIN character_skills k ON k.character_id = c.character_id AND k.skill_id = ANY (string_to_array($2, ',')::int8[]) " ++
        "WHERE c.user_id = $1",
    &.{ .int8, .text },
    &.{ .int8, .int8, .int2 },
);

/// The solar system named $1 in any case: ID, name, security in tenths, and its cost
/// indexes in parts per million (NULL for none, or one past 100%).
pub const System = query.Statement(
    "SELECT s.id::int8, s.name, (round(s.security::numeric, 1) * 10)::int2, " ++
        "CASE WHEN ci.manufacturing <= 1 THEN round(ci.manufacturing * 1000000)::int8 END, " ++
        "CASE WHEN ci.reaction <= 1 THEN round(ci.reaction * 1000000)::int8 END FROM sde_systems s " ++
        "LEFT JOIN eve_cost_indexes ci ON ci.answer_id = (SELECT answer_id FROM industry_reads WHERE name = 'systems') " ++
        "AND ci.system_id = s.id WHERE lower(s.name) = lower($1) ORDER BY s.id LIMIT 1",
    &.{.text},
    &.{ .int8, .text, .int2, .int8, .int8 },
);

/// Person $1's best material efficiency of each blueprint or formula in list $2 in their
/// shown reads, by type.
pub const Owned = query.Statement(
    "SELECT DISTINCT ON (b.type_id) b.type_id::int8, b.material_efficiency FROM characters c " ++
        "JOIN character_inventory i ON i.character_id = c.character_id " ++
        "JOIN character_blueprints b ON b.character_id = c.character_id AND b.read = i.shown " ++
        "AND b.type_id = ANY (string_to_array($2, ',')::int4[]) " ++
        "WHERE c.user_id = $1 ORDER BY b.type_id, b.material_efficiency DESC",
    &.{ .int8, .text },
    &.{ .int8, .int2 },
);

/// How many of each type in list $2 person $1's shown reads hold, fitted items left out,
/// by type.
pub const Stock = query.Statement(
    "SELECT it.type_id::int8, sum(greatest(it.quantity, 0))::int8 FROM characters c " ++
        "JOIN character_inventory i ON i.character_id = c.character_id " ++
        "JOIN character_items it ON it.character_id = c.character_id AND it.read = i.shown " ++
        "AND it.type_id = ANY (string_to_array($2, ',')::int4[]) " ++
        "WHERE c.user_id = $1 AND it.flag !~ " ++ fitted ++ " GROUP BY it.type_id ORDER BY it.type_id",
    &.{ .int8, .text },
    &.{ .int8, .int8 },
);

pub const Phase = enum(u8) { who, best, held, skills, system, owned, stock };

pub const Character = struct {
    id: u32,
    name: [users.name_size_max]u8,
    name_len: u8,
    /// Its inventory read is shown.
    shown: bool,

    pub fn nameSlice(character: *const Character) []const u8 {
        assert(character.name_len <= users.name_size_max);
        assert(character.id > 0);
        return character.name[0..character.name_len];
    }
};

pub const Blueprint = struct {
    character_id: u32,
    /// Runs left; -1 for an original.
    runs: i32,
    efficiency: u8,
};

pub const SolarSystem = struct {
    id: u32,
    name: [system_name_size_max]u8,
    name_len: u8,
    /// Security in tenths, -10 to 10.
    security: i8,
    manufacturing_ppm: ?u32,
    reaction_ppm: ?u32,

    pub fn nameSlice(system: *const SolarSystem) []const u8 {
        assert(system.name_len <= system_name_size_max);
        assert(system.id > 0);
        return system.name[0..system.name_len];
    }
};

/// What the job asks: everything but the person comes from the page.
pub const Ask = struct {
    /// The blueprint to look for; 0 for none (a reaction formula or schematic still
    /// names its source, but only manufacturing has efficiency).
    blueprint: u32 = 0,
    materials: [inputs_max]u32 = undefined,
    material_count: u8 = 0,
    skills: [skills_max]u32 = undefined,
    skill_count: u8 = 0,
    system: [system_name_size_max]u8 = undefined,
    system_len: u8 = 0,
    /// The blueprints and formulas the chain may use, sorted; none for none.
    chain_sources: [chain_max]u32 = undefined,
    chain_source_count: u16 = 0,
    /// The items the chain may name, sorted.
    chain_types: [chain_max]u32 = undefined,
    chain_type_count: u16 = 0,

    pub fn chainSources(ask: *const Ask) []const u32 {
        assert(ask.chain_source_count <= chain_max);
        assert(ask.chain_source_count <= ask.chain_type_count);
        return ask.chain_sources[0..ask.chain_source_count];
    }

    pub fn chainTypes(ask: *const Ask) []const u32 {
        assert(ask.chain_type_count <= chain_max);
        assert(ask.chain_source_count <= ask.chain_type_count);
        return ask.chain_types[0..ask.chain_type_count];
    }
};

pub const Job = struct {
    user: users.UserId,
    ask: *const Ask,
    phase: Phase = .who,
    query: query.Query = undefined,
    /// The lists as statement text: "34,35,36".
    list: [chain_max * 11]u8 = undefined,
    list_len: u32 = 0,
    who: [who_max]Character = undefined,
    who_count: u32 = 0,
    inventory_ticked: bool = false,
    mine_ticked: bool = false,
    best: ?Blueprint = null,
    /// How many of each of `ask.materials` are held, by index.
    held: [inputs_max]u64 = @splat(0),
    /// Each character's level of each of `ask.skills`, by index; 0 when not trained.
    levels: [who_max][skills_max]u8 = undefined,
    system: ?SolarSystem = null,
    /// The person's best efficiency of each of `ask.chain_sources` they own, by source.
    owned: [chain_max]planner.Owned = undefined,
    owned_count: u16 = 0,
    /// How many of each of `ask.chain_types` they hold, by type; none for none held.
    stock: [chain_max]planner.Held = undefined,
    stock_count: u16 = 0,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    /// Sets up the job in place: it is too large to copy. `ask` must stay put with it.
    pub fn init(job: *Job, user: users.UserId, ask: *const Ask) void {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(ask.material_count <= inputs_max and ask.skill_count <= skills_max);
        job.* = .{ .user = user, .ask = ask };
        assert(job.phase == .who);
    }

    /// The job to submit. `job` must stay put until the driver ends it.
    pub fn exchange(job: *Job) driver.Exchange {
        assert(!job.done and job.who_count == 0);
        assert(job.failure == null);
        return .{ .context = job, .start = start, .receive = receive };
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.phase == .who);
        job.query = query.startExtended(writer, Who, &.{.{ .int8 = @intCast(job.user) }}) catch |err| return job.fail(err);
        assert(writer.written().len > 0);
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.failure == null);
        assert(job.query.state != .done);
        const step = job.query.receive(frame) catch |err| return job.fail(err);
        switch (step) {
            .pending => return .pending,
            .row => |row| {
                var fields = row;
                job.take(&fields) catch |err| return job.fail(err);
                return .pending;
            },
            .done => |outcome| {
                if (outcome.sqlstate) |sqlstate| {
                    job.done = true;
                    job.sqlstate = sqlstate;
                    job.failure = error.QueryRefused;
                    return .{ .done = outcome.status };
                }
                const next = job.nextPhase() orelse {
                    job.done = true;
                    return .{ .done = outcome.status };
                };
                job.startPhase(next, writer) catch |err| return job.fail(err);
                return .pending;
            },
        }
    }

    fn take(job: *Job, row: *query.Row) Error!void {
        assert(!job.done);
        assert(row.taken == 0);
        switch (job.phase) {
            .who => try job.takeWho(row),
            .best => try job.takeBest(row),
            .held => try job.takeHeld(row),
            .skills => try job.takeSkill(row),
            .system => try job.takeSystem(row),
            .owned => try job.takeOwned(row),
            .stock => try job.takeStock(row),
        }
    }

    /// The next statement the page needs after the current one, if any.
    pub fn nextPhase(job: *const Job) ?Phase {
        assert(!job.done);
        assert(job.ask.material_count <= inputs_max);
        var phase = job.phase;
        var steps: u8 = 0;
        while (phase != .stock) : (steps += 1) {
            assert(steps < 7);
            phase = @fromBackingInt(@intCast(@backingInt(phase) + 1));
            const wanted = switch (phase) {
                .who => unreachable,
                .best => job.ask.blueprint != 0 and job.who_count > 0,
                .held => job.ask.material_count > 0 and job.who_count > 0,
                .skills => job.ask.skill_count > 0 and job.who_count > 0,
                .system => job.ask.system_len > 0,
                .owned => job.ask.chain_source_count > 0 and job.who_count > 0,
                .stock => job.ask.chain_type_count > 0 and job.who_count > 0 and job.inventory_ticked,
            };
            if (wanted) return phase;
        }
        return null;
    }

    fn startPhase(job: *Job, phase: Phase, writer: *wire.Writer) Error!void {
        assert(phase != .who);
        assert(@backingInt(phase) > @backingInt(job.phase));
        job.phase = phase;
        const user: query.Value = .{ .int8 = @intCast(job.user) };
        switch (phase) {
            .who => unreachable,
            .best => job.query = try query.startExtended(writer, Best, &.{ user, .{ .int4 = @intCast(job.ask.blueprint) } }),
            .held => job.query = try query.startExtended(writer, Held, &.{ user, .{ .text = job.listOf(job.ask.materials[0..job.ask.material_count]) } }),
            .skills => {
                for (job.levels[0..job.who_count]) |*levels| levels.* = @splat(0);
                job.query = try query.startExtended(writer, Skills, &.{ user, .{ .text = job.listOf(job.ask.skills[0..job.ask.skill_count]) } });
            },
            .system => job.query = try query.startExtended(writer, System, &.{.{ .text = job.ask.system[0..job.ask.system_len] }}),
            .owned => job.query = try query.startExtended(writer, Owned, &.{ user, .{ .text = job.listOf(job.ask.chainSources()) } }),
            .stock => job.query = try query.startExtended(writer, Stock, &.{ user, .{ .text = job.listOf(job.ask.chainTypes()) } }),
        }
    }

    fn listOf(job: *Job, ids: []const u32) []const u8 {
        assert(ids.len <= chain_max);
        var w: std.Io.Writer = .fixed(&job.list);
        comptime assert(chain_max * (1 + fits.decimalMax(u32)) <= job.list.len);
        for (ids, 0..) |id, at| {
            w.print("{s}{d}", .{ if (at == 0) "" else ",", id }) catch unreachable;
        }
        job.list_len = @intCast(w.end);
        assert(job.list_len <= job.list.len);
        return job.list[0..job.list_len];
    }

    pub fn takeWho(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .who);
        assert(job.who_count <= who_max);
        if (job.who_count == who_max) return error.RowsTooMany;
        const who = &job.who[job.who_count];
        who.id = try idOf(try row.field());
        const name = try users.decodeName(try row.field());
        @memcpy(who.name[0..name.len], name);
        who.name_len = @intCast(name.len);
        who.shown = try boolOf(try row.field());
        const inventory = try boolOf(try row.field());
        const mine = try boolOf(try row.field());
        if (job.who_count > 0 and (inventory != job.inventory_ticked or mine != job.mine_ticked)) return error.ValueInvalid;
        job.inventory_ticked = inventory;
        job.mine_ticked = mine;
        job.who_count += 1;
        assert(row.taken == Who.column_types.len);
    }

    pub fn takeBest(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .best);
        assert(job.ask.blueprint != 0);
        if (job.best != null) return error.RowsTooMany;
        const character = try idOf(try row.field());
        if (job.characterAt(character) == null) return error.ValueInvalid;
        const runs = try intOf(i64, try row.field());
        const efficiency = try intOf(i16, try row.field());
        if (runs < -1 or runs > std.math.maxInt(i32) or efficiency < 0 or efficiency > 10) return error.ValueInvalid;
        job.best = .{ .character_id = character, .runs = @intCast(runs), .efficiency = @intCast(efficiency) };
        assert(row.taken == Best.column_types.len);
    }

    pub fn takeHeld(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .held);
        assert(job.ask.material_count > 0);
        const type_id = try idOf(try row.field());
        const count = try intOf(i64, try row.field());
        if (count < 0) return error.ValueInvalid;
        const at = std.mem.findScalar(u32, job.ask.materials[0..job.ask.material_count], type_id) orelse return error.ValueInvalid;
        if (job.held[at] != 0) return error.ValueInvalid;
        // A type named twice in a recipe counts what is held once: on its first line.
        job.held[at] = @intCast(count);
        assert(job.held[at] == count);
        assert(row.taken == Held.column_types.len);
    }

    pub fn takeSkill(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .skills);
        assert(job.ask.skill_count > 0);
        const character = try idOf(try row.field());
        const skill = try idOf(try row.field());
        const level = try intOf(i16, try row.field());
        if (level < 0 or level > 5) return error.ValueInvalid;
        const who = job.characterAt(character) orelse return error.ValueInvalid;
        var matched = false;
        for (job.ask.skills[0..job.ask.skill_count], 0..) |wanted, index| {
            if (wanted != skill) continue;
            job.levels[who][index] = @intCast(level);
            matched = true;
        }
        if (!matched) return error.ValueInvalid;
        assert(row.taken == Skills.column_types.len);
    }

    pub fn takeSystem(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .system);
        assert(job.ask.system_len > 0);
        if (job.system != null) return error.RowsTooMany;
        var system: SolarSystem = undefined;
        system.id = try idOf(try row.field());
        const name = (try row.field()) orelse return error.TextInvalid;
        if (name.len == 0 or name.len > system_name_size_max or !std.unicode.utf8ValidateSlice(name)) return error.TextInvalid;
        @memcpy(system.name[0..name.len], name);
        system.name_len = @intCast(name.len);
        const security = try intOf(i16, try row.field());
        if (security < -10 or security > 10) return error.ValueInvalid;
        system.security = @intCast(security);
        system.manufacturing_ppm = try optionalPpm(try row.field());
        system.reaction_ppm = try optionalPpm(try row.field());
        job.system = system;
        assert(row.taken == System.column_types.len);
    }

    pub fn takeOwned(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .owned);
        assert(job.owned_count <= job.ask.chain_source_count);
        const source = try idOf(try row.field());
        const efficiency = try intOf(i16, try row.field());
        if (efficiency < 0 or efficiency > 10) return error.ValueInvalid;
        // Rows come by type, each once, and only of those asked.
        if (job.owned_count > 0 and source <= job.owned[job.owned_count - 1].source) return error.ValueInvalid;
        if (std.sort.binarySearch(u32, job.ask.chainSources(), source, orderU32) == null) return error.ValueInvalid;
        job.owned[job.owned_count] = .{ .source = source, .efficiency = @intCast(efficiency) };
        job.owned_count += 1;
        assert(row.taken == Owned.column_types.len);
    }

    pub fn takeStock(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .stock);
        assert(job.stock_count <= job.ask.chain_type_count);
        const type_id = try idOf(try row.field());
        const count = try intOf(i64, try row.field());
        if (count < 0) return error.ValueInvalid;
        if (job.stock_count > 0 and type_id <= job.stock[job.stock_count - 1].type_id) return error.ValueInvalid;
        if (std.sort.binarySearch(u32, job.ask.chainTypes(), type_id, orderU32) == null) return error.ValueInvalid;
        job.stock[job.stock_count] = .{ .type_id = type_id, .quantity = @intCast(count) };
        job.stock_count += 1;
        assert(row.taken == Stock.column_types.len);
    }

    pub fn ownedSlice(job: *const Job) []const planner.Owned {
        assert(job.owned_count <= chain_max);
        assert(job.owned_count <= job.ask.chain_source_count);
        return job.owned[0..job.owned_count];
    }

    pub fn stockSlice(job: *const Job) []const planner.Held {
        assert(job.stock_count <= chain_max);
        assert(job.stock_count <= job.ask.chain_type_count);
        return job.stock[0..job.stock_count];
    }

    /// The index in `who` of character `id`, if it is the person's.
    pub fn characterAt(job: *const Job, id: u32) ?u32 {
        assert(job.who_count <= who_max);
        assert(id > 0);
        for (job.who[0..job.who_count], 0..) |*who, at| {
            if (who.id == id) return @intCast(at);
        }
        return null;
    }

    fn fail(job: *Job, err: Error) error{ExchangeFailed} {
        assert(job.failure == null);
        assert(!job.done);
        job.failure = err;
        return error.ExchangeFailed;
    }
};

fn orderU32(key: u32, item: u32) std.math.Order {
    return std.math.order(key, item);
}

fn intOf(comptime T: type, field: ?[]const u8) Error!T {
    const bytes = field orelse return error.ValueInvalid;
    assert(@sizeOf(T) <= 8);
    return query.decodeInt(T, bytes) catch return error.ValueInvalid;
}

fn idOf(field: ?[]const u8) Error!u32 {
    const value = try intOf(i64, field);
    if (value < 1 or value > id_max) return error.ValueInvalid;
    assert(field.?.len == 8);
    return @intCast(value);
}

fn boolOf(field: ?[]const u8) Error!bool {
    const bytes = field orelse return error.ValueInvalid;
    assert(bytes.len <= std.math.maxInt(u32));
    return query.decodeBool(bytes) catch return error.ValueInvalid;
}

fn optionalPpm(field: ?[]const u8) Error!?u32 {
    const bytes = field orelse return null;
    const value = query.decodeInt(i64, bytes) catch return error.ValueInvalid;
    if (value < 0 or value > 1_000_000) return error.ValueInvalid;
    return @intCast(value);
}

comptime {
    assert(features.all.len >= inventory_feature);
    assert(std.mem.eql(u8, features.all[inventory_feature - 1].name, "Inventory"));
    assert(std.mem.eql(u8, features.all[mine_feature - 1].name, "My characters"));
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const Backend = @import("../tokens/test_backend.zig").Backend;
const shelf = @import("shelf.zig");
const testRow = shelf.testRow;
const int8 = shelf.int8;
const int2 = shelf.int2;

fn oids(comptime S: type) [S.column_types.len]i32 {
    var out: [S.column_types.len]i32 = undefined;
    for (S.column_types, 0..) |column, at| out[at] = @backingInt(column);
    return out;
}

const Run = struct {
    ask: Ask = .{},
    job: Job = undefined,
    buffer: [16 * 1024]u8 = undefined,
    writer: wire.Writer = undefined,

    fn begin(run: *Run) !driver.Exchange {
        run.job.init(7, &run.ask);
        const exchange = run.job.exchange();
        run.writer = .init(&run.buffer);
        try exchange.start(exchange.context, &run.writer);
        return exchange;
    }
};

const static = struct {
    var run: Run = .{};
};

fn whoRows(backend: *Backend) void {
    backend.head(&oids(Who));
    testRow(backend, &.{ &int8(90000001), "Ann Bee", &[_]u8{1}, &[_]u8{1}, &[_]u8{0} });
    testRow(backend, &.{ &int8(90000002), "Cat Dee", &[_]u8{0}, &[_]u8{1}, &[_]u8{0} });
    backend.end("SELECT 2\x00");
}

test "build job: each statement the page needs, in order, and only those" {
    const run = &static.run;
    run.* = .{};
    run.ask.blueprint = 691;
    run.ask.materials[0..2].* = .{ 34, 35 };
    run.ask.material_count = 2;
    run.ask.skills[0] = 3380;
    run.ask.skill_count = 1;
    @memcpy(run.ask.system[0..4], "jita");
    run.ask.system_len = 4;
    const exchange = try run.begin();
    var backend: Backend = .{};
    whoRows(&backend);
    backend.head(&oids(Best));
    testRow(&backend, &.{ &int8(90000002), &int8(-1), &int2(10) });
    backend.end("SELECT 1\x00");
    backend.head(&oids(Held));
    testRow(&backend, &.{ &int8(35), &int8(6000) });
    backend.end("SELECT 1\x00");
    backend.head(&oids(Skills));
    testRow(&backend, &.{ &int8(90000002), &int8(3380), &int2(3) });
    backend.end("SELECT 1\x00");
    backend.head(&oids(System));
    testRow(&backend, &.{ &int8(30000142), "Jita", &int2(9), &int8(52_300), null });
    backend.end("SELECT 1\x00");
    const step = try backend.feed(exchange.context, exchange.receive, &run.writer);
    try testing.expect(step == .done);
    const job = &run.job;
    try testing.expect(job.done and job.failure == null);
    try testing.expectEqual(@as(u32, 2), job.who_count);
    try testing.expect(job.inventory_ticked and !job.mine_ticked);
    try testing.expectEqual(Blueprint{ .character_id = 90000002, .runs = -1, .efficiency = 10 }, job.best.?);
    try testing.expectEqual(@as(u64, 0), job.held[0]);
    try testing.expectEqual(@as(u64, 6000), job.held[1]);
    try testing.expectEqual(@as(u8, 0), job.levels[0][0]);
    try testing.expectEqual(@as(u8, 3), job.levels[1][0]);
    try testing.expectEqualStrings("Jita", job.system.?.nameSlice());
    try testing.expectEqual(@as(?u32, 52_300), job.system.?.manufacturing_ppm);
    try testing.expectEqual(@as(?u32, null), job.system.?.reaction_ppm);
    try testing.expect(std.mem.find(u8, run.writer.written(), "34,35") != null);
}

test "build job: a reaction without a system reads only who and what it needs" {
    const run = &static.run;
    run.* = .{};
    run.ask.materials[0] = 4051;
    run.ask.material_count = 1;
    const exchange = try run.begin();
    var backend: Backend = .{};
    whoRows(&backend);
    backend.head(&oids(Held));
    backend.end("SELECT 0\x00");
    try testing.expect(try backend.feed(exchange.context, exchange.receive, &run.writer) == .done);
    try testing.expect(run.job.best == null and run.job.system == null);
    try testing.expectEqual(Phase.held, run.job.phase);
}

test "build job: another person's character, or a row past what was asked, fails the job" {
    const run = &static.run;
    const cases = [_]struct { character: i64, skill: i64, level: i16 }{
        .{ .character = 90000009, .skill = 3380, .level = 1 },
        .{ .character = 90000001, .skill = 3381, .level = 1 },
        .{ .character = 90000001, .skill = 3380, .level = 6 },
    };
    for (cases) |case| {
        run.* = .{};
        run.ask.skills[0] = 3380;
        run.ask.skill_count = 1;
        const exchange = try run.begin();
        var backend: Backend = .{};
        whoRows(&backend);
        backend.head(&oids(Skills));
        testRow(&backend, &.{ &int8(case.character), &int8(case.skill), &int2(case.level) });
        try testing.expectError(error.ExchangeFailed, backend.feed(exchange.context, exchange.receive, &run.writer));
        try testing.expectEqual(error.ValueInvalid, run.job.failure.?);
    }
    run.* = .{};
    run.ask.materials[0] = 34;
    run.ask.material_count = 1;
    const exchange = try run.begin();
    var backend: Backend = .{};
    whoRows(&backend);
    backend.head(&oids(Held));
    testRow(&backend, &.{ &int8(36), &int8(1) });
    try testing.expectError(error.ExchangeFailed, backend.feed(exchange.context, exchange.receive, &run.writer));
    try testing.expectEqual(error.ValueInvalid, run.job.failure.?);
}

test "build job: the chain's blueprints and holdings, by type, each once and only those asked" {
    const run = &static.run;
    run.* = .{};
    run.ask.chain_sources[0..2].* = .{ 691, 46209 };
    run.ask.chain_source_count = 2;
    run.ask.chain_types[0..3].* = .{ 34, 587, 16679 };
    run.ask.chain_type_count = 3;
    var exchange = try run.begin();
    var backend: Backend = .{};
    whoRows(&backend);
    backend.head(&oids(Owned));
    testRow(&backend, &.{ &int8(691), &int2(8) });
    backend.end("SELECT 1\x00");
    backend.head(&oids(Stock));
    testRow(&backend, &.{ &int8(34), &int8(100) });
    testRow(&backend, &.{ &int8(16679), &int8(0) });
    backend.end("SELECT 2\x00");
    try testing.expect(try backend.feed(exchange.context, exchange.receive, &run.writer) == .done);
    try testing.expectEqualSlices(planner.Owned, &.{.{ .source = 691, .efficiency = 8 }}, run.job.ownedSlice());
    try testing.expectEqual(@as(usize, 2), run.job.stockSlice().len);
    try testing.expectEqual(@as(u64, 100), run.job.stockSlice()[0].quantity);
    try testing.expect(std.mem.find(u8, run.writer.written(), "34,587,16679") != null);
    // Out of order, named twice, or not asked: the job fails.
    const bad = [_][2]i64{ .{ 587, 34 }, .{ 34, 34 }, .{ 34, 35 } };
    for (bad) |pair| {
        run.* = .{};
        run.ask.chain_types[0..3].* = .{ 34, 587, 16679 };
        run.ask.chain_type_count = 3;
        exchange = try run.begin();
        backend = .{};
        whoRows(&backend);
        backend.head(&oids(Stock));
        testRow(&backend, &.{ &int8(pair[0]), &int8(1) });
        testRow(&backend, &.{ &int8(pair[1]), &int8(1) });
        try testing.expectError(error.ExchangeFailed, backend.feed(exchange.context, exchange.receive, &run.writer));
        try testing.expectEqual(error.ValueInvalid, run.job.failure.?);
    }
}

test "build job: without Inventory ticked the chain's holdings aren't read" {
    const run = &static.run;
    run.* = .{};
    run.ask.chain_types[0] = 34;
    run.ask.chain_type_count = 1;
    const exchange = try run.begin();
    var backend: Backend = .{};
    backend.head(&oids(Who));
    testRow(&backend, &.{ &int8(90000001), "Ann Bee", &[_]u8{1}, &[_]u8{0}, &[_]u8{0} });
    backend.end("SELECT 1\x00");
    try testing.expect(try backend.feed(exchange.context, exchange.receive, &run.writer) == .done);
    try testing.expectEqual(Phase.who, run.job.phase);
}
