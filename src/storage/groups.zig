//! Groups' storage (roadmap core 28): the tables, and the statements that change a group,
//! its members and its requests, each with its audit-log entry.
//!
//! Job:
//!   Keep groups in Postgres and change them only as src/access/groups.zig allows. Three
//!   tables: `groups` (name, description, kind), `group_members` (a leader mark and when
//!   they joined) and `group_requests` (a note and when). A request is deleted once it is
//!   approved, refused or cancelled; the audit log keeps the history. Deleting a group
//!   deletes its members and requests, and so does deleting a user.
//!
//!   Each change is one statement, which writes its audit-log entry too, so neither
//!   happens without the other. Logged: create, edit, delete, join, leave, approve,
//!   refuse, add, remove, leader given and leader taken; asking and cancelling are not.
//!   Who may act is checked in that same statement: a leader's role is read, and locked,
//!   by the statement that uses it, so a leader who lost the role a moment ago is
//!   refused. The groups permission is the caller's to read on the same request, as the
//!   admin frame reads it (src/admin/root.zig), and is passed in.
//!
//!   Each statement answers one row: whether the group was found, whether the person was
//!   allowed, and how many changes it made (for create, the new group's ID). Approving a
//!   request that was cancelled meanwhile is allowed and changes nothing, and says so.
//!   A person is in a group or asking for it, never both (migration 14): a new membership,
//!   by joining, an add or an approval, deletes their waiting request for it, and asking
//!   while a member changes nothing, even when the two race. Making a group hidden deletes
//!   its waiting requests, and a leader who leaves is no longer a leader.
//!
//!   Limits, enforced in Postgres like the character cap (src/users/root.zig): at most
//!   `groups_max` groups, and at most `places_per_user_max` memberships plus waiting
//!   requests per person. Each trigger locks before it counts, so racing inserts count
//!   one after the other.
//!
//! Inputs:
//!   A `Change`: the action, the person acting, whether they hold the groups permission,
//!   and what the action needs. The backend's answers; the row read back is untrusted and
//!   checked with a named error.
//!
//! Outputs:
//!   Once the job ends well, its `Outcome`; on failure, `failure` (and `sqlstate` for a
//!   refused statement, which `refusal` names).
//!
//! Limits (src/constants.zig): groups_max, groups_per_user_max, group_name_size_max,
//! group_text_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const rules = @import("../access/groups.zig");
const users = @import("../users/root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");

pub const UserId = users.UserId;
/// A group's ID, as the groups table numbers them from 1.
pub const GroupId = u64;

pub const groups_max: u32 = constants.groups_max;
pub const places_per_user_max: u32 = constants.groups_per_user_max;
pub const name_size_max: u32 = rules.name_size_max;
pub const text_size_max: u32 = rules.text_size_max;

/// The SQLSTATEs migration 8's triggers raise: the install holds `groups_max` groups; the
/// person holds `places_per_user_max` places; a trigger ran outside READ COMMITTED, where
/// its count could miss a racing insert. Codes of the app's own, as users/root.zig's are.
pub const groups_full_sqlstate = "UG001";
pub const places_full_sqlstate = "UG002";
pub const isolation_sqlstate = "UG003";
/// The advisory lock the groups cap takes before it counts.
const groups_lock: u32 = 4_732_819;

/// Migration 8. The checks repeat the app's text rules (src/access/groups.zig) on length,
/// trimming and control characters; a name is unique ignoring case. Members and requests
/// go with their group and their user. Making a group hidden deletes its waiting requests
/// in a trigger, which runs once the edit holds the group's row and reads afresh, so a
/// request an ask committed while the edit waited is deleted too.
pub const schema_sql = std.fmt.comptimePrint(
    \\CREATE TABLE groups (
    \\    id int8 GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    \\    name text NOT NULL CHECK (octet_length(name) BETWEEN 1 AND {d}
    \\        AND name = btrim(name, ' ') AND name !~ '[[:cntrl:]]'),
    \\    description text NOT NULL CHECK (octet_length(description) <= {d}
    \\        AND description = btrim(description, ' ') AND description !~ '[[:cntrl:]]'),
    \\    kind text NOT NULL CHECK (kind IN ('open', 'request', 'hidden'))
    \\);
    \\CREATE UNIQUE INDEX groups_name_key ON groups (lower(name));
    \\CREATE TABLE group_members (
    \\    group_id int8 NOT NULL REFERENCES groups (id) ON DELETE CASCADE,
    \\    user_id int8 NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    \\    leader bool NOT NULL DEFAULT false,
    \\    joined_at timestamptz NOT NULL DEFAULT statement_timestamp(),
    \\    PRIMARY KEY (group_id, user_id)
    \\);
    \\CREATE INDEX group_members_user ON group_members (user_id);
    \\CREATE TABLE group_requests (
    \\    group_id int8 NOT NULL REFERENCES groups (id) ON DELETE CASCADE,
    \\    user_id int8 NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    \\    note text NOT NULL CHECK (octet_length(note) <= {d}
    \\        AND note = btrim(note, ' ') AND note !~ '[[:cntrl:]]'),
    \\    asked_at timestamptz NOT NULL DEFAULT statement_timestamp(),
    \\    PRIMARY KEY (group_id, user_id)
    \\);
    \\CREATE INDEX group_requests_user ON group_requests (user_id);
    \\CREATE FUNCTION groups_cap_check() RETURNS trigger LANGUAGE plpgsql AS $check$
    \\BEGIN
    \\    IF current_setting('transaction_isolation') <> 'read committed' THEN
    \\        RAISE EXCEPTION 'the groups caps need read committed' USING ERRCODE = '{s}';
    \\    END IF;
    \\    PERFORM pg_advisory_xact_lock({d});
    \\    IF (SELECT count(*) FROM groups) >= {d} THEN
    \\        RAISE EXCEPTION 'there are {d} groups already' USING ERRCODE = '{s}';
    \\    END IF;
    \\    RETURN NEW;
    \\END
    \\$check$;
    \\CREATE TRIGGER groups_cap BEFORE INSERT ON groups
    \\    FOR EACH ROW EXECUTE FUNCTION groups_cap_check();
    \\CREATE FUNCTION group_places_check() RETURNS trigger LANGUAGE plpgsql AS $check$
    \\BEGIN
    \\    IF current_setting('transaction_isolation') <> 'read committed' THEN
    \\        RAISE EXCEPTION 'the groups caps need read committed' USING ERRCODE = '{s}';
    \\    END IF;
    \\    PERFORM 1 FROM users WHERE id = NEW.user_id FOR NO KEY UPDATE;
    \\    IF (SELECT count(*) FROM group_members WHERE user_id = NEW.user_id AND group_id <> NEW.group_id)
    \\        + (SELECT count(*) FROM group_requests WHERE user_id = NEW.user_id AND group_id <> NEW.group_id) >= {d} THEN
    \\        RAISE EXCEPTION 'user % holds {d} groups and requests already', NEW.user_id USING ERRCODE = '{s}';
    \\    END IF;
    \\    RETURN NEW;
    \\END
    \\$check$;
    \\CREATE TRIGGER group_members_places BEFORE INSERT ON group_members
    \\    FOR EACH ROW EXECUTE FUNCTION group_places_check();
    \\CREATE TRIGGER group_requests_places BEFORE INSERT ON group_requests
    \\    FOR EACH ROW EXECUTE FUNCTION group_places_check();
    \\CREATE FUNCTION groups_hidden_drop() RETURNS trigger LANGUAGE plpgsql AS $drop$
    \\BEGIN
    \\    DELETE FROM group_requests WHERE group_id = NEW.id;
    \\    RETURN NULL;
    \\END
    \\$drop$;
    \\CREATE TRIGGER groups_hidden AFTER UPDATE OF kind ON groups
    \\    FOR EACH ROW WHEN (NEW.kind = 'hidden') EXECUTE FUNCTION groups_hidden_drop()
, .{
    name_size_max,       text_size_max,        text_size_max,
    isolation_sqlstate,  groups_lock,          groups_max,
    groups_max,          groups_full_sqlstate, isolation_sqlstate,
    places_per_user_max, places_per_user_max,  places_full_sqlstate,
});

