//! The affiliation sweep (roadmap core 26): keeps each linked character's corporation,
//! alliance and faction from ESI, about once an hour.
//!
//! Job:
//!   Every `affiliation_sweep_interval_ns`, while no batch is out, read up to
//!   `esi_affiliation_ids_max` characters that are due, longest waiting first, and ask ESI
//!   about all of them in one background request on the ESI queue. A good answer is
//!   stored in one statement; a character missing from it keeps what was stored and is due
//!   again in `affiliation_retry_s`.
//!
//!   One bad ID makes ESI refuse the whole batch with a 400 or a 404. The sweep then asks
//!   again in halves, one request at a time, until the bad one is alone; that one keeps what
//!   was stored and is due again in `affiliation_retry_s`. A batch makes at most
//!   `affiliation_requests_max` requests; any character not settled by then stays due.
//!   Every other failure (no answer, a 5xx after the queue's retries, an answer that can't
//!   be read, a refused job) changes nothing, and the sweep waits
//!   `affiliation_failure_wait_ns`. Nothing is held across a restart: whatever was out
//!   stays due.
//!
//! Generic over the store (`comptime Store: type`, with
//! `submit(*Store, Job, now: u64) error{Busy}!void`, its result handed back through
//! `onStored`) and the ESI queue (`comptime Esi: type`, src/esi/queue.zig, its answers
//! under `esi_tag` handed back through `onAnswer`), so the simulator drives the same code
//! against a model database and a scripted ESI.
//!
//! Inputs:
//!   The monotonic time; the store's results; ESI answers (untrusted, parsed with named
//!   errors).
//!
//! Outputs:
//!   Store jobs; ESI requests; `counts`.
//!
//! Limits (src/constants.zig):
//!   esi_affiliation_ids_max, affiliation_sweep_interval_ns, affiliation_failure_wait_ns,
//!   affiliation_requests_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const affiliation = @import("affiliation.zig");
const queue = @import("queue.zig");
const cache = @import("cache.zig");

pub const ids_max = affiliation.ids_max;
pub const interval_ns = constants.affiliation_sweep_interval_ns;
pub const failure_wait_ns = constants.affiliation_failure_wait_ns;
pub const requests_max = constants.affiliation_requests_max;

/// The tag the sweep's ESI requests carry, by which the loop hands their answers back.
pub const esi_tag: u64 = 0xaff1;

/// Ranges waiting to be asked about. Splitting depth first, the stack holds at most one
/// range per halving plus one.
const ranges_max: u32 = 16;

comptime {
    assert(std.math.log2_int_ceil(u32, ids_max) + 1 <= ranges_max);
    assert(ids_max <= std.math.maxInt(u16));
    assert((esi_tag & queue.tag_marker) == 0);
}

/// What the store is asked to do.
pub const Job = union(enum) {
    /// Read up to `ids_max` due characters into the array, longest waiting first, and
    /// return how many: each 1 to 2^31 - 1.
    read: *[ids_max]u32,
    /// Store one answer.
    store: Answer,
    /// These characters keep what is stored, and are due again in `affiliation_retry_s`.
    postpone: []const u32,
};

pub const Answer = struct {
    affiliations: []const affiliation.Affiliation,
    /// The answer's Expires in Unix seconds, or null when it had none that reads.
    expires: ?i64,
};

/// A job that failed; a read's result is its row count, a write's is unused.
pub const StoreError = error{StoreFailed};

pub const Phase = enum(u8) { idle, reading, asking, storing, postponing };

pub const Counts = struct {
    batches: u64 = 0,
    requests: u64 = 0,
    stored: u64 = 0,
    postponed: u64 = 0,
    splits: u64 = 0,
    /// Batches that ended with characters still due after `requests_max` requests.
    cut_short: u64 = 0,
    failures: u64 = 0,
};

const Range = struct { start: u16, len: u16 };

