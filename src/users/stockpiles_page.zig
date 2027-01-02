//! The stockpiles pages' jobs (roadmap core 96): their reads, and each form's one
//! statement (src/users/stockpiles.zig).
//!
//! Job:
//!   A job runs for the session's user, never a field of the request. The stockpiles page
//!   reads the person's stockpiles (`stockpiles.Stockpiles`), as does a pick of a
//!   stockpile for things another page sent. A stockpile's page reads its head; when it is
//!   the person's, then its characters, its things, the person's shopping lists (to add
//!   from one, or to put what is short on one) and, when the page asked, a search. Each
//!   form runs one statement: make, rename or delete a stockpile, set its place, its
//!   alerts or its characters, set a thing's amounts, take it off, add things by type, by
//!   a pasted list or from a shopping list, or put what is short on a shopping list. A
//!   paste is read as a shopping list's is (src/users/shopping_paste.zig) and kept in the
//!   job, so its lines can be shown back.
//!
//! Inputs:
//!   The action and its checked fields; the backend's answers. Rows read back are
//!   untrusted: each column is checked with a named error.
//!
//! Outputs:
//!   The rows, or the action's answer, once the job ends well; `failure` otherwise.
//!
//! Limits (src/constants.zig): stockpiles_max, stockpile_things_max,
//! characters_per_user_max, shopping_lists_max, industry_found_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("root.zig");
const stockpiles = @import("stockpiles.zig");
const shopping = @import("shopping.zig");
const paste_mod = @import("shopping_paste.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");

pub const piles_max = stockpiles.stockpiles_max;
pub const things_max = stockpiles.things_max;
pub const characters_max = constants.characters_per_user_max;
pub const lists_max = shopping.lists_max;
pub const found_max = stockpiles.found_max;
pub const name_size_max = stockpiles.name_size_max;
pub const eve_name_size_max = constants.eve_name_size_max;
pub const adds_max = shopping.adds_max;
pub const paste_size_max = paste_mod.paste_size_max;
pub const find_size_max = stockpiles.find_size_max;
pub const quantity_max = stockpiles.quantity_max;

comptime {
    assert(piles_max <= std.math.maxInt(u8) and things_max <= std.math.maxInt(u16));
    assert(characters_max <= std.math.maxInt(u16) and found_max <= std.math.maxInt(u8));
    assert(name_size_max <= std.math.maxInt(u8) and eve_name_size_max <= std.math.maxInt(u8));
    assert(lists_max <= std.math.maxInt(u8) and adds_max <= std.math.maxInt(u16));
}

pub const Error = users.Error || query.Error || error{
    /// A row with a value outside what the tables allow.
    ValueInvalid,
    /// More rows than the page holds.
    RowsTooMany,
    /// Postgres refused a statement.
    QueryRefused,
    /// A paste or an add the statement can't take (shopping.AddError).
    ThingInvalid,
    TooManyThings,
};

/// A name kept in place, with its length.
fn Name(comptime size: u32) type {
    return struct {
        len: u8 = 0,
        bytes: [size]u8 = undefined,

        pub fn slice(name: *const @This()) []const u8 {
            assert(name.len <= size);
            assert(size > 0);
            return name.bytes[0..name.len];
        }

        pub fn set(name: *@This(), text: []const u8) void {
            assert(text.len <= size);
            assert(size <= std.math.maxInt(u8));
            @memcpy(name.bytes[0..text.len], text);
            name.len = @intCast(text.len);
        }
    };
}

pub const Pile = struct {
    id: u64,
    /// A station or structure ID, or anywhere.
    place: ?u64,
    alerts: bool,
    things: u16,
    short: u16,
    name: Name(name_size_max),
};

pub const Head = struct {
    place: ?u64,
    every: bool,
    alerts: bool,
    name: Name(name_size_max),
};

pub const Character = struct { id: u64, counts: bool, name: Name(eve_name_size_max) };

pub const Thing = struct {
    type_id: u32,
    wanted: u64,
    /// The alert's lower level, or none: below what is wanted.
    low: ?u64,
    /// Held, and what running jobs will add; either is at most one past `quantity_max`.
    held: u64,
    coming: u64,
    /// The soonest such job's end, in Unix seconds.
    ends_at: ?i64,
    told: bool,
    /// Empty when the static data lost it.
    name: Name(eve_name_size_max),

    pub fn short(thing: *const Thing) u64 {
        assert(thing.wanted >= 1);
        assert(thing.low == null or thing.low.? < thing.wanted);
        return if (thing.held < thing.wanted) thing.wanted - thing.held else 0;
    }
};

pub const List = struct { id: u64, name: Name(name_size_max) };
pub const Found = struct { type_id: u32, name: Name(eve_name_size_max) };

