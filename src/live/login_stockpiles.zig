//! The stockpiles pages and their forms (stockpiles_page.zig). Their functions take the
//! login (login.zig) as `self`.
//!
//!   `/stockpiles` and `/stockpiles/<id>` read the session for its user and go home
//!   without one, then run the page's read (src/users/stockpiles_page.zig) for that user.
//!   A stockpile that isn't the user's answers 404, as one that doesn't exist. A search
//!   (`?find=`) that is too short or too long answers 400. `/stockpiles/do` takes only a
//!   POST from the pages' forms: refused 403 unless its Origin is the site's. A pasted list
//!   is too long for the wait, so a POST takes its job's slot at once and decodes its
//!   fields into it; none free answers 503. Then the session's lookup, then 400 unless the
//!   form is one the pages take. Its job runs the form's statement for the session's user,
//!   which checks that the stockpile is theirs as it acts, and the answer says what it did.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const http_request = @import("http_request.zig");
const pg_driver = @import("../pg/driver.zig");
const sp = @import("../users/stockpiles_page.zig");
const page = @import("stockpiles_page.zig");
const login = @import("login.zig");

const Wait = login.Wait;
const index_mask = login.index_mask;
const job_timeout_ns = constants.postgres_query_timeout_ns;

/// One stockpiles job, held from a form's POST or a read's start until the driver hands
/// its end back and, for a wait that still waits, until its page is written.
pub const StockpilesHeld = struct {
    tag: ?u64 = null,
    ended: ?pg_driver.JobError!void = null,
    owned: bool = false,
    /// The POST's fields, decoded when it came, and whether they could be read.
    form: page.Form = .{ .do = .make },
    form_valid: bool = false,
    paste: [sp.paste_size_max]u8 = undefined,
    job: sp.Job = undefined,

    pub fn free(held: *const StockpilesHeld) bool {
        assert(held.ended == null or held.tag != null);
        assert(!(held.owned and held.tag != null));
        return held.tag == null and !held.owned;
    }
};

/// The route `target`'s path names, if it is one of the stockpiles pages'.
pub fn routeOf(target: []const u8) ?login.Route {
    const found = page.targetOf(target) orelse return null;
    assert(target.len >= page.path.len);
    const route: login.Route = switch (found) {
        .piles => .stockpiles,
        .pile => .stockpile,
        .do => .stockpile_do,
    };
    assert(route == .stockpiles or route == .stockpile or route == .stockpile_do);
    return route;
}

/// `/stockpiles` and `/stockpiles/<id>`: a stockpile's address and search are read now;
/// then the session's lookup.
pub fn startStockpiles(self: anytype, index: u32, request: *const http_request.Request, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .stockpiles or wait.route == .stockpile);
    assert(wait.step == .free and (request.method == .get or request.method == .head));
    wait.stockpile_view = .{};
    if (wait.route == .stockpile) {
        page.viewOf(request.target, &wait.stockpile_view) catch return self.settle(wait, .refused);
    }
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// `/stockpiles/do`, posted from a page: refused unless the Origin is the site's; then a
/// slot takes the form's fields, which are judged once the session is found.
pub fn startStockpileDo(self: anytype, index: u32, request: *const http_request.Request, body: []const u8, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .stockpile_do and wait.step == .free);
    assert(request.method == .post and wait.stockpiles == null);
    if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
    const slot = freeSlot(self) orelse return self.settle(wait, .unavailable);
    const held = &self.stockpiles[slot];
    held.owned = true;
    wait.stockpiles = @intCast(slot);
    if (page.parseForm(body, &held.paste, &held.form)) |_| {
        held.form_valid = true;
    } else |_| {
        held.form_valid = false;
    }
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

fn freeSlot(self: anytype) ?usize {
    assert(self.stockpiles.len == constants.login_stockpiles_max);
    for (self.stockpiles, 0..) |*held, at| {
        if (held.free()) return at;
    }
    return null;
}

/// The session is found: the read or the form runs its job.
pub fn onFound(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .looking_up and wait.user != 0);
    assert(wait.route == .stockpiles or wait.route == .stockpile or wait.route == .stockpile_do);
    if (wait.route == .stockpile_do and !self.stockpiles[wait.stockpiles.?].form_valid) {
        return self.finish(index, .refused);
    }
    startJob(self, index, now);
}

