//! The shopping lists pages and their forms (lists_page.zig). Their functions take the
//! login (login.zig) as `self`.
//!
//!   `/lists` and `/lists/<id>` read the session for its user and go home without one,
//!   then run the page's read (src/users/shopping_page.zig) for that user. A list that
//!   isn't the user's answers 404, as one that doesn't exist. `/lists/do` takes only a POST
//!   from the pages' forms: refused 403 unless its Origin is the site's. A pasted list is
//!   too long for the wait, so a POST takes its job's slot at once and decodes its fields
//!   into it; none free answers 503. Then the session's lookup, then 400 unless the form is
//!   one the pages take. Its job runs the form's one statement for the session's user,
//!   which checks that the list is theirs as it acts, and the answer says what it did.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const http_request = @import("http_request.zig");
const pg_driver = @import("../pg/driver.zig");
const sp = @import("../users/shopping_page.zig");
const page = @import("lists_page.zig");
const login = @import("login.zig");
const login_build = @import("login_build.zig");

const Wait = login.Wait;
const index_mask = login.index_mask;
const job_timeout_ns = constants.postgres_query_timeout_ns;

/// One shopping lists job, held from a form's POST or a read's start until the driver
/// hands its end back and, for a wait that still waits, until its page is written.
pub const ShoppingHeld = struct {
    tag: ?u64 = null,
    ended: ?pg_driver.JobError!void = null,
    owned: bool = false,
    /// The POST's fields, decoded when it came, and whether they could be read.
    form: page.Form = .{ .do = .make },
    form_valid: bool = false,
    paste: [sp.paste_size_max]u8 = undefined,
    job: sp.Job = undefined,

    pub fn free(held: *const ShoppingHeld) bool {
        assert(held.ended == null or held.tag != null);
        assert(!(held.owned and held.tag != null));
        return held.tag == null and !held.owned;
    }
};

/// The route `target`'s path names, if it is one of the lists pages'.
pub fn routeOf(target: []const u8) ?login.Route {
    const found = page.targetOf(target) orelse return null;
    assert(target.len >= page.path.len);
    const route: login.Route = switch (found) {
        .lists => .shopping_lists,
        .list => .shopping_list,
        .do => .shopping_do,
    };
    assert(route == .shopping_lists or route == .shopping_list or route == .shopping_do);
    return route;
}

/// `/lists` and `/lists/<id>`: a list's address is read now; then the session's lookup.
pub fn startShopping(self: anytype, index: u32, request: *const http_request.Request, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .shopping_lists or wait.route == .shopping_list);
    assert(wait.step == .free and (request.method == .get or request.method == .head));
    wait.shopping_view = .{ .list = 0, .hide_held = false };
    if (wait.route == .shopping_list) {
        wait.shopping_view = page.viewOf(request.target) catch return self.settle(wait, .refused);
    }
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// `/lists/do`, posted from a page: refused unless the Origin is the site's; then a slot
/// takes the form's fields, which are judged once the session is found.
pub fn startShoppingDo(self: anytype, index: u32, request: *const http_request.Request, body: []const u8, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .shopping_do and wait.step == .free);
    assert(request.method == .post and wait.shopping == null);
    if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
    const slot = freeSlot(self) orelse return self.settle(wait, .unavailable);
    const held = &self.shopping[slot];
    held.owned = true;
    wait.shopping = @intCast(slot);
    if (page.parseForm(body, &held.paste)) |parsed| {
        held.form = parsed;
        // A blueprint's runs or an invention's tries become the things they take.
        if (page.expand(&held.form, login_build.bookOf(self))) |_| {
            held.form_valid = true;
        } else |_| {
            held.form_valid = false;
        }
    } else |_| {
        held.form_valid = false;
    }
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

fn freeSlot(self: anytype) ?usize {
    assert(self.shopping.len == constants.login_shopping_max);
    for (self.shopping, 0..) |*held, at| {
        if (held.free()) return at;
    }
    return null;
}

/// The session is found: the read or the form runs its job.
pub fn onFound(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .looking_up and wait.user != 0);
    assert(wait.route == .shopping_lists or wait.route == .shopping_list or wait.route == .shopping_do);
    if (wait.route == .shopping_do and !self.shopping[wait.shopping.?].form_valid) {
        return self.finish(index, .refused);
    }
    startJob(self, index, now);
}

