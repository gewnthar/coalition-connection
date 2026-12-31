//! The admin space: its menu, its pages and the groups forms behind it. Their
//! functions take the login (login.zig) as `self`.
//!
//!   `/admin/` (GET and HEAD) is the admin space's menu (core 56, admin/root.zig). With no
//!   session it sends the browser to `/login` (303), clearing a cookie that names none.
//!   With one, it reads the user's characters from Postgres on every request (the list
//!   job), never trusting the session for it: the user holds every admin permission while
//!   any of them is a first admin the config names, and gets the menu of the pages they may
//!   open; anyone else gets 403, at once when the config names none. When the config names
//!   some, `/` reads the user's characters the same way and links `/admin/` only for a
//!   person who may open it; when that read fails, the page goes without the link.
//!
//!   `/admin/leave` (the do-not-kick list) and `/admin/availability` (the availability
//!   overview) are admin pages (core 64, admin/leave_list.zig and admin/availability.zig).
//!   Once the list job shows the user holds the page's permission, the page's audit entry
//!   is written, then the page's rows are read and written out; when the entry can't be
//!   written, the page answers 503 and nothing of it is read. The overview takes
//!   `in=local` for the viewer's own timezone, read from their settings first (EVE time
//!   when they have none), and `cell=N` for the hour whose names it lists; any other value
//!   of either is answered 400, once the session and the permission are checked.
//!
//!   `/admin/inactive` (who hasn't been seen, core 69, admin/inactivity.zig) is an admin
//!   page the same way: its audit entry names the filter and page it shows. It takes
//!   `days=14|30|60|90` and `page=N`; any other value of either is answered 400, once the
//!   session and the permission are checked.
//!
//!   `/admin/inactive/checkin` is its check-in form (admin/checkin.zig), posted from the
//!   list with its filter and page, and a person or none for everyone on it who can get
//!   one. Refused unless the Origin is the site's, and 404 with email off. One view slot
//!   holds the job from the read of who can get one, through each check-in sealed here and
//!   queued, to the page that says how they went.
//!
//!   `/admin/users` lists the people (core 57, admin/user_pages.zig): one page of them by
//!   their main's name, found by the start of any of their characters' names (`?name=`),
//!   with `?page=N`; `/admin/user?id=N` is one person's page, whose audit entry naming them
//!   is written before anything of theirs is read (503 when it can't be, reading nothing).
//!   A person who isn't there, or a page past the people found, is 404. Both need the users
//!   permission and only show.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const http_request = @import("http_request.zig");
const pg_driver = @import("../pg/driver.zig");
const form = @import("form.zig");
const users = @import("../users/root.zig");
const admin = @import("../admin/root.zig");
const leave_list = admin.leave_list;
const availability = admin.availability;
const inactivity = admin.inactivity;
const checkin = admin.checkin;
const group_reads = admin.group_reads;
const group_forms = admin.group_forms;
const group_pages = admin.group_pages;
const user_reads = admin.user_reads;
const user_pages = admin.user_pages;
const groups_storage = @import("../storage/groups.zig");
const audit_type = @import("../storage/audit.zig");
const tz = @import("../tz/root.zig");
const views_max = constants.admin_views_max;
const list_timeout_ns = constants.postgres_query_timeout_ns;
const login = @import("login.zig");
const login_account = @import("login_account.zig");
const login_characters = @import("login_characters.zig");

const Wait = login.Wait;
const queryValue = login.queryValue;
const characters_page_size_max = login_characters.characters_page_size_max;

/// An admin page view's jobs: its audit entry, then its rows; or a groups page's rows; or
/// a groups form's person read, then its change, which writes its own audit entry; or the
/// people list's rows; or a person's audit entry, then their page's read.
const AdminJob = union(enum) {
    audit: audit_type.Write,
    leave_list: leave_list.Job,
    availability: availability.Job,
    inactive: inactivity.Job,
    checkin: checkin.Job,
    groups: group_reads.GroupsJob,
    group: group_reads.GroupJob,
    requests: group_reads.RequestsJob,
    person: group_reads.PersonJob,
    change: groups_storage.Job,
    users: user_reads.UsersJob,
    user: user_reads.UserJob,
};

