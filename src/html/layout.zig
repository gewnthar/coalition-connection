//! What every page shares: the stylesheet and its link, the menus, and the pages an error
//! is answered with.
//!
//! Job: hold the bytes in one place, so pages look and lead alike. The stylesheet is
//! served at `style_path` (src/live/router.zig); `style_link` names it with a hash of its
//! bytes, so a browser or Cloudflare may keep it for a day and still gets a changed one at
//! once. It is plain CSS with no script, font or picture: a page works without it.
//!
//! Inputs: none. Outputs: static bytes, HTML-safe by construction (nothing typed by
//! anyone reaches them). Limits: `style.len` and each error page fit a response buffer,
//! checked by the router and the login at compile time.

const std = @import("std");
const assert = std.debug.assert;

pub const style_path = "/style.css";

pub const style =
    \\:root{color-scheme:dark;--line:#8886;--soft:#8881;--link:#8ab4f8}
    \\*{box-sizing:border-box}
    \\body{font:16px/1.5 system-ui,sans-serif;max-width:72rem;margin:0 auto;padding:1rem;overflow-wrap:anywhere}
    \\a{color:var(--link)}
    \\h1{font-size:1.6rem;margin:.5rem 0}
    \\h2{font-size:1.2rem;margin:1.5rem 0 .5rem}
    \\nav{display:flex;flex-wrap:wrap;gap:.25rem 1rem;padding-bottom:.5rem;border-bottom:1px solid var(--line)}
    \\nav a{padding:.25rem 0}
    \\table{display:block;max-width:100%;overflow-x:auto;border-collapse:collapse;overflow-wrap:normal}
    \\th,td{padding:.35rem .6rem;border-bottom:1px solid var(--line);text-align:left;vertical-align:top}
    \\td:last-child:not(:first-child){min-width:12ch}
    \\td:first-child{white-space:nowrap}
    \\th{white-space:nowrap;background:var(--soft)}
    \\input,select,button,textarea{font:inherit;max-width:100%}
    \\button{padding:.25rem .75rem;cursor:pointer}
    \\fieldset{border:1px solid var(--line);min-width:0}
    \\code{font-size:.85em}
    \\li{margin:.25rem 0}
    \\details{border-bottom:1px solid var(--line);padding:.35rem 0}
    \\summary{cursor:pointer}
    \\meter{width:4rem;vertical-align:middle}
    \\
;

/// Where the person's choice of theme is served: a few rules over the stylesheet's, picked
/// by a cookie (src/live/router.zig), so no page waits for Postgres and none needs a script.
pub const theme_path = "/theme.css";
/// Where the account page's choice of theme is sent.
pub const theme_set_path = "/theme";
/// The cookie that keeps the choice.
pub const theme_cookie = "__Host-theme";

/// Every page is dark unless its person chose otherwise.
pub const Theme = enum(u8) { dark, light, device };

/// The rules each choice adds. Dark is the stylesheet's own; light swaps the link colour
/// for one that keeps its contrast on white; the device's own follows what it asks for.
pub const theme_light = ":root{color-scheme:light;--link:#0a58ca}\n";
pub const theme_dark = "/* dark: the stylesheet's own */\n";
pub const theme_device = "@media(prefers-color-scheme:light){" ++ theme_light[0 .. theme_light.len - 1] ++ "}\n";

pub fn themeRules(theme: Theme) []const u8 {
    const result = switch (theme) {
        .dark => theme_dark,
        .light => theme_light,
        .device => theme_device,
    };
    assert(result.len > 0);
    assert(result[result.len - 1] == '\n');
    return result;
}

/// The stylesheet's link, for a page's head, then the theme's.
pub const style_link = std.fmt.comptimePrint("<link rel=\"stylesheet\" href=\"{s}?v={x:0>16}\">\n", .{ style_path, styleHash() }) ++
    "<link rel=\"stylesheet\" href=\"" ++ theme_path ++ "\">\n";

fn styleHash() u64 {
    @setEvalBranchQuota(100_000);
    const hash = std.hash.Fnv1a_64.hash(style);
    assert(style.len > 0);
    assert(hash != 0);
    return hash;
}

const nav_links =
    "<a href=\"/\">Home</a>\n<a href=\"/my-characters\">My characters</a>\n<a href=\"/inventory\">Inventory</a>\n<a href=\"/blueprints\">Blueprints</a>\n" ++
    "<a href=\"/build\">Build</a>\n<a href=\"/lists\">Shopping lists</a>\n<a href=\"/stockpiles\">Stockpiles</a>\n<a href=\"/industry\">Industry</a>\n<a href=\"/planets\">Planets</a>\n<a href=\"/dens\">Mercenary dens</a>\n" ++
    "<a href=\"/contracts\">Contracts</a>\n<a href=\"/projects\">Projects</a>\n<a href=\"/fleets\">Fleets</a>\n" ++
    "<a href=\"/notifications\">Notifications</a>\n<a href=\"/groups\">Groups</a>\n" ++
    "<a href=\"/characters\">Characters and features</a>\n<a href=\"/account\">Account</a>\n";

/// The menu of a logged-in pilot's pages, first in the body.
pub const nav = "<nav>\n" ++ nav_links ++ "</nav>\n";
/// The menu of leadership's pages: the pilot's, with the admin space.
pub const admin_nav = "<nav>\n" ++ nav_links ++ "<a href=\"/admin/\">Admin</a>\n</nav>\n";

/// The page an error is answered with: what happened and what to do, naming nothing of
/// the request.
pub fn errorPage(comptime title: []const u8, comptime text: []const u8) []const u8 {
    comptime {
        assert(title.len > 0 and text.len > 0);
        assert(std.mem.findAny(u8, title ++ text, "<>&\"") == null);
        return "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n" ++
            "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" ++ style_link ++
            "<title>" ++ title ++ " - Coalition Connection</title>\n</head>\n<body>\n<h1>" ++ title ++
            "</h1>\n<p>" ++ text ++ "</p>\n<p><a href=\"/\">Home</a></p>\n</body>\n</html>\n";
    }
}

pub const bad_request = errorPage("That did not work", "The site could not read what was sent. " ++
    "A link may be cut short, or a value in a form is too long or not one the site takes. Go back, check it, and try again.");
pub const forbidden = errorPage("Not allowed", "Your account may not open this page or do this. " ++
    "If it should, ask an admin; if the form was open for a long time, open its page again.");
pub const not_found = errorPage("Nothing here", "This page does not exist, or it is not yours to see.");
pub const not_allowed = errorPage("That did not work", "This address does not take that kind of request. Start again from the home page.");
pub const unavailable = errorPage("Not available right now", "The site is busy, or something it needs is not answering. Try again in a minute.");

/// Whether `page` opens a form inside another, which a browser drops: the inner one's
/// buttons then belong to the outer, and its end tag ends that one early. For the tests.
pub fn formsNest(page: []const u8) bool {
    assert(page.len <= std.math.maxInt(u32));
    var at: usize = 0;
    var open = false;
    for (0..page.len + 1) |_| {
        const next = std.mem.findPos(u8, page, at, "<form") orelse page.len;
        const end = std.mem.findPos(u8, page, at, "</form>") orelse page.len;
        assert(next >= at and end >= at);
        if (next == page.len and end == page.len) return false;
        if (next < end and open) return true;
        open = next < end;
        at = @min(next, end) + 1;
    } else unreachable; // Each round moves past one tag.
}

const testing = std.testing;
const theme_link_len = "<link rel=\"stylesheet\" href=\"/theme.css\">\n".len;

test "layout: pages are dark unless the person chose otherwise, and light keeps the link readable" {
    try testing.expect(std.mem.startsWith(u8, style, ":root{color-scheme:dark;"));
    try testing.expect(std.mem.find(u8, style, "light") == null);
    try testing.expect(std.mem.find(u8, themeRules(.light), "color-scheme:light") != null);
    try testing.expect(std.mem.find(u8, themeRules(.dark), "color-scheme") == null);
    try testing.expect(std.mem.startsWith(u8, themeRules(.device), "@media(prefers-color-scheme:light){:root{color-scheme:light;"));
    try testing.expect(std.mem.endsWith(u8, themeRules(.device), "}}\n"));
}

test "layout: a form inside a form is found, and forms side by side are not" {
    try testing.expect(!formsNest(""));
    try testing.expect(!formsNest("<form a><p></p></form>\n<form b></form>"));
    try testing.expect(formsNest("<form a><p><form b></form></p></form>"));
    try testing.expect(formsNest("<form a></form><form b><form c>"));
}

test "layout: the link names the stylesheet by its bytes, and the menus differ by the admin space alone" {
    try testing.expect(std.mem.startsWith(u8, style_link, "<link rel=\"stylesheet\" href=\"/style.css?v="));
    try testing.expectEqual("<link rel=\"stylesheet\" href=\"/style.css?v=\">\n".len + 16 + theme_link_len, style_link.len);
    try testing.expect(std.mem.endsWith(u8, style_link, "<link rel=\"stylesheet\" href=\"/theme.css\">\n"));
    try testing.expect(std.mem.find(u8, nav, "/admin/") == null);
    try testing.expectEqual(nav.len + "<a href=\"/admin/\">Admin</a>\n".len, admin_nav.len);
}

test "layout: each error page is whole and leads home" {
    for ([_][]const u8{ bad_request, forbidden, not_found, not_allowed, unavailable }) |page| {
        try testing.expect(std.mem.startsWith(u8, page, "<!doctype html>"));
        try testing.expect(std.mem.endsWith(u8, page, "</html>\n"));
        try testing.expect(std.mem.find(u8, page, "<a href=\"/\">Home</a>") != null);
    }
}
