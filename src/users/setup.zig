//! The setup checklist (roadmap core 68): what a pilot has set up and what they haven't,
//! read in one statement for the account page and the home page alike.
//!
//! Job:
//!   Read, for one person: whether their contact email is confirmed, whether their
//!   timezone and usual play times are set, which features they ticked, and each of their
//!   characters with the scopes its stored token holds. From those, count for each ticked
//!   feature (src/users/features.zig, so a later feature shows up by itself) how many
//!   characters hold every scope it reads with, and name the first few that don't, by name
//!   byte for byte. Nothing on the list is required; it only says what is left.
//!
//! Inputs:
//!   Rows read back from Postgres (untrusted: every value is checked, with a named error).
//!
//! Outputs:
//!   A `Checklist`, its items done and in all, and the job that reads it.
//!
//! Limits: `characters_per_user_max` rows, `names_shown_max` names per feature.

const std = @import("std");
const assert = std.debug.assert;
const users = @import("root.zig");
const features = @import("features.zig");
const account = @import("account.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");

const name_size_max = users.name_size_max;
const characters_per_user_max = users.characters_per_user_max;

/// Characters named for a feature they lack; the rest are counted.
pub const names_shown_max: u8 = 10;

/// Items that aren't features: the timezone, the play times and a ticked feature. The
/// contact email is one more when email is on.
pub const fixed_items: u8 = 3;

/// Items at most: the fixed ones, the email, and one per feature.
pub const items_max: u8 = fixed_items + 1 + features.all.len;

/// Person `$1`'s setup: their timezone (checked by the app, which reads one no longer built
/// in as none, as the account page does), whether their availability and a confirmed
/// contact email are set, and their ticked features as a set, the same on every row; then each of
/// their characters' name with its token's scopes (0 with none), by name byte for byte
/// (the "C" collation) and then by ID. A person with no character gets one row whose name
/// is NULL; a person Postgres doesn't hold gets none. One row past the per-person limit is
/// asked for, so a person over it is told apart from one at it.
pub const ReadSetup = query.Statement(std.fmt.comptimePrint(
    "SELECT u.timezone, u.availability IS NOT NULL, " ++
        "EXISTS (SELECT 1 FROM contact_addresses a WHERE a.user_id = u.id AND a.confirmed_version IS NOT NULL), " ++
        "(SELECT coalesce(bit_or(1::int8 << f.feature), 0) FROM user_features f WHERE f.user_id = u.id), " ++
        "c.name, coalesce(t.scopes, 0), " ++
        std.fmt.comptimePrint("(SELECT count(*) FROM (SELECT 1 FROM alerts a WHERE a.user_id = $1 AND a.id > " ++
            "(SELECT s.alerts_seen_id FROM users s WHERE s.id = $1) LIMIT {d}) n) ", .{@as(u32, alerts_new_max) + 1}) ++
        "FROM users u LEFT JOIN characters c ON c.user_id = u.id LEFT JOIN esi_tokens t ON t.character_id = c.character_id " ++
        "WHERE u.id = $1 ORDER BY c.name COLLATE \"C\", c.character_id LIMIT {d}",
    .{characters_per_user_max + 1},
), &.{.int8}, &.{ .text, .bool, .bool, .int8, .text, .int8, .int8 });

/// New alerts the home page counts; past it, it says "more than". The read counts one more,
/// once for the person rather than for each of their characters.
pub const alerts_new_max: u8 = 100;

/// A character's name, as read.
pub const Name = struct {
    bytes: [name_size_max]u8 = undefined,
    len: u8 = 0,

    pub fn slice(name: *const Name) []const u8 {
        assert(name.len > 0 and name.len <= name_size_max);
        const text = name.bytes[0..name.len];
        // Only names EVE allows are kept (`users.decodeName`).
        assert(text[0] != ' ' and text[text.len - 1] != ' ');
        return text;
    }
};

/// One ticked feature's characters: how many hold it, how many don't, and the first of
/// those by name.
pub const FeatureCount = struct {
    with: u16 = 0,
    without: u16 = 0,
    shown: u8 = 0,
    names: [names_shown_max]Name = @splat(.{}),

    /// The characters that lack the feature and aren't named.
    pub fn unnamed(count: *const FeatureCount) u16 {
        assert(count.shown <= names_shown_max);
        assert(count.shown <= count.without);
        return count.without - count.shown;
    }
};

