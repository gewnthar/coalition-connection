//! The price read (roadmap core 83): keeps EVE's public prices and industry cost indexes.
//!
//! Job:
//!   Every `industry_interval_ns`, read what is stored (each kind's ETag and next fetch
//!   number), then ask ESI for prices and then for cost indexes, one public request at a
//!   time in the background lane, each with its stored ETag. A 304 leaves the kind as it
//!   is. A 200 is parsed whole (src/esi/industry.zig) and stored in batches of
//!   `industry_batch_rows_max` under the new fetch number; the last batch makes it the one
//!   pages read. An answer that can't be read, a status other than 200 or 304, no answer
//!   (ESI down, after the queue's retries) or a refused job leaves what is stored, and the
//!   next round comes after `industry_failure_wait_ns` instead. One kind failing never
//!   keeps the other from being read.
//!
//! Generic over the store (`submit(*Store, Job, now) error{Busy}!void`, its result handed
//! back through `onStored`) and the ESI queue (`enqueue`, `release`; answers under
//! `esi_tag` handed back through `onAnswer`), so the simulator drives the same code against
//! a model database and a scripted ESI.
//!
//! Limits (src/constants.zig):
//!   industry_interval_ns, industry_failure_wait_ns, industry_first_wait_ns,
//!   industry_prices_max, industry_systems_max, industry_batch_rows_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const queue = @import("queue.zig");
const route = @import("route.zig");
const industry = @import("industry.zig");
const industry_store = @import("industry_store.zig");

const Kind = industry.Kind;
const Row = industry.Row;
pub const Job = industry_store.Job;
pub const StoreError = industry_store.StoreError;
pub const interval_ns = constants.industry_interval_ns;
pub const failure_wait_ns = constants.industry_failure_wait_ns;
pub const first_wait_ns = constants.industry_first_wait_ns;
/// Time before trying again when the store can't take a job. Reason: the driver's line
/// empties in seconds.
pub const busy_wait_ns: u64 = 60 * std.time.ns_per_s;
const rows_max = @max(industry.prices_max, industry.systems_max);

/// The tag the read's ESI requests carry, by which the loop hands their answers back.
pub const esi_tag: u64 = 0x1d57;

comptime {
    assert((esi_tag & queue.tag_marker) == 0);
    assert(esi_tag != @import("names_sweep.zig").esi_tag);
    assert(esi_tag != @import("affiliation_sweep.zig").esi_tag);
    assert(!@import("character_reads.zig").isEsiTag(esi_tag));
    assert(busy_wait_ns < failure_wait_ns and failure_wait_ns < interval_ns);
}

pub const Phase = enum { idle, reading, asking, storing };

pub const Counts = struct {
    rounds: u64 = 0,
    stored: u64 = 0,
    unchanged: u64 = 0,
    failures: u64 = 0,
    batches: u64 = 0,
};

