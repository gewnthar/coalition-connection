//! The account page, its settings and the leave of absence. Their functions take the
//! login (login.zig) as `self`.
//!
//!   `/account` is the pilot's timezone and availability (core 62, src/live/account_page.zig):
//!   like the characters page it reads the session for its user and goes home without
//!   one, then runs one Postgres job (src/users/account.zig) that reads the settings, and
//!   writes the page from them: what is saved, this week's windows in EVE time as of the
//!   moment the job ended, and the form. The home page links to it. A user Postgres no
//!   longer holds is refused (400). `/account/save` takes only a POST, from that form:
//!   refused 403 unless its Origin is the site's, then 400 unless the form is one the
//!   page's rules take; after the session's lookup, its job saves both settings (400 for a
//!   user Postgres doesn't hold), and the browser goes back to the account page (303).
//!   The account page also reads the pilot's leave of absence (core 63, src/users/leave.zig)
//!   in a second job and shows it with the leave form (src/live/leave_form.zig).
//!   `/account/leave` takes only a POST from that form, checked the same way: "end" clears
//!   the leave in one job; a save first reads the settings, works out the leave's instants
//!   from its days in the saved timezone (400 when its first day is past or too far ahead),
//!   then saves it. A stored leave the app refuses shows the page without it. Either way the browser goes back to the account page (303).

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const http_request = @import("http_request.zig");
const pg_driver = @import("../pg/driver.zig");
const account_type = @import("../users/account.zig");
const account_page = @import("account_page.zig");
const leave_type = @import("../users/leave.zig");
const leave_form = @import("leave_form.zig");
const contact_type = @import("../users/contact.zig");
const contact_page = @import("contact_page.zig");
const accounts_max = constants.login_accounts_max;
const save_account_path = account_page.save_path;
const save_leave_path = leave_form.save_path;
const list_timeout_ns = constants.postgres_query_timeout_ns;
const login = @import("login.zig");
const login_admin = @import("login_admin.zig");
const login_characters = @import("login_characters.zig");
const login_contact = @import("login_contact.zig");
const login_setup = @import("login_setup.zig");

const Wait = login.Wait;
const account_path = login.account_path;
const characters_page_size_max = login_characters.characters_page_size_max;

/// The account page's jobs: a user's settings, or their leave of absence.
const AccountJob = union(enum) {
    settings: account_type.Job,
    leave: leave_type.Job,
};

/// One read or save of a user's settings or leave, held from its job's submission until
/// the driver hands its end back and the login's next tick takes it, even when its wait has
/// ended since. A read's wait copies what it read out, so the slot is free again at once.
pub const AccountHeld = struct {
    tag: ?u64 = null,
    /// The driver's end of the job, until the next tick takes it.
    ended: ?pg_driver.JobError!void = null,
    job: AccountJob = undefined,
};

/// `/account/save`, posted from the account page: refused unless the Origin is the
/// site's, 400 for a form the page's rules refuse (account_page.zig), or else the
/// session's lookup, for its user.
pub fn startSaveAccount(self: anytype, index: u32, request: *const http_request.Request, body: []const u8, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .save_account and wait.step == .free);
    assert(request.method == .post);
    if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
    wait.account = account_page.parseForm(body) catch return self.settle(wait, .refused);
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// `/account/leave`, posted from the account page's leave section: refused unless the
/// Origin is the site's, 400 for a form the section's rules refuse (leave_form.zig),
/// or else the session's lookup, for its user.
pub fn startSaveLeave(self: anytype, index: u32, request: *const http_request.Request, body: []const u8, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .save_leave and wait.step == .free);
    assert(request.method == .post);
    if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
    wait.leave_form = leave_form.parseForm(body) catch return self.settle(wait, .refused);
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// Submits the wait's first job: the account page reads the settings, then the leave;
/// a settings save saves them; a leave save reads the settings for their timezone,
/// then saves the leave; ending a leave saves none.
pub fn startAccounting(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .looking_up and wait.tag == 0);
    assert(wait.user != 0);
    const job: AccountJob = switch (wait.route) {
        .account => .{ .settings = .initRead(wait.user) },
        .save_account => .{ .settings = .initSave(wait.user, &wait.account) },
        .save_leave => switch (wait.leave_form) {
            .end => .{ .leave = .initSave(wait.user, null) },
            .save => .{ .settings = .initRead(wait.user) },
        },
        // `onUserLookup` starts accounting only for the three routes above.
        .login, .callback, .home, .logout, .characters, .choose_main, .remove_character, .label_character, .admin, .admin_form, .groups, .group_change => unreachable,
        .choose_features, .remove_access, .plan_add, .plan_remove => unreachable,
        .set_contact, .remove_contact, .confirm_page, .confirm_contact, .privacy, .set_choices, .unsubscribe => unreachable,
        .my_characters, .inventory, .colonies, .dens, .fleets, .fleet_do, .fleet_join, .contracts, .industry, .build, .planets, .notifications, .notifications_seen, .notifications_kinds, .notifications_hook => unreachable,
        .shopping_lists, .shopping_list, .shopping_do, .stockpiles, .stockpile, .stockpile_do => unreachable,
    };
    submitAccount(self, index, &job, now);
    assert(wait.step == .accounting or wait.step == .answered);
}

