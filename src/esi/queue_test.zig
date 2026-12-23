//! Unit tests for the ESI request queue (src/esi/queue.zig), over a fake outgoing pool.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const tls = @import("../net/tls.zig");
const queue = @import("queue.zig");
const route = @import("route.zig");

const pending_max: u32 = 32;

/// Accepts up to `room` submissions, then refuses with PoolFull.
const Fake = struct {
    room: u32 = pending_max,
    tags: [pending_max]u64 = undefined,
    requests: [pending_max]tls.Request = undefined,
    len: u32 = 0,
    refused: u32 = 0,

    pub fn submit(fake: *Fake, tag: u64, request: tls.Request) error{PoolFull}!void {
        assert(request.bytes.len > 0);
        assert(fake.len <= pending_max);
        if (fake.room == 0 or fake.len == pending_max) {
            fake.refused += 1;
            return error.PoolFull;
        }
        fake.room -= 1;
        fake.tags[fake.len] = tag;
        fake.requests[fake.len] = request;
        fake.len += 1;
    }

    /// Writes `text` as the reply to submission `at` and returns its length.
    fn reply(fake: *Fake, at: u32, text: []const u8) u32 {
        assert(at < fake.len);
        @memcpy(fake.requests[at].response[0..text.len], text);
        return @intCast(text.len);
    }
};

const Q = queue.Queue(Fake);

const static = struct {
    var fake: Fake = .{};
    var buffers: [queue.out_max]queue.Buffers = undefined;
    var q: Q = undefined;
};

fn fresh(room: u32) *Q {
    static.fake = .{ .room = room };
    static.q.init(&static.fake, &static.buffers);
    // These tests are about the queue itself: no route here waits on a rate limit.
    for (std.enums.values(route.Route)) |r| static.q.limits.assumeNoBucket(r);
    return &static.q;
}

fn live(tag: u64) queue.Request {
    return .{ .tag = tag, .lane = .live, .params = .{ .route = .skills, .subject = 90000000 + @as(u32, @intCast(tag)), .token = "tok.en" } };
}

fn background(tag: u64) queue.Request {
    return .{ .tag = tag, .lane = .background, .params = .{ .route = .affiliation, .ids = &.{ 1, 2 } } };
}

const ok_reply = "HTTP/1.1 200 OK\r\nX-Pages: 1\r\nContent-Length: 4\r\n\r\n[42]";
const s = std.time.ns_per_s;

fn expectError(q: *Q, tag: u64, err: queue.AnswerError) !void {
    const got = q.nextAnswer().?;
    try testing.expectEqual(tag, got.tag);
    try testing.expectError(err, got.result);
    q.checkInvariants();
}

test "queue: live goes first, but a background request goes after three live in a row" {
    const q = fresh(7);
    for (1..6) |tag| _ = try q.enqueue(live(tag), 0);
    _ = try q.enqueue(background(100), 0);
    _ = try q.enqueue(background(101), 0);
    q.tick(1);
    q.checkInvariants();
    try testing.expectEqual(@as(u32, 7), static.fake.len);
    const order = [_]u64{ 1, 2, 3, 100, 4, 5, 101 };
    for (order, 0..) |tag, at| {
        const entry = &q.entries[static.fake.tags[at] & 0xffff];
        try testing.expectEqual(tag, entry.tag);
    }
    try testing.expect(std.mem.startsWith(u8, static.fake.requests[0].bytes, "GET /characters/90000001/skills/ "));
    try testing.expect(std.mem.find(u8, static.fake.requests[0].bytes, "Bearer tok.en\r\n") != null);
    try testing.expect(std.mem.startsWith(u8, static.fake.requests[3].bytes, "POST /characters/affiliation/ "));
}

test "queue: with no background waiting, live keeps going" {
    const q = fresh(5);
    for (1..6) |tag| _ = try q.enqueue(live(tag), 0);
    q.tick(1);
    try testing.expectEqual(@as(u32, 5), static.fake.len);
    _ = try q.enqueue(background(100), 2);
    _ = try q.enqueue(live(6), 2);
    static.fake.room = 1;
    q.tick(2);
    // The streak is full, so the background request goes before the newer live one.
    try testing.expectEqual(@as(u64, 100), q.entries[static.fake.tags[5] & 0xffff].tag);
    q.checkInvariants();
}

