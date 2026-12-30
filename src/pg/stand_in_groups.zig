//! The stand-in's groups store and its answers to the group statements and the reads of
//! the groups and people pages. Their functions take the stand-in (stand_in.zig) as
//! `self`. Like it, they import nothing but std.

const std = @import("std");
const assert = std.debug.assert;
const stand_in = @import("stand_in.zig");
const stand_in_account = @import("stand_in_account.zig");

const Error = stand_in.Error;
const Output = stand_in.Output;
const Users = stand_in.Users;
const bound_max = stand_in.bound_max;
const bound_size_max = stand_in.bound_size_max;
const auditActionAllowed = stand_in_account.auditActionAllowed;
const auditDetailAllowed = stand_in_account.auditDetailAllowed;

/// Migration 8's limits (src/storage/groups.zig): a group's name and its texts in bytes,
/// the groups an install holds and the places (memberships plus waiting requests) one
/// person holds, and the SQLSTATEs its triggers raise past them. Copies, since the
/// stand-in builds as a module of its own; the groups tests check they agree.
pub const group_name_size_max: u32 = 64;
pub const group_text_size_max: u32 = 240;
pub const groups_max: u32 = 2_048;
pub const group_places_per_user_max: u32 = 256;
/// Rows of the pilot's groups page's capped parts (src/live/group_list.zig).
pub const groups_page_rows_max: u32 = 64;
/// A copy of the users admin list's rows a page (src/admin/user_reads.zig checks it).
pub const admin_rows_max: u32 = 64;
/// A copy of the most people the users admin list counts without a search.
pub const admin_counted_max: u32 = 1_000;
pub const groups_full_sqlstate = "UG001";
pub const group_places_full_sqlstate = "UG002";

/// The group statements (src/storage/groups.zig), told apart by their first CTE's name:
/// each begins "WITH group_<action> AS (".
pub const GroupAction = enum(u8) { create, edit, delete, join, ask, cancel, leave, approve, refuse, add, remove, lead, unlead };

/// The action a group statement's SQL names, or null for any other text.
pub fn groupActionOf(text: []const u8) ?GroupAction {
    const prefix = "WITH group_";
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    const rest = text[prefix.len..];
    const end = std.mem.find(u8, rest, " AS (") orelse return null;
    const action = std.meta.stringToEnum(GroupAction, rest[0..end]) orelse return null;
    assert(end > 0);
    assert(std.mem.eql(u8, rest[0..end], @tagName(action)));
    return action;
}