/// Submits `job` for the wait at `index` from a free account slot, or answers 503.
pub fn submitAccount(self: anytype, index: u32, job: *const AccountJob, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.tag == 0 and wait.user != 0);
    assert(wait.step == .looking_up or wait.step == .accounting or wait.step == .listing);
    const storage = self.storage orelse return self.finish(index, .unavailable);
    if (storage.stopping) return self.finish(index, .unavailable);
    const slot = for (self.accounts, 0..) |held, at| {
        if (held.tag == null) break at;
    } else return self.finish(index, .unavailable);
    const held = &self.accounts[slot];
    held.job = job.*;
    const exchange = switch (held.job) {
        inline else => |*inner| inner.exchange(),
    };
    const tag = self.nextTag(index);
    storage.submitTimed(tag, exchange, now, list_timeout_ns) catch |err| switch (err) {
        error.QueueFull => {
            std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
            return self.finish(index, .unavailable);
        },
    };
    held.tag = tag;
    wait.step = .accounting;
    wait.tag = tag;
    assert(held.ended == null);
}

/// Hands the end of the job in `slot` to its wait, if it still waits. The slot is
/// free at once: the job is copied out and the slot wiped.
pub fn onAccounted(self: anytype, slot: usize, now: u64) void {
    const held = &self.accounts[slot];
    const tag = held.tag.?;
    const result = held.ended.?;
    var job = held.job;
    // The copy is wiped as the slot is, once its wait has taken what it needs.
    defer std.crypto.secureZero(u8, std.mem.asBytes(&job));
    // Wiped rather than left undefined: the next user's job starts from zeros.
    std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
    held.tag = null;
    held.ended = null;
    const index = self.waitOf(tag) orelse return;
    const wait = &self.waits[index];
    assert(wait.step == .accounting);
    wait.tag = 0;
    switch (job) {
        .settings => |*settings| onSettings(self, index, settings, result, now),
        .leave => |*leave| onLeave(self, index, leave, result, now),
    }
    assert(wait.step == .accounting or wait.step == .auditing or wait.step == .contacting or wait.step == .checking or
        wait.step == .answered);
}

/// A settings job's end: the account page goes on to read the leave, a settings save
/// goes back to the page, and a leave save turns its days into the leave it saves in
/// the timezone read (400 when the days no longer fit the rules); a refusal for a user
/// Postgres doesn't hold, or a retry.
pub fn onSettings(self: anytype, index: u32, job: *const account_type.Job, result: pg_driver.JobError!void, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .accounting and wait.tag == 0);
    assert((job.action == .save) == (wait.route == .save_account));
    const ended_well = if (result) |_| job.failure == null else |_| false;
    if (result) |_| assert(job.done or job.failure != null) else |_| {}
    // Postgres down, slow or refusing: a retry may work.
    if (!ended_well) return self.finish(index, .unavailable);
    // A session whose user Postgres no longer holds: nothing to show or save.
    if (!job.found()) return self.finish(index, .refused);
    if (job.action == .save) return self.finish(index, .see_account);
    wait.account = job.settings;
    if (wait.route == .account) return submitAccount(self, index, &.{ .leave = .initRead(wait.user) }, now);
    if (wait.route == .admin) return login_admin.submitView(self, index, .audit, now);
    assert(wait.route == .save_leave and wait.leave_form == .save);
    const set = leave_form.leaveIn(&wait.leave_form.save, wait.account.timezone.slice(), self.unixNow(now)) catch |err| switch (err) {
        // Days the pilot's today or the storage's bounds rule out: the form's fault.
        error.StartPast, error.StartTooLate, error.LeaveTimeInvalid, error.LeaveEndsBeforeStart, error.LeaveTooLong, error.LeaveOver => return self.finish(index, .refused),
        // The saved form's note was checked when it was parsed.
        error.NoteNotUtf8, error.NoteTooLong, error.NoteCharacterRefused => unreachable,
        // A zone or a time the converter can't take: the server's fault.
        error.ZoneUnknown, error.TimeOutOfRange, error.WindowChangesTooMany => return self.finish(index, .unavailable),
        else => return self.finish(index, .unavailable),
    };
    submitAccount(self, index, &.{ .leave = .initSave(wait.user, &set) }, now);
}

