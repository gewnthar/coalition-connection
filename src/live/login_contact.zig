//! The contact email: its form, its confirmation and its part of the account page.
//! Their functions take the login (login.zig) as `self`.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const http_request = @import("http_request.zig");
const session = @import("../sessions/session.zig");
const pg_driver = @import("../pg/driver.zig");
const tokens = @import("../tokens/root.zig");
const contact_type = @import("../users/contact.zig");
const contact_page = @import("contact_page.zig");
const mail_message = @import("../mail/message.zig");
const unsubscribe = @import("../mail/unsubscribe.zig");
const contacts_max = constants.login_contacts_max;
const set_contact_path = contact_page.set_path;
const remove_contact_path = contact_page.remove_path;
const list_timeout_ns = constants.postgres_query_timeout_ns;
const login = @import("login.zig");
const login_characters = @import("login_characters.zig");

const Wait = login.Wait;
const account_path = login.account_path;
const characters_page_size_max = login_characters.characters_page_size_max;

/// One contact email job, held from its submission until the driver hands its end back
/// and, for the account page's read whose wait still waits, until that page is written.
pub const ContactHeld = struct {
    tag: ?u64 = null,
    /// The driver's end of the job, until the next tick takes it.
    ended: ?pg_driver.JobError!void = null,
    /// A wait answered with this read's page holds it until it is released.
    owned: bool = false,
    job: contact_type.Job = undefined,

    pub fn free(held: *const ContactHeld) bool {
        assert(held.ended == null or held.tag != null);
        assert(!(held.owned and held.tag != null));
        return held.tag == null and !held.owned;
    }
};

/// A contact email form or a confirmation, posted from the account page or from the
/// page a link opens: refused unless the Origin is the site's, 404 for a set or a
/// confirmation with email off, then the session's lookup, for its user. Its fields
/// are read now and judged only once the session is found.
pub fn startContactForm(self: anytype, index: u32, request: *const http_request.Request, body: []const u8, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .set_contact or wait.route == .remove_contact or wait.route == .confirm_contact or
        wait.route == .set_choices);
    assert(wait.step == .free and request.method == .post);
    if (!self.sameOrigin(request)) return self.settle(wait, .forbidden);
    // A removal works with email off too, so an address kept from before can go.
    if (wait.route != .remove_contact and self.settings.mail_daily_max == 0) return self.settle(wait, .missing);
    switch (wait.route) {
        .set_contact => {
            wait.contact_address = contact_page.parseSetForm(body) catch address: {
                wait.query_invalid = true;
                break :address .{};
            };
        },
        .remove_contact => contact_page.parseRemoveForm(body) catch {
            wait.query_invalid = true;
        },
        .set_choices => {
            wait.contact_choices = contact_page.parseChoicesForm(body) catch choices: {
                wait.query_invalid = true;
                break :choices .{};
            };
        },
        .confirm_contact => {
            // A token no link carries changes nothing, in the same words as any other.
            wait.contact_token = contact_page.parseToken(body) catch token: {
                wait.query_invalid = true;
                break :token @splat(0);
            };
        },
        else => unreachable, // `begin` sends only these here.
    }
    self.startUserLookup(index, request, now);
    assert(wait.step == .looking_up or wait.step == .answered);
}

/// `/contact`, the page a confirmation link opens: 404 with email off, the page that
/// says the link changed nothing for a token no link carries, or else the page with
/// its button, which confirms nothing by itself. It needs no session to be seen.
pub fn startConfirmPage(self: anytype, index: u32, request: *const http_request.Request) void {
    const wait = &self.waits[index];
    assert(wait.route == .confirm_page and wait.step == .free);
    assert(request.method == .get or request.method == .head);
    if (self.settings.mail_daily_max == 0) return self.settle(wait, .missing);
    const end = std.mem.findScalar(u8, request.target, '?') orelse request.target.len;
    const query = if (end < request.target.len) request.target[end + 1 ..] else "";
    wait.contact_token = contact_page.parseToken(query) catch {
        wait.contact_notice = .link_failed;
        return self.settle(wait, .contact_notice);
    };
    self.settle(wait, .confirm_page);
}

