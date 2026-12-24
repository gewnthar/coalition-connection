//! The speed test's load: kept-alive connections to the server's local socket, driven by one
//! epoll loop. A run either keeps every connection busy (flat out, for requests a second) or
//! sends requests on a fixed clock (tools/speed_stats.zig's `Schedule`), counting each one's
//! latency from when it was due. Every answer's status is checked; a wrong one, a dropped
//! connection or an answer slower than `answer_timeout_ns` is a failure, and the connection
//! is opened again. The loop samples the server through `Sampler` once a second.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const stats = @import("speed_stats.zig");
const pages_max = stats.pages_max;

/// The most connections a run opens. Reason: the held run's 4,000, with room; the server's
/// own limit is 4,096 (http_connections_max).
pub const connections_max: u32 = 4064;
/// The longest request. Reason: a POST of the account form with its cookie is under 400 bytes.
pub const request_size_max: u32 = 1024;
/// The longest answer head. Reason: the server's heads, with their security fields, are
/// under 1 KiB; four leave room.
pub const head_size_max: u32 = 4096;
/// How long an answer may take before it counts as failed. Reason: a page takes
/// milliseconds; ten seconds is a stall, not load.
pub const answer_timeout_ns: u64 = 10 * std.time.ns_per_s;
/// How long a run waits after its end for the answers still out. Reason: as the timeout.
const drain_ns: u64 = answer_timeout_ns + std.time.ns_per_s;
/// Events one epoll_wait returns. Reason: enough to drain a busy loop in a few calls.
const events_max: u32 = 256;
/// Tries to connect while the server's listen queue is full. Reason: the held run opens
/// 4,000 at once; 200 tries a millisecond apart leave room for its accepts.
const connect_tries_max: u32 = 200;

pub const LoadError = error{ SetupFailed, ConnectFailed, LoopFailed };

/// One page the load asks for: its request line's method and target, the body of a POST,
/// the status it must answer, whether it needs an admin's session, and how many requests
/// for it may be out at once.
pub const Page = struct {
    name: []const u8,
    method: []const u8,
    target: []const u8,
    body: []const u8 = "",
    status: u16,
    admin: bool = false,
    /// The most requests for it at once: the server answers 503 at once past the jobs its
    /// route keeps (src/constants.zig), by design, so a run stays inside them.
    connections: u32,
};

/// What a run does: how many connections, the fixed rate (0 for flat out) and how long.
pub const Plan = struct {
    connections: u32,
    per_second: u32,
    duration_ns: u64,
};

/// Reads the server's memory and open files, once a second during a run.
pub const Sampler = struct {
    context: *anyopaque,
    sample: *const fn (context: *anyopaque) void,
};

/// What a run measured.
pub const Result = struct {
    latencies: stats.Latencies = .{},
    answered: u64 = 0,
    failed: u64 = 0,
    elapsed_ns: u64 = 0,
    /// The longest stretch any one page failed: from its first failed request's due time
    /// to its next answer that worked.
    longest_outage_ns: u64 = 0,
    first_failure: [160]u8 = @splat(0),
    first_failure_len: u32 = 0,
};

/// Writes a page's request for a session into `out`: the session's cookie, the Host and
/// X-Real-IP nginx would set, and for a POST the site's Origin and the form.
pub const RequestWriter = struct {
    context: *const anyopaque,
    write: *const fn (context: *const anyopaque, page: *const Page, connection: u32, out: *[request_size_max]u8) u32,
};

const Connection = struct {
    fd: linux.fd_t = -1,
    busy: bool = false,
    page: u32 = 0,
    page_name: []const u8 = "",
    request: [request_size_max]u8 = undefined,
    request_len: u32 = 0,
    sent: u32 = 0,
    due_ns: u64 = 0,
    sent_ns: u64 = 0,
    head: [head_size_max]u8 = undefined,
    head_len: u32 = 0,
    head_done: bool = false,
    status: u16 = 0,
    expected: u16 = 0,
    close: bool = false,
    body_left: u64 = 0,
};

