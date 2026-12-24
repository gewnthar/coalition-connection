//! The groups admin pages' reads (roadmap core 57): every group, one group with its
//! members, every waiting request, and the person a character's name belongs to.
//!
//! Job:
//!   Read one page of rows for the groups admin pages (group_pages.zig), oldest first,
//!   `rows_max` a page, with the count of all of them so the page knows whether older or
//!   newer ones are left. The groups list shows each group's kind, member and waiting
//!   counts, how many leaders it has and the names of the first `leader_names_max` of
//!   them, by name. One group's page shows its name, description and kind, then its
//!   members by when they joined: each one's main and leader mark. The requests page shows
//!   every waiting request by when it was made: the group, the person's main and the note.
//!   The person read finds whose character has exactly a given name, for adding someone
//!   to a group by any of their characters.
//!
//!   These reads change nothing: every change goes through the group statements of
//!   src/storage/groups.zig, which write their own audit entries.
//!
//! Inputs:
//!   The page wanted (0 is the oldest rows); a group's ID; a character's name. The
//!   backend's answers, one message at a time. Rows read back are untrusted: each column
//!   is parsed with a named error, and text the app would refuse fails the job rather
//!   than show something it can't vouch for.
//!
//! Outputs:
//!   `rows[0..count]` and `total` once the job ends well; on any failure `failure` (and
//!   `sqlstate` for a refused statement) says why.
//!
//! Like the do-not-kick list (leave_list.zig), each job is a driver `Exchange` whose
//! context is the job: it must stay where it is until the driver hands back its end.
//!
//! Limits (src/constants.zig): admin_group_rows_max, groups_max, users_max,
//! groups_per_user_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("../users/root.zig");
const leave = @import("../users/leave.zig");
const rules = @import("../access/groups.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");

pub const rows_max: u32 = constants.admin_group_rows_max;
/// Leaders the groups list names for one group; the rest are counted.
pub const leader_names_max: u32 = 3;
/// Bytes of the leaders' names as the list reads them: up to `leader_names_max` names,
/// each on a line of its own. A name holds no line break, while it may hold a comma.
pub const leader_names_size_max: u32 = leader_names_max * users.name_size_max + (leader_names_max - 1);

/// The most rows each list can hold: every group; every user in one group; every user
/// waiting on as many groups as they may.
pub const groups_total_max: u64 = constants.groups_max;
pub const members_total_max: u64 = constants.users_max;
pub const requests_total_max: u64 = @as(u64, constants.users_max) * constants.groups_per_user_max;

/// The last page each list can have.
pub const groups_page_max: u32 = pageMax(groups_total_max);
pub const members_page_max: u32 = pageMax(members_total_max);
pub const requests_page_max: u32 = pageMax(requests_total_max);

fn pageMax(comptime total: u64) u32 {
    comptime assert(total > 0);
    return @intCast((total - 1) / rows_max);
}

comptime {
    assert(rows_max > 0 and rows_max <= std.math.maxInt(u8));
    // The offset of the last page fits int8 and the page number fits u32.
    assert(@as(u64, requests_page_max) * rows_max < std.math.maxInt(i64));
    assert(leader_names_size_max <= std.math.maxInt(u8));
}

/// The groups, oldest first: each one's ID, name, kind, members, waiting requests, leaders
/// and the first leaders' mains by name, and how many groups there are. $1 is the offset.
pub const ListGroups = query.Statement(std.fmt.comptimePrint(
    "WITH admin_groups AS (SELECT g.id, g.name, g.kind, count(*) OVER () AS total FROM groups g ORDER BY g.id LIMIT {d} OFFSET $1) " ++
        "SELECT a.id, a.name, a.kind, " ++
        "(SELECT count(*) FROM group_members m WHERE m.group_id = a.id), " ++
        "(SELECT count(*) FROM group_requests r WHERE r.group_id = a.id), " ++
        "(SELECT count(*) FROM group_members l WHERE l.group_id = a.id AND l.leader), " ++
        "(SELECT string_agg(s.name, chr(10) ORDER BY s.name COLLATE \"C\") FROM (SELECT c.name FROM group_members l " ++
        "JOIN users u ON u.id = l.user_id JOIN characters c ON c.user_id = u.id AND c.character_id = u.main_character_id " ++
        "WHERE l.group_id = a.id AND l.leader ORDER BY c.name COLLATE \"C\" LIMIT {d}) s), " ++
        "a.total FROM admin_groups a ORDER BY a.id",
    .{ rows_max, leader_names_max },
), &.{.int8}, &.{ .int8, .text, .text, .int8, .int8, .int8, .text, .int8 });

