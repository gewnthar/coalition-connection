//! Test only: a seeded differential test of the server loop on the two real I/O types.
//!
//! The same scripted client sessions run over a real Unix socket against `Server(Real)` (io_uring)
//! and `Server(Epoll)`: whole requests, a request a byte at a time, a client that half-closes,
//! one that resets mid-request, and a reader that stalls until the server's send waits on it.
//! What each client receives, whether it reads end of stream, and the server's counts must match
//! on both types. The seed picks the order of the sessions and their cut points, so a failing
//! seed replays on both types. Seeds 1 and 0x5eed always run; the build's seed (`-Dseed=<n>`,
//! a fresh one per CI run) runs beside them and is printed when its run fails.
//!
//! Sessions run one at a time, each on a connection of its own, against one server per type, so
//! the counts add up across the whole script.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const linux = std.os.linux;
const testing = std.testing;
const constants = @import("../constants.zig");
const io = @import("../io/root.zig");
const connections = @import("connections.zig");
const server_module = @import("server.zig");
const StartupAllocator = @import("../startup_allocator.zig").StartupAllocator;

const Real = io.real.Real;
const Epoll = io.epoll.Epoll;
const Table = connections.Table;
const Server = server_module.Server;

/// The seeds the test runs: the fixed cases, seed 1 and one other, then the build's seed.
const seeds = seeds_fixed ++ [_]u64{@import("test_options").differential_seed};
const seeds_fixed = [_]u64{ 1, 0x5eed };

/// Sessions in one script: each kind once, in a seeded order, then seeded kinds.
const sessions_count: u32 = 10;

/// Ticks one wait may take. Reason: an idle tick sleeps a millisecond, so this is seconds,
/// far past what a local socket needs.
const ticks_max: u32 = 5_000;

/// Idle ticks in a row, with the connection writing, that say a send waits on the client.
const stall_idle_ticks: u32 = 20;

/// Kept-alive requests the stalling reader sends: enough to fill the smallest send buffer
/// the kernel allows several times over with the page's response.
const stall_requests_min: u32 = 8;
const stall_requests_max: u32 = 16;

const request_get = "GET / HTTP/1.1\r\nHost: a\r\n\r\n";
const request_get_close = "GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n";
/// The closing requests a whole session ends with: a page's head, a 404 and a refused head.
const requests_closing = [_][]const u8{
    "HEAD / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n",
    "GET /missing HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n",
    "BREW / HTTP/1.1\r\nHost: a\r\n\r\n",
};

const Kind = enum(u8) { whole, byte_at_a_time, half_closed, reset, stalled };
const kinds_count: u32 = std.enums.values(Kind).len;

const Session = struct {
    kind: Kind,
    /// Where the reset session cuts its second request, or which closing request a whole
    /// session sends; the stalling reader's request count.
    cut: u32,
    closing: u32,
    requests: u32,
};

/// What one client got: its bytes' length and hash, and whether it read end of stream.
const Outcome = struct {
    len: u64,
    hash: u64,
    ended: bool,
};

/// The server's counts both types must agree on. Receives, sends and retries are left out:
/// how bytes split across calls is each type's own.
const Agreed = struct {
    accepts: u64,
    accept_failures: u64,
    receives_bytes: u64,
    requests: u64,
    refusals: u64,
    bytes_sent: u64,
    responses: u64,
    deadlines: u64,
    drops: u64,
    cancels: u64,
    releases: u64,
};

const Result = struct {
    outcomes: [sessions_count]Outcome,
    agreed: Agreed,
    stalls: u32,
};

fn script(seed: u64) [sessions_count]Session {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var kinds: [kinds_count]Kind = undefined;
    for (&kinds, 0..) |*kind, index| kind.* = @fromBackingInt(@intCast(index));
    random.shuffle(Kind, &kinds);
    var result: [sessions_count]Session = undefined;
    for (&result, 0..) |*session, index| {
        session.* = .{
            .kind = if (index < kinds_count) kinds[index] else random.enumValue(Kind),
            .cut = random.intRangeAtMost(u32, 1, request_get.len - 1),
            .closing = random.uintLessThan(u32, requests_closing.len),
            .requests = random.intRangeAtMost(u32, stall_requests_min, stall_requests_max),
        };
    }
    return result;
}

/// Each I/O type in static memory: both hold a slot for every operation in flight.
var real_io: Real = undefined;
var epoll_io: Epoll = undefined;

