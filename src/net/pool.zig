//! The outgoing worker pool (roadmap core 7): blocking HTTPS kept off the event loop.
//!
//! Job:
//!   Run outgoing exchanges on a fixed set of worker threads, so std's TLS client, which
//!   blocks until each handshake step's bytes arrive, never stalls the event loop. The loop
//!   submits a request into a free slot and later takes its completion; it never waits.
//!
//! Inputs:
//!   One transport per worker (`tls.Fetcher` in the app, a fake in tests), set up at
//!   startup; then requests from the loop's thread.
//!
//! Outputs:
//!   A slot ID per accepted request, or `error.PoolFull`; later, a completion per request
//!   with the reply's length or a named error. `readyFd` becomes readable when a
//!   completion waits, so the loop polls it beside its own sockets.
//!
//! Requests and completions pass as 4-byte slot indices through two pipes: a pipe is a
//! bounded queue the kernel locks, its read end can be polled like any descriptor, and,
//! unlike an eventfd's counter, it says which slot finished. Writes of 4 bytes are atomic
//! and the pipes hold every slot at once, so a write never blocks the loop. A slot belongs
//! to the loop while free or done and to one worker while it runs; the slot's `done` flag
//! hands the result back with release and acquire ordering.
//!
//! Threads, slots, pipes and the transports' buffers are all fixed at startup; nothing is
//! allocated while running.
//!
//! Limits (src/constants.zig):
//!   outgoing_workers_max, outgoing_requests_max.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const constants = @import("../constants.zig");
const tls = @import("tls.zig");

pub const workers_max = constants.outgoing_workers_max;
pub const requests_max = constants.outgoing_requests_max;

/// The smallest pipe Linux makes is one page.
const pipe_capacity_min: u32 = 4096;
const index_size: u32 = @sizeOf(u32);

comptime {
    // Every slot and a stop message per worker fit in a pipe at once.
    assert((requests_max + workers_max) * index_size <= pipe_capacity_min);
    assert(workers_max > 0);
    assert(requests_max >= workers_max);
}

pub const SubmitError = error{
    /// Every slot holds a request in flight or a completion not yet taken.
    PoolFull,
};

pub const StartError = error{
    /// A pipe or a thread couldn't be made.
    SystemResources,
};

pub const Completion = struct {
    slot: u32,
    result: tls.FetchError!u32,
};

