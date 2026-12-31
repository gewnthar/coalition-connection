//! Router (roadmap slice core 6, with the response writer).
//!
//! Job: choose the response for each request the parser accepted and no other part took
//! (src/live/login.zig comes first). It serves one fixed page at "/" and the stylesheet
//! (src/html/layout.zig) for GET and HEAD. Any other path is 404 Not Found, whatever the method,
//! and any other method on those two is 405 Method Not Allowed with an Allow field naming GET and
//! HEAD (RFC 9110, section 15.5.6).
//!
//! Inputs: a `Request` from the parser. The parser has already refused every path nginx
//! would rewrite before matching its location rules ("//", dot segments, any percent-escape,
//! a backslash or a '#'), so the path matched here, byte for byte, is the path nginx matched.
//! Outputs: a `Response` for the writer (`http_response.write`). Its fields and body are
//! static, so they never overlap the response buffer they are written into. A HEAD gets
//! the GET's head, Content-Length included, without the body.
//! Limits: none of its own; the page and its fields fit `http_response_size_max` and
//! `http_response_headers_max`, checked at compile time below.
//!
//! The router never decides that a connection closes: `close` stays false, and the caller
//! closes after an HTTP/1.0 request or one carrying "Connection: close". Paths are matched
//! exactly and case-sensitively, and the query (after '?') is ignored. "OPTIONS *" names no
//! resource, so it gets 404 like any other path; nginx answers it before it reaches the app.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const http_request = @import("http_request.zig");
const http_response = @import("http_response.zig");
const layout = @import("../html/layout.zig");
const session = @import("../sessions/session.zig");

const Request = http_request.Request;
const Response = http_response.Response;
const Header = http_response.Header;

/// The 0.1 page: fixed text, the same on every request.
pub const page =
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\<title>Coalition Connection</title>
    \\</head>
    \\<body>
    \\<h1>Coalition Connection</h1>
    \\<p>The server is running. Sign-in comes in a later release.</p>
    \\</body>
    \\</html>
    \\
;

const page_headers = [_]Header{
    .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
};

/// The stylesheet's fields: a changed one has another address (layout.style_link), so a
/// browser may keep it for a day.
const style_headers = [_]Header{
    .{ .name = "Content-Type", .value = "text/css; charset=utf-8" },
    .{ .name = "Cache-Control", .value = "public, max-age=86400" },
};

/// The theme's rules follow the cookie, so no one else may keep them.
const theme_headers = [_]Header{
    .{ .name = "Content-Type", .value = "text/css; charset=utf-8" },
    .{ .name = "Cache-Control", .value = "private, no-cache" },
    .{ .name = "Vary", .value = "Cookie" },
};

/// A year, in seconds: how long the choice of theme is kept.
const theme_kept_s: u32 = 365 * 86_400;

fn themeSetHeaders(comptime theme: layout.Theme) [4]Header {
    comptime assert(theme_kept_s >= 86_400);
    comptime assert(std.mem.startsWith(u8, layout.theme_cookie, "__Host-"));
    return .{
        .{ .name = "Location", .value = "/account" },
        .{ .name = "Set-Cookie", .value = std.fmt.comptimePrint("{s}={t}; Path=/; Max-Age={d}; Secure; HttpOnly; SameSite=Lax", .{ layout.theme_cookie, theme, theme_kept_s }) },
        .{ .name = "Cache-Control", .value = "no-store" },
        .{ .name = "Content-Type", .value = "text/plain; charset=utf-8" },
    };
}

const theme_set_headers = [_][4]Header{ themeSetHeaders(.dark), themeSetHeaders(.light), themeSetHeaders(.device) };
const theme_set_body = "Saved. Back to /account.\n";

/// The methods "/" and the stylesheet answer, as the Allow field of a 405 names them.
const allow_headers = [_]Header{
    .{ .name = "Allow", .value = "GET, HEAD" },
};

/// The page's head exactly as the writer emits it.
const page_head = "HTTP/1.1 200 OK\r\n" ++
    "Content-Type: text/html; charset=utf-8\r\n" ++
    std.fmt.comptimePrint("Content-Length: {d}\r\n", .{page.len}) ++
    "\r\n";

