//! The fleets page and its forms (fleets_page.zig). Their functions take the login
//! (login.zig) as `self`.
//!
//!   `/fleets` reads the session for its user and goes home without one, then runs the
//!   page's read (src/users/fats_page.zig) for that user. `/fleets/do` takes only a POST
//!   from the page's forms: refused 403 unless its Origin is the site's, then the session's
//!   lookup, then 400 unless the form is one the page takes. Its job runs the form's one
//!   statement for the session's user, which checks the permission as it acts; a Record
//!   that was put asks the read jobs (through `ReadsHook`) for the character, whose read
//!   ends the ask. A join link's key is drawn here and only its hash is stored. The answer
//!   is a page that says what the form did. `/fleets/join?key=<hex>` shows a signed-in
//!   pilot the button that counts them: opening it reads and stores nothing.
//!   The admin person page's commander form posts to `/fleets/do` too: its statement
//!   gives or takes the permission only for a first admin, and its page leads back.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const http_request = @import("http_request.zig");
const pg_driver = @import("../pg/driver.zig");
const fats = @import("../users/fats.zig");
const fp = @import("../users/fats_page.zig");
const page = @import("fleets_page.zig");
const login = @import("login.zig");

const Wait = login.Wait;
const index_mask = login.index_mask;
const job_timeout_ns = constants.postgres_query_timeout_ns;

/// One fleets page job, held from its submission until the driver hands its end back and,
/// for a read whose wait still waits, until its page is written.
pub const FleetsHeld = struct {
    tag: ?u64 = null,
    ended: ?pg_driver.JobError!void = null,
    owned: bool = false,
    /// Unix seconds when the job was made.
    now: i64 = 0,
    job: fp.Job = undefined,

    pub fn free(held: *const FleetsHeld) bool {
        assert(held.ended == null or held.tag != null);
        assert(!(held.owned and held.tag != null));
        return held.tag == null and !held.owned;
    }
};

/// The route `target`'s path names, if it is one of the fleets page's.
pub fn routeOf(target: []const u8) ?login.Route {
    const end = std.mem.findScalar(u8, target, '?') orelse target.len;
    const path = target[0..end];
    assert(end <= target.len);
    if (std.mem.eql(u8, path, page.path)) return .fleets;
    if (std.mem.eql(u8, path, page.do_path)) return .fleet_do;
    if (std.mem.eql(u8, path, page.join_path)) return .fleet_join;
    assert(path.len != page.path.len or !std.mem.eql(u8, path, page.path));
    return null;
}

/// `/fleets` and `/fleets/join`: a join's key is read now; then the session's lookup.
pub fn startFleets(self: anytype, index: u32, request: *const http_request.Request, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .fleets or wait.route == .fleet_join);
    assert(wait.step == .free and (request.method == .get or request.method == .head));
    if (wait.route == .fleet_join) {
        const key = page.joinKey(request.target) orelse return self.settle(wait, .missing);
        wait.fleet_form = .{ .do = .join, .key = key };
    }
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// `/fleets/do`, posted from the page: refused unless the Origin is the site's, then the
/// session's lookup. Its fields are read now and judged once the session is found.
pub fn startFleetDo(self: anytype, index: u32, request: *const http_request.Request, body: []const u8, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .fleet_do and wait.step == .free);
    assert(request.method == .post);
    if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
    wait.fleet_form = page.parseForm(body) catch form: {
        wait.query_invalid = true;
        break :form .{ .do = .remove_record };
    };
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// The session is found: the join page needs nothing more; the page's read and each form
/// run their job.
pub fn onFound(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .looking_up and wait.user != 0);
    if (wait.query_invalid) return self.finish(index, .refused);
    if (wait.route == .fleet_join) return self.finish(index, .fleet_join_page);
    if (wait.route == .fleet_do and wait.fleet_form.do == .link) {
        // The key is drawn here and shown once; only its hash is stored.
        self.io.randomBytes(&wait.fleet_form.key) catch return self.finish(index, .unavailable);
    }
    assert(wait.route == .fleets or wait.route == .fleet_do);
    startJob(self, index, now);
}

fn actionOf(form: *const page.Form) fp.Action {
    assert(form.record_id == 0 or form.do == .remove_person or form.do == .remove_record);
    assert(form.character_id == 0 or form.do == .record);
    assert(form.user_id == 0 or form.do == .commander);
    return switch (form.do) {
        .record => .{ .record = .{ .character_id = form.character_id, .confirm = form.confirm, .name = form.textSlice() } },
        .link => .{ .link = .{ .name = form.textSlice(), .key_hash = page.keyHash(&form.key) } },
        .remove_person => .{ .remove_person = .{ .record_id = form.record_id, .character_name = form.textSlice() } },
        .remove_record => .{ .remove_record = .{ .record_id = form.record_id } },
        .join => .{ .join = .{ .key_hash = page.keyHash(&form.key) } },
        .commander => .{ .commander = .{ .user = form.user_id, .give = form.give } },
    };
}

fn startJob(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .fleets or wait.route == .fleet_do);
    assert(wait.tag == 0);
    const storage = self.storage orelse return self.finish(index, .unavailable);
    if (storage.stopping) return self.finish(index, .unavailable);
    const slot = for (self.fleets, 0..) |*held, at| {
        if (held.free()) break at;
    } else return self.finish(index, .unavailable);
    const held = &self.fleets[slot];
    held.now = self.unixNow(now);
    var admins: [fp.admins_size_max]u8 = undefined;
    const first = &self.settings.first_admins;
    const text = fp.adminsText(first.ids[0..first.count], &admins);
    // The person is the session's user, never a field of the request.
    const action: fp.Action = if (wait.route == .fleets) .page else actionOf(&wait.fleet_form);
    held.job.init(wait.user, text, held.now, action);
    const tag = self.nextTag(index);
    storage.submitTimed(tag, held.job.exchange(), now, job_timeout_ns) catch |err| switch (err) {
        error.QueueFull => {
            freeFleets(self, slot);
            return self.finish(index, .unavailable);
        },
    };
    held.tag = tag;
    wait.step = .reading_fleets;
    wait.tag = tag;
    assert((tag & index_mask) == index);
}