/// What an admin page view's slot runs next.
const ViewKind = enum(u8) { audit, leave_list, availability, inactive, checkin, groups, group, requests, person, change, users, user };

/// One admin page view's job, held from its submission until the driver hands its end back
/// and, for a page's rows whose wait still waits, until that wait's page is written.
pub const ViewHeld = struct {
    tag: ?u64 = null,
    /// The driver's end of the job, until the next tick takes it.
    ended: ?pg_driver.JobError!void = null,
    /// A wait answered with this view's page holds it until it is released.
    owned: bool = false,
    job: AdminJob = undefined,
    /// An audit entry's detail, which must stay put until the driver starts its write.
    detail: [inactive_detail_size_max]u8 = undefined,

    pub fn free(held: *const ViewHeld) bool {
        assert(held.ended == null or held.tag != null);
        assert(!(held.owned and held.tag != null));
        return held.tag == null and !held.owned;
    }
};

/// The audit actions of the admin pages' views.
const leave_list_viewed = audit_type.Action.named("admin.leave_list.viewed");
const availability_viewed = audit_type.Action.named("admin.availability.viewed");
const inactive_viewed = audit_type.Action.named("admin.inactive.viewed");
const user_viewed = audit_type.Action.named("admin.user.viewed");

/// `/admin/`: the login at once when no session cookie names a session, or else the
/// session's lookup, for its user.
pub fn startAdmin(self: anytype, index: u32, request: *const http_request.Request, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .admin and wait.step == .free);
    assert(request.method == .get or request.method == .head);
    const end = std.mem.findScalar(u8, request.target, '?') orelse request.target.len;
    // `match` found it, so a miss here is only answered as one.
    wait.admin_target = admin.find(admin.pages, request.target[0..end]) catch return self.settle(wait, .missing);
    if (wait.admin_target == admin.availability_page) {
        const query = if (end < request.target.len) request.target[end + 1 ..] else "";
        // Answered only once the session and the permission are checked.
        readOverviewQuery(wait, query) catch {
            wait.query_invalid = true;
        };
    }
    if (wait.admin_target == admin.inactive_page) {
        const query = if (end < request.target.len) request.target[end + 1 ..] else "";
        // Answered only once the session and the permission are checked.
        wait.inactive_view = inactivity.parseView(query) catch view: {
            wait.query_invalid = true;
            break :view .{};
        };
    }
    if (wait.admin_target) |at| if (admin.pages[at].view) |kind| {
        const query = if (end < request.target.len) request.target[end + 1 ..] else "";
        // Answered only once the session and the permission are checked.
        wait.group_view = group_forms.parseView(kind, query) catch view: {
            wait.query_invalid = true;
            break :view .{};
        };
    };
    self.startUserLookup(index, request, now);
}