test "queue: at most out_max requests are out, however much room the pool has" {
    const q = fresh(pending_max);
    for (0..30) |tag| _ = try q.enqueue(background(tag), 0);
    q.tick(1);
    try testing.expectEqual(queue.out_max, static.fake.len);
    try testing.expectEqual(queue.out_max, q.out);
    q.checkInvariants();
    // One answered and released frees one buffer, and one more goes.
    const length = static.fake.reply(0, ok_reply);
    q.onDone(static.fake.tags[0], length, q.last_now);
    const got = q.nextAnswer().?;
    const response = try got.result;
    try testing.expectEqualStrings("[42]", response.body);
    q.tick(2);
    try testing.expectEqual(queue.out_max, static.fake.len);
    q.release(got.ticket);
    q.tick(3);
    try testing.expectEqual(queue.out_max + 1, static.fake.len);
    q.checkInvariants();
}

test "queue: a full queue answers at once, after the parameters are checked" {
    const q = fresh(0);
    for (0..queue.open_max) |tag| _ = try q.enqueue(background(tag), 0);
    try testing.expectError(error.QueueFull, q.enqueue(live(1), 0));
    try testing.expectError(error.TokenMissing, q.enqueue(.{ .tag = 1, .lane = .live, .params = .{ .route = .ship, .subject = 1 } }, 0));
    try testing.expectEqual(@as(u64, 1), q.counts.refused_full);
    q.checkInvariants();
    q.cancel(.{ .index = 0, .generation = 0 });
    _ = try q.enqueue(live(1), 0);
    q.checkInvariants();
}

test "queue: a waiting request past its deadline is answered and its token wiped" {
    const q = fresh(0);
    const ticket = try q.enqueue(live(9), 0);
    q.tick(queue.live_deadline_ns - 1);
    try testing.expect(q.nextAnswer() == null);
    q.tick(queue.live_deadline_ns);
    try testing.expect(std.mem.allEqual(u8, &q.tokens[ticket.index], 0));
    try expectError(q, 9, error.DeadlinePassed);
    try testing.expectEqual(@as(u32, 0), q.open);
    try testing.expect(q.nextAnswer() == null);
    _ = try q.enqueue(background(10), queue.live_deadline_ns);
    q.tick(queue.live_deadline_ns + queue.background_deadline_ns - 1);
    try testing.expect(q.nextAnswer() == null);
    q.tick(queue.live_deadline_ns + queue.background_deadline_ns);
    try expectError(q, 10, error.DeadlinePassed);
}

test "queue: a reply after the deadline is dropped and its buffer freed" {
    const q = fresh(1);
    _ = try q.enqueue(live(3), 0);
    q.tick(1);
    try testing.expectEqual(@as(u32, 1), q.out);
    q.tick(10 * s);
    try expectError(q, 3, error.DeadlinePassed);
    // Still out: the buffer stays until the pool hands it back.
    try testing.expectEqual(@as(u32, 1), q.out);
    q.onDone(static.fake.tags[0], static.fake.reply(0, ok_reply), q.last_now);
    try testing.expectEqual(@as(u32, 0), q.out);
    try testing.expectEqual(@as(u64, 1), q.counts.dropped);
    try testing.expect(q.nextAnswer() == null);
    q.checkInvariants();
}

test "queue: a reply that comes before its answer is taken still waits for the caller" {
    const q = fresh(1);
    _ = try q.enqueue(live(3), 0);
    q.tick(1);
    q.tick(10 * s);
    q.onDone(static.fake.tags[0], static.fake.reply(0, ok_reply), q.last_now);
    // Dropped, though the caller hasn't taken its deadline answer yet.
    try testing.expectEqual(@as(u32, 1), q.out);
    try expectError(q, 3, error.DeadlinePassed);
    try testing.expectEqual(@as(u32, 0), q.out);
    try testing.expectEqual(@as(u32, queue.entries_max), q.free_len);
}

test "queue: a caller that gave up gets no answer, wherever its request was" {
    const q = fresh(1);
    const waiting_out = try q.enqueue(live(1), 0);
    const waiting = try q.enqueue(live(2), 0);
    q.tick(1);
    q.cancel(waiting);
    q.cancel(waiting_out);
    q.checkInvariants();
    try testing.expectEqual(@as(u32, 0), q.open);
    q.onDone(static.fake.tags[0], static.fake.reply(0, ok_reply), q.last_now);
    try testing.expect(q.nextAnswer() == null);
    try testing.expectEqual(@as(u64, 1), q.counts.dropped);
    // Answered but not taken: cancelling drops the answer and frees the buffer.
    static.fake.room = 1;
    const answered = try q.enqueue(live(4), 2);
    q.tick(3);
    q.onDone(static.fake.tags[1], static.fake.reply(1, ok_reply), q.last_now);
    q.cancel(answered);
    q.cancel(answered);
    try testing.expect(q.nextAnswer() == null);
    try testing.expectEqual(@as(u32, 0), q.out);
    try testing.expectEqual(@as(u32, queue.entries_max), q.free_len);
    q.checkInvariants();
}