/// The groups, their members and their waiting requests (migration 8), shared by every
/// connection to one stand-in database. An ID of 0 is a free row. Each group's name is
/// unique ignoring ASCII case: Postgres's lower() folds more, which no test relies on.
pub const Groups = struct {
    pub const rows_max: u32 = 8;
    pub const members_max: u32 = 32;
    pub const requests_max: u32 = 16;

    pub const Kind = enum(u8) { open, request, hidden };

    pub const Group = struct {
        id: i64 = 0,
        kind: Kind = .open,
        name: [group_name_size_max]u8 = undefined,
        name_len: u8 = 0,
        description: [group_text_size_max]u8 = undefined,
        description_len: u8 = 0,

        pub fn nameSlice(group: *const Group) []const u8 {
            assert(group.id > 0);
            assert(group.name_len > 0 and group.name_len <= group_name_size_max);
            return group.name[0..group.name_len];
        }

        pub fn descriptionSlice(group: *const Group) []const u8 {
            assert(group.id > 0);
            assert(group.description_len <= group_text_size_max);
            return group.description[0..group.description_len];
        }
    };

    /// `order` numbers rows as they were made, which the admin reads take for joined_at and
    /// asked_at.
    pub const Member = struct { group: i64 = 0, user: i64 = 0, leader: bool = false, order: u32 = 0 };

    pub const Request = struct {
        group: i64 = 0,
        user: i64 = 0,
        note: [group_text_size_max]u8 = undefined,
        note_len: u8 = 0,
        order: u32 = 0,

        pub fn noteSlice(request: *const Request) []const u8 {
            assert(request.group > 0 and request.user > 0);
            assert(request.note_len <= group_text_size_max);
            return request.note[0..request.note_len];
        }
    };

    /// Groups the install may hold and places one person may hold: past either, an insert
    /// is refused with its trigger's SQLSTATE. Tests lower them, since the store holds far
    /// fewer rows.
    groups_cap: u32 = groups_max,
    places_per_user: u32 = group_places_per_user_max,
    next_group: i64 = 1,
    /// The next group statement is refused as canceled (57014), once.
    refuse_change: bool = false,
    /// The next admin read (src/admin/group_reads.zig) is refused as canceled, once.
    refuse_read: bool = false,
    /// The last `order` given to a member or a request.
    made: u32 = 0,
    groups: [rows_max]Group = @splat(.{}),
    members: [members_max]Member = @splat(.{}),
    requests: [requests_max]Request = @splat(.{}),

    pub fn groupRow(self: *Groups, id: i64) ?*Group {
        assert(id > 0);
        for (&self.groups) |*row| if (row.id == id) {
            assert(row.name_len > 0); // A group in use has its name.
            return row;
        };
        return null;
    }

    pub fn memberRow(self: *Groups, group: i64, user: i64) ?*Member {
        assert(group > 0 and user > 0);
        assert(self.next_group > group);
        for (&self.members) |*row| if (row.group == group and row.user == user) return row;
        return null;
    }

    pub fn requestRow(self: *Groups, group: i64, user: i64) ?*Request {
        assert(group > 0 and user > 0);
        assert(self.next_group > group);
        for (&self.requests) |*row| if (row.group == group and row.user == user) return row;
        return null;
    }

    /// Rows in use: groups, members, requests.
    pub fn counts(self: *const Groups) [3]u32 {
        var result: [3]u32 = @splat(0);
        for (&self.groups) |*row| result[0] += @intFromBool(row.id != 0);
        for (self.members) |row| result[1] += @intFromBool(row.group != 0);
        for (self.requests) |row| result[2] += @intFromBool(row.group != 0);
        assert(result[0] <= rows_max and result[1] <= members_max);
        assert(result[2] <= requests_max);
        return result;
    }

    /// The places `user` holds outside group `except`, as migration 8's trigger counts.
    fn placesOf(self: *const Groups, user: i64, except: i64) u32 {
        assert(user > 0 and except > 0);
        var count: u32 = 0;
        for (self.members) |row| count += @intFromBool(row.user == user and row.group != except);
        for (self.requests) |row| count += @intFromBool(row.user == user and row.group != except);
        assert(count <= members_max + requests_max);
        return count;
    }

    /// Whether another group than `except` (0 for none) has `name`, ignoring ASCII case.
    fn nameTaken(self: *const Groups, name: []const u8, except: i64) bool {
        assert(name.len > 0);
        assert(except >= 0);
        for (&self.groups) |*row| {
            if (row.id == 0 or row.id == except) continue;
            if (std.ascii.eqlIgnoreCase(row.nameSlice(), name)) return true;
        }
        return false;
    }

    /// A free row of `rows`, whose `field` is 0 when free.
    fn free(comptime T: type, comptime field: []const u8, rows: []T) ?*T {
        comptime assert(@hasField(T, field));
        assert(rows.len > 0);
        for (rows) |*row| if (@field(row, field) == 0) return row;
        return null;
    }

    /// Deletes `user`'s request to `group`, if any; whether there was one.
    fn dropRequest(self: *Groups, group: i64, user: i64) bool {
        const row = self.requestRow(group, user) orelse return false;
        row.* = .{};
        assert(self.requestRow(group, user) == null);
        return true;
    }

    /// Makes `user` a member of `group`, as an INSERT into group_members does, after the
    /// places trigger, which deletes the user's request for the group (migration 14); the
    /// caller has checked the group exists and the user isn't in it. A refused insert
    /// changes nothing, the request included, as the statement it fails is undone whole.
    fn join(self: *Groups, users: *Users, group: i64, user: i64) ?*const [5]u8 {
        assert(self.memberRow(group, user) == null);
        assert(self.groupRow(group) != null);
        if (self.placesOf(user, group) >= self.places_per_user) return group_places_full_sqlstate;
        if (users.userRowConst(user) == null) return "23503";
        const row = free(Member, "group", &self.members) orelse return "53100";
        _ = self.dropRequest(group, user);
        self.made += 1;
        row.* = .{ .group = group, .user = user, .order = self.made };
        assert(self.requestRow(group, user) == null);
        return null;
    }

    /// Adds `user`'s request to `group` with `note`, as an INSERT into group_requests does,
    /// after the places trigger. The trigger skips the insert of a member's request
    /// (migration 14): then `.skipped`, and nothing changes. The caller has checked the
    /// group exists and the user has no request for it.
    pub fn ask(self: *Groups, users: *Users, group: i64, user: i64, note: []const u8) AskResult {
        assert(self.requestRow(group, user) == null);
        assert(self.groupRow(group) != null);
        if (self.memberRow(group, user) != null) return .skipped;
        if (self.placesOf(user, group) >= self.places_per_user) return .{ .refused = group_places_full_sqlstate };
        if (!groupTextAllowed(note, false)) return .{ .refused = "23514" };
        if (users.userRowConst(user) == null) return .{ .refused = "23503" };
        const request = free(Request, "group", &self.requests) orelse return .{ .refused = "53100" };
        self.made += 1;
        request.* = .{ .group = group, .user = user, .note_len = @intCast(note.len), .order = self.made };
        @memcpy(request.note[0..request.note_len], note);
        assert(self.requestRow(group, user) == request);
        return .inserted;
    }

    pub const AskResult = union(enum) { inserted, skipped, refused: *const [5]u8 };

    /// Deletes group `id` with its members and requests, as its foreign keys cascade.
    fn drop(self: *Groups, id: i64) void {
        const row = self.groupRow(id).?;
        row.* = .{};
        for (&self.members) |*member| if (member.group == id) {
            member.* = .{};
        };
        for (&self.requests) |*request| if (request.group == id) {
            request.* = .{};
        };
        assert(self.groupRow(id) == null);
        assert(self.counts()[0] < rows_max);
    }
};

/// The groups admin reads (src/admin/group_reads.zig), the pilot's groups page read
/// (src/live/group_list.zig) and the users admin reads (src/admin/user_reads.zig), told
/// apart by their first CTE's name.
pub const GroupRead = enum(u8) { groups, group, requests, person, member, users, user };

pub fn groupReadOf(text: []const u8) ?GroupRead {
    const known = [_]struct { start: []const u8, read: GroupRead }{
        .{ .start = "WITH admin_groups AS (", .read = .groups },
        .{ .start = "WITH admin_group AS (", .read = .group },
        .{ .start = "WITH admin_requests AS (", .read = .requests },
        .{ .start = "WITH admin_person AS (", .read = .person },
        .{ .start = "WITH member_groups AS (", .read = .member },
        .{ .start = "WITH admin_users AS (", .read = .users },
        .{ .start = "WITH admin_user AS (", .read = .user },
    };
    assert(text.len > 0);
    for (known) |each| {
        assert(std.mem.endsWith(u8, each.start, " AS ("));
        if (std.mem.startsWith(u8, text, each.start)) return each.read;
    }
    return null;
}

/// Whether `user` holds a character whose lowered name starts with `search` and falls in
/// [`search`, `upper`) byte for byte, as the people list's range and `starts_with` answer
/// for the names EVE allows (ASCII, lowered byte by byte); an empty search matches
/// everyone. A search sent unlowered, or a wrong upper end, finds what Postgres would.
fn userMatches(users: *const Users, user: i64, search: []const u8, upper: []const u8) bool {
    assert(user > 0);
    assert(search.len <= bound_size_max and upper.len <= bound_size_max);
    if (search.len == 0) return true;
    for (&users.characters) |*row| {
        if (row.id == 0 or row.user != user) continue;
        var lowered: [bound_size_max]u8 = undefined;
        const name = row.nameSlice();
        for (name, 0..) |byte, at| lowered[at] = std.ascii.toLower(byte);
        const low = lowered[0..name.len];
        if (std.mem.order(u8, low, search) == .lt or std.mem.order(u8, low, upper) != .lt) continue;
        if (std.ascii.startsWithIgnoreCase(name, search)) return true;
    }
    return false;
}

