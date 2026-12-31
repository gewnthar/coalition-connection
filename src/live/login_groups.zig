//! The groups page and its forms. Their functions take the login (login.zig) as
//! `self`.
//!
//!   `/groups` is the pilot's groups page (core 58, src/live/groups_page.zig): like the
//!   characters page it reads the session for its user and goes home without one, then runs
//!   one Postgres job (src/live/group_list.zig) for that user and writes the page from it:
//!   the requests waiting on groups they lead, their groups, their waiting requests and a
//!   page (`?page=N`) of the groups they may join or ask to join; a page past those groups is
//!   404. The home page links to it. `/groups/change` takes only a POST from its forms:
//!   refused 403 unless its Origin is the site's, then the session's lookup, then 400 unless
//!   the form is one the page's rules take. Its job makes the change for the session's user
//!   (src/storage/groups.zig), a decision only as a leader of the group, checked by the
//!   statement as it acts; then the browser goes back to the groups page (303), or a page
//!   says why nothing changed.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const http_request = @import("http_request.zig");
const pg_driver = @import("../pg/driver.zig");
const group_list = @import("group_list.zig");
const groups_page = @import("groups_page.zig");
const form = @import("form.zig");
const admin = @import("../admin/root.zig");
const group_pages = admin.group_pages;
const groups_storage = @import("../storage/groups.zig");
const groupings_max = constants.login_groups_max;
const groups_path = groups_page.path;
const change_groups_path = groups_page.change_path;
const list_timeout_ns = constants.postgres_query_timeout_ns;
const login = @import("login.zig");
const login_characters = @import("login_characters.zig");

const Wait = login.Wait;
const index_mask = login.index_mask;
const characters_page_size_max = login_characters.characters_page_size_max;

/// A groups page's jobs: its read, or a form's change, which writes its own audit entry.
const GroupJob = union(enum) {
    list: group_list.Job,
    change: groups_storage.Job,
};

/// One groups page job, held from its submission until the driver hands its end back and,
/// for a read whose wait still waits, until that wait's page is written.
pub const GroupHeld = struct {
    tag: ?u64 = null,
    /// The driver's end of the job, until the next tick takes it.
    ended: ?pg_driver.JobError!void = null,
    /// A wait answered with this read's page holds it until it is released.
    owned: bool = false,
    job: GroupJob = undefined,

    pub fn free(held: *const GroupHeld) bool {
        assert(held.ended == null or held.tag != null);
        assert(!(held.owned and held.tag != null));
        return held.tag == null and !held.owned;
    }
};

/// `/groups`: its query is read now and judged once the session is found, then the
/// session's lookup, for its user; home when no cookie names a session.
pub fn startGroups(self: anytype, index: u32, request: *const http_request.Request, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .groups and wait.step == .free);
    assert(request.method == .get or request.method == .head);
    const end = std.mem.findScalar(u8, request.target, '?') orelse request.target.len;
    const query = if (end < request.target.len) request.target[end + 1 ..] else "";
    wait.groups_view = groups_page.parsePage(query) catch view: {
        wait.query_invalid = true;
        break :view 0;
    };
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// `/groups/change`, posted from the groups page: refused unless the Origin is the
/// site's, home when no cookie names a session, or else the session's lookup, for
/// its user. Its fields are read now and judged only once the session is found.
pub fn startGroupChange(self: anytype, index: u32, request: *const http_request.Request, body: []const u8, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .group_change and wait.step == .free);
    assert(request.method == .post);
    if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
    wait.group_change = groups_page.parseForm(body) catch form: {
        wait.query_invalid = true;
        break :form wait.group_change;
    };
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// Submits the groups page's read for the session's user, or a form's change, which
/// the user makes on their own behalf or as a leader of its group.
pub fn startGrouping(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .looking_up and wait.tag == 0);
    assert(wait.user != 0 and !wait.query_invalid);
    const storage = self.storage orelse return self.finish(index, .unavailable);
    if (storage.stopping) return self.finish(index, .unavailable);
    const slot = for (self.groupings, 0..) |*held, at| {
        if (held.free()) break at;
    } else return self.finish(index, .unavailable);
    const held = &self.groupings[slot];
    // The pilot is the session's user, never a field of the request.
    held.job = switch (wait.route) {
        .groups => .{ .list = .init(wait.user, wait.groups_view) },
        .group_change => .{ .change = .init(&groups_page.changeOf(&wait.group_change, wait.user)) },
        else => unreachable, // onUserLookup starts grouping only for these.
    };
    const exchange = switch (held.job) {
        inline else => |*job| job.exchange(),
    };
    const tag = self.nextTag(index);
    storage.submitTimed(tag, exchange, now, list_timeout_ns) catch |err| switch (err) {
        error.QueueFull => {
            freeGrouping(self, slot);
            return self.finish(index, .unavailable);
        },
    };
    held.tag = tag;
    wait.step = .grouping;
    wait.tag = tag;
    assert((tag & index_mask) == index);
}

