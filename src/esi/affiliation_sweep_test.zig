//! Unit tests for the affiliation sweep (src/esi/affiliation_sweep.zig), through the real
//! ESI queue over a fake outgoing pool, with a fake store.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const tls = @import("../net/tls.zig");
const queue = @import("queue.zig");
const affiliation = @import("affiliation.zig");
const sweep_type = @import("affiliation_sweep.zig");

const ids_max = sweep_type.ids_max;
const interval_ns = sweep_type.interval_ns;
const failure_wait_ns = sweep_type.failure_wait_ns;

/// Takes every submission; the test answers the newest.
const Pool = struct {
    tags: [64]u64 = undefined,
    requests: [64]tls.Request = undefined,
    len: u32 = 0,

    pub fn submit(pool: *Pool, tag: u64, request: tls.Request) error{PoolFull}!void {
        assert(request.bytes.len > 0);
        if (pool.len == pool.tags.len) return error.PoolFull;
        pool.tags[pool.len] = tag;
        pool.requests[pool.len] = request;
        pool.len += 1;
    }
};

const Kind = enum { read, store, postpone };

/// Records the job it took; `busy` refuses jobs.
const Store = struct {
    busy: bool = false,
    jobs: u32 = 0,
    kind: ?Kind = null,
    read: ?*[ids_max]u32 = null,
    stored: [ids_max]affiliation.Affiliation = undefined,
    stored_len: u32 = 0,
    expires: ?i64 = null,
    postponed: [ids_max]u32 = undefined,
    postponed_len: u32 = 0,

    pub fn submit(store: *Store, job: sweep_type.Job, now: u64) error{Busy}!void {
        assert(now > 0);
        assert(store.kind == null);
        if (store.busy) return error.Busy;
        store.jobs += 1;
        switch (job) {
            .read => |batch| {
                store.kind = .read;
                store.read = batch;
            },
            .store => |stored| {
                store.kind = .store;
                @memcpy(store.stored[0..stored.affiliations.len], stored.affiliations);
                store.stored_len = @intCast(stored.affiliations.len);
                store.expires = stored.expires;
            },
            .postpone => |ids| {
                store.kind = .postpone;
                @memcpy(store.postponed[0..ids.len], ids);
                store.postponed_len = @intCast(ids.len);
            },
        }
    }

    fn take(store: *Store, kind: Kind) !void {
        try testing.expectEqual(@as(?Kind, kind), store.kind);
        store.kind = null;
    }
};

const Q = queue.Queue(Pool);
const S = sweep_type.Sweep(Store, Q);

const static = struct {
    var pool: Pool = .{};
    var buffers: [queue.out_max]queue.Buffers = undefined;
    var q: Q = undefined;
    var store: Store = .{};
    var sweep: S = undefined;
};

fn fresh() *S {
    static.pool = .{};
    static.store = .{};
    static.q.init(&static.pool, &static.buffers);
    static.q.limits.assumeNoBucket(.affiliation);
    static.sweep.init(&static.store, &static.q, 1);
    return &static.sweep;
}

/// Runs the read the sweep asked for, as the store answering `due`.
fn read(sweep: *S, due: []const u32, now: u64) !void {
    try static.store.take(.read);
    @memcpy(static.store.read.?[0..due.len], due);
    sweep.onStored(@intCast(due.len), now);
}

/// Sends what the queue holds, and returns the IDs of the newest request's body.
fn sent(now: u64, out: []u32) !u32 {
    static.q.tick(now);
    const bytes = static.pool.requests[static.pool.len - 1].bytes;
    try testing.expect(std.mem.startsWith(u8, bytes, "POST /characters/affiliation HTTP/1.1\r\n"));
    const body = bytes[std.mem.find(u8, bytes, "\r\n\r\n").? + 4 ..];
    var count: u32 = 0;
    var parts = std.mem.splitScalar(u8, body[1 .. body.len - 1], ',');
    while (parts.next()) |part| : (count += 1) out[count] = try std.fmt.parseInt(u32, part, 10);
    return count;
}

/// Answers the newest request with `text` and hands the answer to the sweep.
fn answer(sweep: *S, text: []const u8, now: u64) void {
    const at = static.pool.len - 1;
    @memcpy(static.pool.requests[at].response[0..text.len], text);
    static.q.onDone(static.pool.tags[at], @intCast(text.len), now);
    const taken = static.q.nextAnswer().?;
    sweep.onAnswer(taken, now);
    static.q.checkInvariants();
}

