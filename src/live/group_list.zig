//! The groups page's read (roadmap core 58): what one pilot sees of the groups.
//!
//! Job:
//!   Read, in one statement, the four parts of the pilot's groups page (groups_page.zig):
//!   the requests waiting on groups the pilot leads, oldest first, with the asker's main and
//!   note; the pilot's own groups, by name, with their leader mark; the pilot's own waiting
//!   requests, by name; and one page of the open and request groups the pilot is neither in
//!   nor waiting on, by name, with their descriptions. A hidden group never shows to a pilot
//!   outside it: it is only ever in the pilot's own groups.
//!
//!   The pilot is the session's user, passed in by the caller; nothing here reads it from
//!   the request. The read changes nothing: every change goes through the group statements
//!   of src/storage/groups.zig.
//!
//!   Each part keeps at most its own number of rows and the count of all of its rows, so the
//!   page can say what it left out. A pilot's groups and waiting requests together are at
//!   most `places_max`, which Postgres enforces, so the page shows every one of them.
//!
//! Inputs:
//!   The pilot's user ID and the page of joinable groups wanted (0 is the first). The
//!   backend's answers, one message at a time. Rows read back are untrusted: each column is
//!   checked with a named error, and text the app's rules would refuse fails the job rather
//!   than show something it can't vouch for.
//!
//! Outputs:
//!   The parts' rows and totals once the job ends well; on any failure `failure` (and
//!   `sqlstate` for a refused statement) says why.
//!
//! Like the admin reads (admin/group_reads.zig), the job is a driver `Exchange` whose
//! context is the job: it must stay where it is until the driver hands back its end.
//!
//! Limits (src/constants.zig): groups_page_rows_max, groups_per_user_max, groups_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const rules = @import("../access/groups.zig");
const reads = @import("../admin/group_reads.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");

/// Rows of the requests waiting on groups the pilot leads, and of joinable groups a page.
pub const rows_max: u32 = constants.groups_page_rows_max;
/// The pilot's groups and waiting requests together: every one of them.
pub const places_max: u32 = constants.groups_per_user_max;
/// The most requests that can wait on the groups one pilot leads: every user on every
/// group, bounded as the admin requests list is.
pub const lead_total_max: u64 = reads.requests_total_max;
/// The most groups a pilot can be offered.
pub const open_total_max: u64 = constants.groups_max;
/// The last page of joinable groups.
pub const page_max: u32 = @intCast((open_total_max - 1) / rows_max);

comptime {
    assert(rows_max > 0 and rows_max <= std.math.maxInt(u8));
    assert(places_max > 0 and places_max <= std.math.maxInt(u16));
    // The offset of the last page fits int8 and the row numbers fit u32.
    assert(@as(u64, page_max) * rows_max + rows_max <= std.math.maxInt(u32));
    assert(lead_total_max <= std.math.maxInt(u32));
}

/// The four parts, in the order the statement answers them.
pub const Part = enum(u8) { lead, member, asking, open };

/// The pilot's groups page: the pilot ($1) and the offset of the joinable groups ($2). Each
/// row is (part, its number in its part from 1, group, group name, kind, leader mark, asker,
/// asker's main, note or description, the count of its part). The first CTE is the pilot's
/// own memberships, which every part but their requests reads.
pub const ReadPage = query.Statement(std.fmt.comptimePrint(
    "WITH member_groups AS (SELECT group_id, leader FROM group_members WHERE user_id = $1) " ++
        "(SELECT 0::int8 AS part, row_number() OVER (ORDER BY r.asked_at, r.group_id, r.user_id) AS at, r.group_id, g.name, g.kind, " ++
        "false AS leader, r.user_id, c.name AS main, r.note AS text, count(*) OVER () AS total FROM group_requests r " ++
        "JOIN groups g ON g.id = r.group_id JOIN member_groups l ON l.group_id = r.group_id AND l.leader " ++
        "JOIN users u ON u.id = r.user_id LEFT JOIN characters c ON c.user_id = u.id AND c.character_id = u.main_character_id " ++
        "WHERE g.kind <> 'hidden' ORDER BY 2 LIMIT {d}) " ++
        "UNION ALL (SELECT 1, row_number() OVER (ORDER BY g.name COLLATE \"C\", g.id), g.id, g.name, g.kind, m.leader, NULL::int8, " ++
        "NULL::text, NULL::text, count(*) OVER () FROM member_groups m JOIN groups g ON g.id = m.group_id ORDER BY 2 LIMIT {d}) " ++
        "UNION ALL (SELECT 2, row_number() OVER (ORDER BY g.name COLLATE \"C\", g.id), g.id, g.name, g.kind, false, NULL::int8, " ++
        "NULL::text, NULL::text, count(*) OVER () FROM group_requests r JOIN groups g ON g.id = r.group_id WHERE r.user_id = $1 " ++
        "ORDER BY 2 LIMIT {d}) " ++
        "UNION ALL (SELECT 3, row_number() OVER (ORDER BY g.name COLLATE \"C\", g.id), g.id, g.name, g.kind, false, NULL::int8, " ++
        "NULL::text, g.description, count(*) OVER () FROM groups g WHERE g.kind IN ('open', 'request') " ++
        "AND NOT EXISTS (SELECT 1 FROM member_groups m WHERE m.group_id = g.id) " ++
        "AND NOT EXISTS (SELECT 1 FROM group_requests r WHERE r.group_id = g.id AND r.user_id = $1) ORDER BY 2 LIMIT {d} OFFSET $2) " ++
        "ORDER BY 1, 2",
    .{ rows_max, places_max, places_max, rows_max },
), &.{ .int8, .int8 }, &.{ .int8, .int8, .int8, .text, .text, .bool, .int8, .text, .text, .int8 });

