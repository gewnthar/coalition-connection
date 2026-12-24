//! The daily sweep of last times in game (roadmap core 69).
//!
//! Job:
//!   Every `online_sweep_interval_s`, while no claim is out, ask the read jobs
//!   (src/esi/character_reads.zig) how many sweep jobs could start now (at most 4 of
//!   their 16, none while a pilot's job waits), claim that many due characters in one
//!   statement (src/esi/online.zig's `Claim`) and start a sweep job for each. A claimed
//!   character whose job can't start after all (its pilot's own job took it meanwhile)
//!   waits for the next day, as a failed read does. A failed claim is tried again at the
//!   next interval. Nothing is held across a restart: a claimed row is due again a day on.
//!
//! Generic over the store (`Store` below on the driver, or a test's) and the read jobs
//! (`sweepRoom` and `requestSweep`), so the simulator drives the same code.
//!
//! Limits (src/constants.zig): online_sweep_jobs_max, online_sweep_interval_s.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const online = @import("online.zig");

pub const claim_max = online.claim_max;
pub const interval_ns: u64 = @as(u64, constants.online_sweep_interval_s) * std.time.ns_per_s;

/// The claim's tag on the driver, below 16 bits, and none of the other jobs'.
pub const job_tag: u64 = 0x0a11;

comptime {
    assert(job_tag < 1 << 16);
    for (.{
        @import("../tokens/sweep.zig").job_tag,
        @import("../mail/sender.zig").job_tag,
        @import("affiliation_store.zig").job_tag,
        @import("names_store.zig").job_tag,
    }) |tag| assert(tag != job_tag);
    const reads_base = @import("character_reads_store.zig").job_tag_base;
    assert(job_tag < reads_base or job_tag >= reads_base + constants.character_reads_running_max);
}

pub const StoreError = error{StoreFailed};

pub const Error = query.Error || online.RowError || error{
    /// More rows than the claim asked for.
    RowsTooMany,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

/// The claim's store on the driver: one job at a time, under `job_tag`.
pub fn Store(comptime Storage: type) type {
    return struct {
        const Self = @This();

        storage: *Storage,
        out: ?*[claim_max]online.Claimed,
        limit: u8,
        query: query.Query,
        rows: u8,
        failure: ?Error,
        sqlstate: ?[5]u8,

        pub fn init(self: *Self, storage: *Storage) void {
            self.* = .{ .storage = storage, .out = null, .limit = 0, .query = undefined, .rows = 0, .failure = null, .sqlstate = null };
            assert(!storage.stopping);
            assert(self.out == null);
        }

        /// Claims up to `limit` rows into `out`, or refuses while a claim is out or the
        /// driver can't take it.
        pub fn submit(self: *Self, out: *[claim_max]online.Claimed, limit: u8, now: u64) error{Busy}!void {
            assert(limit >= 1 and limit <= claim_max);
            if (self.out != null or self.storage.stopping) return error.Busy;
            self.* = .{ .storage = self.storage, .out = out, .limit = limit, .query = undefined, .rows = 0, .failure = null, .sqlstate = null };
            self.storage.submit(job_tag, .{ .context = self, .start = start, .receive = receive }, now) catch {
                self.out = null;
                return error.Busy;
            };
            assert(self.out != null);
        }

        /// The driver ended the claim: the rows claimed, or why it failed.
        pub fn onDone(self: *Self, done: driver.Done) StoreError!u8 {
            assert(done.tag == job_tag);
            assert(self.out != null);
            self.out = null;
            done.result catch |err| {
                if (err == error.ExchangeFailed) {
                    if (self.sqlstate) |state| {
                        std.log.warn("online sweep: refused, SQLSTATE {s}", .{&state});
                    } else std.log.warn("online sweep: {t}", .{self.failure.?});
                }
                return error.StoreFailed;
            };
            assert(self.failure == null and self.rows <= self.limit);
            return self.rows;
        }

        fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.rows == 0 and self.out != null);
            const parameters: online.Claim.Parameters = .{.{ .int8 = self.limit }};
            self.query = query.startExtended(writer, online.Claim, &parameters) catch |err| return self.fail(err);
            assert(writer.written().len > 0);
        }

        fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.out != null and self.rows <= self.limit);
            _ = writer; // One statement: nothing more is written after `start`.
            const step = self.query.receive(frame) catch |err| return self.fail(err);
            switch (step) {
                .pending => return .pending,
                .row => |row| {
                    var fields = row;
                    self.takeRow(&fields) catch |err| return self.fail(err);
                    return .pending;
                },
                .done => |outcome| {
                    if (outcome.sqlstate) |state| {
                        self.sqlstate = state;
                        return self.fail(error.QueryRefused);
                    }
                    return .{ .done = outcome.status };
                },
            }
        }

        fn takeRow(self: *Self, row: *query.Row) Error!void {
            assert(row.columns == online.Claim.column_types.len);
            if (self.rows == self.limit) return error.RowsTooMany;
            const character = try row.field();
            self.out.?[self.rows] = try online.decodeClaimed(character, try row.field());
            self.rows += 1;
            assert(self.rows <= self.limit);
        }

        fn fail(self: *Self, err: Error) error{ExchangeFailed} {
            assert(self.failure == null);
            assert(self.out != null);
            self.failure = err;
            return error.ExchangeFailed;
        }
    };
}

pub const Counts = struct {
    claims: u64 = 0,
    claim_failed: u64 = 0,
    claimed: u64 = 0,
    started: u64 = 0,
    /// Claimed, but its job couldn't start: read again the next day.
    skipped: u64 = 0,
};