/// The load's state: kept in one static place, as it is large.
pub const Load = struct {
    epoll: linux.fd_t = -1,
    timer: linux.fd_t = -1,
    socket: linux.sockaddr.un = .{ .path = @splat(0) },
    connections: [connections_max]Connection = @splat(.{}),
    /// The idle connections, oldest first, in a ring: each is used in turn, so none sits
    /// idle long enough for the server's idle limit while others work.
    idle: [connections_max]u32 = undefined,
    idle_head: u32 = 0,
    idle_len: u32 = 0,
    open_count: u32 = 0,
    result: Result = .{},
    /// When each page started failing (its first failed request's due time), 0 when it works.
    failing_since_ns: [pages_max]u64 = @splat(0),
    last_sample_ns: u64 = 0,

    /// Opens the epoll and timer descriptors for the socket at `path`.
    pub fn init(self: *Load, path: []const u8) LoadError!void {
        assert(self.epoll == -1 and self.timer == -1);
        assert(self.open_count == 0);
        if (path.len == 0 or path[0] != '/' or path.len >= self.socket.path.len) return error.SetupFailed;
        @memcpy(self.socket.path[0..path.len], path);
        const epoll = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        if (linux.errno(epoll) != .SUCCESS) return error.SetupFailed;
        self.epoll = @intCast(epoll);
        const timer = linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
        if (linux.errno(timer) != .SUCCESS) return error.SetupFailed;
        self.timer = @intCast(timer);
        var event: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .u64 = timer_data } };
        if (linux.errno(linux.epoll_ctl(self.epoll, linux.EPOLL.CTL_ADD, self.timer, &event)) != .SUCCESS) {
            return error.SetupFailed;
        }
        assert(self.epoll >= 0 and self.timer >= 0);
    }

    /// Runs `plan` against `pages`, request i asking for pages[i % pages.len].
    /// The result lives in the load and holds until the next run.
    pub fn run(self: *Load, plan: Plan, pages: []const Page, writer: RequestWriter, sampler: Sampler) LoadError!*const Result {
        assert(plan.connections > 0 and plan.connections <= connections_max);
        assert(pages.len > 0 and pages.len <= pages_max and plan.duration_ns > 0);
        self.result = .{};
        self.failing_since_ns = @splat(0);
        try self.openAll(plan.connections);
        const started = monotonicNs();
        self.last_sample_ns = started;
        const deadline = started + plan.duration_ns;
        const schedule: ?stats.Schedule = if (plan.per_second > 0) .init(started, plan.per_second) else null;
        const due_total: u64 = if (schedule) |s| s.dueBy(deadline - 1) else std.math.maxInt(u64);
        var issued: u64 = 0;
        var turns: u64 = 0;
        // Bound: a turn wakes at least once per request or per 100 ms; this is far above
        // either for any run this program makes.
        const turns_max: u64 = 1 << 40;
        while (turns < turns_max) : (turns += 1) {
            const now = monotonicNs();
            if (now >= deadline + drain_ns) break;
            const sending = if (schedule == null) now < deadline else issued < due_total;
            if (!sending and self.busyCount() == 0) break;
            if (sending) issued = try self.issue(schedule, due_total, issued, now, pages, writer);
            try self.expire(now);
            if (now - self.last_sample_ns >= std.time.ns_per_s) {
                sampler.sample(sampler.context);
                self.last_sample_ns = now;
            }
            // With no idle connection, an answer is what can free one: no timer then.
            const next_due: ?u64 = if (schedule != null and sending and self.idle_len > 0) schedule.?.dueAt(issued) else null;
            try self.wait(next_due, now);
        }
        assert(turns < turns_max);
        self.endRun(issued, due_total, deadline);
        self.result.elapsed_ns = @min(monotonicNs(), deadline) - started;
        return &self.result;
    }

    /// Counts what the run's end leaves undone as failures, so a stall shows as failures and
    /// not as fewer samples: each request due but never sent, and each still out. Then
    /// closes every connection and ends each page's outage at now.
    fn endRun(self: *Load, issued: u64, due_total: u64, deadline: u64) void {
        assert(issued <= due_total);
        assert(deadline > 0);
        const now = monotonicNs();
        const unsent = if (due_total == std.math.maxInt(u64)) 0 else due_total - issued;
        if (unsent > 0) self.note("requests due were never sent", "the run's end");
        self.result.failed += unsent;
        for (self.connections[0..self.open_count]) |*connection| {
            if (!connection.busy) continue;
            self.result.failed += 1;
            self.note(connection.page_name, "no answer by the run's end");
        }
        self.closeAll();
        for (&self.failing_since_ns) |*since| {
            if (since.* == 0) continue;
            self.result.longest_outage_ns = @max(self.result.longest_outage_ns, now -| since.*);
            since.* = 0;
        }
    }

    /// Keeps the first failure's reason.
    fn note(self: *Load, what: []const u8, reason: []const u8) void {
        assert(what.len > 0 and reason.len > 0);
        assert(self.result.first_failure_len <= self.result.first_failure.len);
        if (self.result.first_failure_len > 0) return;
        const written = std.fmt.bufPrint(&self.result.first_failure, "{s}: {s}", .{ what, reason }) catch
            self.result.first_failure[0..0];
        self.result.first_failure_len = @intCast(written.len);
    }

    /// Sends the requests that are due: on every idle connection when flat out, else each
    /// request whose time has come, oldest first, while a connection is idle. Returns how
    /// many requests have gone out in all.
    fn issue(self: *Load, schedule: ?stats.Schedule, due_total: u64, issued_before: u64, now: u64, pages: []const Page, writer: RequestWriter) LoadError!u64 {
        assert(pages.len > 0);
        assert(self.idle_len <= self.open_count);
        var issued = issued_before;
        // Never past the requests due before the deadline, even while catching up after it.
        const due_by: u64 = if (schedule) |s| @min(s.dueBy(now), due_total) else std.math.maxInt(u64);
        var sends: u32 = 0;
        while (self.idle_len > 0 and issued < due_by and sends < connections_max) : (sends += 1) {
            const index = self.popIdle();
            const due = if (schedule) |s| s.dueAt(issued) else now;
            const page: u32 = @intCast(issued % pages.len);
            self.start(index, page, &pages[page], due, writer);
            issued += 1;
            try self.send(index);
        }
        assert(issued >= issued_before);
        return issued;
    }

    fn start(self: *Load, index: u32, page_index: u32, page: *const Page, due: u64, writer: RequestWriter) void {
        const connection = &self.connections[index];
        assert(!connection.busy and connection.fd >= 0);
        connection.busy = true;
        connection.page = page_index;
        connection.page_name = page.name;
        connection.request_len = writer.write(writer.context, page, index, &connection.request);
        connection.sent = 0;
        connection.due_ns = due;
        // The answer's timeout counts from when it went out; its latency from when it was due.
        connection.sent_ns = monotonicNs();
        connection.head_len = 0;
        connection.head_done = false;
        connection.status = 0;
        connection.expected = page.status;
        connection.close = false;
        connection.body_left = 0;
        assert(connection.request_len > 0 and connection.request_len <= request_size_max);
    }

    /// Writes what is left of a connection's request; a short write waits for EPOLLOUT.
    fn send(self: *Load, index: u32) LoadError!void {
        const connection = &self.connections[index];
        assert(connection.busy and connection.fd >= 0);
        assert(connection.sent < connection.request_len);
        const rest = connection.request[connection.sent..connection.request_len];
        const rc = linux.write(connection.fd, rest.ptr, rest.len);
        switch (linux.errno(rc)) {
            .SUCCESS => connection.sent += @intCast(rc),
            .AGAIN, .INTR => {},
            else => return self.fail(index, "the request could not be written", monotonicNs()),
        }
        const events: u32 = if (connection.sent < connection.request_len) linux.EPOLL.IN | linux.EPOLL.OUT else linux.EPOLL.IN;
        var event: linux.epoll_event = .{ .events = events, .data = .{ .u64 = index } };
        if (linux.errno(linux.epoll_ctl(self.epoll, linux.EPOLL.CTL_MOD, connection.fd, &event)) != .SUCCESS) {
            return error.LoopFailed;
        }
        assert(connection.sent <= connection.request_len);
    }

    /// Waits for the next answer, the next due request or 100 ms, and handles what is ready.
    fn wait(self: *Load, next_due: ?u64, now: u64) LoadError!void {
        assert(self.epoll >= 0);
        assert(next_due == null or next_due.? > 0);
        var timeout_ms: i32 = 100;
        if (next_due) |due| {
            if (due <= now) {
                timeout_ms = 0;
            } else {
                try self.armTimer(due);
            }
        }
        var events: [events_max]linux.epoll_event = undefined;
        const rc = linux.epoll_wait(self.epoll, &events, events_max, timeout_ms);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => return,
            else => return error.LoopFailed,
        }
        assert(rc <= events_max);
        for (events[0..rc]) |event| {
            if (event.data.u64 == timer_data) {
                var expirations: u64 = 0;
                _ = linux.read(self.timer, std.mem.asBytes(&expirations), 8);
                continue;
            }
            const index: u32 = @intCast(event.data.u64);
            if ((event.events & linux.EPOLL.OUT) != 0 and self.connections[index].busy) try self.send(index);
            if ((event.events & (linux.EPOLL.IN | linux.EPOLL.HUP | linux.EPOLL.ERR)) != 0) try self.receive(index);
        }
    }

    fn armTimer(self: *Load, due: u64) LoadError!void {
        assert(self.timer >= 0);
        assert(due > 0);
        const spec: linux.itimerspec = .{
            .it_interval = .{ .sec = 0, .nsec = 0 },
            .it_value = .{ .sec = @intCast(due / std.time.ns_per_s), .nsec = @intCast(due % std.time.ns_per_s) },
        };
        if (linux.errno(linux.timerfd_settime(self.timer, .{ .ABSTIME = true }, &spec, null)) != .SUCCESS) {
            return error.LoopFailed;
        }
    }

    /// Reads what a connection has; a finished answer is counted and the connection is
    /// idle again. End of stream, an error or bytes no request asked for fail it.
    fn receive(self: *Load, index: u32) LoadError!void {
        const connection = &self.connections[index];
        assert(connection.fd >= 0);
        var buffer: [64 * 1024]u8 = undefined;
        var reads: u32 = 0;
        // Bound: a page is at most a few hundred KiB; each read takes 64 KiB.
        while (reads < 64) : (reads += 1) {
            const rc = linux.read(connection.fd, &buffer, buffer.len);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .AGAIN => return,
                .INTR => continue,
                else => return self.fail(index, "the connection failed", monotonicNs()),
            }
            if (rc == 0) return self.fail(index, "the server closed the connection", monotonicNs());
            if (!connection.busy) return self.fail(index, "bytes came with no request out", monotonicNs());
            switch (feed(connection, buffer[0..rc])) {
                .more => {},
                .bad => return self.fail(index, "the answer was malformed", monotonicNs()),
                .done => return self.finish(index),
            }
        }
        assert(reads == 64);
    }

    fn finish(self: *Load, index: u32) LoadError!void {
        const connection = &self.connections[index];
        assert(connection.busy and connection.head_done and connection.body_left == 0);
        const now = monotonicNs();
        const expected = expectedStatus(connection);
        if (connection.status != expected) {
            var text: [96]u8 = undefined;
            const reason = std.fmt.bufPrint(&text, "status {d}, not {d}", .{ connection.status, expected }) catch
                "a wrong status";
            return self.fail(index, reason, now);
        }
        self.result.latencies.record(stats.latencyUs(connection.due_ns, now));
        self.result.answered += 1;
        const since = &self.failing_since_ns[connection.page];
        if (since.* != 0) {
            self.result.longest_outage_ns = @max(self.result.longest_outage_ns, now -| since.*);
            since.* = 0;
        }
        connection.busy = false;
        if (connection.close) {
            // The server ends a connection after its 1,000th request: open it again.
            _ = linux.close(connection.fd);
            connection.fd = -1;
            try self.connect(index);
        }
        self.pushIdle(index);
    }

    /// Counts a failure, remembers the first one's reason, and opens the connection again.
    fn fail(self: *Load, index: u32, reason: []const u8, now: u64) LoadError!void {
        assert(reason.len > 0);
        assert(index < self.open_count);
        const connection = &self.connections[index];
        const was_busy = connection.busy;
        self.result.failed += 1;
        // A page's outage starts when its failed request was due, not when the failure
        // showed, so a hung request's ten seconds count.
        if (was_busy and self.failing_since_ns[connection.page] == 0) {
            self.failing_since_ns[connection.page] = @min(connection.due_ns, now);
        }
        self.note(if (was_busy) connection.page_name else "an idle connection", reason);
        _ = linux.close(connection.fd);
        connection.fd = -1;
        connection.busy = false;
        try self.connect(index);
        // An idle connection is still in the ring, opened again in its place.
        if (was_busy) self.pushIdle(index);
        assert(self.idle_len <= self.open_count);
    }

    fn popIdle(self: *Load) u32 {
        assert(self.idle_len > 0 and self.idle_len <= self.open_count);
        const index = self.idle[self.idle_head];
        self.idle_head = (self.idle_head + 1) % connections_max;
        self.idle_len -= 1;
        assert(index < self.open_count);
        return index;
    }

    fn pushIdle(self: *Load, index: u32) void {
        assert(index < self.open_count);
        assert(self.idle_len < self.open_count);
        self.idle[(self.idle_head + self.idle_len) % connections_max] = index;
        self.idle_len += 1;
    }

    /// Fails each request out longer than `answer_timeout_ns` since it was sent.
    fn expire(self: *Load, now: u64) LoadError!void {
        assert(self.open_count <= connections_max);
        for (self.connections[0..self.open_count], 0..) |*connection, index| {
            if (connection.busy and now > connection.sent_ns + answer_timeout_ns) {
                try self.fail(@intCast(index), "no answer in 10 seconds", now);
            }
        }
    }

    fn busyCount(self: *const Load) u32 {
        assert(self.idle_len <= self.open_count);
        const busy = self.open_count - self.idle_len;
        assert(busy <= connections_max);
        return busy;
    }

    /// Opens `count` connections, all idle.
    fn openAll(self: *Load, count: u32) LoadError!void {
        assert(self.open_count == 0 and self.idle_len == 0);
        assert(count <= connections_max);
        self.open_count = count;
        self.idle_head = 0;
        var index: u32 = 0;
        while (index < count) : (index += 1) {
            self.connections[index] = .{};
            try self.connect(index);
            self.pushIdle(index);
        }
        assert(self.idle_len == count);
    }

    /// Closes every connection; the server sees each end.
    pub fn closeAll(self: *Load) void {
        assert(self.open_count <= connections_max);
        for (self.connections[0..self.open_count]) |*connection| {
            if (connection.fd >= 0) _ = linux.close(connection.fd);
            connection.* = .{};
        }
        self.open_count = 0;
        self.idle_len = 0;
        self.idle_head = 0;
        assert(self.busyCount() == 0);
    }

    /// Connects slot `index` to the socket, retrying while the listen queue is full.
    fn connect(self: *Load, index: u32) LoadError!void {
        assert(index < self.open_count);
        assert(self.connections[index].fd == -1);
        var tries: u32 = 0;
        while (tries < connect_tries_max) : (tries += 1) {
            const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
            if (linux.errno(rc) != .SUCCESS) return error.ConnectFailed;
            const fd: linux.fd_t = @intCast(rc);
            const err = linux.errno(linux.connect(fd, @ptrCast(&self.socket), @sizeOf(linux.sockaddr.un)));
            if (err == .SUCCESS) {
                var event: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .u64 = index } };
                if (linux.errno(linux.epoll_ctl(self.epoll, linux.EPOLL.CTL_ADD, fd, &event)) != .SUCCESS) {
                    _ = linux.close(fd);
                    return error.ConnectFailed;
                }
                self.connections[index].fd = fd;
                return;
            }
            _ = linux.close(fd);
            if (err != .AGAIN) return error.ConnectFailed;
            const pause: linux.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
            _ = linux.nanosleep(&pause, null);
        }
        assert(tries == connect_tries_max);
        return error.ConnectFailed;
    }
};