/// Migration 14: a person is in a group or asking for it, never both. The places trigger
/// already locks the person's row before it counts; under that lock it now also keeps the
/// two apart. A request for a group the person is in isn't inserted (the trigger answers
/// null, so the statement changes nothing), and a new membership deletes the person's
/// request for the same group. So an ask racing a join, an add or an approval leaves one
/// row, whichever commits first. Join and add don't delete the request themselves:
/// Postgres refuses a statement's delete of a row a trigger it fired has deleted already.
/// Approve deletes the request it takes before its insert, so the trigger finds no row
/// left. Then the requests of people already members are deleted.
pub const exclusive_sql = std.fmt.comptimePrint(
    \\CREATE OR REPLACE FUNCTION group_places_check() RETURNS trigger LANGUAGE plpgsql AS $check$
    \\BEGIN
    \\    IF current_setting('transaction_isolation') <> 'read committed' THEN
    \\        RAISE EXCEPTION 'the groups caps need read committed' USING ERRCODE = '{s}';
    \\    END IF;
    \\    PERFORM 1 FROM users WHERE id = NEW.user_id FOR NO KEY UPDATE;
    \\    IF TG_TABLE_NAME = 'group_requests' THEN
    \\        IF EXISTS (SELECT 1 FROM group_members WHERE group_id = NEW.group_id AND user_id = NEW.user_id) THEN
    \\            RETURN NULL;
    \\        END IF;
    \\    ELSE
    \\        DELETE FROM group_requests WHERE group_id = NEW.group_id AND user_id = NEW.user_id;
    \\    END IF;
    \\    IF (SELECT count(*) FROM group_members WHERE user_id = NEW.user_id AND group_id <> NEW.group_id)
    \\        + (SELECT count(*) FROM group_requests WHERE user_id = NEW.user_id AND group_id <> NEW.group_id) >= {d} THEN
    \\        RAISE EXCEPTION 'user % holds {d} groups and requests already', NEW.user_id USING ERRCODE = '{s}';
    \\    END IF;
    \\    RETURN NEW;
    \\END
    \\$check$;
    \\DELETE FROM group_requests r USING group_members m WHERE r.group_id = m.group_id AND r.user_id = m.user_id
, .{ isolation_sqlstate, places_per_user_max, places_per_user_max, places_full_sqlstate });

/// What a change does.
pub const Action = enum(u8) {
    create,
    edit,
    delete,
    join,
    ask,
    cancel,
    leave,
    approve,
    refuse,
    add,
    remove,
    lead,
    unlead,
};

/// The parameters an action's statement takes, after the actor's ID ($1).
const Shape = enum {
    /// $2 permission, $3 name, $4 description, $5 kind.
    create,
    /// $2 permission, $3 group, $4 name, $5 description, $6 kind.
    edit,
    /// $2 permission, $3 group.
    group,
    /// $2 group: the actor on their own behalf.
    own,
    /// $2 group, $3 note.
    ask,
    /// $2 permission, $3 group, $4 the person acted on.
    person,
};

fn shapeOf(action: Action) Shape {
    return switch (action) {
        .create => .create,
        .edit => .edit,
        .delete => .group,
        .join, .cancel, .leave => .own,
        .ask => .ask,
        .approve, .refuse, .add, .remove, .lead, .unlead => .person,
    };
}

/// The audit-log entry each statement writes, as `INSERT ... SELECT` from the CTE named
/// `from`, whose rows carry `subject` and `detail`.
fn logged(comptime action: []const u8, comptime from: []const u8, comptime subject: []const u8, comptime detail: []const u8) []const u8 {
    return "logged AS (INSERT INTO audit_log (actor_user_id, action, subject_user_id, detail) SELECT $1, 'group." ++
        action ++ "', " ++ subject ++ ", " ++ detail ++ " FROM " ++ from ++ " RETURNING id) ";
}

/// The row every statement but create answers: the group found, the actor allowed, and
/// the rows the CTE `changed` counts.
fn answer(comptime first: []const u8, comptime changed: []const u8) []const u8 {
    return "SELECT EXISTS (SELECT 1 FROM " ++ first ++ "), EXISTS (SELECT 1 FROM ok), (SELECT count(*) FROM " ++ changed ++ ")";
}

/// Whether the actor ($1) is a leader of group `group`: their row read, and locked, by the
/// statement that acts, so a role taken a moment ago is seen.
fn leaderOf(comptime group: []const u8) []const u8 {
    return "EXISTS (SELECT 1 FROM group_members l WHERE l.group_id = " ++ group ++ " AND l.user_id = $1 AND l.leader FOR SHARE)";
}

/// Whether the group shows to the actor ($1), as `rules.allows(.see, ...)` says: not hidden,
/// or the actor is in it, or (`admin`) holds the permission. A group that doesn't show is
/// answered as not found, so its ID tells an outsider nothing.
fn visible(comptime admin: bool) []const u8 {
    return "(" ++ (if (admin) "$2 OR " else "") ++ "kind <> 'hidden' OR EXISTS (SELECT 1 FROM group_members v " ++
        "WHERE v.group_id = groups.id AND v.user_id = $1))";
}

const per_group = "'group ' || group_id";
const named = "'group ' || id || ' ' || name";

