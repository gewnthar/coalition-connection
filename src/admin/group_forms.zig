//! The groups admin pages' forms and queries (roadmap core 57): what each form and page
//! address takes, the change a form asks for, where the browser goes once it is made, and
//! what to say when nothing changed.
//!
//! Job:
//!   Read a form's body into a `Form`: create a group; edit or delete one (delete only with
//!   its confirm box ticked); add a person to a group, named by any of their characters'
//!   exact names; remove a member, or give or take leadership; approve or refuse a request.
//!   Read a page's query into a `View`: the page of a list, and the group of a group's
//!   page. Turn a form into the change src/storage/groups.zig makes, and the change's
//!   outcome into either the page the browser goes back to or a `Notice` that says why
//!   nothing changed.
//!
//!   The caller checks the Origin, the session and the permission before it looks at what
//!   this file read, so a form from someone who may not post it is refused for that, never
//!   for its fields.
//!
//! Inputs:
//!   Form bodies (application/x-www-form-urlencoded) and query strings, untrusted: every
//!   check is a named error, never an assertion.
//!
//! Outputs:
//!   A `Form` or a `View`; a `Change`; a `Location` or a `Notice`.
//!
//! Limits: the group texts' (src/access/groups.zig) and the lists' pages (group_reads.zig).

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("../users/root.zig");
const rules = @import("../access/groups.zig");
const storage = @import("../storage/groups.zig");
const form = @import("../live/form.zig");
const reads = @import("group_reads.zig");
const user_reads = @import("user_reads.zig");

/// The forms, one per address (admin/root.zig names them): the groups forms, and the
/// check-in form of who hasn't been seen, which checkin.zig reads.
pub const FormKind = enum(u8) { create, edit, delete, member, decide, checkin };

/// The pages, one per address: the groups pages and the users pages (user_reads.zig).
pub const ViewKind = enum(u8) { groups, group, requests, users, user };

/// A group's own fields, as the create and edit forms give them.
pub const Details = struct {
    name: rules.Name,
    description: rules.Text,
    kind: rules.Kind,
};

/// What a member form does to the person it names.
pub const MemberAction = enum(u8) { remove, lead, unlead };

/// What a request form decides.
pub const Decision = enum(u8) { approve, refuse };

pub const Form = union(enum) {
    create: Details,
    edit: struct { group: u64, details: Details },
    delete: struct { group: u64 },
    /// Add the person whose character has exactly this name.
    add: struct { group: u64, name: reads.PersonName },
    member: struct { action: MemberAction, group: u64, user: u64 },
    decide: struct { decision: Decision, group: u64, user: u64 },
};

pub const FormError = rules.TextError || error{
    /// A field missing, named twice, or with an escape that doesn't decode.
    FieldInvalid,
    /// A group or user ID that isn't plain decimal above zero within int8.
    IdInvalid,
    /// A kind, an action or a decision that isn't one of its values.
    ChoiceInvalid,
    /// A delete whose confirm box isn't ticked.
    NotConfirmed,
    /// A character's name EVE wouldn't allow.
    PersonNameInvalid,
};

/// The form `kind` that `body` holds.
pub fn parseForm(kind: FormKind, body: []const u8) FormError!Form {
    assert(body.len <= constants.http_request_size_max);
    const result: Form = switch (kind) {
        .create => .{ .create = try parseDetails(body) },
        .edit => .{ .edit = .{ .group = try idField(body, "group"), .details = try parseDetails(body) } },
        .delete => delete: {
            const group = try idField(body, "group");
            const confirm = (form.value(body, "confirm") catch return error.FieldInvalid) orelse return error.NotConfirmed;
            if (!std.mem.eql(u8, confirm, "yes")) return error.NotConfirmed;
            break :delete .{ .delete = .{ .group = group } };
        },
        .member => try parseMember(body),
        .decide => .{ .decide = .{
            .decision = try choiceField(Decision, body, "decision"),
            .group = try idField(body, "group"),
            .user = try idField(body, "user"),
        } },
        // Not a groups form: checkin.zig reads it, and nothing here can.
        .checkin => return error.FieldInvalid,
    };
    // A form names its group, but a create, which makes one.
    switch (result) {
        .create => |details| assert(details.name.len > 0),
        inline else => |fields| assert(fields.group > 0),
    }
    return result;
}