/// The epoll data that names the timer, beyond any connection's index.
const timer_data: u64 = std.math.maxInt(u64);

/// The status the connection's page must answer, kept while its request is out.
fn expectedStatus(connection: *const Connection) u16 {
    assert(connection.busy);
    assert(connection.expected >= 100 and connection.expected <= 599);
    return connection.expected;
}

pub const Fed = enum { more, done, bad };

/// Takes the next bytes of an answer: the head until its blank line, its status and its
/// Content-Length, then the body. More bytes than the answer holds are `bad`: the load never
/// sends a second request before the first is answered.
fn feed(connection: *Connection, bytes: []const u8) Fed {
    assert(bytes.len > 0);
    assert(connection.busy);
    if (connection.head_done) {
        if (bytes.len > connection.body_left) return .bad;
        connection.body_left -= bytes.len;
        return if (connection.body_left == 0) .done else .more;
    }
    const room = head_size_max - connection.head_len;
    const take: u32 = @intCast(@min(room, bytes.len));
    @memcpy(connection.head[connection.head_len..][0..take], bytes[0..take]);
    connection.head_len += take;
    const head = connection.head[0..connection.head_len];
    const end = std.mem.find(u8, head, "\r\n\r\n") orelse
        return if (connection.head_len == head_size_max) .bad else .more;
    const parsed = parseHead(head[0 .. end + 4]) orelse return .bad;
    connection.head_done = true;
    connection.status = parsed.status;
    connection.close = parsed.close;
    // The body's bytes already here: those after the head in this read and earlier ones.
    const body_here: u64 = (connection.head_len - (end + 4)) + (bytes.len - take);
    if (body_here > parsed.length) return .bad;
    connection.body_left = parsed.length - body_here;
    assert(connection.head_done);
    return if (connection.body_left == 0) .done else .more;
}