/// Each action's statement. Every one begins "WITH group_<action> AS (", which the stand-in
/// Postgres reads to tell them apart, and answers (found bool, allowed bool, changed int8).
const sql = struct {
    const create = "WITH group_create AS (SELECT 1 WHERE $2), " ++
        "made AS (INSERT INTO groups (name, description, kind) SELECT $3, $4, $5 FROM group_create RETURNING id, name), " ++
        logged("create", "made", "NULL", named) ++
        "SELECT true, $2, coalesce((SELECT id FROM made), 0)::int8";
    const edit = "WITH group_edit AS (SELECT id FROM groups WHERE id = $3 AND " ++ visible(true) ++ "), ok AS (SELECT id FROM group_edit WHERE $2), " ++
        "edited AS (UPDATE groups e SET name = $4, description = $5, kind = $6 FROM ok WHERE e.id = ok.id RETURNING e.id, e.name, e.kind), " ++
        logged("edit", "edited", "NULL", named) ++ answer("group_edit", "logged");
    const delete = "WITH group_delete AS (SELECT id FROM groups WHERE id = $3 AND " ++ visible(true) ++ "), ok AS (SELECT id FROM group_delete WHERE $2), " ++
        "gone AS (DELETE FROM groups d USING ok WHERE d.id = ok.id RETURNING d.id, d.name), " ++
        logged("delete", "gone", "NULL", named) ++ answer("group_delete", "logged");
    const join = "WITH group_join AS (SELECT id, kind FROM groups WHERE id = $2 AND " ++ visible(false) ++ " FOR SHARE), ok AS (SELECT id FROM group_join WHERE kind = 'open'), " ++
        "joined AS (INSERT INTO group_members (group_id, user_id) SELECT id, $1 FROM ok WHERE NOT EXISTS " ++
        "(SELECT 1 FROM group_members m WHERE m.group_id = ok.id AND m.user_id = $1) ON CONFLICT DO NOTHING RETURNING group_id, user_id), " ++
        logged("join", "joined", "user_id", per_group) ++ answer("group_join", "logged");
    const ask = "WITH group_ask AS (SELECT id, kind FROM groups WHERE id = $2 AND " ++ visible(false) ++ " FOR SHARE), ok AS (SELECT id FROM group_ask g WHERE kind = 'request' " ++
        "AND NOT EXISTS (SELECT 1 FROM group_members m WHERE m.group_id = g.id AND m.user_id = $1)), " ++
        "asked AS (INSERT INTO group_requests (group_id, user_id, note) SELECT id, $1, $3 FROM ok WHERE NOT EXISTS " ++
        "(SELECT 1 FROM group_requests r WHERE r.group_id = ok.id AND r.user_id = $1) ON CONFLICT DO NOTHING RETURNING group_id) " ++
        answer("group_ask", "asked");
    const cancel = "WITH group_cancel AS (SELECT id FROM groups WHERE id = $2 AND " ++ visible(false) ++ "), ok AS (SELECT id FROM group_cancel), " ++
        "gone AS (DELETE FROM group_requests r USING ok WHERE r.group_id = ok.id AND r.user_id = $1 RETURNING r.group_id) " ++
        answer("group_cancel", "gone");
    const leave = "WITH group_leave AS (SELECT id FROM groups WHERE id = $2 AND " ++ visible(false) ++ "), ok AS (SELECT id FROM group_leave), " ++
        "gone AS (DELETE FROM group_members m USING ok WHERE m.group_id = ok.id AND m.user_id = $1 RETURNING m.group_id, m.user_id), " ++
        logged("leave", "gone", "user_id", per_group) ++ answer("group_leave", "logged");
    const approve = "WITH group_approve AS (SELECT id, kind FROM groups WHERE id = $3 AND " ++ visible(true) ++ " FOR SHARE), " ++
        "ok AS (SELECT id FROM group_approve g WHERE kind <> 'hidden' AND ($2 OR " ++ leaderOf("g.id") ++ ")), " ++
        "taken AS (DELETE FROM group_requests r USING ok WHERE r.group_id = ok.id AND r.user_id = $4 RETURNING r.group_id, r.user_id), " ++
        "joined AS (INSERT INTO group_members (group_id, user_id) SELECT group_id, user_id FROM taken t WHERE NOT EXISTS " ++
        "(SELECT 1 FROM group_members m WHERE m.group_id = t.group_id AND m.user_id = t.user_id) ON CONFLICT DO NOTHING RETURNING group_id, user_id), " ++
        logged("approve", "joined", "user_id", per_group) ++ answer("group_approve", "logged");
    const refuse = "WITH group_refuse AS (SELECT id, kind FROM groups WHERE id = $3 AND " ++ visible(true) ++ "), " ++
        "ok AS (SELECT id FROM group_refuse g WHERE kind <> 'hidden' AND ($2 OR " ++ leaderOf("g.id") ++ ")), " ++
        "gone AS (DELETE FROM group_requests r USING ok WHERE r.group_id = ok.id AND r.user_id = $4 RETURNING r.group_id, r.user_id), " ++
        logged("refuse", "gone", "user_id", per_group) ++ answer("group_refuse", "logged");
    const add = "WITH group_add AS (SELECT id FROM groups WHERE id = $3 AND " ++ visible(true) ++ "), ok AS (SELECT id FROM group_add WHERE $2), " ++
        "added AS (INSERT INTO group_members (group_id, user_id) SELECT id, $4 FROM ok WHERE NOT EXISTS " ++
        "(SELECT 1 FROM group_members m WHERE m.group_id = ok.id AND m.user_id = $4) ON CONFLICT DO NOTHING RETURNING group_id, user_id), " ++
        logged("add", "added", "user_id", per_group) ++ answer("group_add", "logged");
    const remove = "WITH group_remove AS (SELECT id FROM groups WHERE id = $3 AND " ++ visible(true) ++ "), ok AS (SELECT id FROM group_remove g WHERE $2 OR (" ++
        leaderOf("g.id") ++ " AND NOT EXISTS (SELECT 1 FROM group_members t WHERE t.group_id = g.id AND t.user_id = $4 AND t.leader))), " ++
        "gone AS (DELETE FROM group_members m USING ok WHERE m.group_id = ok.id AND m.user_id = $4 AND ($2 OR NOT m.leader) " ++
        "RETURNING m.group_id, m.user_id), " ++
        logged("remove", "gone", "user_id", per_group) ++ answer("group_remove", "logged");
    const lead = "WITH group_lead AS (SELECT id FROM groups WHERE id = $3 AND " ++ visible(true) ++ "), ok AS (SELECT id FROM group_lead WHERE $2), " ++
        "made AS (UPDATE group_members m SET leader = true FROM ok WHERE m.group_id = ok.id AND m.user_id = $4 AND NOT m.leader " ++
        "RETURNING m.group_id, m.user_id), " ++
        logged("leader_give", "made", "user_id", per_group) ++ answer("group_lead", "logged");
    const unlead = "WITH group_unlead AS (SELECT id FROM groups WHERE id = $3 AND " ++ visible(true) ++ "), ok AS (SELECT id FROM group_unlead WHERE $2), " ++
        "made AS (UPDATE group_members m SET leader = false FROM ok WHERE m.group_id = ok.id AND m.user_id = $4 AND m.leader " ++
        "RETURNING m.group_id, m.user_id), " ++
        logged("leader_take", "made", "user_id", per_group) ++ answer("group_unlead", "logged");
};

const columns: []const query.Type = &.{ .bool, .bool, .int8 };

fn parameterTypes(comptime shape: Shape) []const query.Type {
    return switch (shape) {
        .create => &.{ .int8, .bool, .text, .text, .text },
        .edit => &.{ .int8, .bool, .int8, .text, .text, .text },
        .group => &.{ .int8, .bool, .int8 },
        .own => &.{ .int8, .int8 },
        .ask => &.{ .int8, .int8, .text },
        .person => &.{ .int8, .bool, .int8, .int8 },
    };
}

/// The statement for `action`.
pub fn StatementOf(comptime action: Action) type {
    return query.Statement(@field(sql, @tagName(action)), parameterTypes(shapeOf(action)), columns);
}

comptime {
    for (std.enums.values(Action)) |action| {
        const text = StatementOf(action).text;
        assert(std.mem.startsWith(u8, text, "WITH group_" ++ @tagName(action) ++ " AS ("));
    }
}

/// One change, as the caller asks it. Make it with the `init` functions, which take only
/// what each action needs.
pub const Change = struct {
    action: Action,
    actor: UserId,
    /// Whether the actor holds the groups permission, as the caller read it on this request.
    admin: bool = false,
    /// The group acted on; 0 for create.
    group: GroupId = 0,
    /// The person acted on, for approve, refuse, add, remove, lead and unlead.
    subject: UserId = 0,
    name: rules.Name = .{},
    description: rules.Text = .{},
    kind: rules.Kind = .open,
    /// The request's note, for ask.
    note: rules.Text = .{},

    pub fn initCreate(actor: UserId, admin: bool, name: *const rules.Name, description: *const rules.Text, kind: rules.Kind) Change {
        assert(actor > 0 and name.len > 0);
        assert(description.len <= text_size_max);
        return .{ .action = .create, .actor = actor, .admin = admin, .name = name.*, .description = description.*, .kind = kind };
    }

    pub fn initEdit(actor: UserId, admin: bool, group: GroupId, name: *const rules.Name, description: *const rules.Text, kind: rules.Kind) Change {
        assert(actor > 0 and group > 0);
        assert(name.len > 0 and description.len <= text_size_max);
        return .{ .action = .edit, .actor = actor, .admin = admin, .group = group, .name = name.*, .description = description.*, .kind = kind };
    }

    pub fn initDelete(actor: UserId, admin: bool, group: GroupId) Change {
        assert(actor > 0);
        assert(group > 0);
        return .{ .action = .delete, .actor = actor, .admin = admin, .group = group };
    }

    /// join, cancel or leave: the actor on their own behalf.
    pub fn initOwn(action: Action, actor: UserId, group: GroupId) Change {
        assert(shapeOf(action) == .own);
        assert(actor > 0 and group > 0);
        return .{ .action = action, .actor = actor, .group = group };
    }

    pub fn initAsk(actor: UserId, group: GroupId, note: *const rules.Text) Change {
        assert(actor > 0 and group > 0);
        assert(note.len <= text_size_max);
        return .{ .action = .ask, .actor = actor, .group = group, .note = note.* };
    }

    /// approve, refuse, add, remove, lead or unlead: the actor on `subject`.
    pub fn initPerson(action: Action, actor: UserId, admin: bool, group: GroupId, subject: UserId) Change {
        assert(shapeOf(action) == .person);
        assert(actor > 0 and group > 0 and subject > 0);
        return .{ .action = action, .actor = actor, .admin = admin, .group = group, .subject = subject };
    }
};

pub const ParameterError = error{
    /// A user or group ID of zero or above int8's range.
    IdInvalid,
};