/// The name of `user`'s main, or null when they have none.
fn mainNameOf(users: *const Users, user: i64) ?[]const u8 {
    assert(user > 0);
    const row = users.userRowConst(user) orelse return null;
    if (row.main == 0) return null;
    const name = users.characterRowConst(row.main).?.nameSlice();
    assert(name.len > 0);
    return name;
}

/// Sorts `items` in place by `before`, as the reads' ORDER BY does; the stores are small.
fn sortBy(comptime T: type, items: []T, context: anytype, comptime before: fn (@TypeOf(context), T, T) bool) void {
    assert(items.len <= 64);
    if (items.len < 2) return;
    for (1..items.len) |start| {
        assert(start < items.len);
        var at = start;
        while (at > 0 and before(context, items[at], items[at - 1])) : (at -= 1) {
            std.mem.swap(T, &items[at], &items[at - 1]);
        }
    }
}

/// A group statement's bound values, by the parameters its action takes.
const GroupBound = struct {
    action: GroupAction,
    actor: i64,
    admin: bool = false,
    group: i64 = 0,
    subject: i64 = 0,
    /// create and edit: the name, description and kind; ask: the note first.
    texts: [3][]const u8 = @splat(""),
};

/// What a group statement answers: its one row, or the SQLSTATE that refused it.
const GroupAnswer = union(enum) {
    row: struct { found: bool, allowed: bool, changed: i64 },
    refused: *const [5]u8,
};

/// Whether `text` passes migration 8's check on a name (`name` true, 1 to its longest) or a
/// description or note (0 to its longest): no outer spaces, and no '[[:cntrl:]]' character.
fn groupTextAllowed(text: []const u8, name: bool) bool {
    const size_max = if (name) group_name_size_max else group_text_size_max;
    assert(size_max <= 255);
    if (text.len > size_max or (name and text.len == 0)) return false;
    if (std.mem.trim(u8, text, " ").len != text.len) return false;
    return auditDetailAllowed(text);
}

/// Writes an audit-log entry for a group change, as each statement's `logged` CTE does.
fn groupAudit(users: *Users, actor: i64, comptime action: []const u8) void {
    comptime assert(auditActionAllowed(action));
    assert(actor > 0);
    users.audits += 1;
    users.audit_actor = actor;
    @memcpy(users.audit_action[0..action.len], action);
    users.audit_action_len = action.len;
}

/// A group statement, against the stores, as Postgres would run it: every check before any
/// change, so a refused statement changes nothing.
fn applyGroup(groups: *Groups, users: *Users, bound: *const GroupBound) GroupAnswer {
    assert(bound.actor > 0);
    assert(bound.action == .create or bound.group > 0);
    if (groups.refuse_change) {
        groups.refuse_change = false;
        return .{ .refused = "57014" };
    }
    return switch (bound.action) {
        .create => groupCreate(groups, users, bound),
        .edit, .delete => groupEdit(groups, users, bound),
        .join, .ask, .cancel, .leave => groupSelf(groups, users, bound),
        .approve, .refuse => groupDecide(groups, users, bound),
        .add, .remove, .lead, .unlead => groupManage(groups, users, bound),
    };
}

fn groupCreate(groups: *Groups, users: *Users, bound: *const GroupBound) GroupAnswer {
    assert(bound.action == .create);
    assert(bound.group == 0);
    if (!bound.admin) return .{ .row = .{ .found = true, .allowed = false, .changed = 0 } };
    if (groups.counts()[0] >= groups.groups_cap) return .{ .refused = groups_full_sqlstate };
    const kind = std.meta.stringToEnum(Groups.Kind, bound.texts[2]) orelse return .{ .refused = "23514" };
    if (!groupTextAllowed(bound.texts[0], true) or !groupTextAllowed(bound.texts[1], false)) return .{ .refused = "23514" };
    if (groups.nameTaken(bound.texts[0], 0)) return .{ .refused = "23505" };
    const row = Groups.free(Groups.Group, "id", &groups.groups) orelse return .{ .refused = "53100" };
    row.* = .{ .id = groups.next_group, .kind = kind, .name_len = @intCast(bound.texts[0].len), .description_len = @intCast(bound.texts[1].len) };
    @memcpy(row.name[0..row.name_len], bound.texts[0]);
    @memcpy(row.description[0..row.description_len], bound.texts[1]);
    groups.next_group += 1;
    groupAudit(users, bound.actor, "group.create");
    return .{ .row = .{ .found = true, .allowed = true, .changed = row.id } };
}

fn groupEdit(groups: *Groups, users: *Users, bound: *const GroupBound) GroupAnswer {
    assert(bound.action == .edit or bound.action == .delete);
    const row = groups.groupRow(bound.group) orelse return .{ .row = .{ .found = false, .allowed = false, .changed = 0 } };
    if (!groupVisible(groups, row, bound.actor, bound.admin)) return .{ .row = .{ .found = false, .allowed = false, .changed = 0 } };
    if (!bound.admin) return .{ .row = .{ .found = true, .allowed = false, .changed = 0 } };
    if (bound.action == .delete) {
        groups.drop(bound.group);
        groupAudit(users, bound.actor, "group.delete");
        return .{ .row = .{ .found = true, .allowed = true, .changed = 1 } };
    }
    const kind = std.meta.stringToEnum(Groups.Kind, bound.texts[2]) orelse return .{ .refused = "23514" };
    if (!groupTextAllowed(bound.texts[0], true) or !groupTextAllowed(bound.texts[1], false)) return .{ .refused = "23514" };
    if (groups.nameTaken(bound.texts[0], row.id)) return .{ .refused = "23505" };
    row.kind = kind;
    row.name_len = @intCast(bound.texts[0].len);
    @memcpy(row.name[0..row.name_len], bound.texts[0]);
    row.description_len = @intCast(bound.texts[1].len);
    @memcpy(row.description[0..row.description_len], bound.texts[1]);
    if (kind == .hidden) for (&groups.requests) |*request| if (request.group == row.id) {
        request.* = .{};
    };
    groupAudit(users, bound.actor, "group.edit");
    assert(row.id == bound.group);
    return .{ .row = .{ .found = true, .allowed = true, .changed = 1 } };
}