pub fn Sweep(comptime TheStore: type, comptime Reads: type) type {
    return struct {
        const Self = @This();

        store: *TheStore,
        reads: *Reads,
        /// The claim is out.
        claiming: bool,
        /// When the next claim may go, on the monotonic clock.
        next_ns: u64,
        claimed: [claim_max]online.Claimed,
        counts: Counts,

        /// The first look comes `interval_ns` after `now`.
        pub fn init(self: *Self, store: *TheStore, reads: *Reads, now: u64) void {
            self.* = .{ .store = store, .reads = reads, .claiming = false, .next_ns = now +| interval_ns, .claimed = undefined, .counts = .{} };
            assert(!self.claiming);
            assert(self.next_ns >= now);
        }

        /// Claims due characters when the interval has passed and some sweep job could start.
        pub fn tick(self: *Self, now: u64) void {
            assert(self.counts.started + self.counts.skipped == self.counts.claimed);
            if (self.claiming or now < self.next_ns) return;
            const room = self.reads.sweepRoom();
            assert(room <= claim_max);
            if (room == 0) return;
            self.store.submit(&self.claimed, @intCast(room), now) catch |err| switch (err) {
                error.Busy => return,
            };
            self.claiming = true;
            self.counts.claims += 1;
        }

        /// The claim ended: a sweep job for each row claimed.
        pub fn onClaimed(self: *Self, result: StoreError!u8, now: u64, wall: i64) void {
            assert(self.claiming);
            self.claiming = false;
            self.next_ns = now +| interval_ns;
            const rows = result catch {
                self.counts.claim_failed += 1;
                return;
            };
            assert(rows <= claim_max);
            self.counts.claimed += rows;
            for (self.claimed[0..rows]) |claimed| {
                self.reads.requestSweep(claimed.character_id, claimed.user_id, now, wall) catch |err| switch (err) {
                    error.Busy => {
                        self.counts.skipped += 1;
                        continue;
                    },
                    // A claimed row holds only checked IDs.
                    error.CharacterIdInvalid, error.UserIdInvalid => unreachable,
                };
                self.counts.started += 1;
            }
            assert(self.counts.started + self.counts.skipped == self.counts.claimed);
        }
    };
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const FakeStore = struct {
    out: ?*[claim_max]online.Claimed = null,
    limit: u8 = 0,
    busy: bool = false,

    pub fn submit(self: *FakeStore, out: *[claim_max]online.Claimed, limit: u8, now: u64) error{Busy}!void {
        assert(now > 0 and limit > 0);
        if (self.busy or self.out != null) return error.Busy;
        self.out = out;
        self.limit = limit;
    }
};

const FakeReads = struct {
    room: u32 = claim_max,
    started: [8]u32 = @splat(0),
    count: u32 = 0,
    refuse: u32 = 0,

    pub fn sweepRoom(self: *const FakeReads) u32 {
        return self.room;
    }

    pub fn requestSweep(self: *FakeReads, character_id: u32, user_id: u64, now: u64, wall: i64) error{ Busy, CharacterIdInvalid, UserIdInvalid }!void {
        assert(user_id > 0 and now > 0 and wall > 0);
        if (character_id == self.refuse) return error.Busy;
        self.started[self.count] = character_id;
        self.count += 1;
    }
};

test "online sweep: claims as many as could start, once an interval, and starts each" {
    var store: FakeStore = .{};
    var reads: FakeReads = .{ .room = 3, .refuse = 12 };
    var sweep: Sweep(FakeStore, FakeReads) = undefined;
    sweep.init(&store, &reads, 1);
    sweep.tick(1 + interval_ns - 1);
    try testing.expectEqual(@as(?*[claim_max]online.Claimed, null), store.out);
    sweep.tick(1 + interval_ns);
    try testing.expectEqual(@as(u8, 3), store.limit);
    // Out already: no second claim.
    store.limit = 0;
    sweep.tick(2 * interval_ns);
    try testing.expectEqual(@as(u8, 0), store.limit);
    store.out.?[0] = .{ .character_id = 11, .user_id = 1 };
    store.out.?[1] = .{ .character_id = 12, .user_id = 1 };
    store.out.?[2] = .{ .character_id = 13, .user_id = 2 };
    store.out = null;
    sweep.onClaimed(3, 2 * interval_ns, 100);
    try testing.expectEqualSlices(u32, &.{ 11, 13 }, reads.started[0..reads.count]);
    try testing.expectEqual(@as(u64, 1), sweep.counts.skipped);
    // The next look waits a whole interval from the claim's end, and none goes without room.
    sweep.tick(3 * interval_ns - 1);
    try testing.expectEqual(@as(?*[claim_max]online.Claimed, null), store.out);
    reads.room = 0;
    sweep.tick(3 * interval_ns);
    try testing.expectEqual(@as(?*[claim_max]online.Claimed, null), store.out);
    reads.room = 1;
    store.busy = true;
    sweep.tick(3 * interval_ns);
    try testing.expect(!sweep.claiming);
    store.busy = false;
    sweep.tick(3 * interval_ns);
    try testing.expectEqual(@as(u8, 1), store.limit);
    store.out = null;
    sweep.onClaimed(error.StoreFailed, 3 * interval_ns, 100);
    try testing.expectEqual(@as(u64, 1), sweep.counts.claim_failed);
    try testing.expectEqual(@as(u32, 2), reads.count);
}
