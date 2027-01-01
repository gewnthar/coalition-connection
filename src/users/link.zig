//! Linking a login's character to its user (roadmap core 20, run by core 36, part 2): one
//! Postgres job that carries out `plan` for a checked character.
//!
//! Job:
//!   Read the character's row (`Find`), decide with `plan` what the login does, then run
//!   it on the same connection: `Unlink` when the character changed EVE accounts, then
//!   `CreateUser` or `LinkAlt`, or nothing when it is already the user's. Then `NameMain`
//!   names the character the user's main when they have none and reads the main's name,
//!   which the session keeps. Last, when the token's `scp` claim granted some scope the app
//!   knows (src/sso/scopes.zig), the token module's `Store` keeps the login's sealed refresh
//!   token for the character with those scopes and its audit entry, replacing an older one
//!   only when the new one holds every scope the old one did. A login that granted no known
//!   scope stores nothing, and never replaces a fuller token. A character another user holds
//!   under the same owner ends the job with `elsewhere`, having changed and stored nothing.
//!   A `LinkAlt` to a user who already has as many characters as one user may is refused
//!   by the cap's trigger (root.zig), and the job ends with `full`, storing nothing.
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
//!   the login's refresh token, already sealed for that character (tokens/seal.zig);
//!   the backend's answers, one message at a time (rows read back are untrusted: parsed
//!   with named errors).
//!
//! Outputs:
//!   `result` once the job ends well: the user and their main's name, `elsewhere` or `full`. On
//!   any failure, `failure` (and `sqlstate` for a refused statement) says why.
//!
//! Like the token sweep (src/tokens/sweep.zig), the job is a driver `Exchange` whose
//! context is this struct: it must stay where it is until the driver hands back its end,
//! and its values are copies, since the driver writes the first statement only when a
//! connection takes the job.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const users = @import("root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const jwt = @import("../sso/jwt.zig");
const seal = @import("../tokens/seal.zig");
const token_store = @import("../tokens/store.zig");
const features = @import("features.zig");

const UserId = users.UserId;

/// Statements one job runs at most: `Find`, `Unlink`, `LinkAlt` and then `CreateUser`
/// when the session's user is gone, `NameMain` twice, and `Store`.
pub const statements_max: u32 = 7;

pub const Error = users.Error || query.Error || token_store.RowError || error{
    /// A token to store holds no known scope: the job stores none such.
    ScopesInvalid,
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

/// "character <id>: " and every feature's name, or "no whole feature".
const detail_size_max: u32 = "character : ".len + fits.decimalMax(u64) + @max(features.names_text_size_max, no_feature.len);
const no_feature = "no whole feature";

pub const Phase = enum(u8) { finding, unlinking, creating, linking, naming, storing, done };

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
    /// The session's user already has as many characters as one user may: the character
    /// isn't linked (though an `Unlink` before it stands) and no token is stored.
    full,
};