/// `/unsubscribe`: no session, and no Origin check, since a mail app posts to the link
/// itself (RFC 8058); the link's HMAC is what allows it, checked in constant time under
/// its key, which must still be in the file. A link that doesn't check out changes
/// nothing, opened or posted, and always gets the same page. Opening one that does shows
/// the page with its button; posting it turns its topic off, whatever the body says. It
/// works with email off too, so a link from before still turns its topic off.
pub fn startUnsubscribe(self: anytype, index: u32, request: *const http_request.Request, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.route == .unsubscribe and wait.step == .free);
    assert(request.method == .get or request.method == .head or request.method == .post);
    // No session names a user here: only a link that checks out does.
    assert(wait.user == 0);
    const token_keys = self.token_keys orelse return self.settle(wait, .unavailable);
    const end = std.mem.findScalar(u8, request.target, '?') orelse request.target.len;
    const query = if (end < request.target.len) request.target[end + 1 ..] else "";
    const link = unsubscribe.parse(query) orelse return unsubscribeFailed(self, wait);
    if (!unsubscribe.verify(token_keys, &link)) return unsubscribeFailed(self, wait);
    wait.unsubscribe_topic = link.topic;
    if (request.method != .post) return self.settle(wait, .unsubscribe_page);
    wait.user = link.user;
    // Answered here, not through `finish`: `begin` is still starting this wait.
    if (!submitted(self, index, .turn_off, null, now)) return self.settle(wait, .unavailable);
}

fn unsubscribeFailed(self: anytype, wait: *Wait) void {
    assert(wait.route == .unsubscribe);
    assert(wait.step == .free and wait.user == 0);
    wait.contact_notice = .unsubscribe_failed;
    self.settle(wait, .contact_notice);
}

/// A contact email form's or a confirmation's first job, once the session is found:
/// 400 for a set or a removal whose fields the rules refuse, the page that says a
/// confirmation changed nothing for a token no link carries, or else the job.
pub fn startContactChange(self: anytype, index: u32, now: u64) void {
    const wait = &self.waits[index];
    assert(wait.step == .looking_up and wait.tag == 0);
    assert(wait.user != 0);
    if (wait.query_invalid) {
        if (wait.route != .confirm_contact) return self.finish(index, .refused);
        wait.contact_notice = .link_failed;
        return self.finish(index, .contact_notice);
    }
    switch (wait.route) {
        .set_contact => submitContact(self, index, .set, null, now),
        .remove_contact => submitContact(self, index, .remove, null, now),
        .confirm_contact => submitContact(self, index, .read_pending, null, now),
        .set_choices => submitContact(self, index, .choose, null, now),
        else => unreachable, // `onUserLookup` starts this only for these.
    }
}

/// Submits a contact job for the wait at `index` from a free slot, or answers 503.
/// A set seals the address and its email first; a confirmation names the pending
/// token's `kept` hash.
pub fn submitContact(self: anytype, index: u32, action: contact_type.Action, kept: ?*const [contact_type.hash_length]u8, now: u64) void {
    assert(self.waits[index].tag == 0);
    assert(self.waits[index].user != 0);
    if (!submitted(self, index, action, kept, now)) return self.finish(index, .unavailable);
}

