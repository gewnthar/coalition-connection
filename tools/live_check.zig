//! The live check (tools/live_check.sh runs it): the built server, unchanged, on a real
//! Postgres and Valkey, against tools/live_stand_in.zig for EVE and Discord.
//!
//! `live-check stand-in <work> <port>` serves the stand-in on 127.0.0.1:<port>.
//! `live-check check <work> <port> <server pid> <psql command...>` is the browser: it signs
//! in through /login and the callback with the cookies it was given, posts the pages' own
//! forms with the site's Origin, changes the stand-in's world between steps, and moves due
//! times back in Postgres (esi_reads, alert_watches, alert_hooks) so nothing waits for
//! hours. The sweeps look once a minute and take turns, so a step takes a few minutes.
//!
//! The steps, each one function in `steps`:
//!   1. two people in one corporation tick every feature and every alert; every list is
//!      read, and nothing is told but what is ending;
//!   2. the world moves on, and each event of every alert kind is told once, with the exact
//!      words on the notifications page and in the Discord post; a contract title with a
//!      mention of everyone, a link, HTML and a direction mark stays plain text in both;
//!   3. a second character with a lower ID joins as a contract arrives, and its person is
//!      told once;
//!   4. a corporation with more than 5 pages, which the notifications page says;
//!   5. Corporation projects, ticked in step one: the first read only noted, and a
//!      project half done is told once to each;
//!   6. Industry jobs, ticked in step one: the first read only noted, and a job done is
//!      told once, on the notifications page and in the Discord post alike, and My
//!      characters says it is done;
//!   7. Mercenary dens, ticked in step one: the first read only noted, and a den
//!      reinforced is told once, with when its reinforcement ends;
//!   8. a character leaves its corporation;
//!   9. Last time in game, ticked in step one: the session the read saw, of an hour, is
//!      the person's last hour in game, on their account page, and none of two hours yet;
//!      then person one, made a fleet commander, records the stand-in's fleet: both people
//!      are counted once and the stranger only as a number, and each sees it on their
//!      account page;
//!      nine c: a pasted shopping list counts what is held and stays private;
//!      nine d: a stockpile wanting more Tritanium than is held is told short once, on the
//!      notifications page and in the Discord post, and not again at its next judgment;
//!  10. the ticks go one by one, and the tables that held what was read are empty.
//! At the end the stand-in must have refused nothing it didn't mean to; tools/live_check.sh
//! then checks the server is alive and stops with exit 0, its log holds only the warnings
//! tools/live_check_warnings.txt lists, and Postgres logged no error.
//!
//! To add a step: write `fn stepName(check: *Check) !void` beside the others, changing the
//! world through `check.control` and waiting with `check.waitFor`, and add it to `steps`.
//! To add a route the server reads, add it to the stand-in's `routes` table.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const stand_in = @import("live_stand_in.zig");
const live = @import("live_world.zig");

const origin = "https://auth.example.org";
const response_size_max: u32 = 2 * 1024 * 1024;
const io_calls_max: u32 = 1 << 16;
const wait_ms: i32 = 30_000;
/// How long a step waits for what it expects: the sweeps take turns once a minute, so each
/// new one makes the last list's turn come later. Step one takes about 6 minutes.
const step_wait_s: u32 = 10 * 60;
const poll_s: u32 = 5;
/// How often the last reads move back, and the pages are opened, while a step waits.
const reads_hurry_s: u32 = 20;

const Step = struct { name: []const u8, run: *const fn (check: *Check) anyerror!void };

const steps = [_]Step{
    .{ .name = "one: every feature and alert, only what is ending told", .run = stepEverything },
    .{ .name = "two: every event of every kind told once", .run = stepEvents },
    .{ .name = "three: a second character joins as a contract arrives", .run = stepSecondCharacter },
    .{ .name = "four: a corporation with more than 5 pages", .run = stepManyPages },
    .{ .name = "five: a corporation project half done, told once to each", .run = stepProjects },
    .{ .name = "five b: the contracts and projects pages show what was read", .run = stepPages },
    .{ .name = "six: an industry job done, told once", .run = stepIndustry },
    .{ .name = "seven: a mercenary den reinforced, told once", .run = stepDens },
    .{ .name = "seven b: the front page lists what needs the pilot", .run = stepToday },
    .{ .name = "eight: a character leaves its corporation", .run = stepLeaves },
    .{ .name = "nine: an hour in game, on the account page", .run = stepTimeInGame },
    .{ .name = "nine b: a commander records a fleet", .run = stepFleet },
    .{ .name = "nine c: a pasted shopping list, held counted, private", .run = stepShopping },
    .{ .name = "nine d: a stockpile short, told once", .run = stepStockpile },
    .{ .name = "ten: the ticks go one by one", .run = stepUnticks },
};

pub fn main(init: std.process.Init.Minimal) u8 {
    const vector = init.args.vector;
    if (vector.len < 4) return usage();
    const mode = std.mem.sliceTo(vector[1], 0);
    const work = std.mem.sliceTo(vector[2], 0);
    const port = std.fmt.parseInt(u16, std.mem.sliceTo(vector[3], 0), 10) catch return usage();
    if (std.mem.eql(u8, mode, "stand-in")) {
        runStandIn(work, port) catch |err| {
            std.debug.print("live-check stand-in: {t}\n", .{err});
            return 1;
        };
        return 0;
    }
    if (!std.mem.eql(u8, mode, "check") or vector.len < 6) return usage();
    const server = std.fmt.parseInt(i32, std.mem.sliceTo(vector[4], 0), 10) catch return usage();
    const check = std.heap.page_allocator.create(Check) catch return 1;
    check.init(work, port, server, vector[5..], init.environ.block.slice) catch |err| {
        std.debug.print("live-check: setup failed: {t}\n", .{err});
        return 1;
    };
    return check.runAll();
}

fn usage() u8 {
    std.debug.print("usage: live-check stand-in <work> <port> | check <work> <port> <server pid> <psql...>\n", .{});
    return 2;
}

fn runStandIn(work: []const u8, port: u16) !void {
    assert(port > 0);
    assert(work.len > 0);
    const world = try std.heap.page_allocator.create(live.World);
    var path: [4096]u8 = undefined;
    var hex: [1024]u8 = undefined;
    const modulus = std.mem.trimEnd(u8, try readFile(try bufPrintZ(&path, "{s}/sso-modulus.hex", .{work}), &hex), "\n");
    try live.init(world, nowSeconds(), modulus);
    for (&world.characters, 0..) |c, at| {
        const name = try bufPrintZ(&path, "{s}/tokens/{d}", .{ work, c.id });
        world.token_lens[at] = @intCast((try readFile(name, &world.tokens[at])).len);
    }
    std.debug.print("stand-in: serving on 127.0.0.1:{d}\n", .{port});
    try stand_in.serve(world, port);
}

fn bufPrintZ(buffer: []u8, comptime format: []const u8, args: anytype) ![:0]u8 {
    assert(buffer.len > 1);
    const text = try std.fmt.bufPrint(buffer[0 .. buffer.len - 1], format, args);
    buffer[text.len] = 0;
    return buffer[0..text.len :0];
}

fn readFile(path: [:0]const u8, buffer: []u8) ![]u8 {
    assert(path.len > 0);
    assert(buffer.len > 0);
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var len: usize = 0;
    var calls: u32 = 0;
    while (len < buffer.len and calls < io_calls_max) : (calls += 1) {
        const got = linux.read(fd, buffer[len..].ptr, buffer.len - len);
        if (linux.errno(got) == .INTR) continue;
        if (linux.errno(got) != .SUCCESS) return error.ReadFailed;
        if (got == 0) return buffer[0..len];
        len += got;
    }
    return error.FileTooLarge;
}

pub fn nowSeconds() u64 {
    var ts: linux.timespec = undefined;
    assert(linux.errno(linux.clock_gettime(.REALTIME, &ts)) == .SUCCESS);
    assert(ts.sec > 0);
    return @intCast(ts.sec);
}

fn sleepSeconds(seconds: u32) void {
    assert(seconds > 0);
    assert(seconds <= 60);
    const pause: linux.timespec = .{ .sec = seconds, .nsec = 0 };
    _ = linux.nanosleep(&pause, null);
}

/// One HTTP answer, its head and body in `bytes`.
const Response = struct {
    status: u16,
    head: []const u8,
    body: []const u8,

    fn header(response: *const Response, name: []const u8) ?[]const u8 {
        assert(name.len > 0);
        var lines = std.mem.splitSequence(u8, response.head, "\r\n");
        var count: u32 = 0;
        while (lines.next()) |line| : (count += 1) {
            if (count == 128) break;
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " ");
        }
        return null;
    }
};

/// Reads an answer to its end (each connection is closed after one) and splits it.
fn exchange(fd: linux.fd_t, request: []const u8, buffer: []u8) !Response {
    assert(fd >= 0);
    assert(request.len > 0);
    try writeAll(fd, request);
    var len: usize = 0;
    var calls: u32 = 0;
    while (calls < io_calls_max) : (calls += 1) {
        if (len == buffer.len) return error.ResponseTooLarge;
        var poll_fds = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        const polled = linux.poll(&poll_fds, 1, wait_ms);
        if (linux.errno(polled) == .INTR) continue;
        if (linux.errno(polled) != .SUCCESS or polled == 0) return error.NoAnswer;
        const got = linux.read(fd, buffer[len..].ptr, buffer.len - len);
        if (linux.errno(got) == .INTR) continue;
        if (linux.errno(got) == .CONNRESET and len > 0) break;
        if (linux.errno(got) != .SUCCESS) return error.ReadFailed;
        if (got == 0) break;
        len += got;
        if (complete(buffer[0..len])) break;
    }
    return split(buffer[0..len]);
}