pub const Action = union(enum) {
    index,
    /// Stockpile `pile`'s page, with a search when `find` isn't empty.
    pile: struct { pile: u64, find: []const u8 },
    make: []const u8,
    rename: struct { pile: u64, name: []const u8 },
    delete: u64,
    place: struct { pile: u64, place: ?u64 },
    alerts: struct { pile: u64, on: bool },
    /// Every character counts, or only those of `ids` (a comma list of IDs).
    characters: struct { pile: u64, every: bool, ids: []const u8 },
    thing: struct { pile: u64, type_id: u32, wanted: u64, low: ?u64 },
    remove: struct { pile: u64, type_id: u32 },
    paste: struct { pile: u64, text: []const u8 },
    add: struct { pile: u64, wants: []const shopping.Want },
    from_list: struct { pile: u64, list: u64 },
    to_list: struct { pile: u64, list: u64 },
    /// Things another page sent, to be added to a stockpile the person picks.
    pick: []const shopping.Want,

    /// The stockpile an action names, if any.
    pub fn pileOf(action: Action) ?u64 {
        const pile: ?u64 = switch (action) {
            .index, .make, .pick => null,
            .delete => |id| id,
            inline else => |fields| fields.pile,
        };
        assert(pile == null or pile.? >= 1);
        assert(pile == null or action != .index);
        return pile;
    }
};

/// What an add answered: the things the stockpile (or, putting what is short, the
/// shopping list) then holds, or a refusal; how many rows were put.
pub const Added = struct { after: i64, put: u16, refusal: ?shopping.Refusal };

const Phase = enum(u8) { first, characters, things, lists, found };

/// Bytes of a comma list of every character's ID.
pub const ids_size_max: u32 = characters_max * 21;