/// One group ($1) and its members, by when they joined: the group's name, description and
/// kind on every row, then each member's user, main's name (NULL with no main) and leader
/// mark, and how many members there are. A group with no members answers one row whose
/// member columns are NULL; a group that isn't there answers none. $2 is the offset.
pub const ReadGroup = query.Statement(std.fmt.comptimePrint(
    "WITH admin_group AS (SELECT g.id, g.name, g.description, g.kind FROM groups g WHERE g.id = $1) " ++
        "SELECT a.name, a.description, a.kind, m.user_id, c.name, m.leader, count(m.user_id) OVER () " ++
        "FROM admin_group a LEFT JOIN group_members m ON m.group_id = a.id " ++
        "LEFT JOIN users u ON u.id = m.user_id " ++
        "LEFT JOIN characters c ON c.user_id = u.id AND c.character_id = u.main_character_id " ++
        "ORDER BY m.joined_at, m.user_id LIMIT {d} OFFSET $2",
    .{rows_max},
), &.{ .int8, .int8 }, &.{ .text, .text, .text, .int8, .text, .bool, .int8 });

/// Every waiting request, oldest first: its group and the group's name, the person and
/// their main's name (NULL with no main), the note, when it was made as int8 seconds, and
/// how many requests wait. $1 is the offset.
pub const ListRequests = query.Statement(std.fmt.comptimePrint(
    "WITH admin_requests AS (SELECT r.group_id, r.user_id, r.note, r.asked_at FROM group_requests r) " ++
        "SELECT a.group_id, g.name, a.user_id, c.name, a.note, extract(epoch FROM a.asked_at)::int8, count(*) OVER () " ++
        "FROM admin_requests a JOIN groups g ON g.id = a.group_id JOIN users u ON u.id = a.user_id " ++
        "LEFT JOIN characters c ON c.user_id = u.id AND c.character_id = u.main_character_id " ++
        "ORDER BY a.asked_at, a.group_id, a.user_id LIMIT {d} OFFSET $1",
    .{rows_max},
), &.{.int8}, &.{ .int8, .text, .int8, .text, .text, .int8, .int8 });

/// Migration 20's first half: `FindPerson` looks a name up through an index, not by reading
/// every character.
pub const name_index_sql = "CREATE INDEX characters_name ON characters (name)";

/// The people who hold a character named exactly $1: none, one, or (two rows) more than
/// one, since a name alone isn't unique in the table.
pub const FindPerson = query.Statement(
    "WITH admin_person AS (SELECT DISTINCT user_id FROM characters WHERE name = $1) " ++
        "SELECT user_id FROM admin_person ORDER BY user_id LIMIT 2",
    &.{.text},
    &.{.int8},
);

