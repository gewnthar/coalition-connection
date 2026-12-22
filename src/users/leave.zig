//! A pilot's leave of absence (roadmap core 63, storage): what the account page shows and
//! saves, kept on the user's row.
//!
//! Job:
//!   Say what a leave may hold, write it in the form the users table stores, read it back,
//!   and tell whether it runs at a given moment. A leave is a start and an end, UTC
//!   seconds, with the end after the start and at most `days_max` days later, and an
//!   optional note to leadership. While it runs (from its start, until but not at its
//!   end) the pilot is on the do-not-kick list; it ends on its own at its end, or when the
//!   pilot ends it, which clears it. A leave saved must still have time to run: its end is
//!   after the moment of saving, though its start may already have passed.
//!
//!   A note is valid UTF-8 of at most `note_code_points_max` code points and
//!   `note_size_max` bytes, its outer spaces trimmed, refusing the characters an account
//!   label refuses (label.zig): control characters, the line and paragraph separators and
//!   the bidirectional formatting characters. A note empty once trimmed is none.
//!
//!   Stored, a leave is three columns: `leave_start` and `leave_end` (timestamptz) and
//!   `leave_note` (text), all NULL when there is none. Migration 7 checks that they agree
//!   and repeats the app's bounds on times and on a note's length and trimming; a note's
//!   characters are the app's to check, as with account labels.
//!
//! Inputs:
//!   The page's start, end and note, and the moment of saving; or the columns read back
//!   from Postgres, which are untrusted: every check is a named error.
//!
//! Outputs:
//!   `Leave` and `Note`, the statements that read and save a leave, and the job that runs
//!   either.
//!
//! Limits (src/constants.zig): leave_days_max, leave_note_code_points_max,
//! leave_note_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const label = @import("label.zig");
const users = @import("root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");

pub const days_max: u32 = constants.leave_days_max;
pub const seconds_per_day: i64 = 24 * 60 * 60;
/// Seconds from a leave's start to its end, at most.
pub const seconds_max: i64 = days_max * seconds_per_day;
pub const note_size_max: u32 = constants.leave_note_size_max;
pub const note_code_points_max: u32 = constants.leave_note_code_points_max;
/// The last second a leave may name, 9999-12-31 23:59:59 UTC: well inside what
/// timestamptz holds, so every time saved reads back as it was.
pub const time_max: i64 = 253_402_300_799;

comptime {
    // A note's length fits the u8 that keeps it, and every code point fits its bytes.
    assert(note_size_max <= std.math.maxInt(u8));
    assert(note_code_points_max * 4 <= note_size_max);
    // Migration 7 spells the longest leave in whole hours.
    assert(@rem(seconds_max, 3600) == 0);
    assert(seconds_max > 0 and seconds_max < time_max);
}

pub const Error = error{
    /// A start or end before 1970 or after `time_max`.
    LeaveTimeInvalid,
    /// An end that isn't after the start.
    LeaveEndsBeforeStart,
    /// More than `days_max` days from start to end.
    LeaveTooLong,
    /// An end at or before the moment of saving: the leave is already over.
    LeaveOver,
    /// A note that isn't valid UTF-8.
    NoteNotUtf8,
    /// More than `note_size_max` bytes or `note_code_points_max` code points once trimmed.
    NoteTooLong,
    /// A control or bidirectional formatting character in the note.
    NoteCharacterRefused,
};

/// A note to leadership; a length of 0 means none.
pub const Note = struct {
    bytes: [note_size_max]u8 = undefined,
    len: u8 = 0,

    /// The note's text; empty when there is none.
    pub fn slice(note: *const Note) []const u8 {
        assert(note.len <= note_size_max);
        assert(note.len == 0 or (note.bytes[0] != ' ' and note.bytes[note.len - 1] != ' '));
        return note.bytes[0..note.len];
    }
};

