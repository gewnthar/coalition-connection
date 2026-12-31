//! A choice on the characters page (roadmap core 36, part 2): one Postgres job that runs
//! `ChooseMain`, `RemoveCharacter` or `SetLabel` for a user and the character they picked,
//! `RemoveAccess` (features.zig) for the character whose token they remove, or
//! `SetFeatures` for the features they chose.
//!
//! Job:
//!   Run the one statement and keep the name it returns: for `make_main`, the new main's,
//!   which the caller writes into the user's session; for `remove`, the removed
//!   character's; for `set_label`, the labelled character's; for `remove_access`, the
//!   character's, token or not; for `set_features`, the user's main's. A character the statement
//!   can't act on (not the user's, or for `remove` their main) returns no row and changes nothing; the job then ends with `chosen` false,
//!   not an error, since the request named a character it can't act on. A refused
//!   statement ends the job at the ReadyForQuery that follows, so the connection stays in
//!   use.
//!
//! Inputs:
//!   The action, the user the request's session names and the character the request names
//!   (and for `set_label`, the label it names, already checked);
//!   the backend's answers, one message at a time (the name read back is untrusted: parsed
//!   with a named error).
//!
//! Outputs:
//!   Once the job ends well, `chosen`, and the character's name when it is true. On any
//!   failure, `failure` (and `sqlstate` for a refused statement) says why.
//!
//! Like the list job (list.zig), the job is a driver `Exchange` whose context is this
//! struct: it must stay where it is until the driver hands back its end.

