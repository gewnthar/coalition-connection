//! The loop's side of outgoing HTTPS (roadmap core 7 and core 19).
//!
//! Job:
//!   Each tick, take every completion the outgoing pool (src/net/pool.zig) has ready,
//!   without waiting, and hand each to whoever is waiting for it: the signing key cache's
//!   fetch goes back to the cache; any other request's result goes to the ready queue,
//!   under the tag its submitter gave, for the submitter to take. Then, if the key cache
//!   says a fetch is due, submit it.
//!
//! Generic over the pool (`comptime Pool: type`, with `submit(tls.Request) !u32` and
//! `poll() ?pool.Completion`), so the simulator drives this code with a scripted pool and
//! the server with the real one.
//!
//! One pool slot is kept for the key fetch: other requests are refused with
//! `error.PoolFull` once `requests_max - 1` of them are open (submitted and not yet taken
//! from the ready queue), so a flood of logins can't keep the keys from loading, and the
//! ready queue, which holds every open request, can never overflow.
//!
//! Mail requests (src/mail/sender.zig) share the pool with logins but have their own small
//! ready queue, taken with `nextMailDone`, and at most `mail_requests_max` of them are open
//! at once, so a slow mail service holds at most that many workers.
//!
//! Inputs:
//!   The monotonic time; requests with their tags; the pool's completions.
//!
//! Outputs:
//!   Submissions to the pool; results in the ready queue; the key cache's state. The loop
//!   takes every ready result each tick and hands it to the waiter its tag names, dropping
//!   a result whose waiter has gone (a closed connection), so no result stays open.
//!
//! Limits (src/constants.zig):
//!   outgoing_requests_max, mail_requests_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const pool_type = @import("../net/pool.zig");
const tls = @import("../net/tls.zig");
const keys = @import("../sso/keys.zig");

pub const requests_max = constants.outgoing_requests_max;
pub const mail_requests_max = constants.mail_requests_max;
pub const hook_requests_max = constants.alert_hook_requests_max;
/// Mail and Discord posts open at once, together: one worker is always left for logins.
pub const side_requests_max = constants.outgoing_side_requests_max;

comptime {
    // One slot for the key fetch and at least one for everything else.
    assert(requests_max >= 2);
    // The ready queue holds every request the pool can run but the kept slot.
    assert(requests_max == pool_type.requests_max);
    // Mail never takes the last slot before the key fetch's.
    assert(mail_requests_max >= 1 and mail_requests_max < requests_max - 1);
    assert(hook_requests_max >= 1 and mail_requests_max + hook_requests_max < requests_max - 1);
    assert(side_requests_max >= @max(mail_requests_max, hook_requests_max));
}

pub const SubmitError = pool_type.SubmitError;

/// A result for the request submitted with `tag`.
pub const Done = struct {
    tag: u64,
    result: tls.FetchError!u32,
};

/// Who waits for a pool slot's completion.
const Owner = union(enum) {
    free,
    keys,
    request: u64,
    mail: u64,
    /// A Discord post (src/alerts/hook_sweep.zig), under its tag.
    hook: u64,
    stream: u64,
};