/// The note `text` names: its outer spaces trimmed, then checked. Empty when it names none.
pub fn parseNote(text: []const u8) Error!Note {
    if (!std.unicode.utf8ValidateSlice(text)) return error.NoteNotUtf8;
    const trimmed = std.mem.trim(u8, text, " ");
    if (trimmed.len > note_size_max) return error.NoteTooLong;
    var view = std.unicode.Utf8View.initUnchecked(trimmed).iterator();
    var count: u32 = 0;
    while (view.nextCodepoint()) |code_point| : (count += 1) {
        assert(count < trimmed.len); // Each code point takes at least one byte.
        if (count == note_code_points_max) return error.NoteTooLong;
        if (label.refused(code_point)) return error.NoteCharacterRefused;
    }
    var note: Note = .{ .len = @intCast(trimmed.len) };
    @memcpy(note.bytes[0..trimmed.len], trimmed);
    assert(count <= note_code_points_max);
    assert(std.mem.eql(u8, note.slice(), trimmed));
    return note;
}

pub const Leave = struct {
    /// UTC seconds: the first second on leave.
    start: i64,
    /// UTC seconds: the first second back.
    end: i64,
    note: Note = .{},

    /// A leave the page asks to save at UTC second `now`.
    pub fn init(start: i64, end: i64, note: *const Note, now: i64) Error!Leave {
        assert(note.len <= note_size_max);
        assert(now >= 0);
        const leave = try checked(start, end, note);
        if (end <= now) return error.LeaveOver;
        assert(leave.end > now and leave.end <= time_max);
        assert(std.mem.eql(u8, leave.note.slice(), note.slice()));
        return leave;
    }

    /// Whether the leave runs at UTC second `time`: from its start, until its end.
    pub fn runningAt(leave: *const Leave, time: i64) bool {
        assert(leave.start < leave.end);
        assert(leave.end - leave.start <= seconds_max);
        return leave.start <= time and time < leave.end;
    }
};

/// A leave whose times and note are consistent, with no regard to the present.
fn checked(start: i64, end: i64, note: *const Note) Error!Leave {
    assert(note.len <= note_size_max);
    if (start < 0 or start > time_max or end < 0 or end > time_max) return error.LeaveTimeInvalid;
    if (end <= start) return error.LeaveEndsBeforeStart;
    if (end - start > seconds_max) return error.LeaveTooLong;
    const leave: Leave = .{ .start = start, .end = end, .note = note.* };
    // The whole leave is in range, and its note came across whole.
    assert(leave.start >= 0 and leave.end <= time_max);
    assert(leave.note.len == note.len);
    return leave;
}

/// The leave read back from its three columns, as int8 seconds and text: all NULL is none;
/// anything else must be a leave `Leave.init` could have made, whatever the time now.
pub fn decodeStored(
    start_field: ?[]const u8,
    end_field: ?[]const u8,
    note_field: ?[]const u8,
) error{LeaveInvalid}!?Leave {
    if (start_field == null and end_field == null) {
        if (note_field != null) return error.LeaveInvalid;
        return null;
    }
    const start = query.decodeInt(i64, start_field orelse return error.LeaveInvalid) catch return error.LeaveInvalid;
    const end = query.decodeInt(i64, end_field orelse return error.LeaveInvalid) catch return error.LeaveInvalid;
    var note: Note = .{};
    if (note_field) |text| {
        if (text.len == 0 or text.len > note_size_max) return error.LeaveInvalid;
        note = parseNote(text) catch return error.LeaveInvalid;
        if (note.len != text.len) return error.LeaveInvalid;
    }
    const leave = checked(start, end, &note) catch return error.LeaveInvalid;
    assert(leave.end - leave.start <= seconds_max);
    assert(note_field == null or std.mem.eql(u8, leave.note.slice(), note_field.?));
    return leave;
}

/// Migration 7: each user's leave of absence, NULL until the pilot sets one. The checks
/// repeat the app's (above): the three columns are all NULL or a leave from 1970 to
/// `time_max` whose end is after its start and at most `days_max` days later, in whole
/// hours so no clock change moves it, with a note of 1 to `note_size_max` bytes and
/// `note_code_points_max` characters and no outer spaces.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE users
    \\    ADD COLUMN leave_start timestamptz,
    \\    ADD COLUMN leave_end timestamptz,
    \\    ADD COLUMN leave_note text,
    \\    ADD CONSTRAINT users_leave_check CHECK (
    \\        (leave_start IS NULL AND leave_end IS NULL AND leave_note IS NULL)
    \\        OR (leave_start IS NOT NULL AND leave_end IS NOT NULL
    \\            AND leave_start >= to_timestamp(0) AND leave_end <= to_timestamp({d})
    \\            AND leave_end > leave_start
    \\            AND leave_end <= leave_start + interval '{d} hours'
    \\            AND (leave_note IS NULL OR (octet_length(leave_note) BETWEEN 1 AND {d}
    \\                AND char_length(leave_note) <= {d}
    \\                AND leave_note = btrim(leave_note, ' ')))))
