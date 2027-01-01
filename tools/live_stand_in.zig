//! The live check's stand-in for EVE's SSO, ESI and static data, and for Discord
//! (tools/live_check.sh starts it, behind nginx, which ends TLS for those names).
//!
//! It answers as CCP's spec for 2026-11-19 says and as the real servers do: Expires, ETag
//! (and 304 for a matching If-None-Match), Last-Modified and X-Pages on paged routes, and
//! the X-Ratelimit headers on routes with a bucket; 403 for another's character, or for a
//! corporation that isn't the token's; 404 for what isn't there. Every request goes
//! through `routes`, one table: a route names its host, method and path, with `{}` for a
//! number, and the function that answers it from `World`. To add a route, add a line to
//! `routes` and its function beside the others; to add something the check can change,
//! add a verb to `control`.
//!
//! The check changes the world between its steps through POST /_control on the stand-in's
//! own port, one command a line (see `control`), and reads GET /_control/stats (requests,
//! refusals it meant, refusals it didn't) and GET /_control/discord (every post's body, a
//! line each). A refusal it didn't mean is a request it can't answer: an unknown route, a
//! missing header the spec requires, a token for another character, or a malformed body.
//!
//! One connection at a time, each closed after its answer, as nginx asks: the server's
//! requests are short, and a check that runs for minutes needs no more.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const live = @import("live_world.zig");

pub const request_size_max: u32 = 64 * 1024;
const answer_size_max: u32 = 256 * 1024;
const accepts_max: u64 = 10_000_000;
const io_calls_max: u32 = 4096;
const wait_ms: i32 = 5_000;

/// The ESI compatibility date the app sends, which the spec requires on every request.
const compatibility_date = "2026-11-19";

pub const Request = struct {
    method: []const u8,
    path: []const u8,
    query: []const u8,
    host: []const u8,
    authorization: ?[]const u8,
    if_none_match: ?[]const u8,
    compatibility: ?[]const u8,
    body: []const u8,
};

/// What a handler wrote: a status, a body, and how the headers describe it.
pub const Answer = struct {
    status: u16 = 200,
    body: std.Io.Writer,
    /// Seconds until Expires; 0 sends none.
    cache_s: u32 = 0,
    pages: u16 = 0,
    group: ?[]const u8 = null,
    location: ?[]const u8 = null,
    content_type: []const u8 = "application/json; charset=utf-8",
};

const Handler = *const fn (world: *live.World, request: *const Request, answer: *Answer) void;

const Route = struct {
    host: []const u8,
    method: []const u8,
    path: []const u8,
    handler: Handler,
};

/// Every route the stand-in answers. `{}` matches one number.
const routes = [_]Route{
    .{ .host = "login.eveonline.com", .method = "POST", .path = "/v2/oauth/token", .handler = live.token },
    .{ .host = "login.eveonline.com", .method = "GET", .path = "/oauth/jwks", .handler = live.keySet },
    .{ .host = "esi.evetech.net", .method = "POST", .path = "/characters/affiliation", .handler = live.affiliation },
    .{ .host = "esi.evetech.net", .method = "POST", .path = "/universe/names", .handler = live.names },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/skills", .handler = live.skills },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/skillqueue", .handler = live.skillQueue },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/location", .handler = live.location },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/ship", .handler = live.ship },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/wallet", .handler = live.wallet },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/wallet/journal", .handler = live.journal },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/attributes", .handler = live.attributes },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/online", .handler = live.online },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/assets", .handler = live.assets },
    .{ .host = "esi.evetech.net", .method = "POST", .path = "/characters/{}/assets/names", .handler = live.assetNames },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/blueprints", .handler = live.blueprints },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/universe/structures/{}", .handler = live.structure },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/markets/prices", .handler = live.prices },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/industry/systems", .handler = live.systems },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/planets", .handler = live.planets },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/planets/{}", .handler = live.planet },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/contracts", .handler = live.ownContracts },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/corporations/{}/contracts", .handler = live.corpContracts },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/corporations/{}/projects", .handler = live.corpProjects },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/corporations/{}/projects/{}", .handler = live.corpProject },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/industry/jobs", .handler = live.industryJobs },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/structures/mercenary-dens", .handler = live.mercenaryDens },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/structures/mercenary-dens/{}", .handler = live.mercenaryDen },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/mercenary-tactical-operations", .handler = live.denOperations },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/mercenary-tactical-operations/{}", .handler = live.denOperation },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/characters/{}/fleet", .handler = live.fleet },
    .{ .host = "esi.evetech.net", .method = "GET", .path = "/fleets/{}/members", .handler = live.fleetMembers },
    .{ .host = "sde.evetech.net", .method = "GET", .path = "/tranquility/latest/", .handler = live.staticData },
    .{ .host = "discord.com", .method = "POST", .path = "/api/webhooks/{}/{}", .handler = live.discordPost },
    .{ .host = "127.0.0.1", .method = "POST", .path = "/_control", .handler = live.control },
    .{ .host = "127.0.0.1", .method = "GET", .path = "/_control/stats", .handler = stats },
    .{ .host = "127.0.0.1", .method = "GET", .path = "/_control/discord", .handler = live.discordPosts },
};

