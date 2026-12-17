//! Linking a login's character to its user (roadmap core 20, run by core 36, part 2): one
//! Postgres job that carries out `plan` for a checked character.
//!
//! Job:
//!   Read the character's row (`Find`), decide with `plan` what the login does, then run
//!   it on the same connection: `Unlink` when the character changed EVE accounts, then
//!   `CreateUser` or `LinkAlt`, or nothing when it is already the user's. Last, `NameMain`
//!   names the character the user's main when they have none and reads the main's name,
//!   which the session keeps. A character another user holds under the same owner ends
//!   the job with `elsewhere`, having changed nothing.
//!
//!   Each statement is its own implicit transaction, so a login that races this one ends
//!   in a refusal, never a wrong link (root.zig): the insert's unique key (SQLSTATE 23505)
//!   or an `Unlink` that finds its row changed. Either fails the job, and the login is
//!   answered with a retry. A refused statement or a missing row ends the job at the
//!   ReadyForQuery that follows, so the connection stays in use.
//!
//!   Two cases go on instead. A session that names a user Postgres doesn't hold (deleted,
//!   or a session from before users existed) makes `LinkAlt` break its foreign key
//!   (23503): the session names no one, so the character gets a user of its own
//!   (`CreateUser`). And `NameMain` finds no row when a racing login named the user's main
//!   after this statement's snapshot was taken: it runs once more, with a fresh snapshot.
//!
//! Inputs:
//!   The character a checked token names; the user the request's session names, if any;
//!   the backend's answers, one message at a time (rows read back are untrusted: parsed
//!   with named errors).
//!
//! Outputs:
//!   `result` once the job ends well: the user and their main's name, or `elsewhere`. On
//!   any failure, `failure` (and `sqlstate` for a refused statement) says why.
//!
//! Like the token sweep (src/tokens/sweep.zig), the job is a driver `Exchange` whose
//! context is this struct: it must stay where it is until the driver hands back its end,
//! and its values are copies, since the driver writes the first statement only when a
//! connection takes the job.