/// join, ask, cancel and leave: the actor on their own behalf.
fn groupSelf(groups: *Groups, users: *Users, bound: *const GroupBound) GroupAnswer {
    assert(bound.subject == 0);
    const user = bound.actor;
    const row = groups.groupRow(bound.group) orelse return .{ .row = .{ .found = false, .allowed = false, .changed = 0 } };
    if (!groupVisible(groups, row, bound.actor, bound.admin)) return .{ .row = .{ .found = false, .allowed = false, .changed = 0 } };
    const member = groups.memberRow(row.id, user) != null;
    const allowed = switch (bound.action) {
        .join => row.kind == .open,
        .ask => row.kind == .request and !member,
        .cancel, .leave => true,
        else => unreachable,
    };
    if (!allowed) return .{ .row = .{ .found = true, .allowed = false, .changed = 0 } };
    var changed: i64 = 0;
    switch (bound.action) {
        .join => {
            if (!member) {
                if (groups.join(users, row.id, user)) |code| return .{ .refused = code };
                groupAudit(users, user, "group.join");
                changed = 1;
            }
        },
        .ask => if (groups.requestRow(row.id, user) == null) {
            switch (groups.ask(users, row.id, user, bound.texts[0])) {
                .inserted => changed = 1,
                .skipped => {},
                .refused => |code| return .{ .refused = code },
            }
        },
        .cancel => changed = @intFromBool(groups.dropRequest(row.id, user)),
        .leave => if (groups.memberRow(row.id, user)) |gone| {
            gone.* = .{};
            groupAudit(users, user, "group.leave");
            changed = 1;
        },
        else => unreachable,
    }
    assert(changed == 0 or changed == 1);
    return .{ .row = .{ .found = true, .allowed = true, .changed = changed } };
}

/// Whether `group` shows to `actor`, as each statement's first CTE reads it: not hidden,
/// the actor in it, or (`admin`) the permission. A group that doesn't is not found.
fn groupVisible(groups: *Groups, group: *const Groups.Group, actor: i64, admin: bool) bool {
    assert(group.id > 0 and actor > 0);
    assert(groups.groupRow(group.id) == group);
    return group.kind != .hidden or admin or groups.memberRow(group.id, actor) != null;
}

/// Whether `actor` is a leader of `group`, as each statement's leader check reads it.
fn groupLeader(groups: *Groups, group: i64, actor: i64) bool {
    assert(group > 0 and actor > 0);
    const member = groups.memberRow(group, actor) orelse return false;
    assert(member.user == actor);
    return member.leader;
}

/// approve and refuse: a leader of the group or the permission, never in a hidden group.
fn groupDecide(groups: *Groups, users: *Users, bound: *const GroupBound) GroupAnswer {
    assert(bound.action == .approve or bound.action == .refuse);
    assert(bound.subject > 0);
    const row = groups.groupRow(bound.group) orelse return .{ .row = .{ .found = false, .allowed = false, .changed = 0 } };
    if (!groupVisible(groups, row, bound.actor, bound.admin)) return .{ .row = .{ .found = false, .allowed = false, .changed = 0 } };
    const allowed = row.kind != .hidden and (bound.admin or groupLeader(groups, row.id, bound.actor));
    if (!allowed) return .{ .row = .{ .found = true, .allowed = false, .changed = 0 } };
    if (groups.requestRow(row.id, bound.subject) == null) return .{ .row = .{ .found = true, .allowed = true, .changed = 0 } };
    var changed: i64 = 1;
    if (bound.action == .approve and groups.memberRow(row.id, bound.subject) == null) {
        // The request goes: in Postgres, approve's own delete takes it before the insert,
        // whose trigger then finds none; here join drops it, as that trigger would.
        if (groups.join(users, row.id, bound.subject)) |code| return .{ .refused = code };
        groupAudit(users, bound.actor, "group.approve");
    } else {
        if (bound.action == .approve) changed = 0 else groupAudit(users, bound.actor, "group.refuse");
        const dropped = groups.dropRequest(row.id, bound.subject);
        assert(dropped);
    }
    assert(groups.requestRow(row.id, bound.subject) == null);
    return .{ .row = .{ .found = true, .allowed = true, .changed = changed } };
}

/// add, remove, lead and unlead: the permission, or for remove a leader of the group
/// removing someone who isn't one.
fn groupManage(groups: *Groups, users: *Users, bound: *const GroupBound) GroupAnswer {
    assert(bound.subject > 0);
    assert(bound.action == .add or bound.action == .remove or bound.action == .lead or bound.action == .unlead);
    const row = groups.groupRow(bound.group) orelse return .{ .row = .{ .found = false, .allowed = false, .changed = 0 } };
    if (!groupVisible(groups, row, bound.actor, bound.admin)) return .{ .row = .{ .found = false, .allowed = false, .changed = 0 } };
    const member = groups.memberRow(row.id, bound.subject);
    const target_leader = if (member) |held| held.leader else false;
    const allowed = bound.admin or (bound.action == .remove and groupLeader(groups, row.id, bound.actor) and !target_leader);
    if (!allowed) return .{ .row = .{ .found = true, .allowed = false, .changed = 0 } };
    var changed: i64 = 0;
    switch (bound.action) {
        .add => if (member == null) {
            if (groups.join(users, row.id, bound.subject)) |code| return .{ .refused = code };
            groupAudit(users, bound.actor, "group.add");
            changed = 1;
        },
        .remove => if (member) |gone| {
            gone.* = .{};
            groupAudit(users, bound.actor, "group.remove");
            changed = 1;
        },
        .lead, .unlead => if (member) |held| {
            const lead = bound.action == .lead;
            if (held.leader != lead) {
                held.leader = lead;
                if (lead) groupAudit(users, bound.actor, "group.leader_give") else groupAudit(users, bound.actor, "group.leader_take");
                changed = 1;
            }
        },
        else => unreachable,
    }
    assert(changed == 0 or changed == 1);
    return .{ .row = .{ .found = true, .allowed = true, .changed = changed } };
}