/// A groups form's address: refused unless the Origin is the site's, the login at
/// once when no session cookie names a session, or else the session's lookup, for
/// its user. Its fields are read now and judged only once the session and the
/// permission are checked, so a form from someone who may not post it is refused
/// for that.
pub fn startAdminForm(self: anytype, index: u32, request: *const http_request.Request, body: []const u8, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .admin_form and wait.step == .free);
    assert(request.method == .post);
    if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
    const end = std.mem.findScalar(u8, request.target, '?') orelse request.target.len;
    // `match` found a form page, so a miss here is only answered as one.
    const found = admin.find(admin.pages, request.target[0..end]) catch return self.settle(wait, .missing);
    const at = found orelse return self.settle(wait, .missing);
    wait.admin_target = at;
    const kind = admin.pages[at].form.?;
    if (kind == .checkin) {
        wait.checkin_form = checkin.parseForm(body) catch form: {
            wait.query_invalid = true;
            break :form wait.checkin_form;
        };
        self.startUserLookup(index, request, now);
        assert(wait.step == .looking_up or wait.step == .answered);
        return;
    }
    wait.group_form = group_forms.parseForm(kind, body) catch form: {
        wait.query_invalid = true;
        break :form wait.group_form;
    };
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// Takes the admin permissions of the wait's user from the characters the list in
/// `slot` read, then frees it: the admin menu or a refusal, or the home page.
pub fn onAdminListed(self: anytype, index: u32, slot: usize, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .admin or wait.route == .admin_form or wait.route == .home);
    assert(wait.step == .listing and wait.tag == 0);
    const rows = self.lists[slot].job.listed();
    wait.permissions = admin.permissionsOf(&self.settings.first_admins, users.Listed, rows);
    self.freeList(slot);
    if (wait.route == .home) return self.finish(index, .page);
    // The check the router runs before any admin page: deny by default.
    const open = admin.opens(admin.pages, wait.admin_target, wait.permissions);
    if (!open) return self.finish(index, .forbidden);
    if (wait.admin_target == null) return self.finish(index, .admin_page);
    if (wait.query_invalid) return self.finish(index, .refused);
    if (wait.route == .admin_form) return startGroupForm(self, index, now);
    if (admin.pages[wait.admin_target.?].view) |kind| return submitView(self, index, switch (kind) {
        .groups => .groups,
        .group => .group,
        .requests => .requests,
        .users => .users,
        // The entry naming the person is written before anything of theirs is read.
        .user => .audit,
    }, now);
    // The overview in the viewer's timezone reads it first; then the audit entry,
    // before anything of the page is read.
    if (wait.local_time) return login_account.submitAccount(self, index, &.{ .settings = .initRead(wait.user) }, now);
    submitView(self, index, .audit, now);
}

/// Submits the admin page view's next job from a free view slot, or answers 503:
/// the audit entry, or the page's rows once the entry is written.
pub fn submitView(self: anytype, index: u32, kind: ViewKind, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.tag == 0 and wait.user != 0);
    assert(wait.route == .admin or wait.route == .admin_form);
    assert(wait.admin_target != null);
    const storage = self.storage orelse return self.finish(index, .unavailable);
    if (storage.stopping) return self.finish(index, .unavailable);
    const slot = for (self.views, 0..) |*held, at| {
        if (held.free()) break at;
    } else return self.finish(index, .unavailable);
    const held = &self.views[slot];
    const unix = self.unixNow(now);
    switch (kind) {
        // The detail stays in the slot until the driver starts the job.
        .audit => held.job = .{ .audit = .init(.{ .actor = wait.user, .action = actionOf(wait.admin_target.?), .subject = subjectOf(wait), .detail = detailOf(wait, &held.detail) }) },
        .leave_list => held.job = .{ .leave_list = .init(unix) },
        .inactive => held.job = .{ .inactive = .init(unix, wait.inactive_view) },
        .checkin => held.job = .{ .checkin = .init(wait.user, unix, wait.checkin_form, self.settings.mail_daily_max) },
        .availability => {
            const week = weekFor(wait, unix) catch return self.finish(index, .unavailable);
            held.job = .{ .availability = .init(&week, wait.cell) };
        },
        .groups => held.job = .{ .groups = .init(.{ .page = wait.group_view.page }) },
        .group => held.job = .{ .group = .init(.{ .group = wait.group_view.group, .page = wait.group_view.page }) },
        .requests => held.job = .{ .requests = .init(.{ .page = wait.group_view.page }) },
        .users => held.job = .{ .users = .init(.of(wait.group_view.search, wait.group_view.cursor())) },
        .user => held.job = .{ .user = .init(wait.group_view.user) },
        .person => held.job = .{ .person = .init(wait.group_form.add.name) },
        .change => {
            const subject = if (wait.group_form == .add) wait.chosen else 0;
            // The permission was read from Postgres on this request (`onAdminListed`).
            const change = group_forms.changeOf(&wait.group_form, wait.user, wait.permissions.contains(.groups), subject);
            held.job = .{ .change = .init(&change) };
        },
    }
    const exchange = switch (held.job) {
        inline else => |*inner| inner.exchange(),
    };
    const tag = self.nextTag(index);
    storage.submitTimed(tag, exchange, now, list_timeout_ns) catch |err| switch (err) {
        error.QueueFull => {
            freeView(self, slot);
            return self.finish(index, .unavailable);
        },
    };
    held.tag = tag;
    wait.step = if (kind == .audit) .auditing else .viewing;
    wait.tag = tag;
    assert(held.ended == null and !held.owned);
}