, .{ time_max, @divExact(seconds_max, 3600), note_size_max, note_code_points_max });

/// User `$1`'s leave, as int8 seconds and text; no row when Postgres holds no such user.
pub const ReadLeave = query.Statement(
    "SELECT extract(epoch FROM leave_start)::int8 AS leave_start, " ++
        "extract(epoch FROM leave_end)::int8 AS leave_end, leave_note FROM users WHERE id = $1",
    &.{.int8},
    &.{ .int8, .int8, .text },
);

/// Saves user `$1`'s leave: start `$2` and end `$3` in UTC seconds and note `$4`, all NULL
/// to clear it. Returns the user's ID, or no row when Postgres holds no such user.
pub const SaveLeave = query.Statement(
    "UPDATE users SET leave_start = to_timestamp($2), leave_end = to_timestamp($3), leave_note = $4 " ++
        "WHERE id = $1 RETURNING id",
    &.{ .int8, .int8, .int8, .text },
    &.{.int8},
);

/// `SaveLeave`'s parameters, pointing into `leave`; a null leave clears it.
pub fn saveParameters(user: users.UserId, leave: ?*const Leave) users.Error!SaveLeave.Parameters {
    assert(user > 0);
    assert(leave == null or leave.?.start < leave.?.end);
    const id = (try users.listParameters(user))[0];
    const set = leave orelse return .{ id, null, null, null };
    const note = set.note.slice();
    const parameters: SaveLeave.Parameters = .{
        id,
        .{ .int8 = set.start },
        .{ .int8 = set.end },
        if (note.len == 0) null else .{ .text = note },
    };
    // The note sent is the leave's own bytes, which the job keeps in place while sent.
    assert(parameters[3] == null or parameters[3].?.text.ptr == &set.note.bytes);
    assert(parameters[0].?.int8 > 0);
    return parameters;
}