fn idValue(id: u64) ParameterError!query.Value {
    if (id == 0 or id > std.math.maxInt(i64)) return error.IdInvalid;
    const value: query.Value = .{ .int8 = @intCast(id) };
    assert(value.int8 > 0);
    assert(@as(u64, @intCast(value.int8)) == id);
    return value;
}

/// `action`'s parameters for `change`, pointing into it.
pub fn parametersOf(comptime action: Action, change: *const Change) ParameterError!StatementOf(action).Parameters {
    assert(change.action == action);
    assert(change.actor > 0);
    const actor = try idValue(change.actor);
    const admin: query.Value = .{ .bool = change.admin };
    const result: StatementOf(action).Parameters = switch (comptime shapeOf(action)) {
        .create => .{ actor, admin, .{ .text = change.name.slice() }, .{ .text = change.description.slice() }, .{ .text = @tagName(change.kind) } },
        .edit => .{ actor, admin, try idValue(change.group), .{ .text = change.name.slice() }, .{ .text = change.description.slice() }, .{ .text = @tagName(change.kind) } },
        .group => .{ actor, admin, try idValue(change.group) },
        .own => .{ actor, try idValue(change.group) },
        .ask => .{ actor, try idValue(change.group), .{ .text = change.note.slice() } },
        .person => .{ actor, admin, try idValue(change.group), try idValue(change.subject) },
    };
    assert(result[0].?.int8 > 0);
    return result;
}

pub const JobError = ParameterError || query.Error || error{
    /// A row that no statement can answer: not three fields of bool, bool and int8, or a
    /// change counted where the group wasn't found or the actor wasn't allowed.
    ResultInvalid,
    /// The statement returned no row, though each returns one.
    RowMissing,
    /// The statement returned more than its one row.
    RowsTooMany,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

/// What a change came to.
pub const Outcome = enum(u8) {
    /// It changed what it was asked to.
    done,
    /// It was allowed and there was nothing to change: already a member, a request already
    /// approved, refused or cancelled, nobody to remove.
    unchanged,
    /// The actor may not do this to this group.
    refused,
    /// There is no such group.
    missing,
};

/// Why Postgres refused a change, by its SQLSTATE.
pub const Refusal = enum(u8) {
    /// Another group has the name, ignoring case.
    name_taken,
    /// The install holds `groups_max` groups.
    groups_full,
    /// The person holds `places_per_user_max` memberships and requests.
    places_full,
    /// The group, or the person who would join it or ask, left Postgres while the statement
    /// ran: a foreign key found it gone.
    gone,
    /// Anything else, such as a canceled statement.
    other,

    pub fn of(sqlstate: *const [5]u8) Refusal {
        const known = [_]struct { code: *const [5]u8, refusal: Refusal }{
            .{ .code = "23505", .refusal = .name_taken },
            .{ .code = groups_full_sqlstate, .refusal = .groups_full },
            .{ .code = places_full_sqlstate, .refusal = .places_full },
            .{ .code = "23503", .refusal = .gone },
        };
        for (known) |each| {
            if (std.mem.eql(u8, sqlstate, each.code)) return each.refusal;
        }
        assert(!std.mem.eql(u8, sqlstate, groups_full_sqlstate));
        assert(!std.mem.eql(u8, sqlstate, places_full_sqlstate));
        return .other;
    }
};

/// One Postgres job that runs one change. Like the leave job (src/users/leave.zig), it is
/// a driver `Exchange` whose context is this struct: it must stay where it is until the
/// driver hands back its end, since the texts it sends point into it.
pub const Job = struct {
    change: Change,
    query: query.Query = undefined,
    rows: u8 = 0,
    found: bool = false,
    allowed: bool = false,
    /// Changes made; for create, the new group's ID.
    changed: u64 = 0,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?JobError = null,

    pub fn init(change: *const Change) Job {
        assert(change.actor > 0);
        assert((change.action == .create) == (change.group == 0));
        return .{ .change = change.* };
    }

    /// The job to submit. `self` must stay put until the driver ends it.
    pub fn exchange(self: *Job) driver.Exchange {
        assert(!self.done and self.rows == 0);
        assert(self.failure == null);
        return .{ .context = self, .start = start, .receive = receive };
    }

    /// What the change came to, once the job ended well.
    pub fn outcome(self: *const Job) Outcome {
        assert(self.done and self.failure == null);
        assert(self.rows == 1);
        if (!self.found) return .missing;
        if (!self.allowed) return .refused;
        return if (self.changed == 0) .unchanged else .done;
    }

    /// The new group's ID, once a create ended done.
    pub fn created(self: *const Job) GroupId {
        assert(self.change.action == .create);
        assert(self.outcome() == .done);
        return self.changed;
    }

    /// Why Postgres refused the change, once the job failed with `QueryRefused`.
    pub fn refusal(self: *const Job) Refusal {
        assert(self.done);
        assert(self.failure.? == error.QueryRefused);
        return Refusal.of(&self.sqlstate.?);
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(!self.done and self.rows == 0);
        self.query = self.startQuery(writer) catch |err| return self.fail(err);
        assert(self.query.state == .awaiting_parse);
        assert(writer.written().len > 0);
    }

    /// Writes the action's statement; its texts point into `self.change`.
    fn startQuery(self: *Job, writer: *wire.Writer) JobError!query.Query {
        assert(!self.done and self.rows == 0);
        assert(self.change.actor > 0);
        switch (self.change.action) {
            inline else => |action| {
                const parameters = try parametersOf(action, &self.change);
                return query.startExtended(writer, StatementOf(action), &parameters);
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
            .done => |outcome_| {
                if (outcome_.sqlstate) |sqlstate| {
                    // The statement ended in the protocol: the connection stays usable.
                    self.done = true;
                    self.sqlstate = sqlstate;
                    self.failure = error.QueryRefused;
                    return .{ .done = outcome_.status };
                }
                // Every statement answers one row; none, though the statement ended well,
                // leaves the connection usable.
                self.done = true;
                if (self.rows == 0) self.failure = error.RowMissing;
                return .{ .done = outcome_.status };
            },
        }
    }

    /// The one row: found, allowed and changed, which must agree.
    fn takeRow(self: *Job, row: *query.Row) JobError!void {
        assert(!self.done);
        assert(self.rows <= 1);
        if (self.rows > 0) return error.RowsTooMany;
        const found = query.decodeBool((try row.field()) orelse return error.ResultInvalid) catch return error.ResultInvalid;
        const allowed = query.decodeBool((try row.field()) orelse return error.ResultInvalid) catch return error.ResultInvalid;
        const changed = query.decodeInt(i64, (try row.field()) orelse return error.ResultInvalid) catch return error.ResultInvalid;
        // At most one change, but create's ID; none where not found or not allowed; and
        // create always finds, and makes a group exactly when allowed.
        const most: i64 = if (self.change.action == .create) std.math.maxInt(i64) else 1;
        if (changed < 0 or changed > most) return error.ResultInvalid;
        if ((!found or !allowed) and changed != 0) return error.ResultInvalid;
        if (!found and allowed) return error.ResultInvalid;
        if (self.change.action == .create and (!found or allowed != (changed > 0))) return error.ResultInvalid;
        self.found = found;
        self.allowed = allowed;
        self.changed = @intCast(changed);
        self.rows = 1;
        assert(self.changed == 0 or self.allowed);
        assert(self.allowed or !self.found or self.changed == 0);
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
const audit = @import("audit.zig");

test "groups: migration 8 repeats the app's limits, and the stand-in's copies match" {
    try testing.expect(std.mem.startsWith(u8, schema_sql, "CREATE TABLE groups (\n"));
    try testing.expect(std.mem.find(u8, schema_sql, "octet_length(name) BETWEEN 1 AND 64\n") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "octet_length(description) <= 240\n") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "octet_length(note) <= 240\n") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "CREATE UNIQUE INDEX groups_name_key ON groups (lower(name));\n") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "IF (SELECT count(*) FROM groups) >= 2048 THEN\n") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "AND group_id <> NEW.group_id) >= 256 THEN\n") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "USING ERRCODE = 'UG001'") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "USING ERRCODE = 'UG002'") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "FOR EACH ROW EXECUTE FUNCTION group_places_check();\n") != null);
    try testing.expect(std.mem.endsWith(u8, schema_sql, "FOR EACH ROW WHEN (NEW.kind = 'hidden') EXECUTE FUNCTION groups_hidden_drop()"));
    try testing.expectEqual(name_size_max, stand_in.group_name_size_max);
    try testing.expectEqual(text_size_max, stand_in.group_text_size_max);
    try testing.expectEqual(groups_max, stand_in.groups_max);
    try testing.expectEqual(places_per_user_max, stand_in.group_places_per_user_max);
    try testing.expectEqualStrings(groups_full_sqlstate, stand_in.groups_full_sqlstate);
    try testing.expectEqualStrings(places_full_sqlstate, stand_in.group_places_full_sqlstate);
    for (std.enums.values(Action), std.enums.values(stand_in.GroupAction)) |ours, theirs| {
        try testing.expectEqualStrings(@tagName(ours), @tagName(theirs));
    }
}