/// A client socket and what it has read so far.
const Client = struct {
    fd: linux.fd_t,
    len: u64 = 0,
    hasher: std.hash.Wyhash = .init(0),
    ended: bool = false,

    /// Reads what has arrived, without waiting.
    fn readSome(client: *Client) void {
        assert(client.fd > linux.STDERR_FILENO);
        var bytes: [4096]u8 = undefined;
        var reads: u32 = 0;
        while (!client.ended and reads < 64) : (reads += 1) {
            const rc = linux.recvfrom(client.fd, &bytes, bytes.len, linux.MSG.DONTWAIT, null, null);
            if (linux.errno(rc) != .SUCCESS) return;
            if (rc == 0) client.ended = true;
            client.hasher.update(bytes[0..rc]);
            client.len += rc;
        }
    }

    /// Bytes waiting unread in the client's receive queue.
    fn queued(client: *const Client) u64 {
        var count: c_int = 0;
        const rc = linux.ioctl(client.fd, linux.T.FIONREAD, @intFromPtr(&count));
        assert(linux.errno(rc) == .SUCCESS);
        assert(count >= 0);
        return @intCast(count);
    }

    fn write(client: *const Client, bytes: []const u8) !void {
        assert(bytes.len > 0);
        const written = linux.write(client.fd, bytes.ptr, bytes.len);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(written));
        // A local socket's buffer takes a short request whole.
        try testing.expectEqual(bytes.len, written);
    }

    fn outcome(client: *Client) Outcome {
        return .{ .len = client.len, .hash = client.hasher.final(), .ended = client.ended };
    }
};

