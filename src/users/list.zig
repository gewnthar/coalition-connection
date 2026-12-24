//! Reading a user's characters for their page (roadmap core 36, part 2): one Postgres job
//! that runs `ListCharacters` for a user and keeps its rows.
//!
//! Job:
//!   Run the one statement and copy each row it returns: the character's ID, its name,
//!   whether it is the user's main, and its label. Postgres sorts them: the main first,
//!   then the rest grouped by label (those with none last), each group by name. `order`
//!   then puts each group's names in the order the page asked for, the main still first
//!   and the groups where they were.
//!
//!   A user with no characters (every one removed, or a session naming a user since
//!   deleted) gets an empty list, not an error: the page says so. A refused statement ends
//!   the job at the ReadyForQuery that follows, so the connection stays in use.
//!
//! Inputs:
//!   The user the request's session names; the backend's answers, one message at a time
//!   (rows read back are untrusted: parsed with named errors, and a user over the per-user
//!   limit or a main anywhere but first is an error, never an assertion).
//!
//! Outputs:
//!   `rows[0..count]` once the job ends well. On any failure, `failure` (and `sqlstate`
//!   for a refused statement) says why.
//!
//! Like the link job (link.zig), the job is a driver `Exchange` whose context is this
//! struct: it must stay where it is until the driver hands back its end.
//!
//! Limits (src/constants.zig):
//!   characters_per_user_max.

const std = @import("std");
const assert = std.debug.assert;
const users = @import("root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");

const UserId = users.UserId;
const Listed = users.Listed;
const rows_max = users.characters_per_user_max;

comptime {
    // The count and every index into the rows fit their types.
    assert(rows_max > 0 and rows_max <= std.math.maxInt(u16));
}