/// The audit action each statement logs, or null for the two that log none.
fn loggedAction(action: Action) ?[]const u8 {
    return switch (action) {
        .ask, .cancel => null,
        .lead => "group.leader_give",
        .unlead => "group.leader_take",
        inline else => |each| "group." ++ @tagName(each),
    };
}

test "groups: every change but asking and cancelling writes its audit entry in its own statement" {
    inline for (comptime std.enums.values(Action)) |action| {
        const text = StatementOf(action).text;
        if (comptime loggedAction(action)) |code| {
            try testing.expect(audit.actionValid(code));
            try testing.expect(std.mem.find(u8, text, "INSERT INTO audit_log (") != null);
            try testing.expect(std.mem.find(u8, text, "'" ++ code ++ "'") != null);
        } else {
            try testing.expect(std.mem.find(u8, text, "audit_log") == null);
        }
        // A group that doesn't show to the actor is not found, and the statements that
        // let someone in lock the group's row, so an edit making it hidden waits for them.
        try testing.expectEqual(action != .create, std.mem.find(u8, text, "kind <> 'hidden' OR EXISTS (SELECT 1 FROM group_members v") != null);
        const enters = action == .join or action == .ask or action == .approve;
        try testing.expectEqual(enters, std.mem.find(u8, text, "v.user_id = $1)) FOR SHARE)") != null);
        // A leader's role is read, and locked, by the statement that acts on it.
        const decides = action == .approve or action == .refuse or action == .remove;
        try testing.expectEqual(decides, std.mem.find(u8, text, "AND l.leader FOR SHARE)") != null);
    }
}

test "groups: parameters carry the change's own texts, and an ID out of range is refused" {
    const name = try rules.parseName("Capital pilots");
    const description = try rules.parseText("Dreads and carriers");
    const create: Change = .initCreate(7, true, &name, &description, .request);
    const set = try parametersOf(.create, &create);
    try testing.expectEqual(@as(i64, 7), set[0].?.int8);
    try testing.expect(set[1].?.bool);
    try testing.expectEqualStrings("Capital pilots", set[2].?.text);
    try testing.expect(set[2].?.text.ptr == &create.name.bytes);
    try testing.expectEqualStrings("request", set[4].?.text);
    const decide: Change = .initPerson(.approve, 7, false, 3, 9);
    const decided = try parametersOf(.approve, &decide);
    try testing.expect(!decided[1].?.bool);
    try testing.expectEqual(@as(i64, 9), decided[3].?.int8);
    const huge: UserId = @as(u64, std.math.maxInt(i64)) + 1;
    try testing.expectError(error.IdInvalid, parametersOf(.approve, &.initPerson(.approve, 7, false, 3, huge)));
    try testing.expectError(error.IdInvalid, parametersOf(.join, &.initOwn(.join, huge, 3)));
}

const options: stand_in.Options = .{ .user = "app", .database = "coalition", .password = "pencil" };

/// Runs `job` against a logged-in stand-in holding `store` and `groups`.
fn runJob(store: *stand_in.Users, groups: *stand_in.Groups, job: *Job) error{ExchangeFailed}!void {
    var schema: u32 = 0;
    var server = stand_in.StandIn.init(options, &schema);
    server.state = .ready;
    server.users = store;
    server.groups = groups;
    var sent: [4096]u8 = undefined;
    var writer: wire.Writer = .init(&sent);
    const exchange = job.exchange();
    try exchange.start(exchange.context, &writer);
    var answer_bytes: [1024]u8 = undefined;
    var output: stand_in.Output = .{ .buffer = &answer_bytes };
    const taken = server.feed(writer.written(), &output) catch unreachable;
    assert(taken == writer.written().len);
    var position: u32 = 0;
    while (position < output.length) {
        const frame = wire.decodeFrame(answer_bytes[position..output.length]) catch unreachable;
        position += @intCast(frame.consumed);
        const step = try exchange.receive(exchange.context, frame, &writer);
        if (step == .done) return assert(position == output.length);
    }
    unreachable; // The stand-in answers every statement to its ReadyForQuery.
}

/// A world of `stand_in` stores for the job tests.
const World = struct {
    store: stand_in.Users = .{},
    groups: stand_in.Groups = .{},

    fn user(world: *World, main: i64) UserId {
        return @intCast(world.store.newUser(main).?);
    }

    /// Runs `change` as `job`, which ends done: well, or refused by Postgres.
    fn run(world: *World, change: *const Change, job: *Job) !void {
        // Every change has someone acting.
        assert(change.actor > 0);
        job.* = .init(change);
        runJob(&world.store, &world.groups, job) catch |err| {
            std.debug.print("groups job failed: {t}, {?}\n", .{ err, job.failure });
            return err;
        };
        try testing.expect(job.done);
    }

    fn outcome(world: *World, change: *const Change) !Outcome {
        var job: Job = undefined;
        try world.run(change, &job);
        try testing.expectEqual(@as(?JobError, null), job.failure);
        return job.outcome();
    }

    fn create(world: *World, admin: UserId, name: []const u8, kind: rules.Kind) !GroupId {
        var job: Job = undefined;
        try world.run(&.initCreate(admin, true, &(try rules.parseName(name)), &.{}, kind), &job);
        try testing.expectEqual(@as(?JobError, null), job.failure);
        return job.created();
    }
};