fn startJob(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.tag == 0);
    assert(wait.route == .stockpile_do or wait.stockpiles == null);
    const storage = self.storage orelse return self.finish(index, .unavailable);
    if (storage.stopping) return self.finish(index, .unavailable);
    const slot: usize = if (wait.stockpiles) |held_slot| held_slot else freeSlot(self) orelse
        return self.finish(index, .unavailable);
    const held = &self.stockpiles[slot];
    // The person is the session's user, never a field of the request.
    const action: sp.Action = switch (wait.route) {
        .stockpiles => .index,
        .stockpile => .{ .pile = .{ .pile = wait.stockpile_view.pile, .find = wait.stockpile_view.findSlice() } },
        .stockpile_do => held.form.action(),
        else => unreachable,
    };
    held.job.init(wait.user, action) catch {
        // A paste of too many lines: the form is refused, and its slot goes with the wait.
        assert(wait.route == .stockpile_do);
        return self.finish(index, .refused);
    };
    const tag = self.nextTag(index);
    storage.submitTimed(tag, held.job.exchange(), now, job_timeout_ns) catch |err| switch (err) {
        error.QueueFull => return self.finish(index, .unavailable),
    };
    // The job now holds the slot until its end comes back.
    held.owned = false;
    wait.stockpiles = null;
    held.tag = tag;
    wait.step = .reading_stockpiles;
    wait.tag = tag;
    assert((tag & index_mask) == index);
}

/// Hands the job in `slot` to its wait, if it still waits: the page, what a form did, or
/// a retry.
pub fn onRead(self: anytype, slot: usize) void {
    const held = &self.stockpiles[slot];
    const tag = held.tag.?;
    const result = held.ended.?;
    assert(!held.owned);
    const ended_well = if (result) |_| held.job.done and held.job.failure == null else |_| false;
    held.tag = null;
    held.ended = null;
    const index = self.waitOf(tag) orelse return freeStockpiles(self, slot);
    const wait = &self.waits[index];
    assert(wait.step == .reading_stockpiles and wait.stockpiles == null);
    wait.tag = 0;
    // Postgres down, slow or refusing: a retry may work.
    if (!ended_well) {
        freeStockpiles(self, slot);
        return self.finish(index, .unavailable);
    }
    if (wait.route == .stockpile and held.job.head == null) {
        // Another person's stockpile is as missing as one that never was.
        freeStockpiles(self, slot);
        return self.finish(index, .missing);
    }
    held.owned = true;
    wait.stockpiles = @intCast(slot);
    self.finish(index, if (wait.route == .stockpile_do) .stockpiles_notice else .stockpiles_page);
}

/// Frees the job in `slot`, leaving none of its rows behind.
pub fn freeStockpiles(self: anytype, slot: usize) void {
    const held = &self.stockpiles[slot];
    assert(held.tag == null and held.ended == null);
    std.crypto.secureZero(u8, std.mem.asBytes(held));
    held.* = .{};
    assert(held.free());
}

/// A written page, or a wait that ended before its job started, lets go of `slot`.
pub fn release(self: anytype, slot: usize) void {
    assert(self.stockpiles[slot].owned);
    assert(self.stockpiles[slot].tag == null);
    self.stockpiles[slot].owned = false;
    freeStockpiles(self, slot);
}

/// Renders the wait's page or notice, with its headers, into the characters page's buffer.
pub fn stockpilesPage(self: anytype, wait: *const Wait, count: *u32) []const u8 {
    assert(wait.route == .stockpiles or wait.route == .stockpile or wait.route == .stockpile_do);
    assert(count.* == 1);
    self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
    count.* = 2;
    comptime assert(page.page_size_max <= login.pages_buffer_size and page.notice_size_max <= login.pages_buffer_size);
    const held = &self.stockpiles[wait.stockpiles.?];
    assert(held.owned and held.tag == null);
    return switch (wait.route) {
        .stockpiles => page.renderIndex(self.characters_buffer, &held.job),
        .stockpile => page.renderPile(self.characters_buffer, &held.job),
        .stockpile_do => if (held.job.action == .pick) page.renderPick(self.characters_buffer, &held.job) else page.renderNotice(self.characters_buffer, &held.job),
        else => unreachable,
    };
}

comptime {
    assert(@sizeOf(StockpilesHeld) <= constants.login_stockpiles_size_max);
    assert(constants.login_stockpiles_max > 0 and constants.login_stockpiles_max <= std.math.maxInt(u8));
}

const testing = std.testing;

test "stockpiles: only the pages' own paths are their routes" {
    try testing.expectEqual(login.Route.stockpiles, routeOf("/stockpiles").?);
    try testing.expectEqual(login.Route.stockpiles, routeOf("/stockpiles?x=1").?);
    try testing.expectEqual(login.Route.stockpile, routeOf("/stockpiles/12").?);
    try testing.expectEqual(login.Route.stockpile, routeOf("/stockpiles/12?find=trit").?);
    try testing.expectEqual(login.Route.stockpile_do, routeOf("/stockpiles/do").?);
    try testing.expect(routeOf("/stockpiles/") == null);
    try testing.expect(routeOf("/stockpiles/0") == null);
    try testing.expect(routeOf("/stockpilesx") == null);
    try testing.expect(routeOf("/lists") == null);
}