/// Whether `bytes` hold a whole answer by its Content-Length.
fn complete(bytes: []const u8) bool {
    assert(bytes.len > 0);
    const end = std.mem.find(u8, bytes, "\r\n\r\n") orelse return false;
    const response = split(bytes) catch return false;
    const length = std.fmt.parseInt(usize, response.header("Content-Length") orelse return false, 10) catch return false;
    return bytes.len >= end + 4 + length;
}

fn split(bytes: []const u8) !Response {
    assert(bytes.len <= response_size_max);
    const end = std.mem.find(u8, bytes, "\r\n\r\n") orelse return error.AnswerMalformed;
    if (!std.mem.startsWith(u8, bytes, "HTTP/1.1 ") or end < 12) return error.AnswerMalformed;
    const status = std.fmt.parseInt(u16, bytes[9..12], 10) catch return error.AnswerMalformed;
    assert(end + 4 <= bytes.len);
    return .{ .status = status, .head = bytes[0..end], .body = bytes[end + 4 ..] };
}

fn writeAll(fd: linux.fd_t, bytes: []const u8) !void {
    assert(fd >= 0);
    assert(bytes.len > 0);
    var written: usize = 0;
    var calls: u32 = 0;
    while (written < bytes.len) : (calls += 1) {
        if (calls == io_calls_max) return error.WriteFailed;
        const rc = linux.write(fd, bytes[written..].ptr, bytes.len - written);
        switch (linux.errno(rc)) {
            .SUCCESS => written += rc,
            .INTR => {},
            else => return error.WriteFailed,
        }
    }
}

fn connectUnix(path: []const u8) !linux.fd_t {
    assert(path.len > 0);
    var address: linux.sockaddr.un = .{ .path = @splat(0) };
    if (path.len >= address.path.len) return error.PathTooLong;
    @memcpy(address.path[0..path.len], path);
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
    const fd: linux.fd_t = @intCast(rc);
    if (linux.errno(linux.connect(fd, @ptrCast(&address), @sizeOf(linux.sockaddr.un))) != .SUCCESS) {
        _ = linux.close(fd);
        return error.ConnectFailed;
    }
    return fd;
}

fn connectLocal(port: u16) !linux.fd_t {
    assert(port > 0);
    const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
    const fd: linux.fd_t = @intCast(rc);
    const address: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    if (linux.errno(linux.connect(fd, @ptrCast(&address), @sizeOf(linux.sockaddr.in))) != .SUCCESS) {
        _ = linux.close(fd);
        return error.ConnectFailed;
    }
    return fd;
}

/// A browser's cookie jar for one person: the session the callback set.
const Person = struct {
    session: [64]u8 = undefined,
    session_len: u8 = 0,
    webhook: []const u8,
    webhook_id: []const u8,
    /// Alerts already checked: rows of the notifications page, and lines of Discord posts.
    page_seen: u32 = 0,
    posts_seen: u32 = 0,

    fn cookie(person: *const Person) []const u8 {
        assert(person.session_len <= person.session.len);
        return person.session[0..person.session_len];
    }
};