pub const Error = users.Error || query.Error || rules.TextError || error{
    /// A group ID read back that is null, not an int8, or not above zero.
    GroupIdInvalid,
    /// A kind read back that is null or none of the three.
    KindInvalid,
    /// A count read back that is null, not an int8, or outside what the tables allow.
    CountInvalid,
    /// A total read back that is null, not an int8, below the rows sent, above what the
    /// table holds, or not the same on every row.
    TotalInvalid,
    /// The leaders' names read back: longer than `leader_names_max` names, or not names.
    LeadersInvalid,
    /// A leader mark read back that is null or not a binary bool.
    LeaderFlagInvalid,
    /// A time read back that is null, not an int8, or outside what the app can show.
    TimeInvalid,
    /// Text read back that the app's rules would trim or change.
    TextInvalid,
    /// A row that disagrees with the rows before it, such as a group's name changing.
    RowsMismatch,
    /// More rows than the statement's LIMIT.
    RowsTooMany,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

/// A main's name, or none for a person whose every character was removed.
pub const MainName = struct {
    bytes: [users.name_size_max]u8 = undefined,
    len: u8 = 0,

    pub fn slice(self: *const MainName) ?[]const u8 {
        assert(self.len <= users.name_size_max);
        if (self.len == 0) return null;
        return self.bytes[0..self.len];
    }

    pub fn read(field: ?[]const u8) Error!MainName {
        const bytes = field orelse return .{};
        const name = try users.decodeName(bytes);
        var result: MainName = .{ .len = @intCast(name.len) };
        @memcpy(result.bytes[0..name.len], name);
        assert(result.len > 0);
        assert(std.mem.eql(u8, result.slice().?, bytes));
        return result;
    }
};

/// One group in the list.
pub const GroupRow = struct {
    id: u64,
    name: rules.Name,
    kind: rules.Kind,
    members: u32,
    waiting: u32,
    leaders: u32,
    /// The first leaders' mains, by name, one a line; empty with none.
    leader_names: [leader_names_size_max]u8,
    leader_names_len: u8,

    pub fn leaderNames(row: *const GroupRow) []const u8 {
        assert(row.leader_names_len <= leader_names_size_max);
        assert(row.leader_names_len == 0 or row.leaders > 0);
        return row.leader_names[0..row.leader_names_len];
    }
};

/// One member of a group.
pub const MemberRow = struct {
    user: u64,
    main: MainName,
    leader: bool,
};

/// One waiting request.
pub const RequestRow = struct {
    group: u64,
    group_name: rules.Name,
    user: u64,
    main: MainName,
    note: rules.Text,
    /// When it was made, UTC seconds.
    asked: i64,
};

/// One group's own columns, as its page reads them.
pub const GroupHead = struct {
    name: rules.Name = .{},
    description: rules.Text = .{},
    kind: rules.Kind = .open,
};

/// The groups list's job: page `page`, 0 the oldest.
pub const GroupsJob = Read(GroupsSpec);
/// One group's job: its page of members.
pub const GroupJob = Read(GroupSpec);
/// The requests' job: page `page`, 0 the oldest.
pub const RequestsJob = Read(RequestsSpec);
/// The person read's job.
pub const PersonJob = Read(PersonSpec);

/// A job that runs one of the reads above: `Spec` names its statement, its input, its row,
/// how many rows it takes, how to bind the input and how to read a row.
pub fn Read(comptime Spec: type) type {
    return struct {
        const Self = @This();
        pub const Row = Spec.Row;
        pub const Input = Spec.Input;
        pub const take_max: u32 = Spec.take;

        input: Input,
        /// What a read keeps beside its rows (one group's own columns).
        head: Spec.Head = .{},
        query: query.Query = undefined,
        rows: [take_max]Row = undefined,
        count: u32 = 0,
        /// Rows answered, including one that holds only the head.
        answered: u32 = 0,
        /// Rows in all, `count` of them read.
        total: u64 = 0,
        done: bool = false,
        sqlstate: ?[5]u8 = null,
        failure: ?Error = null,

        pub fn init(input: Input) Self {
            Spec.check(&input);
            return .{ .input = input };
        }

        /// The job to submit. `self` must stay put until the driver ends it.
        pub fn exchange(self: *Self) driver.Exchange {
            assert(!self.done and self.count == 0);
            assert(self.failure == null);
            return .{ .context = self, .start = start, .receive = receive };
        }

        /// The rows read, once the job ended well.
        pub fn listed(self: *const Self) []const Row {
            assert(self.done and self.failure == null);
            assert(self.count <= take_max and self.count <= self.total);
            return self.rows[0..self.count];
        }

        fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(!self.done and self.count == 0);
            const parameters = Spec.parameters(&self.input);
            self.query = query.startExtended(writer, Spec.Statement, &parameters) catch |err| return self.fail(err);
            assert(self.query.state == .awaiting_parse);
            assert(writer.written().len > 0);
        }

        fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
            const self: *Self = @ptrCast(@alignCast(context));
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

        fn takeRow(self: *Self, fields: *query.Row) Error!void {
            assert(!self.done);
            assert(self.count <= self.answered and self.answered <= take_max);
            if (self.answered == take_max) return error.RowsTooMany;
            const first = self.answered == 0;
            var row: Row = undefined;
            const read = try Spec.decode(fields, &row, &self.head, first);
            // A read whose rows carry no total counts the rows themselves.
            const counted = Spec.total_max == 0;
            if (!counted and (read.total > Spec.total_max or (!first and read.total != self.total))) return error.TotalInvalid;
            if (read.kept) {
                if (!counted and read.total <= self.count) return error.TotalInvalid;
                self.rows[self.count] = row;
                self.count += 1;
            } else if (!first or read.total != 0) {
                // Only a group with no members answers a row with no member in it.
                return error.RowsMismatch;
            }
            self.total = if (counted) self.count else read.total;
            self.answered += 1;
            assert(self.count <= self.total);
        }

        fn fail(self: *Self, err: Error) error{ExchangeFailed} {
            assert(self.failure == null);
            assert(!self.done);
            self.failure = err;
            return error.ExchangeFailed;
        }
    };
}