/// A member form: "add" with the character's name, or remove, lead or unlead with the
/// person's user ID.
fn parseMember(body: []const u8) FormError!Form {
    assert(body.len <= constants.http_request_size_max);
    const group = try idField(body, "group");
    const action = (form.value(body, "action") catch return error.FieldInvalid) orelse return error.FieldInvalid;
    if (std.mem.eql(u8, action, "add")) {
        var buffer: [users.name_size_max * 2]u8 = undefined;
        const decoded = try textField(body, "name", &buffer);
        const name = std.mem.trim(u8, decoded, " ");
        _ = users.decodeName(name) catch return error.PersonNameInvalid;
        var person: reads.PersonName = .{ .len = @intCast(name.len) };
        @memcpy(person.bytes[0..name.len], name);
        assert(person.len > 0);
        return .{ .add = .{ .group = group, .name = person } };
    }
    const chosen = std.meta.stringToEnum(MemberAction, action) orelse return error.ChoiceInvalid;
    const result: Form = .{ .member = .{ .action = chosen, .group = group, .user = try idField(body, "user") } };
    assert(result.member.group > 0);
    return result;
}

fn parseDetails(body: []const u8) FormError!Details {
    assert(body.len <= constants.http_request_size_max);
    var name_buffer: [rules.name_size_max * 2]u8 = undefined;
    var text_buffer: [rules.text_size_max * 2]u8 = undefined;
    const details: Details = .{
        .name = try rules.parseName(try textField(body, "name", &name_buffer)),
        .description = try rules.parseText(try textField(body, "description", &text_buffer)),
        .kind = try choiceField(rules.Kind, body, "kind"),
    };
    assert(details.name.len > 0);
    return details;
}

/// Field `name` decoded into `buffer`; a value too long for it is the form's fault.
pub fn textField(body: []const u8, comptime name: []const u8, buffer: []u8) FormError![]const u8 {
    assert(buffer.len > 0);
    const encoded = (form.value(body, name) catch return error.FieldInvalid) orelse return error.FieldInvalid;
    const decoded = form.decode(encoded, buffer) catch |err| switch (err) {
        error.ValueTooLong => return error.TextTooLong,
        error.EscapeInvalid => return error.FieldInvalid,
    };
    assert(decoded.len <= buffer.len);
    return decoded;
}

pub fn choiceField(comptime T: type, body: []const u8, comptime name: []const u8) FormError!T {
    const value = (form.value(body, name) catch return error.FieldInvalid) orelse return error.FieldInvalid;
    const chosen = std.meta.stringToEnum(T, value) orelse return error.ChoiceInvalid;
    assert(std.mem.eql(u8, @tagName(chosen), value));
    return chosen;
}

pub fn idField(body: []const u8, comptime name: []const u8) FormError!u64 {
    const value = (form.value(body, name) catch return error.FieldInvalid) orelse return error.FieldInvalid;
    return idOf(value);
}

/// Plain decimal above zero within int8, as Postgres keeps IDs.
pub fn idOf(text: []const u8) error{IdInvalid}!u64 {
    if (text.len == 0 or text.len > 19 or text[0] == '0') return error.IdInvalid;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return error.IdInvalid;
    const id = std.fmt.parseUnsigned(u64, text, 10) catch return error.IdInvalid;
    if (id > std.math.maxInt(i64)) return error.IdInvalid;
    assert(id > 0);
    assert(std.math.log10_int(id) + 1 == text.len);
    return id;
}