comptime {
    // The page and its head fit one response buffer, with the Connection field a caller
    // may add for a closing connection.
    assert(page_head.len + "Connection: close\r\n".len + page.len <= constants.http_response_size_max);
    assert(page_headers.len <= constants.http_response_headers_max);
    assert(style_headers.len <= constants.http_response_headers_max);
    assert(http_response.head_room + layout.style.len <= constants.http_response_size_max);
    assert(allow_headers.len <= constants.http_response_headers_max);
    assert(theme_headers.len + 1 <= constants.http_response_headers_max);
    assert(theme_set_headers[0].len + 1 <= constants.http_response_headers_max);
}

/// The theme a request's cookie names; dark for none, or for one this server never set.
pub fn themeOf(request: *const Request) layout.Theme {
    const header = request.header("Cookie") orelse return .dark;
    const value = (session.cookieValue(header, layout.theme_cookie) catch return .dark) orelse return .dark;
    const result = std.meta.stringToEnum(layout.Theme, value) orelse return .dark;
    assert(value.len <= "device".len);
    assert(std.mem.eql(u8, @tagName(result), value));
    return result;
}

/// The theme `/theme?set=` names, or null when it names none of them.
fn themeAsked(target: []const u8) ?layout.Theme {
    assert(target.len > 0);
    const question = std.mem.findScalar(u8, target, '?') orelse return null;
    const asked = target[question + 1 ..];
    if (!std.mem.startsWith(u8, asked, "set=")) return null;
    const result = std.meta.stringToEnum(layout.Theme, asked["set=".len..]) orelse return null;
    assert(asked.len == "set=".len + @tagName(result).len);
    return result;
}

/// `/theme.css` and `/theme`: the person's rules, or their choice kept in a cookie.
fn themeRoute(request: *const Request, styled: bool) Response {
    const head = request.method == .head;
    assert(request.method == .get or head);
    if (styled) {
        const rules = layout.themeRules(themeOf(request));
        assert(rules.len > 0);
        return .{ .status = .ok, .headers = &theme_headers, .body = rules, .omit_body = head };
    }
    const theme = themeAsked(request.target) orelse
        return .{ .status = .bad_request, .headers = &page_headers, .body = layout.bad_request, .omit_body = head };
    const headers = &theme_set_headers[@backingInt(theme)];
    assert(headers.len + 1 <= constants.http_response_headers_max);
    return .{ .status = .see_other, .headers = headers, .body = theme_set_body, .omit_body = head };
}

/// The response to `request`.
pub fn route(request: *const Request) Response {
    const target = request.target;
    assert(target.len > 0);
    assert(target[0] == '/' or (target.len == 1 and target[0] == '*'));
    const head = request.method == .head;
    const at = path(target);
    const styled = std.mem.eql(u8, at, layout.style_path);
    const themed = std.mem.eql(u8, at, layout.theme_path) or std.mem.eql(u8, at, layout.theme_set_path);
    const result: Response = if (themed and (request.method == .get or head))
        themeRoute(request, std.mem.eql(u8, at, layout.theme_path))
    else if (!styled and !themed and !std.mem.eql(u8, at, "/"))
        .{ .status = .not_found, .headers = &page_headers, .body = layout.not_found, .omit_body = head }
    else switch (request.method) {
        .get, .head => if (styled)
            .{ .status = .ok, .headers = &style_headers, .body = layout.style, .omit_body = head }
        else
            .{ .status = .ok, .headers = &page_headers, .body = page, .omit_body = head },
        .post, .put, .delete, .options, .patch => .{
            .status = .method_not_allowed,
            .headers = &allow_headers,
            .omit_body = head,
        },
    };
    // Every answer but a 405 has a body, and only a 405 names the allowed methods.
    assert((result.status == .method_not_allowed) == (result.body.len == 0));
    assert(result.status != .ok or request.method == .get or request.method == .head);
    assert((result.status == .method_not_allowed) == (result.headers.ptr == &allow_headers));
    return result;
}

/// The target up to its first '?': "/a?b" gives "/a". "*" is its own path.
fn path(target: []const u8) []const u8 {
    assert(target.len > 0);
    assert(target.len <= constants.http_request_size_max);
    const end = std.mem.findScalar(u8, target, '?') orelse target.len;
    const result = target[0..end];
    assert(result.len >= 1 and result[0] == target[0]);
    assert(result.len == target.len or target[result.len] == '?');
    return result;
}