/// Submits the contact job, or returns false having answered nothing: no storage, no
/// free slot, no random bytes, or a full line.
fn submitted(self: anytype, index: u32, action: contact_type.Action, kept: ?*const [contact_type.hash_length]u8, now: u64) bool {
    const wait = &self.waits[index];
    assert(wait.tag == 0 and wait.user != 0);
    assert((action == .confirm) == (kept != null));
    const storage = self.storage orelse return false;
    if (storage.stopping) return false;
    const token_keys = self.token_keys orelse return false;
    const slot = for (self.contacts, 0..) |*held, at| {
        if (held.free()) break at;
    } else return false;
    const held = &self.contacts[slot];
    switch (action) {
        .read, .read_pending, .remove => held.job.initIn(action, wait.user),
        .confirm => held.job.initConfirmIn(wait.user, kept.?),
        .choose => held.job.initChooseIn(wait.user, wait.contact_choices),
        .turn_off => held.job.initTurnOffIn(wait.user, wait.unsubscribe_topic),
        .set => {
            const pending = held.job.initSetInPlace(wait.user, self.settings.mail_daily_max);
            sealPending(self, pending, wait, token_keys) catch {
                // No nonce or token could be drawn: nothing was stored or queued.
                freeContact(self, slot);
                return false;
            };
        },
    }
    const tag = self.nextTag(index);
    storage.submitTimed(tag, held.job.exchange(), now, list_timeout_ns) catch |err| switch (err) {
        error.QueueFull => {
            freeContact(self, slot);
            return false;
        },
    };
    held.tag = tag;
    wait.step = .contacting;
    wait.tag = tag;
    return true;
}

/// Draws the one-time token and fills `pending`: the token's hash, the address sealed
/// for the user, and the confirmation email, its link built from the site's own
/// origin, sealed for the queue. The token and the email's text are wiped here.
pub fn sealPending(self: anytype, pending: *contact_type.Pending, wait: *const Wait, token_keys: *const tokens.Keys) mail_message.SealError!void {
    assert(wait.route == .set_contact and wait.contact_address.len >= contact_type.address_size_min);
    assert(pending.day_cap >= 1);
    var token: [contact_type.token_length]u8 = undefined;
    defer std.crypto.secureZero(u8, &token);
    try self.io.randomBytes(&token);
    pending.token_hash = contact_type.hashToken(&token);
    var sealed: tokens.Sealed = undefined;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&sealed));
    try tokens.seal.seal(@TypeOf(self.*).Io, self.io, token_keys, .contact_address, wait.user, wait.contact_address.slice(), &sealed);
    pending.address = .fromSealed(&sealed);
    var link = contact_type.encodeToken(&token);
    defer std.crypto.secureZero(u8, &link);
    var text: [contact_page.mail_text_size_max]u8 = undefined;
    defer std.crypto.secureZero(u8, &text);
    const message: mail_message.Message = .{
        .recipient = wait.contact_address.slice(),
        .subject = contact_page.subject,
        .text = contact_page.confirmationText(&text, self.settings.origin, &link),
    };
    try mail_message.sealMessage(@TypeOf(self.*).Io, self.io, token_keys, .contact_confirm, wait.user, &message, &pending.mail);
    assert(pending.mail.len > 0 and pending.address.len == wait.contact_address.len);
}

