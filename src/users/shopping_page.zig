//! The shopping lists pages' jobs (roadmap core 94): their reads, and each form's one
//! statement (src/users/shopping.zig).
//!
//! Job:
//!   A job runs for the session's user, never a field of the request. The lists page reads
//!   the person's lists (`shopping.Lists`). A list's page reads them too, for the list's
//!   name, and then, when the list is the person's, its things (`shopping.Things`). Each
//!   form runs one statement: make, copy, rename or delete a list, set a thing's amount,
//!   take it off, or add things by type or from a pasted list. A paste is read here
//!   (src/users/shopping_paste.zig) and kept in the job, so its lines can be shown back:
//!   those that can't be read and those that name nothing known.
//!
//! Inputs:
//!   The action and its checked fields; the backend's answers. Rows read back are
//!   untrusted: each column is checked with a named error.
//!
//! Outputs:
//!   The rows, or the action's answer, once the job ends well; `failure` otherwise.
//!
//! Limits (src/constants.zig): shopping_lists_max, shopping_things_max,
//! shopping_paste_size_max, shopping_paste_lines_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("root.zig");
const shopping = @import("shopping.zig");
const paste_mod = @import("shopping_paste.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");

pub const lists_max = shopping.lists_max;
pub const things_max = shopping.things_max;
pub const name_size_max = shopping.name_size_max;
pub const thing_name_size_max = constants.sde_name_size_max;
pub const adds_max = shopping.adds_max;
pub const paste_size_max = paste_mod.paste_size_max;
/// m³ of one thing in millionths, at most: the statement gives none past 1e9 m³.
pub const volume_max: i64 = 1_000_000_000 * 1_000_000;