/// Hands the end of the view job in `slot` to its wait, if it still waits: a written
/// audit entry goes on to the page's rows, read rows to the page, and a failure of
/// either to a retry. The slot is free again at once unless a wait now holds it for
/// its page.
pub fn onViewed(self: anytype, slot: usize, now: u64) void {
    const held = &self.views[slot];
    const tag = held.tag.?;
    const result = held.ended.?;
    assert(!held.owned);
    const ended_well = if (result) |_| switch (held.job) {
        inline else => |*job| job.failure == null and job.done,
    } else |_| false;
    held.tag = null;
    held.ended = null;
    const index = self.waitOf(tag) orelse return freeView(self, slot);
    const wait = &self.waits[index];
    assert(wait.step == .auditing or wait.step == .viewing);
    assert((wait.step == .auditing) == (held.job == .audit));
    wait.tag = 0;
    switch (held.job) {
        .person => return onPerson(self, index, slot, ended_well, now),
        .change => return onChanged(self, index, slot, result),
        .checkin => return onCheckin(self, index, slot, ended_well, now),
        .audit, .leave_list, .availability, .inactive, .groups, .group, .requests, .users, .user => {},
    }
    if (!ended_well) {
        freeView(self, slot);
        return self.finish(index, .unavailable);
    }
    if (wait.step == .auditing) {
        freeView(self, slot);
        return submitView(self, index, auditedView(wait.admin_target.?), now);
    }
    // A group's page whose group isn't there, a person's page for no one, or a page
    // past the rows of any list: not found, since no row came back to say how many
    // there are.
    const answered: ?u32 = switch (held.job) {
        .groups => |*job| job.answered,
        .group => |*job| job.answered,
        .requests => |*job| job.answered,
        .users => |*job| job.answered,
        .user => |*job| @intFromBool(job.found),
        .audit, .leave_list, .availability, .inactive, .checkin, .person, .change => null,
    };
    const whole = held.job == .group or held.job == .user;
    // A list's page other than its first: one past its page number, or the people list's
    // after or before a person.
    const later = switch (held.job) {
        .users => |*job| !job.input.cursor.first(),
        else => wait.group_view.page > 0,
    };
    const past = if (answered) |rows| rows == 0 and (whole or later) else false;
    if (past) {
        freeView(self, slot);
        return self.finish(index, .missing);
    }
    held.owned = true;
    wait.view = @intCast(slot);
    self.finish(index, .admin_page);
}

/// A groups form, once its permission and fields are checked: an add first reads
/// whose character has the name it gives; every other form goes to its change.
pub fn startGroupForm(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .admin_form and !wait.query_invalid);
    assert(admin.opens(admin.pages, wait.admin_target, wait.permissions));
    if (admin.pages[wait.admin_target.?].form == .checkin) {
        // With email off there are no buttons, and nothing to post them to.
        if (self.settings.mail_daily_max == 0) return self.finish(index, .missing);
        return submitView(self, index, .checkin, now);
    }
    if (wait.group_form == .add) return submitView(self, index, .person, now);
    submitView(self, index, .change, now);
}