const Check = struct {
    work: []const u8,
    socket: [256]u8,
    socket_len: u8,
    port: u16,
    server: i32,
    psql: []const ?[*:0]const u8,
    environ: []const ?[*:0]const u8,
    buffer: [response_size_max]u8,
    request: [64 * 1024]u8,
    sql_out: [64 * 1024]u8,
    one: Person,
    two: Person,
    started: u64,
    /// When the last reads were last moved back (`hurry`).
    reads_hurried: u64 = 0,
    /// When step nine d's stockpile was judged the time it told (epoch seconds).
    pile_judged: i64 = 0,
    pages_opened: u64 = 0,

    fn init(check: *Check, work: []const u8, port: u16, server: i32, psql: []const ?[*:0]const u8, environ: []const ?[*:0]const u8) !void {
        assert(port > 0);
        assert(server > 0);
        check.* = .{
            .work = work,
            .socket = undefined,
            .socket_len = 0,
            .port = port,
            .server = server,
            .psql = psql,
            .environ = environ,
            .buffer = undefined,
            .request = undefined,
            .sql_out = undefined,
            .one = .{ .webhook = "https://discord.com/api/webhooks/123456789012345601/live-check-token-one", .webhook_id = "123456789012345601" },
            .two = .{ .webhook = "https://discord.com/api/webhooks/123456789012345602/live-check-token-two", .webhook_id = "123456789012345602" },
            .started = nowSeconds(),
        };
        const path = try std.fmt.bufPrint(&check.socket, "{s}/app.sock", .{work});
        check.socket_len = @intCast(path.len);
    }

    fn runAll(check: *Check) u8 {
        assert(check.started > 0);
        assert(steps.len == 15);
        check.waitReady() catch |err| {
            std.debug.print("live-check: the server never served: {t}\n", .{err});
            return 1;
        };
        for (steps) |step| {
            const begun = nowSeconds();
            std.debug.print("live-check: step {s}\n", .{step.name});
            step.run(check) catch |err| {
                std.debug.print("live-check: step {s} failed: {t}\n", .{ step.name, err });
                return 1;
            };
            std.debug.print("live-check: step {s} passed in {d} s\n", .{ step.name, nowSeconds() - begun });
        }
        check.checkStandIn() catch |err| {
            std.debug.print("live-check: the stand-in: {t}\n", .{err});
            return 1;
        };
        std.debug.print("live-check: every step passed\n", .{});
        return 0;
    }

    fn waitReady(check: *Check) !void {
        assert(check.socket_len > 0);
        var tries: u32 = 0;
        while (tries < 600) : (tries += 1) {
            if (linux.errno(linux.kill(check.server, @fromBackingInt(@intCast(0)))) != .SUCCESS) return error.ServerStopped;
            if (connectUnix(check.socket[0..check.socket_len])) |fd| {
                _ = linux.close(fd);
                return;
            } else |_| {}
            const pause: linux.timespec = .{ .sec = 0, .nsec = 100 * std.time.ns_per_ms };
            _ = linux.nanosleep(&pause, null);
        }
        return error.Timeout;
    }

    /// A request to the server as nginx passes it on: the site's Host, the client's address,
    /// the person's session cookie (and `extra` cookies), and on a POST the site's Origin.
    fn app(check: *Check, method: []const u8, target: []const u8, cookies: []const u8, body: []const u8) !Response {
        assert(method.len > 0);
        assert(target.len > 0 and target[0] == '/');
        const fd = try connectUnix(check.socket[0..check.socket_len]);
        defer _ = linux.close(fd);
        var out: std.Io.Writer = .fixed(&check.request);
        try out.print("{s} {s} HTTP/1.1\r\nHost: auth.example.org\r\nX-Real-IP: 127.0.0.1\r\nUser-Agent: live-check\r\nConnection: close\r\n", .{ method, target });
        if (cookies.len > 0) try out.print("Cookie: {s}\r\n", .{cookies});
        if (std.mem.eql(u8, method, "POST")) {
            try out.print("Origin: {s}\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n", .{ origin, body.len });
        }
        try out.print("\r\n{s}", .{body});
        return exchange(fd, out.buffered(), &check.buffer);
    }

    /// A person's request with their session.
    fn page(check: *Check, person: *const Person, method: []const u8, target: []const u8, body: []const u8) !Response {
        assert(person.session_len > 0);
        var cookies: [128]u8 = undefined;
        const jar = try std.fmt.bufPrint(&cookies, "__Host-session={s}", .{person.cookie()});
        const response = try check.app(method, target, jar, body);
        if (response.status >= 400) {
            std.debug.print("live-check: {s} {s} answered {d}\n", .{ method, target, response.status });
            return error.PageRefused;
        }
        return response;
    }

    /// The stand-in's own routes, on its port.
    fn standIn(check: *Check, method: []const u8, target: []const u8, body: []const u8) !Response {
        assert(method.len > 0);
        assert(target.len > 0);
        const fd = try connectLocal(check.port);
        defer _ = linux.close(fd);
        var out: std.Io.Writer = .fixed(&check.request);
        try out.print("{s} {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\nContent-Length: {d}\r\n\r\n{s}", .{ method, target, body.len, body });
        return exchange(fd, out.buffered(), &check.buffer);
    }

    fn control(check: *Check, commands: []const u8) !void {
        assert(commands.len > 0);
        assert(commands[commands.len - 1] == '\n');
        const response = try check.standIn("POST", "/_control", commands);
        if (response.status != 204) return error.ControlRefused;
    }

    /// Signs `character` in through /login and the callback, as a browser would; with a
    /// session, the character joins that person. The server takes connections before its
    /// Postgres driver is attached, and answers a callback 503 until then: a browser would
    /// try again, so the check does too, from /login, for at most `login_tries`.
    fn login(check: *Check, person: *Person, character: u32) !void {
        assert(character > 0);
        assert(person.session_len <= person.session.len);
        var tries: u32 = 0;
        while (tries < login_tries) : (tries += 1) {
            check.loginOnce(person, character) catch |err| switch (err) {
                error.LoginUnavailable => {
                    sleepSeconds(1);
                    continue;
                },
                else => return err,
            };
            assert(person.session_len > 0);
            return;
        }
        return error.LoginRefused;
    }

    fn loginOnce(check: *Check, person: *Person, character: u32) !void {
        assert(character > 0);
        assert(person.session_len <= person.session.len);
        var cookies: [192]u8 = undefined;
        const session = if (person.session_len > 0) try std.fmt.bufPrint(&cookies, "__Host-session={s}", .{person.cookie()}) else "";
        const first = try check.app("GET", "/login?features=62", session, "");
        if (first.status != 302 or first.header("Location") == null or first.header("Set-Cookie") == null) {
            std.debug.print("live-check: /login answered:\n{s}\n", .{first.head});
            return error.LoginRefused;
        }
        const location = first.header("Location") orelse return error.LoginRefused;
        if (!std.mem.startsWith(u8, location, "https://login.eveonline.com/v2/oauth/authorize?")) return error.LoginRefused;
        var state_buffer: [64]u8 = undefined;
        const state = try copyValue(location, "state=", '&', &state_buffer);
        var login_cookie: [64]u8 = undefined;
        const set = first.header("Set-Cookie") orelse return error.LoginRefused;
        const wait = try copyValue(set, "__Host-login=", ';', &login_cookie);
        if (!std.mem.eql(u8, wait, state)) return error.LoginRefused;
        var target: [256]u8 = undefined;
        var jar: [256]u8 = undefined;
        const callback = try std.fmt.bufPrint(&target, "/sso/callback?code=c{d}&state={s}", .{ character, state });
        const both = if (session.len > 0) try std.fmt.bufPrint(&jar, "__Host-login={s}; {s}", .{ wait, session }) else try std.fmt.bufPrint(&jar, "__Host-login={s}", .{wait});
        const back = try check.app("GET", callback, both, "");
        if (back.status == 503) return error.LoginUnavailable;
        if (back.status != 302) {
            std.debug.print("live-check: the callback answered {d}: {s}\n", .{ back.status, back.body[0..@min(back.body.len, 400)] });
            return error.LoginRefused;
        }
        // The callback also clears the login cookie, in a Set-Cookie of its own.
        const value = copyValue(back.head, "Set-Cookie: __Host-session=", ';', &person.session) catch {
            std.debug.print("live-check: the callback answered:\n{s}\n", .{back.head});
            return error.LoginRefused;
        };
        person.session_len = @intCast(value.len);
    }

    /// Runs `sql` through psql and returns what it printed (unaligned, tuples only).
    fn sql(check: *Check, text: []const u8) ![]const u8 {
        assert(text.len > 0);
        assert(check.psql.len > 0);
        var to_child: [2]i32 = undefined;
        var from_child: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&to_child, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
        if (linux.errno(linux.pipe2(&from_child, .{ .CLOEXEC = true })) != .SUCCESS) {
            closeBoth(to_child);
            return error.PipeFailed;
        }
        const pid = linux.fork();
        if (linux.errno(pid) != .SUCCESS) {
            closeBoth(to_child);
            closeBoth(from_child);
            return error.ForkFailed;
        }
        if (pid == 0) check.execPsql(to_child[0], from_child[1]);
        _ = linux.close(to_child[0]);
        _ = linux.close(from_child[1]);
        // A psql that stopped early closes its input: the wait below reports it.
        const written = if (writeAll(to_child[1], text)) true else |_| false;
        _ = linux.close(to_child[1]);
        var len: usize = 0;
        var calls: u32 = 0;
        while (len < check.sql_out.len and calls < io_calls_max) : (calls += 1) {
            const got = linux.read(from_child[0], check.sql_out[len..].ptr, check.sql_out.len - len);
            if (linux.errno(got) == .INTR) continue;
            if (linux.errno(got) != .SUCCESS or got == 0) break;
            len += got;
        }
        _ = linux.close(from_child[0]);
        var raw: i32 = 0;
        _ = linux.waitpid(@intCast(pid), &raw, 0);
        const status: u32 = @bitCast(raw);
        if (!linux.W.IFEXITED(status) or linux.W.EXITSTATUS(status) != 0) {
            std.debug.print("live-check: psql failed on: {s}\n", .{text});
            return error.SqlFailed;
        }
        if (!written) return error.SqlWriteFailed;
        // A full buffer may have cut the answer short: never judge on part of it.
        if (len == check.sql_out.len) return error.SqlAnswerTooLong;
        return std.mem.trimEnd(u8, check.sql_out[0..len], "\n");
    }

    fn closeBoth(fds: [2]i32) void {
        assert(fds[0] >= 0);
        assert(fds[1] >= 0);
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
    }

    fn execPsql(check: *Check, stdin: i32, stdout: i32) noreturn {
        assert(stdin >= 0 and stdout >= 0);
        assert(check.psql.len < 32);
        _ = linux.dup2(stdin, 0);
        _ = linux.dup2(stdout, 1);
        var argv: [48:null]?[*:0]const u8 = @splat(null);
        const fixed = [_][*:0]const u8{ "sh", "-c", "exec \"$@\" -X -q -t -A -v ON_ERROR_STOP=1", "sh" };
        for (fixed, 0..) |word, at| argv[at] = word;
        for (check.psql, 0..) |word, at| argv[fixed.len + at] = word;
        _ = linux.execve("/bin/sh", &argv, @ptrCast(check.environ.ptr));
        linux.exit_group(127);
    }

    /// Moves every due time back, so the sweeps take what they would take hours from now:
    /// the watches', the Discord posts', the affiliations', and the caches' expiry.
    fn hurry(check: *Check) !void {
        assert(check.started > 0);
        _ = try check.sql("UPDATE esi_reads SET expires_at = now() - interval '1 second' WHERE expires_at > now();" ++
            "UPDATE alert_watches SET due_at = now() - interval '1 second' WHERE due_at > now();" ++
            "UPDATE alert_hooks SET due_at = now() - interval '1 second' WHERE due_at > now();" ++
            "UPDATE alert_hooks SET not_before = NULL WHERE not_before > now();");
        if (nowSeconds() < check.reads_hurried + reads_hurry_s) return;
        check.reads_hurried = nowSeconds();
        // A part is read again only once its gap since the last read passed too
        // (src/esi/character_parts.zig): the last reads move back, the skill queue's no
        // further than its judge's hour of freshness allows, and last time in game's past its
        // 25 minutes. Routes by number (src/esi/route.zig): 2 the skill queue, 8 online. Not
        // every round, so the reads stay within ESI's rate limits, as a pilot's would. Industry
        // jobs (21) keep their read times: a job counts as done only at a read made after its
        // end (src/alerts/industry_watch.zig), and their gap is ESI's five minutes anyway.
        _ = try check.sql("UPDATE esi_reads SET read_at = now() - CASE route WHEN 2 THEN interval '301 seconds' WHEN 8 THEN interval '26 minutes' " ++
            "ELSE interval '61 minutes' END WHERE route <> 21 AND read_at > now() - CASE route WHEN 2 THEN interval '301 seconds' " ++
            "WHEN 8 THEN interval '26 minutes' ELSE interval '61 minutes' END;" ++
            "UPDATE characters SET affiliation_due_at = now() - interval '1 second' WHERE affiliation_due_at > now();");
    }

    /// Waits until `ready` holds, hurrying the sweeps meanwhile, for at most a step's time.
    fn waitFor(check: *Check, comptime what: []const u8, ready: *const fn (check: *Check) anyerror!bool) !void {
        assert(what.len > 0);
        const deadline = nowSeconds() + step_wait_s;
        var rounds: u32 = 0;
        while (rounds < step_wait_s / poll_s) : (rounds += 1) {
            if (linux.errno(linux.kill(check.server, @fromBackingInt(@intCast(0)))) != .SUCCESS) return error.ServerStopped;
            if (try ready(check)) return;
            if (nowSeconds() >= deadline) break;
            try check.hurry();
            sleepSeconds(poll_s);
        }
        std.debug.print("live-check: waited {d} s for {s}\n", .{ step_wait_s, what });
        return error.Timeout;
    }

    /// The tricky title stays plain text: escaped on the page, and posted to Discord with
    /// no mention parsed and no link's preview.
    fn trickyPlain(check: *Check) !void {
        assert(check.one.session_len > 0);
        const page_body = (try check.page(&check.one, "GET", "/notifications", "")).body;
        if (std.mem.find(u8, page_body, "@everyone see") == null) return error.TrickyMissing;
        if (std.mem.find(u8, page_body, "<b>now") != null) return error.TrickyHtml;
        const posts = (try check.standIn("GET", "/_control/discord", "")).body;
        const post_at = std.mem.find(u8, posts, "everyone see") orelse return error.TrickyMissing;
        const line_start = if (std.mem.findScalarLast(u8, posts[0..post_at], '\n')) |at| at + 1 else 0;
        const line_end = std.mem.findScalarPos(u8, posts, post_at, '\n') orelse posts.len;
        const line = posts[line_start..line_end];
        if (std.mem.find(u8, line, "\"allowed_mentions\":{\"parse\":[]}") == null) return error.TrickyMention;
        if (std.mem.find(u8, line, "\"flags\":4") == null) return error.TrickyLink;
    }

    fn checkStandIn(check: *Check) !void {
        assert(check.port > 0);
        const response = try check.standIn("GET", "/_control/stats", "");
        std.debug.print("live-check: stand-in {s}", .{response.body});
        const at = std.mem.find(u8, response.body, "refused ") orelse return error.StatsMalformed;
        if (!std.mem.startsWith(u8, response.body[at..], "refused 0\n")) return error.RefusedUnmeant;
    }
};