fn reply(comptime status: []const u8, comptime headers: []const u8, comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 {s}\r\n{s}Content-Length: {d}\r\n\r\n{s}", .{ status, headers, body.len, body });
}

const refused = reply("400 Bad Request", "", "{\"error\":\"Invalid character ID\"}");

test "affiliation sweep: nothing due rests until the interval" {
    const sweep = fresh();
    sweep.tick(1);
    try read(sweep, &.{}, 2);
    try testing.expectEqual(sweep_type.Phase.idle, sweep.phase);
    try testing.expectEqual(@as(u64, 2 + interval_ns), sweep.next_at);
    sweep.tick(1 + interval_ns);
    try testing.expectEqual(@as(?Kind, null), static.store.kind);
    try testing.expectEqual(@as(u32, 0), static.pool.len);
    sweep.tick(2 + interval_ns);
    try testing.expectEqual(@as(?Kind, .read), static.store.kind);
}

test "affiliation sweep: one request for the batch, stored, and a missing one postponed" {
    const sweep = fresh();
    sweep.tick(1);
    try read(sweep, &.{ 30, 10, 20 }, 2);
    var ids: [8]u32 = undefined;
    try testing.expectEqualSlices(u32, &.{ 10, 20, 30 }, ids[0..try sent(3, &ids)]);
    const body = "[{\"character_id\":30,\"corporation_id\":7,\"alliance_id\":8},{\"character_id\":10,\"corporation_id\":7}]";
    answer(sweep, reply("200 OK", "Expires: Sun, 06 Nov 1994 08:49:37 GMT\r\n", body), 4);
    try static.store.take(.store);
    try testing.expectEqual(@as(u32, 2), static.store.stored_len);
    try testing.expectEqual(affiliation.Affiliation{ .character_id = 30, .corporation_id = 7, .alliance_id = 8 }, static.store.stored[0]);
    try testing.expectEqual(@as(?i64, 784_111_777), static.store.expires);
    sweep.onStored(0, 5);
    try static.store.take(.postpone);
    try testing.expectEqualSlices(u32, &.{20}, static.store.postponed[0..static.store.postponed_len]);
    sweep.onStored(0, 6);
    try testing.expectEqual(sweep_type.Phase.idle, sweep.phase);
    try testing.expectEqual(@as(u64, 6 + interval_ns), sweep.next_at);
    try testing.expectEqual(@as(u64, 2), sweep.counts.stored);
    try testing.expectEqual(@as(u64, 1), sweep.counts.postponed);
}

test "affiliation sweep: a refused batch is asked in halves until the bad ID is alone" {
    const sweep = fresh();
    sweep.tick(1);
    try read(sweep, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, 2);
    var ids: [8]u32 = undefined;
    var now: u64 = 3;
    try testing.expectEqual(@as(u32, 8), try sent(now, &ids));
    answer(sweep, refused, now);
    // The first half is good: stored with no Expires, nothing missing.
    try testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, ids[0..try sent(now, &ids)]);
    const good = "[{\"character_id\":1,\"corporation_id\":9},{\"character_id\":2,\"corporation_id\":9}," ++
        "{\"character_id\":3,\"corporation_id\":9},{\"character_id\":4,\"corporation_id\":9}]";
    answer(sweep, reply("200 OK", "", good), now);
    try static.store.take(.store);
    try testing.expectEqual(@as(?i64, null), static.store.expires);
    sweep.onStored(0, now);
    // 6 is bad: 5..8 is refused, 5..6 refused, 5 good, 6 alone and refused, 7..8 good.
    try testing.expectEqualSlices(u32, &.{ 5, 6, 7, 8 }, ids[0..try sent(now, &ids)]);
    answer(sweep, refused, now);
    try testing.expectEqualSlices(u32, &.{ 5, 6 }, ids[0..try sent(now, &ids)]);
    answer(sweep, refused, now);
    try testing.expectEqualSlices(u32, &.{5}, ids[0..try sent(now, &ids)]);
    answer(sweep, reply("200 OK", "", "[{\"character_id\":5,\"corporation_id\":9}]"), now);
    try static.store.take(.store);
    sweep.onStored(0, now);
    try testing.expectEqualSlices(u32, &.{6}, ids[0..try sent(now, &ids)]);
    answer(sweep, reply("404 Not Found", "", ""), now);
    try static.store.take(.postpone);
    try testing.expectEqualSlices(u32, &.{6}, static.store.postponed[0..static.store.postponed_len]);
    sweep.onStored(0, now);
    try testing.expectEqualSlices(u32, &.{ 7, 8 }, ids[0..try sent(now, &ids)]);
    now += 1;
    answer(sweep, reply("200 OK", "", "[{\"character_id\":8,\"corporation_id\":9},{\"character_id\":7,\"corporation_id\":9}]"), now);
    try static.store.take(.store);
    sweep.onStored(0, now);
    try testing.expectEqual(sweep_type.Phase.idle, sweep.phase);
    try testing.expectEqual(@as(u64, 7), sweep.counts.stored);
    try testing.expectEqual(@as(u64, 1), sweep.counts.postponed);
    try testing.expectEqual(@as(u64, 7), sweep.counts.requests);
    try testing.expectEqual(@as(u64, 3), sweep.counts.splits);
}