/// What a page's query asks: the page of its list, 0 the oldest; the group of a group's
/// page and the person of a person's page (0 for the others); and the people list's
/// search.
pub const View = struct {
    group: u64 = 0,
    page: u32 = 0,
    /// The person of a person's page, or the one the people list's page starts after
    /// (or ends before); 0 for the others and the list's first page.
    user: u64 = 0,
    search: user_reads.Search = .{},
    /// The people list's cursor's main and side, beside its person in `user`.
    cursor_main: user_reads.MainName = .{},
    cursor_before: bool = false,

    /// Where the people list's page starts.
    pub fn cursor(view: *const View) user_reads.Cursor {
        const result: user_reads.Cursor = .{ .id = view.user, .main = view.cursor_main, .before = view.cursor_before };
        assert(result.id <= std.math.maxInt(i64));
        assert(view.page == 0 and view.group == 0);
        return result;
    }
};

pub const ViewError = error{
    /// A page or group that isn't plain decimal, a page past the list's last, or a group's
    /// page with no group.
    QueryInvalid,
};

/// The view page `kind`'s query asks for. Other fields are ignored.
pub fn parseView(kind: ViewKind, query: []const u8) ViewError!View {
    assert(query.len <= constants.http_request_size_max);
    var view: View = .{};
    switch (kind) {
        .users => {
            const asked = try user_reads.parseUsersQuery(query);
            view.user = asked.cursor.id;
            view.cursor_main = asked.cursor.main;
            view.cursor_before = asked.cursor.before;
            view.search = asked.search;
            return view;
        },
        .user => {
            view.user = try user_reads.parseUserQuery(query);
            return view;
        },
        .groups, .group, .requests => {},
    }
    const page_max: u32 = switch (kind) {
        .groups => reads.groups_page_max,
        .group => reads.members_page_max,
        .requests => reads.requests_page_max,
        .users, .user => unreachable, // Answered above.
    };
    if (form.value(query, "page") catch return error.QueryInvalid) |text| {
        view.page = pageOf(text) catch return error.QueryInvalid;
        if (view.page > page_max) return error.QueryInvalid;
    }
    if (kind == .group) {
        const text = (form.value(query, "id") catch return error.QueryInvalid) orelse return error.QueryInvalid;
        view.group = idOf(text) catch return error.QueryInvalid;
    }
    assert(view.page <= page_max);
    assert((view.group > 0) == (kind == .group));
    return view;
}

/// A page number: "0", or plain decimal with no leading zero.
pub fn pageOf(text: []const u8) error{QueryInvalid}!u32 {
    if (std.mem.eql(u8, text, "0")) return 0;
    if (text.len == 0 or text.len > 10 or text[0] == '0') return error.QueryInvalid;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return error.QueryInvalid;
    const page = std.fmt.parseUnsigned(u32, text, 10) catch return error.QueryInvalid;
    assert(page > 0);
    return page;
}

/// The change `submitted` asks for, made by `actor`, who holds the groups permission
/// (`admin`). An add names its person by `subject`, the person read's answer.
pub fn changeOf(submitted: *const Form, actor: u64, admin: bool, subject: u64) storage.Change {
    assert(actor > 0);
    assert((subject > 0) == (submitted.* == .add));
    const change: storage.Change = switch (submitted.*) {
        .create => |*details| .initCreate(actor, admin, &details.name, &details.description, details.kind),
        .edit => |*edit| .initEdit(actor, admin, edit.group, &edit.details.name, &edit.details.description, edit.details.kind),
        .delete => |delete| .initDelete(actor, admin, delete.group),
        .add => |add| .initPerson(.add, actor, admin, add.group, subject),
        .member => |member| .initPerson(switch (member.action) {
            .remove => .remove,
            .lead => .lead,
            .unlead => .unlead,
        }, actor, admin, member.group, member.user),
        .decide => |decide| .initPerson(switch (decide.decision) {
            .approve => .approve,
            .refuse => .refuse,
        }, actor, admin, decide.group, decide.user),
    };
    assert(change.actor == actor);
    return change;
}