/// `Transport` has `fn fetch(*Transport, tls.Request) tls.FetchError!u32`.
pub fn Pool(comptime Transport: type) type {
    return struct {
        const Self = @This();

        /// The slot index that tells a worker to exit.
        const stop: u32 = std.math.maxInt(u32);

        const Slot = struct {
            request: tls.Request = undefined,
            result: tls.FetchError!u32 = 0,
            done: std.atomic.Value(bool) = .init(false),
        };

        transports: *[workers_max]Transport,
        slots: [requests_max]Slot = @splat(.{}),
        /// Owned by the loop's thread alone.
        busy: [requests_max]bool = @splat(false),
        threads: [workers_max]?std.Thread = @splat(null),
        /// Set by `stopWorkers`: requests still queued complete with error.Stopped.
        stopping: std.atomic.Value(bool) = .init(false),
        /// Read end, write end.
        requests: [2]linux.fd_t = .{ -1, -1 },
        completions: [2]linux.fd_t = .{ -1, -1 },

        /// Makes the pipes and starts the workers. Startup only.
        pub fn start(self: *Self) StartError!void {
            assert(self.requests[0] == -1);
            assert(self.threads[0] == null);
            self.stopping.store(false, .release);
            if (linux.errno(linux.pipe2(&self.requests, .{ .CLOEXEC = true })) != .SUCCESS) {
                return error.SystemResources;
            }
            if (linux.errno(linux.pipe2(&self.completions, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) {
                closePair(&self.requests);
                return error.SystemResources;
            }
            for (&self.threads, 0..) |*thread, index| {
                thread.* = std.Thread.spawn(.{}, work, .{ self, @as(u32, @intCast(index)) }) catch {
                    self.stopWorkers();
                    return error.SystemResources;
                };
            }
        }

        /// Stops every worker once its current exchange ends, and closes the pipes. Requests
        /// still queued don't run: each completes with error.Stopped, and is dropped when the
        /// pipes close.
        pub fn stopWorkers(self: *Self) void {
            assert(self.requests[1] != -1);
            self.stopping.store(true, .release);
            var started: u32 = 0;
            for (self.threads) |thread| started += @intFromBool(thread != null);
            for (0..started) |_| writeIndex(self.requests[1], stop);
            for (&self.threads) |*thread| {
                if (thread.*) |handle| handle.join();
                thread.* = null;
            }
            closePair(&self.requests);
            closePair(&self.completions);
            assert(self.requests[1] == -1);
        }

        /// Readable while a completion waits to be taken.
        pub fn readyFd(self: *const Self) linux.fd_t {
            assert(self.completions[0] != -1);
            assert(self.completions[1] != -1);
            return self.completions[0];
        }

        /// Hands a request to the workers. `request.bytes` and `request.response`, or its
        /// sink, must stay valid until its completion is taken.
        pub fn submit(self: *Self, request: tls.Request) SubmitError!u32 {
            request.check();
            assert(self.requests[1] != -1); // Started, and not stopped yet.
            const slot = std.mem.findScalar(bool, &self.busy, false) orelse return error.PoolFull;
            assert(!self.slots[slot].done.load(.acquire));
            self.busy[slot] = true;
            self.slots[slot].request = request;
            writeIndex(self.requests[1], @intCast(slot));
            return @intCast(slot);
        }

        /// Takes one completion, or null when none waits. The slot is free again after.
        pub fn poll(self: *Self) ?Completion {
            const slot = readIndex(self.completions[0]) orelse return null;
            assert(slot < requests_max);
            assert(self.busy[slot]);
            const entry = &self.slots[slot];
            // The worker's release store makes its result visible here.
            assert(entry.done.load(.acquire));
            const completion: Completion = .{ .slot = slot, .result = entry.result };
            entry.done.store(false, .monotonic);
            self.busy[slot] = false;
            return completion;
        }

        fn work(self: *Self, worker: u32) void {
            assert(worker < workers_max);
            const transport = &self.transports[worker];
            // A worker runs for the process's life; the bound is never reached.
            for (0..std.math.maxInt(u64)) |_| {
                const slot = waitIndex(self.requests[0]);
                if (slot == stop) return;
                assert(slot < requests_max);
                const entry = &self.slots[slot];
                assert(!entry.done.load(.monotonic));
                entry.result = if (self.stopping.load(.acquire)) error.Stopped else transport.fetch(entry.request);
                entry.done.store(true, .release);
                writeIndex(self.completions[1], slot);
            }
        }
    };
}

fn closePair(fds: *[2]linux.fd_t) void {
    assert(fds[0] != -1);
    assert(fds[1] != -1);
    _ = linux.close(fds[0]);
    _ = linux.close(fds[1]);
    fds.* = .{ -1, -1 };
}

/// Interrupted calls retried before giving up; a signal storm this long is a bug.
const retries_max: u32 = 1024;

/// Writes one index. The pipe holds every index at once, so the write can't block or be
/// short; anything else is a broken invariant.
fn writeIndex(fd: linux.fd_t, index: u32) void {
    assert(fd >= 0);
    const bytes = std.mem.asBytes(&index);
    for (0..retries_max) |_| {
        const rc = linux.write(fd, bytes.ptr, bytes.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                assert(rc == index_size);
                return;
            },
            .INTR => continue,
            else => |errno| std.debug.panic("outgoing pipe write failed: errno {d}", .{@backingInt(errno)}),
        }
    }
    std.debug.panic("outgoing pipe write interrupted {d} times", .{retries_max});
}

/// Waits for one index on the blocking request pipe.
fn waitIndex(fd: linux.fd_t) u32 {
    assert(fd >= 0);
    for (0..retries_max) |_| {
        if (readOnce(fd)) |result| {
            if (result) |index| return index;
        }
    }
    std.debug.panic("outgoing request pipe interrupted {d} times", .{retries_max});
}

/// Reads one index from the non-blocking completion pipe, or null when it is empty.
fn readIndex(fd: linux.fd_t) ?u32 {
    assert(fd >= 0);
    for (0..retries_max) |_| {
        const result = readOnce(fd) orelse continue;
        return result;
    }
    std.debug.panic("outgoing completion pipe interrupted {d} times", .{retries_max});
}

/// One read: null when interrupted, then null inside for an empty non-blocking pipe.
fn readOnce(fd: linux.fd_t) ??u32 {
    var index: u32 = undefined;
    const bytes = std.mem.asBytes(&index);
    const rc = linux.read(fd, bytes.ptr, bytes.len);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .INTR => return null,
        .AGAIN => return @as(?u32, null),
        else => |errno| std.debug.panic("outgoing pipe read failed: errno {d}", .{@backingInt(errno)}),
    }
    // Writers write whole indices of 4 bytes, which pipes keep whole; the write ends
    // stay open while anyone reads.
    assert(rc == index_size);
    assert(index == std.math.maxInt(u32) or index < requests_max);
    return index;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// Answers with the request's length, or fails when the request is "fail".
const Echo = struct {
    calls: u32 = 0,

    fn fetch(self: *Echo, request: tls.Request) tls.FetchError!u32 {
        assert(request.bytes.len > 0);
        self.calls += 1;
        if (std.mem.eql(u8, request.bytes, "fail")) return error.Timeout;
        if (request.sink) |sink| {
            var reader: std.Io.Reader = .fixed(request.bytes);
            return sink.consume(sink.context, &reader);
        }
        assert(request.response.len >= request.bytes.len);
        @memcpy(request.response[0..request.bytes.len], request.bytes);
        return @intCast(request.bytes.len);
    }
};

/// A sink that counts the bytes it is handed.
const Counter = struct {
    read: u32 = 0,

    fn consume(context: *anyopaque, reader: *std.Io.Reader) tls.FetchError!u32 {
        const self: *Counter = @ptrCast(@alignCast(context));
        self.read = @intCast(reader.buffered().len);
        return self.read;
    }
};

/// Waits up to a few seconds for the next completion.
fn next(pool: anytype) !Completion {
    for (0..500) |_| {
        if (pool.poll()) |completion| return completion;
        var fds = [_]linux.pollfd{.{ .fd = pool.readyFd(), .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&fds, 1, 10);
    }
    return error.TestTimedOut;
}

test "pool: requests complete with their own results, errors included" {
    var transports: [workers_max]Echo = @splat(.{});
    var pool: Pool(Echo) = .{ .transports = &transports };
    try pool.start();
    defer pool.stopWorkers();
    var responses: [3][8]u8 = undefined;
    const ok_a = try pool.submit(.{ .host = .esi, .bytes = "abc", .response = &responses[0] });
    const failing = try pool.submit(.{ .host = .login, .bytes = "fail", .response = &responses[1] });
    const ok_b = try pool.submit(.{ .host = .esi, .bytes = "hello", .response = &responses[2] });
    try testing.expect(ok_a != failing and failing != ok_b and ok_a != ok_b);
    var seen: [3]bool = @splat(false);
    for (0..3) |_| {
        const completion = try next(&pool);
        if (completion.slot == ok_a) {
            try testing.expectEqual(@as(u32, 3), try completion.result);
            try testing.expectEqualStrings("abc", responses[0][0..3]);
            seen[0] = true;
        } else if (completion.slot == failing) {
            try testing.expectError(error.Timeout, completion.result);
            seen[1] = true;
        } else {
            try testing.expectEqual(ok_b, completion.slot);
            try testing.expectEqual(@as(u32, 5), try completion.result);
            seen[2] = true;
        }
    }
    try testing.expect(seen[0] and seen[1] and seen[2]);
    try testing.expectEqual(@as(?Completion, null), pool.poll());
}

test "pool: a request whose reply a sink reads completes like any other" {
    var transports: [workers_max]Echo = @splat(.{});
    var pool: Pool(Echo) = .{ .transports = &transports };
    try pool.start();
    defer pool.stopWorkers();
    var counter: Counter = .{};
    const sink: tls.Sink = .{ .context = &counter, .consume = Counter.consume, .deadline_ns = std.math.maxInt(u64) };
    const slot = try pool.submit(.{ .host = .sde, .bytes = "stream", .response = &.{}, .sink = sink });
    const completion = try next(&pool);
    try testing.expectEqual(slot, completion.slot);
    try testing.expectEqual(@as(u32, 6), try completion.result);
    try testing.expectEqual(@as(u32, 6), counter.read);
}

test "pool: a full pool refuses until a completion is taken" {
    var transports: [workers_max]Echo = @splat(.{});
    var pool: Pool(Echo) = .{ .transports = &transports };
    try pool.start();
    defer pool.stopWorkers();
    var responses: [requests_max + 1][8]u8 = undefined;
    for (responses[0..requests_max]) |*response| {
        _ = try pool.submit(.{ .host = .esi, .bytes = "x", .response = response });
    }
    // Every worker may have finished, but no completion was taken, so no slot is free.
    const refused = pool.submit(.{ .host = .esi, .bytes = "x", .response = &responses[requests_max] });
    try testing.expectError(error.PoolFull, refused);
    const first = try next(&pool);
    const reused = try pool.submit(.{ .host = .esi, .bytes = "y", .response = &responses[requests_max] });
    try testing.expectEqual(first.slot, reused);
    var calls: u32 = 0;
    for (0..requests_max) |_| _ = try next(&pool);
    pool.stopWorkers();
    for (transports) |transport| calls += transport.calls;
    try testing.expectEqual(@as(u32, requests_max + 1), calls);
    // stopWorkers ran; restart so the deferred stop has pipes to close.
    try pool.start();
}

test "pool: stopping joins every worker and closes the pipes" {
    var transports: [workers_max]Echo = @splat(.{});
    var pool: Pool(Echo) = .{ .transports = &transports };
    try pool.start();
    for (pool.threads) |thread| try testing.expect(thread != null);
    pool.stopWorkers();
    for (pool.threads) |thread| try testing.expect(thread == null);
    try testing.expectEqual(@as(linux.fd_t, -1), pool.requests[0]);
    try testing.expectEqual(@as(linux.fd_t, -1), pool.completions[1]);
}

/// Takes 20 ms a request, so requests queue behind it.
const Slow = struct {
    calls: std.atomic.Value(u32) = .init(0),

    fn fetch(self: *Slow, request: tls.Request) tls.FetchError!u32 {
        _ = self.calls.fetchAdd(1, .monotonic);
        const pause: linux.timespec = .{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
        _ = linux.nanosleep(&pause, null);
        return @intCast(request.bytes.len);
    }
};

test "pool: stopping skips the requests still queued" {
    var transports: [workers_max]Slow = @splat(.{});
    var pool: Pool(Slow) = .{ .transports = &transports };
    try pool.start();
    var responses: [requests_max][8]u8 = undefined;
    for (&responses) |*response| _ = try pool.submit(.{ .host = .esi, .bytes = "x", .response = response });
    const started = @import("socket.zig").nowNs();
    pool.stopWorkers();
    var calls: u32 = 0;
    for (&transports) |*transport| calls += transport.calls.load(.monotonic);
    // Running every request would take requests_max / workers_max rounds of 20 ms.
    try testing.expect(calls < requests_max);
    const elapsed = @import("socket.zig").nowNs() - started;
    try testing.expect(elapsed < (requests_max / workers_max) * 20 * std.time.ns_per_ms);
}