pub fn Sweep(comptime Store: type, comptime Esi: type) type {
    return struct {
        const Self = @This();

        store: *Store,
        esi: *Esi,
        phase: Phase,
        kind: Kind,
        next_at: u64,
        /// A kind of this round failed: the next round waits `failure_wait_ns`.
        failed: bool,
        stored: [industry.kind_count]industry_store.Stored,
        ticket: ?queue.Ticket,
        /// The answer being stored, sorted, and how much of it is stored.
        rows: [rows_max]Row,
        rows_len: u32,
        rows_at: u32,
        batch_len: u32,
        etag: [route.etag_size_max]u8,
        etag_len: u32,
        counts: Counts,

        /// Sets up the read in place, its first round `first_wait_ns` on. Startup only.
        pub fn init(self: *Self, store: *Store, esi: *Esi, now: u64) void {
            assert(now <= std.math.maxInt(u64) - interval_ns);
            self.store = store;
            self.esi = esi;
            self.phase = .idle;
            self.kind = .prices;
            self.next_at = now + first_wait_ns;
            self.failed = false;
            self.stored = @splat(.{});
            self.ticket = null;
            self.rows_len = 0;
            self.rows_at = 0;
            self.batch_len = 0;
            self.etag_len = 0;
            self.counts = .{};
            assert(@intFromPtr(self.store) == @intFromPtr(store));
            assert(self.next_at > now or first_wait_ns == 0);
        }

        /// Starts a round once its time has come.
        pub fn tick(self: *Self, now: u64) void {
            assert((self.phase == .asking) == (self.ticket != null));
            assert(self.rows_at <= self.rows_len);
            if (self.phase != .idle or now < self.next_at) return;
            // Nothing of the last round's state carries over.
            self.stored = @splat(.{});
            self.store.submit(.{ .state = &self.stored }, now) catch |err| {
                assert(err == error.Busy);
                self.next_at = now + busy_wait_ns;
                return;
            };
            self.phase = .reading;
            self.failed = false;
            self.counts.rounds += 1;
        }

        /// The store's result for the job it took last.
        pub fn onStored(self: *Self, result: StoreError!u32, now: u64) void {
            assert(self.phase == .reading or self.phase == .storing);
            assert(self.ticket == null);
            if (self.phase == .reading) {
                _ = result catch {
                    self.counts.failures += 1;
                    return self.rest(now, failure_wait_ns);
                };
                self.kind = .prices;
                if (!self.ask(now)) self.nextKind(now);
                return;
            }
            _ = result catch return self.kindFailed(now);
            self.counts.batches += 1;
            self.rows_at += self.batch_len;
            if (self.rows_at < self.rows_len) return self.storeNext(now);
            self.counts.stored += 1;
            self.nextKind(now);
        }

        /// Asks ESI for the kind's answer; false, counted as the kind failing, when the
        /// queue refuses it.
        fn ask(self: *Self, now: u64) bool {
            assert(self.ticket == null);
            assert(self.phase != .idle);
            const stored = &self.stored[@backingInt(self.kind)];
            const params: route.Params = .{ .route = self.kind.route_of(), .etag = stored.etagSlice() };
            const request: queue.Request = .{ .tag = esi_tag, .lane = .background, .params = params };
            self.ticket = self.esi.enqueue(request, now) catch {
                self.failed = true;
                self.counts.failures += 1;
                return false;
            };
            self.phase = .asking;
            return true;
        }

        /// ESI's answer for the request out.
        pub fn onAnswer(self: *Self, answer: queue.Answer, now: u64) void {
            assert(answer.tag == esi_tag);
            assert(self.phase == .asking);
            const ticket = self.ticket.?;
            assert(ticket.index == answer.ticket.index and ticket.generation == answer.ticket.generation);
            self.ticket = null;
            // The body is read before the ticket goes back, and the next request after. An
            // answer that holds no response is the queue's to end: only one with a
            // response is released.
            const outcome = self.take(answer);
            if (answer.result) |_| self.esi.release(ticket) else |_| {}
            switch (outcome) {
                .good => self.storeNext(now),
                .unchanged => {
                    self.counts.unchanged += 1;
                    self.nextKind(now);
                },
                .failed => self.kindFailed(now),
            }
        }

        /// Reads the answer into `rows` and `etag`.
        fn take(self: *Self, answer: queue.Answer) enum { good, unchanged, failed } {
            assert(self.phase == .asking);
            assert(self.ticket == null);
            const response = answer.result catch |err| {
                std.log.warn("price read: no answer for {s}: {t}", .{ self.kind.name(), err });
                return .failed;
            };
            if (response.status == 304) return .unchanged;
            if (response.status != 200) {
                std.log.warn("price read: {s} answered status {d}", .{ self.kind.name(), response.status });
                return .failed;
            }
            const count = industry.parse(self.kind, response.body, &self.rows) catch |err| {
                std.log.warn("price read: {s}'s answer refused: {t}", .{ self.kind.name(), err });
                return .failed;
            };
            self.rows_len = count;
            self.rows_at = 0;
            // The ETag goes back in a header: one that isn't fit is not kept.
            self.etag_len = 0;
            if (response.headers.etag) |text| {
                if (route.etagValid(text)) {
                    @memcpy(self.etag[0..text.len], text);
                    self.etag_len = @intCast(text.len);
                }
            }
            return .good;
        }

        fn storeNext(self: *Self, now: u64) void {
            assert(self.rows_at < self.rows_len);
            assert(self.rows_len <= self.kind.rows_max());
            const left = self.rows_len - self.rows_at;
            self.batch_len = @min(left, industry.batch_rows_max);
            const batch: industry_store.Batch = .{
                .kind = self.kind,
                .rows = self.rows[self.rows_at..][0..self.batch_len],
                .fetch = self.stored[@backingInt(self.kind)].next_fetch,
                .etag = if (self.etag_len == 0) null else self.etag[0..self.etag_len],
                .total = self.rows_len,
                .last = self.batch_len == left,
            };
            self.store.submit(.{ .batch = batch }, now) catch return self.kindFailed(now);
            self.phase = .storing;
        }

        /// Leaves the kind as stored; a batch already stored waits, unread, for the next
        /// whole answer to delete it.
        fn kindFailed(self: *Self, now: u64) void {
            assert(self.ticket == null);
            assert(self.phase != .idle);
            self.failed = true;
            self.counts.failures += 1;
            self.nextKind(now);
        }

        fn nextKind(self: *Self, now: u64) void {
            assert(self.ticket == null);
            assert(self.phase != .idle);
            self.rows_len = 0;
            self.rows_at = 0;
            // The kinds after this one, in order, until one is asked.
            var kinds: u32 = 0;
            while (kinds < industry.kind_count) : (kinds += 1) {
                if (self.kind == .systems) break;
                self.kind = .systems;
                if (self.ask(now)) return;
            }
            self.rest(now, if (self.failed) failure_wait_ns else interval_ns);
        }

        fn rest(self: *Self, now: u64, wait_ns: u64) void {
            assert(self.ticket == null);
            assert(wait_ns == interval_ns or wait_ns == failure_wait_ns);
            self.phase = .idle;
            self.kind = .prices;
            self.rows_len = 0;
            self.rows_at = 0;
            self.next_at = now + wait_ns;
        }
    };
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const answer_mod = @import("answer.zig");

const FakeStore = struct {
    busy: bool = false,
    last: ?Job = null,
    jobs: u32 = 0,

    pub fn submit(self: *FakeStore, job: Job, now: u64) error{Busy}!void {
        assert(now > 0);
        assert(job != .batch or job.batch.rows.len >= 1);
        if (self.busy) return error.Busy;
        self.last = job;
        self.jobs += 1;
    }
};

/// Makes the real queue's checks: a release is only for an answer that held a response.
const FakeEsi = struct {
    full: bool = false,
    last: ?queue.Request = null,
    out: u32 = 0,
    generation: u32 = 0,
    /// The answer out held a response.
    responded: bool = false,

    pub fn enqueue(self: *FakeEsi, request: queue.Request, now: u64) queue.EnqueueError!queue.Ticket {
        assert(now > 0);
        try route.check(request.params);
        if (self.full) return error.QueueFull;
        assert(self.out == 0);
        self.last = request;
        self.out += 1;
        self.generation += 1;
        return .{ .index = 3, .generation = @intCast(self.generation) };
    }

    pub fn release(self: *FakeEsi, ticket: queue.Ticket) void {
        assert(ticket.index == 3);
        assert(self.out == 1 and self.responded);
        self.out -= 1;
    }
};

const TestSweep = Sweep(FakeStore, FakeEsi);

const Harness = struct {
    store: FakeStore = .{},
    esi: FakeEsi = .{},
    sweep: TestSweep = undefined,

    fn start(h: *Harness) void {
        h.* = .{};
        h.sweep.init(&h.store, &h.esi, 1);
    }

    /// Runs the round's state read, with `etag` stored for prices.
    fn readState(h: *Harness, etag: ?[]const u8) void {
        assert(h.sweep.phase == .idle);
        assert(etag == null or etag.?.len <= route.etag_size_max);
        h.sweep.tick(1 + first_wait_ns);
        const states = h.store.last.?.state;
        states[0] = .{ .next_fetch = 5 };
        if (etag) |text| {
            @memcpy(states[0].etag[0..text.len], text);
            states[0].etag_len = @intCast(text.len);
        }
        states[1] = .{ .next_fetch = 2 };
        h.sweep.onStored(2, 10);
    }

    fn reply(h: *Harness, status: u16, body: []const u8, etag: ?[]const u8) void {
        const ticket: queue.Ticket = .{ .index = 3, .generation = @intCast(h.esi.generation) };
        const response: answer_mod.Response = .{ .status = status, .body = body, .headers = .{ .etag = etag } };
        h.esi.responded = true;
        h.sweep.onAnswer(.{ .tag = esi_tag, .ticket = ticket, .result = response }, 20);
    }

    fn fail(h: *Harness) void {
        const ticket: queue.Ticket = .{ .index = 3, .generation = @intCast(h.esi.generation) };
        // The queue ends an answer without a response itself.
        h.esi.out -= 1;
        h.esi.responded = false;
        h.sweep.onAnswer(.{ .tag = esi_tag, .ticket = ticket, .result = error.DeadlinePassed }, 20);
    }
};

const static = struct {
    var harness: Harness = undefined;
};

test "price read: prices then cost indexes, each stored under its new fetch with its ETag" {
    const h = &static.harness;
    h.start();
    h.sweep.tick(2);
    try testing.expectEqual(@as(u32, 0), h.store.jobs);
    h.readState("\"old\"");
    try testing.expectEqual(route.Route.market_prices, h.esi.last.?.params.route);
    try testing.expectEqualStrings("\"old\"", h.esi.last.?.params.etag.?);
    try testing.expectEqual(queue.Lane.background, h.esi.last.?.lane);
    h.reply(200, "[{\"type_id\":35,\"average_price\":1},{\"type_id\":34}]", "\"new\"");
    try testing.expectEqual(@as(u32, 0), h.esi.out);
    const batch = h.store.last.?.batch;
    try testing.expectEqual(Kind.prices, batch.kind);
    try testing.expectEqual(@as(u64, 5), batch.fetch);
    try testing.expect(batch.last and batch.total == 2);
    try testing.expectEqual(@as(u32, 34), batch.rows[0].id);
    try testing.expectEqualStrings("\"new\"", batch.etag.?);
    h.sweep.onStored(1, 30);
    try testing.expectEqual(route.Route.industry_systems, h.esi.last.?.params.route);
    try testing.expectEqual(@as(?[]const u8, null), h.esi.last.?.params.etag);
    h.reply(304, "", null);
    try testing.expectEqual(Phase.idle, h.sweep.phase);
    try testing.expectEqual(@as(u64, 20 + interval_ns), h.sweep.next_at);
    try testing.expectEqual(@as(u64, 1), h.sweep.counts.stored);
    try testing.expectEqual(@as(u64, 1), h.sweep.counts.unchanged);
}

test "price read: a long answer is stored in batches, only the last one marked" {
    const h = &static.harness;
    h.start();
    h.readState(null);
    const count = industry.batch_rows_max + 3;
    var body: [32 * (industry.batch_rows_max + 3)]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&body);
    try writer.writeByte('[');
    for (0..count) |n| try writer.print("{s}{{\"type_id\":{d}}}", .{ if (n == 0) "" else ",", count - n });
    try writer.writeByte(']');
    h.reply(200, writer.buffered(), null);
    var batch = h.store.last.?.batch;
    try testing.expect(!batch.last and batch.rows.len == industry.batch_rows_max and batch.total == count);
    try testing.expectEqual(@as(u32, 1), batch.rows[0].id);
    h.sweep.onStored(1, 30);
    batch = h.store.last.?.batch;
    try testing.expect(batch.last and batch.rows.len == 3);
    try testing.expectEqual(@as(u32, count), batch.rows[2].id);
    try testing.expectEqual(batch.fetch, 5);
}