pub const Job = struct {
    user: users.UserId,
    action: Action,
    phase: Phase = .first,
    /// The name, search or IDs an action binds, copied so the request's buffer may go.
    name: Name(name_size_max) = .{},
    find_len: u8 = 0,
    find: [find_size_max]u8 = undefined,
    ids_len: u16 = 0,
    ids: [ids_size_max]u8 = undefined,
    /// A paste's text and its lines; an add's things.
    text_len: u16 = 0,
    text: [paste_size_max]u8 = undefined,
    paste: paste_mod.Paste = .{},
    wants_count: u16 = 0,
    wants: [adds_max]shopping.Want = undefined,
    /// The add's parameters, built when it starts; `sent` maps its lines back.
    names: [shopping.names_size_max]u8 = undefined,
    amounts: [shopping.amounts_size_max]u8 = undefined,
    types: [shopping.types_size_max]u8 = undefined,
    sent: [adds_max]u16 = undefined,
    sent_count: u16 = 0,
    /// Which sent lines matched nothing, by their place in `sent`.
    unmatched: std.StaticBitSet(adds_max) = .empty,
    query: query.Query = undefined,
    piles: [piles_max]Pile = undefined,
    piles_count: u32 = 0,
    head: ?Head = null,
    characters: [characters_max]Character = undefined,
    characters_count: u32 = 0,
    things: [things_max]Thing = undefined,
    things_count: u32 = 0,
    lists: [lists_max]List = undefined,
    lists_count: u32 = 0,
    found: [found_max]Found = undefined,
    found_count: u32 = 0,
    /// Whether the search matched more than it shows.
    found_more: bool = false,
    /// A form's answer: a stockpile's ID or -1, or how many rows changed.
    number: ?i64 = null,
    added: ?Added = null,
    rows: u32 = 0,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    /// Sets up the job in place: it is too large to copy. `action`'s texts and things are
    /// copied; a paste is read into its lines.
    pub fn init(job: *Job, user: users.UserId, action: Action) paste_mod.Error!void {
        assert(user > 0 and user <= std.math.maxInt(i64));
        job.* = .{ .user = user, .action = action };
        switch (action) {
            .make => |n| job.name.set(n),
            .rename => |r| job.name.set(r.name),
            .pile => |p| {
                assert(p.find.len <= find_size_max);
                @memcpy(job.find[0..p.find.len], p.find);
                job.find_len = @intCast(p.find.len);
            },
            .characters => |c| {
                assert(c.ids.len <= ids_size_max);
                @memcpy(job.ids[0..c.ids.len], c.ids);
                job.ids_len = @intCast(c.ids.len);
            },
            .paste => |p| {
                if (p.text.len > paste_size_max) return error.PasteTooLong;
                @memcpy(job.text[0..p.text.len], p.text);
                job.text_len = @intCast(p.text.len);
                try paste_mod.parse(job.text[0..job.text_len], &job.paste);
            },
            .add, .pick => {
                const wants = if (action == .add) action.add.wants else action.pick;
                if (wants.len > adds_max) return error.PasteTooManyLines;
                @memcpy(job.wants[0..wants.len], wants);
                job.wants_count = @intCast(wants.len);
            },
            else => {},
        }
        assert(job.text_len <= paste_size_max and job.wants_count <= adds_max);
    }

    pub fn findSlice(job: *const Job) []const u8 {
        assert(job.find_len <= find_size_max);
        assert(job.find_len == 0 or job.action == .pile);
        return job.find[0..job.find_len];
    }

    pub fn textSlice(job: *const Job) []const u8 {
        assert(job.text_len <= paste_size_max);
        assert(job.action == .paste);
        return job.text[0..job.text_len];
    }

    /// The job to submit. `job` must stay put until the driver ends it.
    pub fn exchange(job: *Job) driver.Exchange {
        assert(!job.done and job.rows == 0);
        assert(job.failure == null);
        return .{ .context = job, .start = start, .receive = receive };
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.rows == 0);
        job.query = job.startQuery(writer) catch |err| return job.fail(err);
        assert(writer.written().len > 0);
    }

    fn startQuery(job: *Job, writer: *wire.Writer) Error!query.Query {
        assert(job.user > 0 and job.phase == .first);
        assert(job.rows == 0 and job.head == null);
        const user = idValue(job.user);
        const name: query.Value = .{ .text = job.name.slice() };
        return switch (job.action) {
            .index, .pick => query.startExtended(writer, stockpiles.Stockpiles, &.{user}),
            .pile => |p| query.startExtended(writer, stockpiles.Head, &.{ user, idValue(p.pile) }),
            .make => query.startExtended(writer, stockpiles.Make, &.{ user, name }),
            .rename => |r| query.startExtended(writer, stockpiles.Rename, &.{ user, idValue(r.pile), name }),
            .delete => |pile| query.startExtended(writer, stockpiles.Delete, &.{ user, idValue(pile) }),
            .place => |p| query.startExtended(writer, stockpiles.SetPlace, &.{ user, idValue(p.pile), if (p.place) |id| idValue(id) else null }),
            .alerts => |a| query.startExtended(writer, stockpiles.SetAlerts, &.{ user, idValue(a.pile), .{ .bool = a.on } }),
            .characters => |c| query.startExtended(writer, stockpiles.SetCharacters, &.{ user, idValue(c.pile), .{ .bool = c.every }, .{ .text = job.ids[0..job.ids_len] } }),
            .thing => |t| query.startExtended(writer, stockpiles.SetThing, &.{ user, idValue(t.pile), typeValue(t.type_id), amountValue(t.wanted), if (t.low) |low| amountValue(low) else null }),
            .remove => |r| query.startExtended(writer, stockpiles.Remove, &.{ user, idValue(r.pile), typeValue(r.type_id) }),
            .paste => |p| {
                const parameters = try shopping.addNamedParameters(job.user, p.pile, job.text[0..job.text_len], &job.paste, &job.names, &job.amounts, &job.sent, &job.sent_count);
                return query.startExtended(writer, stockpiles.AddNamed, &parameters);
            },
            .add => |a| {
                const parameters = try shopping.addTypesParameters(job.user, a.pile, job.wants[0..job.wants_count], &job.types, &job.amounts);
                job.sent_count = job.wants_count;
                return query.startExtended(writer, stockpiles.AddTypes, &parameters);
            },
            .from_list => |f| query.startExtended(writer, stockpiles.AddList, &.{ user, idValue(f.pile), idValue(f.list) }),
            .to_list => |t| query.startExtended(writer, stockpiles.ToList, &.{ user, idValue(t.list), idValue(t.pile) }),
        };
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.failure == null);
        const step = job.query.receive(frame) catch |err| return job.fail(err);
        switch (step) {
            .pending => return .pending,
            .row => |row| {
                var fields = row;
                job.takeRow(&fields) catch |err| return job.fail(err);
                job.rows += 1;
                return .pending;
            },
            .done => |outcome| {
                if (outcome.sqlstate) |sqlstate| {
                    job.done = true;
                    job.sqlstate = sqlstate;
                    job.failure = error.QueryRefused;
                    return .{ .done = outcome.status };
                }
                if (job.nextPhase()) |next| {
                    job.phase = next;
                    job.query = job.startPhase(writer) catch |err| return job.fail(err);
                    return .pending;
                }
                job.done = true;
                assert(job.rows <= piles_max + 1 + characters_max + things_max + lists_max + found_max + 1);
                return .{ .done = outcome.status };
            },
        }
    }

    /// A stockpile's page reads on only when the stockpile is the person's.
    fn nextPhase(job: *const Job) ?Phase {
        assert(job.phase == .first or job.action == .pile);
        assert(job.phase != .found or job.find_len > 0);
        if (job.action != .pile or job.head == null) return null;
        return switch (job.phase) {
            .first => .characters,
            .characters => .things,
            .things => .lists,
            .lists => if (job.find_len > 0) .found else null,
            .found => null,
        };
    }

    fn startPhase(job: *Job, writer: *wire.Writer) Error!query.Query {
        assert(job.action == .pile and job.head != null);
        assert(job.phase != .first);
        const user = idValue(job.user);
        const pile = idValue(job.action.pile.pile);
        return switch (job.phase) {
            .first => unreachable,
            .characters => query.startExtended(writer, stockpiles.Characters, &.{ user, pile }),
            .things => query.startExtended(writer, stockpiles.Things, &.{ user, pile }),
            .lists => query.startExtended(writer, shopping.Lists, &.{user}),
            .found => query.startExtended(writer, stockpiles.Find, &.{.{ .text = job.findSlice() }}),
        };
    }

    pub fn takeRow(job: *Job, row: *query.Row) Error!void {
        assert(job.rows <= piles_max + 1 + characters_max + things_max + lists_max + found_max + 1);
        assert(!job.done);
        switch (job.action) {
            .index, .pick => return job.takePile(row),
            .pile => return switch (job.phase) {
                .first => job.takeHead(row),
                .characters => job.takeCharacter(row),
                .things => job.takeThing(row),
                .lists => job.takeList(row),
                .found => job.takeFound(row),
            },
            .make => {
                if (job.rows > 0) return error.RowsTooMany;
                job.number = try intOf(try row.field(), -1, std.math.maxInt(i64));
                if (job.number == 0) return error.ValueInvalid;
            },
            .rename, .delete, .place, .alerts, .characters, .thing, .remove => {
                if (job.rows > 0) return error.RowsTooMany;
                job.number = try intOf(try row.field(), 0, 1);
            },
            .paste, .add, .from_list, .to_list => {
                if (job.rows > 0) return error.RowsTooMany;
                return job.takeAdded(row);
            },
        }
    }

    fn takePile(job: *Job, row: *query.Row) Error!void {
        assert(job.action == .index or job.action == .pick);
        assert(job.piles_count <= piles_max);
        if (job.piles_count == piles_max) return error.RowsTooMany;
        const id = try intOf(try row.field(), 1, std.math.maxInt(i64));
        const name = try nameOf(try row.field());
        const place = try optionalOf(try row.field(), 1, std.math.maxInt(i64));
        const alerts = try boolOf(try row.field());
        const things = try intOf(try row.field(), 0, things_max);
        const short = try intOf(try row.field(), 0, things);
        // Oldest first, as the statement orders them.
        if (job.piles_count > 0 and job.piles[job.piles_count - 1].id >= id) return error.ValueInvalid;
        const pile = &job.piles[job.piles_count];
        pile.* = .{ .id = @intCast(id), .place = place, .alerts = alerts, .things = @intCast(things), .short = @intCast(short), .name = .{} };
        pile.name.set(name);
        job.piles_count += 1;
    }

    fn takeHead(job: *Job, row: *query.Row) Error!void {
        assert(job.action == .pile and job.phase == .first);
        if (job.head != null) return error.RowsTooMany;
        const name = try nameOf(try row.field());
        const place = try optionalOf(try row.field(), 1, std.math.maxInt(i64));
        const every = try boolOf(try row.field());
        const alerts = try boolOf(try row.field());
        job.head = .{ .place = place, .every = every, .alerts = alerts, .name = .{} };
        job.head.?.name.set(name);
        assert(job.head != null);
    }

    fn takeCharacter(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .characters);
        assert(job.characters_count <= characters_max);
        if (job.characters_count == characters_max) return error.RowsTooMany;
        const id = try intOf(try row.field(), 1, std.math.maxInt(i64));
        const name = try textOf(try row.field(), eve_name_size_max);
        const counts = try boolOf(try row.field());
        const character = &job.characters[job.characters_count];
        character.* = .{ .id = @intCast(id), .counts = counts, .name = .{} };
        character.name.set(name);
        job.characters_count += 1;
    }

    fn takeThing(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .things);
        assert(job.things_count <= things_max);
        if (job.things_count == things_max) return error.RowsTooMany;
        const type_id = try intOf(try row.field(), 1, shopping.type_id_max);
        const name = try textOf(try row.field(), eve_name_size_max);
        const wanted = try intOf(try row.field(), 1, quantity_max);
        const low = try optionalOf(try row.field(), 1, wanted - 1);
        const held = try intOf(try row.field(), 0, quantity_max + 1);
        const coming = try intOf(try row.field(), 0, quantity_max + 1);
        const ends_at = try optionalOf(try row.field(), 0, std.math.maxInt(i64));
        const told = try boolOf(try row.field());
        assert(row.taken == stockpiles.Things.column_types.len);
        const thing = &job.things[job.things_count];
        thing.* = .{
            .type_id = @intCast(type_id),
            .wanted = @intCast(wanted),
            .low = low,
            .held = @intCast(held),
            .coming = @intCast(coming),
            .ends_at = if (ends_at) |at| @intCast(at) else null,
            .told = told,
            .name = .{},
        };
        thing.name.set(name);
        job.things_count += 1;
    }

    fn takeList(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .lists);
        assert(job.lists_count <= lists_max);
        if (job.lists_count == lists_max) return error.RowsTooMany;
        const id = try intOf(try row.field(), 1, std.math.maxInt(i64));
        const name = try nameOf(try row.field());
        _ = try intOf(try row.field(), 0, shopping.things_max);
        const list = &job.lists[job.lists_count];
        list.* = .{ .id = @intCast(id), .name = .{} };
        list.name.set(name);
        job.lists_count += 1;
    }

    fn takeFound(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .found);
        assert(job.found_count <= found_max);
        const type_id = try intOf(try row.field(), 1, shopping.type_id_max);
        const name = try textOf(try row.field(), eve_name_size_max);
        // The one row past the limit says only that more matched.
        if (job.found_count == found_max) {
            if (job.found_more) return error.RowsTooMany;
            job.found_more = true;
            return;
        }
        const found = &job.found[job.found_count];
        found.* = .{ .type_id = @intCast(type_id), .name = .{} };
        found.name.set(name);
        job.found_count += 1;
    }

    fn takeAdded(job: *Job, row: *query.Row) Error!void {
        assert(job.action == .paste or job.action == .add or job.action == .from_list or job.action == .to_list);
        assert(job.sent_count <= adds_max);
        // An add from a list or of what is short sends no lines of its own.
        const by_lines = job.action == .paste or job.action == .add;
        const room: i64 = if (job.action == .to_list) shopping.things_max else things_max;
        const after = try intOf(try row.field(), @backingInt(shopping.Refusal.not_owner), room);
        const put = try intOf(try row.field(), 0, if (by_lines) job.sent_count else room);
        const unmatched = try row.field() orelse return error.ValueInvalid;
        job.unmatched = try unmatchedOf(unmatched, if (by_lines) job.sent_count else 0);
        const refusal: ?shopping.Refusal = if (after < 0) std.enums.fromInt(shopping.Refusal, after) orelse return error.ValueInvalid else null;
        // A refused add puts nothing, and every thing put is held after it.
        if (refusal != null and put != 0) return error.ValueInvalid;
        if (refusal == null and after < put) return error.ValueInvalid;
        job.added = .{ .after = after, .put = @intCast(put), .refusal = refusal };
    }

    fn fail(job: *Job, err: Error) error{ExchangeFailed} {
        assert(job.failure == null);
        assert(!job.done);
        job.failure = err;
        job.done = true;
        return error.ExchangeFailed;
    }

    pub fn wantsSlice(job: *const Job) []const shopping.Want {
        assert(job.wants_count <= adds_max);
        assert(job.wants_count == 0 or job.action == .add or job.action == .pick);
        return job.wants[0..job.wants_count];
    }

    pub fn pilesSlice(job: *const Job) []const Pile {
        assert(job.piles_count <= piles_max);
        assert(job.piles_count == 0 or job.action == .index or job.action == .pick);
        return job.piles[0..job.piles_count];
    }

    pub fn charactersSlice(job: *const Job) []const Character {
        assert(job.characters_count <= characters_max);
        assert(job.characters_count == 0 or job.action == .pile);
        return job.characters[0..job.characters_count];
    }

    pub fn thingsSlice(job: *const Job) []const Thing {
        assert(job.things_count <= things_max);
        assert(job.things_count == 0 or job.action == .pile);
        return job.things[0..job.things_count];
    }

    pub fn listsSlice(job: *const Job) []const List {
        assert(job.lists_count <= lists_max);
        assert(job.lists_count == 0 or job.action == .pile);
        return job.lists[0..job.lists_count];
    }

    pub fn foundSlice(job: *const Job) []const Found {
        assert(job.found_count <= found_max);
        assert(job.found_count == 0 or job.find_len > 0);
        return job.found[0..job.found_count];
    }

    /// The paste's line that the sent line at `place` came from.
    pub fn sentLine(job: *const Job, place: u16) *const paste_mod.Line {
        assert(job.action == .paste);
        assert(place < job.sent_count);
        return &job.paste.lines[job.sent[place]];
    }
};