fn Run(comptime IO: type) type {
    comptime assert(IO == Real or IO == Epoll);
    return struct {
        const Self = @This();
        const Conn = std.meta.Child(@FieldType(Server(IO), "conns"));
        const capacity: u32 = 4;

        dir: [48:0]u8,
        path: [64:0]u8,
        startup: StartupAllocator,
        gpa: std.mem.Allocator,
        table: Table,
        listener: io.listener.Listener,
        server: Server(IO),
        idle_streak: u32,
        stalls: u32,

        fn ioType() *IO {
            return if (IO == Real) &real_io else &epoll_io;
        }

        fn setUp(run: *Self) !void {
            var random: [8]u8 = undefined;
            try testing.expectEqual(random.len, linux.getrandom(&random, random.len, 0));
            const tag = std.mem.readInt(u64, &random, .little);
            _ = try std.fmt.bufPrintSentinel(&run.dir, "/tmp/cc-diff-{x}", .{tag}, 0);
            _ = try std.fmt.bufPrintSentinel(&run.path, "/tmp/cc-diff-{x}/s", .{tag}, 0);
            try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdir(&run.dir, 0o700)));
            errdefer run.removeDir();
            const per_connection: u64 = connections.entry_bytes + @sizeOf(Conn) +
                constants.http_request_size_max + @sizeOf(u16);
            const budget = per_connection * capacity + constants.http_response_size_max + @sizeOf(u16);
            run.startup = .init(testing.allocator, budget);
            run.gpa = run.startup.allocator();
            run.table = try Table.init(run.gpa, capacity);
            errdefer run.table.deinit(run.gpa);
            run.listener = try io.listener.open(std.mem.sliceTo(&run.path, 0));
            errdefer run.listener.close();
            if (IO == Real) {
                real_io = try Real.init(&run.startup, &run.table, linux.geteuid());
            } else {
                try epoll_io.init(&run.startup, &run.table, linux.geteuid());
            }
            errdefer ioType().deinit();
            run.server = try .init(&run.startup, ioType(), &run.table, run.listener.socket, 1, .{});
            run.startup.finishStartup();
            run.idle_streak = 0;
            run.stalls = 0;
        }

        fn tearDown(run: *Self) void {
            assert(run.table.count() == 0);
            ioType().deinit();
            run.listener.close();
            run.startup.beginShutdown();
            run.server.deinit(run.gpa);
            run.table.deinit(run.gpa);
            assert(run.startup.bytes_live == 0);
            run.removeDir();
        }

        fn removeDir(run: *Self) void {
            var lock: [72:0]u8 = undefined;
            const lock_path = std.fmt.bufPrintSentinel(&lock, "{s}.lock", .{std.mem.sliceTo(&run.path, 0)}, 0) catch unreachable;
            _ = linux.unlink(lock_path);
            _ = linux.rmdir(&run.dir);
        }

        /// Ticks until `done` holds, sleeping a millisecond after a tick that found nothing.
        fn tickUntil(run: *Self, comptime done: fn (*Self, *Client, u64) bool, client: *Client, want: u64) !void {
            var ticks: u32 = 0;
            while (!done(run, client, want)) : (ticks += 1) {
                if (ticks == ticks_max) return error.TestUnexpectedResult;
                if (run.server.tick() == 0) {
                    run.idle_streak += 1;
                    const pause: linux.timespec = .{ .sec = 0, .nsec = 1_000_000 };
                    _ = linux.nanosleep(&pause, null);
                } else {
                    run.idle_streak = 0;
                }
                run.server.checkInvariants();
            }
            assert(ticks <= ticks_max);
        }

        fn connect(run: *Self) !Client {
            const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
            try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
            const fd: linux.fd_t = @intCast(rc);
            errdefer _ = linux.close(fd);
            var address: linux.sockaddr.un = .{ .path = @splat(0) };
            const path = std.mem.sliceTo(&run.path, 0);
            @memcpy(address.path[0..path.len], path);
            const connected = linux.connect(fd, @ptrCast(&address), @sizeOf(linux.sockaddr.un));
            try testing.expectEqual(linux.E.SUCCESS, linux.errno(connected));
            return .{ .fd = fd };
        }

        fn ended(run: *Self, client: *Client, want: u64) bool {
            _ = run;
            assert(want == 0);
            client.readSome();
            return client.ended;
        }

        fn readUpTo(run: *Self, client: *Client, want: u64) bool {
            _ = run;
            client.readSome();
            return client.len >= want or client.ended;
        }

        fn received(run: *Self, client: *Client, want: u64) bool {
            _ = client;
            return run.server.counts.bytes_received >= want;
        }

        fn released(run: *Self, client: *Client, want: u64) bool {
            _ = client;
            return run.server.counts.releases >= want;
        }

        fn accepted(run: *Self, client: *Client, want: u64) bool {
            _ = client;
            return run.server.counts.accepts >= want and run.table.count() == 1;
        }

        /// The response has reached the client's queue, or the one connection is writing and
        /// the loop has gone idle: its send waits for the client to read.
        fn deliveredOrStalled(run: *Self, client: *Client, want: u64) bool {
            if (client.len + client.queued() >= want) return true;
            return run.idle_streak >= stall_idle_ticks and run.writing();
        }

        fn writing(run: *const Self) bool {
            for (run.server.conns) |maybe| {
                const conn = maybe orelse continue;
                if (run.table.get(conn.peer).state == .writing) return true;
            }
            return false;
        }

        /// Shrinks the one connection's send buffer to the least the kernel allows, so a
        /// reader that stalls makes the server's send wait.
        fn shrinkSendBuffer(run: *Self) !void {
            assert(run.table.count() == 1);
            for (run.server.conns) |maybe| {
                const conn = maybe orelse continue;
                const socket = run.table.lookup(conn.peer).?.socket;
                const size: c_int = 1;
                const rc = linux.setsockopt(socket, linux.SOL.SOCKET, linux.SO.SNDBUF, @ptrCast(&size), @sizeOf(c_int));
                try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
                return;
            }
            unreachable;
        }

        fn session(run: *Self, plan: Session, page_len: u64) !Outcome {
            var client = try run.connect();
            defer if (client.fd >= 0) {
                _ = linux.close(client.fd);
            };
            switch (plan.kind) {
                .whole => {
                    try client.write(request_get);
                    try run.tickUntil(readUpTo, &client, page_len);
                    try client.write(requests_closing[plan.closing]);
                    try run.tickUntil(ended, &client, 0);
                },
                .byte_at_a_time => {
                    const before = run.server.counts.bytes_received;
                    for (request_get_close, 1..) |byte, sent| {
                        try client.write(&.{byte});
                        try run.tickUntil(received, &client, before + sent);
                    }
                    try run.tickUntil(ended, &client, 0);
                },
                .half_closed => {
                    try client.write(request_get);
                    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.shutdown(client.fd, linux.SHUT.WR)));
                    try run.tickUntil(ended, &client, 0);
                },
                .reset => {
                    // The page arrives unread; closing over it resets the connection while the
                    // server reads the second request's first bytes.
                    const releases = run.server.counts.releases;
                    try client.write(request_get);
                    try run.tickUntil(deliveredOrStalled, &client, page_len);
                    const unread = client.queued();
                    try client.write(request_get[0..plan.cut]);
                    _ = linux.close(client.fd);
                    client.fd = -1;
                    try run.tickUntil(released, &client, releases + 1);
                    return .{ .len = unread, .hash = 0, .ended = true };
                },
                .stalled => {
                    try run.tickUntil(accepted, &client, run.server.counts.accepts + 1);
                    try run.shrinkSendBuffer();
                    var want: u64 = 0;
                    var request: u32 = 0;
                    while (request < plan.requests) : (request += 1) {
                        try client.write(request_get);
                        want += page_len;
                        run.idle_streak = 0;
                        try run.tickUntil(deliveredOrStalled, &client, want);
                        if (client.len + client.queued() < want) {
                            // The send waits on us: read everything, and it goes on.
                            run.stalls += 1;
                            try run.tickUntil(readUpTo, &client, want);
                        }
                    }
                    try run.tickUntil(readUpTo, &client, want);
                    try client.write(request_get_close);
                    try run.tickUntil(ended, &client, 0);
                },
            }
            return client.outcome();
        }

        fn finish(run: *Self) !void {
            run.server.stopAccepting();
            var last = try run.connect();
            _ = linux.close(last.fd);
            last.fd = -1;
            try run.tickUntil(finishedDone, &last, 0);
            try testing.expectEqual(run.server.counts.accepts, ioType().released);
        }

        fn finishedDone(run: *Self, client: *Client, want: u64) bool {
            _ = client;
            assert(want == 0);
            return run.server.finished();
        }

        fn execute(plans: *const [sessions_count]Session) !Result {
            var run: Self = undefined;
            try run.setUp();
            var page_buffer: [2048]u8 = undefined;
            const page_len: u64 = (try kept(&page_buffer)).len;
            var result: Result = undefined;
            for (plans, &result.outcomes) |plan, *outcome| outcome.* = try run.session(plan, page_len);
            try run.finish();
            const counts = run.server.counts;
            result.agreed = .{
                .accepts = counts.accepts,
                .accept_failures = counts.accept_failures,
                .receives_bytes = counts.bytes_received,
                .requests = counts.requests,
                .refusals = counts.refusals,
                .bytes_sent = counts.bytes_sent,
                .responses = counts.responses,
                .deadlines = counts.deadlines_reading + counts.deadlines_writing + counts.deadlines_closing,
                .drops = counts.drops,
                .cancels = counts.cancels,
                .releases = counts.releases,
            };
            result.stalls = run.stalls;
            run.tearDown();
            return result;
        }
    };
}