const std = @import("std");
const assert = std.debug.assert;
const users = @import("root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const features = @import("features.zig");
const training = @import("training.zig");

const UserId = users.UserId;

pub const Error = users.Error || query.Error || error{
    /// The statement returned more than its one row.
    RowsTooMany,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

/// What a choice does to the character it names.
pub const Action = enum(u8) {
    /// Make it the user's main (`ChooseMain`).
    make_main,
    /// Remove it from the user, unless it is their main (`RemoveCharacter`).
    remove,
    /// Set or clear its label (`SetLabel`).
    set_label,
    /// Delete its stored token (`RemoveAccess`).
    remove_access,
    /// Make the user's chosen features a set (`SetFeatures`); names no character.
    set_features,
    /// Add a goal to its training plan (training.zig `AddPlan`).
    plan_add,
    /// Take a level, and what needs it, out of its training plan (`RemovePlan`).
    plan_remove,
};

pub const Choose = struct {
    action: Action,
    user: UserId,
    character: u64,
    /// For `set_label`, the label it sets; empty clears it.
    label: users.label.Label = .{},
    /// For `set_features`, the set it makes the user's.
    features: features.Set = 0,
    /// For `plan_add`, the goal and the lists its statement sends; for `plan_remove`, the
    /// level.
    plan: training.Ask = .{},
    plan_lists: training.Lists = .{},
    plan_seed: training.Seed = .{ .skill = 0, .level = 0 },
    query: query.Query = undefined,
    name: [users.name_size_max]u8 = undefined,
    name_len: u8 = 0,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    /// A choice of main or a removal; `initLabel` makes a label's.
    pub fn init(action: Action, user: UserId, character: u64) Choose {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(character > 0 and character <= std.math.maxInt(i64));
        assert(action != .set_label and action != .set_features);
        assert(action != .plan_add and action != .plan_remove);
        return .{ .action = action, .user = user, .character = character };
    }

    /// Sets `choose` up in place to add `ask`'s goal to the character's training plan:
    /// the goal and its lists are too large to return by value.
    pub fn initPlanAdd(choose: *Choose, user: UserId, character: u32, ask: *const training.Ask) void {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(character > 0 and ask.len >= 1 and ask.len <= training.seeds_max);
        choose.* = .{ .action = .plan_add, .user = user, .character = character };
        choose.plan = ask.*;
        assert(choose.plan.len == ask.len);
    }

    /// A job that takes `seed`, and what needs it, out of the character's training plan.
    pub fn initPlanRemove(user: UserId, character: u32, seed: training.Seed) Choose {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(character > 0 and seed.skill > 0 and seed.level >= 1 and seed.level <= 5);
        return .{ .action = .plan_remove, .user = user, .character = character, .plan_seed = seed };
    }

    /// A job that makes `user`'s chosen features `set`.
    pub fn initFeatures(user: UserId, set: features.Set) Choose {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(set & ~features.known == 0);
        return .{ .action = .set_features, .user = user, .character = 0, .features = set };
    }

    /// A job that sets the character's label to `label`, or clears it when empty.
    pub fn initLabel(user: UserId, character: u64, label: *const users.label.Label) Choose {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(character > 0 and character <= std.math.maxInt(i64));
        assert(label.len <= users.label.size_max);
        return .{ .action = .set_label, .user = user, .character = character, .label = label.* };
    }

    /// The job to submit. `self` must stay put until the driver ends it.
    pub fn exchange(self: *Choose) driver.Exchange {
        assert(!self.done and self.name_len == 0);
        assert(self.failure == null);
        return .{ .context = self, .start = start, .receive = receive };
    }

    /// Whether the statement acted: the character was the user's and is now their main, or
    /// was an alt of theirs and is now removed; once the job ended well.
    pub fn chosen(self: *const Choose) bool {
        assert(self.done and self.failure == null);
        assert(self.name_len <= users.name_size_max);
        return self.name_len > 0;
    }

    /// The character's name, once `chosen`: the new main's, or the removed character's.
    pub fn nameSlice(self: *const Choose) []const u8 {
        assert(self.chosen());
        assert(self.name_len <= users.name_size_max);
        return self.name[0..self.name_len];
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *Choose = @ptrCast(@alignCast(context));
        assert(!self.done and self.name_len == 0);
        self.query = self.startQuery(writer) catch |err| return self.fail(err);
        assert(self.query.state == .awaiting_parse);
        assert(writer.written().len > 0);
    }

    /// Writes the action's statement; the label's parameter points into `self`, which
    /// stays put while the writer holds it.
    fn startQuery(self: *Choose, writer: *wire.Writer) Error!query.Query {
        assert(!self.done and self.name_len == 0);
        assert(self.action == .set_label or self.label.len == 0);
        assert(self.action == .set_features or self.features == 0);
        if (self.action == .set_label) {
            const parameters = try users.labelParameters(self.user, self.character, &self.label);
            return query.startExtended(writer, users.SetLabel, &parameters);
        }
        if (self.action == .set_features) {
            const parameters = try features.setParameters(self.user, self.features);
            return query.startExtended(writer, features.SetFeatures, &parameters);
        }
        if (self.action == .plan_add) {
            const parameters = training.addParameters(self.user, @intCast(self.character), &self.plan, &self.plan_lists);
            return query.startExtended(writer, training.AddPlan, &parameters);
        }
        if (self.action == .plan_remove) {
            const parameters = training.removeParameters(self.user, @intCast(self.character), self.plan_seed);
            return query.startExtended(writer, training.RemovePlan, &parameters);
        }
        const parameters = try users.chooseParameters(self.user, self.character);
        return switch (self.action) {
            .make_main => query.startExtended(writer, users.ChooseMain, &parameters),
            .remove => query.startExtended(writer, users.RemoveCharacter, &parameters),
            .remove_access => query.startExtended(writer, features.RemoveAccess, &parameters),
            .set_label, .set_features, .plan_add, .plan_remove => unreachable,
        };
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const self: *Choose = @ptrCast(@alignCast(context));
        assert(!self.done and self.failure == null);
        assert(self.query.state != .done); // The driver hands nothing on after the end.
        _ = writer; // One statement: nothing more to send.
        const step = self.query.receive(frame) catch |err| return self.fail(err);
        switch (step) {
            .pending => return .pending,
            .row => |row| {
                var fields = row;
                self.takeRow(&fields) catch |err| return self.fail(err);
                return .pending;
            },
            .done => |outcome| {
                self.done = true;
                if (outcome.sqlstate) |sqlstate| {
                    // The statement ended in the protocol: the connection stays usable.
                    self.sqlstate = sqlstate;
                    self.failure = error.QueryRefused;
                }
                return .{ .done = outcome.status };
            },
        }
    }

    fn takeRow(self: *Choose, row: *query.Row) Error!void {
        assert(!self.done);
        assert(self.name_len <= users.name_size_max);
        if (self.name_len > 0) return error.RowsTooMany;
        const name = try users.decodeName(try row.field());
        @memcpy(self.name[0..name.len], name);
        self.name_len = @intCast(name.len);
        assert(self.name_len > 0);
    }

    fn fail(self: *Choose, err: Error) error{ExchangeFailed} {
        assert(self.failure == null);
        assert(!self.done);
        self.failure = err;
        return error.ExchangeFailed;
    }
};

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const stand_in = @import("../pg/stand_in.zig");

const options: stand_in.Options = .{ .user = "app", .database = "coalition", .password = "pencil" };

/// Runs `job` against a logged-in stand-in holding `store`.
fn runJob(store: *stand_in.Users, job: *Choose) error{ExchangeFailed}!void {
    var schema: u32 = 0;
    var server = stand_in.StandIn.init(options, &schema);
    server.state = .ready;
    server.users = store;
    var sent: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&sent);
    const exchange = job.exchange();
    try exchange.start(exchange.context, &writer);
    var answer: [1024]u8 = undefined;
    var output: stand_in.Output = .{ .buffer = &answer };
    const taken = server.feed(writer.written(), &output) catch unreachable;
    assert(taken == writer.written().len);
    var position: u32 = 0;
    while (position < output.length) {
        const frame = wire.decodeFrame(answer[position..output.length]) catch unreachable;
        position += @intCast(frame.consumed);
        const step = try exchange.receive(exchange.context, frame, &writer);
        if (step == .done) return assert(position == output.length);
    }
    unreachable; // The stand-in answers every statement to its ReadyForQuery.
}

test "choose: one of the user's characters becomes their main, and its name comes back" {
    var store: stand_in.Users = .{};
    const user = store.newUser(90000001).?;
    try testing.expect(store.link(90000001, user, "h", "Ann Bee"));
    try testing.expect(store.link(90000002, user, "h", "Bob Cee"));
    var job: Choose = .init(.make_main, @intCast(user), 90000002);
    try runJob(&store, &job);
    try testing.expect(job.chosen());
    try testing.expectEqualStrings("Bob Cee", job.nameSlice());
    try testing.expectEqual(@as(i64, 90000002), store.userRow(user).?.main);
    // Choosing the main again changes nothing and names it.
    var again: Choose = .init(.make_main, @intCast(user), 90000002);
    try runJob(&store, &again);
    try testing.expectEqualStrings("Bob Cee", again.nameSlice());
}

test "choose: another user's character, or none, changes nothing" {
    var store: stand_in.Users = .{};
    const user = store.newUser(90000001).?;
    try testing.expect(store.link(90000001, user, "h", "Ann Bee"));
    const other = store.newUser(90000003).?;
    try testing.expect(store.link(90000003, other, "h", "Cid Dee"));
    for ([_]u64{ 90000003, 90000009 }) |character| {
        var job: Choose = .init(.make_main, @intCast(user), character);
        try runJob(&store, &job);
        try testing.expect(job.done and job.failure == null);
        try testing.expect(!job.chosen());
        try testing.expectEqual(@as(i64, 90000001), store.userRow(user).?.main);
        try testing.expectEqual(@as(i64, 90000003), store.userRow(other).?.main);
    }
    // A user Postgres doesn't hold chooses nothing either.
    var gone: Choose = .init(.make_main, @intCast(other + 1), 90000001);
    try runJob(&store, &gone);
    try testing.expect(!gone.chosen());
}

test "choose: a refused statement ends the job with its SQLSTATE" {
    var store: stand_in.Users = .{};
    store.refuse_choose = true;
    var job: Choose = .init(.make_main, 7, 90000001);
    try runJob(&store, &job);
    try testing.expect(job.done);
    try testing.expectEqual(@as(?Error, error.QueryRefused), job.failure);
    try testing.expectEqualStrings("57014", &job.sqlstate.?);
}

test "choose: removing an alt deletes it and its token, and names it" {
    var store: stand_in.Users = .{};
    const user = store.newUser(90000001).?;
    try testing.expect(store.link(90000001, user, "h", "Ann Bee"));
    try testing.expect(store.link(90000002, user, "h", "Bob Cee"));
    store.plantToken(90000002);
    try testing.expectEqual(@as(u32, 1), store.tokenCount());
    var job: Choose = .init(.remove, @intCast(user), 90000002);
    try runJob(&store, &job);
    try testing.expect(job.chosen());
    try testing.expectEqualStrings("Bob Cee", job.nameSlice());
    try testing.expect(store.characterRow(90000002) == null);
    try testing.expectEqual(@as(u32, 0), store.tokenCount());
    try testing.expectEqual(@as(i64, 90000001), store.userRow(user).?.main);
    try testing.expectEqual(@as(u32, 1), store.countOf(user));
}

test "choose: the main, another user's character, or none, is never removed" {
    var store: stand_in.Users = .{};
    const user = store.newUser(90000001).?;
    try testing.expect(store.link(90000001, user, "h", "Ann Bee"));
    try testing.expect(store.link(90000002, user, "h", "Bob Cee"));
    const other = store.newUser(90000003).?;
    try testing.expect(store.link(90000003, other, "h", "Cid Dee"));
    for ([_]u64{ 90000001, 90000003, 90000009 }) |character| {
        var job: Choose = .init(.remove, @intCast(user), character);
        try runJob(&store, &job);
        try testing.expect(job.done and job.failure == null);
        try testing.expect(!job.chosen());
        try testing.expectEqual(@as(u32, 2), store.countOf(user));
        try testing.expectEqual(@as(u32, 1), store.countOf(other));
        try testing.expectEqual(@as(i64, 90000001), store.userRow(user).?.main);
    }
    // With no main (as an old unlink left it), nothing is removed either.
    store.userRow(user).?.main = 0;
    var none: Choose = .init(.remove, @intCast(user), 90000002);
    try runJob(&store, &none);
    try testing.expect(!none.chosen());
    try testing.expectEqual(@as(u32, 2), store.countOf(user));
    // A refused removal ends the job with its SQLSTATE.
    store.refuse_remove = true;
    var refused: Choose = .init(.remove, @intCast(user), 90000002);
    try runJob(&store, &refused);
    try testing.expectEqual(@as(?Error, error.QueryRefused), refused.failure);
    try testing.expectEqual(@as(u32, 2), store.countOf(user));
}

test "choose: a label is set on one of the user's characters, and an empty one clears it" {
    var store: stand_in.Users = .{};
    const user = store.newUser(90000001).?;
    try testing.expect(store.link(90000001, user, "h", "Ann Bee"));
    try testing.expect(store.link(90000002, user, "h", "Bob Cee"));
    const account = try users.label.parse("Account 3");
    var job: Choose = .initLabel(@intCast(user), 90000002, &account);
    try runJob(&store, &job);
    try testing.expect(job.chosen());
    try testing.expectEqualStrings("Bob Cee", job.nameSlice());
    try testing.expectEqualStrings("Account 3", store.characterRow(90000002).?.labelSlice().?);
    try testing.expect(store.characterRow(90000001).?.labelSlice() == null);
    // The main takes a label too, and the main stays.
    var main: Choose = .initLabel(@intCast(user), 90000001, &account);
    try runJob(&store, &main);
    try testing.expect(main.chosen());
    try testing.expectEqual(@as(i64, 90000001), store.userRow(user).?.main);
    const none = try users.label.parse("");
    var clear: Choose = .initLabel(@intCast(user), 90000002, &none);
    try runJob(&store, &clear);
    try testing.expect(clear.chosen());
    try testing.expect(store.characterRow(90000002).?.labelSlice() == null);
    try testing.expectEqualStrings("Account 3", store.characterRow(90000001).?.labelSlice().?);
}

test "choose: a label goes with its character, so one removed and linked again has none" {
    var store: stand_in.Users = .{};
    const user = store.newUser(90000001).?;
    try testing.expect(store.link(90000001, user, "h", "Ann Bee"));
    try testing.expect(store.link(90000002, user, "h", "Bob Cee"));
    const account = try users.label.parse("Account 3");
    var job: Choose = .initLabel(@intCast(user), 90000002, &account);
    try runJob(&store, &job);
    try testing.expectEqualStrings("Account 3", store.characterRow(90000002).?.labelSlice().?);
    var remove: Choose = .init(.remove, @intCast(user), 90000002);
    try runJob(&store, &remove);
    try testing.expect(remove.chosen());
    try testing.expect(store.link(90000002, user, "h", "Bob Cee"));
    try testing.expect(store.characterRow(90000002).?.labelSlice() == null);
}

test "choose: a label on another user's character, or none, changes nothing" {
    var store: stand_in.Users = .{};
    const user = store.newUser(90000001).?;
    try testing.expect(store.link(90000001, user, "h", "Ann Bee"));
    const other = store.newUser(90000003).?;
    try testing.expect(store.link(90000003, other, "h", "Cid Dee"));
    const account = try users.label.parse("Account 3");
    for ([_]u64{ 90000003, 90000009 }) |character| {
        var job: Choose = .initLabel(@intCast(user), character, &account);
        try runJob(&store, &job);
        try testing.expect(job.done and job.failure == null);
        try testing.expect(!job.chosen());
    }
    try testing.expect(store.characterRow(90000003).?.labelSlice() == null);
    // A refused statement ends the job with its SQLSTATE, the label unchanged.
    store.refuse_label = true;
    var refused: Choose = .initLabel(@intCast(user), 90000001, &account);
    try runJob(&store, &refused);
    try testing.expectEqual(@as(?Error, error.QueryRefused), refused.failure);
    try testing.expect(store.characterRow(90000001).?.labelSlice() == null);
}

test "choose: a second row, or a name EVE can't give, fails the job" {
    var job: Choose = .init(.make_main, 7, 90000001);
    var bytes: [64]u8 = undefined;
    var row = testRow(&bytes, "Ann Bee");
    try job.takeRow(&row);
    var second = testRow(&bytes, "Bob Cee");
    try testing.expectError(error.RowsTooMany, job.takeRow(&second));
    try testing.expectEqualStrings("Ann Bee", job.name[0..job.name_len]);
    var fresh: Choose = .init(.make_main, 7, 90000001);
    var bad = testRow(&bytes, " Bad");
    try testing.expectError(error.NameInvalid, fresh.takeRow(&bad));
    try testing.expectEqual(@as(u8, 0), fresh.name_len);
}

/// A DataRow's body with the one text column, as `query.Row` reads it.
fn testRow(buffer: *[64]u8, name: []const u8) query.Row {
    assert(name.len + 6 <= buffer.len);
    std.mem.writeInt(i16, buffer[0..2], 1, .big);
    std.mem.writeInt(i32, buffer[2..6], @intCast(name.len), .big);
    @memcpy(buffer[6..][0..name.len], name);
    return .{ .reader = .{ .body = buffer[0 .. 6 + name.len], .position = 2 }, .columns = 1 };
}
