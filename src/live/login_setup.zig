//! The setup checklist's read for the home page and the account page (core 68). Its
//! functions take the login (login.zig) as `self`.
//!
//!   Both pages run the same statement (src/users/setup.zig) once their session is found.
//!   The home page keeps only the count of items done and in all, and says "Setup: 4 of 6
//!   done" while something is missing; a read that fails leaves the line out rather than
//!   the page. The account page holds the read's slot until the page is written from it,
//!   as it holds the contact email's; a read that fails answers 503, and a user Postgres no
//!   longer holds is refused (400), as the page's other reads are.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const pg_driver = @import("../pg/driver.zig");
const setup_type = @import("../users/setup.zig");
const login_contact = @import("login_contact.zig");

const setups_max = constants.login_setups_max;
const read_timeout_ns = constants.postgres_query_timeout_ns;

/// One setup read, held from its submission until the driver hands its end back and, for
/// the account page whose wait still waits, until that page is written.
pub const SetupHeld = struct {
    tag: ?u64 = null,
    /// The driver's end of the job, until the next tick takes it.
    ended: ?pg_driver.JobError!void = null,
    /// A wait answered with this read's page holds it until it is released.
    owned: bool = false,
    job: setup_type.Job = undefined,

    pub fn free(held: *const SetupHeld) bool {
        assert(held.ended == null or held.tag != null);
        assert(!(held.owned and held.tag != null));
        return held.tag == null and !held.owned;
    }
};

/// Submits the read for the wait's user: the home page once its session is found, the
/// account page once its leave is read. Without a slot or storage the home page goes on
/// without the checklist and the account page answers 503.
pub fn submitSetup(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.tag == 0 and wait.user != 0);
    assert(wait.route == .home or wait.route == .account);
    const storage = self.storage orelse return failSetup(self, index, now);
    if (storage.stopping) return failSetup(self, index, now);
    const slot = for (self.setups, 0..) |*held, at| {
        if (held.free()) break at;
    } else return failSetup(self, index, now);
    const held = &self.setups[slot];
    held.job.initIn(wait.user);
    const tag = self.nextTag(index);
    storage.submitTimed(tag, held.job.exchange(), now, read_timeout_ns) catch |err| switch (err) {
        error.QueueFull => {
            freeSetup(self, slot);
            return failSetup(self, index, now);
        },
    };
    held.tag = tag;
    wait.step = .checking;
    wait.tag = tag;
    assert(self.setups[slot].tag.? == wait.tag);
}

/// Hands the end of the read in `slot` to its wait, if it still waits. The slot is free
/// again at once unless the account page now holds it.
pub fn onSetup(self: anytype, slot: usize, now: u64) void {
    const held = &self.setups[slot];
    const tag = held.tag.?;
    const result = held.ended.?;
    assert(!held.owned);
    held.tag = null;
    held.ended = null;
    const index = self.waitOf(tag) orelse return freeSetup(self, slot);
    const wait = &self.waits[index];
    assert(wait.step == .checking);
    wait.tag = 0;
    const job = &held.job;
    const ended_well = if (result) |_| job.done and job.failure == null else |_| false;
    // Postgres down, slow or refusing: the home page goes on without the line.
    if (!ended_well) {
        freeSetup(self, slot);
        return failSetup(self, index, now);
    }
    if (wait.route == .home) {
        if (job.found()) {
            const email_on = self.settings.mail_daily_max > 0;
            wait.setup_done = job.checklist.done(email_on);
            wait.setup_total = job.checklist.total(email_on);
            wait.alerts_new = job.checklist.alerts_new;
        } else {
            // A session whose user Postgres no longer holds: the page, without the line.
            self.counts.setups_dropped += 1;
        }
        freeSetup(self, slot);
        return homeNext(self, index, now);
    }
    assert(wait.route == .account);
    // A session whose user Postgres no longer holds: nothing to show.
    if (!job.found()) {
        freeSetup(self, slot);
        return self.finish(index, .refused);
    }
    held.owned = true;
    wait.setup_slot = @intCast(slot);
    // With email on, the page shows the contact email too: one more read.
    if (self.settings.mail_daily_max > 0) return login_contact.submitContact(self, index, .read, null, now);
    self.finish(index, .account_page);
}

/// A read that couldn't be submitted or ended badly: the home page goes on without the
/// checklist, the account page answers 503.
fn failSetup(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.tag == 0 and wait.step != .answered);
    assert(wait.route == .home or wait.route == .account);
    if (wait.route == .account) return self.finish(index, .unavailable);
    self.counts.setups_dropped += 1;
    assert(wait.setup_total == 0);
    homeNext(self, index, now);
}

/// The home page's next step: its characters' read when the config names first admins,
/// so it links the admin space only for one of them, or else the page.
fn homeNext(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .home and wait.tag == 0);
    assert(wait.setup_done <= wait.setup_total);
    if (self.settings.first_admins.count == 0) return self.finish(index, .page);
    self.startListing(index, now);
}

/// The checklist the account page holds, to write it from.
pub fn checklistOf(self: anytype, slot: u8) *const setup_type.Checklist {
    const held = &self.setups[slot];
    assert(held.owned and held.tag == null);
    assert(held.job.done and held.job.failure == null);
    return &held.job.checklist;
}

/// Frees the read in `slot`, leaving none of its names behind for the next user.
pub fn freeSetup(self: anytype, slot: usize) void {
    const held = &self.setups[slot];
    assert(held.tag == null and held.ended == null);
    assert(!held.owned);
    std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
    held.* = .{};
    assert(held.free());
}

comptime {
    assert(@sizeOf(SetupHeld) <= constants.login_setup_size_max);
    assert(setups_max > 0 and setups_max <= std.math.maxInt(u8));
}