/// Hands the job in `slot` to its wait, if it still waits: the page, a page past the
/// joinable groups, back to the page once a change is made, a notice when it changed
/// nothing, or a retry. The slot is free again at once unless a page now holds it.
pub fn onGrouped(self: anytype, slot: usize) void {
    const held = &self.groupings[slot];
    const tag = held.tag.?;
    const result = held.ended.?;
    assert(!held.owned);
    const ended_well = if (result) |_| switch (held.job) {
        inline else => |*job| job.done and job.failure == null,
    } else |_| false;
    held.tag = null;
    held.ended = null;
    const index = self.waitOf(tag) orelse return freeGrouping(self, slot);
    const wait = &self.waits[index];
    assert(wait.step == .grouping);
    assert((wait.route == .groups) == (held.job == .list));
    wait.tag = 0;
    if (held.job == .change) return onGroupChanged(self, index, slot, result);
    // Postgres down, slow or refusing: a retry may work.
    if (!ended_well) {
        freeGrouping(self, slot);
        return self.finish(index, .unavailable);
    }
    // A page past the joinable groups: none came back to say how many there are.
    if (wait.groups_view > 0 and held.job.list.joinable().len == 0) {
        freeGrouping(self, slot);
        return self.finish(index, .missing);
    }
    held.owned = true;
    wait.grouping = @intCast(slot);
    self.finish(index, .groups_page);
}

/// A groups page change's end, then frees its slot: back to the page when it changed
/// what it asked, a notice when it changed nothing or Postgres refused it for a
/// reason the form can name, or a retry.
pub fn onGroupChanged(self: anytype, index: u32, slot: usize, result: pg_driver.JobError!void) void {
    const wait = &self.waits[index];
    assert(wait.route == .group_change and wait.step == .grouping);
    const job = &self.groupings[slot].job.change;
    assert(job.change.actor == wait.user and !job.change.admin);
    const ended = if (result) |_| job.done else |_| false;
    const notice: ?groups_page.Notice = notice: {
        if (!ended) break :notice null;
        if (job.failure) |err| {
            break :notice if (err == error.QueryRefused) groups_page.noticeOfRefusal(&wait.group_change, job.refusal()) else null;
        }
        const outcome = job.outcome();
        if (outcome == .done) {
            freeGrouping(self, slot);
            return self.finish(index, .see_groups);
        }
        break :notice groups_page.noticeOf(&wait.group_change, outcome);
    };
    freeGrouping(self, slot);
    wait.group_notice = notice orelse return self.finish(index, .unavailable);
    self.finish(index, .groups_notice);
}

/// Frees the groups page job in `slot`, leaving none of its rows behind.
pub fn freeGrouping(self: anytype, slot: usize) void {
    const held = &self.groupings[slot];
    assert(held.tag == null and held.ended == null);
    std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
    held.* = .{};
    assert(held.free());
}

/// Renders the groups page for the wait from the read it holds, with its headers, into
/// the characters page's buffer.
pub fn groupsPage(self: anytype, wait: *const Wait, count: *u32) []const u8 {
    assert(wait.route == .groups and count.* == 1);
    const held = &self.groupings[wait.grouping.?];
    assert(held.owned and held.tag == null);
    self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
    count.* = 2;
    // The page's fixed parts and every part at its most rows fit (`page_size_max`).
    comptime assert(groups_page.page_size_max <= login.pages_buffer_size);
    assert(self.characters_buffer.len == login.pages_buffer_size);
    const written = groups_page.render(self.characters_buffer, &held.job.list, wait.groups_view) catch unreachable;
    assert(written.len > 0 and written.ptr == self.characters_buffer.ptr);
    return written;
}

/// Renders the page that says why a groups page form changed nothing, with its
/// headers, into the characters page's buffer.
pub fn groupsNoticePage(self: anytype, wait: *const Wait, count: *u32) []const u8 {
    assert(wait.route == .group_change and count.* == 1);
    assert(wait.grouping == null);
    self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
    count.* = 2;
    comptime assert(groups_page.notice_page_size_max <= login.pages_buffer_size);
    assert(self.characters_buffer.len == login.pages_buffer_size);
    const written = groups_page.renderNotice(self.characters_buffer, wait.group_notice) catch unreachable;
    assert(written.len > 0 and written.ptr == self.characters_buffer.ptr);
    return written;
}

comptime {
    assert(@sizeOf(GroupHeld) <= constants.login_group_size_max);
    assert(groupings_max > 0 and groupings_max <= std.math.maxInt(u8));
    // The groups page and its notice are written into the characters page's buffer too.
    assert(groups_page.notice_page_size_max <= characters_page_size_max);
    assert(std.mem.startsWith(u8, change_groups_path, groups_path ++ "/"));
    assert(group_pages.groups_page_size_max <= characters_page_size_max);
    assert(group_pages.group_page_size_max <= characters_page_size_max);
    assert(group_pages.requests_page_size_max <= characters_page_size_max);
    assert(group_pages.notice_page_size_max <= characters_page_size_max);
}