/// Where the browser goes once a change is made.
pub const Location = union(enum) {
    groups,
    group: u64,
    requests,

    /// Bytes of the longest: "/admin/group?id=" and an int8's digits.
    pub const size_max: u32 = "/admin/group?id=".len + fits.decimalMax(u64);

    /// The path, written into `buffer`.
    pub fn write(location: Location, buffer: *[size_max]u8) []const u8 {
        comptime assert(fits.longest("/admin/group?id={d}", struct { u64 }) <= size_max);
        const written = switch (location) {
            .groups => std.fmt.bufPrint(buffer, "/admin/groups", .{}),
            .group => |id| std.fmt.bufPrint(buffer, "/admin/group?id={d}", .{id}),
            .requests => std.fmt.bufPrint(buffer, "/admin/requests", .{}),
        } catch unreachable;
        assert(written.len > 0 and written[0] == '/');
        assert(std.mem.startsWith(u8, written, "/admin/"));
        return written;
    }
};

/// The page a change sends the browser back to: the group itself, or once it is deleted
/// the groups, or after a decision the requests. `created` is a create's new group.
pub fn locationAfter(submitted: *const Form, created: u64) Location {
    assert((created > 0) == (submitted.* == .create));
    const location: Location = switch (submitted.*) {
        .create => .{ .group = created },
        .edit => |edit| .{ .group = edit.group },
        .delete => .groups,
        .add => |add| .{ .group = add.group },
        .member => |member| .{ .group = member.group },
        .decide => .requests,
    };
    assert(location != .group or location.group > 0);
    return location;
}

/// The page a form's notice links back to: the page the form was on.
pub fn backTo(submitted: *const Form) Location {
    const location: Location = switch (submitted.*) {
        .create, .delete => .groups,
        .edit => |edit| .{ .group = edit.group },
        .add => |add| .{ .group = add.group },
        .member => |member| .{ .group = member.group },
        .decide => .requests,
    };
    assert(location != .group or location.group > 0);
    assert((location == .requests) == (submitted.* == .decide));
    return location;
}

/// Why a form changed nothing, said on a page of its own.
pub const Notice = enum(u8) {
    /// The request was approved, refused or cancelled before this decision.
    request_answered,
    already_member,
    not_member,
    already_leader,
    not_leader,
    group_missing,
    refused,
    name_taken,
    groups_full,
    places_full,
    gone,
    nobody_named,
    several_named,

    /// Bytes of the longest text.
    pub const text_size_max: u32 = 128;

    pub fn text(notice: Notice) []const u8 {
        const result: []const u8 = switch (notice) {
            .request_answered => "That request was already answered or cancelled, so nothing changed.",
            .already_member => "They are already a member of that group, so nothing changed.",
            .not_member => "They aren't a member of that group, so nothing changed.",
            .already_leader => "They are already a leader of that group, or aren't a member, so nothing changed.",
            .not_leader => "They aren't a leader of that group, so nothing changed.",
            .group_missing => "That group no longer exists, so nothing changed.",
            .refused => "You may not do that to this group, so nothing changed.",
            .name_taken => "Another group already has that name, ignoring case, so nothing changed.",
            .groups_full => "There are as many groups as the app allows, so no group was made.",
            .places_full => "That person is in, or has asked to join, as many groups as the app allows, so nothing changed.",
            .gone => "The group or the person left while the change was made, so nothing changed.",
            .nobody_named => "No character has exactly that name, so nobody was added.",
            .several_named => "Characters of more than one person have that name, so nobody was added.",
        };
        assert(result.len > 0 and result.len <= text_size_max);
        assert(std.mem.endsWith(u8, result, "."));
        return result;
    }
};