/// What `decode` read from one row: the total it carries and whether it holds a row.
pub const Decoded = struct { total: u64, kept: bool };

/// No head beside the rows.
const NoHead = struct {};

/// A page of a list: which one, 0 the oldest, at most `page_max`.
pub const Page = struct {
    page: u32,
};

fn offsetOf(page: u32) query.Value {
    const offset: i64 = @as(i64, page) * rows_max;
    assert(offset >= 0);
    assert(@as(u64, @intCast(offset)) <= @as(u64, requests_page_max) * rows_max);
    return .{ .int8 = offset };
}

const GroupsSpec = struct {
    const Statement = ListGroups;
    const Row = GroupRow;
    const Input = Page;
    const Head = NoHead;
    const total_max: u64 = groups_total_max;
    const take: u32 = rows_max;

    fn check(input: *const Input) void {
        assert(input.page <= groups_page_max);
    }

    fn parameters(input: *const Input) Statement.Parameters {
        assert(input.page <= groups_page_max);
        return .{offsetOf(input.page)};
    }

    fn decode(fields: *query.Row, row: *Row, head: *Head, first: bool) Error!Decoded {
        _ = head;
        _ = first;
        row.id = try decodeGroupId(try fields.field());
        row.name = try decodeName(try fields.field());
        row.kind = try decodeKind(try fields.field());
        row.members = try decodeCount(try fields.field(), members_total_max);
        row.waiting = try decodeCount(try fields.field(), members_total_max);
        row.leaders = try decodeCount(try fields.field(), row.members);
        try decodeLeaders(try fields.field(), row);
        const total = try decodeTotal(try fields.field(), groups_total_max);
        assert(row.leaders <= row.members);
        return .{ .total = total, .kept = true };
    }
};

/// One group's page of members: the group and the page, at most `members_page_max`.
pub const GroupPage = struct {
    group: u64,
    page: u32,
};

