//! The login's email choices and unsubscribe links, against the stand-in Postgres.

const std = @import("std");
const testing = std.testing;
const http_response = @import("http_response.zig");
const keys_file = @import("../tokens/keys.zig");
const unsubscribe = @import("../mail/unsubscribe.zig");
const login_account_test = @import("login_account_test.zig");
const login_characters_test = @import("login_characters_test.zig");
const login_contact_test = @import("login_contact_test.zig");
const login_test = @import("login_test.zig");

const Fixture = login_test.Fixture;
const body = login_test.body;
const plantUser = login_test.plantUser;
const planted_cookie = login_test.planted_cookie;
const account_text = login_account_test.account_text;
const site_origin = login_characters_test.site_origin;
const postText = login_contact_test.postText;
const confirmText = login_contact_test.confirmText;
const mailedToken = login_contact_test.mailedToken;
const contactsFree = login_contact_test.contactsFree;

const choices_path = "/account/contact/choices";

/// Sets and confirms ann@example.org for the planted user; returns the user.
fn confirmedUser(f: *Fixture) !i64 {
    f.login.settings.mail_daily_max = 300;
    const user = try plantUser(f);
    var buffer: [1024]u8 = undefined;
    try testing.expectEqual(http_response.Status.ok, try f.ask(1, try postText(&buffer, "/account/contact", site_origin, planted_cookie, "address=ann%40example.org")));
    const token = try mailedToken(f, user, "ann@example.org");
    try testing.expectEqual(http_response.Status.ok, try f.ask(2, try confirmText(&buffer, planted_cookie, &token)));
    try testing.expect(f.world.users.contactRow(user).?.confirmed != null);
    return user;
}

fn lastAudit(f: *const Fixture) []const u8 {
    return f.world.users.audit_action[0..f.world.users.audit_action_len];
}

/// A request for `link`'s URL with `method`, no session and no Origin, and a mail app's body.
fn linkText(buffer: *[1024]u8, method: []const u8, url: []const u8) ![]const u8 {
    const path = url[std.mem.find(u8, url, unsubscribe.path).?..];
    const form = "List-Unsubscribe=One-Click";
    return std.mem.print(buffer, "{s} {s} HTTP/1.1\r\nHost: a\r\nContent-Length: {d}\r\n\r\n{s}", .{ method, path, form.len, form });
}

test "login: the choices show only with a confirmed address, save from the account page, and go with it" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    f.login.settings.mail_daily_max = 300;
    const first = try plantUser(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "Email me at this address") == null);
    var buffer: [1024]u8 = undefined;
    // With no confirmed address, a save changes nothing.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try postText(&buffer, choices_path, site_origin, planted_cookie, "alerts=on")));
    try testing.expect(f.world.users.contactRow(first) == null);

    f.tearDown();
    try f.setUp();
    const user = try confirmedUser(&f);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "<form method=\"post\" action=\"/account/contact/choices\">") != null);
    try testing.expect(std.mem.find(u8, body(&f), "name=\"leadership\" value=\"on\"> Messages from leadership") != null);
    try testing.expect(std.mem.find(u8, body(&f), "name=\"alerts\" value=\"on\"> Alerts") != null);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try postText(&buffer, choices_path, site_origin, planted_cookie, "leadership=on")));
    try testing.expectEqualStrings("/account", f.field("Location: ").?);
    const row = f.world.users.contactRow(user).?;
    try testing.expect(row.leadership and !row.alerts);
    try testing.expectEqualStrings("contact.choice", lastAudit(&f));
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "name=\"leadership\" value=\"on\" checked> Messages") != null);
    try testing.expect(std.mem.find(u8, body(&f), "name=\"alerts\" value=\"on\"> Alerts") != null);
    // Another site's form, a box with any other value, or no session changes nothing.
    try testing.expectEqual(http_response.Status.forbidden, try f.ask(1, try postText(&buffer, choices_path, "", planted_cookie, "alerts=on")));
    try testing.expectEqual(http_response.Status.bad_request, try f.ask(1, try postText(&buffer, choices_path, site_origin, planted_cookie, "alerts=yes")));
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try postText(&buffer, choices_path, site_origin, "", "alerts=on")));
    try testing.expectEqualStrings("/", f.field("Location: ").?);
    try testing.expect(row.leadership and !row.alerts);
    // An empty form turns both off; removing the address turns them off too.
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try postText(&buffer, choices_path, site_origin, planted_cookie, "")));
    try testing.expect(!row.leadership and !row.alerts);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try postText(&buffer, choices_path, site_origin, planted_cookie, "leadership=on&alerts=on")));
    try testing.expect(row.leadership and row.alerts);
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try postText(&buffer, "/account/contact/remove", site_origin, planted_cookie, "confirm=yes")));
    try testing.expect(!row.leadership and !row.alerts);
    try testing.expectEqual(http_response.Status.ok, try f.ask(0, account_text));
    try testing.expect(std.mem.find(u8, body(&f), "Email me at this address") == null);
    try testing.expect(contactsFree(&f));
}