pub const Error = reads.Error || error{
    /// A part read back that is null, not an int8, none of the four, or before the part of
    /// a row already read.
    PartInvalid,
    /// A row's number in its part that is null, not an int8, or not the next one.
    NumberInvalid,
    /// A row whose columns don't fit its part, such as an asker on the pilot's own group.
    ColumnsInvalid,
};

/// A request waiting on a group the pilot leads.
pub const LeadRow = struct {
    group: u64,
    group_name: rules.Name,
    user: u64,
    main: reads.MainName,
    note: rules.Text,
};

/// One of the pilot's groups, or one they wait on.
pub const OwnRow = struct {
    group: u64,
    name: rules.Name,
    kind: rules.Kind,
    leader: bool,
};

/// A group the pilot may join or ask to join.
pub const OpenRow = struct {
    group: u64,
    name: rules.Name,
    kind: rules.Kind,
    description: rules.Text,
};

/// The read's job: the pilot and the page of joinable groups wanted.
pub const Job = struct {
    user: u64,
    page: u32,
    query: query.Query = undefined,
    lead: [rows_max]LeadRow = undefined,
    /// The pilot's groups, then their waiting requests, by name each.
    own: [places_max]OwnRow = undefined,
    open: [rows_max]OpenRow = undefined,
    /// Rows kept of each part, and the count of all of each part's rows.
    counts: [4]u32 = @splat(0),
    totals: [4]u64 = @splat(0),
    /// The part of the last row read; rows come in the parts' order.
    last: Part = .lead,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    pub fn init(user: u64, page: u32) Job {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(page <= page_max);
        return .{ .user = user, .page = page };
    }

    /// The job to submit. `self` must stay put until the driver ends it.
    pub fn exchange(self: *Job) driver.Exchange {
        assert(!self.done and self.failure == null);
        assert(self.rowsRead() == 0);
        return .{ .context = self, .start = start, .receive = receive };
    }

    /// The requests waiting on groups the pilot leads, once the job ended well.
    pub fn leading(self: *const Job) []const LeadRow {
        assert(self.done and self.failure == null);
        assert(self.counts[0] <= rows_max);
        return self.lead[0..self.counts[0]];
    }

    /// The pilot's groups, once the job ended well.
    pub fn memberships(self: *const Job) []const OwnRow {
        assert(self.done and self.failure == null);
        assert(self.counts[1] + self.counts[2] <= places_max);
        return self.own[0..self.counts[1]];
    }

    /// The pilot's waiting requests, once the job ended well.
    pub fn asking(self: *const Job) []const OwnRow {
        assert(self.done and self.failure == null);
        assert(self.counts[1] + self.counts[2] <= places_max);
        return self.own[self.counts[1] .. self.counts[1] + self.counts[2]];
    }

    /// The page of joinable groups, once the job ended well.
    pub fn joinable(self: *const Job) []const OpenRow {
        assert(self.done and self.failure == null);
        assert(self.counts[3] <= rows_max);
        return self.open[0..self.counts[3]];
    }

    /// The count of all of `part`'s rows, once the job ended well.
    pub fn total(self: *const Job, part: Part) u64 {
        assert(self.done and self.failure == null);
        const at = @backingInt(part);
        assert(self.counts[at] <= self.totals[at]);
        return self.totals[at];
    }

    fn rowsRead(self: *const Job) u32 {
        assert(self.counts[1] + self.counts[2] <= places_max);
        const sum = self.counts[0] + self.counts[1] + self.counts[2] + self.counts[3];
        assert(sum <= 2 * rows_max + places_max);
        return sum;
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(!self.done and self.rowsRead() == 0);
        const offset: i64 = @as(i64, self.page) * rows_max;
        const parameters: ReadPage.Parameters = .{ .{ .int8 = @intCast(self.user) }, .{ .int8 = offset } };
        self.query = query.startExtended(writer, ReadPage, &parameters) catch |err| return self.fail(err);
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

    /// One row: its part, then its number in the part, which must be the next one, then the
    /// columns its part has, then the part's count, which every row of the part repeats.
    fn takeRow(self: *Job, fields: *query.Row) Error!void {
        assert(!self.done);
        const part = try decodePart(try fields.field(), self.last);
        const at = @backingInt(part);
        const kept = self.counts[at];
        const first: u64 = if (part == .open) @as(u64, self.page) * rows_max else 0;
        const number = query.decodeInt(i64, (try fields.field()) orelse return error.NumberInvalid) catch return error.NumberInvalid;
        if (number < 1 or @as(u64, @intCast(number)) != first + kept + 1) return error.NumberInvalid;
        if (kept == partRowsMax(part) or (part == .asking and self.counts[1] + kept == places_max)) return error.RowsTooMany;
        switch (part) {
            .lead => self.lead[kept] = try decodeLead(fields),
            .member => self.own[kept] = try decodeOwn(fields, part),
            .asking => self.own[self.counts[1] + kept] = try decodeOwn(fields, part),
            .open => self.open[kept] = try decodeOpen(fields),
        }
        const part_total = try reads.decodeTotal(try fields.field(), partTotalMax(part));
        if (part_total < first + kept + 1 or (kept > 0 and part_total != self.totals[at])) return error.TotalInvalid;
        if (part == .asking and self.totals[1] + part_total > places_max) return error.TotalInvalid;
        self.totals[at] = part_total;
        self.counts[at] = kept + 1;
        self.last = part;
        assert(self.counts[at] <= self.totals[at]);
    }

    fn fail(self: *Job, err: Error) error{ExchangeFailed} {
        assert(self.failure == null);
        assert(!self.done);
        self.failure = err;
        return error.ExchangeFailed;
    }
};

fn partRowsMax(part: Part) u32 {
    const result: u32 = switch (part) {
        .lead, .open => rows_max,
        .member, .asking => places_max,
    };
    assert(result > 0);
    assert(result <= places_max or result == rows_max);
    return result;
}

fn partTotalMax(part: Part) u64 {
    const result: u64 = switch (part) {
        .lead => lead_total_max,
        .member, .asking => places_max,
        .open => open_total_max,
    };
    assert(result >= partRowsMax(part) or part == .open);
    assert(result <= reads.requests_total_max);
    return result;
}

/// The part a row names: one of the four, never before `last`, the part of the row before.
fn decodePart(field: ?[]const u8, last: Part) Error!Part {
    assert(@backingInt(last) <= @backingInt(Part.open));
    const bytes = field orelse return error.PartInvalid;
    const value = query.decodeInt(i64, bytes) catch return error.PartInvalid;
    if (value < 0 or value > @backingInt(Part.open)) return error.PartInvalid;
    const part: Part = @fromBackingInt(@intCast(value));
    if (@backingInt(part) < @backingInt(last)) return error.PartInvalid;
    assert(@backingInt(part) >= @backingInt(last));
    return part;
}

fn decodeLead(fields: *query.Row) Error!LeadRow {
    const group = try reads.decodeGroupId(try fields.field());
    const group_name = try reads.decodeName(try fields.field());
    // Hidden groups take no requests.
    if (try reads.decodeKind(try fields.field()) == .hidden) return error.ColumnsInvalid;
    if (try decodeLeader(try fields.field())) return error.ColumnsInvalid;
    const row: LeadRow = .{
        .group = group,
        .group_name = group_name,
        .user = try reads.decodeUserId(try fields.field()),
        .main = try reads.MainName.read(try fields.field()),
        .note = try reads.decodeText(try fields.field()),
    };
    assert(row.group > 0 and row.user > 0);
    assert(row.group_name.len > 0);
    return row;
}

/// One of the pilot's groups (`member`, with its leader mark) or requests (`asking`, never
/// a leader, never hidden): no asker, main or text.
fn decodeOwn(fields: *query.Row, part: Part) Error!OwnRow {
    assert(part == .member or part == .asking);
    const group = try reads.decodeGroupId(try fields.field());
    const name = try reads.decodeName(try fields.field());
    const kind = try reads.decodeKind(try fields.field());
    const leader = try decodeLeader(try fields.field());
    if (part == .asking and (leader or kind == .hidden)) return error.ColumnsInvalid;
    for (0..3) |_| if (try fields.field() != null) return error.ColumnsInvalid;
    const row: OwnRow = .{ .group = group, .name = name, .kind = kind, .leader = leader };
    assert(row.group > 0 and row.name.len > 0);
    assert(part == .member or !row.leader);
    return row;
}

/// A joinable group: open or request, with its description, and no asker or main.
fn decodeOpen(fields: *query.Row) Error!OpenRow {
    const group = try reads.decodeGroupId(try fields.field());
    const name = try reads.decodeName(try fields.field());
    const kind = try reads.decodeKind(try fields.field());
    if (kind == .hidden or try decodeLeader(try fields.field())) return error.ColumnsInvalid;
    for (0..2) |_| if (try fields.field() != null) return error.ColumnsInvalid;
    const row: OpenRow = .{ .group = group, .name = name, .kind = kind, .description = try reads.decodeText(try fields.field()) };
    assert(row.group > 0 and row.name.len > 0);
    assert(row.kind != .hidden);
    return row;
}

fn decodeLeader(field: ?[]const u8) Error!bool {
    const bytes = field orelse return error.LeaderFlagInvalid;
    const leader = query.decodeBool(bytes) catch return error.LeaderFlagInvalid;
    assert(bytes.len == 1);
    assert(leader == (bytes[0] == 1));
    return leader;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// A field of a test row: an int8, a bool, text, or NULL.
const Field = union(enum) { int: i64, flag: bool, text: []const u8, null };

/// Hands `job` one row of `fields`, as the backend would send it.
fn feed(job: *Job, fields: []const Field) Error!void {
    var bytes: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    writer.writeInt(i16, @intCast(fields.len), .big) catch unreachable;
    for (fields) |field| switch (field) {
        .int => |value| {
            writer.writeInt(i32, 8, .big) catch unreachable;
            writer.writeInt(i64, value, .big) catch unreachable;
        },
        .flag => |value| {
            writer.writeInt(i32, 1, .big) catch unreachable;
            writer.writeByte(@intFromBool(value)) catch unreachable;
        },
        .text => |value| {
            writer.writeInt(i32, @intCast(value.len), .big) catch unreachable;
            writer.writeAll(value) catch unreachable;
        },
        .null => writer.writeInt(i32, -1, .big) catch unreachable,
    };
    var row: query.Row = .{ .reader = .init(writer.buffered()), .columns = @intCast(fields.len) };
    _ = try row.reader.int16();
    return job.takeRow(&row);
}

fn leadFields(at: i64, total: i64) [10]Field {
    return .{ .{ .int = 0 }, .{ .int = at }, .{ .int = 7 }, .{ .text = "Caps" }, .{ .text = "request" }, .{ .flag = false }, .{ .int = 3 }, .{ .text = "Dee Eff" }, .{ .text = "Hi" }, .{ .int = total } };
}

fn ownFields(part: i64, at: i64, leader: bool, total: i64) [10]Field {
    return .{ .{ .int = part }, .{ .int = at }, .{ .int = 8 + at }, .{ .text = "Miners" }, .{ .text = "open" }, .{ .flag = leader }, .null, .null, .null, .{ .int = total } };
}

fn openFields(at: i64, kind: []const u8, total: i64) [10]Field {
    return .{ .{ .int = 3 }, .{ .int = at }, .{ .int = 20 + at }, .{ .text = "Haulers" }, .{ .text = kind }, .{ .flag = false }, .null, .null, .{ .text = "Big ships" }, .{ .int = total } };
}

test "group list: the statement names its CTE, and the last page reaches the last group" {
    try testing.expect(std.mem.startsWith(u8, ReadPage.text, "WITH member_groups AS ("));
    // The stand-in Postgres keeps copies of the parts' limits.
    const stand_in = @import("../pg/stand_in.zig");
    try testing.expectEqual(rows_max, stand_in.groups_page_rows_max);
    try testing.expectEqual(places_max, stand_in.group_places_per_user_max);
    try testing.expect(@as(u64, page_max) * rows_max < open_total_max);
    try testing.expect(@as(u64, page_max + 1) * rows_max >= open_total_max);
}

test "group list: rows of each part are kept in their place, and a part's count may exceed its rows" {
    var job: Job = .init(5, 1);
    try feed(&job, &leadFields(1, 70));
    try feed(&job, &ownFields(1, 1, true, 2));
    try feed(&job, &ownFields(1, 2, false, 2));
    try feed(&job, &ownFields(2, 1, false, 1));
    // The second page of joinable groups starts at row 65.
    try feed(&job, &openFields(65, "open", 66));
    try feed(&job, &openFields(66, "request", 66));
    job.done = true;
    try testing.expectEqual(@as(usize, 1), job.leading().len);
    try testing.expectEqual(@as(u64, 70), job.total(.lead));
    try testing.expectEqualStrings("Dee Eff", job.leading()[0].main.slice().?);
    try testing.expectEqual(@as(usize, 2), job.memberships().len);
    try testing.expect(job.memberships()[0].leader and !job.memberships()[1].leader);
    try testing.expectEqual(@as(usize, 1), job.asking().len);
    try testing.expectEqual(@as(u64, 9), job.asking()[0].group);
    try testing.expectEqual(@as(usize, 2), job.joinable().len);
    try testing.expectEqual(rules.Kind.request, job.joinable()[1].kind);
    try testing.expectEqualStrings("Big ships", job.joinable()[0].description.slice());
}

test "group list: each row is checked against its part, its number and its count" {
    var job: Job = .init(5, 0);
    try feed(&job, &ownFields(1, 1, false, 2));
    // A part before the last row's, a part past the four, a number out of turn.
    try testing.expectError(error.PartInvalid, feed(&job, &leadFields(1, 1)));
    var bad = ownFields(1, 2, false, 2);
    bad[0] = .{ .int = 4 };
    try testing.expectError(error.PartInvalid, feed(&job, &bad));
    try testing.expectError(error.NumberInvalid, feed(&job, &ownFields(1, 3, false, 2)));
    // A count that changes within the part, or is below the rows read.
    try testing.expectError(error.TotalInvalid, feed(&job, &ownFields(1, 2, false, 3)));
    try testing.expectError(error.TotalInvalid, feed(&job, &ownFields(1, 2, false, 1)));
    // A request of the pilot's own with a leader mark, or an asker on one of their groups.
    try testing.expectError(error.ColumnsInvalid, feed(&job, &ownFields(2, 1, true, 1)));
    bad = ownFields(1, 2, false, 2);
    bad[6] = .{ .int = 3 };
    try testing.expectError(error.ColumnsInvalid, feed(&job, &bad));
    // Groups and requests together beyond what Postgres lets one pilot hold.
    try testing.expectError(error.TotalInvalid, feed(&job, &ownFields(2, 1, false, places_max)));
    // A hidden group offered to join, or a request waiting on a hidden group.
    try testing.expectError(error.ColumnsInvalid, feed(&job, &openFields(1, "hidden", 1)));
    var lead: Job = .init(5, 0);
    var hidden = leadFields(1, 1);
    hidden[4] = .{ .text = "hidden" };
    try testing.expectError(error.ColumnsInvalid, feed(&lead, &hidden));
    var first: Job = .init(5, 2);
    // The third page's first joinable group is row 129.
    try testing.expectError(error.NumberInvalid, feed(&first, &openFields(1, "open", 200)));
    try testing.expectError(error.TotalInvalid, feed(&first, &openFields(129, "open", 128)));
    try feed(&first, &openFields(129, "open", 129));
}

test "group list: no part keeps more rows than it holds" {
    var job: Job = .init(5, 0);
    for (0..rows_max) |at| try feed(&job, &leadFields(@intCast(at + 1), rows_max + 1));
    try testing.expectError(error.RowsTooMany, feed(&job, &leadFields(rows_max + 1, rows_max + 1)));
    var own: Job = .init(5, 0);
    for (0..places_max - 1) |at| try feed(&own, &ownFields(1, @intCast(at + 1), false, places_max - 1));
    try feed(&own, &ownFields(2, 1, false, 1));
    try testing.expectError(error.RowsTooMany, feed(&own, &ownFields(2, 2, false, 2)));
}