pub const JobError = users.Error || query.Error || error{
    /// A leave read back that the app refuses.
    LeaveInvalid,
    /// The statement returned more than its one row.
    RowsTooMany,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

/// What the job does: read the user's leave for the page, or save the page's (none ends
/// or cancels it).
pub const Action = enum(u8) { read, save };

/// One Postgres job that runs `ReadLeave` or `SaveLeave` for one user. Like the account
/// job (account.zig), it is a driver `Exchange` whose context is this struct: it must stay
/// where it is until the driver hands back its end. A user Postgres doesn't hold returns
/// no row, and the job ends with `found` false, not an error.
pub const Job = struct {
    action: Action,
    user: users.UserId,
    /// For `read`, what came back once found; for `save`, what it saves.
    leave: ?Leave = null,
    query: query.Query = undefined,
    rows: u8 = 0,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?JobError = null,

    pub fn initRead(user: users.UserId) Job {
        assert(user > 0 and user <= std.math.maxInt(i64));
        const job: Job = .{ .action = .read, .user = user };
        assert(job.leave == null and job.rows == 0);
        return job;
    }

    /// Saves `leave`, or ends the user's leave when it is null.
    pub fn initSave(user: users.UserId, leave: ?*const Leave) Job {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(leave == null or leave.?.start < leave.?.end);
        return .{ .action = .save, .user = user, .leave = if (leave) |set| set.* else null };
    }

    /// The job to submit. `self` must stay put until the driver ends it.
    pub fn exchange(self: *Job) driver.Exchange {
        assert(!self.done and self.rows == 0);
        assert(self.failure == null);
        return .{ .context = self, .start = start, .receive = receive };
    }

    /// Whether Postgres held the user, once the job ended well: the leave was read or saved.
    pub fn found(self: *const Job) bool {
        assert(self.done and self.failure == null);
        assert(self.rows <= 1);
        return self.rows == 1;
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(!self.done and self.rows == 0);
        self.query = self.startQuery(writer) catch |err| return self.fail(err);
        assert(self.query.state == .awaiting_parse);
        assert(writer.written().len > 0);
    }

    /// Writes the action's statement; the save's note points into `self`, which stays put
    /// while the writer holds it.
    fn startQuery(self: *Job, writer: *wire.Writer) JobError!query.Query {
        assert(!self.done and self.rows == 0);
        assert(self.action == .save or self.leave == null);
        switch (self.action) {
            .read => {
                const parameters: ReadLeave.Parameters = try users.listParameters(self.user);
                return query.startExtended(writer, ReadLeave, &parameters);
            },
            .save => {
                const parameters = try saveParameters(self.user, if (self.leave) |*set| set else null);
                return query.startExtended(writer, SaveLeave, &parameters);
            },
        }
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

    /// The one row: the leave read, or the saved user's ID, which must be the job's.
    fn takeRow(self: *Job, row: *query.Row) JobError!void {
        assert(!self.done);
        assert(self.rows <= 1);
        if (self.rows > 0) return error.RowsTooMany;
        switch (self.action) {
            .read => {
                const start_field = try row.field();
                const end_field = try row.field();
                self.leave = try decodeStored(start_field, end_field, try row.field());
            },
            .save => {
                const bytes = (try row.field()) orelse return error.UserIdInvalid;
                const id = query.decodeInt(i64, bytes) catch return error.UserIdInvalid;
                if (id <= 0 or @as(u64, @intCast(id)) != self.user) return error.UserIdInvalid;
            },
        }
        // A leave held, read or saved, is whole.
        assert(self.leave == null or self.leave.?.start < self.leave.?.end);
        self.rows = 1;
    }

    fn fail(self: *Job, err: JobError) error{ExchangeFailed} {
        assert(self.failure == null);
        assert(!self.done);
        self.failure = err;
        return error.ExchangeFailed;
    }
};

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const stand_in = @import("../pg/stand_in.zig");

/// 2026-12-22 00:00:00 UTC, as the moment of saving in these tests.
const today: i64 = 1_798_329_600;

/// `count` copies of `unit`, for tests.
fn repeat(comptime unit: []const u8, comptime count: u32) []const u8 {
    comptime assert(count > 0);
    comptime assert(unit.len > 0);
    const result = comptime filled: {
        var bytes: [unit.len * count]u8 = undefined;
        for (0..count) |index| @memcpy(bytes[index * unit.len ..][0..unit.len], unit);
        break :filled bytes;
    };
    return &result;
}

fn testNote(text: []const u8) Note {
    return parseNote(text) catch unreachable;
}

fn testLeave(start: i64, end: i64, note: []const u8) Leave {
    return Leave.init(start, end, &testNote(note), today) catch unreachable;
}

test "leave: a note is trimmed and checked, and empty is none" {
    try testing.expectEqualStrings("Moving house, back mid-January", (try parseNote("  Moving house, back mid-January ")).slice());
    try testing.expectEqual(@as(u8, 0), (try parseNote("")).len);
    try testing.expectEqual(@as(u8, 0), (try parseNote("   ")).len);
    // At its longest in code points (four bytes each), and one past.
    const longest = repeat("\u{1F680}", note_code_points_max);
    try testing.expectEqual(@as(u8, note_size_max), (try parseNote(longest)).len);
    try testing.expectError(error.NoteTooLong, parseNote(repeat("a", (note_code_points_max + 1))));
    try testing.expectEqual(@as(u8, note_code_points_max), (try parseNote(repeat("a", note_code_points_max))).len);
    var past: [note_size_max + 1]u8 = undefined;
    @memcpy(past[0..note_size_max], longest);
    past[note_size_max] = 'a';
    try testing.expectError(error.NoteTooLong, parseNote(&past));
    try testing.expectError(error.NoteNotUtf8, parseNote("back \xff soon"));
    for ([_][]const u8{ "line\nbreak", "tab\there", "\u{202E}reversed", "\u{2066}isolate", "del\x7f", "\u{2028}" }) |text| {
        try testing.expectError(error.NoteCharacterRefused, parseNote(text));
    }
}

test "leave: a leave saved must run forward, at most the longest, and not be over" {
    const day = seconds_per_day;
    const week = testLeave(today + day, today + 8 * day, "");
    try testing.expectEqual(today + day, week.start);
    try testing.expectEqual(@as(u8, 0), week.note.len);
    // Already started is fine, if it hasn't ended; the longest is allowed, a second more isn't.
    _ = testLeave(today - day, today + 1, "Back soon");
    _ = testLeave(today, today + seconds_max, "");
    const none: Note = .{};
    try testing.expectError(error.LeaveTooLong, Leave.init(today, today + seconds_max + 1, &none, today));
    try testing.expectError(error.LeaveOver, Leave.init(today - day, today, &none, today));
    try testing.expectError(error.LeaveEndsBeforeStart, Leave.init(today + day, today + day, &none, today));
    try testing.expectError(error.LeaveEndsBeforeStart, Leave.init(today + 2 * day, today + day, &none, today));
    try testing.expectError(error.LeaveTimeInvalid, Leave.init(-1, today + day, &none, today));
    // A time out of range is named before an end before the start.
    try testing.expectError(error.LeaveTimeInvalid, Leave.init(-2, -3, &none, today));
    try testing.expectError(error.LeaveTimeInvalid, Leave.init(time_max - day, time_max + 1, &none, today));
    _ = try Leave.init(time_max - day, time_max, &none, today);
    // An end before the start is named before one that is over, and too long before over.
    try testing.expectError(error.LeaveEndsBeforeStart, Leave.init(today - day, today - 2 * day, &none, today));
    try testing.expectError(error.LeaveTooLong, Leave.init(today - seconds_max - 2, today - 1, &none, today));
}

test "leave: it runs from its start until its end, which ends it on its own" {
    const leave = testLeave(today + 100, today + 200, "");
    try testing.expect(!leave.runningAt(today + 99));
    try testing.expect(leave.runningAt(today + 100));
    try testing.expect(leave.runningAt(today + 199));
    try testing.expect(!leave.runningAt(today + 200));
}

/// `value` as a binary int8 field, in `buffer`.
fn int8Field(buffer: *[8]u8, value: i64) []const u8 {
    std.mem.writeInt(i64, buffer, value, .big);
    return buffer;
}

test "leave: one read back is none or a whole leave, and anything else is refused" {
    var a: [8]u8 = undefined;
    var b: [8]u8 = undefined;
    try testing.expectEqual(@as(?Leave, null), try decodeStored(null, null, null));
    const read = (try decodeStored(int8Field(&a, today), int8Field(&b, today + 3600), "On Discord")).?;
    try testing.expectEqual(today, read.start);
    try testing.expectEqual(today + 3600, read.end);
    try testing.expectEqualStrings("On Discord", read.note.slice());
    // A leave long over still reads back: it ended on its own.
    const over = (try decodeStored(int8Field(&a, 1_000), int8Field(&b, 2_000), null)).?;
    try testing.expect(!over.runningAt(today));
    // Times as int8 seconds, or `raw` in place of the start: not an int8 at all.
    const Case = struct { start: ?i64, end: ?i64, note: ?[]const u8, raw: ?[]const u8 = null };
    const bad = [_]Case{
        .{ .start = null, .end = null, .note = "note" },
        .{ .start = today, .end = null, .note = null },
        .{ .start = null, .end = today, .note = null },
        .{ .start = today, .end = today, .note = null },
        .{ .start = today, .end = today + seconds_max + 1, .note = null },
        .{ .start = -5, .end = 55, .note = null },
        .{ .start = time_max - 10, .end = time_max + 1, .note = null },
        .{ .start = null, .end = 825_373_500, .note = null, .raw = "1234" },
        .{ .start = today, .end = today + 1, .note = "" },
        .{ .start = today, .end = today + 1, .note = " padded" },
        .{ .start = today, .end = today + 1, .note = "padded " },
        .{ .start = today, .end = today + 1, .note = "bad\x00byte" },
        .{ .start = today, .end = today + 1, .note = repeat("a", note_code_points_max + 1) },
    };
    for (bad) |case| {
        const start_field = case.raw orelse if (case.start) |seconds| int8Field(&a, seconds) else null;
        const end_field = if (case.end) |seconds| int8Field(&b, seconds) else null;
        try testing.expectError(error.LeaveInvalid, decodeStored(start_field, end_field, case.note));
    }
}

test "leave: migration 7 checks the columns agree, and the stand-in's copies of its limits match" {
    try testing.expect(std.mem.startsWith(u8, schema_sql, "ALTER TABLE users\n    ADD COLUMN leave_start timestamptz,"));
    try testing.expect(std.mem.find(u8, schema_sql, "(leave_start IS NULL AND leave_end IS NULL AND leave_note IS NULL)\n") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "AND leave_end > leave_start\n") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "AND leave_end <= leave_start + interval '4320 hours'\n") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "octet_length(leave_note) BETWEEN 1 AND 240\n") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "AND char_length(leave_note) <= 60\n") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "leave_start >= to_timestamp(0) AND leave_end <= to_timestamp(253402300799)\n") != null);
    try testing.expect(std.mem.endsWith(u8, schema_sql, "AND leave_note = btrim(leave_note, ' ')))))"));
    try testing.expectEqual(seconds_max, stand_in.leave_seconds_max);
    try testing.expectEqual(note_size_max, stand_in.leave_note_size_max);
    try testing.expectEqual(note_code_points_max, stand_in.leave_note_code_points_max);
    try testing.expectEqual(time_max, stand_in.leave_time_max);
}