test "price read: ESI down, an answer cut short or a failed batch leaves the rest to go on" {
    const h = &static.harness;
    h.start();
    h.readState(null);
    h.fail();
    // Prices failed; cost indexes are still asked.
    try testing.expectEqual(route.Route.industry_systems, h.esi.last.?.params.route);
    h.reply(200, "[{\"solar_system_id\":30000142,\"cost_indices\":[{\"activity\":\"manuf", null);
    try testing.expectEqual(Phase.idle, h.sweep.phase);
    try testing.expectEqual(@as(u64, 20 + failure_wait_ns), h.sweep.next_at);
    try testing.expectEqual(@as(u64, 2), h.sweep.counts.failures);
    try testing.expectEqual(@as(u32, 1), h.store.jobs);
    // A batch the store refuses ends that kind, and the round waits the failure's time.
    h.start();
    h.readState(null);
    h.reply(500, "", null);
    h.reply(200, "[{\"solar_system_id\":1}]", null);
    h.sweep.onStored(error.StoreFailed, 30);
    try testing.expectEqual(@as(u64, 30 + failure_wait_ns), h.sweep.next_at);
    try testing.expectEqual(@as(u64, 0), h.sweep.counts.stored);
}

test "price read: a full queue, a busy store and a failed state read each wait" {
    const h = &static.harness;
    h.start();
    h.store.busy = true;
    h.sweep.tick(1 + first_wait_ns);
    try testing.expectEqual(Phase.idle, h.sweep.phase);
    try testing.expectEqual(@as(u64, 1 + first_wait_ns + busy_wait_ns), h.sweep.next_at);
    h.store.busy = false;
    h.sweep.tick(h.sweep.next_at);
    h.sweep.onStored(error.StoreFailed, 40);
    try testing.expectEqual(@as(u64, 40 + failure_wait_ns), h.sweep.next_at);
    try testing.expectEqual(@as(u32, 0), h.esi.out);
    h.start();
    h.esi.full = true;
    h.readState(null);
    try testing.expectEqual(Phase.idle, h.sweep.phase);
    try testing.expectEqual(@as(u64, 2), h.sweep.counts.failures);
    try testing.expectEqual(@as(u64, 10 + failure_wait_ns), h.sweep.next_at);
}