pub fn Outgoing(comptime Pool: type) type {
    return struct {
        const Self = @This();

        pool: *Pool,
        cache: *keys.Cache,
        owners: [requests_max]Owner = @splat(.free),
        /// Requests submitted and not yet taken by `nextDone`.
        open: u32 = 0,
        /// Results waiting to be taken, oldest first.
        ready: [requests_max]Done = undefined,
        ready_head: u32 = 0,
        ready_count: u32 = 0,
        /// Mail requests submitted and not yet taken by `nextMailDone`, and their results
        /// waiting, oldest first.
        mail_open: u32 = 0,
        mail_ready: [mail_requests_max]Done = undefined,
        mail_ready_count: u32 = 0,
        /// Discord posts submitted and not yet taken by `nextHookDone`, and their results
        /// in the order they ended.
        hook_open: u32 = 0,
        hook_ready: [hook_requests_max]Done = undefined,
        hook_ready_count: u32 = 0,
        /// The one stream (src/sde/stream.zig) submitted and not yet taken by
        /// `nextStreamDone`, and its result once it ends.
        stream_open: bool = false,
        stream_done: ?Done = null,
        /// `stopKeys` ran: no key fetch starts again, so a stopping server isn't kept up by
        /// fetches that each start as the last one ends.
        keys_stopped: bool = false,
        counts: struct {
            polled: u64 = 0,
            /// Key fetches the pool refused; the next tick tries again.
            key_refused: u64 = 0,
        } = .{},

        /// Hands a request to the pool; its result comes back from `nextDone` under `tag`.
        /// `request.bytes` and `request.response` must stay valid until then.
        pub fn submit(self: *Self, tag: u64, request: tls.Request) SubmitError!void {
            assert(self.used() < requests_max);
            assert(self.ready_count <= self.open);
            if (self.used() == requests_max - 1) return error.PoolFull;
            const slot = try self.pool.submit(request);
            assert(slot < requests_max);
            assert(self.owners[slot] == .free);
            self.owners[slot] = .{ .request = tag };
            self.open += 1;
        }

        /// Hands a mail request to the pool; its result comes back from `nextMailDone`
        /// under `tag`. Refused with `error.PoolFull` while `mail_requests_max` are open.
        pub fn submitMail(self: *Self, tag: u64, request: tls.Request) SubmitError!void {
            assert(self.mail_open <= mail_requests_max);
            assert(self.mail_ready_count <= self.mail_open);
            if (self.mail_open == mail_requests_max) return error.PoolFull;
            if (self.mail_open + self.hook_open >= side_requests_max) return error.PoolFull;
            if (self.used() == requests_max - 1) return error.PoolFull;
            const slot = try self.pool.submit(request);
            assert(slot < requests_max);
            assert(self.owners[slot] == .free);
            self.owners[slot] = .{ .mail = tag };
            self.mail_open += 1;
        }

        /// Hands a Discord post to the pool; its result comes back from `nextHookDone` under
        /// `tag`. Refused with `error.PoolFull` while `hook_requests_max` are open, or while
        /// mail and posts together hold `side_requests_max` workers.
        pub fn submitHook(self: *Self, tag: u64, request: tls.Request) SubmitError!void {
            assert(self.hook_open <= hook_requests_max);
            assert(self.hook_ready_count <= self.hook_open);
            if (self.hook_open == hook_requests_max) return error.PoolFull;
            if (self.mail_open + self.hook_open >= side_requests_max) return error.PoolFull;
            if (self.used() == requests_max - 1) return error.PoolFull;
            const slot = try self.pool.submit(request);
            assert(slot < requests_max);
            assert(self.owners[slot] == .free);
            self.owners[slot] = .{ .hook = tag };
            self.hook_open += 1;
        }

        /// Takes the oldest Discord result waiting, or null when none is.
        pub fn nextHookDone(self: *Self) ?Done {
            assert(self.hook_ready_count <= self.hook_open);
            if (self.hook_ready_count == 0) return null;
            const done = self.hook_ready[0];
            self.hook_ready_count -= 1;
            @memmove(self.hook_ready[0..self.hook_ready_count], self.hook_ready[1 .. self.hook_ready_count + 1]);
            self.hook_open -= 1;
            assert(self.hook_ready_count <= self.hook_open);
            return done;
        }

        /// Hands a request read by a sink (`tls.Sink`) to the pool; its result comes back from
        /// `nextStreamDone` under `tag`. Refused with `error.PoolFull` while one is open, so
        /// a stream holds at most one worker.
        pub fn submitStream(self: *Self, tag: u64, request: tls.Request) SubmitError!void {
            assert(request.sink != null);
            assert(self.stream_done == null or self.stream_open);
            if (self.stream_open) return error.PoolFull;
            if (self.used() == requests_max - 1) return error.PoolFull;
            const slot = try self.pool.submit(request);
            assert(slot < requests_max);
            assert(self.owners[slot] == .free);
            self.owners[slot] = .{ .stream = tag };
            self.stream_open = true;
        }

        /// Takes the stream's result once it has ended, or null.
        pub fn nextStreamDone(self: *Self) ?Done {
            assert(self.stream_open or self.stream_done == null);
            const done = self.stream_done orelse return null;
            self.stream_done = null;
            self.stream_open = false;
            assert(!self.stream_open);
            return done;
        }

        /// Pool slots held: requests, mail and the stream, open or ended and not yet taken.
        fn used(self: *const Self) u32 {
            assert(self.ready_count <= self.open);
            assert(self.mail_ready_count <= self.mail_open);
            return self.open + self.mail_open + self.hook_open + @intFromBool(self.stream_open);
        }

        /// Takes the oldest mail result waiting, or null when none is.
        pub fn nextMailDone(self: *Self) ?Done {
            assert(self.mail_ready_count <= self.mail_open);
            if (self.mail_ready_count == 0) return null;
            const done = self.mail_ready[0];
            self.mail_ready_count -= 1;
            @memmove(self.mail_ready[0..self.mail_ready_count], self.mail_ready[1 .. self.mail_ready_count + 1]);
            self.mail_open -= 1;
            assert(self.mail_ready_count <= self.mail_open);
            return done;
        }

        /// Takes the oldest result waiting, or null when none is.
        pub fn nextDone(self: *Self) ?Done {
            assert(self.ready_count <= self.open);
            if (self.ready_count == 0) return null;
            const done = self.ready[self.ready_head];
            self.ready_head = (self.ready_head + 1) % requests_max;
            self.ready_count -= 1;
            self.open -= 1;
            assert(self.ready_count <= self.open);
            return done;
        }

        /// One tick: take every completion ready, then submit the key fetch if it is due.
        pub fn tick(self: *Self, now: u64) void {
            assert(self.ready_count <= self.open);
            assert(self.open < requests_max);
            // Each slot completes at most once between submissions, so a tick takes at
            // most one completion per slot.
            var polls: u32 = 0;
            while (polls < requests_max) : (polls += 1) {
                const completion = self.pool.poll() orelse break;
                self.handOver(completion);
            }
            if (!self.keys_stopped and self.cache.fetchDue(now)) self.fetchKeys(now);
            assert(self.ready_count <= self.open);
        }

        /// Starts no key fetch from now on; one in flight still completes. For a server
        /// stopping once no login waits: with SSO down, a failed fetch ends just as the
        /// next falls due, so without this one would always be in flight.
        pub fn stopKeys(self: *Self) void {
            assert(!self.keys_stopped);
            // At most one fetch is out, and none is started from here on.
            var fetches: u32 = 0;
            for (self.owners) |owner| fetches += @intFromBool(owner == .keys);
            assert(fetches == @intFromBool(self.cache.fetching));
            self.keys_stopped = true;
        }

        fn handOver(self: *Self, completion: pool_type.Completion) void {
            assert(completion.slot < requests_max);
            const owner = self.owners[completion.slot];
            assert(owner != .free);
            self.owners[completion.slot] = .free;
            self.counts.polled += 1;
            switch (owner) {
                .free => unreachable,
                .keys => self.cache.fetchEnded(completion.result),
                .request => |tag| {
                    assert(self.ready_count < self.open);
                    const at = (self.ready_head + self.ready_count) % requests_max;
                    self.ready[at] = .{ .tag = tag, .result = completion.result };
                    self.ready_count += 1;
                },
                .mail => |tag| {
                    assert(self.mail_ready_count < self.mail_open);
                    self.mail_ready[self.mail_ready_count] = .{ .tag = tag, .result = completion.result };
                    self.mail_ready_count += 1;
                },
                .hook => |tag| {
                    assert(self.hook_ready_count < self.hook_open);
                    self.hook_ready[self.hook_ready_count] = .{ .tag = tag, .result = completion.result };
                    self.hook_ready_count += 1;
                },
                .stream => |tag| {
                    assert(self.stream_open and self.stream_done == null);
                    self.stream_done = .{ .tag = tag, .result = completion.result };
                },
            }
        }

        fn fetchKeys(self: *Self, now: u64) void {
            assert(!self.cache.fetching);
            assert(self.cache.fetchDue(now));
            const request: tls.Request = .{ .host = .login, .bytes = keys.request, .response = &self.cache.reply };
            const slot = self.pool.submit(request) catch |err| switch (err) {
                error.PoolFull => {
                    // The kept slot makes this unreachable with this pool; counted anyway.
                    self.counts.key_refused += 1;
                    return;
                },
            };
            assert(slot < requests_max);
            assert(self.owners[slot] == .free);
            self.owners[slot] = .keys;
            self.cache.fetchStarted(now);
        }

        /// Checks the owners against the counts. Tests and the simulator call it.
        pub fn checkInvariants(self: *const Self) void {
            var requests: u32 = 0;
            var mails: u32 = 0;
            var hooks: u32 = 0;
            var fetches: u32 = 0;
            var streams: u32 = 0;
            for (self.owners) |owner| switch (owner) {
                .free => {},
                .keys => fetches += 1,
                .request => requests += 1,
                .mail => mails += 1,
                .hook => hooks += 1,
                .stream => streams += 1,
            };
            assert(streams + @intFromBool(self.stream_done != null) == @intFromBool(self.stream_open));
            assert(fetches == @intFromBool(self.cache.fetching));
            assert(requests + self.ready_count == self.open);
            assert(mails + self.mail_ready_count == self.mail_open);
            assert(self.mail_open <= mail_requests_max);
            assert(hooks + self.hook_ready_count == self.hook_open);
            assert(self.hook_open <= hook_requests_max);
            assert(self.mail_open + self.hook_open <= side_requests_max);
            assert(self.used() < requests_max);
        }
    };
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const vectors = @import("../sso/jwt_vectors.zig");
const linux = std.os.linux;

/// Answers the key request with EVE's key set, and anything else with its own bytes.
const KeyServer = struct {
    pub fn fetch(self: *KeyServer, request: tls.Request) tls.FetchError!u32 {
        _ = self;
        assert(request.bytes.len > 0);
        assert(request.response.len >= request.bytes.len);
        if (std.mem.eql(u8, request.bytes, keys.request)) {
            const body = "{\"keys\":[{\"kty\":\"RSA\",\"kid\":\"" ++ vectors.key_id ++ "\",\"e\":\"AQAB\",\"n\":\"" ++ vectors.modulus ++ "\"}]}";
            const text = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{body.len}) ++ body;
            @memcpy(request.response[0..text.len], text);
            return @intCast(text.len);
        }
        if (std.mem.eql(u8, request.bytes, "fail")) return error.Timeout;
        @memcpy(request.response[0..request.bytes.len], request.bytes);
        return @intCast(request.bytes.len);
    }
};