test "saveParameters: the times as int8 seconds, an empty note and no leave as NULL" {
    const leave = testLeave(today, today + 60, "Away");
    const set = try saveParameters(7, &leave);
    try testing.expectEqual(@as(i64, 7), set[0].?.int8);
    try testing.expectEqual(today, set[1].?.int8);
    try testing.expectEqual(today + 60, set[2].?.int8);
    try testing.expectEqualStrings("Away", set[3].?.text);
    const quiet = try saveParameters(7, &testLeave(today, today + 60, ""));
    try testing.expect(quiet[3] == null);
    const cleared = try saveParameters(7, null);
    try testing.expect(cleared[1] == null and cleared[2] == null and cleared[3] == null);
    try testing.expectError(error.UserIdInvalid, saveParameters(@as(u64, std.math.maxInt(i64)) + 1, &leave));
}

const options: stand_in.Options = .{ .user = "app", .database = "coalition", .password = "pencil" };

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

fn readBack(store: *stand_in.Users, user: users.UserId) !?Leave {
    var job: Job = .initRead(user);
    try runJob(store, &job);
    try testing.expect(job.found());
    return job.leave;
}

test "leave job: a new user has none, what is saved reads back, and ending it clears it" {
    var store: stand_in.Users = .{};
    const user: users.UserId = @intCast(store.newUser(90000001).?);
    try testing.expectEqual(@as(?Leave, null), try readBack(&store, user));
    const longest = repeat("\u{1F680}", note_code_points_max);
    const wanted = testLeave(today, today + seconds_max, longest);
    var save: Job = .initSave(user, &wanted);
    try runJob(&store, &save);
    try testing.expect(save.found());
    const row = store.userRow(@intCast(user)).?;
    try testing.expectEqual(@as(?i64, today + seconds_max), row.leave_end);
    const read = (try readBack(&store, user)).?;
    try testing.expectEqual(wanted.start, read.start);
    try testing.expectEqual(wanted.end, read.end);
    try testing.expectEqualStrings(longest, read.note.slice());
    var end: Job = .initSave(user, null);
    try runJob(&store, &end);
    try testing.expect(end.found());
    try testing.expect(row.leave_start == null and row.leave_end == null and row.leaveNoteSlice() == null);
    try testing.expectEqual(@as(?Leave, null), try readBack(&store, user));
}

