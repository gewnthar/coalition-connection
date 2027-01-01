//! The inventory page (inventory_page.zig). Its functions take the login (login.zig) as
//! `self`.
//!
//!   `/inventory` parses its question at once, reads the session for its user and goes
//!   home without one, as My characters does, then runs one Postgres job
//!   (src/users/inventory.zig) for that user, in slots of its own. The person is the
//!   session's user and every statement filters on it: another person's character, given
//!   as the one to show, gives an empty table, as one that doesn't exist does. Once the
//!   rows are read, the page asks the read jobs (through `ReadsHook`, as My characters
//!   does) for each character whose inventory is due, and writes what is stored at once.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const http_request = @import("http_request.zig");
const pg_driver = @import("../pg/driver.zig");
const inv = @import("../users/inventory.zig");
const page = @import("inventory_page.zig");
const blueprints_page = @import("blueprints_page.zig");
const login = @import("login.zig");

const Wait = login.Wait;
const index_mask = login.index_mask;
const list_timeout_ns = constants.postgres_query_timeout_ns;

pub const path = page.path;

/// One page's job, held from its submission until the driver hands its end back and, for
/// a wait that still waits, until its page is written.
pub const InventoryHeld = struct {
    tag: ?u64 = null,
    ended: ?pg_driver.JobError!void = null,
    owned: bool = false,
    /// The search broke its limits: only the characters are read.
    refused: bool = false,
    /// Per character: a read job holds it, or it was asked for now.
    held: [inv.who_max]bool = undefined,
    /// Unix seconds when the rows were read.
    now: i64 = 0,
    ask: inv.Ask = .{},
    job: inv.Job = undefined,

    pub fn free(held: *const InventoryHeld) bool {
        assert(held.ended == null or held.tag != null);
        assert(!(held.owned and held.tag != null));
        return held.tag == null and !held.owned;
    }
};

/// Whether `target`'s path is the inventory's or the blueprint library's: both read the
/// same job.
pub fn matches(target: []const u8) bool {
    const end = std.mem.findScalar(u8, target, '?') orelse target.len;
    return std.mem.eql(u8, target[0..end], path) or std.mem.eql(u8, target[0..end], blueprints_page.path);
}

/// `/inventory`: the question is parsed now into the wait; then the session's lookup, for
/// its user.
pub fn startInventory(self: anytype, index: u32, request: *const http_request.Request, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .inventory and wait.step == .free);
    assert(request.method == .get or request.method == .head);
    const end = std.mem.findScalar(u8, request.target, '?') orelse request.target.len;
    const query = if (end < request.target.len) request.target[end + 1 ..] else "";
    const blueprints = std.mem.eql(u8, request.target[0..end], blueprints_page.path);
    wait.inventory_refused = if (blueprints) blueprints_page.parseQuery(query, &wait.inventory_ask) else page.parseQuery(query, &wait.inventory_ask);
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// Submits the page's read for the session's user.
pub fn startReading(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .looking_up and wait.tag == 0);
    assert(wait.user != 0 and wait.route == .inventory);
    const storage = self.storage orelse return self.finish(index, .unavailable);
    if (storage.stopping) return self.finish(index, .unavailable);
    const slot = for (self.inventories, 0..) |*held, at| {
        if (held.free()) break at;
    } else return self.finish(index, .unavailable);
    const held = &self.inventories[slot];
    held.ask = wait.inventory_ask;
    held.refused = wait.inventory_refused;
    // The person is the session's user, never a field of the request.
    held.job.init(wait.user, &held.ask, !held.refused);
    const tag = self.nextTag(index);
    storage.submitTimed(tag, held.job.exchange(), now, list_timeout_ns) catch |err| switch (err) {
        error.QueueFull => {
            freeInventory(self, slot);
            return self.finish(index, .unavailable);
        },
    };
    held.tag = tag;
    wait.step = .reading_inventory;
    wait.tag = tag;
    assert((tag & index_mask) == index);
}

/// Hands the job in `slot` to its wait, if it still waits: the page, or a retry.
pub fn onRead(self: anytype, slot: usize, now: u64) void {
    const held = &self.inventories[slot];
    const tag = held.tag.?;
    const result = held.ended.?;
    assert(!held.owned);
    const ended_well = if (result) |_| held.job.done and held.job.failure == null else |_| false;
    held.tag = null;
    held.ended = null;
    const index = self.waitOf(tag) orelse return freeInventory(self, slot);
    const wait = &self.waits[index];
    assert(wait.step == .reading_inventory and wait.route == .inventory);
    wait.tag = 0;
    // Postgres down, slow or refusing: a retry may work.
    if (!ended_well) {
        freeInventory(self, slot);
        return self.finish(index, .unavailable);
    }
    held.now = self.unixNow(now);
    askReads(self, held, wait.user);
    held.owned = true;
    wait.inventory = @intCast(slot);
    self.finish(index, .inventory_page);
}

/// Asks for a read job for each character whose inventory is due, and notes which a job
/// holds.
fn askReads(self: anytype, held: *InventoryHeld, user: u64) void {
    assert(held.job.done and held.job.who_count <= inv.who_max);
    assert(user != 0);
    const count = held.job.who_count;
    @memset(held.held[0..count], false);
    const hook = self.reads orelse return;
    for (held.job.who[0..count], held.held[0..count]) |*who, *holds| {
        if (page.due(who, held.now)) {
            // One that couldn't be queued is asked for the next time the page opens.
            holds.* = hook.request(hook.context, who.id, user);
        } else holds.* = hook.holds(hook.context, who.id);
    }
    assert(user <= std.math.maxInt(i64));
}

/// Frees the job in `slot`, leaving none of its rows behind.
pub fn freeInventory(self: anytype, slot: usize) void {
    const held = &self.inventories[slot];
    assert(held.tag == null and held.ended == null);
    std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
    std.crypto.secureZero(u8, std.mem.asBytes(&held.ask));
    held.* = .{};
    assert(held.free());
}

/// Renders the wait's page from the job it holds, with its headers, into the characters
/// page's buffer.
pub fn inventoryPage(self: anytype, wait: *const Wait, count: *u32) []const u8 {
    assert(wait.route == .inventory and count.* == 1);
    const held = &self.inventories[wait.inventory.?];
    assert(held.owned and held.tag == null);
    self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
    count.* = 2;
    const view: page.View = .{ .now = held.now, .held = &held.held, .refused = held.refused };
    if (held.ask.page == .blueprints) return blueprints_page.render(self.characters_buffer, &held.job, &held.ask, &view);
    return page.render(self.characters_buffer, &held.job, &held.ask, &view);
}

comptime {
    assert(@sizeOf(InventoryHeld) <= constants.login_inventory_size_max);
    assert(constants.login_inventories_max > 0 and constants.login_inventories_max <= std.math.maxInt(u8));
}

const testing = std.testing;

test "inventory: only the page's own path is the page's" {
    try testing.expect(matches("/inventory"));
    try testing.expect(matches("/inventory?q=ore&start=500"));
    try testing.expect(!matches("/inventory/"));
    try testing.expect(!matches("/inventoryx"));
    try testing.expect(matches("/blueprints?filter=copies"));
    try testing.expect(!matches("/blueprints/"));
    try testing.expect(!matches("/my-characters"));
}