pub const Checklist = struct {
    email_confirmed: bool = false,
    timezone_set: bool = false,
    play_set: bool = false,
    /// The ticked features.
    ticked: features.Set = 0,
    characters: u16 = 0,
    /// Alerts newer than the person's read mark, at most `alerts_new_max` + 1 (more than it).
    alerts_new: u8 = 0,
    /// By index into `features.all`; only ticked ones are counted.
    counts: [features.all.len]FeatureCount = @splat(.{}),

    pub fn isTicked(checklist: *const Checklist, index: usize) bool {
        assert(index < features.all.len);
        assert(checklist.ticked & ~features.known == 0);
        return checklist.ticked & (@as(features.Set, 1) << features.all[index].id) != 0;
    }

    /// Whether every character holds the ticked feature at `index`: never with none.
    pub fn featureDone(checklist: *const Checklist, index: usize) bool {
        assert(checklist.isTicked(index));
        const count = &checklist.counts[index];
        assert(count.with + count.without == checklist.characters);
        return checklist.characters > 0 and count.without == 0;
    }

    /// Items on the list: the email's only when email is on (`email_on`).
    pub fn total(checklist: *const Checklist, email_on: bool) u8 {
        assert(checklist.ticked & ~features.known == 0);
        const result: u8 = fixed_items + @intFromBool(email_on) + @as(u8, @popCount(checklist.ticked));
        assert(result <= items_max);
        return result;
    }

    /// Items done, of `total`.
    pub fn done(checklist: *const Checklist, email_on: bool) u8 {
        var result: u8 = @intFromBool(email_on and checklist.email_confirmed);
        result += @intFromBool(checklist.timezone_set);
        result += @intFromBool(checklist.play_set);
        result += @intFromBool(checklist.ticked != 0);
        var features_done: u8 = 0;
        for (0..features.all.len) |index| {
            if (checklist.isTicked(index) and checklist.featureDone(index)) features_done += 1;
        }
        // No feature is done without a character to hold it.
        assert(features_done == 0 or checklist.characters > 0);
        result += features_done;
        assert(result <= checklist.total(email_on));
        return result;
    }

    /// Counts one character with the scopes `held`, naming it for each ticked feature it
    /// lacks while there is room.
    fn countCharacter(checklist: *Checklist, name: []const u8, held: u64) void {
        assert(name.len > 0 and name.len <= name_size_max);
        assert(checklist.characters < characters_per_user_max);
        const covered = features.covered(checklist.ticked, held);
        for (features.all, 0..) |feature, index| {
            const bit = @as(features.Set, 1) << feature.id;
            if (checklist.ticked & bit == 0) continue;
            const counted = &checklist.counts[index];
            if (covered & bit != 0) {
                counted.with += 1;
                continue;
            }
            counted.without += 1;
            if (counted.shown == names_shown_max) continue;
            const slot = &counted.names[counted.shown];
            @memcpy(slot.bytes[0..name.len], name);
            slot.len = @intCast(name.len);
            counted.shown += 1;
        }
        checklist.characters += 1;
        assert(checklist.characters <= characters_per_user_max);
    }
};

pub const Error = error{
    /// A flag read back that is null or not a binary bool.
    SetupFlagInvalid,
    /// A timezone read back that isn't one a save could store.
    SetupTimezoneInvalid,
    /// A row whose person's facts differ from the first row's, or a row beside the one a
    /// person with no character gets.
    SetupRowInvalid,
    /// More rows than one person may have characters.
    RowsTooMany,
};