pub const Error = users.Error || query.Error || error{
    /// The user has more characters than one user may.
    RowsTooMany,
    /// A row says it is the main, but isn't first: two mains, or the rows out of order.
    MainUnexpected,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

/// How the page orders the names in each label group after the main.
pub const Order = enum(u8) { name_ascending, name_descending };

pub const List = struct {
    user: UserId,
    query: query.Query = undefined,
    rows: [rows_max]Listed = undefined,
    count: u32 = 0,
    /// The user's chosen features (features.zig), as every row carries them.
    features: u64 = 0,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    pub fn init(user: UserId) List {
        assert(user > 0);
        assert(user <= std.math.maxInt(i64)); // Users are numbered by Postgres's int8.
        return .{ .user = user };
    }

    /// The job to submit. `self` must stay put until the driver ends it.
    pub fn exchange(self: *List) driver.Exchange {
        assert(!self.done and self.count == 0);
        assert(self.failure == null);
        return .{ .context = self, .start = start, .receive = receive };
    }

    /// The rows read, once the job ended well.
    pub fn listed(self: *const List) []const Listed {
        assert(self.done and self.failure == null);
        assert(self.count <= rows_max);
        return self.rows[0..self.count];
    }

    /// Puts the names in each label group after the main in `order`. Postgres sent each
    /// group by name, ascending, so descending reverses each group in place.
    pub fn order(self: *List, wanted: Order) void {
        assert(self.done and self.failure == null);
        assert(self.count <= rows_max);
        if (wanted == .name_ascending) return;
        var group: u32 = if (self.count > 0 and self.rows[0].main) 1 else 0;
        const first = group;
        while (group < self.count) {
            var end = group + 1;
            while (end < self.count and self.rows[end].label.eql(&self.rows[group].label)) end += 1;
            std.mem.reverse(Listed, self.rows[group..end]);
            // The group ends at the list's end or where the label changes.
            assert(end == self.count or !self.rows[end].label.eql(&self.rows[end - 1].label));
            group = end;
        }
        // A main is only ever first (`takeRow`), so reversing the rest kept it there.
        for (self.rows[first..self.count]) |*row| assert(!row.main);
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *List = @ptrCast(@alignCast(context));
        assert(!self.done and self.count == 0);
        const parameters = users.listParameters(self.user) catch |err| return self.fail(err);
        self.query = query.startExtended(writer, users.ListCharacters, &parameters) catch |err| return self.fail(err);
        assert(self.query.state == .awaiting_parse);
        assert(writer.written().len > 0);
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const self: *List = @ptrCast(@alignCast(context));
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

    fn takeRow(self: *List, row: *query.Row) Error!void {
        assert(!self.done);
        assert(self.count <= rows_max);
        if (self.count == rows_max) return error.RowsTooMany;
        var listed_row = try users.decodeListed(try row.field(), try row.field(), try row.field(), try row.field());
        if (listed_row.main and self.count > 0) return error.MainUnexpected;
        listed_row.scopes = try users.decodeScopes(try row.field());
        const set = try users.decodeFeatures(try row.field());
        // The statement reads the set once for every row.
        if (self.count > 0 and set != self.features) return error.FeaturesInvalid;
        self.features = set;
        self.rows[self.count] = listed_row;
        self.count += 1;
        assert(!self.rows[self.count - 1].main or self.count == 1);
    }

    fn fail(self: *List, err: Error) error{ExchangeFailed} {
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
fn runJob(store: *stand_in.Users, job: *List) error{ExchangeFailed}!void {
    var schema: u32 = 0;
    var server = stand_in.StandIn.init(options, &schema);
    server.state = .ready;
    server.users = store;
    var sent: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&sent);
    const exchange = job.exchange();
    try exchange.start(exchange.context, &writer);
    var answer: [4096]u8 = undefined;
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

fn names(job: *const List, out: *[8][]const u8) []const []const u8 {
    assert(job.count <= out.len);
    for (job.listed(), 0..) |*row, at| out[at] = row.nameSlice();
    return out[0..job.count];
}

fn expectNames(job: *const List, want: []const []const u8) !void {
    var buffer: [8][]const u8 = undefined;
    const got = names(job, &buffer);
    try testing.expectEqual(want.len, got.len);
    for (want, got) |expected, actual| try testing.expectEqualStrings(expected, actual);
}

test "list: the main first, then the rest by name, either way" {
    var store: stand_in.Users = .{};
    const user = store.newUser(90000003).?;
    try testing.expect(store.link(90000001, user, "h", "Cid Dee"));
    try testing.expect(store.link(90000002, user, "h", "Ann Bee"));
    try testing.expect(store.link(90000003, user, "h", "Moe Main"));
    try testing.expect(store.link(90000004, user, "h", "Bob Cee"));
    // Another user's characters never show.
    const other = store.newUser(90000005).?;
    try testing.expect(store.link(90000005, other, "h", "Aaa Other"));

    var job: List = .init(@intCast(user));
    try runJob(&store, &job);
    try expectNames(&job, &.{ "Moe Main", "Ann Bee", "Bob Cee", "Cid Dee" });
    try testing.expect(job.listed()[0].main);
    try testing.expectEqual(@as(u64, 90000003), job.listed()[0].id);
    for (job.listed()[1..]) |row| try testing.expect(!row.main);
    job.order(.name_ascending);
    try expectNames(&job, &.{ "Moe Main", "Ann Bee", "Bob Cee", "Cid Dee" });
    job.order(.name_descending);
    try expectNames(&job, &.{ "Moe Main", "Cid Dee", "Bob Cee", "Ann Bee" });
}

test "list: a user with no main sorts every character by name, and one with none lists nothing" {
    var store: stand_in.Users = .{};
    const user = store.newUser(90000001).?;
    try testing.expect(store.link(90000002, user, "h", "Bob Cee"));
    try testing.expect(store.link(90000001, user, "h", "Ann Bee"));
    store.userRow(user).?.main = 0;
    var job: List = .init(@intCast(user));
    try runJob(&store, &job);
    try expectNames(&job, &.{ "Ann Bee", "Bob Cee" });
    // With no main first, descending reverses them all.
    job.order(.name_descending);
    try expectNames(&job, &.{ "Bob Cee", "Ann Bee" });

    var empty: List = .init(@intCast(user + 1));
    try runJob(&store, &empty);
    try testing.expectEqual(@as(usize, 0), empty.listed().len);
    empty.order(.name_descending);
    try testing.expectEqual(@as(usize, 0), empty.listed().len);
}

test "list: groups by label, those with none last, and descending reverses each group's names" {
    var store: stand_in.Users = .{};
    const user = store.newUser(90000009).?;
    try testing.expect(store.link(90000001, user, "h", "Ann Bee"));
    try testing.expect(store.link(90000002, user, "h", "Bob Cee"));
    try testing.expect(store.link(90000003, user, "h", "Cid Dee"));
    try testing.expect(store.link(90000004, user, "h", "Dan Eff"));
    try testing.expect(store.link(90000005, user, "h", "Eve Gee"));
    try testing.expect(store.link(90000009, user, "h", "Zed Main"));
    store.setLabel(90000004, "Account 1");
    store.setLabel(90000001, "Account 2");
    store.setLabel(90000005, "Account 1");
    // The main's label doesn't move it from the top.
    store.setLabel(90000009, "Account 2");
    var job: List = .init(@intCast(user));
    try runJob(&store, &job);
    try expectNames(&job, &.{ "Zed Main", "Dan Eff", "Eve Gee", "Ann Bee", "Bob Cee", "Cid Dee" });
    try testing.expectEqualStrings("Account 2", job.listed()[0].label.slice());
    try testing.expectEqualStrings("Account 1", job.listed()[1].label.slice());
    try testing.expectEqual(@as(u8, 0), job.listed()[5].label.len);
    job.order(.name_descending);
    try expectNames(&job, &.{ "Zed Main", "Eve Gee", "Dan Eff", "Ann Bee", "Cid Dee", "Bob Cee" });
}

test "list: a refused statement ends the job with its SQLSTATE, keeping the connection" {
    var store: stand_in.Users = .{};
    var job: List = .init(7);
    store.refuse_list = true;
    try runJob(&store, &job);
    try testing.expect(job.done);
    try testing.expectEqual(@as(?Error, error.QueryRefused), job.failure);
    try testing.expectEqualStrings("57014", &job.sqlstate.?);
}

test "list: rows past the limit, a bad row, or a main out of place fail the job" {
    var job: List = .init(7);
    var row_bytes: [128]u8 = undefined;
    const Case = struct { id: i64, name: []const u8, main: u8, want: ?Error };
    const cases = [_]Case{
        .{ .id = 1, .name = "Ann Bee", .main = 0, .want = null },
        .{ .id = 2, .name = "Bob Cee", .main = 1, .want = error.MainUnexpected },
    };
    for (cases) |case| {
        var row = testRow(&row_bytes, case.id, case.name, case.main, null);
        if (case.want) |err| {
            try testing.expectError(err, job.takeRow(&row));
        } else {
            try job.takeRow(&row);
        }
    }
    var bad = testRow(&row_bytes, 3, " Bad", 0, null);
    try testing.expectError(error.NameInvalid, job.takeRow(&bad));
    var bad_label = testRow(&row_bytes, 3, "Cid Dee", 0, " Account");
    try testing.expectError(error.LabelInvalid, job.takeRow(&bad_label));
    try testing.expectEqual(@as(u32, 1), job.count);
    job.count = rows_max;
    var over = testRow(&row_bytes, 4, "Dee Eff", 0, null);
    try testing.expectError(error.RowsTooMany, job.takeRow(&over));
    // A main first is taken.
    var fresh: List = .init(7);
    var main = testRow(&row_bytes, 5, "Moe Main", 1, null);
    try fresh.takeRow(&main);
    try testing.expect(fresh.rows[0].main);
}

test "list: each row's token scopes are kept, and the user's features must match on every row" {
    var job: List = .init(7);
    var row_bytes: [128]u8 = undefined;
    var first = testRowWith(&row_bytes, 1, "Ann Bee", 1, null, 0b11, 0b10);
    try job.takeRow(&first);
    var second = testRowWith(&row_bytes, 2, "Bob Cee", 0, null, 0, 0b10);
    try job.takeRow(&second);
    try testing.expectEqual(@as(u64, 0b11), job.rows[0].scopes);
    try testing.expectEqual(@as(u64, 0), job.rows[1].scopes);
    try testing.expectEqual(@as(u64, 0b10), job.features);
    var other = testRowWith(&row_bytes, 3, "Cid Dee", 0, null, 0, 0);
    try testing.expectError(error.FeaturesInvalid, job.takeRow(&other));
    var unknown = testRowWith(&row_bytes, 3, "Cid Dee", 0, null, 0, 0b1000);
    try testing.expectError(error.FeaturesInvalid, job.takeRow(&unknown));
    var negative = testRowWith(&row_bytes, 3, "Cid Dee", 0, null, -1, 0b10);
    try testing.expectError(error.ScopesInvalid, job.takeRow(&negative));
    try testing.expectEqual(@as(u32, 2), job.count);
}

/// A DataRow's body with the six columns, as `query.Row` reads it; a null label is NULL,
/// and the token's scopes and the user's features are 0.
fn testRow(buffer: *[128]u8, id: i64, name: []const u8, main: u8, label: ?[]const u8) query.Row {
    return testRowWith(buffer, id, name, main, label, 0, 0);
}

fn testRowWith(buffer: *[128]u8, id: i64, name: []const u8, main: u8, label: ?[]const u8, scopes: i64, set: i64) query.Row {
    const label_len: usize = if (label) |text| text.len else 0;
    assert(name.len + label_len + 51 <= buffer.len);
    var at: usize = 0;
    std.mem.writeInt(i16, buffer[at..][0..2], 6, .big);
    at += 2;
    std.mem.writeInt(i32, buffer[at..][0..4], 8, .big);
    std.mem.writeInt(i64, buffer[at + 4 ..][0..8], id, .big);
    at += 12;
    std.mem.writeInt(i32, buffer[at..][0..4], @intCast(name.len), .big);
    @memcpy(buffer[at + 4 ..][0..name.len], name);
    at += 4 + name.len;
    std.mem.writeInt(i32, buffer[at..][0..4], 1, .big);
    buffer[at + 4] = main;
    at += 5;
    if (label) |text| {
        std.mem.writeInt(i32, buffer[at..][0..4], @intCast(text.len), .big);
        @memcpy(buffer[at + 4 ..][0..text.len], text);
        at += 4 + text.len;
    } else {
        std.mem.writeInt(i32, buffer[at..][0..4], -1, .big);
        at += 4;
    }
    for ([_]i64{ scopes, set }) |value| {
        std.mem.writeInt(i32, buffer[at..][0..4], 8, .big);
        std.mem.writeInt(i64, buffer[at + 4 ..][0..8], value, .big);
        at += 12;
    }
    return .{ .reader = .{ .body = buffer[0..at], .position = 2 }, .columns = 6 };
}