/// The value after `key` in `text` up to `end` (or its end), copied into `out`.
fn copyValue(text: []const u8, key: []const u8, end: u8, out: []u8) ![]const u8 {
    assert(key.len > 0);
    assert(out.len > 0);
    const at = std.mem.find(u8, text, key) orelse return error.ValueMissing;
    const rest = text[at + key.len ..];
    const value = rest[0 .. std.mem.findScalar(u8, rest, end) orelse rest.len];
    if (value.len == 0 or value.len > out.len) return error.ValueMalformed;
    @memcpy(out[0..value.len], value);
    return out[0..value.len];
}

// The steps.

fn stepEverything(check: *Check) !void {
    assert(check.one.session_len == 0);
    const t = check.started;
    var commands: [1024]u8 = undefined;
    try check.control(try std.fmt.bufPrint(&commands,
        \\queue {[one]d} {[one_queue]d}
        \\extractor {[one]d} {[one_extractor]d}
        \\queue {[two]d} {[far]d}
        \\extractor {[two]d} {[later]d}
        \\queue {[alt]d} {[far]d}
        \\extractor {[alt]d} {[later]d}
        \\
    , .{ .one = live.pilot_one, .two = live.pilot_two, .alt = live.pilot_alt, .one_queue = t + 20 * 3600, .one_extractor = t + 3 * 3600, .far = t + 10 * 86_400, .later = t + 2 * 86_400 }));
    var project: [64]u8 = undefined;
    try check.control(try std.fmt.bufPrint(&project, "project {d} 10\njob {d} {d}\n", .{ live.corp_one, live.pilot_one, t + 3600 }));
    try check.login(&check.one, live.pilot_one);
    try check.login(&check.two, live.pilot_two);
    inline for (.{ &check.one, &check.two }) |person| try tickEverything(check, person);
    try check.waitFor("every list read", everyListRead);
    try stepOneTold(check);
}

fn tickEverything(check: *Check, person: *Person) !void {
    assert(person.session_len > 0);
    _ = try check.page(person, "POST", "/characters/features", "feature=1&feature=2&feature=3&feature=4&feature=5&feature=6&feature=7&feature=8");
    _ = try check.page(person, "POST", "/notifications/kinds", "kind=1&kind=2&kind=3&kind=4&kind=5&kind=6&kind=7&discord=1&discord=2&discord=3&discord=4&discord=5&discord=6&discord=7");
    var body: [256]u8 = undefined;
    var escaped: [256]u8 = undefined;
    const hook = try percent(person.webhook, &escaped);
    const set = try check.page(person, "POST", "/notifications/discord", try std.fmt.bufPrint(&body, "action=set&webhook={s}", .{hook}));
    if (set.header("Location")) |location| if (std.mem.find(u8, location, "refused") != null) return error.WebhookRefused;
}

fn percent(text: []const u8, out: []u8) ![]const u8 {
    assert(out.len > 0);
    var writer: std.Io.Writer = .fixed(out);
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.') try writer.writeByte(c) else try writer.print("%{X:0>2}", .{c});
    }
    return writer.buffered();
}

/// Routes the server never asks while this waits: no page reads the wallet's journal yet,
/// items are named only once the static data says which are ships and containers, and a
/// fleet is read only when a commander records it (step nine b).
const routes_unasked = [_][]const u8{
    "esi.evetech.net/characters/{}/wallet/journal",
    "esi.evetech.net/characters/{}/assets/names",
    "esi.evetech.net/characters/{}/fleet",
    "esi.evetech.net/fleets/{}/members",
};

/// Every list read: each route of the stand-in's (but its own and those above) answered a
/// request. The pages read what they show when a pilot opens them, as a browser does.
fn everyListRead(check: *Check) !bool {
    assert(check.started > 0);
    if (nowSeconds() >= check.pages_opened + reads_hurry_s) {
        check.pages_opened = nowSeconds();
        inline for (.{ &check.one, &check.two }) |person| {
            inline for (.{ "/my-characters", "/inventory", "/planets", "/industry" }) |target| _ = try check.page(person, "GET", target, "");
        }
    }
    const response = try check.standIn("GET", "/_control/stats", "");
    var lines = std.mem.splitScalar(u8, response.body, '\n');
    var unread: u32 = 0;
    var count: u32 = 0;
    while (lines.next()) |line| : (count += 1) {
        if (count == 128) return error.StatsMalformed;
        if (!std.mem.startsWith(u8, line, "hit ") or !std.mem.endsWith(u8, line, " 0")) continue;
        const route = line["hit ".len .. line.len - " 0".len];
        if (std.mem.startsWith(u8, route, "127.0.0.1")) continue;
        const skipped = for (routes_unasked) |r| {
            if (std.mem.eql(u8, r, route)) break true;
        } else false;
        if (skipped) continue;
        std.debug.print("live-check: not read yet: {s}\n", .{route});
        unread += 1;
    }
    return unread == 0;
}

/// What a person has been told so far: rows of the notifications page, and Discord posts.
const Told = struct {
    entries: [told_max][256]u8 = undefined,
    lens: [told_max]u16 = @splat(0),
    len: u32 = 0,

    fn add(told: *Told, character: []const u8, words: []const u8) !void {
        assert(told.len <= told_max);
        if (told.len == told_max) return error.TooManyAlerts;
        var writer: std.Io.Writer = .fixed(&told.entries[told.len]);
        try writer.print("{s}: {s}", .{ character, words });
        told.lens[told.len] = @intCast(writer.end);
        told.len += 1;
    }

    fn get(told: *const Told, at: u32) []const u8 {
        assert(at < told.len);
        return told.entries[at][0..told.lens[at]];
    }
};

const told_max: u32 = 64;

/// HTML's five escapes undone, and a link's tags dropped, into `out`.
fn plainHtml(text: []const u8, out: []u8) ![]const u8 {
    assert(out.len > 0);
    var writer: std.Io.Writer = .fixed(out);
    var at: usize = 0;
    while (at < text.len) {
        const entities = [_][2][]const u8{ .{ "&amp;", "&" }, .{ "&lt;", "<" }, .{ "&gt;", ">" }, .{ "&quot;", "\"" }, .{ "&#39;", "'" }, .{ "&#x27;", "'" } };
        const entity = for (entities) |e| {
            if (std.mem.startsWith(u8, text[at..], e[0])) break e;
        } else null;
        if (entity) |e| {
            try writer.writeAll(e[1]);
            at += e[0].len;
        } else if (text[at] == '<') {
            at = std.mem.findScalarPos(u8, text, at, '>') orelse text.len;
            at += 1;
        } else {
            try writer.writeByte(text[at]);
            at += 1;
        }
    }
    return writer.buffered();
}

/// A person's alerts as the notifications page shows them, oldest first.
fn pageTold(check: *Check, person: *const Person, told: *Told) !void {
    assert(told.len == 0);
    const response = try check.page(person, "GET", "/notifications", "");
    var rows = std.mem.splitSequence(u8, response.body, "<tr><td>");
    _ = rows.next();
    var newest_first: Told = .{};
    var count: u32 = 0;
    while (rows.next()) |row| : (count += 1) {
        if (count == told_max) return error.TooManyAlerts;
        var cells = std.mem.splitSequence(u8, row, "</td><td>");
        _ = cells.next() orelse continue;
        var name: [128]u8 = undefined;
        var words: [512]u8 = undefined;
        const character = try plainHtml(cells.next() orelse continue, &name);
        try newest_first.add(character, try plainHtml(cells.next() orelse continue, &words));
    }
    var at: u32 = newest_first.len;
    while (at > 0) : (at -= 1) {
        const entry = newest_first.get(at - 1);
        const colon = std.mem.find(u8, entry, ": ").?;
        try told.add(entry[0..colon], entry[colon + 2 ..]);
    }
}

/// A person's alerts as their Discord posts told them, oldest first: each post's lines
/// between its heading and its link, without the time, with Discord's escapes undone.
fn postsTold(check: *Check, person: *const Person, told: *Told) !void {
    assert(told.len == 0);
    const response = try check.standIn("GET", "/_control/discord", "");
    var lines = std.mem.splitScalar(u8, response.body, '\n');
    var count: u32 = 0;
    while (lines.next()) |line| : (count += 1) {
        if (count == told_max) return error.TooManyAlerts;
        if (!std.mem.startsWith(u8, line, person.webhook_id) or line.len <= person.webhook_id.len) continue;
        var memory: [16 * 1024]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&memory);
        const Post = struct { content: []const u8 };
        const post = try std.json.parseFromSliceLeaky(Post, fixed.allocator(), line[person.webhook_id.len + 1 ..], .{ .ignore_unknown_fields = true });
        var post_lines = std.mem.splitScalar(u8, post.content, '\n');
        _ = post_lines.next();
        var post_count: u32 = 0;
        while (post_lines.next()) |entry| : (post_count += 1) {
            if (post_count == told_max) return error.TooManyAlerts;
            if (std.mem.startsWith(u8, entry, "<https://")) continue;
            // "2026-12-27 05:13  Live Pilot One: ..."
            if (entry.len < 18) return error.PostMalformed;
            var plain: [512]u8 = undefined;
            const text = try unescapeDiscord(entry[18..], &plain);
            const colon = std.mem.find(u8, text, ": ") orelse return error.PostMalformed;
            try told.add(text[0..colon], text[colon + 2 ..]);
        }
    }
}

/// Discord's markdown escapes, a backslash before a character, undone.
fn unescapeDiscord(text: []const u8, out: []u8) ![]const u8 {
    assert(out.len > 0);
    var writer: std.Io.Writer = .fixed(out);
    var at: usize = 0;
    while (at < text.len) : (at += 1) {
        if (text[at] == '\\' and at + 1 < text.len) at += 1;
        try writer.writeByte(text[at]);
    }
    return writer.buffered();
}