/// Hands the job in `slot` to its wait, if it still waits: the page, what a form did, or
/// a retry.
pub fn onRead(self: anytype, slot: usize) void {
    const held = &self.fleets[slot];
    const tag = held.tag.?;
    const result = held.ended.?;
    assert(!held.owned);
    const ended_well = if (result) |_| held.job.done and held.job.failure == null else |_| false;
    held.tag = null;
    held.ended = null;
    const index = self.waitOf(tag) orelse return freeFleets(self, slot);
    const wait = &self.waits[index];
    assert(wait.step == .reading_fleets);
    wait.tag = 0;
    // Postgres down, slow or refusing: a retry may work.
    if (!ended_well) {
        freeFleets(self, slot);
        return self.finish(index, .unavailable);
    }
    if (wait.route == .fleets) {
        held.owned = true;
        wait.fleets = @intCast(slot);
        return self.finish(index, .fleets_page);
    }
    wait.fleet_notice = noticeOf(self, &held.job, &wait.fleet_form, wait.user);
    wait.fleet_name_len = 0;
    if (held.job.action == .join and held.job.number != null) {
        wait.fleet_name_len = held.job.text_len;
        @memcpy(wait.fleet_name[0..held.job.text_len], held.job.text[0..held.job.text_len]);
    }
    freeFleets(self, slot);
    self.finish(index, .fleets_notice);
}

/// What a form's job did, in the page's words; a Record that was put asks for its read.
fn noticeOf(self: anytype, job: *const fp.Job, form: *const page.Form, user: u64) page.Notice {
    assert(job.done and job.failure == null);
    assert(user != 0);
    switch (job.action) {
        .page => unreachable, // The page's read is written, never told.
        .record => |r| {
            const asked = job.asked orelse return .not_commander;
            if (!asked.commander) return .not_commander;
            if (!asked.own) return .not_yours;
            if (!asked.granted or !asked.put) return .no_access;
            const hook = self.reads orelse return .busy;
            return if (hook.request(hook.context, r.character_id, user)) .asked else .busy;
        },
        .link => return if (job.number == null) .not_commander else .{ .link_made = form.key },
        .remove_person => return if ((job.number orelse 0) >= 1) .taken_off else .not_on_record,
        .remove_record => return if (job.number == 1) .removed else .not_allowed,
        .join => {
            if (job.number == null) return .link_dead;
            return if (job.joined) .joined else .already_joined;
        },
        .commander => |c| {
            const number = job.number orelse return .{ .commander = .{ .user = c.user, .said = .not_admin } };
            const said: page.Said = if (number < 0) .not_admin else if (number == 0) .already else if (c.give) .given else .taken;
            return .{ .commander = .{ .user = c.user, .said = said } };
        },
    }
}

/// Frees the job in `slot`, leaving none of its rows behind.
pub fn freeFleets(self: anytype, slot: usize) void {
    const held = &self.fleets[slot];
    assert(held.tag == null and held.ended == null);
    std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
    held.* = .{};
    assert(held.free());
}

/// A written page lets go of the job in `slot`.
pub fn release(self: anytype, slot: usize) void {
    assert(self.fleets[slot].owned);
    assert(self.fleets[slot].tag == null);
    self.fleets[slot].owned = false;
    freeFleets(self, slot);
}

/// Renders the wait's page, notice or join page, with its headers, into the characters
/// page's buffer.
pub fn fleetsPage(self: anytype, wait: *const Wait, count: *u32) []const u8 {
    assert(wait.route == .fleets or wait.route == .fleet_do or wait.route == .fleet_join);
    assert(count.* == 1);
    self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
    count.* = 2;
    comptime assert(page.page_size_max <= login.pages_buffer_size and page.notice_size_max <= login.pages_buffer_size);
    switch (wait.route) {
        .fleets => {
            const held = &self.fleets[wait.fleets.?];
            assert(held.owned and held.tag == null);
            return page.render(self.characters_buffer, &held.job, held.now);
        },
        .fleet_do => return page.renderNotice(self.characters_buffer, &wait.fleet_notice, wait.fleet_name[0..wait.fleet_name_len]),
        .fleet_join => return page.renderJoin(self.characters_buffer, &wait.fleet_form.key),
        else => unreachable,
    }
}

comptime {
    assert(@sizeOf(FleetsHeld) <= constants.login_fleets_size_max);
    assert(constants.login_fleets_max > 0 and constants.login_fleets_max <= std.math.maxInt(u8));
}

const testing = std.testing;

test "fleets: only the page's own paths are its routes" {
    try testing.expectEqual(login.Route.fleets, routeOf("/fleets").?);
    try testing.expectEqual(login.Route.fleets, routeOf("/fleets?x=1").?);
    try testing.expectEqual(login.Route.fleet_do, routeOf("/fleets/do").?);
    try testing.expectEqual(login.Route.fleet_join, routeOf("/fleets/join?key=ab").?);
    try testing.expect(routeOf("/fleets/") == null);
    try testing.expect(routeOf("/fleetsx") == null);
    try testing.expect(routeOf("/dens") == null);
}