pub const Link = struct {
    character: jwt.Character,
    session_user: ?UserId,
    /// The login's refresh token, sealed for `character`.
    sealed: seal.Sealed,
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
    /// `Store` wrote the token: it held every scope a stored one did.
    token_stored: bool = false,
    /// The audit entry's detail for a stored token, kept while the statement's writer
    /// points into it.
    detail: [detail_size_max]u8 = undefined,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,
    result: ?Result = null,

    pub fn init(character: *const jwt.Character, session_user: ?UserId, sealed: *const seal.Sealed) Link {
        assert(character.id > 0 and character.name_len > 0 and character.owner_hash_len > 0);
        assert(session_user == null or session_user.? > 0);
        assert(sealed.version == seal.version and sealed.len > 0);
        return .{ .character = character.*, .session_user = session_user, .sealed = sealed.* };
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
            .storing => try query.startExtended(writer, token_store.Store, &try token_store.storeParameters(
                character.id,
                &self.sealed,
                character.scopes,
                self.user,
                self.grantDetail(),
            )),
            .done => unreachable,
        };
        assert(writer.written().len > 0);
    }

    /// A statement Postgres refused. A session's user gone (`LinkAlt`'s foreign key) means
    /// the session names no one: the character gets a user of its own. A user at the cap
    /// (`LinkAlt` refused by migration 3's trigger) ends the job with `full`. Anything else
    /// ends the job at this ReadyForQuery.
    fn refused(self: *Link, sqlstate: [5]u8, status: query.TransactionStatus, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        assert(self.phase != .done and self.failure == null);
        self.sqlstate = sqlstate;
        const linking_idle = self.phase == .linking and status == .idle;
        if (linking_idle and std.mem.eql(u8, &sqlstate, users.characters_full_sqlstate)) return self.settleFull(status);
        const user_gone = linking_idle and std.mem.eql(u8, &sqlstate, "23503");
        if (!user_gone) return self.settleFailed(error.QueryRefused, status);
        self.sqlstate = null;
        self.user = 0;
        self.phase = .creating;
        self.write(writer) catch |err| return self.fail(err);
        assert(self.statements <= statements_max);
        return .pending;
    }

    /// Ends the job with `full` at the idle ReadyForQuery after `LinkAlt`'s refusal: the
    /// refusal is the answer, not a failure, and nothing was stored.
    fn settleFull(self: *Link, status: query.TransactionStatus) driver.Exchange.Step {
        assert(self.statements >= 2); // `Find` ran before `LinkAlt`.
        assert(self.user > 0 and self.result == null);
        self.sqlstate = null;
        self.result = .full;
        self.phase = .done;
        return .{ .done = status };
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
            .storing => {
                if (try token_store.decodeCharacterId(try row.field()) != self.character.id) return error.UserUnexpected;
                self.token_stored = true;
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
                // A login that granted no known scope keeps no token.
                if (self.character.scopes == 0) return self.settleLinked(status);
                self.phase = .storing;
            },
            .storing => {
                // `Find`, at least, ran before; and the main was named.
                assert(self.statements >= 3 and self.statements <= statements_max);
                assert(self.token_stored == (self.rows == 1));
                return self.settleLinked(status);
            },
            .done => unreachable,
        }
        if (self.phase == .done) return .{ .done = status };
        try self.write(writer);
        return .pending;
    }

    /// Ends the job well: the user and their main's name.
    fn settleLinked(self: *Link, status: query.TransactionStatus) driver.Exchange.Step {
        assert(self.phase == .naming or self.phase == .storing);
        assert(self.user > 0 and self.name_len > 0);
        var linked: Linked = .{ .user = self.user, .name = undefined, .name_len = self.name_len };
        @memcpy(linked.name[0..self.name_len], self.name[0..self.name_len]);
        self.result = .{ .linked = linked };
        self.phase = .done;
        return .{ .done = status };
    }

    /// Writes the audit detail of a stored token into `self.detail`: the character, and
    /// the features its scopes cover whole.
    fn grantDetail(self: *Link) []const u8 {
        assert(self.character.scopes != 0);
        assert(self.character.id > 0);
        var writer: std.Io.Writer = .fixed(&self.detail);
        const whole = features.covered(features.known, self.character.scopes);
        // The longest ID and every name fit.
        comptime assert(fits.longest("character {d}: ", struct { u64 }) + @max(features.names_text_size_max, no_feature.len) <= detail_size_max);
        writer.print("character {d}: ", .{self.character.id}) catch unreachable;
        var names: [features.names_text_size_max]u8 = undefined;
        const text = if (whole == 0) no_feature else features.namesText(whole, &names) catch unreachable;
        writer.writeAll(text) catch unreachable;
        return writer.buffered();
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

test "link: the stand-in keeps a ciphertext as long as the token module seals" {
    comptime assert(stand_in.token_bytes_max == seal.token_size_max);
    try testing.expect(stand_in.token_bytes_max > 0);
}

/// A sealed token as a login hands it over. The job only stores it, so its bytes need not
/// open under any key.
const test_sealed: seal.Sealed = sealed: {
    var sealed: seal.Sealed = .{
        .version = seal.version,
        .key_id = 3,
        .nonce = @splat(0x4e),
        .tag = @splat(0x54),
        .ciphertext = @splat(0),
        .len = 5,
    };
    sealed.ciphertext[0..5].* = "token".*;
    break :sealed sealed;
};

fn testCharacter(id: u64, name: []const u8, owner_hash: []const u8) jwt.Character {
    assert(id > 0 and name.len > 0 and owner_hash.len > 0);
    var character: jwt.Character = .{
        .id = id,
        .name = undefined,
        .name_len = @intCast(name.len),
        .owner_hash = undefined,
        .owner_hash_len = @intCast(owner_hash.len),
        // Every scope a feature asks for: a login that grants them all.
        .scopes = features.scopesFor(features.known),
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
        .elsewhere, .full => error.TestUnexpectedResult,
    };
}

fn logIn(store: *stand_in.Users, character: *const jwt.Character, session_user: ?UserId) !Link {
    var job: Link = .init(character, session_user, &test_sealed);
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
    try testing.expectEqual(@as(u32, 4), job.statements);

    job = try logIn(&store, &ann, null);
    linked = try linkedOf(&job);
    try testing.expectEqual(@as(UserId, 1), linked.user);
    try testing.expectEqual(@as(u32, 3), job.statements);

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
    try testing.expectEqual(@as(u32, 5), job.statements);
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

test "link: a main that changed accounts hands over to the user's next character by name" {
    var store: stand_in.Users = .{};
    const ann = testCharacter(90000001, "Ann Bee", "hashA");
    const bob = testCharacter(90000002, "bob eff", "hashC");
    const dan = testCharacter(90000003, "Dan Dee", "hashC");
    _ = try logIn(&store, &ann, null);
    _ = try logIn(&store, &bob, 1);
    _ = try logIn(&store, &dan, 1);
    // Ann's account sold her: a login by her new owner takes her away from user 1, whose
    // main becomes Dan, first byte for byte ("D" before "b") though linked last.
    _ = try logIn(&store, &testCharacter(90000001, "Ann Bee", "hashZ"), null);
    try testing.expectEqual(@as(i64, 90000003), store.userRow(1).?.main);
    try testing.expectEqual(@as(u32, 2), store.countOf(1));
    const job = try logIn(&store, &bob, null);
    try testing.expectEqualStrings("Dan Dee", (try linkedOf(&job)).nameSlice());
    // An alt that leaves keeps the main where it is, though another sorts before it.
    _ = try logIn(&store, &testCharacter(90000004, "Abe Gee", "hashC"), 1);
    _ = try logIn(&store, &testCharacter(90000005, "Bea Hay", "hashC"), 1);
    _ = try logIn(&store, &testCharacter(90000004, "Abe Gee", "hashY"), null);
    try testing.expectEqual(@as(i64, 90000003), store.userRow(1).?.main);
    try testing.expectEqual(@as(u32, 3), store.countOf(1));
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
    var job: Link = .init(&cid, 1, &test_sealed);
    try runJob(&store, &job, deleteUserOne);
    const linked = try linkedOf(&job);
    try testing.expectEqual(@as(UserId, 2), linked.user);
    try testing.expectEqualStrings("Cid Dee", linked.nameSlice());
    try testing.expectEqual(@as(u32, 5), job.statements);
    try testing.expect(job.sqlstate == null);

    // A login that raced this one moved the row between its read and the unlink: the job
    // ends at the statement's ReadyForQuery, keeping the connection.
    store = .{};
    _ = try logIn(&store, &ann, null);
    job = .init(&testCharacter(90000001, "Ann Bee", "hashZ"), null, &test_sealed);
    try runJob(&store, &job, sellAnn);
    try testing.expectEqual(error.RowMissing, job.failure.?);
    try testing.expect(job.result == null);
    try testing.expectEqual(@as(i64, 1), store.characterRow(90000001).?.user);

    // A racing insert of the same character: the unique key ends the job the same way.
    store = .{};
    job = .init(&ann, null, &test_sealed);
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
    var job: Link = .init(&ann, null, &test_sealed);
    try testing.expectError(error.ExchangeFailed, runJob(&store, &job, null));
    try testing.expectEqual(error.OwnerHashInvalid, job.failure.?);

    store.characterRow(90000001).?.owner[2] = 's';
    store.characterRow(90000001).?.name[0] = 0x7f;
    job = .init(&ann, null, &test_sealed);
    try testing.expectError(error.ExchangeFailed, runJob(&store, &job, null));
    try testing.expectEqual(error.NameInvalid, job.failure.?);
}

test "link: a read that returns two rows fails the job" {
    const ann = testCharacter(90000001, "Ann Bee", "hashA");
    var job: Link = .init(&ann, null, &test_sealed);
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
    var sent: [4096]u8 = undefined;
    var writer: wire.Writer = .init(&sent);
    for ([_]bool{ true, false }) |found_again| {
        writer = .init(&sent);
        var job: Link = .init(&ann, null, &test_sealed);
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
        try testing.expect((step == .done) == !found_again);
        if (found_again) {
            // The main is named: the token's store comes last.
            try testing.expectEqual(Phase.storing, job.phase);
            try testing.expect(job.result == null);
            var stored: test_backend.Backend = .{};
            stored.head(&.{20});
            stored.end("SELECT 0\x00");
            try testing.expect(try stored.feed(&job, Link.receive, &writer) == .done);
            try testing.expectEqualStrings("Ann Bee", (try linkedOf(&job)).nameSlice());
        } else {
            try testing.expectEqual(error.RowMissing, job.failure.?);
        }
    }
}

test "link: a login that ends well has stored its sealed token, one row per character" {
    var store: stand_in.Users = .{};
    const ann = testCharacter(90000001, "Ann Bee", "hashA");
    const cid = testCharacter(90000002, "Cid Dee", "hashC");
    _ = try logIn(&store, &ann, null);
    const row = store.tokenRow(90000001).?;
    try testing.expectEqual(@as(u32, 1), row.stores);
    try testing.expectEqual(@as(i16, 3), row.key_id);
    try testing.expectEqualSlices(u8, &test_sealed.nonce, &row.nonce);
    try testing.expectEqualSlices(u8, &test_sealed.tag, &row.tag);
    try testing.expectEqualStrings("token", row.ciphertextSlice());

    // A second login replaces the row; an alt gets one of its own.
    var newer = test_sealed;
    newer.nonce = @splat(0x6e);
    newer.ciphertext[0..5].* = "newer".*;
    var job: Link = .init(&ann, null, &newer);
    try runJob(&store, &job, null);
    _ = try linkedOf(&job);
    _ = try logIn(&store, &cid, 1);
    try testing.expectEqual(@as(u32, 2), store.tokenCount());
    try testing.expectEqual(@as(u32, 2), store.tokenRow(90000001).?.stores);
    try testing.expectEqualStrings("newer", store.tokenRow(90000001).?.ciphertextSlice());
    try testing.expectEqualSlices(u8, &newer.nonce, &store.tokenRow(90000001).?.nonce);

    // The row goes with its character when the character changes accounts.
    _ = try logIn(&store, &testCharacter(90000001, "Ann Bee", "hashZ"), null);
    try testing.expectEqual(@as(u32, 1), store.tokenRow(90000001).?.stores);
}

test "link: a login that granted no known scope links but keeps no token" {
    var store: stand_in.Users = .{};
    var ann = testCharacter(90000001, "Ann Bee", "hashA");
    ann.scopes = 0;
    const job = try logIn(&store, &ann, null);
    try testing.expectEqualStrings("Ann Bee", (try linkedOf(&job)).nameSlice());
    try testing.expect(!job.token_stored);
    try testing.expectEqual(@as(u32, 0), store.tokenCount());
    try testing.expectEqual(@as(u32, 0), store.audits);
    // `Find`, `CreateUser` and `NameMain`, never `Store`.
    try testing.expectEqual(@as(u32, 3), job.statements);
}

test "link: a token that holds less never replaces a fuller one, and a grant is logged" {
    var store: stand_in.Users = .{};
    var ann = testCharacter(90000001, "Ann Bee", "hashA");
    ann.scopes = 0b011;
    var job = try logIn(&store, &ann, null);
    try testing.expect(job.token_stored);
    try testing.expectEqual(@as(i64, 0b011), store.tokenRow(90000001).?.scopes);
    try testing.expectEqual(@as(u32, 1), store.audits);
    try testing.expectEqualStrings("access.granted", store.audit_action[0..store.audit_action_len]);
    // A token one scope short of the whole feature names none.
    try testing.expectEqualStrings("character 90000001: no whole feature", job.grantDetail());
    // Fewer scopes, or other ones: the login ends well, the stored token stays.
    for ([_]u64{ 0b001, 0b100, 0b110 }) |fewer| {
        ann.scopes = fewer;
        job = try logIn(&store, &ann, null);
        _ = try linkedOf(&job);
        try testing.expect(!job.token_stored);
        try testing.expectEqual(@as(i64, 0b011), store.tokenRow(90000001).?.scopes);
        try testing.expectEqual(@as(u32, 1), store.tokenRow(90000001).?.stores);
    }
    try testing.expectEqual(@as(u32, 1), store.audits);
    // The same scopes, or more, replace it.
    ann.scopes = 0b011;
    job = try logIn(&store, &ann, null);
    try testing.expect(job.token_stored);
    ann.scopes = features.scopesFor(features.known);
    job = try logIn(&store, &ann, null);
    try testing.expect(job.token_stored);
    try testing.expectEqual(@as(u32, 3), store.tokenRow(90000001).?.stores);
    try testing.expectEqual(@as(u32, 3), store.audits);
    try testing.expectEqualStrings("character 90000001: My characters, Last time in game, Inventory, Planets, Contracts, Corporation projects, Industry jobs, Mercenary dens, Fleet participation", job.grantDetail());
}

test "link: a character another user holds stores no token" {
    var store: stand_in.Users = .{};
    _ = try logIn(&store, &testCharacter(90000001, "Ann Bee", "hashA"), null);
    const cid = testCharacter(90000002, "Cid Dee", "hashC");
    _ = try logIn(&store, &cid, null);
    store.tokenRow(90000002).?.* = .{};
    const job = try logIn(&store, &cid, 1);
    try testing.expectEqual(Result.elsewhere, job.result.?);
    try testing.expect(store.tokenRow(90000002) == null);
}

test "link: a user at the cap gets no new character and no token, and stays usable" {
    var store: stand_in.Users = .{};
    try testing.expectEqualStrings(users.characters_full_sqlstate, stand_in.characters_full_sqlstate);
    try testing.expectEqual(users.characters_per_user_max, stand_in.characters_per_user_max);
    store.characters_per_user = 2;
    const ann = testCharacter(90000001, "Ann Bee", "hashA");
    const bob = testCharacter(90000002, "Bob Cee", "hashB");
    const cid = testCharacter(90000003, "Cid Dee", "hashC");
    _ = try logIn(&store, &ann, null);
    _ = try logIn(&store, &bob, 1);
    try testing.expectEqual(@as(u32, 2), store.countOf(1));
    var job = try logIn(&store, &cid, 1);
    try testing.expectEqual(Result.full, job.result.?);
    try testing.expect(job.failure == null and job.sqlstate == null);
    try testing.expectEqual(Phase.done, job.phase);
    // `Find`, then the refused `LinkAlt`: no `NameMain`, no `Store`.
    try testing.expectEqual(@as(u32, 2), job.statements);
    try testing.expect(store.characterRow(90000003) == null);
    try testing.expect(store.tokenRow(90000003) == null);
    try testing.expectEqual(@as(u32, 2), store.tokenCount());
    // With no session the character makes a user of its own; the full user is untouched.
    job = try logIn(&store, &cid, null);
    try testing.expectEqual(@as(UserId, 2), (try linkedOf(&job)).user);
    try testing.expectEqual(@as(u32, 2), store.countOf(1));
}

test "link: the cap is checked before the unique key, as the trigger runs before the insert" {
    var store: stand_in.Users = .{};
    store.characters_per_user = 1;
    const ann = testCharacter(90000001, "Ann Bee", "hashA");
    const cid = testCharacter(90000002, "Cid Dee", "hashC");
    _ = try logIn(&store, &ann, null);
    // A racing login links Cid to a user of its own between `Find` and `LinkAlt`.
    var job: Link = .init(&cid, 1, &test_sealed);
    try runJob(&store, &job, struct {
        fn race(raced: *stand_in.Users) void {
            const user = raced.newUser(90000002).?;
            assert(raced.link(90000002, user, "hashC", "Cid Dee"));
        }
    }.race);
    // Both checks would refuse; the full user's comes first, as in Postgres.
    try testing.expectEqual(Result.full, job.result.?);
    try testing.expect(job.failure == null);
    try testing.expectEqual(@as(u32, 1), store.countOf(1));
}

test "link: a character that changed hands leaves its old user even when the new one is full" {
    var store: stand_in.Users = .{};
    store.characters_per_user = 1;
    _ = try logIn(&store, &testCharacter(90000001, "Ann Bee", "hashA"), null);
    _ = try logIn(&store, &testCharacter(90000002, "Cid Dee", "hashC"), null);
    // Ann's character now logs in under a new owner, over Cid's full user.
    const job = try logIn(&store, &testCharacter(90000001, "Ann Bee", "hashZ"), 2);
    try testing.expectEqual(Result.full, job.result.?);
    try testing.expectEqual(@as(u32, 3), job.statements);
    try testing.expect(store.characterRow(90000001) == null);
    try testing.expect(store.tokenRow(90000001) == null);
    try testing.expectEqual(@as(u32, 1), store.countOf(2));
}

test "link: the cap's code from any statement but LinkAlt, or outside idle, fails the job" {
    const ann = testCharacter(90000001, "Ann Bee", "hashA");
    const code = users.characters_full_sqlstate.*;
    var sent: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&sent);
    for ([_]Phase{ .finding, .creating, .naming, .storing }) |phase| {
        var job: Link = .init(&ann, 1, &test_sealed);
        job.phase = phase;
        const step = try job.refused(code, .idle, &writer);
        try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, step);
        try testing.expectEqual(error.QueryRefused, job.failure.?);
        try testing.expect(job.result == null);
    }
    var linking: Link = .init(&ann, 1, &test_sealed);
    linking.phase = .linking;
    _ = try linking.refused(code, .failed, &writer);
    try testing.expectEqual(error.QueryRefused, linking.failure.?);
    try testing.expect(linking.result == null);
}