/// Whether `got` (from entry `from` on) is `expected`, in any order, each entry once; an
/// expected entry may start with `*` for any character.
fn sameTold(got: *const Told, from: u32, expected: []const []const u8) bool {
    assert(from <= got.len);
    assert(expected.len <= told_max);
    if (got.len - from != expected.len) return false;
    var used: [told_max]bool = @splat(false);
    var at: u32 = from;
    while (at < got.len) : (at += 1) {
        const entry = got.get(at);
        const found = for (expected, 0..) |want, index| {
            if (used[index]) continue;
            const words = want[std.mem.find(u8, want, ": ").?..];
            const fits = if (want[0] == '*') std.mem.endsWith(u8, entry, words) else std.mem.eql(u8, entry, want);
            if (fits) break index;
        } else return false;
        used[found] = true;
    }
    return true;
}

fn printTold(label: []const u8, got: *const Told, from: u32) void {
    assert(label.len > 0);
    assert(from <= got.len);
    std.debug.print("live-check: {s}:\n", .{label});
    var at: u32 = from;
    while (at < got.len) : (at += 1) std.debug.print("  {s}\n", .{got.get(at)});
}

/// Waits until each person has been told what `expected_one` and `expected_two` say, once
/// each and nothing more, on the notifications page and on Discord alike; then, when asked,
/// waits for a sweep's round more and checks nothing else came.
fn expectTold(check: *Check, expected_one: []const []const u8, expected_two: []const []const u8, settle_after: Settle) !void {
    assert(expected_one.len + expected_two.len > 0);
    const deadline = nowSeconds() + step_wait_s;
    var rounds: u32 = 0;
    while (rounds < step_wait_s / poll_s) : (rounds += 1) {
        if (try toldAll(check, expected_one, expected_two, nowSeconds() >= deadline)) break;
        if (nowSeconds() >= deadline) return error.Timeout;
        try check.hurry();
        sleepSeconds(poll_s);
    } else {
        _ = try toldAll(check, expected_one, expected_two, true);
        return error.Timeout;
    }
    if (settle_after == .settle) {
        var settle: u32 = 0;
        while (settle < settle_s / poll_s) : (settle += 1) {
            try check.hurry();
            sleepSeconds(poll_s);
        }
        if (!try toldAll(check, expected_one, expected_two, true)) return error.ToldMore;
    }
    check.one.page_seen += @intCast(expected_one.len);
    check.one.posts_seen += @intCast(expected_one.len);
    check.two.page_seen += @intCast(expected_two.len);
    check.two.posts_seen += @intCast(expected_two.len);
}

/// A sweep's round, and the batch of Discord posts it gathers.
const settle_s: u32 = 75;

/// A login answered 503 is tried again once a second, this many times at most.
const login_tries: u32 = 60;

/// Whether a step waits a round more to see nothing else is told. Only the last step that
/// tells needs to: each step's check takes exactly the alerts told since the last, so
/// anything told twice or late shows there.
const Settle = enum { settle, next_step_checks };

fn toldOne(check: *Check, person: *const Person, expected: []const []const u8, report: bool) !bool {
    assert(person.session_len > 0);
    var page_told: Told = .{};
    var posts_told: Told = .{};
    try pageTold(check, person, &page_told);
    try postsTold(check, person, &posts_told);
    if (page_told.len < person.page_seen or posts_told.len < person.posts_seen) return error.AlertsLost;
    const page_ok = sameTold(&page_told, person.page_seen, expected);
    const posts_ok = sameTold(&posts_told, person.posts_seen, expected);
    if (report and !(page_ok and posts_ok)) {
        printTold("the page told", &page_told, person.page_seen);
        printTold("Discord told", &posts_told, person.posts_seen);
        std.debug.print("live-check: expected:\n", .{});
        for (expected) |want| std.debug.print("  {s}\n", .{want});
    }
    return page_ok and posts_ok;
}

fn toldAll(check: *Check, expected_one: []const []const u8, expected_two: []const []const u8, report: bool) !bool {
    assert(check.one.session_len > 0);
    assert(check.two.session_len > 0);
    const one = try toldOne(check, &check.one, expected_one, report);
    const two = try toldOne(check, &check.two, expected_two, report);
    return one and two;
}

/// A time as the alerts write it: "2026-12-28 01:10", in UTC.
fn minute(seconds: u64, out: *[16]u8) []const u8 {
    assert(seconds > 0);
    var iso: [20]u8 = undefined;
    const text = live.isoDate(seconds, &iso);
    @memcpy(out[0..10], text[0..10]);
    out[10] = ' ';
    @memcpy(out[11..16], text[11..16]);
    return out;
}

fn stepOneTold(check: *Check) !void {
    assert(check.started > 0);
    var queue: [16]u8 = undefined;
    var extractor: [16]u8 = undefined;
    var buffer: [2][160]u8 = undefined;
    const t = check.started;
    const expected = [_][]const u8{
        try std.fmt.bufPrint(&buffer[0], "Live Pilot One: Skill queue ends within a day, at {s}", .{minute(t + 20 * 3600, &queue)}),
        try std.fmt.bufPrint(&buffer[1], "Live Pilot One: An extractor stops within 4 hours, at {s} on System 30000142, Plasma planet", .{minute(t + 3 * 3600, &extractor)}),
    };
    try expectTold(check, &expected, &.{}, .next_step_checks);
}

/// The title that must stay plain text: a mention of everyone, a link, HTML and a mark
/// that turns the text's direction.
const tricky_title = "@everyone see https://example.org <b>now</b> \u{202E}lirpa";
/// The tricky title as the alerts tell it: the direction mark is a space.
const tricky_told = "@everyone see https://example.org <b>now</b>  lirpa";

fn stepEvents(check: *Check) !void {
    assert(check.one.session_len > 0);
    const t = nowSeconds();
    var commands: [2048]u8 = undefined;
    try check.control(try std.fmt.bufPrint(&commands,
        \\queue {[one]d} {[past]d}
        \\extractor {[one]d} {[past]d}
        \\queue {[two]d} {[day]d}
        \\extractor {[two]d} {[hours]d}
        \\contract own {[one]d} 180000601 item_exchange outstanding {[out]d} {[one]d} 0 {[t]d} {[week]d} {[tricky]s}
        \\contract own {[one]d} 180000602 courier in_progress {[one]d} {[out]d} {[out]d} {[t]d} {[week]d} Live accepted
        \\contract own {[one]d} 180000603 item_exchange finished {[one]d} {[out]d} {[out]d} {[t]d} {[week]d} Live finished
        \\contract own {[one]d} 180000604 item_exchange rejected {[one]d} {[out]d} {[out]d} {[t]d} {[week]d} Live rejected
        \\contract own {[one]d} 180000605 courier failed {[one]d} {[out]d} {[out]d} {[t]d} {[week]d} Live failed
        \\contract own {[one]d} 180000606 item_exchange outstanding {[one]d} {[out]d} 0 {[t]d} {[half]d} Live expiring
        \\contract own {[one]d} 180000607 courier in_progress {[out]d} {[one]d} {[one]d} {[issued]d} {[week]d} Live courier
        \\contract corp {[corp]d} 180000608 item_exchange outstanding {[out]d} {[corp]d} 0 {[t]d} {[week]d} Live corporation
        \\
    , .{ .one = live.pilot_one, .two = live.pilot_two, .out = live.outsider, .corp = live.corp_one, .t = t, .past = t - 120, .day = t + 20 * 3600, .hours = t + 3 * 3600, .week = t + 7 * 86_400, .half = t + 12 * 3600, .issued = t - 2 * 3600, .tricky = tricky_title }));
    var times: [4][16]u8 = undefined;
    var b: [12][256]u8 = undefined;
    const one = [_][]const u8{
        try std.fmt.bufPrint(&b[0], "Live Pilot One: Skill queue has stopped (it ended {s})", .{minute(t - 120, &times[0])}),
        try std.fmt.bufPrint(&b[5], "Live Pilot One: An extractor has stopped on System 30000142, Plasma planet (it ended {s})", .{minute(t - 120, &times[0])}),
        "Live Pilot One: New contract from Live Outsider: " ++ tricky_told ++ ", 12,500,000 ISK",
        "Live Pilot One: Contract accepted by Live Outsider: Live accepted, 2,500,000 ISK",
        "Live Pilot One: Contract finished by Live Outsider: Live finished, 12,500,000 ISK",
        "Live Pilot One: Contract rejected by Live Outsider: Live rejected, 12,500,000 ISK",
        "Live Pilot One: Contract failed, taken by Live Outsider: Live failed, 2,500,000 ISK",
        try std.fmt.bufPrint(&b[1], "Live Pilot One: Contract expires within a day, at {s}: Live expiring, 12,500,000 ISK", .{minute(t + 12 * 3600, &times[1])}),
        try std.fmt.bufPrint(&b[2], "Live Pilot One: Courier contract due within a day, at {s}: Live courier, 2,500,000 ISK", .{minute(t - 2 * 3600 + 86_400, &times[2])}),
        "Live Pilot One: New contract from Live Outsider: Live corporation, 12,500,000 ISK",
    };
    const two = [_][]const u8{
        try std.fmt.bufPrint(&b[3], "Live Pilot Two: Skill queue ends within a day, at {s}", .{minute(t + 20 * 3600, &times[3])}),
        try std.fmt.bufPrint(&b[4], "Live Pilot Two: An extractor stops within 4 hours, at {s} on System 30000142, Plasma planet", .{minute(t + 3 * 3600, &times[0])}),
        "Live Pilot Two: New contract from Live Outsider: Live corporation, 12,500,000 ISK",
    };
    try expectTold(check, &one, &two, .next_step_checks);
    try check.trickyPlain();
}