fn idValue(id: u64) query.Value {
    assert(id >= 1);
    assert(id <= std.math.maxInt(i64));
    return .{ .int8 = @intCast(id) };
}

fn typeValue(type_id: u32) query.Value {
    assert(type_id >= 1);
    assert(type_id <= shopping.type_id_max);
    return .{ .int4 = @intCast(type_id) };
}

fn amountValue(amount: u64) query.Value {
    assert(amount >= 1);
    assert(amount <= quantity_max);
    return .{ .int8 = @intCast(amount) };
}

fn intOf(field: ?[]const u8, min: i64, max: i64) Error!i64 {
    // A bound read back (a wanted of 1 leaves no room for a lower level) may be empty.
    if (min > max) return error.ValueInvalid;
    assert(min >= std.math.minInt(i64) + 2);
    const bytes = field orelse return error.ValueInvalid;
    const value = query.decodeInt(i64, bytes) catch return error.ValueInvalid;
    if (value < min or value > max) return error.ValueInvalid;
    assert(bytes.len == @sizeOf(i64));
    return value;
}

/// A number from `min` to `max`, or NULL.
fn optionalOf(field: ?[]const u8, min: i64, max: i64) Error!?u64 {
    assert(min >= 0);
    const bytes = field orelse return null;
    const value = try intOf(bytes, min, max);
    assert(bytes.len == @sizeOf(i64));
    return @intCast(value);
}