/// Hands the end of the contact job in `slot` to its wait, if it still waits.
pub fn onContacted(self: anytype, slot: usize, now: u64) void {
    const held = &self.contacts[slot];
    const tag = held.tag.?;
    const result = held.ended.?;
    assert(!held.owned);
    held.tag = null;
    held.ended = null;
    const index = self.waitOf(tag) orelse return freeContact(self, slot);
    const wait = &self.waits[index];
    assert(wait.step == .contacting);
    wait.tag = 0;
    const job = &held.job;
    const ended_well = if (result) |_| job.done and job.failure == null else |_| false;
    switch (job.action) {
        .read => {
            assert(wait.route == .account);
            // A row the app refuses still shows the page, offering only its removal,
            // as an unreadable leave does.
            // The job names its own failure, whether or not the driver's end is an error.
            const unreadable = unreadableRow(job.failure);
            if (!ended_well and !unreadable) {
                freeContact(self, slot);
                return self.finish(index, .unavailable);
            }
            // The page is written from the slot: its addresses are opened only then.
            held.owned = true;
            wait.contact_slot = @intCast(slot);
            self.finish(index, .account_page);
        },
        .set => onContactSet(self, index, slot, result),
        .remove, .choose => {
            assert(wait.route == .remove_contact or wait.route == .set_choices);
            freeContact(self, slot);
            self.finish(index, if (ended_well) .see_account else .unavailable);
        },
        .turn_off => {
            assert(wait.route == .unsubscribe);
            const topic = job.topic;
            freeContact(self, slot);
            if (!ended_well) return self.finish(index, .unavailable);
            // Already off, or never on: the same words, since the topic is off either way.
            wait.contact_notice = switch (topic) {
                .leadership => .unsubscribed_leadership,
                .alerts => .unsubscribed_alerts,
            };
            self.finish(index, .contact_notice);
        },
        .read_pending => onPendingRead(self, index, slot, ended_well, now),
        .confirm => {
            assert(wait.route == .confirm_contact);
            const confirmed = ended_well and job.found();
            freeContact(self, slot);
            if (!ended_well) return self.finish(index, .unavailable);
            wait.contact_notice = if (confirmed) .confirmed else .link_failed;
            self.finish(index, .contact_notice);
        },
    }
}

/// A set's end, then frees its slot: the page that says the email is on its way, the
/// one that says which limit held it, or a retry.
pub fn onContactSet(self: anytype, index: u32, slot: usize, result: pg_driver.JobError!void) void {
    const wait = &self.waits[index];
    const job = &self.contacts[slot].job;
    assert(wait.route == .set_contact and job.action == .set);
    const ended = if (result) |_| job.done else |_| false;
    const refused = ended and job.failure != null and job.failure.? == error.QueryRefused;
    const refusal = if (refused) job.refusal() else null;
    const sent = ended and job.failure == null and job.found();
    freeContact(self, slot);
    if (refusal) |reason| {
        wait.contact_notice = .fromRefusal(reason);
        return self.finish(index, .contact_notice);
    }
    // Postgres down, slow, or refusing for a reason no pilot can act on.
    if (!sent) return self.finish(index, .unavailable);
    wait.contact_notice = .sent;
    self.finish(index, .contact_notice);
}

/// A confirmation's pending read: the token is compared with the hash kept, in
/// constant time, and only a match whose link still works goes on to confirm. Any
/// other way, the page says so in the same words.
pub fn onPendingRead(self: anytype, index: u32, slot: usize, ended_well: bool, now: u64) void {
    const wait = &self.waits[index];
    const job = &self.contacts[slot].job;
    assert(wait.route == .confirm_contact and job.action == .read_pending);
    const matches = ended_well and job.found() and job.live and
        contact_type.tokenMatches(&wait.contact_token, &job.kept_hash);
    // The hash is read only from a row that came back.
    var kept: [contact_type.hash_length]u8 = @splat(0);
    if (matches) kept = job.kept_hash;
    freeContact(self, slot);
    if (!ended_well) return self.finish(index, .unavailable);
    if (!matches) {
        wait.contact_notice = .link_failed;
        return self.finish(index, .contact_notice);
    }
    assert(!std.mem.allEqual(u8, &kept, 0));
    submitContact(self, index, .confirm, &kept, now);
}

/// Whether a contact read failed on a row the app refuses, not on Postgres.
pub fn unreadableRow(failure: ?contact_type.JobError) bool {
    const err = failure orelse return false;
    return switch (err) {
        error.ContactRowInvalid, error.RowInvalid, error.KeyIdInvalid, error.CharacterIdInvalid => true,
        else => false,
    };
}

/// Frees the contact slot `slot`, leaving nothing of its job behind.
pub fn freeContact(self: anytype, slot: usize) void {
    const held = &self.contacts[slot];
    assert(held.tag == null and held.ended == null);
    std.crypto.secureZero(u8, std.mem.asBytes(&held.job));
    held.* = .{};
    assert(held.free());
}