comptime {
    assert(routes.len <= @typeInfo(@FieldType(live.World, "hits")).array.len);
}

/// What the stand-in has answered: requests, refusals it meant and those it didn't, and
/// each route's requests (`hit <host><path> <count>`).
fn stats(world: *live.World, request: *const Request, answer: *Answer) void {
    assert(request.method.len > 0);
    assert(world.meant + world.refused <= world.requests);
    answer.content_type = "text/plain";
    answer.body.print("requests {d}\nmeant {d}\nrefused {d}\n", .{ world.requests, world.meant, world.refused }) catch unreachable;
    for (routes, 0..) |r, at| answer.body.print("hit {s}{s} {d}\n", .{ r.host, r.path, world.hits[at] }) catch unreachable;
}

/// Whether `path` fits `pattern`, segment by segment; `{}` takes a run of digits, and a
/// webhook's token, the last segment, any of its letters.
pub fn matches(pattern: []const u8, path: []const u8) bool {
    assert(pattern.len > 0 and pattern[0] == '/');
    assert(path.len <= request_size_max);
    var wanted = std.mem.splitScalar(u8, pattern, '/');
    var given = std.mem.splitScalar(u8, path, '/');
    var segments: u32 = 0;
    while (segments < 32) : (segments += 1) {
        const want = wanted.next();
        const got = given.next();
        if (want == null or got == null) return want == null and got == null;
        if (std.mem.eql(u8, want.?, "{}")) {
            if (got.?.len == 0 or got.?.len > 100) return false;
            if (wanted.peek() != null) {
                for (got.?) |c| if (!std.ascii.isDigit(c)) return false;
            }
        } else if (!std.mem.eql(u8, want.?, got.?)) return false;
    }
    return false;
}

/// The route for a request, or null.
fn find(request: *const Request) ?*const Route {
    assert(request.method.len > 0);
    assert(request.path.len > 0);
    const host = if (std.mem.findScalar(u8, request.host, ':')) |colon| request.host[0..colon] else request.host;
    for (&routes) |*r| {
        if (!std.mem.eql(u8, r.host, host) or !std.mem.eql(u8, r.method, request.method)) continue;
        if (matches(r.path, request.path)) return r;
    }
    return null;
}

/// Parses a request's head and body from `bytes`, which hold all of it; null until they do
/// or when it is malformed (`malformed` set).
pub fn parse(bytes: []const u8, malformed: *bool) ?Request {
    assert(bytes.len <= request_size_max);
    malformed.* = false;
    const head_end = std.mem.find(u8, bytes, "\r\n\r\n") orelse return null;
    var lines = std.mem.splitSequence(u8, bytes[0..head_end], "\r\n");
    const first = lines.next() orelse unreachable;
    var words = std.mem.splitScalar(u8, first, ' ');
    const method = words.next() orelse "";
    const target = words.next() orelse "";
    if (method.len == 0 or target.len == 0 or target[0] != '/') {
        malformed.* = true;
        return null;
    }
    const question = std.mem.findScalar(u8, target, '?');
    var request: Request = .{
        .method = method,
        .path = target[0 .. question orelse target.len],
        .query = if (question) |q| target[q + 1 ..] else "",
        .host = "",
        .authorization = null,
        .if_none_match = null,
        .compatibility = null,
        .body = "",
    };
    var length: u32 = 0;
    var count: u32 = 0;
    while (lines.next()) |line| : (count += 1) {
        if (count == 64) break;
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " ");
        if (std.ascii.eqlIgnoreCase(name, "host")) request.host = value;
        if (std.ascii.eqlIgnoreCase(name, "authorization")) request.authorization = value;
        if (std.ascii.eqlIgnoreCase(name, "if-none-match")) request.if_none_match = value;
        if (std.ascii.eqlIgnoreCase(name, "x-compatibility-date")) request.compatibility = value;
        if (std.ascii.eqlIgnoreCase(name, "content-length")) length = std.fmt.parseInt(u32, value, 10) catch {
            malformed.* = true;
            return null;
        };
    }
    if (head_end + 4 + length > bytes.len) return null;
    request.body = bytes[head_end + 4 ..][0..length];
    return request;
}