fn boolOf(field: ?[]const u8) Error!bool {
    const bytes = field orelse return error.ValueInvalid;
    const value = query.decodeBool(bytes) catch return error.ValueInvalid;
    assert(bytes.len == 1);
    return value;
}

/// A stockpile's or list's name read back: within its limit, with no control bytes, as
/// its CHECK says.
fn nameOf(field: ?[]const u8) Error![]const u8 {
    const name = try textOf(field, name_size_max);
    if (name.len == 0) return error.ValueInvalid;
    if (stockpiles.hasControl(name)) return error.ValueInvalid;
    assert(name.ptr == field.?.ptr);
    assert(name.len == field.?.len);
    return name;
}

/// Text read back: at most `size` bytes of UTF-8, possibly empty.
fn textOf(field: ?[]const u8, size: u32) Error![]const u8 {
    assert(size > 0);
    const text = field orelse return error.ValueInvalid;
    if (text.len > size or !std.unicode.utf8ValidateSlice(text)) return error.ValueInvalid;
    assert(text.ptr == field.?.ptr);
    return text;
}

/// The unmatched lines an add answered: numbers from 1 to `sent`, rising, by commas.
fn unmatchedOf(text: []const u8, sent: u16) Error!std.StaticBitSet(adds_max) {
    assert(sent <= adds_max);
    var set: std.StaticBitSet(adds_max) = .empty;
    if (text.len == 0) return set;
    if (text.len > shopping.types_size_max) return error.ValueInvalid;
    var last: u32 = 0;
    var parts = std.mem.splitScalar(u8, text, ',');
    var count: u32 = 0;
    while (parts.next()) |part| : (count += 1) {
        if (count == sent) return error.ValueInvalid;
        if (part.len == 0 or part.len > 5 or part[0] == '0') return error.ValueInvalid;
        for (part) |digit| if (digit < '0' or digit > '9') return error.ValueInvalid;
        const number = std.fmt.parseInt(u32, part, 10) catch return error.ValueInvalid;
        if (number <= last or number > sent) return error.ValueInvalid;
        set.set(number - 1);
        last = number;
    }
    assert(set.count() == count);
    return set;
}