test "groups job: open and request groups, approval by a leader or the permission, and leaving" {
    var world: World = .{};
    const admin = world.user(90000001);
    const pilot = world.user(90000002);
    const other = world.user(90000003);
    const miners = try world.create(admin, "Miners", .open);
    const logi = try world.create(admin, "Logistics", .request);
    try testing.expectEqual(Outcome.done, try world.outcome(&.initOwn(.join, pilot, miners)));
    try testing.expectEqual(Outcome.unchanged, try world.outcome(&.initOwn(.join, pilot, miners)));
    try testing.expectEqual(Outcome.refused, try world.outcome(&.initOwn(.join, pilot, logi)));
    try testing.expectEqual(Outcome.done, try world.outcome(&.initAsk(pilot, logi, &(try rules.parseText("Logi V")))));
    try testing.expectEqualStrings("Logi V", world.groups.requestRow(@intCast(logi), @intCast(pilot)).?.noteSlice());
    try testing.expectEqual(Outcome.unchanged, try world.outcome(&.initAsk(pilot, logi, &.{})));
    try testing.expectEqual(Outcome.done, try world.outcome(&.initAsk(other, logi, &.{})));
    // The permission approves, and makes a leader; a member who isn't one decides nothing.
    try testing.expectEqual(Outcome.done, try world.outcome(&.initPerson(.approve, admin, true, logi, pilot)));
    try testing.expect(world.groups.requestRow(@intCast(logi), @intCast(pilot)) == null);
    try testing.expectEqual(Outcome.refused, try world.outcome(&.initPerson(.approve, pilot, false, logi, other)));
    try testing.expectEqual(Outcome.done, try world.outcome(&.initPerson(.lead, admin, true, logi, pilot)));
    // A request cancelled before the leader approves it: approving changes nothing, and says so.
    try testing.expectEqual(Outcome.done, try world.outcome(&.initOwn(.cancel, other, logi)));
    try testing.expectEqual(Outcome.unchanged, try world.outcome(&.initPerson(.approve, pilot, false, logi, other)));
    try testing.expect(world.groups.memberRow(@intCast(logi), @intCast(other)) == null);
    try testing.expectEqual(Outcome.done, try world.outcome(&.initAsk(other, logi, &.{})));
    try testing.expectEqual(Outcome.done, try world.outcome(&.initPerson(.approve, pilot, false, logi, other)));
    // A leader removes a member but not another leader, and a member removes nobody.
    try testing.expectEqual(Outcome.refused, try world.outcome(&.initPerson(.remove, other, false, logi, pilot)));
    try testing.expectEqual(Outcome.done, try world.outcome(&.initPerson(.lead, admin, true, logi, other)));
    try testing.expectEqual(Outcome.refused, try world.outcome(&.initPerson(.remove, pilot, false, logi, other)));
    try testing.expectEqual(Outcome.done, try world.outcome(&.initPerson(.unlead, admin, true, logi, other)));
    try testing.expectEqual(Outcome.done, try world.outcome(&.initPerson(.remove, pilot, false, logi, other)));
    // A leader who leaves is no longer one.
    try testing.expectEqual(Outcome.done, try world.outcome(&.initOwn(.leave, pilot, logi)));
    try testing.expect(world.groups.memberRow(@intCast(logi), @intCast(pilot)) == null);
    try testing.expectEqual(Outcome.done, try world.outcome(&.initAsk(other, logi, &.{})));
    try testing.expectEqual(Outcome.refused, try world.outcome(&.initPerson(.approve, pilot, false, logi, other)));
    try testing.expectEqual(Outcome.missing, try world.outcome(&.initOwn(.join, pilot, logi + 10)));
    try testing.expectEqual(Outcome.refused, try world.outcome(&.initDelete(pilot, false, miners)));
    try testing.expectEqual(Outcome.done, try world.outcome(&.initDelete(admin, true, miners)));
    try testing.expect(world.groups.memberRow(@intCast(miners), @intCast(pilot)) == null);
    try testing.expectEqual(Outcome.missing, try world.outcome(&.initDelete(admin, true, miners)));
}

test "groups job: a leader whose role was taken is refused, and a hidden group drops its requests" {
    var world: World = .{};
    const admin = world.user(90000001);
    const leader = world.user(90000002);
    const asker = world.user(90000003);
    const fleet = try world.create(admin, "Fleet", .request);
    try testing.expectEqual(Outcome.done, try world.outcome(&.initPerson(.add, admin, true, fleet, leader)));
    try testing.expectEqual(Outcome.done, try world.outcome(&.initPerson(.lead, admin, true, fleet, leader)));
    try testing.expectEqual(Outcome.unchanged, try world.outcome(&.initPerson(.lead, admin, true, fleet, leader)));
    try testing.expectEqual(Outcome.refused, try world.outcome(&.initPerson(.lead, leader, false, fleet, asker)));
    try testing.expectEqual(Outcome.done, try world.outcome(&.initAsk(asker, fleet, &.{})));
    try testing.expectEqual(Outcome.done, try world.outcome(&.initPerson(.unlead, admin, true, fleet, leader)));
    try testing.expectEqual(Outcome.refused, try world.outcome(&.initPerson(.refuse, leader, false, fleet, asker)));
    try testing.expect(world.groups.requestRow(@intCast(fleet), @intCast(asker)) != null);
    const audits = world.store.audits;
    const name = try rules.parseName("Fleet");
    try testing.expectEqual(Outcome.done, try world.outcome(&.initEdit(admin, true, fleet, &name, &(try rules.parseText("Quiet")), .hidden)));
    try testing.expectEqual(audits + 1, world.store.audits);
    try testing.expectEqualStrings("group.edit", world.store.audit_action[0..world.store.audit_action_len]);
    try testing.expect(world.groups.requestRow(@intCast(fleet), @intCast(asker)) == null);
    try testing.expectEqualStrings("Quiet", world.groups.groupRow(@intCast(fleet)).?.descriptionSlice());
    // A hidden group is not found by anyone outside it but by the permission: nobody asks
    // to join or is approved into it, and the permission adds.
    try testing.expectEqual(Outcome.missing, try world.outcome(&.initAsk(asker, fleet, &.{})));
    try testing.expectEqual(Outcome.missing, try world.outcome(&.initOwn(.join, asker, fleet)));
    try testing.expectEqual(Outcome.missing, try world.outcome(&.initOwn(.cancel, asker, fleet)));
    try testing.expectEqual(Outcome.unchanged, try world.outcome(&.initOwn(.cancel, leader, fleet)));
    try testing.expectEqual(Outcome.missing, try world.outcome(&.initPerson(.approve, asker, false, fleet, asker)));
    try testing.expectEqual(Outcome.refused, try world.outcome(&.initPerson(.approve, admin, true, fleet, asker)));
    try testing.expectEqual(Outcome.done, try world.outcome(&.initPerson(.add, admin, true, fleet, asker)));
    // Asking and cancelling write no audit entry; the rest write one each.
    const open = try world.create(admin, "Open", .request);
    const before = world.store.audits;
    try testing.expectEqual(Outcome.done, try world.outcome(&.initAsk(leader, open, &.{})));
    try testing.expectEqual(Outcome.done, try world.outcome(&.initOwn(.cancel, leader, open)));
    try testing.expectEqual(Outcome.unchanged, try world.outcome(&.initOwn(.cancel, leader, open)));
    try testing.expectEqual(before, world.store.audits);
}

test "groups job: joining an open group clears the person's own request" {
    var world: World = .{};
    const admin = world.user(90000001);
    const pilot = world.user(90000002);
    const group = try world.create(admin, "Industry", .request);
    try testing.expectEqual(Outcome.done, try world.outcome(&.initAsk(pilot, group, &.{})));
    const name = try rules.parseName("Industry");
    try testing.expectEqual(Outcome.done, try world.outcome(&.initEdit(admin, true, group, &name, &.{}, .open)));
    try testing.expect(world.groups.requestRow(@intCast(group), @intCast(pilot)) != null);
    try testing.expectEqual(Outcome.done, try world.outcome(&.initOwn(.join, pilot, group)));
    try testing.expect(world.groups.requestRow(@intCast(group), @intCast(pilot)) == null);
    try testing.expect(world.groups.memberRow(@intCast(group), @intCast(pilot)) != null);
    try testing.expectEqual(@as(u32, 1), world.groups.counts()[1]);
}

test "groups: migration 14 keeps a person out of asking for a group they are in" {
    const function = "CREATE OR REPLACE FUNCTION group_places_check() RETURNS trigger LANGUAGE plpgsql AS $check$\n";
    try testing.expect(std.mem.startsWith(u8, exclusive_sql, function));
    // Under the person's lock, before the count: a member's request isn't inserted, and a
    // new membership deletes the request for the same group.
    const lock = std.mem.find(u8, exclusive_sql, "FOR NO KEY UPDATE;\n").?;
    const skip = std.mem.find(u8, exclusive_sql, "IF TG_TABLE_NAME = 'group_requests' THEN\n        IF EXISTS (SELECT 1 FROM group_members " ++
        "WHERE group_id = NEW.group_id AND user_id = NEW.user_id) THEN\n            RETURN NULL;\n        END IF;\n    ELSE\n").?;
    const drop = std.mem.find(u8, exclusive_sql, "DELETE FROM group_requests WHERE group_id = NEW.group_id AND user_id = NEW.user_id;\n").?;
    const count = std.mem.find(u8, exclusive_sql, "AND group_id <> NEW.group_id) >= 256 THEN\n").?;
    try testing.expect(lock < skip and skip < drop and drop < count);
    try testing.expect(std.mem.find(u8, exclusive_sql, "USING ERRCODE = 'UG003'") != null);
    try testing.expect(std.mem.find(u8, exclusive_sql, "USING ERRCODE = 'UG002'") != null);
    try testing.expect(std.mem.endsWith(u8, exclusive_sql, "DELETE FROM group_requests r USING group_members m " ++
        "WHERE r.group_id = m.group_id AND r.user_id = m.user_id"));
    // Migration 8's function is replaced whole, its triggers kept.
    try testing.expect(std.mem.find(u8, exclusive_sql, "CREATE TRIGGER") == null);
    // A statement that inserts a member never deletes the request the trigger deletes,
    // which Postgres would refuse; approve's own delete comes first, so the trigger finds
    // nothing left to delete.
    try testing.expect(std.mem.find(u8, StatementOf(.join).text, "group_requests") == null);
    try testing.expect(std.mem.find(u8, StatementOf(.add).text, "group_requests") == null);
    const approve = StatementOf(.approve).text;
    try testing.expect(std.mem.find(u8, approve, "taken AS (DELETE FROM group_requests").? <
        std.mem.find(u8, approve, "joined AS (INSERT INTO group_members").?);
    try testing.expect(std.mem.find(u8, approve, "FROM taken t WHERE") != null);
}

