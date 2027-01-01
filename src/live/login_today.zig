//! What needs the pilot now, on the front page (today_list.zig). Its functions take the
//! login (login.zig) as `self`.
//!
//!   Once the home page's session and setup checklist are read (login_setup.zig), one
//!   Postgres job (src/users/today.zig) reads the list for the session's user, in slots
//!   of its own. A read that can't be submitted, or ends badly, leaves the list out
//!   rather than the page: the page says it couldn't be read. Then, as before, the admin
//!   link's characters when the config names first admins, or else the page.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const pg_driver = @import("../pg/driver.zig");
const today = @import("../users/today.zig");
const login = @import("login.zig");

const index_mask = login.index_mask;
const read_timeout_ns = constants.postgres_query_timeout_ns;

/// One list's job, held from its submission until the driver hands its end back and, for
/// a home page that still waits, until the page is written.
pub const TodayHeld = struct {
    tag: ?u64 = null,
    ended: ?pg_driver.JobError!void = null,
    owned: bool = false,
    job: today.Job = undefined,

    pub fn free(held: *const TodayHeld) bool {
        assert(held.ended == null or held.tag != null);
        assert(!(held.owned and held.tag != null));
        return held.tag == null and !held.owned;
    }
};

/// Submits the list's read for the home page's user; without a slot or storage the page
/// goes on without it.
pub fn submitToday(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .home and wait.tag == 0);
    assert(wait.user != 0 and wait.today == null);
    const storage = self.storage orelse return dropToday(self, index, now);
    if (storage.stopping) return dropToday(self, index, now);
    const slot = for (self.today, 0..) |*held, at| {
        if (held.free()) break at;
    } else return dropToday(self, index, now);
    const held = &self.today[slot];
    // The person is the session's user, never a field of the request.
    held.job.init(wait.user, self.unixNow(now));
    const tag = self.nextTag(index);
    storage.submitTimed(tag, held.job.exchange(), now, read_timeout_ns) catch |err| switch (err) {
        error.QueueFull => {
            freeToday(self, slot);
            return dropToday(self, index, now);
        },
    };
    held.tag = tag;
    wait.step = .reading_today;
    wait.tag = tag;
    assert((tag & index_mask) == index);
}

/// Hands the read in `slot` to its home page, if it still waits, which holds it until
/// the page is written.
pub fn onToday(self: anytype, slot: usize, now: u64) void {
    const held = &self.today[slot];
    const tag = held.tag.?;
    const result = held.ended.?;
    assert(!held.owned);
    const ended_well = if (result) |_| held.job.done and held.job.failure == null else |_| false;
    held.tag = null;
    held.ended = null;
    const index = self.waitOf(tag) orelse return freeToday(self, slot);
    const wait = &self.waits[index];
    assert(wait.step == .reading_today and wait.route == .home);
    wait.tag = 0;
    // Postgres down, slow or refusing: the page goes on without the list.
    if (!ended_well) {
        freeToday(self, slot);
        return dropToday(self, index, now);
    }
    held.owned = true;
    wait.today = @intCast(slot);
    homeLast(self, index, now);
}

/// A read that couldn't be submitted or ended badly: the page, without the list.
fn dropToday(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.tag == 0 and wait.step != .answered);
    assert(wait.today == null);
    self.counts.today_dropped += 1;
    homeLast(self, index, now);
}

/// The home page's last step: its characters' read when the config names first admins,
/// so it links the admin space only for one of them, or else the page.
fn homeLast(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .home and wait.tag == 0);
    assert(wait.setup_done <= wait.setup_total);
    if (self.settings.first_admins.count == 0) return self.finish(index, .page);
    self.startListing(index, now);
}

/// The list the home page holds, to write it from.
pub fn jobOf(self: anytype, slot: u8) *const today.Job {
    const held = &self.today[slot];
    assert(held.owned and held.tag == null);
    assert(held.job.done and held.job.failure == null);
    return &held.job;
}

/// Frees the read in `slot`, leaving none of its rows behind for the next user.
pub fn freeToday(self: anytype, slot: usize) void {
    const held = &self.today[slot];
    assert(held.tag == null and held.ended == null);
    assert(!held.owned);
    std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
    held.* = .{};
    assert(held.free());
}

/// A written page lets go of the read in `slot`.
pub fn release(self: anytype, slot: usize) void {
    assert(self.today[slot].owned);
    assert(self.today[slot].tag == null);
    self.today[slot].owned = false;
    freeToday(self, slot);
}

comptime {
    assert(@sizeOf(TodayHeld) <= constants.login_today_size_max);
    assert(constants.login_today_max > 0 and constants.login_today_max <= std.math.maxInt(u8));
}