/// The person read's end: the change for the one person found, a notice for nobody
/// or several, or a retry.
pub fn onPerson(self: anytype, index: u32, slot: usize, ended_well: bool, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .admin_form and wait.group_form == .add);
    assert(self.views[slot].job == .person);
    const found: group_reads.Found = if (ended_well) group_reads.found(&self.views[slot].job.person) else .nobody;
    freeView(self, slot);
    if (!ended_well) return self.finish(index, .unavailable);
    wait.location = group_forms.backTo(&wait.group_form);
    switch (found) {
        .nobody => return notify(self, index, .nobody_named),
        .several => return notify(self, index, .several_named),
        .one => |user| wait.chosen = user,
    }
    submitView(self, index, .change, now);
}

/// A change's end: back to its page when it changed what it was asked to, a notice
/// when it changed nothing or Postgres refused it for a reason the form can name,
/// or a retry.
pub fn onChanged(self: anytype, index: u32, slot: usize, result: pg_driver.JobError!void) void {
    const wait = &self.waits[index];
    assert(wait.route == .admin_form);
    const job = &self.views[slot].job.change;
    assert(job.change.actor == wait.user);
    const ended = if (result) |_| job.done else |_| false;
    if (!ended) {
        freeView(self, slot);
        return self.finish(index, .unavailable);
    }
    if (job.failure) |err| {
        const notice = if (err == error.QueryRefused) group_forms.noticeOfRefusal(job.refusal()) else null;
        freeView(self, slot);
        const known = notice orelse return self.finish(index, .unavailable);
        wait.location = group_forms.backTo(&wait.group_form);
        return notify(self, index, known);
    }
    const outcome = job.outcome();
    const created: u64 = if (wait.group_form == .create and outcome == .done) job.created() else 0;
    freeView(self, slot);
    if (group_forms.noticeOf(&wait.group_form, outcome)) |notice| {
        wait.location = group_forms.backTo(&wait.group_form);
        return notify(self, index, notice);
    }
    wait.location = group_forms.locationAfter(&wait.group_form, created);
    self.finish(index, .see_admin);
}

/// A check-in job's end: after the read, or after one check-in, the next one, or the page
/// that says how they went. A read that failed is a retry; a check-in that failed stops
/// the rest, and the page says how far it got.
pub fn onCheckin(self: anytype, index: u32, slot: usize, ended_well: bool, now: u64) void {
    const wait = &self.waits[index];
    const job = &self.views[slot].job.checkin;
    assert(wait.route == .admin_form and wait.step == .viewing);
    assert(job.leader == wait.user);
    switch (job.phase) {
        .read => {
            if (!ended_well) {
                freeView(self, slot);
                return self.finish(index, .unavailable);
            }
            job.startQueueing();
        },
        .queue => if (!ended_well) job.record(.interrupted),
    }
    queueNext(self, index, slot, now);
}

/// Seals and queues the next check-in from the view in `slot`, or answers with the page
/// once none is left to send.
fn queueNext(self: anytype, index: u32, slot: usize, now: u64) void {
    const wait = &self.waits[index];
    const held = &self.views[slot];
    const job = &held.job.checkin;
    assert(job.phase == .queue and held.tag == null);
    assert(wait.tag == 0);
    const ready = if (self.token_keys) |keys|
        checkin.sealNext(@TypeOf(self.*).Io, .{ .io = self.io, .keys = keys, .origin = self.settings.origin }, job)
    else stop: {
        job.record(.interrupted);
        break :stop false;
    };
    if (ready) submit: {
        const storage = self.storage orelse break :submit;
        if (storage.stopping) break :submit;
        const tag = self.nextTag(index);
        storage.submitTimed(tag, job.queueExchange(), now, list_timeout_ns) catch break :submit;
        held.tag = tag;
        wait.tag = tag;
        return;
    }
    if (!job.finished()) job.record(.interrupted);
    held.owned = true;
    wait.view = @intCast(slot);
    self.finish(index, .admin_page);
}

/// Answers a groups form with the page that says why it changed nothing.
pub fn notify(self: anytype, index: u32, notice: group_forms.Notice) void {
    const wait = &self.waits[index];
    assert(wait.route == .admin_form);
    assert(wait.view == null);
    wait.notice = notice;
    self.finish(index, .admin_notice);
}