/// A leave job's end: the account page with the settings and leave read, the page
/// again after a save, a refusal for a user Postgres doesn't hold, or a retry.
pub fn onLeave(self: anytype, index: u32, job: *const leave_type.Job, result: pg_driver.JobError!void, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .accounting and wait.tag == 0);
    assert((job.action == .read) == (wait.route == .account));
    const ended_well = if (result) |_| job.failure == null else |_| false;
    if (result) |_| assert(job.done or job.failure != null) else |_| {}
    // A stored leave the app refuses still shows the page, without it, so the pilot can
    // reach the form that replaces it.
    // The job names its own failure, whether or not the driver's end is an error.
    const unreadable = if (job.failure) |err| err == error.LeaveInvalid else false;
    if (!ended_well and !unreadable) return self.finish(index, .unavailable);
    if (!unreadable and !job.found()) return self.finish(index, .refused);
    if (job.action == .save) return self.finish(index, .see_account);
    wait.leave = if (unreadable) null else job.leave;
    wait.unix_now = self.unixNow(now);
    // The setup checklist next, then, with email on, the contact email (login_setup.zig).
    login_setup.submitSetup(self, index, now);
}

/// Renders the account page for the wait from the settings it holds, with its headers,
/// into the characters page's buffer.
pub fn accountPage(self: anytype, wait: *const Wait, count: *u32) []const u8 {
    assert(wait.route == .account and count.* == 1);
    assert(wait.unix_now != 0);
    self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
    count.* = 2;
    // The page's fixed parts and every value at its longest fit (`page_size_max`).
    const set: ?*const leave_type.Leave = if (wait.leave) |*current| current else null;
    var confirmed: contact_type.Address = .{};
    var pending: contact_type.Address = .{};
    defer confirmed.wipe();
    defer pending.wipe();
    var view: contact_page.View = .{};
    const shown: ?*const contact_page.View = if (wait.contact_slot) |slot| shown: {
        login_contact.contactView(self, &self.contacts[slot].job, wait.user, &confirmed, &pending, &view);
        break :shown &view;
    } else null;
    // The checklist's slot is held until the page is written (login_setup.zig).
    const checklist = login_setup.checklistOf(self, wait.setup_slot.?);
    const email_on = self.settings.mail_daily_max > 0;
    comptime assert(account_page.page_size_max <= login.pages_buffer_size);
    assert(self.characters_buffer.len == login.pages_buffer_size);
    const written = account_page.render(self.characters_buffer, checklist, email_on, &wait.account, set, shown, wait.unix_now) catch unreachable;
    assert(written.len > 0 and written.ptr == self.characters_buffer.ptr);
    if (shown != null) self.secret_len = @intCast(written.len);
    return written;
}

comptime {
    assert(@sizeOf(AccountHeld) <= constants.login_account_size_max);
    assert(accounts_max > 0 and accounts_max <= std.math.maxInt(u8));
    // The account page is written into the characters page's buffer: one page at a time.
    assert(account_page.page_size_max <= characters_page_size_max);
    assert(std.mem.startsWith(u8, save_account_path, account_path ++ "/"));
    assert(std.mem.startsWith(u8, save_leave_path, account_path ++ "/"));
}