/// Answers one request into `out`: routed, checked as the spec asks, and given its headers.
pub fn respond(world: *live.World, request: *const Request, out: *std.Io.Writer) void {
    assert(request.path.len > 0);
    assert(out.end == 0);
    world.requests += 1;
    var body_buffer: [answer_size_max]u8 = undefined;
    var answer: Answer = .{ .body = .fixed(&body_buffer) };
    const route = find(request);
    if (route == null) {
        world.unexpected(request, "no such route");
        answer.status = 404;
        answer.body.writeAll("{\"error\":\"Not found\"}") catch unreachable;
    } else if (std.mem.eql(u8, route.?.host, "esi.evetech.net") and !compatible(request)) {
        world.unexpected(request, "no X-Compatibility-Date");
        answer.status = 400;
        answer.body.writeAll("{\"error\":\"X-Compatibility-Date is required\"}") catch unreachable;
    } else {
        world.hits[(@intFromPtr(route.?) - @intFromPtr(&routes[0])) / @sizeOf(Route)] += 1;
        route.?.handler(world, request, &answer);
    }
    writeAnswer(world, request, &answer, out);
}

fn compatible(request: *const Request) bool {
    assert(request.host.len > 0);
    const date = request.compatibility orelse return false;
    assert(date.len < request_size_max);
    return std.mem.eql(u8, date, compatibility_date);
}

/// The answer's head and body, with a 304 in place of a body the ETag says is unchanged.
fn writeAnswer(world: *live.World, request: *const Request, answer: *Answer, out: *std.Io.Writer) void {
    assert(answer.status >= 200 and answer.status < 600);
    assert(out.end == 0);
    const body = answer.body.buffered();
    var etag_text: [24]u8 = undefined;
    const etag = std.fmt.bufPrint(&etag_text, "\"{x:0>16}\"", .{std.hash.Fnv1a_64.hash(body)}) catch unreachable;
    const cached = answer.status == 200 and answer.cache_s > 0;
    const unchanged = cached and request.if_none_match != null and std.mem.eql(u8, request.if_none_match.?, etag);
    const status: u16 = if (unchanged) 304 else answer.status;
    out.print("HTTP/1.1 {d} {s}\r\nConnection: close\r\n", .{ status, reason(status) }) catch unreachable;
    if (cached) {
        var date: [29]u8 = undefined;
        out.print("ETag: {s}\r\nExpires: {s}\r\n", .{ etag, live.imfDate(world.now() + answer.cache_s, &date) }) catch unreachable;
        if (answer.pages > 0) {
            out.print("X-Pages: {d}\r\nLast-Modified: {s}\r\n", .{ answer.pages, live.imfDate(world.started, &date) }) catch unreachable;
        }
    }
    if (answer.group) |group| {
        out.print("X-Ratelimit-Group: {s}\r\nX-Ratelimit-Limit: 600/15m\r\nX-Ratelimit-Remaining: 598\r\nX-Ratelimit-Used: 2\r\n", .{group}) catch unreachable;
    }
    if (answer.location) |location| out.print("Location: {s}\r\n", .{location}) catch unreachable;
    const sent = if (unchanged) "" else body;
    out.print("Content-Type: {s}\r\nContent-Length: {d}\r\n\r\n", .{ answer.content_type, sent.len }) catch unreachable;
    out.writeAll(sent) catch unreachable;
}