/// Frees the view in `slot`, leaving none of its rows behind for the next viewer.
pub fn freeView(self: anytype, slot: usize) void {
    const held = &self.views[slot];
    assert(held.tag == null and held.ended == null);
    std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
    held.* = .{};
    assert(held.free());
}

/// Renders the admin menu for the wait's permissions, or the admin page its view
/// holds, with its headers, into the characters page's buffer: only one page is
/// written at a time.
pub fn adminPage(self: anytype, wait: *const Wait, count: *u32) []const u8 {
    // A check-in form is answered with the page that says how its check-ins went.
    assert(wait.route == .admin or (wait.route == .admin_form and wait.view != null));
    assert(count.* == 1 and admin.opens(admin.pages, wait.admin_target, wait.permissions));
    assert((wait.admin_target == null) == (wait.view == null));
    self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
    count.* = 2;
    const buffer = self.characters_buffer;
    // Each page's fixed parts and every value at its longest fit its `page_size_max`, and
    // every page fits the shared buffer.
    comptime assert(@max(admin.menu_size_max, leave_list.page_size_max, inactivity.page_size_max, checkin.page_size_max,
        availability.page_size_max, group_pages.groups_page_size_max, group_pages.group_page_size_max,
        group_pages.requests_page_size_max, user_pages.users_page_size_max, user_pages.user_page_size_max) <= login.pages_buffer_size);
    assert(buffer.len == login.pages_buffer_size);
    const slot = wait.view orelse return admin.renderMenu(buffer, admin.pages, wait.permissions) catch unreachable;
    const written = switch (self.views[slot].job) {
        .leave_list => |*job| leave_list.render(buffer, job),
        .inactive => |*job| inactivity.render(buffer, job, self.settings.mail_daily_max > 0),
        .checkin => |*job| checkin.render(buffer, job),
        .availability => |*job| availability.render(buffer, job, .{
            .zone_name = if (wait.local_time and wait.account.timezone.len > 0) wait.account.timezone.slice() else null,
            .zone_missing = wait.local_time and wait.account.timezone.len == 0,
        }),
        .groups => |*job| group_pages.renderGroups(buffer, job, wait.group_view.page),
        .group => |*job| group_pages.renderGroup(buffer, job, wait.group_view),
        .requests => |*job| group_pages.renderRequests(buffer, job, wait.group_view.page),
        .users => |*job| user_pages.renderUsers(buffer, job, &job.input),
        .user => |*job| user_pages.renderUser(buffer, job, wait.permissions.contains(.groups)),
        // A view holds its page's rows once its entry is written; a form's jobs hold none.
        .audit, .person, .change => unreachable,
    } catch unreachable;
    assert(written.len > 0 and written.ptr == buffer.ptr);
    return written;
}

/// Renders the page that says why a groups form changed nothing, with its headers,
/// into the characters page's buffer.
pub fn noticePage(self: anytype, wait: *const Wait, count: *u32) []const u8 {
    assert(wait.route == .admin_form and count.* == 1);
    assert(wait.view == null);
    self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
    count.* = 2;
    // The page's fixed parts, the longest notice and the longest link fit its bound.
    comptime assert(group_pages.notice_page_size_max <= login.pages_buffer_size);
    assert(self.characters_buffer.len == login.pages_buffer_size);
    const written = group_pages.renderNotice(self.characters_buffer, wait.notice, wait.location) catch unreachable;
    assert(written.len > 0 and written.ptr == self.characters_buffer.ptr);
    return written;
}

/// Reads the availability overview's query into the wait: `in=local` and `cell=N`, each
/// at most once; anything else is the request's fault.
fn readOverviewQuery(wait: *Wait, query: []const u8) error{QueryInvalid}!void {
    assert(wait.admin_target == admin.availability_page);
    assert(!wait.local_time and wait.cell == null and !wait.query_invalid);
    if (try queryValue(query, "in")) |value| {
        if (!std.mem.eql(u8, value, "local")) return error.QueryInvalid;
        wait.local_time = true;
    }
    if (try queryValue(query, "cell")) |value| {
        wait.cell = availability.parseCell(value) catch return error.QueryInvalid;
    }
    assert(wait.cell == null or wait.cell.? < availability.cells);
}