fn stepSecondCharacter(check: *Check) !void {
    assert(check.one.session_len > 0);
    const t = nowSeconds();
    var commands: [512]u8 = undefined;
    try check.control(try std.fmt.bufPrint(&commands, "contract corp {d} 180000701 item_exchange outstanding {d} {d} 0 {d} {d} Live arrival\n", .{ live.corp_one, live.outsider, live.corp_one, t, t + 7 * 86_400 }));
    try check.login(&check.one, live.pilot_alt);
    const one = [_][]const u8{"*: New contract from Live Outsider: Live arrival, 12,500,000 ISK"};
    const two = [_][]const u8{"Live Pilot Two: New contract from Live Outsider: Live arrival, 12,500,000 ISK"};
    try expectTold(check, &one, &two, .next_step_checks);
}

fn stepManyPages(check: *Check) !void {
    assert(check.one.session_len > 0);
    var commands: [64]u8 = undefined;
    try check.control(try std.fmt.bufPrint(&commands, "pages {d} 6\n", .{live.corp_one}));
    try check.waitFor("the notice of too many pages", tooManyShown);
    try check.control(try std.fmt.bufPrint(&commands, "pages {d} 1\n", .{live.corp_one}));
    try check.waitFor("the notice of too many pages gone", tooManyGone);
}

/// The projects were ticked in step one with everything else, and read there; nothing was
/// told of them since. Now the project is half done: each person is told once.
fn stepProjects(check: *Check) !void {
    assert(check.one.session_len > 0);
    try check.waitFor("the projects read and only noted", projectsNoted);
    var commands: [64]u8 = undefined;
    try check.control(try std.fmt.bufPrint(&commands, "project {d} 60\n", .{live.corp_one}));
    const told = [_][]const u8{"*: " ++ project_half};
    try expectTold(check, &told, &told, .next_step_checks);
}

/// Every projects watch noted the list, its project's end was read, and nothing was told.
fn projectsNoted(check: *Check) !bool {
    assert(check.started > 0);
    const out = try check.sql("SELECT (SELECT count(*) FROM project_watch_lists) = (SELECT count(*) FROM alert_watches WHERE kind = 5) " ++
        "AND (SELECT count(*) FROM alert_watches WHERE kind = 5) > 0 AND (SELECT count(*) FROM projects WHERE ends_at IS NOT NULL) = 1 " ++
        "AND NOT EXISTS (SELECT 1 FROM alerts WHERE kind = 5)");
    return std.mem.startsWith(u8, out, "t");
}

/// The pages read what the alerts' reads stored: the corporation's contract from step
/// three and the project half done, through the first pilot, who is in the corporation.
/// And what the inventory read stored, at the prices read: the Rifter's value, the
/// blueprint original in the library, and the items beside each wallet.
fn stepPages(check: *Check) !void {
    assert(check.one.session_len > 0);
    try check.waitFor("the contracts and projects pages", pagesShown);
    try check.waitFor("the inventory's values, the blueprint library and My characters' items", valuesShown);
}

fn valuesShown(check: *Check) !bool {
    assert(check.one.session_len > 0);
    const inventory = (try check.page(&check.one, "GET", "/inventory", "")).body;
    if (std.mem.find(u8, inventory, "<td>512,000.50 ISK</td>") == null) return false;
    if (std.mem.find(u8, inventory, "Worth of these rows: ") == null) return false;
    const blueprints = (try check.page(&check.one, "GET", "/blueprints", "")).body;
    if (std.mem.find(u8, blueprints, "<td>Original</td><td>10</td><td>20</td><td>Unlimited</td>") == null) return false;
    const mine = (try check.page(&check.one, "GET", "/my-characters", "")).body;
    return std.mem.find(u8, mine, "<br><small>Items: ") != null;
}

fn pagesShown(check: *Check) !bool {
    assert(check.one.session_len > 0);
    const contracts = (try check.page(&check.one, "GET", "/contracts", "")).body;
    const corp_part = std.mem.find(u8, contracts, "<h2>Corporation contracts</h2>") orelse return false;
    const arrival = std.mem.find(u8, contracts, "<td>Live arrival</td>") orelse return false;
    if (arrival < corp_part) return false;
    const projects = (try check.page(&check.one, "GET", "/projects", "")).body;
    return std.mem.find(u8, projects, live.project_name) != null and std.mem.find(u8, projects, "60 of 100") != null;
}

const project_half = "Corporation project half done: " ++ live.project_name ++ ", 60 of 100";

/// Industry jobs were ticked in step one with everything else, and the one job read there,
/// running; nothing was told of it. Now its end has passed: its person is told once.
fn stepIndustry(check: *Check) !void {
    assert(check.one.session_len > 0);
    try check.waitFor("the industry jobs read and only noted", jobsNoted);
    var commands: [64]u8 = undefined;
    try check.control(try std.fmt.bufPrint(&commands, "job {d} {d}\n", .{ live.pilot_one, nowSeconds() - 60 }));
    // The jobs may be read again at once: moved back, the last read stays one made before
    // the job's end, which tells nothing.
    _ = try check.sql("UPDATE esi_reads SET read_at = read_at - interval '301 seconds' WHERE route = 21");
    const told = [_][]const u8{"*: " ++ job_done};
    try expectTold(check, &told, &.{}, .settle);
    try check.waitFor("My characters says the job is done", jobDoneShown);
    try check.waitFor("the industry overview lists the job, done, in its slot", overviewShown);
}

/// Every industry jobs watch judged a read, the one job is kept, and nothing was told.
fn jobsNoted(check: *Check) !bool {
    assert(check.started > 0);
    const out = try check.sql("SELECT (SELECT count(*) FROM industry_alert_marks) = (SELECT count(*) FROM alert_watches WHERE kind = 6) " ++
        "AND (SELECT count(*) FROM alert_watches WHERE kind = 6) > 0 AND (SELECT count(*) FROM character_industry_jobs) = 1 " ++
        "AND NOT EXISTS (SELECT 1 FROM alerts WHERE kind = 6)");
    return std.mem.startsWith(u8, out, "t");
}

/// No static data is loaded here, so the product is named by its type's ID.
const job_done = std.fmt.comptimePrint("1 industry job is done: Type 587, {d} runs", .{live.job_runs});

fn jobDoneShown(check: *Check) !bool {
    assert(check.one.session_len > 0);
    return std.mem.find(u8, (try check.page(&check.one, "GET", "/my-characters", "")).body, "1 done") != null;
}

/// The job done but not delivered, listed and still holding its manufacturing slot.
const overview_job = std.fmt.comptimePrint("<li>Type 587, {d} runs, ended ", .{live.job_runs});

fn overviewShown(check: *Check) !bool {
    assert(check.one.session_len > 0);
    const page = (try check.page(&check.one, "GET", "/industry", "")).body;
    assert(page.len > 0);
    return std.mem.find(u8, page, overview_job) != null and std.mem.find(u8, page, " 1 of 1, 1 done, not delivered") != null;
}

/// Mercenary dens were ticked in step one with everything else, and each character's den
/// and its operation read there and only noted. Now pilot one's den is reinforced: its
/// person is told once, with when the reinforcement ends, and the dens page shows it.
fn stepDens(check: *Check) !void {
    assert(check.one.session_len > 0);
    try check.waitFor("the dens read and only noted", densNoted);
    const until = nowSeconds() + 2 * 3600;
    var commands: [64]u8 = undefined;
    try check.control(try std.fmt.bufPrint(&commands, "den {d} {d}\n", .{ live.pilot_one, until }));
    // A den's detail is read hourly: moved back, it is read at the next round.
    _ = try check.sql("UPDATE character_dens SET detail_at = detail_at - interval '1 hour'");
    var at: [16]u8 = undefined;
    var line: [160]u8 = undefined;
    const told = [_][]const u8{try std.fmt.bufPrint(&line, "Live Pilot One: Mercenary den reinforced until {s}: the den on planet {d}", .{ minute(until, &at), live.den_planet })};
    try expectTold(check, &told, &.{}, .settle);
    try check.waitFor("the dens page shows the reinforcement", denShown);
}

/// Every dens watch judged a whole read, each den's detail and operation is kept, and
/// nothing was told.
fn densNoted(check: *Check) !bool {
    assert(check.started > 0);
    const out = try check.sql("SELECT (SELECT count(*) FROM den_alert_marks) = (SELECT count(*) FROM alert_watches WHERE kind = 7) " ++
        "AND (SELECT count(*) FROM alert_watches WHERE kind = 7) > 0 AND NOT EXISTS (SELECT 1 FROM character_dens WHERE detail_at IS NULL) " ++
        "AND (SELECT count(*) FROM den_alert_operations) = (SELECT count(*) FROM alert_watches WHERE kind = 7) " ++
        "AND NOT EXISTS (SELECT 1 FROM alerts WHERE kind = 7)");
    return std.mem.startsWith(u8, out, "t");
}

fn denShown(check: *Check) !bool {
    assert(check.one.session_len > 0);
    const page = (try check.page(&check.one, "GET", "/dens", "")).body;
    return std.mem.find(u8, page, "paused, 120 infomorphs") != null and std.mem.find(u8, page, "Operation available") != null;
}