test "queue: a response carries its status, body and headers, and the request is wiped" {
    const q = fresh(1);
    _ = try q.enqueue(live(5), 0);
    q.tick(1);
    const request = static.fake.requests[0];
    q.onDone(static.fake.tags[0], static.fake.reply(0, "HTTP/1.1 304 Not Modified\r\nETag: \"e\"\r\nX-Ratelimit-Group: g\r\nContent-Length: 0\r\n\r\n"), q.last_now);
    try testing.expect(std.mem.allEqual(u8, request.bytes, 0));
    const got = q.nextAnswer().?;
    try testing.expectEqual(@as(u64, 5), got.tag);
    const response = try got.result;
    try testing.expectEqual(@as(u16, 304), response.status);
    try testing.expectEqualStrings("\"e\"", response.headers.etag.?);
    try testing.expectEqualStrings("g", response.headers.ratelimit_group.?);
    q.release(got.ticket);
    try testing.expectEqual(@as(u32, 0), q.out);
    q.checkInvariants();
}

test "queue: pool and reply errors reach the caller by name" {
    const q = fresh(2);
    _ = try q.enqueue(live(1), 0);
    _ = try q.enqueue(live(2), 0);
    q.tick(1);
    // Too near the deadline for a retry, so the pool's error goes to the caller.
    q.onDone(static.fake.tags[0], error.Timeout, 9 * s + s / 2);
    q.onDone(static.fake.tags[1], static.fake.reply(1, "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nab"), q.last_now);
    try expectError(q, 1, error.Timeout);
    try expectError(q, 2, error.BodyMalformed);
    try testing.expectEqual(@as(u32, 0), q.out);
}

test "queue: a full pool leaves the request first in its lane" {
    const q = fresh(0);
    _ = try q.enqueue(live(1), 0);
    _ = try q.enqueue(live(2), 0);
    q.tick(1);
    try testing.expectEqual(@as(u32, 1), static.fake.refused);
    try testing.expectEqual(@as(u32, 0), q.out);
    static.fake.room = 1;
    q.tick(2);
    try testing.expectEqual(@as(u64, 1), q.entries[static.fake.tags[0] & 0xffff].tag);
    q.checkInvariants();
}

test "queue: a stray or stale tag changes nothing" {
    const q = fresh(1);
    _ = try q.enqueue(live(1), 0);
    q.tick(1);
    const tag = static.fake.tags[0];
    q.onDone(tag & ~queue.tag_marker, error.Timeout, q.last_now);
    q.onDone(tag + (1 << 16), error.Timeout, q.last_now);
    q.onDone(queue.tag_marker | 0xffff, error.Timeout, q.last_now);
    try testing.expectEqual(@as(u64, 3), q.counts.stray);
    try testing.expect(q.nextAnswer() == null);
    q.onDone(tag, error.Timeout, 9 * s + s / 2);
    try expectError(q, 1, error.Timeout);
    q.onDone(tag, error.Timeout, q.last_now);
    try testing.expectEqual(@as(u64, 4), q.counts.stray);
    // A ticket from before the entry was reused names nothing.
    const ticket = try q.enqueue(live(2), 10 * s);
    try testing.expectEqual(@as(queue.Generation, 1), ticket.generation);
    q.cancel(.{ .index = ticket.index, .generation = 0 });
    try testing.expectEqual(@as(u32, 1), q.open);
    q.checkInvariants();
}

test "queue: the token copy is kept for a retry while the request lasts, and wiped when it ends" {
    const q = fresh(1);
    const sent = try q.enqueue(live(1), 0);
    const cancelled = try q.enqueue(live(2), 0);
    try testing.expect(!std.mem.allEqual(u8, &q.tokens[cancelled.index], 0));
    q.tick(1);
    try testing.expect(!std.mem.allEqual(u8, &q.tokens[sent.index], 0));
    q.onDone(static.fake.tags[0], error.Timeout, 9 * s + s / 2);
    try expectError(q, 1, error.Timeout);
    try testing.expect(std.mem.allEqual(u8, &q.tokens[sent.index], 0));
    try testing.expect(!std.mem.allEqual(u8, &q.tokens[cancelled.index], 0));
    q.cancel(cancelled);
    try testing.expect(std.mem.allEqual(u8, &q.tokens[cancelled.index], 0));
    try testing.expect(q.entries[cancelled.index].generation == cancelled.generation + 1);
}