/// The bound values of a group statement, by its action's parameters: actor, then for
/// create the permission, name, description and kind; edit the permission, group,
/// name, description and kind; delete the permission and group; join, cancel and leave
/// the group; ask the group and note; the rest the permission, group and person.
pub fn groupBound(self: anytype) Error!GroupBound {
    const action = self.group_action;
    var bound: GroupBound = .{ .action = action, .actor = try self.boundId(0) };
    switch (action) {
        .join, .cancel, .leave, .ask => {
            bound.group = try self.boundId(1);
            if (action == .ask) bound.texts[0] = try self.boundText(2);
            return bound;
        },
        else => bound.admin = try boundBool(self, 1),
    }
    switch (action) {
        .create => for (&bound.texts, 2..) |*text, at| {
            text.* = try self.boundText(@intCast(at));
        },
        .edit => {
            bound.group = try self.boundId(2);
            for (&bound.texts, 3..) |*text, at| text.* = try self.boundText(@intCast(at));
        },
        .delete => bound.group = try self.boundId(2),
        else => {
            bound.group = try self.boundId(2);
            bound.subject = try self.boundId(3);
        },
    }
    assert(bound.actor > 0);
    assert(action == .create or bound.group > 0);
    return bound;
}

/// Bound value `at` as a binary bool.
pub fn boundBool(self: anytype, at: u32) Error!bool {
    assert(at < bound_max);
    const bytes = try self.boundText(at);
    if (bytes.len != 1 or bytes[0] > 1) return error.Malformed;
    assert(self.bound_len[at].? == 1);
    return bytes[0] == 1;
}

/// A groups admin read, against the stores, as Postgres would answer it: its rows
/// oldest first from the bound offset, each with the count of all. Refused as a syntax
/// error without both stores.
pub fn groupRead(self: anytype, out: *Output) Error!void {
    assert(self.state == .ready);
    assert(self.extended == .group_read);
    self.extended = .unknown;
    const users = self.users orelse return self.syntaxError(out);
    const groups = self.groups orelse return self.syntaxError(out);
    try out.message('1', "");
    try out.message('2', "");
    const column = "\x00\x00\x00\x00\x00\x00\x00";
    const boolean = "\x00\x00\x00\x10\x00\x01\xff\xff\xff\xff\x00\x01";
    const int8 = "\x00\x00\x00\x14\x00\x08\xff\xff\xff\xff\x00\x01";
    const text = "\x00\x00\x00\x19\xff\xff\xff\xff\xff\xff\x00\x01";
    try out.message('T', switch (self.group_read) {
        .groups => "\x00\x08id" ++ column ++ int8 ++ "name" ++ column ++ text ++ "kind" ++ column ++ text ++
            "members" ++ column ++ int8 ++ "waiting" ++ column ++ int8 ++ "leaders" ++ column ++ int8 ++
            "names" ++ column ++ text ++ "total" ++ column ++ int8,
        .group => "\x00\x07name" ++ column ++ text ++ "description" ++ column ++ text ++ "kind" ++ column ++ text ++
            "user_id" ++ column ++ int8 ++ "main" ++ column ++ text ++ "leader" ++ column ++ boolean ++ "total" ++ column ++ int8,
        .requests => "\x00\x07group_id" ++ column ++ int8 ++ "name" ++ column ++ text ++ "user_id" ++ column ++ int8 ++
            "main" ++ column ++ text ++ "note" ++ column ++ text ++ "asked" ++ column ++ int8 ++ "total" ++ column ++ int8,
        .person => "\x00\x01user_id" ++ column ++ int8,
        .member => "\x00\x0apart" ++ column ++ int8 ++ "at" ++ column ++ int8 ++ "group_id" ++ column ++ int8 ++
            "name" ++ column ++ text ++ "kind" ++ column ++ text ++ "leader" ++ column ++ boolean ++
            "user_id" ++ column ++ int8 ++ "main" ++ column ++ text ++ "text" ++ column ++ text ++ "total" ++ column ++ int8,
        .users => "\x00\x04id" ++ column ++ int8 ++ "main" ++ column ++ text ++ "characters" ++ column ++ int8 ++
            "total" ++ column ++ int8,
        .user => "\x00\x09part" ++ column ++ int8 ++ "at" ++ column ++ int8 ++ "id" ++ column ++ int8 ++
            "name" ++ column ++ text ++ "label" ++ column ++ text ++ "flag" ++ column ++ boolean ++
            "leave_start" ++ column ++ int8 ++ "leave_end" ++ column ++ int8 ++ "note" ++ column ++ text,
    });
    if (groups.refuse_read) {
        groups.refuse_read = false;
        try out.message('E', "SERROR\x00C57014\x00Mcanceled\x00\x00");
        return out.ready();
    }
    switch (self.group_read) {
        .groups => try readGroups(self, groups, users, out),
        .group => try readGroup(self, groups, users, out),
        .requests => try readRequests(self, groups, users, out),
        .person => try readPerson(self, users, out),
        .member => try readMember(self, groups, users, out),
        .users => try readUsers(self, users, out),
        .user => try readUser(self, groups, users, out),
    }
    try out.message('C', "SELECT\x00");
    try out.ready();
}

pub fn fieldText(out: *Output, value: ?[]const u8) Error!void {
    assert(out.length <= out.buffer.len);
    const bytes = value orelse return out.int(i32, -1);
    assert(bytes.len <= 3 * bound_size_max + 2);
    try out.int(i32, @intCast(bytes.len));
    try out.bytes(bytes);
}