// ---- Tests ----------------------------------------------------------------------------

const testing = std.testing;

/// Parses `text` as one whole head and returns the request.
fn parsed(text: []const u8) !Request {
    var scan: http_request.HeadScan = .{};
    const request = try http_request.parse(text, &scan);
    try testing.expectEqual(@as(u32, @intCast(text.len)), request.head_len);
    return request;
}

/// Routes `text` and writes the response into `buffer`, returning the bytes written.
fn respond(text: []const u8, buffer: []u8) ![]const u8 {
    const request = try parsed(text);
    const len = try http_response.write(buffer, route(&request));
    return buffer[0..len];
}

test "router: GET / gets 200 and the page, byte for byte" {
    var buffer: [2048]u8 = undefined;
    const out = try respond("GET / HTTP/1.1\r\nHost: a\r\n\r\n", &buffer);
    try testing.expectEqualStrings(page_head ++ page, out);
}

test "router: HEAD / gets the GET's head without the body" {
    var buffer: [2048]u8 = undefined;
    const out = try respond("HEAD / HTTP/1.1\r\nHost: a\r\n\r\n", &buffer);
    try testing.expectEqualStrings(page_head, out);
}

test "router: the query is ignored, and HTTP/1.0 gets the same page" {
    const texts = [_][]const u8{
        "GET /?a=1 HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET /? HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET /?next=/x HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET / HTTP/1.0\r\n\r\n",
    };
    for (texts) |text| {
        var buffer: [2048]u8 = undefined;
        try testing.expectEqualStrings(page_head ++ page, try respond(text, &buffer));
    }
}

test "router: any other path is 404, whatever the method" {
    const head = "HTTP/1.1 404 Not Found\r\nContent-Type: text/html; charset=utf-8\r\n" ++
        std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n", .{layout.not_found.len});
    const texts = [_][]const u8{
        "GET /x HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET /x?a HTTP/1.1\r\nHost: a\r\n\r\n",
        "HEAD /x HTTP/1.1\r\nHost: a\r\n\r\n",
        "POST /x HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET /index.html HTTP/1.1\r\nHost: a\r\n\r\n",
        // Matched exactly: a longer path is not "/".
        "GET /a/ HTTP/1.1\r\nHost: a\r\n\r\n",
        "OPTIONS * HTTP/1.1\r\nHost: a\r\n\r\n",
    };
    for (texts) |text| {
        var buffer: [2048]u8 = undefined;
        const omitted = std.mem.startsWith(u8, text, "HEAD ");
        try testing.expectEqualStrings(if (omitted) head else head ++ layout.not_found, try respond(text, &buffer));
    }
}

test "router: the stylesheet is served at the address its link names, to keep for a day" {
    const head = "HTTP/1.1 200 OK\r\nContent-Type: text/css; charset=utf-8\r\nCache-Control: public, max-age=86400\r\n" ++
        std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n", .{layout.style.len});
    const from = std.mem.find(u8, layout.style_link, "href=\"").? + "href=\"".len;
    const to = std.mem.findScalarPos(u8, layout.style_link, from, '"').?;
    var request: [128]u8 = undefined;
    var buffer: [4096]u8 = undefined;
    const get = try std.fmt.bufPrint(&request, "GET {s} HTTP/1.1\r\nHost: a\r\n\r\n", .{layout.style_link[from..to]});
    try testing.expectEqualStrings(head ++ layout.style, try respond(get, &buffer));
    try testing.expectEqualStrings(head, try respond("HEAD /style.css HTTP/1.1\r\nHost: a\r\n\r\n", &buffer));
    const post = try respond("POST /style.css HTTP/1.1\r\nHost: a\r\n\r\n", &buffer);
    try testing.expect(std.mem.startsWith(u8, post, "HTTP/1.1 405 "));
}