/// The page's response to a kept-alive GET, as the server writes it.
fn kept(buffer: []u8) ![]const u8 {
    const http_request = @import("http_request.zig");
    const http_response = @import("http_response.zig");
    var scan: http_request.HeadScan = .{};
    const request = try http_request.parse(request_get, &scan);
    const response = @import("router.zig").route(&request);
    assert(!response.close);
    const len = try http_response.write(buffer, response);
    return buffer[0..len];
}

test "server differential: the same seeded client sessions get the same bytes and counts on io_uring and epoll" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    for (seeds) |seed| {
        errdefer std.debug.print("server differential: seed {d} failed; replay with zig build test -Dseed={d}\n", .{ seed, seed });
        const plans = script(seed);
        const on_ring = try Run(Real).execute(&plans);
        const on_epoll = try Run(Epoll).execute(&plans);
        for (plans, on_ring.outcomes, on_epoll.outcomes, 0..) |plan, ring, epoll, index| {
            if (!std.meta.eql(ring, epoll)) {
                std.debug.print("seed {d}, session {d} ({t}): ring {any}, epoll {any}\n", .{ seed, index, plan.kind, ring, epoll });
            }
            try testing.expectEqual(ring, epoll);
            // Every session but the reset reads to end of stream after its answers.
            try testing.expect(ring.ended);
            try testing.expect(ring.len > 0);
        }
        try testing.expectEqual(on_ring.agreed, on_epoll.agreed);
        // Every session's connection was accepted and released, and the last one too;
        // nothing reached a deadline.
        try testing.expectEqual(@as(u64, sessions_count + 1), on_ring.agreed.accepts);
        try testing.expectEqual(on_ring.agreed.accepts, on_ring.agreed.releases);
        try testing.expectEqual(@as(u64, 0), on_ring.agreed.deadlines);
        // The stalling reader made a send wait on both types.
        try testing.expect(on_ring.stalls > 0 and on_epoll.stalls > 0);
    }
}

test "server differential: the script holds each kind of session, and a seed replays the same script" {
    for (seeds) |seed| {
        const plans = script(seed);
        try testing.expectEqualSlices(Session, &plans, &script(seed));
        var seen: [kinds_count]bool = @splat(false);
        for (plans) |plan| seen[@backingInt(plan.kind)] = true;
        for (seen) |kind_seen| try testing.expect(kind_seen);
    }
}

test "server differential: two seeds give two different scripts" {
    // If the seed picked nothing, a fresh seed per run would try nothing new.
    const first = script(seeds_fixed[0]);
    const second = script(seeds_fixed[1]);
    var same: u32 = 0;
    for (first, second) |a, b| {
        if (std.meta.eql(a, b)) same += 1;
    }
    try testing.expect(same < sessions_count);
}