// ---- Tests -------------------------------------------------------------------------------

test "stockpiles page: the unmatched lines read back rise, within what was sent" {
    const set = try unmatchedOf("1,3,10", 10);
    try testing.expectEqual(@as(usize, 3), set.count());
    try testing.expect(set.isSet(0) and set.isSet(2) and set.isSet(9) and !set.isSet(1));
    try testing.expectEqual(@as(usize, 0), (try unmatchedOf("", 0)).count());
    // A number twice, falling, past what was sent, zero, led by 0, empty or not a number.
    for ([_][]const u8{ "2,2", "3,1", "11", "0", "01", "1,,2", "1,x", "1," }) |text| {
        try testing.expectError(error.ValueInvalid, unmatchedOf(text, 10));
    }
    try testing.expectError(error.ValueInvalid, unmatchedOf("1", 0));
}

const testing = std.testing;

/// A field of a test row: an int8, a bool, text, or NULL.
const Field = union(enum) { int: i64, yes: bool, text: []const u8, none };

/// Hands `job` one row of `fields`, as the backend would send it.
fn feed(job: *Job, fields: []const Field) Error!void {
    assert(fields.len >= 1 and fields.len <= stockpiles.Things.column_types.len);
    assert(!job.done);
    var bytes: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    writer.writeInt(i16, @intCast(fields.len), .big) catch unreachable;
    for (fields) |field| switch (field) {
        .int => |value| {
            writer.writeInt(i32, 8, .big) catch unreachable;
            writer.writeInt(i64, value, .big) catch unreachable;
        },
        .yes => |value| {
            writer.writeInt(i32, 1, .big) catch unreachable;
            writer.writeByte(@intFromBool(value)) catch unreachable;
        },
        .text => |value| {
            writer.writeInt(i32, @intCast(value.len), .big) catch unreachable;
            writer.writeAll(value) catch unreachable;
        },
        .none => writer.writeInt(i32, -1, .big) catch unreachable,
    };
    var row: query.Row = .{ .reader = .init(writer.buffered()), .columns = @intCast(fields.len) };
    _ = try row.reader.int16();
    try job.takeRow(&row);
    job.rows += 1;
}