const GroupSpec = struct {
    const Statement = ReadGroup;
    const Row = MemberRow;
    const Input = GroupPage;
    const Head = GroupHead;
    const total_max: u64 = members_total_max;
    const take: u32 = rows_max;

    fn check(input: *const Input) void {
        assert(input.group > 0 and input.group <= std.math.maxInt(i64));
        assert(input.page <= members_page_max);
    }

    fn parameters(input: *const Input) Statement.Parameters {
        check(input);
        return .{ .{ .int8 = @intCast(input.group) }, offsetOf(input.page) };
    }

    fn decode(fields: *query.Row, row: *Row, head: *Head, first: bool) Error!Decoded {
        const name = try decodeName(try fields.field());
        const description = try decodeText(try fields.field());
        const kind = try decodeKind(try fields.field());
        if (first) {
            head.* = .{ .name = name, .description = description, .kind = kind };
        } else if (!std.mem.eql(u8, head.name.slice(), name.slice()) or head.kind != kind or
            !std.mem.eql(u8, head.description.slice(), description.slice()))
        {
            return error.RowsMismatch;
        }
        const user_field = try fields.field();
        const main_field = try fields.field();
        const leader_field = try fields.field();
        const total = try decodeTotal(try fields.field(), members_total_max);
        // A group with no members: its one row has no member in it.
        if (user_field == null) {
            if (main_field != null or leader_field != null) return error.RowsMismatch;
            return .{ .total = total, .kept = false };
        }
        row.user = try decodeUserId(user_field);
        row.main = try MainName.read(main_field);
        row.leader = query.decodeBool(leader_field orelse return error.LeaderFlagInvalid) catch return error.LeaderFlagInvalid;
        if (total == 0) return error.TotalInvalid;
        return .{ .total = total, .kept = true };
    }
};

const RequestsSpec = struct {
    const Statement = ListRequests;
    const Row = RequestRow;
    const Input = Page;
    const Head = NoHead;
    const total_max: u64 = requests_total_max;
    const take: u32 = rows_max;

    fn check(input: *const Input) void {
        assert(input.page <= requests_page_max);
    }

    fn parameters(input: *const Input) Statement.Parameters {
        assert(input.page <= requests_page_max);
        return .{offsetOf(input.page)};
    }

    fn decode(fields: *query.Row, row: *Row, head: *Head, first: bool) Error!Decoded {
        _ = head;
        _ = first;
        row.group = try decodeGroupId(try fields.field());
        row.group_name = try decodeName(try fields.field());
        row.user = try decodeUserId(try fields.field());
        row.main = try MainName.read(try fields.field());
        row.note = try decodeText(try fields.field());
        row.asked = try decodeTime(try fields.field());
        const total = try decodeTotal(try fields.field(), requests_total_max);
        assert(row.asked > 0);
        return .{ .total = total, .kept = true };
    }
};

/// A character's exact name, as a form gave it.
pub const PersonName = struct {
    bytes: [users.name_size_max]u8 = undefined,
    len: u8 = 0,

    pub fn slice(self: *const PersonName) []const u8 {
        assert(self.len > 0 and self.len <= users.name_size_max);
        return self.bytes[0..self.len];
    }
};

const PersonSpec = struct {
    const Statement = FindPerson;
    const Row = struct { user: u64 };
    const Input = PersonName;
    const Head = NoHead;
    /// Rows count themselves: the total is how many came.
    const total_max: u64 = 0;
    const take: u32 = 2;

    fn check(input: *const Input) void {
        assert(input.len > 0 and input.len <= users.name_size_max);
    }

    fn parameters(input: *const Input) Statement.Parameters {
        check(input);
        return .{.{ .text = input.slice() }};
    }

    fn decode(fields: *query.Row, row: *Row, head: *Head, first: bool) Error!Decoded {
        _ = head;
        row.user = try decodeUserId(try fields.field());
        assert(row.user > 0);
        _ = first;
        return .{ .total = 0, .kept = true };
    }
};

/// Who the person read found, once it ended well.
pub const Found = union(enum) {
    nobody,
    one: u64,
    several,
};