/// Ticks until `done` says so, polling the pool's pipe between ticks.
fn tickUntil(outgoing: anytype, pool: anytype, comptime done: fn (@TypeOf(outgoing)) bool) !void {
    assert(outgoing.open < requests_max);
    assert(pool.readyFd() >= 0);
    for (0..500) |_| {
        outgoing.tick(0);
        outgoing.checkInvariants();
        if (done(outgoing)) return;
        var fds = [_]linux.pollfd{.{ .fd = pool.readyFd(), .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&fds, 1, 10);
    }
    return error.TestTimedOut;
}

test "outgoing: the real pool's completions reach the key cache and the waiters" {
    var transports: [pool_type.workers_max]KeyServer = @splat(.{});
    var pool: pool_type.Pool(KeyServer) = .{ .transports = &transports };
    try pool.start();
    defer pool.stopWorkers();
    var cache: keys.Cache = .{};
    var outgoing: Outgoing(pool_type.Pool(KeyServer)) = .{ .pool = &pool, .cache = &cache };
    var responses: [2][8]u8 = undefined;
    try outgoing.submit(7, .{ .host = .esi, .bytes = "abc", .response = &responses[0] });
    try outgoing.submit(9, .{ .host = .esi, .bytes = "fail", .response = &responses[1] });
    const Check = struct {
        fn done(o: *Outgoing(pool_type.Pool(KeyServer))) bool {
            return o.cache.count > 0 and o.ready_count == 2;
        }
    };
    try tickUntil(&outgoing, &pool, Check.done);
    try testing.expectEqual(@as(u64, 1), cache.counts.fetches);
    try testing.expect(cache.find(vectors.key_id) != null);
    var seen: [2]bool = @splat(false);
    for (0..2) |_| {
        const done = outgoing.nextDone().?;
        if (done.tag == 7) {
            try testing.expectEqual(@as(u32, 3), try done.result);
            try testing.expectEqualStrings("abc", responses[0][0..3]);
            seen[0] = true;
        } else {
            try testing.expectEqual(@as(u64, 9), done.tag);
            try testing.expectError(error.Timeout, done.result);
            seen[1] = true;
        }
    }
    try testing.expect(seen[0] and seen[1]);
    try testing.expectEqual(@as(?Done, null), outgoing.nextDone());
    try testing.expectEqual(@as(u32, 0), outgoing.open);
}

/// A pool that holds every request until told, completing them in submission order.
const HeldPool = struct {
    slots: [requests_max]bool = @splat(false),
    held: [requests_max]u32 = undefined,
    held_count: u32 = 0,
    released: u32 = 0,
    results: [requests_max]tls.FetchError!u32 = undefined,

    pub fn submit(self: *HeldPool, request: tls.Request) pool_type.SubmitError!u32 {
        request.check();
        const slot = std.mem.findScalar(bool, &self.slots, false) orelse return error.PoolFull;
        assert(self.held_count < self.held.len);
        self.slots[slot] = true;
        self.held[self.held_count] = @intCast(slot);
        self.results[slot] = if (std.mem.eql(u8, request.bytes, keys.request)) error.ConnectFailed else 1;
        self.held_count += 1;
        return @intCast(slot);
    }

    pub fn poll(self: *HeldPool) ?pool_type.Completion {
        if (self.released == 0) return null;
        assert(self.held_count > 0);
        assert(self.released <= self.held_count);
        const slot = self.held[0];
        @memmove(self.held[0 .. self.held_count - 1], self.held[1..self.held_count]);
        self.held_count -= 1;
        self.released -= 1;
        self.slots[slot] = false;
        return .{ .slot = slot, .result = self.results[slot] };
    }
};

test "outgoing: one slot is kept for the key fetch, so requests can't crowd it out" {
    var pool: HeldPool = .{};
    var cache: keys.Cache = .{};
    var outgoing: Outgoing(HeldPool) = .{ .pool = &pool, .cache = &cache };
    var response: [1]u8 = undefined;
    for (0..requests_max - 1) |tag| try outgoing.submit(tag, .{ .host = .esi, .bytes = "x", .response = &response });
    try testing.expectError(error.PoolFull, outgoing.submit(99, .{ .host = .esi, .bytes = "x", .response = &response }));
    // The key fetch still finds its slot.
    outgoing.tick(0);
    outgoing.checkInvariants();
    try testing.expect(cache.fetching);
    try testing.expectEqual(@as(u64, 0), outgoing.counts.key_refused);
    // Results not yet taken still count as open: completing them frees no room.
    pool.released = requests_max;
    outgoing.tick(1);
    outgoing.checkInvariants();
    try testing.expect(!cache.fetching);
    try testing.expectEqual(@as(u64, 1), cache.counts.fetch_failed);
    try testing.expectEqual(requests_max - 1, outgoing.ready_count);
    try testing.expectError(error.PoolFull, outgoing.submit(99, .{ .host = .esi, .bytes = "x", .response = &response }));
    // Taken in submission order, each under its own tag.
    for (0..requests_max - 1) |tag| try testing.expectEqual(@as(u64, tag), outgoing.nextDone().?.tag);
    try outgoing.submit(99, .{ .host = .esi, .bytes = "x", .response = &response });
    // SSO was down: the next fetch waits out the interval.
    outgoing.tick(keys.fetch_interval_ns - 1);
    try testing.expect(!cache.fetching);
    outgoing.tick(keys.fetch_interval_ns + 1);
    try testing.expect(cache.fetching);
    outgoing.checkInvariants();
}

test "outgoing: after stopKeys no key fetch starts, and the one in flight still completes" {
    var pool: HeldPool = .{};
    var cache: keys.Cache = .{};
    var outgoing: Outgoing(HeldPool) = .{ .pool = &pool, .cache = &cache };
    outgoing.tick(0);
    try testing.expect(cache.fetching);
    outgoing.stopKeys();
    // The fetch fails just as the next would fall due: with the keys stopped, none starts.
    pool.released = 1;
    const later = keys.fetch_interval_ns;
    outgoing.tick(later);
    outgoing.checkInvariants();
    try testing.expect(!cache.fetching);
    try testing.expectEqual(@as(u64, 1), cache.counts.fetches);
    try testing.expectEqual(@as(u64, 1), cache.counts.fetch_failed);
    outgoing.tick(later * 3);
    try testing.expect(!cache.fetching);
    try testing.expectEqual(@as(u32, 0), pool.held_count);
}

test "outgoing: mail has its own results and at most its share of the pool" {
    var pool: HeldPool = .{};
    var cache: keys.Cache = .{};
    var outgoing: Outgoing(HeldPool) = .{ .pool = &pool, .cache = &cache };
    var response: [1]u8 = undefined;
    for (0..mail_requests_max) |tag| try outgoing.submitMail(100 + tag, .{ .host = .brevo, .bytes = "m", .response = &response });
    try testing.expectError(error.PoolFull, outgoing.submitMail(199, .{ .host = .brevo, .bytes = "m", .response = &response }));
    // Logins still get every slot but the key fetch's and the mail's.
    for (0..requests_max - 1 - mail_requests_max) |tag| try outgoing.submit(tag, .{ .host = .login, .bytes = "x", .response = &response });
    try testing.expectError(error.PoolFull, outgoing.submit(99, .{ .host = .login, .bytes = "x", .response = &response }));
    outgoing.tick(0);
    outgoing.checkInvariants();
    try testing.expect(cache.fetching);
    // Results go to their own queues: mail never reaches the login's, nor the login's mail's.
    pool.released = mail_requests_max;
    outgoing.tick(1);
    outgoing.checkInvariants();
    try testing.expectEqual(@as(u32, mail_requests_max), outgoing.mail_ready_count);
    try testing.expectEqual(@as(u32, 0), outgoing.ready_count);
    try testing.expectEqual(@as(?Done, null), outgoing.nextDone());
    try testing.expectEqual(@as(u64, 100), outgoing.nextMailDone().?.tag);
    try testing.expectEqual(@as(u64, 101), outgoing.nextMailDone().?.tag);
    try testing.expectEqual(@as(?Done, null), outgoing.nextMailDone());
    outgoing.checkInvariants();
    // Taken mail results free their slots for anyone; the key fetch's slot stays kept.
    try outgoing.submitMail(102, .{ .host = .brevo, .bytes = "m", .response = &response });
    try outgoing.submit(98, .{ .host = .login, .bytes = "x", .response = &response });
    outgoing.checkInvariants();
    try testing.expectError(error.PoolFull, outgoing.submit(97, .{ .host = .login, .bytes = "x", .response = &response }));
    try testing.expectError(error.PoolFull, outgoing.submitMail(103, .{ .host = .brevo, .bytes = "m", .response = &response }));
}

test "outgoing: Discord posts have their own results, and leave a worker with mail out" {
    var pool: HeldPool = .{};
    var cache: keys.Cache = .{};
    var outgoing: Outgoing(HeldPool) = .{ .pool = &pool, .cache = &cache };
    var response: [1]u8 = undefined;
    const post: tls.Request = .{ .host = .discord, .bytes = "d", .response = &response };
    const mail: tls.Request = .{ .host = .brevo, .bytes = "m", .response = &response };
    for (0..hook_requests_max) |tag| try outgoing.submitHook(200 + tag, post);
    try testing.expectError(error.PoolFull, outgoing.submitHook(299, post));
    // Mail and posts together hold at most `side_requests_max` workers.
    for (0..side_requests_max - hook_requests_max) |tag| try outgoing.submitMail(100 + tag, mail);
    try testing.expectError(error.PoolFull, outgoing.submitMail(199, mail));
    outgoing.checkInvariants();
    pool.released = hook_requests_max;
    outgoing.tick(1);
    outgoing.checkInvariants();
    // The posts' results never reach the mail's queue, nor the login's.
    try testing.expectEqual(@as(?Done, null), outgoing.nextMailDone());
    try testing.expectEqual(@as(?Done, null), outgoing.nextDone());
    try testing.expectEqual(@as(u64, 200), outgoing.nextHookDone().?.tag);
    try testing.expectEqual(@as(u64, 201), outgoing.nextHookDone().?.tag);
    try testing.expectEqual(@as(?Done, null), outgoing.nextHookDone());
    try outgoing.submitMail(101, mail);
    try outgoing.submitHook(202, post);
    try testing.expectError(error.PoolFull, outgoing.submitHook(203, post));
    outgoing.checkInvariants();
}

fn noSink(context: *anyopaque, reader: *std.Io.Reader) tls.FetchError!u32 {
    _ = context;
    _ = reader;
    return 0;
}

test "outgoing: one stream at a time, with its own result, and never the key fetch's slot" {
    var pool: HeldPool = .{};
    var cache: keys.Cache = .{};
    var outgoing: Outgoing(HeldPool) = .{ .pool = &pool, .cache = &cache };
    var response: [1]u8 = undefined;
    var context: u8 = 0;
    const stream: tls.Request = .{ .host = .sde, .bytes = "s", .response = &.{}, .sink = .{ .context = &context, .consume = noSink, .deadline_ns = 1 } };
    try outgoing.submitStream(500, stream);
    try testing.expectError(error.PoolFull, outgoing.submitStream(501, stream));
    // The stream takes a slot: logins get every other one but the key fetch's.
    for (0..requests_max - 2) |tag| try outgoing.submit(tag, .{ .host = .login, .bytes = "x", .response = &response });
    try testing.expectError(error.PoolFull, outgoing.submit(99, .{ .host = .login, .bytes = "x", .response = &response }));
    outgoing.tick(0);
    outgoing.checkInvariants();
    try testing.expect(cache.fetching);
    // The stream ends first: its result is its own, and nobody else's.
    pool.released = 1;
    outgoing.tick(1);
    outgoing.checkInvariants();
    try testing.expectEqual(@as(?Done, null), outgoing.nextDone());
    const done = outgoing.nextStreamDone().?;
    try testing.expectEqual(@as(u64, 500), done.tag);
    try testing.expectEqual(@as(?Done, null), outgoing.nextStreamDone());
    outgoing.checkInvariants();
    // Its slot is free again, for a login or the next stream, but the kept one stays kept.
    try outgoing.submitStream(502, stream);
    try testing.expectError(error.PoolFull, outgoing.submit(98, .{ .host = .login, .bytes = "x", .response = &response }));
    outgoing.checkInvariants();
}