/// The front page lists the den reinforced in step seven and its operation open, as the
/// dens page judges them, for the first pilot, from what is stored: nothing waits here.
fn stepToday(check: *Check) !void {
    assert(check.one.session_len > 0);
    try check.waitFor("the front page's list of what needs the pilot", todayShown);
}

fn todayShown(check: *Check) !bool {
    assert(check.one.session_len > 0);
    const page = (try check.page(&check.one, "GET", "/", "")).body;
    const list = std.mem.find(u8, page, "<h2>What needs you</h2>") orelse return false;
    const den = std.mem.find(u8, page, "<a href=\"/dens\">Dens reinforced</a>: <strong>Live Pilot One</strong>: 1 den, until ") orelse return false;
    const operation = std.mem.find(u8, page, "<a href=\"/dens\">Den operations open</a>") orelse return false;
    return list < den and den < operation;
}

const too_many_notice = "run to more pages at EVE than this site reads at once (5 for contracts";

fn tooManyShown(check: *Check) !bool {
    assert(check.one.session_len > 0);
    const one = std.mem.find(u8, (try check.page(&check.one, "GET", "/notifications", "")).body, too_many_notice) != null;
    const two = std.mem.find(u8, (try check.page(&check.two, "GET", "/notifications", "")).body, too_many_notice) != null;
    return one and two;
}

fn tooManyGone(check: *Check) !bool {
    assert(check.two.session_len > 0);
    const one = std.mem.find(u8, (try check.page(&check.one, "GET", "/notifications", "")).body, too_many_notice) == null;
    const two = std.mem.find(u8, (try check.page(&check.two, "GET", "/notifications", "")).body, too_many_notice) == null;
    return one and two;
}

fn stepLeaves(check: *Check) !void {
    assert(check.two.session_len > 0);
    var commands: [64]u8 = undefined;
    try check.control(try std.fmt.bufPrint(&commands, "corp {d} {d}\n", .{ live.pilot_two, live.corp_two }));
    try check.waitFor("the move seen", movedSeen);
    const t = nowSeconds();
    var contract: [512]u8 = undefined;
    try check.control(try std.fmt.bufPrint(&contract, "contract corp {d} 180000801 item_exchange outstanding {d} {d} 0 {d} {d} Live after the move\n", .{ live.corp_one, live.outsider, live.corp_one, t, t + 7 * 86_400 }));
    const one = [_][]const u8{"*: New contract from Live Outsider: Live after the move, 12,500,000 ISK"};
    try expectTold(check, &one, &.{}, .settle);
}

/// The stand-in's online answer is a session of exactly an hour, offline since: once read,
/// it is the person's last hour in game, and there is none of two hours yet. The account
/// page shows both, as leadership sees them.
fn stepTimeInGame(check: *Check) !void {
    assert(check.one.session_len > 0);
    try check.waitFor("an hour in game kept", hourKept);
    const two = try check.sql("SELECT count(*) FROM user_time_in_game WHERE two_hours_end IS NOT NULL");
    if (!std.mem.eql(u8, two, "0")) return error.TwoHoursUnearned;
    const body = (try check.page(&check.one, "GET", "/account", "")).body;
    const hour_at = std.mem.find(u8, body, "<li>Last hour in game: <strong>") orelse return error.HourMissing;
    if (std.mem.startsWith(u8, body[hour_at + "<li>Last hour in game: <strong>".len ..], "none")) return error.HourMissing;
    if (std.mem.find(u8, body, "<li>Last two hours in game: <strong>none since ") == null) return error.TwoHoursMissing;
    if (std.mem.find(u8, body, "not activity") == null) return error.WordsMissing;
}

/// Person one is made a fleet commander here, as an admin would on their page, and their
/// token holds the fleet scope (the stand-in's tokens carry it). Their Record asks ESI at
/// once, in the live lane, so the step waits on no sweep.
fn stepFleet(check: *Check) !void {
    assert(check.one.session_len > 0 and check.two.session_len > 0);
    var text: [256]u8 = undefined;
    _ = try check.sql(try std.fmt.bufPrint(&text, "INSERT INTO fleet_commanders (user_id) SELECT user_id FROM characters WHERE character_id = {d}", .{live.pilot_one}));
    _ = try check.sql(try std.fmt.bufPrint(&text, "UPDATE esi_tokens SET scopes = scopes | 65536 WHERE character_id = {d}", .{live.pilot_one}));
    var body: [128]u8 = undefined;
    const asked = try check.page(&check.one, "POST", "/fleets/do", try std.fmt.bufPrint(&body, "do=record&character={d}&name=Live+fleet", .{live.pilot_one}));
    if (std.mem.find(u8, asked.body, "Asked EVE who is in the fleet") == null) {
        std.debug.print("live-check: the Record answered: {s}\n", .{asked.body[0..@min(asked.body.len, 600)]});
        return error.RecordRefused;
    }
    try check.waitFor("the fleet recorded", fleetRecorded);
    inline for (.{ &check.one, &check.two }) |person| {
        const account = (try check.page(person, "GET", "/account", "")).body;
        const at = std.mem.find(u8, account, "<p>Your last counted fleet: ") orelse return error.FleetMissing;
        if (std.mem.startsWith(u8, account[at + "<p>Your last counted fleet: ".len ..], "none")) return error.FleetMissing;
    }
    const page = (try check.page(&check.one, "GET", "/fleets", "")).body;
    if (std.mem.find(u8, page, "Live fleet") == null) return error.FleetMissing;
}

/// Pilot one pastes a list: the known line is added, the unknown one shown back, the held
/// Tritanium counted from the inventory step one read, and pilot two can't open the list.
/// The static data is down in this check, so the two types it names are put in first.
fn stepShopping(check: *Check) !void {
    assert(check.one.session_len > 0 and check.two.session_len > 0);
    _ = try check.sql("INSERT INTO sde_types (id, group_id, name, published, volume, capacity, release) VALUES " ++
        "(34, 18, 'Tritanium', true, 0.01, 0, 'live'), (587, 25, 'Rifter', true, 27289, 140, 'live') ON CONFLICT (id) DO NOTHING");
    const made = try check.page(&check.one, "POST", "/lists/do", "do=make&name=Live+list");
    if (made.status != 200 and made.status != 303) return error.ListRefused;
    var text: [256]u8 = undefined;
    const id = try check.sql(try std.fmt.bufPrint(&text, "SELECT coalesce(max(l.id), 0) FROM shopping_lists l JOIN characters c " ++
        "ON c.user_id = l.user_id WHERE c.character_id = {d} AND l.name = 'Live list'", .{live.pilot_one}));
    const list = std.fmt.parseInt(u64, id, 10) catch return error.ListMissing;
    if (list == 0) return error.ListMissing;
    var body: [128]u8 = undefined;
    const pasted = try check.page(&check.one, "POST", "/lists/do", try std.fmt.bufPrint(&body, "do=paste&list={d}&paste=Tritanium%09100%0ANo+such+thing%093", .{list}));
    if (std.mem.find(u8, pasted.body, "<li>Line 2: No such thing</li>") == null) {
        std.debug.print("live-check: the paste answered: {s}\n", .{pasted.body[0..@min(pasted.body.len, 600)]});
        return error.PasteUnshown;
    }
    var target: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&target, "/lists/{d}", .{list});
    const shown = try check.page(&check.one, "GET", path, "");
    // Each of the person's characters holds 5,000 Tritanium, so nothing is missing; how many
    // characters the person has by now is step three's business.
    const row = "<td>Tritanium</td><td>100</td><td>";
    const at = std.mem.find(u8, shown.body, row);
    const held = if (at) |start| shown.body[start + row.len ..] else "";
    const none_missing = std.mem.startsWith(u8, held, "5,000</td><td>0</td>") or std.mem.startsWith(u8, held, "10,000</td><td>0</td>");
    if (at == null or !none_missing or
        std.mem.find(u8, shown.body, "https://red-frog.org") == null)
    {
        std.debug.print("live-check: the list reads: {s}\n", .{shown.body[0..@min(shown.body.len, 1200)]});
        return error.ListMisread;
    }
    // The stranger's 404 is the answer wanted, so this asks past page(), which refuses any 4xx.
    var cookies: [128]u8 = undefined;
    const jar = try std.fmt.bufPrint(&cookies, "__Host-session={s}", .{check.two.cookie()});
    const other = try check.app("GET", path, jar, "");
    if (other.status != 404 or std.mem.find(u8, other.body, "Tritanium") != null) return error.ListNotPrivate;
}