pub const JobError = users.Error || query.Error || Error || error{
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

/// One Postgres job that runs `ReadSetup` for one person. Like the account job
/// (account.zig), it is a driver `Exchange` whose context is this struct: it must stay
/// where it is until the driver hands back its end. A person Postgres doesn't hold returns
/// no row, and the job ends with `found` false, not an error.
pub const Job = struct {
    user: users.UserId = 0,
    checklist: Checklist = .{},
    rows: u16 = 0,
    /// The one row of a person with no character came.
    empty: bool = false,
    query: query.Query = undefined,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?JobError = null,

    /// Readies the job in place: it is too large to return by value.
    pub fn initIn(self: *Job, user: users.UserId) void {
        assert(user > 0 and user <= std.math.maxInt(i64));
        // A reused slot: nothing the last person's read left may carry over.
        self.* = .{ .user = user };
        for (&self.checklist.counts) |*count| assert(count.shown == 0 and count.without == 0);
    }

    /// The job to submit. `self` must stay put until the driver ends it.
    pub fn exchange(self: *Job) driver.Exchange {
        assert(!self.done and self.rows == 0);
        assert(self.failure == null and self.user > 0);
        return .{ .context = self, .start = start, .receive = receive };
    }

    /// Whether Postgres held the person, once the job ended well.
    pub fn found(self: *const Job) bool {
        assert(self.done and self.failure == null);
        assert(self.rows <= characters_per_user_max);
        assert(self.rows == self.checklist.characters or (self.empty and self.rows == 1));
        return self.rows > 0;
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(!self.done and self.rows == 0);
        const parameters: ReadSetup.Parameters = users.listParameters(self.user) catch |err| return self.fail(err);
        self.query = query.startExtended(writer, ReadSetup, &parameters) catch |err| return self.fail(err);
        assert(self.query.state == .awaiting_parse);
        assert(writer.written().len > 0);
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const self: *Job = @ptrCast(@alignCast(context));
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

    fn takeRow(self: *Job, row: *query.Row) JobError!void {
        assert(!self.done);
        assert(row.columns == ReadSetup.column_types.len);
        var fields: [ReadSetup.column_types.len]?[]const u8 = undefined;
        for (&fields) |*field| field.* = try row.field();
        try self.take(&fields);
    }

    /// One row's fields, as `query.Row.field` gives them.
    pub fn take(self: *Job, fields: *const [ReadSetup.column_types.len]?[]const u8) JobError!void {
        assert(!self.done);
        assert(self.rows <= characters_per_user_max);
        if (self.empty) return error.SetupRowInvalid;
        if (self.rows == characters_per_user_max) return error.RowsTooMany;
        const zone = account.decodeTimezone(fields[0]) catch return error.SetupTimezoneInvalid;
        const timezone_set = zone.len > 0;
        const play_set = try decodeFlag(fields[1]);
        const email_confirmed = try decodeFlag(fields[2]);
        const ticked = try users.decodeFeatures(fields[3]);
        const new_bytes = fields[6] orelse return error.SetupRowInvalid;
        const alerts_new = query.decodeInt(i64, new_bytes) catch return error.SetupRowInvalid;
        if (alerts_new < 0 or alerts_new > @as(i64, alerts_new_max) + 1) return error.SetupRowInvalid;
        const list = &self.checklist;
        if (self.rows == 0) {
            list.timezone_set = timezone_set;
            list.play_set = play_set;
            list.email_confirmed = email_confirmed;
            list.ticked = ticked;
            list.alerts_new = @intCast(alerts_new);
        } else if (list.timezone_set != timezone_set or list.play_set != play_set or
            list.email_confirmed != email_confirmed or list.ticked != ticked or list.alerts_new != alerts_new)
        {
            return error.SetupRowInvalid;
        }
        const held = try users.decodeScopes(fields[5]);
        if (fields[4] == null) {
            // The person's one row when they have no character: nothing beside it.
            if (self.rows > 0 or held != 0) return error.SetupRowInvalid;
            self.empty = true;
        } else {
            list.countCharacter(try users.decodeName(fields[4]), held);
        }
        self.rows += 1;
        assert(self.rows == list.characters or self.empty);
    }

    fn fail(self: *Job, err: JobError) error{ExchangeFailed} {
        assert(self.failure == null);
        assert(!self.done);
        self.failure = err;
        return error.ExchangeFailed;
    }
};

fn decodeFlag(field: ?[]const u8) Error!bool {
    const bytes = field orelse return error.SetupFlagInvalid;
    return query.decodeBool(bytes) catch return error.SetupFlagInvalid;
}

comptime {
    assert(names_shown_max > 0 and names_shown_max <= characters_per_user_max);
    // Counts and the items fit their integers.
    assert(characters_per_user_max <= std.math.maxInt(u16));
    assert(@as(u32, fixed_items) + 1 + features.all.len <= std.math.maxInt(u8));
    assert(name_size_max <= std.math.maxInt(u8));
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const stand_in = @import("../pg/stand_in.zig");
const stand_in_login = @import("../pg/stand_in_login.zig");

const options: stand_in.Options = .{ .user = "app", .database = "coalition", .password = "pencil" };
const mine_bit: i64 = @as(i64, 1) << features.all[0].id;

/// Runs `job` against a logged-in stand-in holding `store`.
fn runJob(store: *stand_in.Users, job: *Job) error{ExchangeFailed}!void {
    var schema: u32 = 0;
    var server = stand_in.StandIn.init(options, &schema);
    server.state = .ready;
    server.users = store;
    var sent: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&sent);
    const exchange = job.exchange();
    try exchange.start(exchange.context, &writer);
    var answer: [16 * 1024]u8 = undefined;
    var output: stand_in.Output = .{ .buffer = &answer };
    const taken = server.feed(writer.written(), &output) catch unreachable;
    assert(taken == writer.written().len);
    var position: u32 = 0;
    var frames: u32 = 0;
    while (position < output.length) : (frames += 1) {
        assert(frames < 1024);
        const frame = wire.decodeFrame(answer[position..output.length]) catch unreachable;
        position += @intCast(frame.consumed);
        const step = try exchange.receive(exchange.context, frame, &writer);
        if (step == .done) return assert(position == output.length);
    }
    unreachable; // The stand-in answers every statement to its ReadyForQuery.
}

/// Links character `id` named `name` to `user`, with a token holding `held` when not null.
fn addCharacter(store: *stand_in.Users, user: i64, id: i64, name: []const u8, held: ?i64) void {
    assert(store.link(id, user, "owner", name));
    if (held) |scopes| {
        store.plantToken(id);
        store.tokenRow(id).?.scopes = scopes;
    }
}

fn readJob(store: *stand_in.Users, user: i64, job: *Job) !void {
    job.initIn(@intCast(user));
    try runJob(store, job);
    try testing.expectEqual(@as(?JobError, null), job.failure);
    try testing.expect(job.found());
}

test "setup: the stand-in's columns are the statement's" {
    try testing.expectEqual(ReadSetup.column_types.len, stand_in_login.setup_types.len);
    for (ReadSetup.column_types, stand_in_login.setup_types) |kind, letter| {
        const want: u8 = switch (kind) {
            .bool => 'b',
            .int8 => '8',
            .text => 't',
            else => unreachable,
        };
        try testing.expectEqual(want, letter);
    }
}

test "setup job: nothing done, with email on and off" {
    var store: stand_in.Users = .{};
    const user = store.newUser(91000001).?;
    addCharacter(&store, user, 91000001, "Ana Ash", null);
    var job: Job = undefined;
    try readJob(&store, user, &job);
    const list = &job.checklist;
    try testing.expectEqual(@as(u16, 1), list.characters);
    try testing.expectEqual(@as(features.Set, 0), list.ticked);
    try testing.expectEqual(@as(u8, 0), list.done(true));
    try testing.expectEqual(@as(u8, 4), list.total(true));
    try testing.expectEqual(@as(u8, 0), list.done(false));
    try testing.expectEqual(@as(u8, 3), list.total(false));
}

test "setup job: some done, and the characters lacking a feature are named by name" {
    var store: stand_in.Users = .{};
    const user = store.newUser(91000001).?;
    addCharacter(&store, user, 91000003, "Cyd", null);
    addCharacter(&store, user, 91000001, "Bea", @intCast(features.all[0].scopes));
    // A token that covers less than the feature counts as lacking it.
    addCharacter(&store, user, 91000002, "Abe", @intCast(features.all[0].scopes & (features.all[0].scopes - 1)));
    const row = store.userRow(user).?;
    row.features = mine_bit;
    @memcpy(row.timezone[0..3], "UTC");
    row.timezone_len = 3;
    var job: Job = undefined;
    try readJob(&store, user, &job);
    const list = &job.checklist;
    try testing.expect(list.timezone_set and !list.play_set and !list.email_confirmed);
    try testing.expectEqual(@as(u16, 3), list.characters);
    try testing.expect(list.isTicked(0) and !list.featureDone(0));
    const count = &list.counts[0];
    try testing.expectEqual(@as(u16, 1), count.with);
    try testing.expectEqual(@as(u16, 2), count.without);
    try testing.expectEqual(@as(u8, 2), count.shown);
    try testing.expectEqualStrings("Abe", count.names[0].slice());
    try testing.expectEqualStrings("Cyd", count.names[1].slice());
    try testing.expectEqual(@as(u16, 0), count.unnamed());
    // The timezone and a ticked feature, of three fixed items and the feature.
    try testing.expectEqual(@as(u8, 2), list.done(false));
    try testing.expectEqual(@as(u8, 4), list.total(false));
}

test "setup job: all done, and a confirmed email counts only with email on" {
    var store: stand_in.Users = .{};
    const user = store.newUser(91000001).?;
    addCharacter(&store, user, 91000001, "Bea", @intCast(features.all[0].scopes));
    addCharacter(&store, user, 91000002, "Abe", @intCast(features.scopes.known));
    const row = store.userRow(user).?;
    row.features = mine_bit;
    @memcpy(row.timezone[0..3], "UTC");
    row.timezone_len = 3;
    @memcpy(row.availability[0..11], "d 1800-2300");
    row.availability_len = 11;
    var job: Job = undefined;
    try readJob(&store, user, &job);
    try testing.expectEqual(@as(u8, 4), job.checklist.done(false));
    try testing.expectEqual(@as(u8, 4), job.checklist.total(false));
    try testing.expectEqual(@as(u8, 4), job.checklist.done(true));
    try testing.expectEqual(@as(u8, 5), job.checklist.total(true));
    store.contacts[0] = .{ .user = user, .confirmed = .{} };
    try readJob(&store, user, &job);
    try testing.expect(job.checklist.email_confirmed);
    try testing.expectEqual(@as(u8, 5), job.checklist.done(true));
    try testing.expectEqual(job.checklist.total(true), job.checklist.done(true));
    // With email off, a confirmed address is no item at all.
    try testing.expectEqual(job.checklist.total(false), job.checklist.done(false));
    // Another person's confirmed address isn't theirs.
    store.contacts[0].user = user + 1;
    try readJob(&store, user, &job);
    try testing.expect(!job.checklist.email_confirmed);
}

test "setup job: no character leaves a ticked feature undone, and nobody else's characters count" {
    var store: stand_in.Users = .{};
    const user = store.newUser(91000001).?;
    const other = store.newUser(91000009).?;
    addCharacter(&store, other, 91000009, "Zed", @intCast(features.scopes.known));
    addCharacter(&store, other, 91000008, "Yan", null);
    store.userRow(user).?.features = mine_bit;
    var job: Job = undefined;
    try readJob(&store, user, &job);
    try testing.expect(job.empty);
    try testing.expectEqual(@as(u16, 0), job.checklist.characters);
    try testing.expect(!job.checklist.featureDone(0));
    try testing.expectEqual(@as(u16, 0), job.checklist.counts[0].without);
    try testing.expectEqual(@as(u8, 1), job.checklist.done(false));
    try testing.expectEqual(@as(u8, 4), job.checklist.total(false));
    addCharacter(&store, user, 91000001, "Ana", null);
    try readJob(&store, user, &job);
    try testing.expect(!job.empty);
    try testing.expectEqual(@as(u16, 1), job.checklist.characters);
    try testing.expectEqualStrings("Ana", job.checklist.counts[0].names[0].slice());
}

test "setup job: a person Postgres doesn't hold is not found, and a refusal keeps its SQLSTATE" {
    var store: stand_in.Users = .{};
    const user = store.newUser(91000001).?;
    var job: Job = undefined;
    job.initIn(@intCast(user + 1));
    try runJob(&store, &job);
    try testing.expect(!job.found());
    store.refuse_setup = true;
    job.initIn(@intCast(user));
    try runJob(&store, &job);
    try testing.expectEqual(@as(?JobError, error.QueryRefused), job.failure);
    try testing.expectEqualStrings("57014", &job.sqlstate.?);
}

/// A row's fields for `take`, pointing into the given bytes.
fn testFields(
    flags: *const Flags,
    set: *const [8]u8,
    name: ?[]const u8,
    held: *const [8]u8,
) [ReadSetup.column_types.len]?[]const u8 {
    const none_new = struct {
        const bytes: [8]u8 = @splat(0);
    };
    return .{ flags.zone, &flags.bits[0], &flags.bits[1], set, name, held, &none_new.bytes };
}

/// A row's timezone and its two flags.
const Flags = struct { zone: ?[]const u8, bits: [2][1]u8 };

fn int8Bytes(value: i64) [8]u8 {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, value, .big);
    return bytes;
}

test "setup job: 256 characters are counted, ten named, and one more is refused" {
    var job: Job = undefined;
    job.initIn(1);
    const flags: Flags = .{ .zone = "UTC", .bits = .{ .{1}, .{0} } };
    const set = int8Bytes(mine_bit);
    const none = int8Bytes(0);
    const all_scopes = int8Bytes(@intCast(features.scopes.known));
    var name: [5]u8 = undefined;
    for (0..characters_per_user_max) |index| {
        _ = std.fmt.bufPrint(&name, "N{d:0>4}", .{index}) catch unreachable;
        // Every third holds the feature.
        const held = if (index % 3 == 0) &all_scopes else &none;
        try job.take(&testFields(&flags, &set, &name, held));
    }
    const count = &job.checklist.counts[0];
    try testing.expectEqual(@as(u16, 256), job.checklist.characters);
    try testing.expectEqual(@as(u16, 86), count.with);
    try testing.expectEqual(@as(u16, 170), count.without);
    try testing.expectEqual(names_shown_max, count.shown);
    try testing.expectEqual(@as(u16, 160), count.unnamed());
    try testing.expectEqualStrings("N0001", count.names[0].slice());
    try testing.expectEqualStrings("N0014", count.names[9].slice());
    try testing.expectError(error.RowsTooMany, job.take(&testFields(&flags, &set, &name, &none)));
}

test "setup job: a row that disagrees with the first, or sits beside the empty row, is refused" {
    const flags: Flags = .{ .zone = "UTC", .bits = .{ .{0}, .{0} } };
    const other: Flags = .{ .zone = "UTC", .bits = .{ .{1}, .{0} } };
    const unzoned: Flags = .{ .zone = null, .bits = .{ .{0}, .{0} } };
    const bad: Flags = .{ .zone = "UTC", .bits = .{ .{2}, .{0} } };
    const garbled: Flags = .{ .zone = "Europe/Berlin;", .bits = .{ .{0}, .{0} } };
    const set = int8Bytes(mine_bit);
    const unknown = int8Bytes(@as(i64, 1) << 62);
    const none = int8Bytes(0);
    var job: Job = undefined;
    job.initIn(1);
    try job.take(&testFields(&flags, &set, "Ana", &none));
    try testing.expectError(error.SetupRowInvalid, job.take(&testFields(&other, &set, "Bea", &none)));
    try testing.expectError(error.SetupRowInvalid, job.take(&testFields(&unzoned, &set, "Bea", &none)));
    try testing.expectError(error.SetupRowInvalid, job.take(&testFields(&flags, &none, "Bea", &none)));
    // The empty row only alone, and with no scopes.
    try testing.expectError(error.SetupRowInvalid, job.take(&testFields(&flags, &set, null, &none)));
    job.initIn(1);
    const held = int8Bytes(1);
    try testing.expectError(error.SetupRowInvalid, job.take(&testFields(&flags, &set, null, &held)));
    try job.take(&testFields(&flags, &set, null, &none));
    try testing.expectError(error.SetupRowInvalid, job.take(&testFields(&flags, &set, "Ana", &none)));
    job.initIn(1);
    try testing.expectError(error.SetupFlagInvalid, job.take(&testFields(&bad, &set, "Ana", &none)));
    try testing.expectError(error.SetupTimezoneInvalid, job.take(&testFields(&garbled, &set, "Ana", &none)));
    try testing.expectError(error.FeaturesInvalid, job.take(&testFields(&flags, &unknown, "Ana", &none)));
    try testing.expectError(error.NameInvalid, job.take(&testFields(&flags, &set, "", &none)));
}

test "setup job: a well-formed zone no longer built in counts as not set, as the account page shows it" {
    const gone: Flags = .{ .zone = "Mars/Olympus_Mons", .bits = .{ .{0}, .{0} } };
    const kept: Flags = .{ .zone = "Europe/Berlin", .bits = .{ .{0}, .{0} } };
    const none = int8Bytes(0);
    var job: Job = undefined;
    job.initIn(1);
    try job.take(&testFields(&gone, &none, "Ana", &none));
    try testing.expect(!job.checklist.timezone_set);
    job.initIn(1);
    try job.take(&testFields(&kept, &none, "Ana", &none));
    try testing.expect(job.checklist.timezone_set);
}