test "leave job: a user Postgres doesn't hold is not found, and a refusal keeps its SQLSTATE" {
    var store: stand_in.Users = .{};
    const user: users.UserId = @intCast(store.newUser(90000001).?);
    var read: Job = .initRead(user + 1);
    try runJob(&store, &read);
    try testing.expect(!read.found());
    const wanted = testLeave(today, today + 60, "");
    var save: Job = .initSave(user + 1, &wanted);
    try runJob(&store, &save);
    try testing.expect(!save.found());
    try testing.expect(store.userRow(@intCast(user)).?.leave_start == null);
    store.refuse_leave = true;
    var refused: Job = .initSave(user, &wanted);
    try runJob(&store, &refused);
    try testing.expectEqual(@as(?JobError, error.QueryRefused), refused.failure);
    try testing.expectEqualStrings("57014", &refused.sqlstate.?);
    try testing.expect(store.userRow(@intCast(user)).?.leave_start == null);
}

test "leave job: a stored leave the app refuses, another user's ID or a second row fails the job" {
    var store: stand_in.Users = .{};
    const user: users.UserId = @intCast(store.newUser(90000001).?);
    const row = store.userRow(@intCast(user)).?;
    row.leave_start = today;
    row.leave_end = today;
    var read: Job = .initRead(user);
    try testing.expectError(error.ExchangeFailed, runJob(&store, &read));
    try testing.expectEqual(@as(?JobError, error.LeaveInvalid), read.failure);
    var bytes: [32]u8 = undefined;
    var save: Job = .initSave(user, null);
    var other = idRow(&bytes, @intCast(user + 1));
    try testing.expectError(error.UserIdInvalid, save.takeRow(&other));
    var own = idRow(&bytes, @intCast(user));
    try save.takeRow(&own);
    var second = idRow(&bytes, @intCast(user));
    try testing.expectError(error.RowsTooMany, save.takeRow(&second));
}