test "queue: the background lane is first come, first served" {
    const q = fresh(3);
    _ = try q.enqueue(background(7), 0);
    _ = try q.enqueue(background(8), 1);
    _ = try q.enqueue(background(9), 2);
    q.tick(3);
    for ([_]u64{ 7, 8, 9 }, 0..) |tag, at| {
        try testing.expectEqual(tag, q.entries[static.fake.tags[at] & 0xffff].tag);
    }
}

test "queue: a reply length past the buffer is named, not sliced" {
    const q = fresh(1);
    _ = try q.enqueue(live(1), 0);
    q.tick(1);
    q.onDone(static.fake.tags[0], queue.response_size_max + 1, q.last_now);
    try expectError(q, 1, error.ResponseTooLarge);
    try testing.expectEqual(@as(u32, 0), q.out);
}

test "queue: enqueue moves the clock, so a lane's head always expires first" {
    const q = fresh(0);
    _ = try q.enqueue(live(1), 5 * s);
    try testing.expectEqual(5 * s, q.last_now);
    _ = try q.enqueue(live(2), 6 * s);
    q.tick(15 * s);
    try expectError(q, 1, error.DeadlinePassed);
    try testing.expect(q.nextAnswer() == null);
    q.tick(16 * s);
    try expectError(q, 2, error.DeadlinePassed);
}

fn freshLimited(room: u32) *Q {
    static.fake = .{ .room = room };
    static.q.init(&static.fake, &static.buffers);
    return &static.q;
}

fn backgroundCharacter(tag: u64) queue.Request {
    return .{ .tag = tag, .lane = .background, .params = .{ .route = .wallet, .subject = 7, .token = "tok.en" } };
}

const unavailable = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n";

test "queue: a 5xx goes again after 1, 4 and 16 seconds in the background, its token written each time" {
    const q = fresh(8);
    _ = try q.enqueue(backgroundCharacter(1), 0);
    q.tick(1);
    const delays = [_]u64{ 1 * s, 4 * s, 16 * s };
    var at: u64 = 1;
    for (delays, 0..) |delay, sent| {
        try testing.expect(std.mem.find(u8, static.fake.requests[sent].bytes, "Bearer tok.en") != null);
        q.onDone(static.fake.tags[sent], static.fake.reply(@intCast(sent), unavailable), at);
        try testing.expect(q.nextAnswer() == null);
        try testing.expectEqual(@as(u32, 0), q.out);
        q.tick(at + delay - 1);
        try testing.expectEqual(@as(u32, @intCast(sent + 1)), static.fake.len);
        at += delay;
        q.tick(at);
        try testing.expectEqual(@as(u32, @intCast(sent + 2)), static.fake.len);
        q.checkInvariants();
    }
    q.onDone(static.fake.tags[3], static.fake.reply(3, unavailable), at);
    const got = q.nextAnswer().?;
    try testing.expectEqual(@as(u16, 503), (try got.result).status);
    try testing.expectEqual(@as(u64, 3), q.counts.retried);
    q.release(got.ticket);
    q.checkInvariants();
}

test "queue: a live request is tried again once, after a second" {
    const q = fresh(4);
    _ = try q.enqueue(live(1), 0);
    q.tick(1);
    q.onDone(static.fake.tags[0], error.Timeout, 1);
    q.tick(1 + s);
    try testing.expectEqual(@as(u32, 2), static.fake.len);
    q.onDone(static.fake.tags[1], error.Timeout, 1 + s);
    try expectError(q, 1, error.Timeout);
    try testing.expectEqual(@as(u64, 1), q.counts.retried);
}

test "queue: a retry keeps its place by deadline, ahead of later requests" {
    const q = fresh(1);
    _ = try q.enqueue(backgroundCharacter(1), 0);
    q.tick(0);
    _ = try q.enqueue(backgroundCharacter(2), 1);
    q.onDone(static.fake.tags[0], static.fake.reply(0, unavailable), 1);
    static.fake.room = 1;
    q.tick(1 + s);
    // The pool took one: the retry, though the second request was waiting first.
    try testing.expectEqual(@as(u32, 2), static.fake.len);
    try testing.expectEqual(@as(u64, 1), q.entries[static.fake.tags[1] & 0xffff].tag);
    try testing.expectEqual(@as(u32, 2), q.lanes[@backingInt(queue.Lane.background)].len + q.out);
    q.checkInvariants();
}