pub fn fieldInt8(out: *Output, value: i64) Error!void {
    assert(out.length <= out.buffer.len);
    try out.int(i32, 8);
    try out.int(i64, value);
}

/// The bound offset of a read, at `at`: an int8 of zero or more.
pub fn boundOffset(self: anytype, at: u32) Error!u32 {
    assert(at < bound_max);
    const len = self.bound_len[at] orelse return error.Malformed;
    if (len != 8) return error.Malformed;
    const value = std.mem.readInt(i64, self.bound[at][0..8], .big);
    if (value < 0) return error.Malformed;
    return @intCast(@min(value, std.math.maxInt(u32)));
}

pub fn readGroups(self: anytype, groups: *Groups, users: *Users, out: *Output) Error!void {
    assert(self.group_read == .groups);
    const offset = try boundOffset(self, 0);
    var picked: [Groups.rows_max]*const Groups.Group = undefined;
    var count: u32 = 0;
    for (&groups.groups) |*row| if (row.id != 0) {
        picked[count] = row;
        count += 1;
    };
    sortBy(*const Groups.Group, picked[0..count], {}, struct {
        fn before(_: void, a: *const Groups.Group, b: *const Groups.Group) bool {
            return a.id < b.id;
        }
    }.before);
    for (picked[@min(offset, count)..@min(count, offset +| 64)]) |row| {
        var tally: [3]i64 = @splat(0); // members, waiting, leaders
        var names: [Groups.members_max][]const u8 = undefined;
        var named: u32 = 0;
        for (groups.members) |member| if (member.group == row.id) {
            tally[0] += 1;
            if (member.leader) {
                tally[2] += 1;
                if (mainNameOf(users, member.user)) |name| {
                    names[named] = name;
                    named += 1;
                }
            }
        };
        for (groups.requests) |request| tally[1] += @intFromBool(request.group == row.id);
        sortBy([]const u8, names[0..named], {}, struct {
            fn before(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.before);
        var joined: [3 * bound_size_max + 2]u8 = undefined;
        var joined_len: usize = 0;
        for (names[0..@min(named, 3)], 0..) |name, at| {
            if (at > 0) {
                joined[joined_len] = '\n';
                joined_len += 1;
            }
            @memcpy(joined[joined_len..][0..name.len], name);
            joined_len += name.len;
        }
        try out.begin('D');
        try out.int(i16, 8);
        try fieldInt8(out, row.id);
        try fieldText(out, row.nameSlice());
        try fieldText(out, @tagName(row.kind));
        for (tally) |value| try fieldInt8(out, value);
        try fieldText(out, if (named == 0) null else joined[0..joined_len]);
        try fieldInt8(out, count);
        out.finish();
    }
}

pub fn readGroup(self: anytype, groups: *Groups, users: *Users, out: *Output) Error!void {
    assert(self.group_read == .group);
    const id = try self.boundId(0);
    const offset = try boundOffset(self, 1);
    const group = groups.groupRow(id) orelse return;
    assert(group.id == id);
    var picked: [Groups.members_max]Groups.Member = undefined;
    var count: u32 = 0;
    for (groups.members) |member| if (member.group == id) {
        picked[count] = member;
        count += 1;
    };
    sortBy(Groups.Member, picked[0..count], {}, struct {
        fn before(_: void, a: Groups.Member, b: Groups.Member) bool {
            return a.order < b.order;
        }
    }.before);
    if (count == 0 and offset == 0) {
        try out.begin('D');
        try out.int(i16, 7);
        try fieldText(out, group.nameSlice());
        try fieldText(out, group.descriptionSlice());
        try fieldText(out, @tagName(group.kind));
        for (0..3) |_| try out.int(i32, -1);
        try fieldInt8(out, 0);
        out.finish();
        return;
    }
    for (picked[@min(offset, count)..@min(count, offset +| 64)]) |member| {
        try out.begin('D');
        try out.int(i16, 7);
        try fieldText(out, group.nameSlice());
        try fieldText(out, group.descriptionSlice());
        try fieldText(out, @tagName(group.kind));
        try fieldInt8(out, member.user);
        try fieldText(out, mainNameOf(users, member.user));
        try out.int(i32, 1);
        try out.int(u8, @intFromBool(member.leader));
        try fieldInt8(out, count);
        out.finish();
    }
}

/// The moment the stand-in says request number `order` was made: a minute apart.
pub const asked_epoch: i64 = 1_797_940_800;

pub fn readRequests(self: anytype, groups: *Groups, users: *Users, out: *Output) Error!void {
    assert(self.group_read == .requests);
    const offset = try boundOffset(self, 0);
    var picked: [Groups.requests_max]*const Groups.Request = undefined;
    var count: u32 = 0;
    for (&groups.requests) |*request| if (request.group != 0) {
        picked[count] = request;
        count += 1;
    };
    sortBy(*const Groups.Request, picked[0..count], {}, struct {
        fn before(_: void, a: *const Groups.Request, b: *const Groups.Request) bool {
            return a.order < b.order;
        }
    }.before);
    for (picked[@min(offset, count)..@min(count, offset +| 64)]) |request| {
        try out.begin('D');
        try out.int(i16, 7);
        try fieldInt8(out, request.group);
        try fieldText(out, groups.groupRow(request.group).?.nameSlice());
        try fieldInt8(out, request.user);
        try fieldText(out, mainNameOf(users, request.user));
        try fieldText(out, request.noteSlice());
        try fieldInt8(out, asked_epoch + @as(i64, request.order) * 60);
        try fieldInt8(out, count);
        out.finish();
    }
}

/// The people list: users with a character whose name starts with the bound search,
/// ASCII case ignored (everyone for an empty one), by main's name byte for byte with
/// no main last, then by ID; the page after the bound person (their main's name, NULL
/// for none, and ID; an empty name and ID 0 for the first page), or before them when the
/// fifth value says so, one row past it; each with their characters and the count of all
/// found (without a search, at most one past the cap).
pub fn readUsers(self: anytype, users: *Users, out: *Output) Error!void {
    assert(self.group_read == .users);
    const search = try self.boundText(0);
    const upper = try self.boundText(1);
    const cursor: UserKey = .{ .name = if (self.bound_len[2] == null) null else try self.boundText(2), .id = try boundOffset(self, 3) };
    const backward = try boundBool(self, 4);
    assert(search.len <= bound_size_max);
    var picked: [Users.users_max]*const Users.User = undefined;
    var count: u32 = 0;
    for (&users.users) |*row| if (row.id != 0 and userMatches(users, row.id, search, upper)) {
        picked[count] = row;
        count += 1;
    };
    sortBy(*const Users.User, picked[0..count], @as(*const Users, users), struct {
        fn before(store: *const Users, a: *const Users.User, b: *const Users.User) bool {
            return keyBefore(.{ .name = mainNameOf(store, a.id), .id = @intCast(a.id) }, .{ .name = mainNameOf(store, b.id), .id = @intCast(b.id) });
        }
    }.before);
    // The first row after the cursor, and the page's rows on its side of it.
    var split: u32 = 0;
    while (split < count and !keyBefore(cursor, .{ .name = mainNameOf(users, picked[split].id), .id = @intCast(picked[split].id) })) split += 1;
    if (backward) {
        while (split > 0 and !keyBefore(.{ .name = mainNameOf(users, picked[split - 1].id), .id = @intCast(picked[split - 1].id) }, cursor)) split -= 1;
    }
    const take = admin_rows_max + 1;
    const rows = if (backward) picked[split -| take..split] else picked[split..@min(count, split + take)];
    const total = if (search.len == 0) @min(count, admin_counted_max + 1) else count;
    for (rows) |row| {
        try out.begin('D');
        try out.int(i16, 4);
        try fieldInt8(out, row.id);
        try fieldText(out, mainNameOf(users, row.id));
        try fieldInt8(out, users.countOf(row.id));
        try fieldInt8(out, total);
        out.finish();
    }
}

/// Where a person stands in the people list: their main's name (null for none, which
/// sorts last) and ID.
const UserKey = struct { name: ?[]const u8, id: u64 };

fn keyBefore(a: UserKey, b: UserKey) bool {
    assert(a.name == null or a.name.?.len <= bound_size_max);
    assert(b.name == null or b.name.?.len <= bound_size_max);
    if (a.name == null or b.name == null) return a.name != null or (b.name == null and a.id < b.id);
    const order = std.mem.order(u8, a.name.?, b.name.?);
    return order == .lt or (order == .eq and a.id < b.id);
}

/// One person: their own row with the leave, every character (the main first, then by
/// name byte for byte, then by ID) with its label, and every group they are in (by
/// name, then ID) with their leader mark. No row for a person who isn't there.
pub fn readUser(self: anytype, groups: *Groups, users: *Users, out: *Output) Error!void {
    assert(self.group_read == .user);
    const id = try self.boundId(0);
    const person = users.userRowConst(id) orelse return;
    assert(person.id == id);
    try out.begin('D');
    try out.int(i16, 9);
    try fieldInt8(out, 0);
    try fieldInt8(out, 1);
    for (0..3) |_| try out.int(i32, -1);
    try fieldBool(out, false);
    if (person.leave_start) |start| try fieldInt8(out, start) else try out.int(i32, -1);
    if (person.leave_end) |end| try fieldInt8(out, end) else try out.int(i32, -1);
    try fieldText(out, person.leaveNoteSlice());
    out.finish();
    var characters: [Users.characters_max]*const Users.Character = undefined;
    var count: u32 = 0;
    for (&users.characters) |*row| if (row.id != 0 and row.user == id) {
        characters[count] = row;
        count += 1;
    };
    sortBy(*const Users.Character, characters[0..count], person.main, struct {
        fn before(main: i64, a: *const Users.Character, b: *const Users.Character) bool {
            if ((a.id == main) != (b.id == main)) return a.id == main;
            const order = std.mem.order(u8, a.nameSlice(), b.nameSlice());
            return order == .lt or (order == .eq and a.id < b.id);
        }
    }.before);
    for (characters[0..count], 1..) |row, at| {
        try partStart(out, 1, @intCast(at), row.id);
        try fieldText(out, row.nameSlice());
        try fieldText(out, row.labelSlice());
        try fieldBool(out, row.id == person.main);
        for (0..3) |_| try out.int(i32, -1);
        out.finish();
    }
    var joined: [Groups.members_max]MemberRow = undefined;
    var places: u32 = 0;
    for (groups.members) |member| if (member.group != 0 and member.user == id) {
        joined[places] = .{ .group = groups.groupRow(member.group).?, .leader = member.leader };
        places += 1;
    };
    sortBy(MemberRow, joined[0..places], {}, byName);
    for (joined[0..places], 1..) |row, at| {
        try partStart(out, 2, @intCast(at), row.group.id);
        try fieldText(out, row.group.nameSlice());
        try out.int(i32, -1);
        try fieldBool(out, row.leader);
        for (0..3) |_| try out.int(i32, -1);
        out.finish();
    }
}

/// Starts a `ReadUser` row: its part, its number in the part and its ID.
pub fn partStart(out: *Output, part: i64, at: i64, id: i64) Error!void {
    assert(part > 0 and at > 0);
    assert(id > 0);
    try out.begin('D');
    try out.int(i16, 9);
    try fieldInt8(out, part);
    try fieldInt8(out, at);
    try fieldInt8(out, id);
}

pub fn fieldBool(out: *Output, value: bool) Error!void {
    assert(out.length <= out.buffer.len);
    const before = out.length;
    try out.int(i32, 1);
    try out.int(u8, @intFromBool(value));
    assert(out.length == before + 5);
}

/// One row of the pilot's groups page read: its part, its number, and its columns.
pub const MemberRow = struct {
    group: *const Groups.Group,
    leader: bool = false,
    asker: ?i64 = null,
    note: ?[]const u8 = null,
};

pub fn byName(_: void, a: MemberRow, b: MemberRow) bool {
    assert(a.group.id > 0 and b.group.id > 0);
    assert(a.group.name_len > 0 and b.group.name_len > 0);
    const order = std.mem.order(u8, a.group.nameSlice(), b.group.nameSlice());
    return order == .lt or (order == .eq and a.group.id < b.group.id);
}

/// The pilot's groups page read: the requests waiting on groups the pilot ($1) leads,
/// oldest first; their groups and their requests, by name; and the groups they may join
/// or ask to join, by name, from the bound offset ($2).
pub fn readMember(self: anytype, groups: *Groups, users: *Users, out: *Output) Error!void {
    assert(self.group_read == .member);
    const me = try self.boundId(0);
    const offset = try boundOffset(self, 1);
    var rows: [4][Groups.members_max + Groups.requests_max]MemberRow = undefined;
    var counts: [4]u32 = @splat(0);
    var orders: [Groups.requests_max]u32 = undefined;
    for (&groups.requests) |*request| if (request.group != 0) {
        // Postgres deletes a group's requests with it.
        const group = groups.groupRow(request.group) orelse continue;
        const leads = if (groups.memberRow(request.group, me)) |member| member.leader else false;
        if (request.user == me) {
            rows[2][counts[2]] = .{ .group = group };
            counts[2] += 1;
        }
        if (!leads or group.kind == .hidden) continue;
        rows[0][counts[0]] = .{ .group = group, .asker = request.user, .note = request.noteSlice() };
        orders[counts[0]] = request.order;
        counts[0] += 1;
    };
    // Oldest first: a request's `order` is when it was made.
    for (1..@max(counts[0], 1)) |start| {
        var at = start;
        while (at > 0 and orders[at] < orders[at - 1]) : (at -= 1) {
            std.mem.swap(MemberRow, &rows[0][at], &rows[0][at - 1]);
            std.mem.swap(u32, &orders[at], &orders[at - 1]);
        }
    }
    for (groups.members) |member| if (member.group != 0 and member.user == me) {
        rows[1][counts[1]] = .{ .group = groups.groupRow(member.group) orelse continue, .leader = member.leader };
        counts[1] += 1;
    };
    for (&groups.groups) |*group| if (group.id != 0 and group.kind != .hidden and
        groups.memberRow(group.id, me) == null and groups.requestRow(group.id, me) == null)
    {
        rows[3][counts[3]] = .{ .group = group, .note = group.descriptionSlice() };
        counts[3] += 1;
    };
    assert(counts[1] + counts[2] <= Groups.members_max + Groups.requests_max);
    for (1..4) |part| sortBy(MemberRow, rows[part][0..counts[part]], {}, byName);
    for (0..4) |part| {
        const first: u32 = if (part == 3) @min(offset, counts[3]) else 0;
        const limit: u32 = if (part == 1 or part == 2) group_places_per_user_max else groups_page_rows_max;
        const last: u32 = @min(counts[part], first +| limit);
        for (rows[part][first..last], first..) |row, at| {
            try out.begin('D');
            try out.int(i16, 10);
            try fieldInt8(out, @intCast(part));
            try fieldInt8(out, @intCast(at + 1));
            try fieldInt8(out, row.group.id);
            try fieldText(out, row.group.nameSlice());
            try fieldText(out, @tagName(row.group.kind));
            try out.int(i32, 1);
            try out.int(u8, @intFromBool(row.leader));
            if (row.asker) |user| try fieldInt8(out, user) else try out.int(i32, -1);
            try fieldText(out, if (row.asker) |user| mainNameOf(users, user) else null);
            try fieldText(out, row.note);
            try fieldInt8(out, counts[part]);
            out.finish();
        }
    }
}

pub fn readPerson(self: anytype, users: *Users, out: *Output) Error!void {
    assert(self.group_read == .person);
    const name = try self.boundText(0);
    if (name.len == 0) return error.Malformed;
    var found: [2]i64 = undefined;
    var count: u32 = 0;
    for (&users.characters) |*row| {
        if (row.id == 0 or !std.mem.eql(u8, row.nameSlice(), name)) continue;
        if (count > 0 and found[0] == row.user) continue;
        if (count == 2) break;
        found[count] = row.user;
        count += 1;
    }
    if (count == 2 and found[1] < found[0]) std.mem.swap(i64, &found[0], &found[1]);
    assert(count < 2 or found[0] != found[1]);
    for (found[0..count]) |user| {
        try out.begin('D');
        try out.int(i16, 1);
        try fieldInt8(out, user);
        out.finish();
    }
}

/// A group statement, against the stores: its one row of found, allowed and changed,
/// or the SQLSTATE that refused it. Refused as a syntax error without both stores.
pub fn groupChange(self: anytype, out: *Output) Error!void {
    assert(self.state == .ready);
    assert(self.extended == .group_change);
    self.extended = .unknown;
    const users = self.users orelse return self.syntaxError(out);
    const groups = self.groups orelse return self.syntaxError(out);
    const bound = try groupBound(self);
    try out.message('1', "");
    try out.message('2', "");
    const column = "\x00\x00\x00\x00\x00\x00\x00";
    const boolean = "\x00\x00\x00\x10\x00\x01\xff\xff\xff\xff\x00\x01";
    const int8 = "\x00\x00\x00\x14\x00\x08\xff\xff\xff\xff\x00\x01";
    try out.message('T', "\x00\x03found" ++ column ++ boolean ++ "allowed" ++ column ++ boolean ++ "changed" ++ column ++ int8);
    switch (applyGroup(groups, users, &bound)) {
        .row => |row| {
            try out.begin('D');
            try out.int(i16, 3);
            try out.int(i32, 1);
            try out.int(u8, @intFromBool(row.found));
            try out.int(i32, 1);
            try out.int(u8, @intFromBool(row.allowed));
            try out.int(i32, 8);
            try out.int(i64, row.changed);
            out.finish();
            try out.message('C', "SELECT 1\x00");
        },
        .refused => |code| {
            try out.begin('E');
            try out.string("SERROR");
            try out.bytes("C");
            try out.string(code);
            try out.bytes("Mrefused\x00\x00");
            out.finish();
        },
    }
    try out.ready();
}