test "groups job: an add or an approval takes the request's place, and a full one keeps it" {
    var world: World = .{};
    const admin = world.user(90000001);
    const pilot = world.user(90000002);
    const other = world.user(90000003);
    const group = try world.create(admin, "Haulers", .request);
    try testing.expectEqual(Outcome.done, try world.outcome(&.initAsk(pilot, group, &.{})));
    try testing.expectEqual(Outcome.done, try world.outcome(&.initPerson(.add, admin, true, group, pilot)));
    try testing.expect(world.groups.requestRow(@intCast(group), @intCast(pilot)) == null);
    try testing.expect(world.groups.memberRow(@intCast(group), @intCast(pilot)) != null);
    // Asking while a member changes nothing.
    try testing.expectEqual(Outcome.refused, try world.outcome(&.initAsk(pilot, group, &.{})));
    try testing.expectEqual([3]u32{ 1, 1, 0 }, world.groups.counts());
    // At the cap, an approval is refused whole: the request stays.
    const spare = try world.create(admin, "Spare", .request);
    try testing.expectEqual(Outcome.done, try world.outcome(&.initAsk(other, group, &.{})));
    try testing.expectEqual(Outcome.done, try world.outcome(&.initAsk(other, spare, &.{})));
    world.groups.places_per_user = 1;
    try testing.expectEqual(Refusal.places_full, try refusedWith(&world, &.initPerson(.approve, admin, true, group, other)));
    try testing.expect(world.groups.requestRow(@intCast(group), @intCast(other)) != null);
    world.groups.places_per_user = places_per_user_max;
    try testing.expectEqual(Outcome.done, try world.outcome(&.initPerson(.approve, admin, true, group, other)));
    try testing.expect(world.groups.requestRow(@intCast(group), @intCast(other)) == null);
    try testing.expectEqual([3]u32{ 2, 2, 1 }, world.groups.counts());
}

test "groups stand-in: a member's request isn't inserted, as the places trigger skips it" {
    var world: World = .{};
    const admin = world.user(90000001);
    const pilot = world.user(90000002);
    const group = try world.create(admin, "Scouts", .request);
    try testing.expectEqual(Outcome.done, try world.outcome(&.initPerson(.add, admin, true, group, pilot)));
    // Past the statement's own check, as an ask that raced the add reaches the trigger.
    const skipped = world.groups.ask(&world.store, @intCast(group), @intCast(pilot), "");
    try testing.expect(skipped == .skipped);
    try testing.expect(world.groups.requestRow(@intCast(group), @intCast(pilot)) == null);
    // A skipped insert isn't refused, even at the cap.
    world.groups.places_per_user = 0;
    try testing.expect(world.groups.ask(&world.store, @intCast(group), @intCast(pilot), "") == .skipped);
    try testing.expect(world.groups.ask(&world.store, @intCast(group), @intCast(admin), "") == .refused);
    try testing.expectEqual([3]u32{ 1, 1, 0 }, world.groups.counts());
}

/// Runs `change` and returns the refusal Postgres answered, checking nothing changed.
fn refusedWith(world: *World, change: *const Change) !Refusal {
    const counts = world.groups.counts();
    const audits = world.store.audits;
    var job: Job = undefined;
    try world.run(change, &job);
    try testing.expectEqual(@as(?JobError, error.QueryRefused), job.failure);
    try testing.expectEqual(counts, world.groups.counts());
    try testing.expectEqual(audits, world.store.audits);
    return job.refusal();
}

test "groups job: a name taken in any case, the caps, and a missing person are refused whole" {
    var world: World = .{};
    const admin = world.user(90000001);
    const pilot = world.user(90000002);
    const first = try world.create(admin, "Alpha", .open);
    const taken = try rules.parseName("ALPHA");
    try testing.expectEqual(Refusal.name_taken, try refusedWith(&world, &.initCreate(admin, true, &taken, &.{}, .open)));
    const second = try world.create(admin, "Beta", .request);
    try testing.expectEqual(Refusal.name_taken, try refusedWith(&world, &.initEdit(admin, true, second, &taken, &.{}, .open)));
    // Keeping its own name, in another case, is no clash.
    try testing.expectEqual(Outcome.done, try world.outcome(&.initEdit(admin, true, first, &taken, &.{}, .open)));
    world.groups.groups_cap = 2;
    try testing.expectEqual(Refusal.groups_full, try refusedWith(&world, &.initCreate(admin, true, &(try rules.parseName("Gamma")), &.{}, .open)));
    // Places count memberships and requests, but not the request an approval turns into one.
    world.groups.places_per_user = 1;
    try testing.expectEqual(Outcome.done, try world.outcome(&.initAsk(pilot, second, &.{})));
    try testing.expectEqual(Refusal.places_full, try refusedWith(&world, &.initOwn(.join, pilot, first)));
    try testing.expectEqual(Outcome.done, try world.outcome(&.initPerson(.approve, admin, true, second, pilot)));
    try testing.expectEqual(Refusal.places_full, try refusedWith(&world, &.initPerson(.add, admin, true, first, pilot)));
    try testing.expectEqual(Refusal.gone, try refusedWith(&world, &.initPerson(.add, admin, true, first, pilot + 10)));
    world.groups.refuse_change = true;
    var canceled: Job = undefined;
    try world.run(&.initOwn(.leave, pilot, second), &canceled);
    try testing.expectEqual(@as(?JobError, error.QueryRefused), canceled.failure);
    try testing.expectEqual(Refusal.other, canceled.refusal());
    try testing.expectEqualStrings("57014", &canceled.sqlstate.?);
    try testing.expect(world.groups.memberRow(@intCast(second), @intCast(pilot)) != null);
}

/// A DataRow's body with fields `found`, `allowed` and `changed`, as `query.Row` reads it.
fn resultRow(buffer: *[32]u8, found: bool, allowed: bool, changed: i64) query.Row {
    std.mem.writeInt(i16, buffer[0..2], 3, .big);
    std.mem.writeInt(i32, buffer[2..6], 1, .big);
    buffer[6] = @intFromBool(found);
    std.mem.writeInt(i32, buffer[7..11], 1, .big);
    buffer[11] = @intFromBool(allowed);
    std.mem.writeInt(i32, buffer[12..16], 8, .big);
    std.mem.writeInt(i64, buffer[16..24], changed, .big);
    return .{ .reader = .{ .body = buffer[0..24], .position = 2 }, .columns = 3 };
}