test "link: a refused store fails the job at its ReadyForQuery, with no result" {
    var store: stand_in.Users = .{};
    const ann = testCharacter(90000001, "Ann Bee", "hashA");
    store.token_refusal = "53100";
    var job: Link = .init(&ann, null, &test_sealed);
    try runJob(&store, &job, null);
    try testing.expectEqual(error.QueryRefused, job.failure.?);
    try testing.expectEqualStrings("53100", &job.sqlstate.?);
    try testing.expect(job.result == null);
    try testing.expectEqual(Phase.done, job.phase);
    try testing.expectEqual(@as(u32, 0), store.tokenCount());
    // The link itself stands; a retry finds it and stores the token.
    store.token_refusal = null;
    job = try logIn(&store, &ann, null);
    try testing.expectEqual(@as(UserId, 1), (try linkedOf(&job)).user);
    try testing.expectEqual(@as(u32, 1), store.tokenCount());
}

test "link: a store that answers another character, or two rows, fails the job" {
    const ann = testCharacter(90000001, "Ann Bee", "hashA");
    for ([_]i64{ 90000002, 90000001 }, [_]Error{ error.UserUnexpected, error.RowsTooMany }) |first, expected| {
        var job: Link = .init(&ann, null, &test_sealed);
        job.phase = .storing;
        job.user = 1;
        job.name_len = 1;
        var sent: [1024]u8 = undefined;
        var writer: wire.Writer = .init(&sent);
        try job.write(&writer);
        var backend: test_backend.Backend = .{};
        backend.head(&.{20});
        backend.idRow(first);
        backend.idRow(90000001);
        try testing.expectError(error.ExchangeFailed, backend.feed(&job, Link.receive, &writer));
        try testing.expectEqual(expected, job.failure.?);
    }
}