/// The account page's contact section from the read in `job`: each address opened
/// for `user` into its buffer. One that won't open shows as none, so the pilot can
/// set another.
pub fn contactView(
    self: anytype,
    job: *const contact_type.Job,
    user: session.UserId,
    confirmed: *contact_type.Address,
    pending: *contact_type.Address,
    view: *contact_page.View,
) void {
    assert(job.action == .read and (job.done or job.failure != null));
    assert(user == job.user);
    if (job.failure != null) {
        // An unreadable row: nothing to show, but it can be removed.
        view.removable = true;
        return;
    }
    view.removable = job.holds_any;
    // The choices go with a confirmed address, even one that won't open here.
    if (job.confirmed != null) view.choices = job.choices;
    const token_keys = self.token_keys.?; // The read ran, so storage was attached.
    if (job.confirmed) |*held| {
        if (contact_type.openAddress(token_keys, held, user, confirmed)) |_| view.confirmed = confirmed.slice() else |_| {}
    }
    if (job.waiting) |*held| {
        if (contact_type.openAddress(token_keys, held, user, pending)) |_| {
            view.pending = pending.slice();
            view.pending_ends = job.waiting_ends;
        } else |_| {}
    }
    assert(view.pending == null or view.pending_ends > 0);
}

/// Writes a contact email page for the wait, with its headers, into the characters
/// page's buffer; the privacy page is sent as it is. The pages a confirmation link
/// leads to send no Referer, so the token never leaves in one.
pub fn contactPage(self: anytype, wait: *const Wait, count: *u32) []const u8 {
    assert(count.* == 1);
    assert(wait.answer == .contact_notice or wait.answer == .confirm_page or wait.answer == .privacy_page or
        wait.answer == .unsubscribe_page);
    self.headers[1] = .{ .name = "Content-Type", .value = "text/html; charset=utf-8" };
    // strict-origin, not no-referrer: a Referer then carries the origin alone, never
    // the path or the token, while the button's POST keeps its Origin header, which
    // no-referrer would send as "null" and the Origin check refuse.
    self.headers[2] = .{ .name = "Referrer-Policy", .value = "strict-origin" };
    count.* = 3;
    const buffer = self.characters_buffer;
    comptime assert(@max(contact_page.confirm_page_size_max, contact_page.notice_page_size_max,
        contact_page.unsubscribe_page_size_max) <= login.pages_buffer_size);
    assert(buffer.len == login.pages_buffer_size);
    const written = switch (wait.answer) {
        .privacy_page => contact_page.renderPrivacy(),
        .confirm_page => confirm: {
            const confirm_page = contact_page.renderConfirm(buffer, &wait.contact_token) catch unreachable;
            self.secret_len = @intCast(confirm_page.len);
            break :confirm confirm_page;
        },
        .contact_notice => contact_page.renderNotice(buffer, wait.contact_notice) catch unreachable,
        .unsubscribe_page => contact_page.renderUnsubscribe(buffer, wait.unsubscribe_topic) catch unreachable,
        else => unreachable,
    };
    assert(written.len > 0);
    return written;
}

comptime {
    assert(@sizeOf(ContactHeld) <= constants.login_contact_size_max);
    assert(contacts_max > 0 and contacts_max <= std.math.maxInt(u8));
    // The contact email's pages are written into the characters page's buffer too; the
    // privacy page is sent as it is.
    assert(contact_page.confirm_page_size_max <= characters_page_size_max);
    assert(contact_page.notice_page_size_max <= characters_page_size_max);
    assert(contact_page.unsubscribe_page_size_max <= characters_page_size_max);
    assert(std.mem.startsWith(u8, contact_page.choices_path, account_path ++ "/"));
    assert(contact_page.privacy_page_size_max + constants.http_response_head_room <= constants.http_response_size_max);
    assert(std.mem.startsWith(u8, set_contact_path, account_path ++ "/"));
    assert(std.mem.startsWith(u8, remove_contact_path, account_path ++ "/"));
}