/// Pilot one ticks stockpile alerts and makes a stockpile wanting a million Tritanium, of
/// which each character holds 5,000: the next whole read of every character makes one
/// alert, and the judgment after it, on a newer read, tells nothing more. The judge reads
/// only the inventory's own shown times, which `hurry` leaves alone, so it needs no rule
/// there.
fn stepStockpile(check: *Check) !void {
    assert(check.one.session_len > 0);
    _ = try check.page(&check.one, "POST", "/notifications/kinds", "kind=1&kind=2&kind=3&kind=4&kind=5&kind=6&kind=7&kind=8&" ++
        "discord=1&discord=2&discord=3&discord=4&discord=5&discord=6&discord=7&discord=8");
    _ = try check.page(&check.one, "POST", "/stockpiles/do", "do=make&name=Live+pile");
    const pile = try livePile(check);
    var body: [128]u8 = undefined;
    // A thing joins by paste or search; do=thing only changes one already there.
    const pasted = try check.page(&check.one, "POST", "/stockpiles/do", try std.fmt.bufPrint(&body, "do=paste&pile={d}&paste=Tritanium%091000000", .{pile}));
    if (std.mem.find(u8, pasted.body, "Added to the stockpile.") == null) {
        std.debug.print("live-check: the stockpile's paste answered: {s}\n", .{pasted.body[0..@min(pasted.body.len, 600)]});
        return error.PileRefused;
    }
    _ = try check.page(&check.one, "POST", "/stockpiles/do", try std.fmt.bufPrint(&body, "do=alerts&pile={d}&alerts=on", .{pile}));
    try check.waitFor("the stockpile told short", pileTold);
    const words = "Stockpile Live pile: Tritanium";
    const notices = (try check.page(&check.one, "GET", "/notifications", "")).body;
    if (std.mem.find(u8, notices, words) == null) return error.PileUnshown;
    try check.waitFor("the stockpile's Discord post", pilePosted);
    var text: [160]u8 = undefined;
    const judged = try check.sql(try std.fmt.bufPrint(&text, "SELECT extract(epoch FROM judged_at)::int8 FROM stockpiles WHERE id = {d}", .{pile}));
    check.pile_judged = std.fmt.parseInt(i64, judged, 10) catch return error.PileUnjudged;
    try check.waitFor("the stockpile judged again", pileJudgedAgain);
    if (!try pileTold(check)) return error.PileRetold;
    var target: [64]u8 = undefined;
    const shown = (try check.page(&check.one, "GET", try std.fmt.bufPrint(&target, "/stockpiles/{d}", .{pile}), "")).body;
    if (std.mem.find(u8, shown, "Tritanium") == null or std.mem.find(u8, shown, "1,000,000") == null) return error.PileMisread;
}

fn livePile(check: *Check) !u64 {
    assert(check.one.session_len > 0);
    var text: [256]u8 = undefined;
    const id = try check.sql(try std.fmt.bufPrint(&text, "SELECT coalesce(max(s.id), 0) FROM stockpiles s JOIN characters c " ++
        "ON c.user_id = s.user_id WHERE c.character_id = {d} AND s.name = 'Live pile'", .{live.pilot_one}));
    const pile = std.fmt.parseInt(u64, id, 10) catch return error.PileMissing;
    if (pile == 0) return error.PileMissing;
    return pile;
}

/// Exactly one stockpile alert, for pilot one's person; more is a fault, none not yet.
fn pileTold(check: *Check) !bool {
    assert(check.started > 0);
    var text: [256]u8 = undefined;
    const out = try check.sql(try std.fmt.bufPrint(&text, "SELECT count(*) || ' ' || count(*) FILTER (WHERE a.user_id = " ++
        "(SELECT user_id FROM characters WHERE character_id = {d})) FROM alerts a WHERE a.kind = 8 AND a.event = 20", .{live.pilot_one}));
    if (std.mem.eql(u8, out, "0 0")) return false;
    if (!std.mem.eql(u8, out, "1 1")) {
        std.debug.print("live-check: stockpile alerts read {s}, not 1 1\n", .{out});
        return error.PileMiscounted;
    }
    return true;
}

/// The post's words are escaped for Discord's Markdown, so its colon has a backslash
/// before it, doubled in the JSON: the name and the thing are looked for on one line.
fn pilePosted(check: *Check) !bool {
    assert(check.port > 0);
    const posts = (try check.standIn("GET", "/_control/discord", "")).body;
    const at = std.mem.find(u8, posts, "Stockpile Live pile") orelse return false;
    const end = std.mem.findScalarPos(u8, posts, at, '\n') orelse posts.len;
    assert(end > at);
    return std.mem.find(u8, posts[at..end], "Tritanium") != null;
}

/// A judgment after the one that told: the whole reads it needs are newer than that.
fn pileJudgedAgain(check: *Check) !bool {
    assert(check.pile_judged > 0);
    const out = try check.sql("SELECT coalesce(max(extract(epoch FROM judged_at)::int8), 0) FROM stockpiles WHERE name = 'Live pile'");
    const judged = std.fmt.parseInt(i64, out, 10) catch return error.PileUnjudged;
    return judged > check.pile_judged;
}

/// One record of the fleet: two people, each once, and the stranger counted, not kept.
fn fleetRecorded(check: *Check) !bool {
    assert(check.started > 0);
    var text: [512]u8 = undefined;
    const out = try check.sql(try std.fmt.bufPrint(&text, "SELECT count(*) || ' ' || coalesce(max(r.unknown), -1) || ' ' || " ++
        "coalesce((SELECT count(*) FROM fleet_members m JOIN fleet_records x ON x.id = m.record_id WHERE x.fleet_id = {d}), 0) " ++
        "FROM fleet_records r WHERE r.fleet_id = {d} AND r.name = 'Live fleet'", .{ live.fleet_id, live.fleet_id }));
    if (std.mem.eql(u8, out, "0 -1 0")) return false;
    if (!std.mem.eql(u8, out, "1 1 2")) {
        std.debug.print("live-check: the fleet's record reads {s}, not 1 1 2\n", .{out});
        return error.FleetMiscounted;
    }
    return true;
}

fn hourKept(check: *Check) !bool {
    assert(check.started > 0);
    const out = try check.sql("SELECT count(*) FROM user_time_in_game WHERE hour_end IS NOT NULL AND hour_end = stretch_end " ++
        "AND stretch_end - stretch_start = interval '1 hour'");
    return !std.mem.eql(u8, out, "0");
}

fn movedSeen(check: *Check) !bool {
    assert(check.started > 0);
    const out = try check.sql("SELECT corporation_id FROM characters WHERE character_id = 2112000002");
    return std.mem.eql(u8, out, "98000002");
}

/// The tables that hold what was read of the characters, and the alerts' state.
const read_tables = [_][]const u8{
    "character_skills",     "character_queue",         "character_state",          "character_online",
    "character_inventory",  "character_items",         "character_item_rows",      "character_item_names",
    "character_structures", "character_blueprints",    "character_planets",        "planet_colonies",
    "planet_pins",          "planet_contents",         "contracts",                "contract_lists",
    "contract_watch_lists", "contract_alert_states",   "planet_alert_states",      "alert_watches",
    "alerts",               "projects",                "project_lists",            "project_watch_lists",
    "project_alert_states", "character_industry_jobs", "industry_alert_jobs",      "industry_alert_marks",
    "industry_alert_words", "character_dens",          "character_den_operations", "character_den_reads",
    "den_alert_dens",       "den_alert_operations",    "den_alert_marks",          "character_attributes",
    "user_time_in_game",    "stockpile_alert_words",
};

fn stepUnticks(check: *Check) !void {
    assert(check.one.session_len > 0);
    const kinds = [_][]const u8{ "kind=1&kind=2&kind=3&discord=1&discord=2&discord=3", "kind=1&kind=2&discord=1&discord=2", "kind=1&discord=1", "" };
    const features = [_][]const u8{ "feature=1&feature=2&feature=3&feature=4", "feature=1&feature=2&feature=3", "feature=1&feature=2", "feature=1", "" };
    inline for (.{ &check.one, &check.two }) |person| {
        for (kinds) |body| {
            _ = try check.page(person, "POST", "/notifications/kinds", body);
            try check.hurry();
            sleepSeconds(poll_s);
        }
        for (features) |body| {
            _ = try check.page(person, "POST", "/characters/features", body);
            try check.hurry();
            sleepSeconds(poll_s);
        }
    }
    try check.waitFor("every table of what was read empty", tablesEmpty);
}

fn tablesEmpty(check: *Check) !bool {
    assert(read_tables.len > 0);
    var text: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&text);
    try writer.writeAll("SELECT ");
    for (read_tables, 0..) |table, at| try writer.print("{s}(SELECT count(*) FROM {s}) || ' {s}'", .{ if (at == 0) "" else " || ' ' || ", table, table });
    const out = try check.sql(writer.buffered());
    var words = std.mem.tokenizeScalar(u8, out, ' ');
    var left: u32 = 0;
    var count: u32 = 0;
    while (words.next()) |rows| : (count += 1) {
        if (count == 2 * read_tables.len) break;
        const table = words.next() orelse return error.SqlMalformed;
        if (std.mem.eql(u8, rows, "0")) continue;
        std.debug.print("live-check: {s} still holds {s} rows\n", .{ table, rows });
        left += 1;
    }
    return left == 0;
}

test "the page's HTML becomes plain text" {
    var out: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Pilot: a <b> & 'c'", try plainHtml("<a href=\"/x\">Pilot</a>: a &lt;b&gt; &amp; &#39;c&#39;", &out));
    try std.testing.expectEqualStrings("a, b*c", try unescapeDiscord("a\\, b\\*c", &out));
}

test "told entries match in any order, each once, and any character for a star" {
    var told: Told = .{};
    try told.add("A", "one");
    try told.add("B", "two");
    try std.testing.expect(sameTold(&told, 0, &.{ "B: two", "A: one" }));
    try std.testing.expect(sameTold(&told, 1, &.{"*: two"}));
    try std.testing.expect(!sameTold(&told, 0, &.{ "A: one", "A: one" }));
    try std.testing.expect(!sameTold(&told, 0, &.{"A: one"}));
}
test {
    _ = stand_in;
    _ = live;
}

test "a cookie's value copies out up to its end" {
    var out: [16]u8 = undefined;
    try std.testing.expectEqualStrings("abc", try copyValue("__Host-login=abc; Path=/", "__Host-login=", ';', &out));
    try std.testing.expectError(error.ValueMissing, copyValue("x=1", "y=", ';', &out));
    try std.testing.expectError(error.ValueMalformed, copyValue("y=", "y=", ';', &out));
}