const Head = struct { status: u16, length: u64, close: bool };

/// The status and Content-Length of an answer head that ends in its blank line; null when
/// either is missing or malformed.
pub fn parseHead(head: []const u8) ?Head {
    assert(std.mem.endsWith(u8, head, "\r\n\r\n"));
    assert(head.len <= head_size_max);
    if (head.len < 16 or !std.mem.startsWith(u8, head, "HTTP/1.1 ") or head[12] != ' ') return null;
    const status = digitsOf(u16, head[9..12]) orelse return null;
    const field = "\r\ncontent-length:";
    var at: usize = 0;
    var found: ?u64 = null;
    var close = false;
    var lines: u32 = 0;
    // Bound: a head of 4 KiB holds fewer than 4,096 lines.
    while (lines < head_size_max) : (lines += 1) {
        const line_end = std.mem.findPos(u8, head, at + 2, "\r\n") orelse break;
        if (line_end == at) break;
        const line = head[at..line_end];
        if (line.len > field.len and std.ascii.startsWithIgnoreCase(line, field)) {
            const digits = std.mem.trim(u8, line[field.len..], " \t");
            if (found != null) return null;
            found = digitsOf(u64, digits) orelse return null;
        }
        if (std.ascii.eqlIgnoreCase(line, "\r\nconnection: close")) close = true;
        at = line_end;
    }
    const length = found orelse return null;
    return .{ .status = status, .length = length, .close = close };
}

