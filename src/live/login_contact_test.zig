//! Tests of the contact email (login_contact.zig).

const std = @import("std");
const testing = std.testing;
const http_response = @import("http_response.zig");
const session = @import("../sessions/session.zig");
const tokens = @import("../tokens/root.zig");
const login_account_test = @import("login_account_test.zig");
const login_characters_test = @import("login_characters_test.zig");
const login_test = @import("login_test.zig");

const Fixture = login_test.Fixture;
const body = login_test.body;
const plantUser = login_test.plantUser;
const planted_cookie = login_test.planted_cookie;
const account_text = login_account_test.account_text;
const site_origin = login_characters_test.site_origin;

const contact = @import("../users/contact.zig");
const mail_message = @import("../mail/message.zig");

pub fn contactsFree(f: *const Fixture) bool {
    for (f.login.contacts) |*held| if (!held.free()) return false;
    return true;
}

pub fn postText(buffer: *[1024]u8, path: []const u8, origin: []const u8, cookie: []const u8, form: []const u8) ![]const u8 {
    return std.mem.print(buffer, "POST {s} HTTP/1.1\r\nHost: a\r\n{s}{s}" ++
        "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}", .{ path, origin, cookie, form.len, form });
}

/// The token in the last confirmation email the stand-in queued, opened as the sweep would.
pub fn mailedToken(f: *Fixture, user: i64, recipient: []const u8) !contact.TokenText {
    const mail = &f.world.users.last_mail;
    try testing.expectEqual(@as(i16, 1), mail.kind);
    var plain: [mail_message.size_max]u8 = undefined;
    defer std.crypto.secureZero(u8, &plain);
    const stored: tokens.seal.Stored = .{ .version = 1, .key_id = @intCast(mail.key_id), .nonce = &mail.nonce, .tag = &mail.tag, .ciphertext = mail.ciphertext[0..mail.len] };
    const opened = try mail_message.openMessage(&f.token_keys, stored, .contact_confirm, @intCast(user), &plain);
    try testing.expectEqualStrings(recipient, opened.recipient);
    const link = "https://auth.example.org/contact?t=";
    const at = std.mem.find(u8, opened.text, link).? + link.len;
    return opened.text[at..][0..contact.token_text_length].*;
}

pub fn confirmText(buffer: *[1024]u8, cookie: []const u8, token: []const u8) ![]const u8 {
    var form: [64]u8 = undefined;
    return postText(buffer, "/contact/confirm", site_origin, cookie, try std.mem.print(&form, "t={s}", .{token}));
}

test "login: the privacy page needs no session, and the login page and the account page link it" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, "GET /privacy HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("text/html; charset=utf-8", f.field("Content-Type: ").?);
    try testing.expect(std.mem.find(u8, body(&f), "<h1>Privacy</h1>") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, "HEAD /privacy HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqual(@as(usize, 0), body(&f).len);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(0, "POST /privacy HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, "GET / HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expect(std.mem.find(u8, body(&f), "<a href=\"/privacy\">") != null);
    _ = try plantUser(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "<a href=\"/privacy\">") != null);
    try testing.expectEqual(@as(u64, 3), f.login.counts.privacies);
}

test "login: with email off the contact email's pages are 404, and the account page leaves it out" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    _ = try plantUser(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "Contact email") == null);
    const token = contact.encodeToken(&@as([contact.token_length]u8, @splat(3)));
    try testing.expectEqual(http_response.Status.not_found, try f.ask(1, "GET /contact?t=" ++ token ++ " HTTP/1.1\r\nHost: a\r\n\r\n"));
    var buffer: [1024]u8 = undefined;
    try testing.expectEqual(http_response.Status.not_found, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=a%40b.co")));
    try testing.expectEqual(http_response.Status.not_found, try f.ask(1, try confirmText(&buffer, planted_cookie, &token)));
    // The Origin still comes first, and a removal still works, so an address kept from
    // before can go.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(1, try postText(&buffer, "/account/contact", "", planted_cookie, "address=a%40b.co")));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try postText(&buffer, "/account/contact/remove", site_origin, planted_cookie, "confirm=yes")));
    try testing.expectEqual(@as(u32, 0), f.world.users.contact_mails);
    try testing.expect(contactsFree(&f));
}