test "stockpiles page: stockpiles land in order, and each bad row is refused by name" {
    const job = try testing.allocator.create(Job);
    defer testing.allocator.destroy(job);
    try job.init(5, .index);
    try feed(job, &.{ .{ .int = 3 }, .{ .text = "Doctrine" }, .none, .{ .yes = true }, .{ .int = 4 }, .{ .int = 1 } });
    try feed(job, &.{ .{ .int = 8 }, .{ .text = "Fuel" }, .{ .int = 60003760 }, .{ .yes = false }, .{ .int = 200 }, .{ .int = 0 } });
    try testing.expectEqual(@as(usize, 2), job.pilesSlice().len);
    try testing.expectEqualStrings("Fuel", job.pilesSlice()[1].name.slice());
    try testing.expectEqual(@as(?u64, 60003760), job.pilesSlice()[1].place);
    const bad = [_][6]Field{
        // Out of order, a bad name, too many things, more short than things, a bad place.
        .{ .{ .int = 8 }, .{ .text = "x" }, .none, .{ .yes = true }, .{ .int = 0 }, .{ .int = 0 } },
        .{ .{ .int = 9 }, .{ .text = "a\tb" }, .none, .{ .yes = true }, .{ .int = 0 }, .{ .int = 0 } },
        .{ .{ .int = 9 }, .{ .text = "" }, .none, .{ .yes = true }, .{ .int = 0 }, .{ .int = 0 } },
        .{ .{ .int = 9 }, .{ .text = "x" }, .none, .{ .yes = true }, .{ .int = 201 }, .{ .int = 0 } },
        .{ .{ .int = 9 }, .{ .text = "x" }, .none, .{ .yes = true }, .{ .int = 2 }, .{ .int = 3 } },
        .{ .{ .int = 9 }, .{ .text = "x" }, .{ .int = 0 }, .{ .yes = true }, .{ .int = 0 }, .{ .int = 0 } },
        .{ .{ .int = 9 }, .{ .text = "x" }, .none, .none, .{ .int = 0 }, .{ .int = 0 } },
    };
    for (&bad) |*fields| try testing.expectError(error.ValueInvalid, feed(job, fields));
    // One stockpile past the limit is a fault, never dropped.
    job.piles_count = piles_max;
    try testing.expectError(error.RowsTooMany, feed(job, &.{ .{ .int = 900 }, .{ .text = "x" }, .none, .{ .yes = true }, .{ .int = 0 }, .{ .int = 0 } }));
}

test "stockpiles page: a stockpile's page reads on only when it is the person's" {
    const job = try testing.allocator.create(Job);
    defer testing.allocator.destroy(job);
    try job.init(5, .{ .pile = .{ .pile = 3, .find = "" } });
    // No head: another person's stockpile, and nothing more is read.
    try testing.expectEqual(@as(?Phase, null), job.nextPhase());
    try feed(job, &.{ .{ .text = "Doctrine" }, .none, .{ .yes = false }, .{ .yes = true } });
    try testing.expectEqual(@as(?Phase, .characters), job.nextPhase());
    try testing.expectError(error.RowsTooMany, feed(job, &.{ .{ .text = "Doctrine" }, .none, .{ .yes = false }, .{ .yes = true } }));
    job.phase = .lists;
    try testing.expectEqual(@as(?Phase, null), job.nextPhase());
    try job.init(5, .{ .pile = .{ .pile = 3, .find = "trit" } });
    try testing.expectEqualStrings("trit", job.findSlice());
    try feed(job, &.{ .{ .text = "Doctrine" }, .{ .int = 60003760 }, .{ .yes = true }, .{ .yes = false } });
    job.phase = .lists;
    try testing.expectEqual(@as(?Phase, .found), job.nextPhase());
    job.phase = .found;
    for (0..found_max) |at| try feed(job, &.{ .{ .int = @intCast(at + 1) }, .{ .text = "Tritanium" } });
    try testing.expect(!job.found_more);
    try feed(job, &.{ .{ .int = 99 }, .{ .text = "Tritanium" } });
    try testing.expect(job.found_more and job.foundSlice().len == found_max);
    try testing.expectError(error.RowsTooMany, feed(job, &.{ .{ .int = 99 }, .{ .text = "Tritanium" } }));
}

test "stockpiles page: things are checked column by column" {
    const job = try testing.allocator.create(Job);
    defer testing.allocator.destroy(job);
    try job.init(5, .{ .pile = .{ .pile = 3, .find = "" } });
    try feed(job, &.{ .{ .text = "Doctrine" }, .none, .{ .yes = true }, .{ .yes = true } });
    job.phase = .things;
    try feed(job, &.{ .{ .int = 34 }, .{ .text = "Tritanium" }, .{ .int = 1000 }, .{ .int = 100 }, .{ .int = 600 }, .{ .int = 50 }, .{ .int = 1767225600 }, .{ .yes = false } });
    try feed(job, &.{ .{ .int = 99 }, .{ .text = "" }, .{ .int = 1 }, .none, .{ .int = 1_000_000_000_001 }, .{ .int = 0 }, .none, .{ .yes = true } });
    const things = job.thingsSlice();
    try testing.expectEqual(@as(u64, 400), things[0].short());
    try testing.expectEqual(@as(u64, 0), things[1].short());
    try testing.expectEqual(@as(?i64, 1767225600), things[0].ends_at);
    const bad = [_][8]Field{
        .{ .{ .int = 0 }, .{ .text = "x" }, .{ .int = 1 }, .none, .{ .int = 0 }, .{ .int = 0 }, .none, .{ .yes = false } },
        .{ .{ .int = 34 }, .none, .{ .int = 1 }, .none, .{ .int = 0 }, .{ .int = 0 }, .none, .{ .yes = false } },
        .{ .{ .int = 34 }, .{ .text = "x" }, .{ .int = 0 }, .none, .{ .int = 0 }, .{ .int = 0 }, .none, .{ .yes = false } },
        // A lower level at or past what is wanted, or of 0.
        .{ .{ .int = 34 }, .{ .text = "x" }, .{ .int = 5 }, .{ .int = 5 }, .{ .int = 0 }, .{ .int = 0 }, .none, .{ .yes = false } },
        .{ .{ .int = 34 }, .{ .text = "x" }, .{ .int = 5 }, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 }, .none, .{ .yes = false } },
        .{ .{ .int = 34 }, .{ .text = "x" }, .{ .int = 1 }, .none, .{ .int = 1_000_000_000_002 }, .{ .int = 0 }, .none, .{ .yes = false } },
        .{ .{ .int = 34 }, .{ .text = "x" }, .{ .int = 1 }, .none, .{ .int = 0 }, .{ .int = -1 }, .none, .{ .yes = false } },
        .{ .{ .int = 34 }, .{ .text = "x" }, .{ .int = 1 }, .none, .{ .int = 0 }, .{ .int = 0 }, .{ .int = -1 }, .{ .yes = false } },
        .{ .{ .int = 34 }, .{ .text = "\xff" }, .{ .int = 1 }, .none, .{ .int = 0 }, .{ .int = 0 }, .none, .{ .yes = false } },
    };
    for (&bad) |*fields| try testing.expectError(error.ValueInvalid, feed(job, fields));
    // A lower level of one is fine below a wanted of two; none is fine below a wanted of one.
    try feed(job, &.{ .{ .int = 35 }, .{ .text = "Pyerite" }, .{ .int = 2 }, .{ .int = 1 }, .{ .int = 0 }, .{ .int = 0 }, .none, .{ .yes = false } });
    job.things_count = things_max;
    try testing.expectError(error.RowsTooMany, feed(job, &bad[0]));
}