test "router: the theme's rules follow the cookie, dark by default, and are never shared" {
    var buffer: [2048]u8 = undefined;
    const cases = [_]struct { cookie: []const u8, rules: []const u8 }{
        .{ .cookie = "", .rules = layout.theme_dark },
        .{ .cookie = "Cookie: __Host-theme=light\r\n", .rules = layout.theme_light },
        .{ .cookie = "Cookie: a=b; __Host-theme=device\r\n", .rules = layout.theme_device },
        .{ .cookie = "Cookie: __Host-theme=dark\r\n", .rules = layout.theme_dark },
        .{ .cookie = "Cookie: __Host-theme=pink\r\n", .rules = layout.theme_dark },
        .{ .cookie = "Cookie: theme=light\r\n", .rules = layout.theme_dark },
        .{ .cookie = "Cookie: __Host-theme=light; __Host-theme=light\r\n", .rules = layout.theme_dark },
    };
    for (cases) |case| {
        var request: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&request, "GET /theme.css HTTP/1.1\r\nHost: a\r\n{s}\r\n", .{case.cookie});
        const answer = try respond(text, &buffer);
        try testing.expect(std.mem.startsWith(u8, answer, "HTTP/1.1 200 OK\r\n"));
        try testing.expect(std.mem.find(u8, answer, "Cache-Control: private, no-cache\r\nVary: Cookie\r\n") != null);
        try testing.expect(std.mem.endsWith(u8, answer, case.rules));
    }
}

test "router: the account page's choice of theme is kept for a year and leads back" {
    var buffer: [2048]u8 = undefined;
    inline for (.{ "dark", "light", "device" }) |name| {
        const answer = try respond("GET /theme?set=" ++ name ++ " HTTP/1.1\r\nHost: a\r\n\r\n", &buffer);
        try testing.expect(std.mem.startsWith(u8, answer, "HTTP/1.1 303 See Other\r\nLocation: /account\r\n"));
        try testing.expect(std.mem.find(u8, answer, "Set-Cookie: __Host-theme=" ++ name ++ "; Path=/; Max-Age=31536000; Secure; HttpOnly; SameSite=Lax\r\n") != null);
    }
    for ([_][]const u8{ "/theme", "/theme?set=", "/theme?set=pink", "/theme?x=1&set=light", "/theme?set=light&x" }) |target| {
        var request: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&request, "GET {s} HTTP/1.1\r\nHost: a\r\n\r\n", .{target});
        try testing.expect(std.mem.startsWith(u8, try respond(text, &buffer), "HTTP/1.1 400 "));
    }
    const post = try respond("POST /theme?set=light HTTP/1.1\r\nHost: a\r\n\r\n", &buffer);
    try testing.expect(std.mem.startsWith(u8, post, "HTTP/1.1 405 "));
}

test "router: every other method on / is 405 with Allow: GET, HEAD" {
    const not_allowed = "HTTP/1.1 405 Method Not Allowed\r\nAllow: GET, HEAD\r\nContent-Length: 0\r\n\r\n";
    const methods = [_][]const u8{ "POST", "PUT", "DELETE", "OPTIONS", "PATCH" };
    // Every method the parser accepts is GET, HEAD or one of these.
    try testing.expectEqual(@typeInfo(http_request.Method).@"enum".field_names.len, methods.len + 2);
    inline for (methods) |method| {
        var buffer: [256]u8 = undefined;
        const text = method ++ " / HTTP/1.1\r\nHost: a\r\n\r\n";
        try testing.expectEqualStrings(not_allowed, try respond(text, &buffer));
    }
}

test "router: a target nginx would rewrite never reaches the router" {
    const texts = [_][]const u8{
        "GET //. HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET /a/.. HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET /%2e HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET /%2F HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET /%61 HTTP/1.1\r\nHost: a\r\n\r\n",
        "GET /#a HTTP/1.1\r\nHost: a\r\n\r\n",
    };
    for (texts) |text| {
        try testing.expectError(error.TargetInvalid, parsed(text));
    }
}

test "router: the page response fits a buffer exactly, and one byte less is refused" {
    const request = try parsed("GET / HTTP/1.1\r\nHost: a\r\n\r\n");
    const response = route(&request);
    const total = page_head.len + page.len;
    var buffer: [total]u8 = undefined;
    try testing.expectEqual(@as(u32, total), try http_response.write(&buffer, response));
    try testing.expectError(error.ResponseTooLarge, http_response.write(buffer[0 .. total - 1], response));
}