pub fn found(job: *const PersonJob) Found {
    const rows = job.listed();
    assert(rows.len <= 2);
    return switch (rows.len) {
        0 => .nobody,
        1 => .{ .one = rows[0].user },
        else => .several,
    };
}

pub fn decodeGroupId(field: ?[]const u8) Error!u64 {
    const bytes = field orelse return error.GroupIdInvalid;
    const id = query.decodeInt(i64, bytes) catch return error.GroupIdInvalid;
    if (id <= 0) return error.GroupIdInvalid;
    assert(id > 0);
    return @intCast(id);
}

pub fn decodeUserId(field: ?[]const u8) Error!u64 {
    const bytes = field orelse return error.UserIdInvalid;
    const id = query.decodeInt(i64, bytes) catch return error.UserIdInvalid;
    if (id <= 0) return error.UserIdInvalid;
    assert(id > 0);
    return @intCast(id);
}

/// A group's name read back: one the app's rules take as it stands, already trimmed.
pub fn decodeName(field: ?[]const u8) Error!rules.Name {
    const bytes = field orelse return error.TextInvalid;
    const name = try rules.parseName(bytes);
    if (name.len != bytes.len) return error.TextInvalid;
    assert(name.len > 0);
    return name;
}

/// A description or a note read back, as `decodeName`, possibly empty.
pub fn decodeText(field: ?[]const u8) Error!rules.Text {
    const bytes = field orelse return error.TextInvalid;
    const text = try rules.parseText(bytes);
    if (text.len != bytes.len) return error.TextInvalid;
    assert(text.len <= rules.text_size_max);
    return text;
}

pub fn decodeKind(field: ?[]const u8) Error!rules.Kind {
    const bytes = field orelse return error.KindInvalid;
    const kind = std.meta.stringToEnum(rules.Kind, bytes) orelse return error.KindInvalid;
    assert(std.mem.eql(u8, @tagName(kind), bytes));
    return kind;
}

pub fn decodeCount(field: ?[]const u8, count_max: u64) Error!u32 {
    const bytes = field orelse return error.CountInvalid;
    const count = query.decodeInt(i64, bytes) catch return error.CountInvalid;
    if (count < 0 or count > count_max) return error.CountInvalid;
    comptime assert(members_total_max <= std.math.maxInt(u32));
    assert(count_max <= members_total_max);
    return @intCast(count);
}

pub fn decodeTotal(field: ?[]const u8, total_max: u64) Error!u64 {
    const bytes = field orelse return error.TotalInvalid;
    const total = query.decodeInt(i64, bytes) catch return error.TotalInvalid;
    if (total < 0 or total > total_max) return error.TotalInvalid;
    assert(total_max <= requests_total_max);
    return @intCast(total);
}

fn decodeTime(field: ?[]const u8) Error!i64 {
    const bytes = field orelse return error.TimeInvalid;
    const time = query.decodeInt(i64, bytes) catch return error.TimeInvalid;
    if (time <= 0 or time > leave.time_max) return error.TimeInvalid;
    assert(time > 0);
    return time;
}