test "stockpiles page: a form's answer is bounded by what its statement gives" {
    const job = try testing.allocator.create(Job);
    defer testing.allocator.destroy(job);
    try job.init(5, .{ .make = "Fuel" });
    try testing.expectEqualStrings("Fuel", job.name.slice());
    try testing.expectError(error.ValueInvalid, feed(job, &.{.{ .int = -2 }}));
    try testing.expectError(error.ValueInvalid, feed(job, &.{.{ .int = 0 }}));
    try feed(job, &.{.{ .int = -1 }});
    try testing.expectEqual(@as(?i64, -1), job.number);
    try testing.expectError(error.RowsTooMany, feed(job, &.{.{ .int = 7 }}));
    try job.init(5, .{ .alerts = .{ .pile = 3, .on = true } });
    try testing.expectError(error.ValueInvalid, feed(job, &.{.{ .int = 2 }}));
    try feed(job, &.{.{ .int = 1 }});
    try job.init(5, .{ .characters = .{ .pile = 3, .every = false, .ids = "90000001,90000002" } });
    try testing.expectEqualStrings("90000001,90000002", job.ids[0..job.ids_len]);
    try testing.expectEqual(@as(?u64, 3), job.action.pileOf());
    try testing.expectEqual(@as(?u64, null), Action.pileOf(.index));
}

test "stockpiles page: an add's answer is bounded by its lines, or by the room of where it went" {
    const job = try testing.allocator.create(Job);
    defer testing.allocator.destroy(job);
    try job.init(5, .{ .paste = .{ .pile = 3, .text = "Tritanium\t10\nNothing 4\n" } });
    var names: [shopping.names_size_max]u8 = undefined;
    _ = try shopping.addNamedParameters(5, 3, job.textSlice(), &job.paste, &names, &job.amounts, &job.sent, &job.sent_count);
    try testing.expectEqual(@as(u16, 2), job.sent_count);
    try testing.expectError(error.ValueInvalid, feed(job, &.{ .{ .int = 201 }, .{ .int = 1 }, .{ .text = "2" } }));
    try testing.expectError(error.ValueInvalid, feed(job, &.{ .{ .int = 7 }, .{ .int = 3 }, .{ .text = "" } }));
    try feed(job, &.{ .{ .int = 7 }, .{ .int = 1 }, .{ .text = "2" } });
    try testing.expect(job.unmatched.isSet(1));
    try testing.expectEqualStrings("Nothing", job.paste.nameOf(job.textSlice(), job.sentLine(1)));
    // From a list: no lines of its own, so none can be unmatched.
    try job.init(5, .{ .from_list = .{ .pile = 3, .list = 4 } });
    try testing.expectError(error.ValueInvalid, feed(job, &.{ .{ .int = 7 }, .{ .int = 7 }, .{ .text = "1" } }));
    try feed(job, &.{ .{ .int = 200 }, .{ .int = 200 }, .{ .text = "" } });
    // What is short goes to a list, whose room is a list's.
    try job.init(5, .{ .to_list = .{ .pile = 3, .list = 4 } });
    try feed(job, &.{ .{ .int = 500 }, .{ .int = 200 }, .{ .text = "" } });
    try job.init(5, .{ .to_list = .{ .pile = 3, .list = 4 } });
    try testing.expectError(error.ValueInvalid, feed(job, &.{ .{ .int = -1 }, .{ .int = 1 }, .{ .text = "" } }));
    try feed(job, &.{ .{ .int = -2 }, .{ .int = 0 }, .{ .text = "" } });
    try testing.expectEqual(shopping.Refusal.not_owner, job.added.?.refusal.?);
}
