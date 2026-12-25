//! The notifications page and its two forms (notifications_page.zig). Its functions take
//! the login (login.zig) as `self`.
//!
//!   `/notifications` reads the session for its user and goes home without one, then runs
//!   one Postgres job (src/users/notifications.zig) for that user, in slots of its own, and
//!   writes the page from it; opening it changes nothing. `/notifications/seen` (posted
//!   with `up_to=<id>`) and `/notifications/kinds` (posted with a `kind=<n>` for each box
//!   ticked, and an `email=<n>` for each "also by email", taken only while the site sends
//!   email; otherwise the stored email choices stay as they are) get the checks the other forms have: refused unless the Origin is the site's,
//!   400 for a body the page doesn't send, home without a session; then one statement for
//!   the session's user, and back to the page. The person is always the session's user,
//!   never a field of the request.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const http_request = @import("http_request.zig");
const pg_driver = @import("../pg/driver.zig");
const notes = @import("../users/notifications.zig");
const page = @import("notifications_page.zig");
const login = @import("login.zig");
const alert_kinds = @import("../alerts/kinds.zig");

const Wait = login.Wait;
const index_mask = login.index_mask;
const timeout_ns = constants.postgres_query_timeout_ns;

pub const path = page.path;
pub const seen_path = page.seen_path;
pub const kinds_path = page.kinds_path;

/// One job, held from its submission until the driver hands its end back and, for a page
/// that still waits, until it is written.
pub const NoteHeld = struct {
    tag: ?u64 = null,
    ended: ?pg_driver.JobError!void = null,
    owned: bool = false,
    job: notes.Job = undefined,

    pub fn free(held: *const NoteHeld) bool {
        assert(held.ended == null or held.tag != null);
        assert(!(held.owned and held.tag != null));
        return held.tag == null and !held.owned;
    }
};

/// The page's own path, with no query.
pub fn matches(target: []const u8) bool {
    const end = std.mem.findScalar(u8, target, '?') orelse target.len;
    assert(end <= target.len);
    return std.mem.eql(u8, target[0..end], path);
}

/// `/notifications`, or one of its forms: a form's body is checked now; then the session's
/// lookup, for its user.
pub fn startNotes(self: anytype, index: u32, request: *const http_request.Request, body: []const u8, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .free);
    assert(wait.route == .notifications or wait.route == .notifications_seen or wait.route == .notifications_kinds);
    if (wait.route != .notifications) {
        if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
        if (wait.route == .notifications_seen) {
            wait.alerts_up_to = page.upToOfForm(body) orelse return self.settle(wait, .refused);
        } else {
            const choice = page.kindsOfForm(body) orelse return self.settle(wait, .refused);
            wait.alert_kinds = choice.set;
            wait.alert_emails = choice.emailed;
        }
    }
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// Submits the job for the session's user.
pub fn startJob(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .looking_up and wait.tag == 0);
    assert(wait.user != 0);
    const storage = self.storage orelse return self.finish(index, .unavailable);
    if (storage.stopping) return self.finish(index, .unavailable);
    const slot = for (self.notes, 0..) |*held, at| {
        if (held.free()) break at;
    } else return self.finish(index, .unavailable);
    const held = &self.notes[slot];
    const action: notes.Action = switch (wait.route) {
        .notifications => .read,
        .notifications_seen => .seen,
        .notifications_kinds => .choose,
        else => unreachable, // `onUserLookup` starts a job only for these.
    };
    // The person is the session's user, never a field of the request.
    // A site that sends no email shows no such boxes: the stored choices stay.
    const emailed: ?alert_kinds.Set = if (self.settings.mail_daily_max == 0) null else wait.alert_emails;
    held.job.init(wait.user, action, wait.alert_kinds, emailed, wait.alerts_up_to);
    const tag = self.nextTag(index);
    storage.submitTimed(tag, held.job.exchange(), now, timeout_ns) catch |err| switch (err) {
        error.QueueFull => {
            freeNote(self, slot);
            return self.finish(index, .unavailable);
        },
    };
    held.tag = tag;
    wait.step = .noting;
    wait.tag = tag;
    assert((tag & index_mask) == index);
}

/// Hands the job in `slot` to its wait, if it still waits: the page, back to it after a
/// form, or a retry.
pub fn onNoted(self: anytype, slot: usize, now: u64) void {
    const held = &self.notes[slot];
    const tag = held.tag.?;
    assert(!held.owned and held.ended != null);
    const ended_well = if (held.ended.?) |_| held.job.done and held.job.failure == null else |_| false;
    held.tag = null;
    held.ended = null;
    _ = now;
    const index = self.waitOf(tag) orelse return freeNote(self, slot);
    const wait = &self.waits[index];
    assert(wait.step == .noting);
    wait.tag = 0;
    // Postgres down, slow or refusing: a retry may work.
    if (!ended_well) {
        freeNote(self, slot);
        return self.finish(index, .unavailable);
    }
    if (held.job.action != .read) {
        // A mark naming no alert of theirs changed nothing: the page shows as it was.
        freeNote(self, slot);
        return self.finish(index, .see_notifications);
    }
    held.owned = true;
    wait.note = @intCast(slot);
    self.finish(index, .notes_page);
}

/// Frees the job in `slot`, leaving none of its rows behind.
pub fn freeNote(self: anytype, slot: usize) void {
    const held = &self.notes[slot];
    assert(held.tag == null and held.ended == null);
    std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
    held.* = .{};
    assert(held.free());
}

/// Renders the wait's page from the job it holds, with its headers, into the characters
/// page's buffer.
pub fn notesPage(self: anytype, wait: *const Wait, count: *u32) []const u8 {
    assert(wait.answer == .notes_page and count.* == 1);
    const held = &self.notes[wait.note.?];
    assert(held.owned and held.tag == null);
    self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
    count.* = 2;
    return page.render(self.characters_buffer, &held.job, self.settings.mail_daily_max != 0);
}

comptime {
    assert(@sizeOf(NoteHeld) <= constants.login_note_size_max);
    assert(constants.login_notes_max > 0 and constants.login_notes_max <= std.math.maxInt(u8));
}

const testing = std.testing;

test "notifications: only the page's own path is the page's" {
    try testing.expect(matches("/notifications"));
    try testing.expect(matches("/notifications?x=1"));
    try testing.expect(!matches("/notifications/"));
    try testing.expect(!matches("/notificationsx"));
    try testing.expect(!matches(seen_path));
}