/// The audit action of a view of admin page `target`.
fn actionOf(target: u8) audit_type.Action {
    assert(target < admin.pages.len);
    const action = if (target == admin.leave_list_page)
        leave_list_viewed
    else if (target == admin.availability_page)
        availability_viewed
    else if (target == admin.inactive_page)
        inactive_viewed
    else
        user_viewed;
    assert(audit_type.actionValid(action.code));
    assert(target == admin.leave_list_page or target == admin.availability_page or target == admin.inactive_page or admin.pages[target].view == .user);
    return action;
}

/// Bytes of the longest "days=90 page=327".
const inactive_detail_size_max: u32 = 32;

comptime {
    assert(std.fmt.count("days={d} page={d}", .{ std.math.maxInt(u16), inactivity.page_max }) <= inactive_detail_size_max);
}

/// A view's audit detail: the filter and page of who hasn't been seen, or nothing.
fn detailOf(wait: *const Wait, out: *[inactive_detail_size_max]u8) []const u8 {
    assert(wait.admin_target != null);
    assert(wait.inactive_view.page <= inactivity.page_max);
    if (wait.admin_target != admin.inactive_page) return "";
    comptime assert(fits.longest("days={d} page={d}", struct { @TypeOf(wait.inactive_view.days), @TypeOf(wait.inactive_view.page) }) <= inactive_detail_size_max);
    return std.fmt.bufPrint(out, "days={d} page={d}", .{ wait.inactive_view.days, wait.inactive_view.page }) catch unreachable;
}

/// The person a view's audit entry names: the one whose page it is, or none.
fn subjectOf(wait: *const Wait) ?u64 {
    const at = wait.admin_target.?;
    assert(at < admin.pages.len);
    if (admin.pages[at].view != .user) return null;
    assert(wait.group_view.user > 0);
    return wait.group_view.user;
}

/// The read that follows a view's written audit entry on admin page `target`.
fn auditedView(target: u8) ViewKind {
    assert(target < admin.pages.len);
    if (target == admin.leave_list_page) return .leave_list;
    if (target == admin.availability_page) return .availability;
    if (target == admin.inactive_page) return .inactive;
    assert(admin.pages[target].view == .user);
    return .user;
}

/// The availability overview's week from UTC second `unix`: in the viewer's timezone when
/// they asked for it and have one, in EVE time otherwise.
fn weekFor(wait: *const Wait, unix: i64) (tz.LoadError || tz.convert.Error)!availability.Week {
    assert(wait.admin_target == admin.availability_page);
    assert(unix > 0);
    const name = if (wait.local_time and wait.account.timezone.len > 0) wait.account.timezone.slice() else "UTC";
    var zone: tz.Zone = undefined;
    try tz.load(name, &zone);
    return availability.weekFrom(&zone, unix);
}

comptime {
    assert(@sizeOf(ViewHeld) <= constants.admin_view_size_max);
    assert(views_max > 0 and views_max <= std.math.maxInt(u8));
    // The admin pages are written into the characters page's buffer too.
    assert(leave_list.page_size_max <= characters_page_size_max);
    assert(availability.page_size_max <= characters_page_size_max);
    assert(inactivity.page_size_max <= characters_page_size_max);
    assert(checkin.page_size_max <= characters_page_size_max);
    // A person's page, every character and group at its longest, sizes the shared buffer,
    // and still fits one response.
    assert(user_pages.users_page_size_max <= characters_page_size_max);
    assert(user_pages.user_page_size_max <= constants.login_characters_page_size_max);
    assert(user_pages.user_page_size_max + constants.http_response_head_room <= constants.http_response_size_max);
}