/// The notice for a change that ended well but changed nothing, or null when it changed
/// what it was asked to.
pub fn noticeOf(submitted: *const Form, outcome: storage.Outcome) ?Notice {
    const result: ?Notice = switch (outcome) {
        .done => null,
        .missing => .group_missing,
        .refused => .refused,
        .unchanged => switch (submitted.*) {
            .add => .already_member,
            .member => |member| switch (member.action) {
                .remove => .not_member,
                .lead => .already_leader,
                .unlead => .not_leader,
            },
            .decide => .request_answered,
            // A create, edit or delete that ends well always changes its group.
            .create, .edit, .delete => .group_missing,
        },
    };
    assert(result == null or outcome != .done);
    assert(result != .request_answered or submitted.* == .decide);
    return result;
}

/// The notice for a change Postgres refused, or null for a refusal a retry may get past.
pub fn noticeOfRefusal(refusal: storage.Refusal) ?Notice {
    const result: ?Notice = switch (refusal) {
        .name_taken => .name_taken,
        .groups_full => .groups_full,
        .places_full => .places_full,
        .gone => .gone,
        .other => null,
    };
    assert((result == null) == (refusal == .other));
    return result;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "group forms: a create takes a name, a description and a kind, decoded and trimmed" {
    const parsed = try parseForm(.create, "name=+Capital+pilots+&description=Caps+%26+supers&kind=request");
    try testing.expectEqualStrings("Capital pilots", parsed.create.name.slice());
    try testing.expectEqualStrings("Caps & supers", parsed.create.description.slice());
    try testing.expectEqual(rules.Kind.request, parsed.create.kind);
    try testing.expectEqual(@as(u8, 0), (try parseForm(.create, "name=A&description=&kind=open")).create.description.len);
    try testing.expectError(error.NameEmpty, parseForm(.create, "name=++&description=&kind=open"));
    try testing.expectError(error.ChoiceInvalid, parseForm(.create, "name=A&description=&kind=secret"));
    try testing.expectError(error.FieldInvalid, parseForm(.create, "name=A&kind=open"));
    try testing.expectError(error.FieldInvalid, parseForm(.create, "name=A&name=B&description=&kind=open"));
    try testing.expectError(error.FieldInvalid, parseForm(.create, "name=%G1&description=&kind=open"));
    try testing.expectError(error.TextCharacterRefused, parseForm(.create, "name=A%0AB&description=&kind=open"));
    const long_name = "name=" ++ &@as([65]u8, @splat('x')) ++ "&description=&kind=open";
    try testing.expectError(error.TextTooLong, parseForm(.create, long_name));
    const longest = "name=" ++ &@as([64]u8, @splat('x')) ++ "&description=" ++ &@as([240]u8, @splat('y')) ++ "&kind=hidden";
    try testing.expectEqual(@as(u8, 240), (try parseForm(.create, longest)).create.description.len);
}

test "group forms: an edit names its group, and a delete needs its box ticked" {
    const edit = try parseForm(.edit, "group=12&name=B&description=d&kind=hidden");
    try testing.expectEqual(@as(u64, 12), edit.edit.group);
    try testing.expectError(error.IdInvalid, parseForm(.edit, "group=012&name=B&description=d&kind=open"));
    try testing.expectError(error.FieldInvalid, parseForm(.edit, "name=B&description=d&kind=open"));
    try testing.expectEqual(@as(u64, 3), (try parseForm(.delete, "group=3&confirm=yes")).delete.group);
    try testing.expectError(error.NotConfirmed, parseForm(.delete, "group=3"));
    try testing.expectError(error.NotConfirmed, parseForm(.delete, "group=3&confirm=no"));
    try testing.expectError(error.IdInvalid, parseForm(.delete, "group=0&confirm=yes"));
    try testing.expectError(error.IdInvalid, parseForm(.delete, "group=9223372036854775808&confirm=yes"));
}

test "group forms: a member form adds by a character's name, or acts on a user by ID" {
    const add = try parseForm(.member, "group=4&action=add&name=Ann+Bee");
    try testing.expectEqualStrings("Ann Bee", add.add.name.slice());
    try testing.expectEqual(@as(u64, 4), add.add.group);
    try testing.expectError(error.PersonNameInvalid, parseForm(.member, "group=4&action=add&name=Ann%01Bee"));
    try testing.expectError(error.PersonNameInvalid, parseForm(.member, "group=4&action=add&name="));
    const lead = try parseForm(.member, "group=4&action=lead&user=7");
    try testing.expectEqual(MemberAction.lead, lead.member.action);
    try testing.expectEqual(@as(u64, 7), lead.member.user);
    try testing.expectError(error.ChoiceInvalid, parseForm(.member, "group=4&action=promote&user=7"));
    try testing.expectError(error.FieldInvalid, parseForm(.member, "group=4&action=remove"));
    const decide = try parseForm(.decide, "decision=refuse&group=2&user=9");
    try testing.expectEqual(Decision.refuse, decide.decide.decision);
    try testing.expectError(error.ChoiceInvalid, parseForm(.decide, "decision=maybe&group=2&user=9"));
}

test "group forms: a page's query takes its page and a group's page its group" {
    try testing.expectEqual(View{}, try parseView(.groups, ""));
    try testing.expectEqual(View{ .page = 3 }, try parseView(.requests, "page=3"));
    try testing.expectEqual(View{ .group = 5, .page = 1 }, try parseView(.group, "id=5&page=1"));
    try testing.expectError(error.QueryInvalid, parseView(.group, "page=1"));
    try testing.expectError(error.QueryInvalid, parseView(.groups, "page=32"));
    try testing.expectEqual(View{ .page = 31 }, try parseView(.groups, "page=31"));
    for ([_][]const u8{ "page=01", "page=", "page=-1", "page=1&page=2", "page=4294967296" }) |query| {
        try testing.expectError(error.QueryInvalid, parseView(.requests, query));
    }
}

test "group forms: each form makes its change and goes back to its page" {
    const actor: u64 = 21;
    const decide = try parseForm(.decide, "decision=approve&group=2&user=9");
    const change = changeOf(&decide, actor, true, 0);
    try testing.expectEqual(storage.Action.approve, change.action);
    try testing.expectEqual(@as(u64, 9), change.subject);
    try testing.expect(change.admin);
    try testing.expectEqual(Location.requests, locationAfter(&decide, 0));
    const add = try parseForm(.member, "group=4&action=add&name=Ann+Bee");
    try testing.expectEqual(@as(u64, 33), changeOf(&add, actor, true, 33).subject);
    const create = try parseForm(.create, "name=A&description=&kind=open");
    var buffer: [Location.size_max]u8 = undefined;
    try testing.expectEqualStrings("/admin/group?id=40", locationAfter(&create, 40).write(&buffer));
    const delete = try parseForm(.delete, "group=3&confirm=yes");
    try testing.expectEqualStrings("/admin/groups", locationAfter(&delete, 0).write(&buffer));
    const longest: Location = .{ .group = std.math.maxInt(u64) };
    try testing.expectEqual(@as(usize, Location.size_max), longest.write(&buffer).len);
}

test "group forms: a change that changed nothing says why" {
    const decide = try parseForm(.decide, "decision=approve&group=2&user=9");
    try testing.expectEqual(@as(?Notice, .request_answered), noticeOf(&decide, .unchanged));
    try testing.expectEqual(@as(?Notice, null), noticeOf(&decide, .done));
    try testing.expectEqual(@as(?Notice, .group_missing), noticeOf(&decide, .missing));
    const unlead = try parseForm(.member, "group=4&action=unlead&user=7");
    try testing.expectEqual(@as(?Notice, .not_leader), noticeOf(&unlead, .unchanged));
    try testing.expectEqual(@as(?Notice, .name_taken), noticeOfRefusal(.name_taken));
    try testing.expectEqual(@as(?Notice, null), noticeOfRefusal(.other));
    for (std.enums.values(Notice)) |notice| try testing.expect(notice.text().len <= Notice.text_size_max);
}