comptime {
    assert(lists_max <= std.math.maxInt(u8) and things_max <= std.math.maxInt(u16));
    assert(adds_max <= std.math.maxInt(u16) and name_size_max <= std.math.maxInt(u8));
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

pub const List = struct {
    id: u64,
    things: u16,
    name_len: u8,
    name: [name_size_max]u8,

    pub fn nameSlice(list: *const List) []const u8 {
        assert(list.name_len >= 1 and list.name_len <= name_size_max);
        assert(list.id >= 1);
        return list.name[0..list.name_len];
    }
};

pub const Thing = struct {
    type_id: u32,
    quantity: u64,
    held: u64,
    /// One's packaged m³ in millionths, and EVE's average price of one in cents.
    volume: ?u64,
    price: ?u64,
    name_len: u8,
    name: [thing_name_size_max]u8,

    pub fn nameSlice(thing: *const Thing) []const u8 {
        assert(thing.name_len <= thing_name_size_max);
        assert(thing.type_id >= 1);
        return thing.name[0..thing.name_len];
    }
};

pub const Action = union(enum) {
    index,
    /// List `id`'s page.
    list: u64,
    make: []const u8,
    copy: struct { list: u64, name: []const u8 },
    rename: struct { list: u64, name: []const u8 },
    delete: u64,
    amount: struct { list: u64, type_id: u32, quantity: u64 },
    remove: struct { list: u64, type_id: u32 },
    /// A pasted list, as the form sent it.
    paste: struct { list: u64, text: []const u8 },
    add: struct { list: u64, wants: []const shopping.Want },
    /// Things another page sent, to be added to a list the person picks: their lists.
    pick: []const shopping.Want,
};

/// What an add answered: the things the list then holds, or a refusal; how many rows were
/// put; and which of the sent lines matched nothing.
pub const Added = struct {
    after: i64,
    put: u16,
    refusal: ?shopping.Refusal,
};

const Phase = enum(u8) { lists, things };

pub const Job = struct {
    user: users.UserId,
    action: Action,
    phase: Phase = .lists,
    /// The name an action binds, copied so the request's buffer may go.
    name_len: u8 = 0,
    name: [name_size_max]u8 = undefined,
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
    lists: [lists_max]List = undefined,
    lists_count: u32 = 0,
    things: [things_max]Thing = undefined,
    things_count: u32 = 0,
    /// A form's answer: a list's ID or -1 or -2, or how many rows changed.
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
        const name: []const u8 = switch (action) {
            .make => |n| n,
            .copy => |c| c.name,
            .rename => |r| r.name,
            else => "",
        };
        assert(name.len <= name_size_max);
        @memcpy(job.name[0..name.len], name);
        job.name_len = @intCast(name.len);
        switch (action) {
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

    pub fn nameSlice(job: *const Job) []const u8 {
        assert(job.name_len <= name_size_max);
        assert(job.user > 0);
        return job.name[0..job.name_len];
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
        assert(job.user > 0 and job.phase == .lists);
        const user: query.Value = .{ .int8 = @intCast(job.user) };
        const name: query.Value = .{ .text = job.name[0..job.name_len] };
        assert(job.name_len <= name_size_max);
        return switch (job.action) {
            .index, .list, .pick => query.startExtended(writer, shopping.Lists, &.{user}),
            .make => query.startExtended(writer, shopping.Make, &.{ user, name }),
            .copy => |c| query.startExtended(writer, shopping.Copy, &.{ user, idValue(c.list), name }),
            .rename => |r| query.startExtended(writer, shopping.Rename, &.{ user, idValue(r.list), name }),
            .delete => |list| query.startExtended(writer, shopping.Delete, &.{ user, idValue(list) }),
            .amount => |a| query.startExtended(writer, shopping.SetAmount, &.{ user, idValue(a.list), .{ .int4 = @intCast(a.type_id) }, .{ .int8 = @intCast(a.quantity) } }),
            .remove => |r| query.startExtended(writer, shopping.Remove, &.{ user, idValue(r.list), .{ .int4 = @intCast(r.type_id) } }),
            .paste => |p| {
                const parameters = try shopping.addNamedParameters(job.user, p.list, job.text[0..job.text_len], &job.paste, &job.names, &job.amounts, &job.sent, &job.sent_count);
                return query.startExtended(writer, shopping.AddNamed, &parameters);
            },
            .add => |a| {
                const parameters = try shopping.addTypesParameters(job.user, a.list, job.wants[0..job.wants_count], &job.types, &job.amounts);
                job.sent_count = job.wants_count;
                return query.startExtended(writer, shopping.AddTypes, &parameters);
            },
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
                // A list's page: its things next, when the list is the person's.
                if (job.action == .list and job.phase == .lists and job.listOf(job.action.list) != null) {
                    job.phase = .things;
                    const parameters = [_]?query.Value{ idValue(job.user), idValue(job.action.list), .{ .bool = true } };
                    job.query = query.startExtended(writer, shopping.Things, &parameters) catch |err| return job.fail(err);
                    return .pending;
                }
                job.done = true;
                assert(job.rows <= lists_max + things_max);
                return .{ .done = outcome.status };
            },
        }
    }

    pub fn takeRow(job: *Job, row: *query.Row) Error!void {
        assert(job.rows <= lists_max + things_max + 1);
        assert(!job.done);
        switch (job.action) {
            .index, .list, .pick => return if (job.phase == .lists) job.takeList(row) else job.takeThing(row),
            .make, .copy => {
                if (job.rows > 0) return error.RowsTooMany;
                job.number = try intOf(try row.field(), @backingInt(shopping.Refusal.not_owner), std.math.maxInt(i64));
                if (job.number == 0) return error.ValueInvalid;
                if (job.action == .make and job.number == @backingInt(shopping.Refusal.not_owner)) return error.ValueInvalid;
            },
            .rename, .delete, .amount, .remove => {
                if (job.rows > 0) return error.RowsTooMany;
                job.number = try intOf(try row.field(), 0, 1);
            },
            .paste, .add => {
                if (job.rows > 0) return error.RowsTooMany;
                return job.takeAdded(row);
            },
        }
    }

    fn takeList(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .lists);
        assert(job.lists_count <= lists_max);
        if (job.lists_count == lists_max) return error.RowsTooMany;
        const id = try intOf(try row.field(), 1, std.math.maxInt(i64));
        const name = try nameOf(try row.field());
        const count = try intOf(try row.field(), 0, things_max);
        // Oldest first, as the statement orders them.
        if (job.lists_count > 0 and job.lists[job.lists_count - 1].id >= id) return error.ValueInvalid;
        const list = &job.lists[job.lists_count];
        list.* = .{ .id = @intCast(id), .things = @intCast(count), .name_len = @intCast(name.len), .name = undefined };
        @memcpy(list.name[0..name.len], name);
        job.lists_count += 1;
    }

    fn takeThing(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .things);
        assert(job.things_count <= things_max);
        if (job.things_count == things_max) return error.RowsTooMany;
        const type_id = try intOf(try row.field(), 1, shopping.type_id_max);
        const name = try row.field() orelse return error.ValueInvalid;
        if (name.len > thing_name_size_max or !std.unicode.utf8ValidateSlice(name)) return error.ValueInvalid;
        const quantity = try intOf(try row.field(), 1, @intCast(shopping.quantity_max));
        const held = try intOf(try row.field(), 0, std.math.maxInt(i64));
        const volume = try optionalOf(try row.field(), volume_max);
        const price = try optionalOf(try row.field(), std.math.maxInt(i64));
        assert(row.taken == shopping.Things.column_types.len);
        const thing = &job.things[job.things_count];
        thing.* = .{
            .type_id = @intCast(type_id),
            .quantity = @intCast(quantity),
            .held = @intCast(held),
            .volume = volume,
            .price = price,
            .name_len = @intCast(name.len),
            .name = undefined,
        };
        @memcpy(thing.name[0..name.len], name);
        job.things_count += 1;
    }

    fn takeAdded(job: *Job, row: *query.Row) Error!void {
        assert(job.action == .paste or job.action == .add);
        assert(job.sent_count <= adds_max);
        const after = try intOf(try row.field(), @backingInt(shopping.Refusal.not_owner), things_max);
        const put = try intOf(try row.field(), 0, job.sent_count);
        const unmatched = try row.field() orelse return error.ValueInvalid;
        job.unmatched = try unmatchedOf(unmatched, job.sent_count);
        const refusal: ?shopping.Refusal = if (after < 0) std.enums.fromInt(shopping.Refusal, after) orelse return error.ValueInvalid else null;
        // A refused add puts nothing.
        if (refusal != null and put != 0) return error.ValueInvalid;
        // Every thing put is on the list after it.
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

    /// The things an add or a pick carries.
    pub fn wantsSlice(job: *const Job) []const shopping.Want {
        assert(job.wants_count <= adds_max);
        assert(job.wants_count == 0 or job.action == .add or job.action == .pick);
        return job.wants[0..job.wants_count];
    }

    pub fn listsSlice(job: *const Job) []const List {
        assert(job.lists_count <= lists_max);
        assert(job.action == .index or job.action == .list or job.action == .pick);
        return job.lists[0..job.lists_count];
    }

    pub fn thingsSlice(job: *const Job) []const Thing {
        assert(job.things_count <= things_max);
        assert(job.action == .list);
        return job.things[0..job.things_count];
    }

    /// The person's list `id` among those read, if it is theirs.
    pub fn listOf(job: *const Job, id: u64) ?*const List {
        assert(job.lists_count <= lists_max);
        assert(id >= 1);
        for (job.lists[0..job.lists_count]) |*list| {
            if (list.id == id) return list;
        }
        return null;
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

fn intOf(field: ?[]const u8, min: i64, max: i64) Error!i64 {
    assert(min <= max);
    const bytes = field orelse return error.ValueInvalid;
    const value = query.decodeInt(i64, bytes) catch return error.ValueInvalid;
    if (value < min or value > max) return error.ValueInvalid;
    return value;
}

/// A number from 0 to `max`, or NULL.
fn optionalOf(field: ?[]const u8, max: i64) Error!?u64 {
    assert(max > 0);
    const bytes = field orelse return null;
    const value = try intOf(bytes, 0, max);
    assert(value >= 0);
    return @intCast(value);
}

/// A list's name read back: within its limit, with no control bytes, as its CHECK says.
fn nameOf(field: ?[]const u8) Error![]const u8 {
    const name = field orelse return error.ValueInvalid;
    if (name.len == 0 or name.len > name_size_max) return error.ValueInvalid;
    for (name) |byte| if (byte < 0x20 or byte == 0x7f) return error.ValueInvalid;
    if (!std.unicode.utf8ValidateSlice(name)) return error.ValueInvalid;
    assert(name.ptr == field.?.ptr);
    assert(name.len == field.?.len);
    return name;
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

const testing = std.testing;

/// A field of a test row: an int8, or text, or NULL.
const Field = union(enum) { int: i64, text: []const u8, none };

/// Hands `job` one row of `fields`, as the backend would send it.
fn feed(job: *Job, fields: []const Field) Error!void {
    assert(fields.len >= 1 and fields.len <= shopping.Things.column_types.len);
    assert(!job.done);
    var bytes: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    writer.writeInt(i16, @intCast(fields.len), .big) catch unreachable;
    for (fields) |field| switch (field) {
        .int => |value| {
            writer.writeInt(i32, 8, .big) catch unreachable;
            writer.writeInt(i64, value, .big) catch unreachable;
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

test "shopping page: lists land in order, and each bad row is refused by name" {
    const job = try testing.allocator.create(Job);
    defer testing.allocator.destroy(job);
    try job.init(5, .index);
    try feed(job, &.{ .{ .int = 3 }, .{ .text = "Rorqual" }, .{ .int = 2 } });
    try feed(job, &.{ .{ .int = 8 }, .{ .text = "Fuel" }, .{ .int = 500 } });
    try testing.expectEqual(@as(usize, 2), job.listsSlice().len);
    try testing.expectEqualStrings("Fuel", job.listsSlice()[1].nameSlice());
    try testing.expectEqual(@as(u16, 500), job.listOf(8).?.things);
    try testing.expect(job.listOf(4) == null);
    // Out of order, a bad name, too many things.
    try testing.expectError(error.ValueInvalid, feed(job, &.{ .{ .int = 8 }, .{ .text = "x" }, .{ .int = 0 } }));
    try testing.expectError(error.ValueInvalid, feed(job, &.{ .{ .int = 9 }, .{ .text = "a\tb" }, .{ .int = 0 } }));
    try testing.expectError(error.ValueInvalid, feed(job, &.{ .{ .int = 9 }, .{ .text = "" }, .{ .int = 0 } }));
    try testing.expectError(error.ValueInvalid, feed(job, &.{ .{ .int = 9 }, .{ .text = "x" }, .{ .int = 501 } }));
    try testing.expectError(error.ValueInvalid, feed(job, &.{ .{ .int = 0 }, .{ .text = "x" }, .{ .int = 1 } }));
    // One list past the limit is a fault, never dropped.
    job.lists_count = lists_max;
    try testing.expectError(error.RowsTooMany, feed(job, &.{ .{ .int = 900 }, .{ .text = "x" }, .{ .int = 1 } }));
}

test "shopping page: things are checked column by column" {
    const job = try testing.allocator.create(Job);
    defer testing.allocator.destroy(job);
    try job.init(5, .{ .list = 3 });
    try feed(job, &.{ .{ .int = 3 }, .{ .text = "Rorqual" }, .{ .int = 2 } });
    job.phase = .things;
    try feed(job, &.{ .{ .int = 34 }, .{ .text = "Tritanium" }, .{ .int = 1000 }, .{ .int = 600 }, .{ .int = 10000 }, .{ .int = 450 } });
    try feed(job, &.{ .{ .int = 99 }, .{ .text = "" }, .{ .int = 1 }, .{ .int = 0 }, .none, .none });
    const things = job.thingsSlice();
    try testing.expectEqual(@as(?u64, 10000), things[0].volume);
    try testing.expectEqual(@as(?u64, null), things[1].price);
    try testing.expectEqualStrings("", things[1].nameSlice());
    const bad = [_][6]Field{
        .{ .{ .int = 0 }, .{ .text = "x" }, .{ .int = 1 }, .{ .int = 0 }, .none, .none },
        .{ .{ .int = 34 }, .none, .{ .int = 1 }, .{ .int = 0 }, .none, .none },
        .{ .{ .int = 34 }, .{ .text = "x" }, .{ .int = 0 }, .{ .int = 0 }, .none, .none },
        .{ .{ .int = 34 }, .{ .text = "x" }, .{ .int = 1_000_000_000_001 }, .{ .int = 0 }, .none, .none },
        .{ .{ .int = 34 }, .{ .text = "x" }, .{ .int = 1 }, .{ .int = -1 }, .none, .none },
        .{ .{ .int = 34 }, .{ .text = "x" }, .{ .int = 1 }, .{ .int = 0 }, .{ .int = volume_max + 1 }, .none },
        .{ .{ .int = 34 }, .{ .text = "x" }, .{ .int = 1 }, .{ .int = 0 }, .none, .{ .int = -5 } },
        .{ .{ .int = 34 }, .{ .text = "\xff" }, .{ .int = 1 }, .{ .int = 0 }, .none, .none },
    };
    for (&bad) |*fields| try testing.expectError(error.ValueInvalid, feed(job, fields));
    job.things_count = things_max;
    try testing.expectError(error.RowsTooMany, feed(job, &bad[0]));
}

test "shopping page: a form's answer is bounded by what its statement gives" {
    const job = try testing.allocator.create(Job);
    defer testing.allocator.destroy(job);
    try job.init(5, .{ .make = "Fuel" });
    try testing.expectEqualStrings("Fuel", job.nameSlice());
    try testing.expectError(error.ValueInvalid, feed(job, &.{.{ .int = -2 }}));
    try testing.expectError(error.ValueInvalid, feed(job, &.{.{ .int = 0 }}));
    try feed(job, &.{.{ .int = -1 }});
    try testing.expectEqual(@as(?i64, -1), job.number);
    try testing.expectError(error.RowsTooMany, feed(job, &.{.{ .int = 7 }}));
    try job.init(5, .{ .copy = .{ .list = 3, .name = "Fuel 2" } });
    try feed(job, &.{.{ .int = -2 }});
    try job.init(5, .{ .delete = 3 });
    try testing.expectError(error.ValueInvalid, feed(job, &.{.{ .int = 2 }}));
    try feed(job, &.{.{ .int = 1 }});
    try testing.expectEqual(@as(?i64, 1), job.number);
}

test "shopping page: a paste's answer maps its unmatched lines back" {
    const job = try testing.allocator.create(Job);
    defer testing.allocator.destroy(job);
    try job.init(5, .{ .paste = .{ .list = 3, .text = "Tritanium\t10\nbad\t1.5\nNothing 4\nPyerite x 3\n" } });
    var names: [shopping.names_size_max]u8 = undefined;
    _ = try shopping.addNamedParameters(5, 3, job.textSlice(), &job.paste, &names, &job.amounts, &job.sent, &job.sent_count);
    try testing.expectEqual(@as(u16, 3), job.sent_count);
    try feed(job, &.{ .{ .int = 7 }, .{ .int = 2 }, .{ .text = "2" } });
    try testing.expectEqual(@as(usize, 1), job.unmatched.count());
    try testing.expect(job.unmatched.isSet(1));
    try testing.expectEqualStrings("Nothing", job.paste.nameOf(job.textSlice(), job.sentLine(1)));
    // Past the sent lines, out of order, or a refusal that put rows.
    for ([_][]const u8{ "4", "2,1", "0", "02", "1,1", "x", "1,", ",1" }) |text| {
        try testing.expectError(error.ValueInvalid, unmatchedOf(text, 3));
    }
    job.rows = 0;
    try testing.expectError(error.ValueInvalid, feed(job, &.{ .{ .int = -1 }, .{ .int = 1 }, .{ .text = "" } }));
    job.rows = 0;
    try feed(job, &.{ .{ .int = -2 }, .{ .int = 0 }, .{ .text = "" } });
    try testing.expectEqual(shopping.Refusal.not_owner, job.added.?.refusal.?);
    try testing.expectError(error.PasteTooLong, job.init(5, .{ .paste = .{ .list = 3, .text = paste_mod.testRepeat("a", paste_size_max + 1) } }));
}