pub fn Sweep(comptime Store: type, comptime Esi: type) type {
    return struct {
        const Self = @This();

        store: *Store,
        esi: *Esi,
        phase: Phase,
        next_at: u64,
        /// The batch, in ascending order once read.
        batch: [ids_max]u32,
        batch_len: u32,
        ranges: [ranges_max]Range,
        ranges_len: u32,
        /// The range out, or being written.
        current: Range,
        ticket: ?queue.Ticket,
        requests: u32,
        answers: [ids_max]affiliation.Affiliation,
        answers_len: u32,
        seen: [ids_max]bool,
        /// Characters to postpone once the answer is stored.
        missing: [ids_max]u32,
        missing_len: u32,
        counts: Counts,

        /// Sets up the sweep in place, its first read due at once. Startup only.
        pub fn init(self: *Self, store: *Store, esi: *Esi, now: u64) void {
            assert(now <= std.math.maxInt(u64) - failure_wait_ns);
            self.store = store;
            self.esi = esi;
            self.phase = .idle;
            self.next_at = now;
            self.batch_len = 0;
            self.ranges_len = 0;
            self.current = .{ .start = 0, .len = 0 };
            self.ticket = null;
            self.requests = 0;
            self.answers_len = 0;
            self.missing_len = 0;
            self.counts = .{};
            assert(@intFromPtr(self.store) == @intFromPtr(store));
            assert(self.next_at + failure_wait_ns >= now);
        }

        /// Starts the next read once its time has come.
        pub fn tick(self: *Self, now: u64) void {
            assert(self.ranges_len <= ranges_max);
            assert((self.phase == .asking) == (self.ticket != null));
            if (self.phase != .idle or now < self.next_at) return;
            self.store.submit(.{ .read = &self.batch }, now) catch |err| {
                assert(err == error.Busy);
                return self.rest(now, interval_ns);
            };
            self.phase = .reading;
            self.counts.batches += 1;
        }

        /// The store's result for the job it took last.
        pub fn onStored(self: *Self, result: StoreError!u32, now: u64) void {
            assert(self.phase == .reading or self.phase == .storing or self.phase == .postponing);
            assert(self.ticket == null);
            const value = result catch return self.fail(now);
            switch (self.phase) {
                .reading => self.onRead(value, now),
                .storing => {
                    self.counts.stored += self.answers_len;
                    if (self.missing_len == 0) return self.askNext(now);
                    self.postpone(self.missing_len, now);
                },
                .postponing => {
                    self.counts.postponed += self.missing_len;
                    self.askNext(now);
                },
                .idle, .asking => unreachable,
            }
        }

        fn onRead(self: *Self, count: u32, now: u64) void {
            assert(self.phase == .reading);
            assert(self.batch_len <= ids_max);
            if (count == 0) return self.rest(now, interval_ns);
            if (count > ids_max) return self.fail(now);
            const batch = self.batch[0..count];
            std.sort.heap(u32, batch, {}, std.sort.asc(u32));
            // The store reads each character once, by its key: a repeat or a bad ID means
            // the rows can't be believed.
            if (batch[0] == 0 or batch[count - 1] > affiliation.id_max) return self.fail(now);
            for (batch[1..], batch[0 .. count - 1]) |id, before| {
                if (id == before) return self.fail(now);
            }
            self.batch_len = count;
            self.requests = 0;
            self.ranges[0] = .{ .start = 0, .len = @intCast(count) };
            self.ranges_len = 1;
            self.askNext(now);
        }

        /// Asks about the next range waiting, or ends the batch.
        fn askNext(self: *Self, now: u64) void {
            assert(self.ticket == null);
            assert(self.requests <= requests_max);
            if (self.ranges_len == 0) return self.rest(now, interval_ns);
            if (self.requests == requests_max) {
                self.counts.cut_short += 1;
                return self.rest(now, interval_ns);
            }
            self.ranges_len -= 1;
            self.current = self.ranges[self.ranges_len];
            const ids = self.batch[self.current.start..][0..self.current.len];
            const request: queue.Request = .{ .tag = esi_tag, .lane = .background, .params = .{ .route = .affiliation, .ids = ids } };
            self.ticket = self.esi.enqueue(request, now) catch return self.fail(now);
            self.phase = .asking;
            self.requests += 1;
            self.counts.requests += 1;
        }

        /// ESI's answer for the request out.
        pub fn onAnswer(self: *Self, answer: queue.Answer, now: u64) void {
            assert(answer.tag == esi_tag);
            assert(self.phase == .asking);
            const ticket = self.ticket.?;
            assert(ticket.index == answer.ticket.index and ticket.generation == answer.ticket.generation);
            self.ticket = null;
            const response = answer.result catch return self.fail(now);
            defer self.esi.release(ticket);
            switch (response.status) {
                200 => self.onGood(response, now),
                400, 404 => self.onRefused(now),
                else => self.fail(now),
            }
        }

        fn onGood(self: *Self, response: anytype, now: u64) void {
            assert(self.current.len >= 1);
            assert(self.phase == .asking);
            const asked = self.batch[self.current.start..][0..self.current.len];
            const count = affiliation.parse(response.body, asked, self.seen[0..asked.len], &self.answers) catch
                return self.fail(now);
            self.answers_len = count;
            self.missing_len = 0;
            for (asked, self.seen[0..asked.len]) |id, seen| {
                if (seen) continue;
                self.missing[self.missing_len] = id;
                self.missing_len += 1;
            }
            assert(self.answers_len + self.missing_len == asked.len);
            if (count == 0) return self.postpone(self.missing_len, now);
            const expires: ?i64 = if (response.headers.expires) |text| (cache.httpDate(text) catch null) else null;
            const job: Job = .{ .store = .{ .affiliations = self.answers[0..count], .expires = expires } };
            self.store.submit(job, now) catch return self.fail(now);
            self.phase = .storing;
        }

        /// ESI refused the range: one ID in it is bad. Alone, it is postponed; otherwise
        /// both halves wait their turn, the first half asked first.
        fn onRefused(self: *Self, now: u64) void {
            assert(self.current.len >= 1);
            assert(self.ranges_len + 2 <= ranges_max);
            if (self.current.len == 1) {
                self.missing[0] = self.batch[self.current.start];
                self.answers_len = 0;
                return self.postpone(1, now);
            }
            const half: u16 = self.current.len / 2;
            self.ranges[self.ranges_len] = .{ .start = self.current.start + half, .len = self.current.len - half };
            self.ranges[self.ranges_len + 1] = .{ .start = self.current.start, .len = half };
            self.ranges_len += 2;
            self.counts.splits += 1;
            self.askNext(now);
        }

        /// Postpones the first `count` characters in `missing`.
        fn postpone(self: *Self, count: u32, now: u64) void {
            assert(count >= 1 and count <= ids_max);
            assert(self.ticket == null);
            self.missing_len = count;
            self.store.submit(.{ .postpone = self.missing[0..count] }, now) catch return self.fail(now);
            self.phase = .postponing;
        }

        /// Ends the batch: what was not settled stays due.
        fn fail(self: *Self, now: u64) void {
            assert(self.ticket == null);
            assert(self.phase != .idle);
            self.counts.failures += 1;
            self.rest(now, failure_wait_ns);
        }

        fn rest(self: *Self, now: u64, wait_ns: u64) void {
            assert(self.ticket == null);
            assert(wait_ns == interval_ns or wait_ns == failure_wait_ns);
            self.phase = .idle;
            self.ranges_len = 0;
            self.batch_len = 0;
            self.next_at = now + wait_ns;
        }
    };
}
