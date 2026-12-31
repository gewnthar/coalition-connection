//! The contracts and corporation projects pages (contracts_page.zig). Its functions take
//! the login (login.zig) as `self`.
//!
//!   `/contracts` and `/projects` read the session for its user and go home without one,
//!   as My characters does, then run one Postgres job (src/users/contracts.zig) for that
//!   user, in slots of their own. The person is the session's user and every statement
//!   filters on it. Nothing is read from EVE here: the alerts' reads keep the lists.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const http_request = @import("http_request.zig");
const pg_driver = @import("../pg/driver.zig");
const ct = @import("../users/contracts.zig");
const page = @import("contracts_page.zig");
const login = @import("login.zig");

const Wait = login.Wait;
const index_mask = login.index_mask;
const list_timeout_ns = constants.postgres_query_timeout_ns;

/// One page's job, held from its submission until the driver hands its end back and, for
/// a wait that still waits, until its page is written.
pub const ContractsHeld = struct {
    tag: ?u64 = null,
    ended: ?pg_driver.JobError!void = null,
    owned: bool = false,
    /// Unix seconds when the rows were read.
    now: i64 = 0,
    job: ct.Job = undefined,

    pub fn free(held: *const ContractsHeld) bool {
        assert(held.ended == null or held.tag != null);
        assert(!(held.owned and held.tag != null));
        return held.tag == null and !held.owned;
    }
};

/// The page `target` names, or null for another path: a question is ignored.
pub fn kindOf(target: []const u8) ?ct.Kind {
    const end = std.mem.findScalar(u8, target, '?') orelse target.len;
    const at = target[0..end];
    const result: ?ct.Kind = if (std.mem.eql(u8, at, page.path)) .contracts else if (std.mem.eql(u8, at, page.projects_path)) .projects else null;
    assert(result == null or end == page.path.len or end == page.projects_path.len);
    return result;
}

pub fn matches(target: []const u8) bool {
    assert(target.len > 0);
    return kindOf(target) != null;
}

/// `/contracts` or `/projects`: the question, then the session's lookup for its user.
pub fn startContracts(self: anytype, index: u32, request: *const http_request.Request, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .contracts and wait.step == .free);
    assert(request.method == .get or request.method == .head);
    const kind = kindOf(request.target).?;
    const question = std.mem.findScalar(u8, request.target, '?');
    page.parseQuery(if (question) |at| request.target[at + 1 ..] else "", &wait.contracts_ask);
    wait.contracts_ask.kind = kind;
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// Submits the page's read for the session's user.
pub fn startReading(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .looking_up and wait.tag == 0);
    assert(wait.user != 0 and wait.route == .contracts);
    const storage = self.storage orelse return self.finish(index, .unavailable);
    if (storage.stopping) return self.finish(index, .unavailable);
    const slot = for (self.contracts, 0..) |*held, at| {
        if (held.free()) break at;
    } else return self.finish(index, .unavailable);
    const held = &self.contracts[slot];
    // The person is the session's user, never a field of the request.
    held.job.init(wait.user, &wait.contracts_ask);
    const tag = self.nextTag(index);
    storage.submitTimed(tag, held.job.exchange(), now, list_timeout_ns) catch |err| switch (err) {
        error.QueueFull => {
            freeContracts(self, slot);
            return self.finish(index, .unavailable);
        },
    };
    held.tag = tag;
    wait.step = .reading_contracts;
    wait.tag = tag;
    assert((tag & index_mask) == index);
}

/// Hands the job in `slot` to its wait, if it still waits: the page, or a retry.
pub fn onRead(self: anytype, slot: usize, now: u64) void {
    const held = &self.contracts[slot];
    const tag = held.tag.?;
    const result = held.ended.?;
    assert(!held.owned);
    const ended_well = if (result) |_| held.job.done and held.job.failure == null else |_| false;
    held.tag = null;
    held.ended = null;
    const index = self.waitOf(tag) orelse return freeContracts(self, slot);
    const wait = &self.waits[index];
    assert(wait.step == .reading_contracts and wait.route == .contracts);
    wait.tag = 0;
    // Postgres down, slow or refusing: a retry may work.
    if (!ended_well) {
        freeContracts(self, slot);
        return self.finish(index, .unavailable);
    }
    held.now = self.unixNow(now);
    held.owned = true;
    wait.contracts = @intCast(slot);
    self.finish(index, .contracts_page);
}

/// Frees the job in `slot`, leaving none of its rows behind.
pub fn freeContracts(self: anytype, slot: usize) void {
    const held = &self.contracts[slot];
    assert(held.tag == null and held.ended == null);
    std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
    held.* = .{};
    assert(held.free());
}

/// A written page lets go of the job in `slot`.
pub fn release(self: anytype, slot: usize) void {
    assert(self.contracts[slot].owned);
    assert(self.contracts[slot].tag == null);
    self.contracts[slot].owned = false;
    freeContracts(self, slot);
}

/// Renders the wait's page from the job it holds, with its headers, into the characters
/// page's buffer.
pub fn contractsPage(self: anytype, wait: *const Wait, count: *u32) []const u8 {
    assert(wait.route == .contracts and count.* == 1);
    const held = &self.contracts[wait.contracts.?];
    assert(held.owned and held.tag == null);
    self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
    count.* = 2;
    return page.render(self.characters_buffer, &held.job, held.now);
}

comptime {
    assert(@sizeOf(ContractsHeld) <= constants.login_contracts_size_max);
    assert(constants.login_contracts_max > 0 and constants.login_contracts_max <= std.math.maxInt(u8));
}

const testing = std.testing;

test "contracts: only the pages' own paths are theirs" {
    try testing.expectEqual(ct.Kind.contracts, kindOf("/contracts").?);
    try testing.expectEqual(ct.Kind.contracts, kindOf("/contracts?type=courier").?);
    try testing.expectEqual(ct.Kind.projects, kindOf("/projects").?);
    try testing.expect(!matches("/contracts/"));
    try testing.expect(!matches("/projectsx"));
    try testing.expect(!matches("/dens"));
}