test "login: a pilot sets an address, confirms it from the email's link, changes it and removes it" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.login.settings.mail_daily_max = 300;
    const user = try plantUser(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "<p>You have no confirmed address.</p>") != null);
    var buffer: [1024]u8 = undefined;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=ann%40example.org")));
    try testing.expect(std.mem.find(u8, body(&f), "We sent a confirmation link") != null);
    try testing.expectEqual(@as(u32, 1), f.world.users.contact_mails);
    // Only the hash is kept: no byte of the address or token is stored in the clear.
    const row = f.world.users.contactRow(user).?;
    try testing.expect(row.confirmed == null and row.pending != null);
    try testing.expect(std.mem.find(u8, row.pending.?.ciphertext[0..row.pending.?.len], "ann@") == null);
    const token = try mailedToken(&f, user, "ann@example.org");
    try testing.expectEqualSlices(u8, &contact.hashToken(&contact.decodeToken(&token).?), &row.hash);
    // The account page shows it waiting; the link opens a page with a button that sends no
    // referrer, and confirms nothing by itself.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "Waiting for you to confirm: <strong>ann@example.org</strong>") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, "GET /contact?t=" ++ token ++ " HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("strict-origin", f.field("Referrer-Policy: ").?);
    try testing.expect(std.mem.find(u8, body(&f), "name=\"t\" value=\"" ++ token ++ "\"") != null);
    try testing.expect(f.world.users.contactRow(user).?.confirmed == null);
    // The button's POST confirms it, once.
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, try confirmText(&buffer, planted_cookie, &token)));
    try testing.expectEqualStrings("strict-origin", f.field("Referrer-Policy: ").?);
    try testing.expect(std.mem.find(u8, body(&f), "Your contact email is confirmed.") != null);
    try testing.expectEqualStrings("contact.confirmed", f.world.users.audit_action[0..f.world.users.audit_action_len]);
    try testing.expectEqual(user, f.world.users.audit_subject);
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, try confirmText(&buffer, planted_cookie, &token)));
    try testing.expect(std.mem.find(u8, body(&f), "This link changed nothing") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "Your address: <strong>ann@example.org</strong>") != null);
    // A new address waits beside the old one; a token one byte off changes nothing.
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=bee%40example.org")));
    const second = try mailedToken(&f, user, "bee@example.org");
    var wrong = second;
    wrong[0] = if (wrong[0] == 'A') 'B' else 'A';
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, try confirmText(&buffer, planted_cookie, &wrong)));
    try testing.expect(std.mem.find(u8, body(&f), "This link changed nothing") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "Your address: <strong>ann@example.org</strong>") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, try confirmText(&buffer, planted_cookie, &second)));
    try testing.expectEqualStrings("contact.changed", f.world.users.audit_action[0..f.world.users.audit_action_len]);
    // A third email goes; a fourth that day is held, and says so.
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=cee%40example.org")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=dee%40example.org")));
    try testing.expect(std.mem.find(u8, body(&f), "three confirmation emails today") != null);
    try testing.expectEqual(@as(u32, 3), f.world.users.contact_mails);
    // Removing needs the box ticked, then clears both.
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try postText(&buffer, "/account/contact/remove", site_origin, planted_cookie, "")));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try postText(&buffer, "/account/contact/remove", site_origin, planted_cookie, "confirm=yes")));
    try testing.expectEqualStrings("/account", f.field("Location: ").?);
    try testing.expectEqualStrings("contact.removed", f.world.users.audit_action[0..f.world.users.audit_action_len]);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "<p>You have no confirmed address.</p>") != null);
    try testing.expect(std.mem.find(u8, body(&f), "Waiting for you") == null);
    try testing.expect(contactsFree(&f));
}

