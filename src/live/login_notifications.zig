//! The notifications page and its two forms (notifications_page.zig). Its functions take
//! the login (login.zig) as `self`.
//!
//!   `/notifications` reads the session for its user and goes home without one, then runs
//!   one Postgres job (src/users/notifications.zig) for that user, in slots of its own, and
//!   writes the page from it; opening it changes nothing. `/notifications/seen` (posted
//!   with `up_to=<id>`) and `/notifications/kinds` (posted with a `kind=<n>` for each box
//!   ticked, and an `email=<n>` for each "also by email", taken only while the site sends
//!   email; otherwise the stored email choices stay as they are, and a `discord=<n>` for
//!   each "also to Discord") and `/notifications/discord` (posted with `action=set` and a
//!   `webhook`, `action=test` or `action=remove`) get the checks the other forms have:
//!   refused unless the Origin is the site's,
//!   400 for a body the page doesn't send, home without a session; then one statement for
//!   the session's user, and back to the page. A webhook that isn't Discord's goes back to
//!   the page with a note of what one looks like; one that is is sealed for the session's
//!   user before its statement, and its plaintext wiped with the wait. The person is always the session's user,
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
const alert_hook = @import("../alerts/hook.zig");
const form = @import("form.zig");
const tokens = @import("../tokens/root.zig");

const Wait = login.Wait;
const index_mask = login.index_mask;
const timeout_ns = constants.postgres_query_timeout_ns;

pub const path = page.path;
pub const seen_path = page.seen_path;
pub const kinds_path = page.kinds_path;
pub const hook_path = page.hook_path;
pub const refused_path = page.path ++ "?" ++ page.refused_query;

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
    assert(wait.route == .notifications or wait.route == .notifications_seen or wait.route == .notifications_kinds or
        wait.route == .notifications_hook);
    if (wait.route == .notifications) {
        wait.alert_hook_refused = page.refusedOfTarget(request.target);
    } else {
        if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
        switch (wait.route) {
            .notifications_seen => wait.alerts_up_to = page.upToOfForm(body) orelse return self.settle(wait, .refused),
            .notifications_kinds => {
                const choice = page.kindsOfForm(body) orelse return self.settle(wait, .refused);
                wait.alert_kinds = choice.set;
                wait.alert_emails = choice.emailed;
                wait.alert_discord = choice.discord;
            },
            .notifications_hook => {
                wait.alert_hook_change = hookOfForm(body, &wait.alert_hook) catch |err| switch (err) {
                    error.FieldInvalid => return self.settle(wait, .refused),
                    error.WebhookInvalid => return self.settle(wait, .see_notifications_refused),
                };
            },
            else => unreachable,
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
        .notifications_hook => .hook,
        else => unreachable, // `onUserLookup` starts a job only for these.
    };
    // The person is the session's user, never a field of the request.
    // A site that sends no email shows no such boxes: the stored choices stay.
    const emailed: ?alert_kinds.Set = if (self.settings.mail_daily_max == 0) null else wait.alert_emails;
    held.job.init(wait.user, action, wait.alert_kinds, emailed, wait.alert_discord, wait.alerts_up_to);
    if (action == .hook) {
        // The webhook is sealed for the session's user now, and its plaintext wiped.
        defer wait.alert_hook.wipe();
        sealHook(self, &held.job, wait) catch {
            freeNote(self, slot);
            return self.finish(index, .unavailable);
        };
    }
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

const HookFormError = error{
    /// Not one of the forms the page sends.
    FieldInvalid,
    /// A webhook address that isn't Discord's.
    WebhookInvalid,
};

/// A webhook form's body: "action=set&webhook=<address>", "action=test" or "action=remove".
/// A set's webhook is checked now, into `webhook`.
fn hookOfForm(body: []const u8, webhook: *alert_hook.Webhook) HookFormError!alert_hook.Change {
    assert(body.len <= constants.http_request_size_max);
    webhook.wipe();
    const action = (form.value(body, "action") catch return error.FieldInvalid) orelse return error.FieldInvalid;
    if (std.mem.eql(u8, action, "test")) return .test_post;
    if (std.mem.eql(u8, action, "remove")) return .remove;
    if (!std.mem.eql(u8, action, "set")) return error.FieldInvalid;
    const encoded = (form.value(body, "webhook") catch return error.FieldInvalid) orelse return error.FieldInvalid;
    var buffer: [alert_hook.url_size_max]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    const text = form.decode(encoded, &buffer) catch return error.WebhookInvalid;
    try alert_hook.parseWebhook(text, webhook);
    assert(webhook.len > 0);
    return .set;
}

/// Gives the job its change, with the webhook sealed for the session's user when it sets
/// one.
fn sealHook(self: anytype, job: *notes.Job, wait: *const Wait) error{SealFailed}!void {
    assert(job.action == .hook and wait.user != 0);
    job.hook_change = wait.alert_hook_change;
    if (wait.alert_hook_change != .set) return;
    const token_keys = self.token_keys orelse return error.SealFailed;
    var sealed: tokens.Sealed = undefined;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&sealed));
    alert_hook.sealWebhook(@TypeOf(self.*).Io, self.io, token_keys, wait.user, &wait.alert_hook, &sealed) catch return error.SealFailed;
    job.sealed_hook = .fromSealed(&sealed);
    assert(job.sealed_hook.len == wait.alert_hook.len);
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
    return page.render(self.characters_buffer, &held.job, self.settings.mail_daily_max != 0, wait.alert_hook_refused);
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
    try testing.expect(matches(refused_path));
}

test "notifications: a webhook form takes only what the page sends" {
    var webhook: alert_hook.Webhook = .{};
    try testing.expectEqual(alert_hook.Change.test_post, try hookOfForm("action=test", &webhook));
    try testing.expectEqual(alert_hook.Change.remove, try hookOfForm("action=remove", &webhook));
    const set = try hookOfForm("action=set&webhook=https%3A%2F%2Fdiscord.com%2Fapi%2Fwebhooks%2F123456789012345678%2Ftok", &webhook);
    try testing.expectEqual(alert_hook.Change.set, set);
    try testing.expectEqualStrings("123456789012345678/tok", webhook.slice());
    try testing.expectError(error.WebhookInvalid, hookOfForm("action=set&webhook=https%3A%2F%2Fevil.com%2Fapi%2Fwebhooks%2F123456789012345678%2Ftok", &webhook));
    try testing.expectEqual(@as(u8, 0), webhook.len);
    try testing.expectError(error.FieldInvalid, hookOfForm("action=set", &webhook));
    try testing.expectError(error.FieldInvalid, hookOfForm("action=post", &webhook));
    try testing.expectError(error.FieldInvalid, hookOfForm("", &webhook));
}