/// The leaders' names read back into `row`: NULL with no leader to name, or up to
/// `leader_names_max` names, one a line, each one a name EVE allows.
fn decodeLeaders(field: ?[]const u8, row: *GroupRow) Error!void {
    row.leader_names_len = 0;
    const bytes = field orelse return if (row.leaders == 0) {} else error.LeadersInvalid;
    if (bytes.len == 0 or bytes.len > leader_names_size_max) return error.LeadersInvalid;
    var names = std.mem.splitScalar(u8, bytes, '\n');
    var count: u32 = 0;
    while (names.next()) |name| : (count += 1) {
        if (count == leader_names_max) return error.LeadersInvalid;
        _ = users.decodeName(name) catch return error.LeadersInvalid;
    }
    // Each leader named is one counted.
    if (count > row.leaders) return error.LeadersInvalid;
    @memcpy(row.leader_names[0..bytes.len], bytes);
    row.leader_names_len = @intCast(bytes.len);
    assert(count > 0 and count <= leader_names_max);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "group reads: the statements name their CTEs, and the pages reach every row" {
    try testing.expect(std.mem.startsWith(u8, ListGroups.text, "WITH admin_groups AS ("));
    try testing.expect(std.mem.startsWith(u8, ReadGroup.text, "WITH admin_group AS ("));
    try testing.expect(std.mem.startsWith(u8, ListRequests.text, "WITH admin_requests AS ("));
    try testing.expect(std.mem.startsWith(u8, FindPerson.text, "WITH admin_person AS ("));
    // The last page's first row is the last row a table can hold, or before it.
    try testing.expect(@as(u64, groups_page_max) * rows_max < groups_total_max);
    try testing.expect(@as(u64, groups_page_max + 1) * rows_max >= groups_total_max);
    try testing.expect(@as(u64, requests_page_max + 1) * rows_max >= requests_total_max);
    try testing.expectEqual(@as(u32, 31), groups_page_max);
}

fn int8Bytes(value: i64) [8]u8 {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, value, .big);
    return bytes;
}

test "group reads: the leaders' names must be names, at most three, and no more than counted" {
    var row: GroupRow = undefined;
    row.leaders = 4;
    try decodeLeaders("Ann Bee\nBob, Cee\nCee Dee", &row);
    try testing.expectEqualStrings("Ann Bee\nBob, Cee\nCee Dee", row.leaderNames());
    try decodeLeaders("Ann Bee", &row);
    try testing.expectEqualStrings("Ann Bee", row.leaderNames());
    try testing.expectError(error.LeadersInvalid, decodeLeaders("A\nB\nC\nD", &row));
    try testing.expectError(error.LeadersInvalid, decodeLeaders("", &row));
    try testing.expectError(error.LeadersInvalid, decodeLeaders("Ann Bee\n\nBob", &row));
    try testing.expectError(error.LeadersInvalid, decodeLeaders("Ann Bee\n Bob", &row));
    try testing.expectError(error.LeadersInvalid, decodeLeaders(null, &row));
    row.leaders = 1;
    try testing.expectError(error.LeadersInvalid, decodeLeaders("Ann Bee\nBob Cee", &row));
    row.leaders = 0;
    try decodeLeaders(null, &row);
    try testing.expectEqual(@as(u8, 0), row.leader_names_len);
}

test "group reads: text read back must be what the rules keep, and kinds and times are checked" {
    try testing.expectEqualStrings("Capitals", (try decodeName("Capitals")).slice());
    try testing.expectError(error.TextInvalid, decodeName(" Capitals"));
    try testing.expectError(error.NameEmpty, decodeName(""));
    try testing.expectError(error.TextInvalid, decodeName(null));
    try testing.expectEqual(@as(u8, 0), (try decodeText("")).len);
    try testing.expectError(error.TextCharacterRefused, decodeText("a\x07b"));
    try testing.expectEqual(rules.Kind.hidden, try decodeKind("hidden"));
    try testing.expectError(error.KindInvalid, decodeKind("Hidden"));
    try testing.expectError(error.KindInvalid, decodeKind(null));
    try testing.expectError(error.TimeInvalid, decodeTime(&int8Bytes(0)));
    try testing.expectError(error.TimeInvalid, decodeTime(&int8Bytes(leave.time_max + 1)));
    try testing.expectEqual(@as(i64, 5), try decodeTime(&int8Bytes(5)));
    try testing.expectError(error.CountInvalid, decodeCount(&int8Bytes(-1), 10));
    try testing.expectError(error.CountInvalid, decodeCount(&int8Bytes(11), 10));
    try testing.expectError(error.TotalInvalid, decodeTotal(&int8Bytes(groups_total_max + 1), groups_total_max));
    try testing.expectError(error.GroupIdInvalid, decodeGroupId(&int8Bytes(0)));
    try testing.expectError(error.UserIdInvalid, decodeUserId(null));
}