test "login: a contact form from another site, with no session, by the wrong pilot or late changes nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.login.settings.mail_daily_max = 300;
    const user = try plantUser(&f);
    var buffer: [1024]u8 = undefined;
    const paths = [_][]const u8{ "/account/contact", "/account/contact/remove", "/contact/confirm" };
    for (paths) |path| {
        // Another site's Origin first, whatever else; then the session.
        for ([_][]const u8{ "", "Origin: https://evil.example\r\n" }) |origin| {
            try testing.expectEqual(http_response.Status.forbidden, try f.ask(0, try postText(&buffer, path, origin, planted_cookie, "")));
        }
        try testing.expectEqual(http_response.Status.see_other, try f.ask(0, try postText(&buffer, path, site_origin, "", "")));
        try testing.expectEqualStrings("/", f.field("Location: ").?);
    }
    // Fields judged after the session: an address the rules refuse is 400; a token no link
    // carries says the link changed nothing.
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=not-an-address")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try confirmText(&buffer, planted_cookie, "short")));
    try testing.expect(std.mem.find(u8, body(&f), "This link changed nothing") != null);
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, "GET /contact?t=short HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expect(std.mem.find(u8, body(&f), "This link changed nothing") != null);
    // Postgres refusing: 503, or the limit it names.
    f.world.users.contact_refusal = "57014";
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=ann%40example.org")));
    f.world.users.contact_refusal = "UM002";
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=ann%40example.org")));
    try testing.expect(std.mem.find(u8, body(&f), "as many emails as it sends one person in a day") != null);
    f.world.users.contact_refusal = "57014";
    try testing.expectEqual(http_response.Status.service_unavailable, try f.ask(1, account_text));
    try testing.expectEqual(@as(u32, 0), f.world.users.contact_mails);
    // Another pilot holding the link: their own session finds nothing of theirs waiting.
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=ann%40example.org")));
    const token = try mailedToken(&f, user, "ann@example.org");
    const other_id: session.Id = @splat('R');
    const other = f.world.users.newUser(90000002).?;
    try testing.expect(f.world.users.link(90000002, other, "hashB", "Bo Cee"));
    var value: [32]u8 = undefined;
    f.world.put(&session.keyFor(&other_id), try std.fmt.bufPrint(&value, "{d} Bo Cee", .{other}));
    const other_cookie = "Cookie: __Host-session=" ++ other_id ++ "\r\n";
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, try confirmText(&buffer, other_cookie, &token)));
    try testing.expect(std.mem.find(u8, body(&f), "This link changed nothing") != null);
    // A link that has ended changes nothing either, in the same words.
    f.world.users.contactRow(user).?.live = false;
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, try confirmText(&buffer, planted_cookie, &token)));
    try testing.expect(std.mem.find(u8, body(&f), "This link changed nothing") != null);
    try testing.expect(f.world.users.contactRow(user).?.confirmed == null);
    // Only POST; the link's page only GET and HEAD.
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, "GET /account/contact HTTP/1.1\r\nHost: a\r\n\r\n"));
    try testing.expectEqualStrings("POST", f.field("Allow: ").?);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, "POST /contact HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\n\r\n"));
    try testing.expectEqualStrings("GET, HEAD", f.field("Allow: ").?);
    try testing.expect(contactsFree(&f));
}

test "login: a stored address the page can't show can still be removed, and the day's cap holds" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.login.settings.mail_daily_max = 2;
    const user = try plantUser(&f);
    var buffer: [1024]u8 = undefined;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=ann%40example.org")));
    // A link that ended hides the address, but the removal stays on offer.
    f.world.users.contactRow(user).?.live = false;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "Waiting for you") == null);
    try testing.expect(std.mem.find(u8, body(&f), "action=\"/account/contact/remove\"") != null);
    // A row the app refuses still shows the page, with only the removal.
    f.world.users.contactRow(user).?.pending.?.len = 2;
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "action=\"/account/contact/remove\"") != null);
    try testing.expect(std.mem.find(u8, body(&f), "ann@") == null);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try postText(&buffer, "/account/contact/remove", site_origin, planted_cookie, "confirm=yes")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "action=\"/account/contact/remove\"") == null);
    // The install's cap from the config reaches the queue: the third email that day is held.
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=bee%40example.org")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=cee%40example.org")));
    try testing.expect(std.mem.find(u8, body(&f), "as many emails as it sends in a day") != null);
    try testing.expectEqual(@as(u32, 2), f.world.users.contact_mails);
    // The page buffer keeps no address once its answer is written.
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, f.login.characters_buffer, "bee@example.org") == null);
    try testing.expect(contactsFree(&f));
}

test "login: another pilot with an address of their own waiting can't confirm with someone else's link" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.login.settings.mail_daily_max = 300;
    const user = try plantUser(&f);
    var buffer: [1024]u8 = undefined;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=ann%40example.org")));
    const token = try mailedToken(&f, user, "ann@example.org");
    const other_id: session.Id = @splat('R');
    const other = f.world.users.newUser(90000002).?;
    try testing.expect(f.world.users.link(90000002, other, "hashB", "Bo Cee"));
    var value: [32]u8 = undefined;
    f.world.put(&session.keyFor(&other_id), try std.fmt.bufPrint(&value, "{d} Bo Cee", .{other}));
    const other_cookie = "Cookie: __Host-session=" ++ other_id ++ "\r\n";
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, other_cookie, "address=bo%40example.org")));
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, try confirmText(&buffer, other_cookie, &token)));
    try testing.expect(std.mem.find(u8, body(&f), "This link changed nothing") != null);
    try testing.expect(f.world.users.contactRow(other).?.confirmed == null);
    try testing.expect(f.world.users.contactRow(user).?.confirmed == null);
    try testing.expect(contactsFree(&f));
}