fn startJob(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.tag == 0);
    assert(wait.route == .shopping_do or wait.shopping == null);
    const storage = self.storage orelse return self.finish(index, .unavailable);
    if (storage.stopping) return self.finish(index, .unavailable);
    const slot: usize = if (wait.shopping) |held_slot| held_slot else freeSlot(self) orelse
        return self.finish(index, .unavailable);
    const held = &self.shopping[slot];
    // The person is the session's user, never a field of the request.
    const action: sp.Action = switch (wait.route) {
        .shopping_lists => .index,
        .shopping_list => .{ .list = wait.shopping_view.list },
        .shopping_do => held.form.action(),
        else => unreachable,
    };
    held.job.init(wait.user, action) catch {
        // A paste of too many lines: the form is refused, and its slot goes with the wait.
        assert(wait.route == .shopping_do);
        return self.finish(index, .refused);
    };
    const tag = self.nextTag(index);
    storage.submitTimed(tag, held.job.exchange(), now, job_timeout_ns) catch |err| switch (err) {
        error.QueueFull => return self.finish(index, .unavailable),
    };
    // The job now holds the slot until its end comes back.
    held.owned = false;
    wait.shopping = null;
    held.tag = tag;
    wait.step = .reading_shopping;
    wait.tag = tag;
    assert((tag & index_mask) == index);
}

/// Hands the job in `slot` to its wait, if it still waits: the page, what a form did, or
/// a retry.
pub fn onRead(self: anytype, slot: usize) void {
    const held = &self.shopping[slot];
    const tag = held.tag.?;
    const result = held.ended.?;
    assert(!held.owned);
    const ended_well = if (result) |_| held.job.done and held.job.failure == null else |_| false;
    held.tag = null;
    held.ended = null;
    const index = self.waitOf(tag) orelse return freeShopping(self, slot);
    const wait = &self.waits[index];
    assert(wait.step == .reading_shopping and wait.shopping == null);
    wait.tag = 0;
    // Postgres down, slow or refusing: a retry may work.
    if (!ended_well) {
        freeShopping(self, slot);
        return self.finish(index, .unavailable);
    }
    if (wait.route == .shopping_list and held.job.listOf(wait.shopping_view.list) == null) {
        // Another person's list is as missing as one that never was.
        freeShopping(self, slot);
        return self.finish(index, .missing);
    }
    held.owned = true;
    wait.shopping = @intCast(slot);
    self.finish(index, if (wait.route == .shopping_do) .shopping_notice else .shopping_page);
}

/// Frees the job in `slot`, leaving none of its rows behind.
pub fn freeShopping(self: anytype, slot: usize) void {
    const held = &self.shopping[slot];
    assert(held.tag == null and held.ended == null);
    std.crypto.secureZero(u8, std.mem.asBytes(held));
    held.* = .{};
    assert(held.free());
}

/// A written page, or a wait that ended before its job started, lets go of `slot`.
pub fn release(self: anytype, slot: usize) void {
    assert(self.shopping[slot].owned);
    assert(self.shopping[slot].tag == null);
    self.shopping[slot].owned = false;
    freeShopping(self, slot);
}

/// Renders the wait's page or notice, with its headers, into the characters page's buffer.
pub fn shoppingPage(self: anytype, wait: *const Wait, count: *u32) []const u8 {
    assert(wait.route == .shopping_lists or wait.route == .shopping_list or wait.route == .shopping_do);
    assert(count.* == 1);
    self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
    count.* = 2;
    comptime assert(page.page_size_max <= login.pages_buffer_size and page.notice_size_max <= login.pages_buffer_size);
    const held = &self.shopping[wait.shopping.?];
    assert(held.owned and held.tag == null);
    return switch (wait.route) {
        .shopping_lists => page.renderIndex(self.characters_buffer, &held.job),
        .shopping_list => page.renderList(self.characters_buffer, &held.job, wait.shopping_view.hide_held),
        .shopping_do => if (held.job.action == .pick) page.renderPick(self.characters_buffer, &held.job, &held.form.note) else page.renderNotice(self.characters_buffer, &held.job),
        else => unreachable,
    };
}

comptime {
    assert(@sizeOf(ShoppingHeld) <= constants.login_shopping_size_max);
    assert(constants.login_shopping_max > 0 and constants.login_shopping_max <= std.math.maxInt(u8));
}

const testing = std.testing;

test "shopping: only the pages' own paths are their routes" {
    try testing.expectEqual(login.Route.shopping_lists, routeOf("/lists").?);
    try testing.expectEqual(login.Route.shopping_lists, routeOf("/lists?x=1").?);
    try testing.expectEqual(login.Route.shopping_list, routeOf("/lists/12").?);
    try testing.expectEqual(login.Route.shopping_list, routeOf("/lists/12?hide=held").?);
    try testing.expectEqual(login.Route.shopping_do, routeOf("/lists/do").?);
    try testing.expect(routeOf("/lists/") == null);
    try testing.expect(routeOf("/lists/0") == null);
    try testing.expect(routeOf("/listsx") == null);
    try testing.expect(routeOf("/fleets") == null);
}