test "groups job: a row no statement answers, or a second one, fails the job" {
    var bytes: [32]u8 = undefined;
    const Case = struct { action: Action, found: bool, allowed: bool, changed: i64 };
    const bad = [_]Case{
        .{ .action = .join, .found = true, .allowed = true, .changed = 2 },
        .{ .action = .join, .found = true, .allowed = true, .changed = -1 },
        .{ .action = .join, .found = true, .allowed = false, .changed = 1 },
        .{ .action = .join, .found = false, .allowed = false, .changed = 1 },
        .{ .action = .join, .found = false, .allowed = true, .changed = 0 },
        .{ .action = .create, .found = false, .allowed = false, .changed = 0 },
        .{ .action = .create, .found = true, .allowed = true, .changed = 0 },
        .{ .action = .create, .found = true, .allowed = false, .changed = 5 },
    };
    for (bad) |case| {
        const change: Change = if (case.action == .create)
            .initCreate(1, true, &(try rules.parseName("A")), &.{}, .open)
        else
            .initOwn(.join, 1, 2);
        var job: Job = .init(&change);
        var row = resultRow(&bytes, case.found, case.allowed, case.changed);
        try testing.expectError(error.ResultInvalid, job.takeRow(&row));
    }
    var job: Job = .init(&.initCreate(1, true, &(try rules.parseName("A")), &.{}, .open));
    var made = resultRow(&bytes, true, true, 41);
    try job.takeRow(&made);
    try testing.expectEqual(@as(u64, 41), job.changed);
    var second = resultRow(&bytes, true, true, 42);
    try testing.expectError(error.RowsTooMany, job.takeRow(&second));
}

/// The model the random test checks the statements against: each group's kind and how
/// each person stands to it, changed as the roadmap says, with `rules.allows` deciding.
const Model = struct {
    const people = 4;
    const ids_max = 512;
    const names = [_][]const u8{ "Alpha", "alpha", "Beta", "Gamma", "Delta" };

    kinds: [ids_max]?rules.Kind = @splat(null),
    name_of: [ids_max]u8 = @splat(0),
    standing: [ids_max][people]rules.Standing = @splat(@splat(.outsider)),
    next: u32 = 1,
    audits: u32 = 0,

    fn nameUsed(model: *const Model, name: u8) bool {
        for (model.kinds[1..model.next], model.name_of[1..model.next]) |kind, used| {
            if (kind != null and std.ascii.eqlIgnoreCase(names[used], names[name])) return true;
        }
        return false;
    }

    fn act(action: Action) rules.Act {
        return switch (action) {
            .create, .edit, .delete, .add, .lead, .unlead => .manage,
            .join => .join,
            .ask => .ask,
            .cancel, .leave => .withdraw,
            .approve, .refuse => .decide,
            .remove => .remove,
        };
    }

    /// The standing `action` leaves `before` in, when it changes anything.
    fn after(action: Action, before: rules.Standing) ?rules.Standing {
        const in_group = before == .member or before == .leader;
        return switch (action) {
            .join, .add => if (in_group) null else .member,
            .ask => if (before == .outsider) .asking else null,
            .cancel, .refuse => if (before == .asking) .outsider else null,
            .approve => if (before == .asking) .member else null,
            .leave, .remove => if (in_group) .outsider else null,
            .lead => if (before == .member) .leader else null,
            .unlead => if (before == .leader) .member else null,
            .create, .edit, .delete => unreachable,
        };
    }

    /// What `change` should come to, applied to the model; null for a refusal by Postgres
    /// (a create with a name in use).
    fn apply(model: *Model, change: *const Change, name: u8) ?Outcome {
        assert(change.actor >= 1 and change.actor <= people);
        assert(model.next < ids_max);
        const actor: usize = @intCast(change.actor - 1);
        if (change.action == .create) {
            if (!change.admin) return .refused;
            if (model.nameUsed(name)) return null;
            model.kinds[model.next] = change.kind;
            model.name_of[model.next] = name;
            model.next += 1;
            model.audits += 1;
            return .done;
        }
        const id: usize = @intCast(change.group);
        const kind = model.kinds[id] orelse return .missing;
        const subject: usize = if (change.subject == 0) actor else @intCast(change.subject - 1);
        const viewer: rules.Viewer = .{ .standing = model.standing[id][actor], .admin = change.admin };
        // A group that doesn't show to the actor is answered as not found.
        if (!rules.allows(.see, kind, viewer, null)) return .missing;
        const target: ?rules.Standing = if (change.action == .remove) model.standing[id][subject] else null;
        if (!rules.allows(act(change.action), kind, viewer, target)) return .refused;
        switch (change.action) {
            .edit => {
                model.kinds[id] = change.kind;
                if (change.kind == .hidden) for (&model.standing[id]) |*each| {
                    if (each.* == .asking) each.* = .outsider;
                };
            },
            .delete => model.kinds[id] = null,
            else => {
                const next = after(change.action, model.standing[id][subject]) orelse return .unchanged;
                // Joining or being added clears a request, though it changes nothing else.
                model.standing[id][subject] = next;
                if (change.action == .ask or change.action == .cancel) return .done;
            },
        }
        model.audits += 1;
        return .done;
    }
};

/// A random change among `model`'s people and groups, into `change`; returns the name a
/// create would take.
fn randomChange(random: std.Random, model: *const Model, change: *Change) u8 {
    const action = random.enumValue(Action);
    const actor: UserId = random.intRangeAtMost(u64, 1, Model.people);
    const admin = random.boolean();
    const group: GroupId = random.intRangeAtMost(u64, 1, model.next);
    const subject: UserId = random.intRangeAtMost(u64, 1, Model.people);
    const kind = random.enumValue(rules.Kind);
    const name = random.uintLessThan(u8, Model.names.len);
    change.* = switch (shapeOf(action)) {
        .create => .initCreate(actor, admin, &(rules.parseName(Model.names[name]) catch unreachable), &.{}, kind),
        .edit => .initEdit(actor, admin, group, &(rules.parseName(Model.names[model.name_of[group]]) catch unreachable), &.{}, kind),
        .group => .initDelete(actor, admin, group),
        .own => .initOwn(action, actor, group),
        .ask => .initAsk(actor, group, &.{}),
        .person => .initPerson(action, actor, admin, group, subject),
    };
    return name;
}

/// Whether the stand-in's rows say what the model says, group by group and person by person.
fn expectSame(world: *World, model: *const Model) !void {
    var members: u32 = 0;
    var requests: u32 = 0;
    for (1..model.next) |id| {
        const row = world.groups.groupRow(@intCast(id));
        try testing.expectEqual(model.kinds[id] != null, row != null);
        const kind = model.kinds[id] orelse continue;
        try testing.expectEqualStrings(@tagName(kind), @tagName(row.?.kind));
        for (model.standing[id], 1..) |standing, person| {
            const member = world.groups.memberRow(@intCast(id), @intCast(person));
            const request = world.groups.requestRow(@intCast(id), @intCast(person));
            // In the group or asking for it, never both (migration 14).
            try testing.expect(member == null or request == null);
            const seen: rules.Standing = if (member) |held| (if (held.leader) .leader else .member) else if (request != null) .asking else .outsider;
            try testing.expectEqual(standing, seen);
            members += @intFromBool(member != null);
            requests += @intFromBool(request != null);
        }
    }
    // No row the model doesn't hold: a deleted group's members and requests went with it.
    try testing.expectEqual(members, world.groups.counts()[1]);
    try testing.expectEqual(requests, world.groups.counts()[2]);
    try testing.expectEqual(model.audits, world.store.audits);
}

test "groups job: random changes come to what the rules and the model say" {
    var world: World = .{};
    for (0..Model.people) |person| _ = world.user(@intCast(90000001 + person));
    var model: Model = .{};
    var prng = std.Random.DefaultPrng.init(0x6e0b5);
    const random = prng.random();
    var outcomes: [4]u32 = @splat(0);
    var refusals: u32 = 0;
    for (0..2_000) |_| {
        if (model.next >= Model.ids_max - 1) break;
        var change: Change = undefined;
        const name = randomChange(random, &model, &change);
        const wanted = model.apply(&change, name);
        var job: Job = undefined;
        try world.run(&change, &job);
        if (wanted) |outcome| {
            try testing.expectEqual(@as(?JobError, null), job.failure);
            try testing.expectEqual(outcome, job.outcome());
            outcomes[@backingInt(outcome)] += 1;
        } else {
            try testing.expectEqual(@as(?JobError, error.QueryRefused), job.failure);
            try testing.expectEqual(Refusal.name_taken, job.refusal());
            refusals += 1;
        }
        try expectSame(&world, &model);
    }
    // Every outcome came up, and so did a name taken.
    for (outcomes) |count| try testing.expect(count > 20);
    try testing.expect(refusals > 0);
}