const std = @import("std");
const assert = std.debug.assert;
const users = @import("root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const jwt = @import("../sso/jwt.zig");

const UserId = users.UserId;

/// Statements one job runs at most: `Find`, `Unlink`, `LinkAlt` and then `CreateUser`
/// when the session's user is gone, and `NameMain` twice.
pub const statements_max: u32 = 6;

pub const Error = users.Error || query.Error || error{
    /// A statement returned more rows than it can.
    RowsTooMany,
    /// A statement that must return its row returned none: a racing login or a deleted
    /// user changed the rows since they were read.
    RowMissing,
    /// A row's user isn't the user the job links.
    UserUnexpected,
    /// Postgres refused a statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

pub const Phase = enum(u8) { finding, unlinking, creating, linking, naming, done };

pub const Linked = struct {
    user: UserId,
    name: [users.name_size_max]u8,
    name_len: u8,

    pub fn nameSlice(linked: *const Linked) []const u8 {
        assert(linked.name_len > 0 and linked.name_len <= users.name_size_max);
        assert(linked.user > 0);
        return linked.name[0..linked.name_len];
    }
};

pub const Result = union(enum) {
    /// The login is this user's, whose main is named.
    linked: Linked,
    /// Another user holds the character under the same owner: nothing changed.
    elsewhere,
};

pub const Link = struct {
    character: jwt.Character,
    session_user: ?UserId,
    phase: Phase = .finding,
    query: query.Query = undefined,
    /// The character's row, once `Find` read one.
    stored: ?users.Stored = null,
    plan: users.Plan = undefined,
    /// The user the login is for, once known.
    user: UserId = 0,
    name: [users.name_size_max]u8 = undefined,
    name_len: u8 = 0,
    /// Rows the current statement returned.
    rows: u32 = 0,
    statements: u32 = 0,
    /// `NameMain` already ran once and found no row.
    renamed: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,
    result: ?Result = null,

    pub fn init(character: *const jwt.Character, session_user: ?UserId) Link {
        assert(character.id > 0 and character.name_len > 0 and character.owner_hash_len > 0);
        assert(session_user == null or session_user.? > 0);
        return .{ .character = character.*, .session_user = session_user };
    }

    /// The job to submit. `self` must stay put until the driver ends it.
    pub fn exchange(self: *Link) driver.Exchange {
        assert(self.phase == .finding and self.statements == 0);
        assert(self.failure == null and self.result == null);
        return .{ .context = self, .start = start, .receive = receive };
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *Link = @ptrCast(@alignCast(context));
        assert(self.phase == .finding and self.statements == 0);
        self.write(writer) catch |err| return self.fail(err);
        assert(self.query.state == .awaiting_parse);
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const self: *Link = @ptrCast(@alignCast(context));
        assert(self.phase != .done and self.failure == null);
        const step = self.query.receive(frame) catch |err| return self.fail(err);
        switch (step) {
            .pending => return .pending,
            .row => |row| {
                var fields = row;
                self.takeRow(&fields) catch |err| return self.fail(err);
                return .pending;
            },
            .done => |outcome| {
                if (outcome.sqlstate) |sqlstate| return self.refused(sqlstate, outcome.status, writer);
                return self.advance(outcome.status, writer) catch |err| switch (err) {
                    // The statement ended well in the protocol: the connection stays usable.
                    error.RowMissing => return self.settleFailed(err, outcome.status),
                    else => return self.fail(err),
                };
            },
        }
    }

    /// Writes the current phase's statement.
    fn write(self: *Link, writer: *wire.Writer) Error!void {
        assert(self.statements < statements_max);
        assert(self.phase != .done);
        self.rows = 0;
        self.statements += 1;
        const character = &self.character;
        self.query = switch (self.phase) {
            .finding => try query.startExtended(writer, users.Find, &try users.findParameters(character)),
            .unlinking => try query.startExtended(writer, users.Unlink, &try users.unlinkParameters(character, &self.stored.?)),
            .creating => try query.startExtended(writer, users.CreateUser, &try users.createParameters(character)),
            .linking => try query.startExtended(writer, users.LinkAlt, &try users.linkParameters(character, self.user)),
            .naming => try query.startExtended(writer, users.NameMain, &try users.nameMainParameters(self.user, character)),
            .done => unreachable,
        };
        assert(writer.written().len > 0);
    }

    /// A statement Postgres refused. A session's user gone (`LinkAlt`'s foreign key) means
    /// the session names no one: the character gets a user of its own. Anything else ends
    /// the job at this ReadyForQuery.
    fn refused(self: *Link, sqlstate: [5]u8, status: query.TransactionStatus, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        assert(self.phase != .done and self.failure == null);
        self.sqlstate = sqlstate;
        const user_gone = self.phase == .linking and std.mem.eql(u8, &sqlstate, "23503");
        if (!user_gone or status != .idle) return self.settleFailed(error.QueryRefused, status);
        self.sqlstate = null;
        self.user = 0;
        self.phase = .creating;
        self.write(writer) catch |err| return self.fail(err);
        assert(self.statements <= statements_max);
        return .pending;
    }

    /// Ends the job with `err` at the ReadyForQuery whose status is `status`: the
    /// connection is in a known place, so the driver keeps it.
    fn settleFailed(self: *Link, err: Error, status: query.TransactionStatus) driver.Exchange.Step {
        assert(self.failure == null and self.result == null);
        assert(err == error.QueryRefused or err == error.RowMissing);
        self.failure = err;
        self.phase = .done;
        return .{ .done = status };
    }

    fn takeRow(self: *Link, row: *query.Row) Error!void {
        assert(self.phase != .done);
        if (self.rows == 1) return error.RowsTooMany;
        self.rows += 1;
        switch (self.phase) {
            .finding => self.stored = try users.decodeStored(try row.field(), try row.field()),
            .unlinking => {
                if (try users.decodeUserId(try row.field()) != self.stored.?.user) return error.UserUnexpected;
            },
            .creating => self.user = try users.decodeUserId(try row.field()),
            .linking => {
                if (try users.decodeUserId(try row.field()) != self.user) return error.UserUnexpected;
            },
            .naming => {
                const name = try users.decodeName(try row.field());
                @memcpy(self.name[0..name.len], name);
                self.name_len = @intCast(name.len);
            },
            .done => unreachable,
        }
        assert(self.phase != .naming or self.name_len > 0);
    }

    /// Moves on once a statement has ended: writes the next one, or ends the job.
    fn advance(self: *Link, status: query.TransactionStatus, writer: *wire.Writer) Error!driver.Exchange.Step {
        assert(self.rows <= 1);
        assert(self.phase != .done);
        switch (self.phase) {
            .finding => {
                self.plan = users.plan(&self.character, if (self.stored) |*row| row else null, self.session_user);
                if (self.plan.unlink) self.phase = .unlinking else self.act();
            },
            .unlinking => {
                if (self.rows == 0) return error.RowMissing;
                // The row is gone: the character is no one's, as `plan` already counted on.
                self.act();
            },
            .creating, .linking => {
                if (self.rows == 0) return error.RowMissing;
                self.phase = .naming;
            },
            .naming => {
                if (self.rows == 0 and !self.renamed) {
                    // A racing login named the main after this statement's snapshot.
                    self.renamed = true;
                    try self.write(writer);
                    return .pending;
                }
                if (self.rows == 0) return error.RowMissing;
                var linked: Linked = .{ .user = self.user, .name = undefined, .name_len = self.name_len };
                @memcpy(linked.name[0..self.name_len], self.name[0..self.name_len]);
                self.result = .{ .linked = linked };
                self.phase = .done;
            },
            .done => unreachable,
        }
        if (self.phase == .done) return .{ .done = status };
        try self.write(writer);
        return .pending;
    }

    /// Takes the plan's action, once no unlink is left to run.
    fn act(self: *Link) void {
        assert(self.phase == .finding or self.phase == .unlinking);
        assert(self.user == 0);
        switch (self.plan.action) {
            .existing => |user| {
                self.user = user;
                self.phase = .naming;
            },
            .create_user => self.phase = .creating,
            .link_alt => |user| {
                self.user = user;
                self.phase = .linking;
            },
            .linked_elsewhere => {
                self.result = .elsewhere;
                self.phase = .done;
            },
        }
        assert(self.phase != .finding and self.phase != .unlinking);
    }

    fn fail(self: *Link, err: Error) error{ExchangeFailed} {
        assert(self.failure == null);
        assert(self.result == null);
        self.failure = err;
        return error.ExchangeFailed;
    }
};

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const stand_in = @import("../pg/stand_in.zig");
const test_backend = @import("../tokens/test_backend.zig");

const options: stand_in.Options = .{ .user = "app", .database = "coalition", .password = "pencil" };

fn testCharacter(id: u64, name: []const u8, owner_hash: []const u8) jwt.Character {
    assert(id > 0 and name.len > 0 and owner_hash.len > 0);
    var character: jwt.Character = .{
        .id = id,
        .name = undefined,
        .name_len = @intCast(name.len),
        .owner_hash = undefined,
        .owner_hash_len = @intCast(owner_hash.len),
    };
    @memcpy(character.name[0..name.len], name);
    @memcpy(character.owner_hash[0..owner_hash.len], owner_hash);
    return character;
}

/// Runs `job` against a logged-in stand-in holding `store`, calling `between` once after
/// the first statement's answer, before the next statement is sent.
fn runJob(store: *stand_in.Users, job: *Link, between: ?*const fn (*stand_in.Users) void) error{ExchangeFailed}!void {
    var schema: u32 = 0;
    var server = stand_in.StandIn.init(options, &schema);
    server.state = .ready;
    server.users = store;
    var sent: [2048]u8 = undefined;
    var writer: wire.Writer = .init(&sent);
    const exchange = job.exchange();
    try exchange.start(exchange.context, &writer);
    var statement: u32 = 0;
    while (statement < statements_max) : (statement += 1) {
        if (statement == 1) if (between) |hook| hook(store);
        var answer: [2048]u8 = undefined;
        var output: stand_in.Output = .{ .buffer = &answer };
        const taken = server.feed(writer.written(), &output) catch unreachable;
        assert(taken == writer.written().len);
        writer = .init(&sent);
        var position: u32 = 0;
        while (position < output.length) {
            const frame = wire.decodeFrame(answer[position..output.length]) catch unreachable;
            position += @intCast(frame.consumed);
            const step = try exchange.receive(exchange.context, frame, &writer);
            if (step == .done) return assert(position == output.length);
        }
    }
    unreachable; // A job runs at most `statements_max` statements.
}

fn linkedOf(job: *const Link) !Linked {
    try testing.expect(job.failure == null);
    try testing.expectEqual(Phase.done, job.phase);
    return switch (job.result.?) {
        .linked => |linked| linked,
        .elsewhere => error.TestUnexpectedResult,
    };
}

fn logIn(store: *stand_in.Users, character: *const jwt.Character, session_user: ?UserId) !Link {
    var job: Link = .init(character, session_user);
    try runJob(store, &job, null);
    return job;
}

test "link: a first login makes a user, a second finds them, and an alt keeps the main" {
    var store: stand_in.Users = .{};
    const ann = testCharacter(90000001, "Ann Bee", "hashA");
    const cid = testCharacter(90000002, "Cid Dee", "hashC");
    var job = try logIn(&store, &ann, null);
    var linked = try linkedOf(&job);
    try testing.expectEqual(@as(UserId, 1), linked.user);
    try testing.expectEqualStrings("Ann Bee", linked.nameSlice());
    try testing.expectEqual(@as(u32, 3), job.statements);

    job = try logIn(&store, &ann, null);
    linked = try linkedOf(&job);
    try testing.expectEqual(@as(UserId, 1), linked.user);
    try testing.expectEqual(@as(u32, 2), job.statements);

    job = try logIn(&store, &cid, 1);
    linked = try linkedOf(&job);
    try testing.expectEqual(@as(UserId, 1), linked.user);
    try testing.expectEqualStrings("Ann Bee", linked.nameSlice());
    try testing.expectEqual(@as(u32, 2), store.countOf(1));

    // The alt alone, with no session, logs in as the same user, still named for the main.
    job = try logIn(&store, &cid, null);
    try testing.expectEqualStrings("Ann Bee", (try linkedOf(&job)).nameSlice());
}

test "link: a character another user holds is refused, changing nothing" {
    var store: stand_in.Users = .{};
    const ann = testCharacter(90000001, "Ann Bee", "hashA");
    const cid = testCharacter(90000002, "Cid Dee", "hashC");
    _ = try logIn(&store, &ann, null);
    _ = try logIn(&store, &cid, null);
    const job = try logIn(&store, &cid, 1);
    try testing.expectEqual(Result.elsewhere, job.result.?);
    try testing.expectEqual(@as(u32, 1), job.statements);
    try testing.expectEqual(@as(i64, 2), store.characterRow(90000002).?.user);
    try testing.expectEqual(@as(u32, 1), store.countOf(1));
}

test "link: a character that changed accounts leaves its old user, who keeps no main" {
    var store: stand_in.Users = .{};
    const ann = testCharacter(90000001, "Ann Bee", "hashA");
    _ = try logIn(&store, &ann, null);
    const sold = testCharacter(90000001, "Ann Bee", "hashZ");
    var job = try logIn(&store, &sold, null);
    try testing.expectEqual(@as(UserId, 2), (try linkedOf(&job)).user);
    try testing.expectEqual(@as(u32, 4), job.statements);
    try testing.expectEqual(@as(i64, 0), store.userRow(1).?.main);
    try testing.expectEqualStrings("hashZ", store.characterRow(90000001).?.ownerSlice());

    // Bought back by the first user's player while logged in: it moves again, as an alt
    // that becomes their main, since they have none.
    job = try logIn(&store, &ann, 1);
    const linked = try linkedOf(&job);
    try testing.expectEqual(@as(UserId, 1), linked.user);
    try testing.expectEqual(@as(i64, 90000001), store.userRow(1).?.main);
    try testing.expectEqual(@as(u32, 0), store.countOf(2));
}

test "link: a user whose main left gets the next character that logs in as main" {
    var store: stand_in.Users = .{};
    const ann = testCharacter(90000001, "Ann Bee", "hashA");
    const cid = testCharacter(90000002, "Cid Dee", "hashC");
    _ = try logIn(&store, &ann, null);
    _ = try logIn(&store, &cid, 1);
    // Ann's account sold her: a login by her new owner takes her away from user 1.
    _ = try logIn(&store, &testCharacter(90000001, "Ann Bee", "hashZ"), null);
    try testing.expectEqual(@as(i64, 0), store.userRow(1).?.main);
    const job = try logIn(&store, &cid, null);
    try testing.expectEqualStrings("Cid Dee", (try linkedOf(&job)).nameSlice());
    try testing.expectEqual(@as(i64, 90000002), store.userRow(1).?.main);
}

/// Deletes user 1 and its one character, as an admin would: the character first, which
/// the foreign key requires.
fn deleteUserOne(store: *stand_in.Users) void {
    store.characterRow(90000001).?.* = .{};
    store.userRow(1).?.* = .{};
}

fn sellAnn(store: *stand_in.Users) void {
    const row = store.characterRow(90000001).?;
    row.owner[0..5].* = "hashY".*;
}

test "link: races end in a refusal, never a wrong link" {
    var store: stand_in.Users = .{};
    const ann = testCharacter(90000001, "Ann Bee", "hashA");
    const cid = testCharacter(90000002, "Cid Dee", "hashC");
    _ = try logIn(&store, &ann, null);
    // The session's user is deleted between the read and the link: the foreign key says
    // the session names no one, so the character gets a user of its own.
    var job: Link = .init(&cid, 1);
    try runJob(&store, &job, deleteUserOne);
    const linked = try linkedOf(&job);
    try testing.expectEqual(@as(UserId, 2), linked.user);
    try testing.expectEqualStrings("Cid Dee", linked.nameSlice());
    try testing.expectEqual(@as(u32, 4), job.statements);
    try testing.expect(job.sqlstate == null);

    // A login that raced this one moved the row between its read and the unlink: the job
    // ends at the statement's ReadyForQuery, keeping the connection.
    store = .{};
    _ = try logIn(&store, &ann, null);
    job = .init(&testCharacter(90000001, "Ann Bee", "hashZ"), null);
    try runJob(&store, &job, sellAnn);
    try testing.expectEqual(error.RowMissing, job.failure.?);
    try testing.expect(job.result == null);
    try testing.expectEqual(@as(i64, 1), store.characterRow(90000001).?.user);

    // A racing insert of the same character: the unique key ends the job the same way.
    store = .{};
    job = .init(&ann, null);
    try runJob(&store, &job, linkAnnFirst);
    try testing.expectEqual(error.QueryRefused, job.failure.?);
    try testing.expectEqualStrings("23505", &job.sqlstate.?);
    try testing.expectEqual(@as(u32, 1), store.countOf(1));
}

/// Another login links Ann first, as a new user's main.
fn linkAnnFirst(store: *stand_in.Users) void {
    const user = store.newUser(90000001).?;
    assert(store.link(90000001, user, "hashA", "Ann Bee"));
}

test "link: a row read back that can't be ours fails the job" {
    var store: stand_in.Users = .{};
    const ann = testCharacter(90000001, "Ann Bee", "hashA");
    _ = try logIn(&store, &ann, null);
    store.characterRow(90000001).?.owner[2] = ' ';
    var job: Link = .init(&ann, null);
    try testing.expectError(error.ExchangeFailed, runJob(&store, &job, null));
    try testing.expectEqual(error.OwnerHashInvalid, job.failure.?);

    store.characterRow(90000001).?.owner[2] = 's';
    store.characterRow(90000001).?.name[0] = 0x7f;
    job = .init(&ann, null);
    try testing.expectError(error.ExchangeFailed, runJob(&store, &job, null));
    try testing.expectEqual(error.NameInvalid, job.failure.?);
}

test "link: a read that returns two rows fails the job" {
    const ann = testCharacter(90000001, "Ann Bee", "hashA");
    var job: Link = .init(&ann, null);
    var sent: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&sent);
    const exchange = job.exchange();
    try exchange.start(exchange.context, &writer);
    var backend: test_backend.Backend = .{};
    backend.head(&.{ 20, 25 });
    const row = "\x00\x02" ++ "\x00\x00\x00\x08" ++ "\x00\x00\x00\x00\x00\x00\x00\x07" ++ "\x00\x00\x00\x05hashA";
    backend.message('D', row);
    backend.message('D', row);
    try testing.expectError(error.ExchangeFailed, backend.feed(exchange.context, exchange.receive, &writer));
    try testing.expectEqual(error.RowsTooMany, job.failure.?);
}

test "link: NameMain finding no row runs once more with a fresh snapshot, then fails" {
    const ann = testCharacter(90000001, "Ann Bee", "hashA");
    var sent: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&sent);
    for ([_]bool{ true, false }) |found_again| {
        writer = .init(&sent);
        var job: Link = .init(&ann, null);
        // As a racing login leaves it: the user is known, their main named after this
        // statement's snapshot.
        job.phase = .naming;
        job.user = 1;
        try job.write(&writer);
        var empty: test_backend.Backend = .{};
        empty.head(&.{25});
        empty.end("SELECT 0\x00");
        try testing.expectEqual(driver.Exchange.Step.pending, try empty.feed(&job, Link.receive, &writer));
        try testing.expect(job.renamed and job.statements == 2);
        var again: test_backend.Backend = .{};
        again.head(&.{25});
        if (found_again) again.message('D', "\x00\x01\x00\x00\x00\x07Ann Bee");
        again.end(if (found_again) "SELECT 1\x00" else "SELECT 0\x00");
        const step = try again.feed(&job, Link.receive, &writer);
        try testing.expect(step == .done);
        if (found_again) {
            try testing.expectEqualStrings("Ann Bee", (try linkedOf(&job)).nameSlice());
        } else {
            try testing.expectEqual(error.RowMissing, job.failure.?);
        }
    }
}