/// A DataRow's body with the one int8 column, as `query.Row` reads it.
fn idRow(buffer: *[32]u8, id: i64) query.Row {
    std.mem.writeInt(i16, buffer[0..2], 1, .big);
    std.mem.writeInt(i32, buffer[2..6], 8, .big);
    std.mem.writeInt(i64, buffer[6..14], id, .big);
    return .{ .reader = .{ .body = buffer[0..14], .position = 2 }, .columns = 1 };
}

/// Sends `SaveLeave` with raw values to a stand-in holding `store`, as a statement that
/// skipped the app's checks would; whether migration 7's check refused it (23514).
fn saveRefused(store: *stand_in.Users, user: i64, start_time: ?i64, end_time: ?i64, note: ?[]const u8) !bool {
    var schema: u32 = 0;
    var server = stand_in.StandIn.init(options, &schema);
    server.state = .ready;
    server.users = store;
    var sent: [1024]u8 = undefined;
    var writer: wire.Writer = .init(&sent);
    const parameters: SaveLeave.Parameters = .{
        .{ .int8 = user },
        if (start_time) |seconds| .{ .int8 = seconds } else null,
        if (end_time) |seconds| .{ .int8 = seconds } else null,
        if (note) |text| .{ .text = text } else null,
    };
    _ = try query.startExtended(&writer, SaveLeave, &parameters);
    var answer: [1024]u8 = undefined;
    var output: stand_in.Output = .{ .buffer = &answer };
    _ = try server.feed(writer.written(), &output);
    return std.mem.find(u8, answer[0..output.length], "C23514") != null;
}

test "leave job: the stand-in makes migration 7's check, so a leave the app refuses is never stored" {
    var store: stand_in.Users = .{};
    const user = store.newUser(90000001).?;
    const Case = struct { start: ?i64, end: ?i64, note: ?[]const u8 };
    const refused = [_]Case{
        .{ .start = null, .end = null, .note = "orphan" },
        .{ .start = today, .end = null, .note = null },
        .{ .start = null, .end = today, .note = null },
        .{ .start = today, .end = today, .note = null },
        .{ .start = today, .end = today - 1, .note = null },
        .{ .start = today, .end = today + seconds_max + 1, .note = null },
        .{ .start = -5, .end = 55, .note = null },
        .{ .start = time_max - 10, .end = time_max + 1, .note = null },
        .{ .start = today, .end = today + 1, .note = repeat("a", note_code_points_max + 1) },
        .{ .start = today, .end = today + 1, .note = "bad \xff byte" },
        .{ .start = today, .end = today + 1, .note = "" },
        .{ .start = today, .end = today + 1, .note = "trailing " },
        .{ .start = today, .end = today + 1, .note = " leading" },
    };
    for (refused) |case| {
        try testing.expect(try saveRefused(&store, user, case.start, case.end, case.note));
        try testing.expect(store.userRow(user).?.leave_start == null);
    }
    // What the app writes passes, the longest included, and so does all NULL.
    try testing.expect(!try saveRefused(&store, user, today, today + seconds_max, repeat("\u{1F680}", note_code_points_max)));
    try testing.expectEqual(@as(?i64, today), store.userRow(user).?.leave_start);
    try testing.expect(!try saveRefused(&store, user, 0, 1, repeat("a", note_code_points_max)));
    try testing.expect(!try saveRefused(&store, user, time_max - 1, time_max, null));
    try testing.expectEqual(@as(?i64, time_max), store.userRow(user).?.leave_end);
    try testing.expect(!try saveRefused(&store, user, null, null, null));
    try testing.expect(store.userRow(user).?.leave_start == null);
}