test "affiliation sweep: a batch stops after its last request, leaving the rest due" {
    const sweep = fresh();
    sweep.tick(1);
    var due: [ids_max]u32 = undefined;
    for (&due, 1..) |*id, n| id.* = @intCast(n);
    try read(sweep, &due, 2);
    var ids: [ids_max]u32 = undefined;
    var requests: u32 = 0;
    // ESI refuses everything: each single ID is postponed, each range split.
    while (sweep.phase != .idle) : (requests += 1) {
        try testing.expect(requests < sweep_type.requests_max);
        _ = try sent(3, &ids);
        answer(sweep, refused, 3);
        if (static.store.kind == .postpone) {
            try static.store.take(.postpone);
            sweep.onStored(0, 3);
        }
    }
    try testing.expectEqual(sweep_type.requests_max, requests);
    try testing.expectEqual(@as(u64, 1), sweep.counts.cut_short);
    try testing.expectEqual(@as(u64, 3 + interval_ns), sweep.next_at);
}

test "affiliation sweep: a bad answer, a lost one or a failed job changes nothing and waits" {
    const sweep = fresh();
    var ids: [8]u32 = undefined;
    sweep.tick(1);
    try read(sweep, &.{ 4, 5 }, 2);
    _ = try sent(3, &ids);
    // An ID that wasn't asked about refuses the whole answer.
    answer(sweep, reply("200 OK", "", "[{\"character_id\":4,\"corporation_id\":9},{\"character_id\":6,\"corporation_id\":9}]"), 4);
    try testing.expectEqual(@as(?Kind, null), static.store.kind);
    try testing.expectEqual(@as(u64, 4 + failure_wait_ns), sweep.next_at);
    // A reply that can't be read.
    sweep.tick(4 + failure_wait_ns);
    try read(sweep, &.{ 4, 5 }, 5 + failure_wait_ns);
    _ = try sent(6 + failure_wait_ns, &ids);
    answer(sweep, "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n[]", 7 + failure_wait_ns);
    try testing.expectEqual(@as(u64, 2), sweep.counts.failures);
    try testing.expectEqual(@as(u64, 7 + 2 * failure_wait_ns), sweep.next_at);
    // A status that is neither good nor a refusal.
    sweep.tick(7 + 2 * failure_wait_ns);
    try read(sweep, &.{4}, 8 + 2 * failure_wait_ns);
    _ = try sent(8 + 2 * failure_wait_ns, &ids);
    answer(sweep, reply("403 Forbidden", "", ""), 9 + 2 * failure_wait_ns);
    try testing.expectEqual(@as(u64, 3), sweep.counts.failures);
    // A store that fails.
    sweep.tick(9 + 3 * failure_wait_ns);
    sweep.onStored(error.StoreFailed, 10 + 3 * failure_wait_ns);
    try testing.expectEqual(@as(u64, 4), sweep.counts.failures);
    try testing.expectEqual(@as(u64, 0), sweep.counts.stored);
    try testing.expectEqual(sweep_type.Phase.idle, sweep.phase);
}

test "affiliation sweep: a busy store waits the interval, and a repeated ID fails the read" {
    const sweep = fresh();
    static.store.busy = true;
    sweep.tick(1);
    try testing.expectEqual(@as(u64, 1 + interval_ns), sweep.next_at);
    try testing.expectEqual(@as(u64, 0), sweep.counts.failures);
    static.store.busy = false;
    sweep.tick(1 + interval_ns);
    try read(sweep, &.{ 3, 9, 3 }, 2 + interval_ns);
    try testing.expectEqual(@as(u64, 1), sweep.counts.failures);
    try testing.expectEqual(@as(u32, 0), static.pool.len);
    sweep.tick(2 + interval_ns + failure_wait_ns);
    try read(sweep, &.{ 0, 9 }, 3 + interval_ns + failure_wait_ns);
    try testing.expectEqual(@as(u64, 2), sweep.counts.failures);
}