/// A number of plain ASCII digits, at most 15 (no sign, no underscores); null otherwise.
fn digitsOf(comptime T: type, text: []const u8) ?T {
    assert(@typeInfo(T).int.signedness == .unsigned);
    assert(@typeInfo(T).int.bits <= 64);
    if (text.len == 0 or text.len > 15) return null;
    var value: u64 = 0;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return null;
        value = value * 10 + (byte - '0');
    }
    return std.math.cast(T, value);
}

pub fn monotonicNs() u64 {
    var time: linux.timespec = undefined;
    const rc = linux.clock_gettime(.MONOTONIC, &time);
    if (linux.errno(rc) != .SUCCESS) std.debug.panic("clock_gettime: errno {d}", .{@backingInt(linux.errno(rc))});
    assert(time.sec >= 0 and time.nsec >= 0);
    const ns: u64 = @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
    assert(ns > 0);
    return ns;
}

// ---- Tests --------------------------------------------------------------------------------

const testing = std.testing;

test "a head's status and length are read, case aside" {
    const head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\ncontent-LENGTH: 12\r\n\r\n";
    const parsed = parseHead(head).?;
    try testing.expectEqual(@as(u16, 200), parsed.status);
    try testing.expectEqual(@as(u64, 12), parsed.length);
    try testing.expect(!parsed.close);
    try testing.expect(parseHead("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 0\r\n\r\n").?.close);
    try testing.expectEqual(@as(u16, 303), parseHead("HTTP/1.1 303 See Other\r\nContent-Length: 0\r\n\r\n").?.status);
}