fn reason(status: u16) []const u8 {
    assert(status >= 100);
    assert(status < 600);
    return switch (status) {
        200 => "OK",
        204 => "No Content",
        302 => "Found",
        304 => "Not Modified",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        503 => "Service Unavailable",
        else => "Other",
    };
}

/// Serves until SIGTERM ends the process: one connection at a time.
pub fn serve(world: *live.World, port: u16) !void {
    assert(port > 0);
    assert(world.started > 0);
    const listener = try listen(port);
    var accepted: u64 = 0;
    while (accepted < accepts_max) : (accepted += 1) {
        const rc = linux.accept4(listener, null, null, linux.SOCK.CLOEXEC);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR, .CONNABORTED => continue,
            else => return error.AcceptFailed,
        }
        const fd: linux.fd_t = @intCast(rc);
        serveOne(world, fd);
        _ = linux.close(fd);
    }
}

fn listen(port: u16) !linux.fd_t {
    assert(port > 0);
    const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
    const fd: linux.fd_t = @intCast(rc);
    const one: u32 = 1;
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&one), @sizeOf(u32));
    const address: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    if (linux.errno(linux.bind(fd, @ptrCast(&address), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return error.BindFailed;
    if (linux.errno(linux.listen(fd, 64)) != .SUCCESS) return error.ListenFailed;
    assert(fd >= 0);
    return fd;
}

fn serveOne(world: *live.World, fd: linux.fd_t) void {
    assert(fd >= 0);
    assert(world.requests < accepts_max);
    var bytes: [request_size_max]u8 = undefined;
    var len: u32 = 0;
    var calls: u32 = 0;
    const request = while (calls < io_calls_max) : (calls += 1) {
        var malformed = false;
        if (parse(bytes[0..len], &malformed)) |parsed| break parsed;
        if (malformed or len == bytes.len) return world.unexpectedRaw("a malformed request");
        var poll_fds = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        const polled = linux.poll(&poll_fds, 1, wait_ms);
        if (linux.errno(polled) != .SUCCESS or polled == 0) return;
        const rc = linux.read(fd, bytes[len..].ptr, bytes.len - len);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS or rc == 0) return;
        len += @intCast(rc);
    } else return;
    var answer_bytes: [answer_size_max + 4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&answer_bytes);
    respond(world, &request, &out);
    writeAll(fd, out.buffered());
}

fn writeAll(fd: linux.fd_t, bytes: []const u8) void {
    assert(fd >= 0);
    assert(bytes.len > 0);
    var written: usize = 0;
    var calls: u32 = 0;
    while (written < bytes.len and calls < io_calls_max) : (calls += 1) {
        const rc = linux.write(fd, bytes[written..].ptr, bytes.len - written);
        switch (linux.errno(rc)) {
            .SUCCESS => written += rc,
            .INTR => {},
            else => return,
        }
    }
}

test "routes match their paths and nothing else" {
    try std.testing.expect(matches("/characters/{}/skills", "/characters/2112000001/skills"));
    try std.testing.expect(!matches("/characters/{}/skills", "/characters/21x/skills"));
    try std.testing.expect(!matches("/characters/{}/skills", "/characters/1/skills/2"));
    try std.testing.expect(!matches("/characters/{}", "/characters/"));
    try std.testing.expect(matches("/api/webhooks/{}/{}", "/api/webhooks/123/live-Token_1"));
    try std.testing.expect(!matches("/api/webhooks/{}/{}", "/api/webhooks/12a/live"));
}

test "a request parses only once all of it is there" {
    var malformed = false;
    const whole = "POST /x?a=1 HTTP/1.1\r\nHost: esi.evetech.net\r\nContent-Length: 3\r\n\r\nabc";
    try std.testing.expect(parse(whole[0 .. whole.len - 1], &malformed) == null);
    try std.testing.expect(!malformed);
    const request = parse(whole, &malformed).?;
    try std.testing.expectEqualStrings("/x", request.path);
    try std.testing.expectEqualStrings("a=1", request.query);
    try std.testing.expectEqualStrings("abc", request.body);
    try std.testing.expect(parse("GET\r\n\r\n", &malformed) == null);
    try std.testing.expect(malformed);
}
