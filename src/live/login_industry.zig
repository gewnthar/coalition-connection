//! The industry overview (industry_page.zig). Its functions take the login (login.zig) as
//! `self`.
//!
//!   `/industry` reads the session for its user and goes home without one, as My
//!   characters does, then runs one Postgres job (src/users/industry.zig) for that user, in
//!   slots of its own. The person is the session's user and every statement filters on it.
//!   Once the rows are read, the page asks the read jobs (through `ReadsHook`, as the
//!   planets page does) for each character whose skills, jobs or colonies are due, and
//!   writes what is stored at once.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const http_request = @import("http_request.zig");
const pg_driver = @import("../pg/driver.zig");
const ind = @import("../users/industry.zig");
const page = @import("industry_page.zig");
const login = @import("login.zig");

const Wait = login.Wait;
const index_mask = login.index_mask;
const list_timeout_ns = constants.postgres_query_timeout_ns;

pub const path = page.path;

/// One page's job, held from its submission until the driver hands its end back and, for
/// a wait that still waits, until its page is written.
pub const IndustryHeld = struct {
    tag: ?u64 = null,
    ended: ?pg_driver.JobError!void = null,
    owned: bool = false,
    /// Per character: a read job holds it, or it was asked for now.
    held: [ind.who_max]bool = undefined,
    /// Unix seconds when the rows were read.
    now: i64 = 0,
    job: ind.Job = undefined,

    pub fn free(held: *const IndustryHeld) bool {
        assert(held.ended == null or held.tag != null);
        assert(!(held.owned and held.tag != null));
        return held.tag == null and !held.owned;
    }
};

/// Whether `target`'s path is the page's: a question is ignored.
pub fn matches(target: []const u8) bool {
    const end = std.mem.findScalar(u8, target, '?') orelse target.len;
    const result = std.mem.eql(u8, target[0..end], path);
    assert(!result or end == path.len);
    return result;
}

/// `/industry`: the session's lookup, for its user.
pub fn startIndustry(self: anytype, index: u32, request: *const http_request.Request, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .industry and wait.step == .free);
    assert(request.method == .get or request.method == .head);
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// Submits the page's read for the session's user.
pub fn startReading(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .looking_up and wait.tag == 0);
    assert(wait.user != 0 and wait.route == .industry);
    const storage = self.storage orelse return self.finish(index, .unavailable);
    if (storage.stopping) return self.finish(index, .unavailable);
    const slot = for (self.industry, 0..) |*held, at| {
        if (held.free()) break at;
    } else return self.finish(index, .unavailable);
    const held = &self.industry[slot];
    // The person is the session's user, never a field of the request.
    held.job.init(wait.user, self.unixNow(now));
    const tag = self.nextTag(index);
    storage.submitTimed(tag, held.job.exchange(), now, list_timeout_ns) catch |err| switch (err) {
        error.QueueFull => {
            freeIndustry(self, slot);
            return self.finish(index, .unavailable);
        },
    };
    held.tag = tag;
    wait.step = .reading_industry;
    wait.tag = tag;
    assert((tag & index_mask) == index);
}

/// Hands the job in `slot` to its wait, if it still waits: the page, or a retry.
pub fn onRead(self: anytype, slot: usize, now: u64) void {
    const held = &self.industry[slot];
    const tag = held.tag.?;
    const result = held.ended.?;
    assert(!held.owned);
    const ended_well = if (result) |_| held.job.done and held.job.failure == null else |_| false;
    held.tag = null;
    held.ended = null;
    const index = self.waitOf(tag) orelse return freeIndustry(self, slot);
    const wait = &self.waits[index];
    assert(wait.step == .reading_industry and wait.route == .industry);
    wait.tag = 0;
    // Postgres down, slow or refusing: a retry may work.
    if (!ended_well) {
        freeIndustry(self, slot);
        return self.finish(index, .unavailable);
    }
    held.now = self.unixNow(now);
    askReads(self, held, wait.user);
    held.owned = true;
    wait.industry = @intCast(slot);
    self.finish(index, .industry_page);
}

/// Asks for a read job for each character whose skills, jobs or colonies are due, and notes which a job
/// holds.
fn askReads(self: anytype, held: *IndustryHeld, user: u64) void {
    assert(held.job.done and held.job.who_count <= ind.who_max);
    assert(user != 0);
    const count = held.job.who_count;
    @memset(held.held[0..count], false);
    const hook = self.reads orelse return;
    for (held.job.who[0..count], held.held[0..count]) |*who, *holds| {
        if (page.due(&held.job, who, held.now)) {
            // One that couldn't be queued is asked for the next time the page opens.
            holds.* = hook.request(hook.context, who.id, user);
        } else holds.* = hook.holds(hook.context, who.id);
    }
    assert(user <= std.math.maxInt(i64));
}

/// Frees the job in `slot`, leaving none of its rows behind.
pub fn freeIndustry(self: anytype, slot: usize) void {
    const held = &self.industry[slot];
    assert(held.tag == null and held.ended == null);
    std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
    held.* = .{};
    assert(held.free());
}

/// A written page lets go of the job in `slot`.
pub fn release(self: anytype, slot: usize) void {
    assert(self.industry[slot].owned);
    assert(self.industry[slot].tag == null);
    self.industry[slot].owned = false;
    freeIndustry(self, slot);
}

/// Renders the wait's page from the job it holds, with its headers, into the characters
/// page's buffer.
pub fn industryPage(self: anytype, wait: *const Wait, count: *u32) []const u8 {
    assert(wait.route == .industry and count.* == 1);
    const held = &self.industry[wait.industry.?];
    assert(held.owned and held.tag == null);
    self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
    count.* = 2;
    const view: page.View = .{ .now = held.now, .held = &held.held };
    return page.render(self.characters_buffer, &held.job, &view);
}

comptime {
    assert(@sizeOf(IndustryHeld) <= constants.login_industry_size_max);
    assert(constants.login_industry_max > 0 and constants.login_industry_max <= std.math.maxInt(u8));
}

const testing = std.testing;

test "industry: only the page's own path is the page's" {
    try testing.expect(matches("/industry"));
    try testing.expect(matches("/industry?x=1"));
    try testing.expect(!matches("/industry/"));
    try testing.expect(!matches("/industryx"));
    try testing.expect(!matches("/planets"));
}