test "a head without a length, with two, or with a bad status is refused" {
    try testing.expect(parseHead("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n") == null);
    try testing.expect(parseHead("HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\n") == null);
    try testing.expect(parseHead("HTTP/1.1 2x0 OK\r\nContent-Length: 1\r\n\r\n") == null);
    try testing.expect(parseHead("HTTP/1.0 200 OK\r\nContent-Length: 1\r\n\r\n") == null);
    try testing.expect(parseHead("HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n") == null);
    try testing.expect(parseHead("HTTP/1.1 200 OK\r\nContent-Length: 1_0\r\n\r\n") == null);
    try testing.expect(parseHead("HTTP/1.1 200 OK\r\nContent-Length: +1\r\n\r\n") == null);
    try testing.expect(parseHead("HTTP/1.1 +20 OK\r\nContent-Length: 1\r\n\r\n") == null);
}

test "an answer fed in pieces is done when its body is whole, and extra bytes are bad" {
    var connection: Connection = .{ .busy = true };
    const answer = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello";
    // Split in the head, in the blank line and in the body.
    try testing.expectEqual(Fed.more, feed(&connection, answer[0..10]));
    try testing.expectEqual(Fed.more, feed(&connection, answer[10..36]));
    try testing.expectEqual(Fed.more, feed(&connection, answer[36..40]));
    try testing.expectEqual(Fed.done, feed(&connection, answer[40..]));
    try testing.expectEqual(@as(u16, 200), connection.status);
    var whole: Connection = .{ .busy = true };
    try testing.expectEqual(Fed.done, feed(&whole, answer));
    var extra: Connection = .{ .busy = true };
    try testing.expectEqual(Fed.bad, feed(&extra, answer ++ "!"));
    var later: Connection = .{ .busy = true };
    try testing.expectEqual(Fed.more, feed(&later, answer[0..40]));
    try testing.expectEqual(Fed.bad, feed(&later, "ello!"));
}

test "a head that never ends is bad once it fills its buffer" {
    var connection: Connection = .{ .busy = true };
    const filler: [head_size_max]u8 = @splat('a');
    try testing.expectEqual(Fed.more, feed(&connection, filler[0 .. head_size_max - 1]));
    try testing.expectEqual(Fed.bad, feed(&connection, filler[0..1]));
}
