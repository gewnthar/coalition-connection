//! The users admin pages' reads (roadmap core 57): the people, found by the start of any
//! of their characters' names, and one person with every character, their groups and
//! their leave.
//!
//! Job:
//!   `ListUsers` reads one page of people, `rows_max` a page, by their main's name (byte
//!   for byte, those with no main last, then by ID): each one's main and how many
//!   characters they have, and how many there are in all. A page starts after the last
//!   person shown (its main's name and ID), or ends before the first one shown for the
//!   page before, so a page reads only its own rows through an index (migration 34),
//!   never every person; one row past the page tells whether more are left. Without a
//!   search the count stops at `users_counted_max` + 1, which the page shows as more than
//!   that. With a search, only people who hold a character whose name starts with it,
//!   ignoring case, are read, each once however many of their characters match, starting
//!   from the characters found. The comparison is `starts_with` on the lowered names,
//!   inside the range of names that start with the lowered search, so nothing typed acts
//!   as a pattern; an empty search reads everyone.
//!
//!   `ReadUser` reads one person in one statement, in three parts: the person's own row
//!   (their leave), then every character (the main first, then by name) with its account
//!   label, then every group they are in (by name) with their leader mark. A person who
//!   isn't there answers no row at all. Tokens, owner hashes and anything else stored about
//!   a person are never read.
//!
//!   These reads change nothing. The caller writes the audit entry naming the person before
//!   `ReadUser` runs.
//!
//! Inputs:
//!   A page's query (the search and the page, or the person's ID); the backend's answers,
//!   one message at a time. Queries and rows read back are untrusted: each is checked with
//!   a named error, and a row the app would refuse fails the job rather than show
//!   something it can't vouch for.
//!
//! Outputs:
//!   A `UsersJob`'s rows and total, or a `UserJob`'s person, characters and groups, once the
//!   job ends well; on any failure `failure` (and `sqlstate` for a refused statement).
//!
//! Each job is a driver `Exchange` whose context is the job: it must stay where it is until
//! the driver hands back its end.
//!
//! Limits (src/constants.zig): admin_group_rows_max, users_max, characters_per_user_max,
//! groups_per_user_max; `users_counted_max` here.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("../users/root.zig");
const leave = @import("../users/leave.zig");
const rules = @import("../access/groups.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const form = @import("../live/form.zig");
const reads = @import("group_reads.zig");
const group_forms = @import("group_forms.zig");

pub const rows_max: u32 = reads.rows_max;
pub const MainName = reads.MainName;
pub const characters_max: u32 = constants.characters_per_user_max;
pub const groups_max: u32 = constants.groups_per_user_max;
/// The most people the list can hold.
pub const users_total_max: u64 = constants.users_max;
/// The most people the list counts without a search; past it the page says "more than".
pub const users_counted_max: u64 = 1_000;
/// Rows a page reads: the page and one more, which tells whether more are left.
pub const take_max: u32 = rows_max + 1;
/// Bytes of a search: a character's name at its longest.
pub const search_size_max: u32 = users.name_size_max;

comptime {
    assert(characters_max > 0 and characters_max <= std.math.maxInt(u16));
    assert(groups_max > 0 and groups_max <= std.math.maxInt(u16));
    assert(search_size_max <= std.math.maxInt(u8));
    // The count's cap is a number the list can reach and more than a page.
    assert(users_counted_max < users_total_max and users_counted_max > take_max);
}

/// The people list's rows after or before a person: the lowered search ($1, empty for
/// everyone) and the end of the range of names it starts ($2, empty with no search), the
/// person's main's name ($3, NULL when they have none; empty with $4 = 0 for the first
/// page) and ID ($4), and whether the page ends before them ($5) rather than starts after
/// them. Each row is a person's ID, their main's name (NULL with no main), how many
/// characters they have, and how many people there are (without a search, up to
/// `users_counted_max` + 1). Rows come in the list's order, at most `take_max` of them:
/// the page's and the one past it on the side read away from the person.
///
/// Each branch runs only for the case its guard on the bound values names, so a page
/// reads the mains after or before the person through characters_main_order and the
/// people without a main through users_without_main; a search reads the characters found
/// through characters_name_prefix. Matching a main by users_by_main alone, not also by
/// the person, keeps the planner's guess of the mains near the truth (one person in
/// three, not one row), so it walks the index rather than every person.
pub const ListUsers = query.Statement(listUsersText(), &.{ .text, .text, .text, .int8, .bool }, &.{ .int8, .text, .int8, .int8 });

fn listUsersText() []const u8 {
    const take = std.fmt.comptimePrint(" LIMIT {d})", .{take_max});
    const mains = "(SELECT u.id, m.name AS main FROM characters m JOIN users u ON u.main_character_id = m.character_id WHERE $1 = '' AND ";
    const found = "(SELECT u.id, m.name AS main FROM admin_users f JOIN users u ON u.id = f.user_id LEFT JOIN characters m " ++
        "ON m.user_id = u.id AND m.character_id = u.main_character_id WHERE ";
    // The characters found are read on their own (OFFSET 0 keeps them apart), so the
    // planner can't walk every character in person order to make them distinct.
    const text = "WITH admin_users AS (SELECT DISTINCT f.user_id FROM (SELECT s.user_id FROM characters s WHERE $1 <> '' " ++
        "AND lower(s.name) COLLATE \"C\" >= $1 AND lower(s.name) COLLATE \"C\" < $2 AND starts_with(lower(s.name), lower($1)) OFFSET 0) f), " ++
        "admin_page AS (" ++
        mains ++ "NOT $5 AND $3 IS NOT NULL AND (m.name COLLATE \"C\", m.user_id) > ($3 COLLATE \"C\", $4) " ++
        "ORDER BY m.name COLLATE \"C\", m.user_id" ++ take ++
        " UNION ALL (SELECT u.id, NULL FROM users u WHERE $1 = '' AND NOT $5 AND u.main_character_id IS NULL " ++
        "AND ($3 IS NOT NULL OR u.id > $4) ORDER BY u.id" ++ take ++
        " UNION ALL " ++ mains ++ "$5 AND ($3 IS NULL OR (m.name COLLATE \"C\", m.user_id) < ($3 COLLATE \"C\", $4)) " ++
        "ORDER BY m.name COLLATE \"C\" DESC, m.user_id DESC" ++ take ++
        " UNION ALL (SELECT u.id, NULL FROM users u WHERE $1 = '' AND $5 AND $3 IS NULL AND u.main_character_id IS NULL " ++
        "AND u.id < $4 ORDER BY u.id DESC" ++ take ++
        " UNION ALL " ++ found ++ "NOT $5 AND CASE WHEN $3 IS NULL THEN m.name IS NULL AND u.id > $4 " ++
        "ELSE m.name IS NULL OR m.name COLLATE \"C\" > $3 OR (m.name = $3 AND u.id > $4) END " ++
        "ORDER BY m.name COLLATE \"C\" NULLS LAST, u.id" ++ take ++
        " UNION ALL " ++ found ++ "$5 AND CASE WHEN $3 IS NULL THEN m.name IS NOT NULL OR u.id < $4 " ++
        "ELSE m.name COLLATE \"C\" < $3 OR (m.name = $3 AND u.id < $4) END " ++
        "ORDER BY m.name COLLATE \"C\" DESC NULLS FIRST, u.id DESC" ++ take ++ "), " ++
        "admin_kept AS (SELECT p.id, p.main FROM admin_page p ORDER BY CASE WHEN NOT $5 THEN p.main END COLLATE \"C\" NULLS LAST, " ++
        "CASE WHEN NOT $5 THEN p.id END, CASE WHEN $5 THEN p.main END COLLATE \"C\" DESC NULLS FIRST, CASE WHEN $5 THEN p.id END DESC" ++
        std.fmt.comptimePrint(" LIMIT {d}) ", .{take_max}) ++
        "SELECT k.id, k.main, (SELECT count(*) FROM characters c WHERE c.user_id = k.id), " ++
        std.fmt.comptimePrint("CASE WHEN $1 = '' THEN (SELECT count(*) FROM (SELECT 1 FROM users ORDER BY id LIMIT {d}) a) ", .{users_counted_max + 1}) ++
        "ELSE (SELECT count(*) FROM admin_users) END FROM admin_kept k ORDER BY k.main COLLATE \"C\" NULLS LAST, k.id";
    assert(std.mem.count(u8, text, " UNION ALL ") == 5);
    assert(std.mem.count(u8, text, take) == 7);
    return text;
}

/// The people list's indexes (migration 34): the mains in the list's order, a person by
/// their main, the people with no main, and the lowered names a search reads a range of.
pub const people_index_sql =
    "CREATE INDEX characters_main_order ON characters (name COLLATE \"C\", user_id);\n" ++
    "CREATE INDEX users_by_main ON users (main_character_id, id);\n" ++
    "CREATE INDEX users_without_main ON users (id) WHERE main_character_id IS NULL;\n" ++
    "CREATE INDEX characters_name_prefix ON characters ((lower(name) COLLATE \"C\"))";

/// One person ($1), in three parts. Each row is (part, its number in its part from 1, ID,
/// name, label, flag, leave start, leave end, leave note): part 0 is the person's own row,
/// with the leave and, as its flag, whether they hold the fleet commander permission; part 1 a character with its label and main mark; part 2 a group with
/// the person's leader mark. Each part reads one row past its limit, so too many is an error
/// rather than a silent cut.
pub const ReadUser = query.Statement(std.fmt.comptimePrint(
    "WITH admin_user AS (SELECT id, main_character_id, leave_start, leave_end, leave_note FROM users WHERE id = $1) " ++
        "(SELECT 0::int8 AS part, 1::int8 AS at, NULL::int8 AS id, NULL::text AS name, NULL::text AS label, " ++
        "EXISTS (SELECT 1 FROM fleet_commanders fc WHERE fc.user_id = a.id) AS flag, " ++
        "extract(epoch FROM a.leave_start)::int8 AS leave_start, extract(epoch FROM a.leave_end)::int8 AS leave_end, " ++
        "a.leave_note AS note FROM admin_user a) " ++
        "UNION ALL (SELECT 1, row_number() OVER (ORDER BY c.character_id IS NOT DISTINCT FROM a.main_character_id DESC, " ++
        "c.name COLLATE \"C\", c.character_id), c.character_id, c.name, c.label, " ++
        "c.character_id IS NOT DISTINCT FROM a.main_character_id, NULL, NULL, NULL " ++
        "FROM admin_user a JOIN characters c ON c.user_id = a.id ORDER BY 2 LIMIT {d}) " ++
        "UNION ALL (SELECT 2, row_number() OVER (ORDER BY g.name COLLATE \"C\", g.id), g.id, g.name, NULL, m.leader, " ++
        "NULL, NULL, NULL FROM admin_user a JOIN group_members m ON m.user_id = a.id JOIN groups g ON g.id = m.group_id " ++
        "ORDER BY 2 LIMIT {d}) " ++
        "ORDER BY 1, 2",
    .{ characters_max + 1, groups_max + 1 },
), &.{.int8}, &.{ .int8, .int8, .int8, .text, .text, .bool, .int8, .int8, .text });

// ---- The queries ---------------------------------------------------------------------------

/// What a search may hold: printable ASCII, as a character's name is, at most a name's
/// length once its outer spaces are trimmed; empty finds everyone.
pub const Search = struct {
    bytes: [search_size_max]u8 = undefined,
    len: u8 = 0,

    pub fn slice(self: *const Search) []const u8 {
        assert(self.len <= search_size_max);
        assert(self.len == 0 or self.bytes[0] != ' ');
        return self.bytes[0..self.len];
    }
};

/// A search's range of lowered names: the search in lower case, and the same with its
/// last byte one higher. The names that start with it, lowered, sort byte for byte from
/// the first up to the second.
pub const Range = struct {
    lowered: [search_size_max]u8 = undefined,
    upper: [search_size_max]u8 = undefined,
    len: u8 = 0,

    pub fn of(search: *const Search) Range {
        const typed = search.slice();
        var range: Range = .{ .len = search.len };
        for (typed, 0..) |byte, at| range.lowered[at] = std.ascii.toLower(byte);
        @memcpy(range.upper[0..typed.len], range.lowered[0..typed.len]);
        // Printable ASCII ends below 0x7f, so one more is still a byte of the range.
        if (typed.len > 0) range.upper[typed.len - 1] += 1;
        assert(range.len <= search_size_max);
        assert(typed.len == 0 or range.upper[typed.len - 1] <= 0x7f);
        return range;
    }

    pub fn loweredSlice(self: *const Range) []const u8 {
        assert(self.len <= search_size_max);
        assert(self.len == 0 or self.lowered[self.len - 1] < self.upper[self.len - 1]);
        return self.lowered[0..self.len];
    }

    pub fn upperSlice(self: *const Range) []const u8 {
        assert(self.len <= search_size_max);
        assert(self.len == 0 or self.upper[self.len - 1] == self.lowered[self.len - 1] + 1);
        return self.upper[0..self.len];
    }
};

/// Where a page of the people list starts: after a person (or, for the page before,
/// before them), by their main's name and ID. ID 0 is the first page.
pub const Cursor = struct {
    id: u64 = 0,
    /// The person's main's name; empty when they have none.
    main: MainName = .{},
    /// The page ends before the person rather than starting after them.
    before: bool = false,

    pub fn first(self: *const Cursor) bool {
        assert(self.id <= std.math.maxInt(i64));
        assert(self.id > 0 or (self.main.len == 0 and !self.before));
        return self.id == 0;
    }
};

pub const QueryError = error{
    /// A field named twice or with a bad escape; a search too long or holding a byte no
    /// character's name holds; both `after` and `before`, either holding no ID, or a
    /// `main` without them or that isn't a name EVE could give; a person's page with no ID
    /// or one that isn't plain decimal above zero within int8.
    QueryInvalid,
};

/// The search a list's encoded `name` field asks for: decoded, outer spaces trimmed, then
/// checked.
pub fn parseSearch(encoded: []const u8) QueryError!Search {
    var buffer: [search_size_max * 2]u8 = undefined;
    const decoded = form.decode(encoded, &buffer) catch return error.QueryInvalid;
    const trimmed = std.mem.trim(u8, decoded, " ");
    if (trimmed.len > search_size_max) return error.QueryInvalid;
    for (trimmed) |byte| if (byte < 0x20 or byte >= 0x7f) return error.QueryInvalid;
    var search: Search = .{ .len = @intCast(trimmed.len) };
    @memcpy(search.bytes[0..trimmed.len], trimmed);
    assert(search.len <= search_size_max);
    assert(search.len == 0 or (search.bytes[0] != ' ' and search.bytes[search.len - 1] != ' '));
    return search;
}

/// What the people list's query asks: the search and where the page starts.
pub const UsersQuery = struct {
    search: Search = .{},
    cursor: Cursor = .{},
    /// The search's range, which `of` fills from it.
    range: Range = .{},

    /// The query for a search and a cursor, with the search's range.
    pub fn of(search: Search, cursor: Cursor) UsersQuery {
        const result: UsersQuery = .{ .search = search, .cursor = cursor, .range = .of(&search) };
        assert(result.range.len == result.search.len);
        assert(!result.cursor.before or result.cursor.id > 0);
        return result;
    }
};

/// The people list's query: `name`, and `after` or `before` a person's ID with `main`, the
/// name of their main when they have one; each optional. Other fields are ignored.
pub fn parseUsersQuery(text: []const u8) QueryError!UsersQuery {
    assert(text.len <= constants.http_request_size_max);
    var result: UsersQuery = .{};
    if (form.value(text, "name") catch return error.QueryInvalid) |encoded| result.search = try parseSearch(encoded);
    const after = form.value(text, "after") catch return error.QueryInvalid;
    const before = form.value(text, "before") catch return error.QueryInvalid;
    const main = form.value(text, "main") catch return error.QueryInvalid;
    if (after != null and before != null) return error.QueryInvalid;
    if (after orelse before) |digits| {
        result.cursor.id = group_forms.idOf(digits) catch return error.QueryInvalid;
        result.cursor.before = before != null;
        if (main) |encoded| result.cursor.main = try parseMain(encoded);
    } else if (main != null) return error.QueryInvalid;
    result.range = .of(&result.search);
    assert(result.cursor.first() == (after == null and before == null));
    assert(result.search.len <= search_size_max);
    return result;
}

/// A cursor's main's name, as a pager's `main` field carries it: decoded, then a name EVE
/// could give.
fn parseMain(encoded: []const u8) QueryError!MainName {
    var buffer: [users.name_size_max * 3]u8 = undefined;
    if (encoded.len > buffer.len) return error.QueryInvalid;
    const decoded = form.decode(encoded, &buffer) catch return error.QueryInvalid;
    const main = MainName.read(decoded) catch return error.QueryInvalid;
    assert(main.len <= encoded.len);
    assert(main.len * 3 >= encoded.len);
    return main;
}

/// The person's page's query: `id`, required; other fields are ignored.
pub fn parseUserQuery(text: []const u8) QueryError!u64 {
    assert(text.len <= constants.http_request_size_max);
    const digits = (form.value(text, "id") catch return error.QueryInvalid) orelse return error.QueryInvalid;
    const id = group_forms.idOf(digits) catch return error.QueryInvalid;
    assert(id > 0 and id <= std.math.maxInt(i64));
    assert(std.math.log10_int(id) + 1 == digits.len);
    return id;
}

// ---- The people list -------------------------------------------------------------------------

/// One person in the list.
pub const UserRow = struct {
    user: u64,
    main: reads.MainName,
    characters: u32,
};

/// The people list's job: its search and where its page starts.
pub const UsersJob = reads.Read(UsersSpec);

const UsersSpec = struct {
    pub const Statement = ListUsers;
    pub const Row = UserRow;
    pub const Input = UsersQuery;
    pub const Head = struct {};
    pub const total_max: u64 = users_total_max;
    pub const take: u32 = take_max;

    pub fn check(input: *const Input) void {
        assert(!input.cursor.before or input.cursor.id > 0);
        assert(input.range.len == input.search.len);
    }

    pub fn parameters(input: *const Input) Statement.Parameters {
        check(input);
        const cursor = &input.cursor;
        // The first page starts after an empty name, which every name follows.
        const main: ?query.Value = if (cursor.first()) .{ .text = "" } else if (cursor.main.slice()) |name| .{ .text = name } else null;
        assert(cursor.id <= std.math.maxInt(i64));
        assert(main != null or cursor.main.len == 0);
        return .{
            .{ .text = input.range.loweredSlice() }, .{ .text = input.range.upperSlice() }, main,
            .{ .int8 = @intCast(cursor.id) },        .{ .bool = cursor.before },
        };
    }

    pub fn decode(fields: *query.Row, row: *Row, head: *Head, first: bool) reads.Error!reads.Decoded {
        _ = head;
        _ = first;
        row.user = try reads.decodeUserId(try fields.field());
        row.main = try reads.MainName.read(try fields.field());
        row.characters = try reads.decodeCount(try fields.field(), characters_max);
        const total = try reads.decodeTotal(try fields.field(), users_total_max);
        // A main is one of the person's characters.
        if (row.main.len > 0 and row.characters == 0) return error.CountInvalid;
        assert(row.user > 0);
        assert(row.characters <= characters_max);
        return .{ .total = total, .kept = true };
    }
};

/// What a people list's page shows: its rows, and whether there are pages before and after.
pub const Shown = struct {
    rows: []const UserRow,
    previous: bool,
    next: bool,
};

/// The rows a read page shows: the read holds one row past the page on the side it read
/// away from its cursor, which only says that more are there.
pub fn shown(job: *const UsersJob) Shown {
    const rows = job.listed();
    const cursor = &job.input.cursor;
    const more = rows.len == take_max;
    const result: Shown = if (cursor.before)
        .{ .rows = if (more) rows[1..] else rows, .previous = more, .next = true }
    else
        .{ .rows = if (more) rows[0..rows_max] else rows, .previous = !cursor.first(), .next = more };
    assert(result.rows.len <= rows_max);
    assert(result.rows.len + @intFromBool(more) == rows.len);
    return result;
}

// ---- One person ----------------------------------------------------------------------------

/// The three parts of `ReadUser`, in the order it answers them.
pub const Part = enum(u8) { person, character, group };

/// One of the person's groups.
pub const GroupRow = struct {
    group: u64,
    name: rules.Name,
    leader: bool,
};

pub const Error = reads.Error || error{
    /// A part read back that is null, not an int8, none of the three, before the part of a
    /// row already read, or a first row that isn't the person's own.
    PartInvalid,
    /// A row's number in its part that is null, not an int8, or not the next one.
    NumberInvalid,
    /// A row whose columns don't fit its part, such as a label on a group.
    ColumnsInvalid,
    /// A main anywhere but the first character, or two of them.
    MainUnexpected,
    /// The leave read back isn't one the app could have saved.
    LeaveInvalid,
};

/// The person's page's job: their own row, every character and every group.
pub const UserJob = struct {
    user: u64,
    query: query.Query = undefined,
    /// The person's row came: they are there.
    found: bool = false,
    leave: ?leave.Leave = null,
    /// They hold the fleet commander permission by a row of their own (src/users/fats.zig).
    commander: bool = false,
    characters: [characters_max]users.Listed = undefined,
    groups: [groups_max]GroupRow = undefined,
    /// Rows kept of each part.
    counts: [3]u32 = @splat(0),
    /// The part of the last row read; rows come in the parts' order.
    last: Part = .person,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    pub fn init(user: u64) UserJob {
        assert(user > 0);
        assert(user <= std.math.maxInt(i64));
        return .{ .user = user };
    }

    /// The job to submit. `self` must stay put until the driver ends it.
    pub fn exchange(self: *UserJob) driver.Exchange {
        assert(!self.done and self.failure == null);
        assert(!self.found and self.counts[1] == 0 and self.counts[2] == 0);
        return .{ .context = self, .start = start, .receive = receive };
    }

    /// The person's characters, the main first, once the job ended well.
    pub fn listed(self: *const UserJob) []const users.Listed {
        assert(self.done and self.failure == null);
        assert(self.found or self.counts[1] == 0);
        return self.characters[0..self.counts[1]];
    }

    /// The person's groups, by name, once the job ended well.
    pub fn memberships(self: *const UserJob) []const GroupRow {
        assert(self.done and self.failure == null);
        assert(self.found or self.counts[2] == 0);
        return self.groups[0..self.counts[2]];
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *UserJob = @ptrCast(@alignCast(context));
        assert(!self.done and !self.found);
        const parameters: ReadUser.Parameters = .{.{ .int8 = @intCast(self.user) }};
        self.query = query.startExtended(writer, ReadUser, &parameters) catch |err| return self.fail(err);
        assert(self.query.state == .awaiting_parse);
        assert(writer.written().len > 0);
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const self: *UserJob = @ptrCast(@alignCast(context));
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
    /// columns its part has. The person's own row comes first, once.
    pub fn takeRow(self: *UserJob, fields: *query.Row) Error!void {
        assert(!self.done);
        const part = try decodePart(try fields.field(), self.last, self.found);
        const at = @backingInt(part);
        const kept = self.counts[at];
        const number = query.decodeInt(i64, (try fields.field()) orelse return error.NumberInvalid) catch return error.NumberInvalid;
        if (number < 1 or @as(u64, @intCast(number)) != @as(u64, kept) + 1) return error.NumberInvalid;
        const id = try fields.field();
        const name = try fields.field();
        const label = try fields.field();
        const flag = try fields.field();
        switch (part) {
            .person => {
                if (id != null or name != null or label != null) return error.ColumnsInvalid;
                self.commander = try decodeFlag(flag);
                const start_field = try fields.field();
                const end_field = try fields.field();
                self.leave = leave.decodeStored(start_field, end_field, try fields.field()) catch return error.LeaveInvalid;
                self.found = true;
            },
            .character => {
                if (kept == characters_max) return error.RowsTooMany;
                const character = try users.decodeListed(id, name, flag, label);
                if (character.main and kept > 0) return error.MainUnexpected;
                try noLeave(fields);
                self.characters[kept] = character;
            },
            .group => {
                if (kept == groups_max) return error.RowsTooMany;
                if (label != null) return error.ColumnsInvalid;
                const row: GroupRow = .{ .group = try reads.decodeGroupId(id), .name = try reads.decodeName(name), .leader = try decodeFlag(flag) };
                try noLeave(fields);
                self.groups[kept] = row;
            },
        }
        self.counts[at] = kept + 1;
        self.last = part;
        assert(self.found);
        assert(self.counts[0] == 1);
    }

    fn fail(self: *UserJob, err: Error) error{ExchangeFailed} {
        assert(self.failure == null);
        assert(!self.done);
        self.failure = err;
        return error.ExchangeFailed;
    }
};

/// The part a row names: the person's own first, once; then never before `last`.
fn decodePart(field: ?[]const u8, last: Part, found: bool) Error!Part {
    assert(found or last == .person);
    const bytes = field orelse return error.PartInvalid;
    const value = query.decodeInt(i64, bytes) catch return error.PartInvalid;
    if (value < 0 or value > @backingInt(Part.group)) return error.PartInvalid;
    const part: Part = @fromBackingInt(@intCast(value));
    if ((part == .person) == found) return error.PartInvalid;
    if (@backingInt(part) < @backingInt(last)) return error.PartInvalid;
    assert(part != .person or last == .person);
    return part;
}

fn decodeFlag(field: ?[]const u8) Error!bool {
    const bytes = field orelse return error.LeaderFlagInvalid;
    const flag = query.decodeBool(bytes) catch return error.LeaderFlagInvalid;
    assert(bytes.len == 1);
    assert(flag == (bytes[0] == 1));
    return flag;
}

/// A character's or group's row: the leave's three columns are NULL.
fn noLeave(fields: *query.Row) Error!void {
    assert(fields.taken + 3 <= fields.columns);
    var seen: u32 = 0;
    while (seen < 3) : (seen += 1) {
        if (try fields.field() != null) return error.ColumnsInvalid;
    }
    assert(fields.taken == fields.columns);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "user reads: the statements name their CTEs and compare with starts_with" {
    try testing.expect(std.mem.startsWith(u8, ListUsers.text, "WITH admin_users AS ("));
    try testing.expect(std.mem.startsWith(u8, ReadUser.text, "WITH admin_user AS ("));
    try testing.expect(std.mem.find(u8, ListUsers.text, "starts_with(lower(s.name), lower($1))") != null);
    // A search reads a range of the lowered names, which characters_name_prefix serves.
    try testing.expect(std.mem.find(u8, ListUsers.text, "lower(s.name) COLLATE \"C\" >= $1 AND lower(s.name) COLLATE \"C\" < $2") != null);
    try testing.expect(std.mem.find(u8, people_index_sql, "((lower(name) COLLATE \"C\"))") != null);
    // No page is read by an offset, and no one is counted past the cap without a search.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, ListUsers.text, "OFFSET"));
    try testing.expect(std.mem.find(u8, ListUsers.text, "OFFSET 0) f)") != null);
    try testing.expect(std.mem.find(u8, ListUsers.text, "OVER ()") == null);
    try testing.expect(std.mem.find(u8, ListUsers.text, "FROM users ORDER BY id LIMIT 1001") != null);
    try testing.expect(std.mem.find(u8, ListUsers.text, "LIKE") == null);
    // Nothing secret is read about a person.
    for ([_][]const u8{ ListUsers.text, ReadUser.text }) |text| {
        for ([_][]const u8{ "owner_hash", "esi_tokens", "email", "timezone", "availability" }) |column| {
            try testing.expect(std.mem.find(u8, text, column) == null);
        }
    }
    // The stand-in Postgres keeps a copy of the page's rows.
    try testing.expectEqual(rows_max, @import("../pg/stand_in.zig").admin_rows_max);
    try testing.expectEqual(users_counted_max, @import("../pg/stand_in.zig").admin_counted_max);
}

test "user reads: a search is printable ASCII within a name's length, its outer spaces trimmed" {
    try testing.expectEqualStrings("ann b", (try parseSearch("+ann+b+")).slice());
    try testing.expectEqualStrings("O'Neil-7", (try parseSearch("O%27Neil-7")).slice());
    try testing.expectEqualStrings("%_", (try parseSearch("%25_")).slice());
    try testing.expectEqual(@as(u8, 0), (try parseSearch("+++")).len);
    const longest: [search_size_max]u8 = @splat('a');
    try testing.expectEqual(@as(u8, search_size_max), (try parseSearch("+" ++ longest ++ "+")).len);
    const too_long: [search_size_max + 1]u8 = @splat('a');
    for ([_][]const u8{ &too_long, "%0A", "%7F", "%C3%A9", "%zz", "%2" }) |encoded| {
        try testing.expectError(error.QueryInvalid, parseSearch(encoded));
    }
}

test "user reads: the queries take a search and a person to start after or end before, or a person's ID" {
    const both = try parseUsersQuery("after=3&name=Bob&main=Ann+O%27Neil");
    try testing.expectEqual(@as(u64, 3), both.cursor.id);
    try testing.expect(!both.cursor.before);
    try testing.expectEqualStrings("Ann O'Neil", both.cursor.main.slice().?);
    try testing.expectEqualStrings("Bob", both.search.slice());
    try testing.expectEqualStrings("bob", both.range.loweredSlice());
    try testing.expectEqualStrings("boc", both.range.upperSlice());
    const none = try parseUsersQuery("page=7");
    try testing.expect(none.cursor.first());
    try testing.expectEqual(@as(u8, 0), none.search.len);
    const back = try parseUsersQuery("before=9");
    try testing.expect(back.cursor.before and back.cursor.main.len == 0 and back.cursor.id == 9);
    // A search's last byte at the top of printable ASCII still has a byte above it.
    try testing.expectEqualStrings("a\x7f", (try parseUsersQuery("name=a~")).range.upperSlice());
    for ([_][]const u8{
        "after=1&before=2", "after=01",         "after=",        "after=0",         "before=-1", "main=Ann",
        "after=1&main=",    "after=1&main=%0A", "name=a&name=b", "after=1&after=1", "name=%00",  "after=9223372036854775808",
    }) |text| {
        try testing.expectError(error.QueryInvalid, parseUsersQuery(text));
    }
    try testing.expectEqual(@as(u64, 42), try parseUserQuery("x=1&id=42"));
    for ([_][]const u8{ "", "id=", "id=0", "id=07", "id=9223372036854775808", "id=1&id=1", "id=-1" }) |text| {
        try testing.expectError(error.QueryInvalid, parseUserQuery(text));
    }
}

/// A row's fields in the backend's binary format, for `UserJob.takeRow`.
const TestRow = struct {
    /// The column count, then the fields.
    bytes: [512]u8 = .{ 0, 9 } ++ @as([510]u8, @splat(0)),
    len: u32 = 2,

    fn int8(self: *TestRow, value: i64) void {
        std.mem.writeInt(i32, self.bytes[self.len..][0..4], 8, .big);
        std.mem.writeInt(i64, self.bytes[self.len + 4 ..][0..8], value, .big);
        self.len += 12;
    }

    fn text(self: *TestRow, value: ?[]const u8) void {
        const bytes = value orelse return self.nul();
        std.mem.writeInt(i32, self.bytes[self.len..][0..4], @intCast(bytes.len), .big);
        @memcpy(self.bytes[self.len + 4 ..][0..bytes.len], bytes);
        self.len += 4 + @as(u32, @intCast(bytes.len));
    }

    fn boolean(self: *TestRow, value: bool) void {
        std.mem.writeInt(i32, self.bytes[self.len..][0..4], 1, .big);
        self.bytes[self.len + 4] = @intFromBool(value);
        self.len += 5;
    }

    fn nul(self: *TestRow) void {
        std.mem.writeInt(i32, self.bytes[self.len..][0..4], -1, .big);
        self.len += 4;
    }

    fn feed(self: *const TestRow, job: *UserJob) Error!void {
        var fields: query.Row = .{ .reader = .{ .body = self.bytes[0..self.len], .position = 2 }, .columns = 9 };
        return job.takeRow(&fields);
    }
};

fn personRow(start: ?i64, end: ?i64) TestRow {
    return personRowOf(start, end, false);
}

fn personRowOf(start: ?i64, end: ?i64, commander: bool) TestRow {
    var row: TestRow = .{};
    row.int8(0);
    row.int8(1);
    row.nul();
    row.nul();
    row.nul();
    row.boolean(commander);
    if (start) |value| row.int8(value) else row.nul();
    if (end) |value| row.int8(value) else row.nul();
    row.nul();
    return row;
}

fn partRow(part: i64, at: i64, id: i64, name: []const u8, label: ?[]const u8, flag: bool) TestRow {
    var row: TestRow = .{};
    row.int8(part);
    row.int8(at);
    row.int8(id);
    row.text(name);
    row.text(label);
    row.boolean(flag);
    for (0..3) |_| row.nul();
    return row;
}

test "user reads: one person's parts come in order, the main first, and each row fits its part" {
    var job: UserJob = .init(5);
    try (personRow(1_000, 1_000 + 24 * 3600)).feed(&job);
    try (partRow(1, 1, 90000001, "Ann Bee", "Main account", true)).feed(&job);
    try (partRow(1, 2, 90000002, "Bob Cee", null, false)).feed(&job);
    try (partRow(2, 1, 7, "Capitals", null, true)).feed(&job);
    job.done = true;
    try testing.expect(job.found);
    try testing.expectEqual(@as(i64, 1_000), job.leave.?.start);
    try testing.expectEqual(@as(usize, 2), job.listed().len);
    try testing.expectEqualStrings("Main account", job.listed()[0].label.slice());
    try testing.expectEqual(@as(usize, 0), job.listed()[1].label.len);
    try testing.expect(job.memberships()[0].leader);
    // The person's own row first, and only once.
    var fresh: UserJob = .init(5);
    try testing.expectError(error.PartInvalid, (partRow(1, 1, 90000001, "Ann Bee", null, true)).feed(&fresh));
    try (personRow(null, null)).feed(&fresh);
    try testing.expectEqual(@as(?leave.Leave, null), fresh.leave);
    try testing.expectError(error.PartInvalid, (personRow(null, null)).feed(&fresh));
    // A main past the first character; a number that skips; a part going back.
    try (partRow(1, 1, 90000001, "Ann Bee", null, false)).feed(&fresh);
    try testing.expectError(error.MainUnexpected, (partRow(1, 2, 90000002, "Bob Cee", null, true)).feed(&fresh));
    try testing.expectError(error.NumberInvalid, (partRow(1, 3, 90000002, "Bob Cee", null, false)).feed(&fresh));
    try (partRow(2, 1, 7, "Capitals", null, false)).feed(&fresh);
    try testing.expectError(error.PartInvalid, (partRow(1, 2, 90000002, "Bob Cee", null, false)).feed(&fresh));
    // A label on a group; a leave that can't have been saved.
    try testing.expectError(error.ColumnsInvalid, (partRow(2, 2, 8, "Dread", "x", false)).feed(&fresh));
    var bad: UserJob = .init(5);
    try testing.expectError(error.LeaveInvalid, (personRow(1_000, null)).feed(&bad));
}

test "user reads: too many characters or groups fail the job" {
    var job: UserJob = .init(5);
    try (personRow(null, null)).feed(&job);
    job.counts[1] = characters_max;
    job.last = .character;
    try testing.expectError(error.RowsTooMany, (partRow(1, characters_max + 1, 90000001, "Ann Bee", null, false)).feed(&job));
    job.counts[2] = groups_max;
    try testing.expectError(error.RowsTooMany, (partRow(2, groups_max + 1, 7, "Capitals", null, false)).feed(&job));
}

test "user reads: the person's own row says whether they are a fleet commander" {
    var job: UserJob = .init(5);
    try (personRowOf(null, null, true)).feed(&job);
    try testing.expect(job.commander);
    var plain: UserJob = .init(5);
    try (personRowOf(null, null, false)).feed(&plain);
    try testing.expect(!plain.commander);
    try testing.expect(std.mem.find(u8, ReadUser.text, "FROM fleet_commanders fc WHERE fc.user_id = a.id) AS flag") != null);
}