test "login: an unsubscribe link's page changes nothing, and its POST turns the topic off with no login" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try confirmedUser(&f);
    var buffer: [1024]u8 = undefined;
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try postText(&buffer, choices_path, site_origin, planted_cookie, "leadership=on&alerts=on")));
    const row = f.world.users.contactRow(user).?;
    var out: [unsubscribe.url_size_max]u8 = undefined;
    const url = unsubscribe.writeUrl(&out, &f.token_keys, "https://auth.example.org", @intCast(user), .alerts);
    try testing.expectEqual(http_response.Status.ok, try f.ask(3, try linkText(&buffer, "GET", url)));
    try testing.expectEqualStrings("strict-origin", f.field("Referrer-Policy: ").?);
    try testing.expect(std.mem.find(u8, body(&f), "to stop getting alerts by email") != null);
    try testing.expect(std.mem.find(u8, body(&f), "<form method=\"post\">") != null);
    try testing.expect(row.alerts);
    try testing.expectEqual(http_response.Status.ok, try f.ask(3, try linkText(&buffer, "HEAD", url)));
    try testing.expect(row.alerts);
    // A mail app's POST, with no session, no Origin and a body of its own, turns it off.
    try testing.expectEqual(http_response.Status.ok, try f.ask(3, try linkText(&buffer, "POST", url)));
    try testing.expectEqualStrings("strict-origin", f.field("Referrer-Policy: ").?);
    try testing.expect(std.mem.find(u8, body(&f), "You will get no more alerts by email.") != null);
    try testing.expect(!row.alerts and row.leadership);
    try testing.expectEqualStrings("contact.choice", lastAudit(&f));
    const audits = f.world.users.audits;
    // Again: the same words, and nothing more is logged.
    try testing.expectEqual(http_response.Status.ok, try f.ask(3, try linkText(&buffer, "POST", url)));
    try testing.expect(std.mem.find(u8, body(&f), "You will get no more alerts by email.") != null);
    try testing.expectEqual(audits, f.world.users.audits);
    try testing.expectEqual(http_response.Status.method_not_allowed, try f.ask(3, try linkText(&buffer, "PUT", url)));
    try testing.expectEqualStrings("GET, HEAD, POST", f.field("Allow: ").?);
    try testing.expect(contactsFree(&f));
}

test "login: an unsubscribe link that doesn't check out, or whose key is gone, changes nothing" {
    var f: Fixture = undefined;
    try f.setUp();
    defer f.tearDown();
    const user = try confirmedUser(&f);
    var buffer: [1024]u8 = undefined;
    try testing.expectEqual(http_response.Status.see_other, try f.ask(1, try postText(&buffer, choices_path, site_origin, planted_cookie, "leadership=on")));
    const row = f.world.users.contactRow(user).?;
    var out: [unsubscribe.url_size_max]u8 = undefined;
    var good: [unsubscribe.url_size_max]u8 = undefined;
    const url = unsubscribe.writeUrl(&out, &f.token_keys, "https://auth.example.org", @intCast(user), .leadership);
    @memcpy(good[0..url.len], url);
    // The MAC's last digit changed; then the same link signed by a key not in the file.
    var tampered = good;
    tampered[url.len - 1] = if (tampered[url.len - 1] == '0') '1' else '0';
    var other: keys_file.Keys = undefined;
    const file = keys_file.testFile(1, 9);
    try keys_file.Keys.parse(&file, &other);
    var gone: [unsubscribe.url_size_max]u8 = undefined;
    const gone_url = unsubscribe.writeUrl(&gone, &other, "https://auth.example.org", @intCast(user), .leadership);
    const bad = [_][]const u8{ tampered[0..url.len], gone_url, "https://auth.example.org/unsubscribe?u=1", "https://auth.example.org/unsubscribe" };
    for (bad) |link| {
        for ([_][]const u8{ "GET", "POST" }) |method| {
            try testing.expectEqual(http_response.Status.ok, try f.ask(3, try linkText(&buffer, method, link)));
            try testing.expect(std.mem.find(u8, body(&f), "This link no longer works. Your email choices are on your account page.") != null);
            try testing.expect(std.mem.find(u8, body(&f), "<form") == null);
        }
    }
    try testing.expect(row.leadership);
    // The good link still works.
    try testing.expectEqual(http_response.Status.ok, try f.ask(3, try linkText(&buffer, "POST", good[0..url.len])));
    try testing.expect(!row.leadership);
    try testing.expect(contactsFree(&f));
}