test "queue: an unknown route sends one request until its answer names the group, which a dropped answer still teaches" {
    const q = freshLimited(8);
    const first = try q.enqueue(backgroundCharacter(1), 0);
    _ = try q.enqueue(backgroundCharacter(2), 0);
    _ = try q.enqueue(live(3), 0);
    q.tick(1);
    // The first wallet request and the skills one go; the second wallet one waits behind the probe.
    try testing.expectEqual(@as(u32, 2), static.fake.len);
    try testing.expectEqual(@as(u64, 3), q.entries[static.fake.tags[0] & 0xffff].tag);
    q.cancel(first);
    q.onDone(static.fake.tags[1], static.fake.reply(1, "HTTP/1.1 200 OK\r\nX-Ratelimit-Group: wallet\r\nX-Ratelimit-Limit: 150/15m\r\nX-Ratelimit-Remaining: 148\r\nContent-Length: 0\r\n\r\n"), 2);
    try testing.expectEqual(@as(u64, 1), q.counts.dropped);
    q.tick(3);
    try testing.expectEqual(@as(u32, 3), static.fake.len);
    try testing.expectEqual(@as(u64, 2), q.entries[static.fake.tags[2] & 0xffff].tag);
    q.checkInvariants();
}

test "queue: a 429 closes the bucket, and the request goes again once Retry-After passes" {
    const q = freshLimited(8);
    _ = try q.enqueue(backgroundCharacter(1), 0);
    q.tick(1);
    q.onDone(static.fake.tags[0], static.fake.reply(0, "HTTP/1.1 429 Too Many Requests\r\nX-Ratelimit-Group: wallet\r\nRetry-After: 5\r\nContent-Length: 0\r\n\r\n"), 2);
    try testing.expect(q.nextAnswer() == null);
    q.tick(5 * s + 1);
    try testing.expectEqual(@as(u32, 1), static.fake.len);
    q.tick(5 * s + 2);
    try testing.expectEqual(@as(u32, 2), static.fake.len);
    // A 429 is not one of the counted retries.
    try testing.expectEqual(@as(u8, 0), q.entries[static.fake.tags[1] & 0xffff].retries);
    q.checkInvariants();
}

fn stored(tag: u64, expires: i64, wall: i64) queue.Request {
    var request = live(tag);
    request.params.etag = "\"v1\"";
    request.stored = .{ .expires = expires, .wall = wall };
    return request;
}

test "queue: a stored copy not yet expired is refused at once, after the parameters and before a full queue" {
    const q = fresh(0);
    try testing.expectError(error.TooEarly, q.enqueue(stored(1, 1_000, 999), 0));
    try testing.expectEqual(@as(u32, 0), q.open);
    // Expires itself has passed: the request goes.
    _ = try q.enqueue(stored(2, 1_000, 1_000), 0);
    var bad = stored(3, 1_000, 0);
    bad.params.etag = "";
    try testing.expectError(error.EtagInvalid, q.enqueue(bad, 0));
    for (1..queue.open_max) |tag| _ = try q.enqueue(background(tag), 0);
    try testing.expectError(error.TooEarly, q.enqueue(stored(4, 1_000, 0), 0));
    try testing.expectError(error.QueueFull, q.enqueue(stored(5, 1_000, 1_001), 0));
    try testing.expectEqual(@as(u64, 2), q.counts.refused_early);
    // A stored Expires more than a day ahead, or a far-off clock, is not believed.
    try testing.expectError(error.QueueFull, q.enqueue(stored(6, 86_400 + 1, 0), 0));
    try testing.expectError(error.TooEarly, q.enqueue(stored(7, 86_400, 0), 0));
    try testing.expectError(error.QueueFull, q.enqueue(stored(8, std.math.maxInt(i64), std.math.minInt(i64)), 0));
    try testing.expectEqual(@as(u64, 3), q.counts.refused_full);
    q.checkInvariants();
}

test "queue: the stored ETag is written as If-None-Match, and a reused entry sends none" {
    const q = fresh(2);
    const first = try q.enqueue(stored(1, 0, 5), 0);
    q.tick(1);
    try testing.expect(std.mem.find(u8, static.fake.requests[0].bytes, "If-None-Match: \"v1\"\r\n") != null);
    const not_modified = "HTTP/1.1 304 Not Modified\r\nETag: \"v1\"\r\nContent-Length: 0\r\n\r\n";
    q.onDone(static.fake.tags[0], static.fake.reply(0, not_modified), 2);
    const got = q.nextAnswer().?;
    const response = try got.result;
    try testing.expectEqual(@as(u16, 304), response.status);
    try testing.expectEqualStrings("\"v1\"", response.headers.etag.?);
    q.release(first);
    const second = try q.enqueue(live(2), 3);
    try testing.expectEqual(first.index, second.index);
    q.tick(4);
    try testing.expect(std.mem.find(u8, static.fake.requests[1].bytes, "If-None-Match") == null);
    q.checkInvariants();
}
