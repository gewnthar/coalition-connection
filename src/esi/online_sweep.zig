//! The scheduled sweeps of background reads: the one of last times in game (roadmap
//! core 69) and the alerts' one of skill queues (core 72).
//!
//! Job:
//!   Every `online_sweep_interval_s`, while no claim is out, ask the read jobs
//!   (src/esi/character_reads.zig) how many sweep jobs could start now (at most 4 of
//!   their 16 for both sweeps, none while a pilot's job waits, and turn about while both
//!   want room), claim that many due characters in one statement (the spec's: online's
//!   `Claim`, or src/alerts/watch.zig's, which also judges) and start a sweep job reading
//!   the spec's part for each. When a claim comes back full the next goes as soon as there
//!   is room, not an interval later. A claimed character that has a job already (its
//!   pilot's own, or another sweep's) is read as soon as that job ends; one the read jobs
//!   refuse waits as a failed read does. A failed claim is tried again at the next
//!   interval. Nothing is held across a restart: a claimed row comes due again by itself.
//!
//! Generic over the spec, the store (`Store` below on the driver, or a test's) and the read
//! jobs (`sweepRoom`, `sweepClaiming` and `requestSweep`), so the simulator drives the same
//! code.
//!
//! Limits (src/constants.zig): online_sweep_jobs_max, online_sweep_interval_s.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const online = @import("online.zig");
const character_reads = @import("character_reads.zig");
const watch = @import("../alerts/watch.zig");
const planets_watch = @import("../alerts/planets_watch.zig");
const contracts_watch = @import("../alerts/contracts_watch.zig");
const projects_watch = @import("../alerts/projects_watch.zig");
const industry_watch = @import("../alerts/industry_watch.zig");
const dens_watch = @import("../alerts/dens_watch.zig");
const stockpiles_watch = @import("../alerts/stockpiles_watch.zig");
const Part = @import("character_parts.zig").Part;

pub const claim_max = online.claim_max;
pub const interval_ns: u64 = @as(u64, constants.online_sweep_interval_s) * std.time.ns_per_s;

/// What one sweep claims and reads.
pub const Spec = struct {
    name: []const u8,
    /// The part its jobs read.
    part: Part,
    /// The claim's tag on the driver.
    job_tag: u64,
    /// Its statement: $1 the most rows to claim; rows (character, person), and with
    /// `judges` a third column and a last row of the number judged.
    Claim: type,
    /// The claim also judges up to `watch.judge_max` rows, so it goes with a limit of 0 too.
    judges: bool,
    /// Its claims start read jobs, so it shares the sweep jobs' room. One that never asks
    /// for a read (it only judges what other reads stored) claims with a limit of 0 and
    /// leaves the room alone: its part need not be a sweep's.
    reads: bool = true,
};

/// Last times in game (src/esi/online.zig).
pub const online_spec: Spec = .{ .name = "online sweep", .part = .online, .job_tag = 0x0a11, .Claim = online.Claim, .judges = false };
/// Alerts' skill queues (src/alerts/watch.zig).
pub const alerts_spec: Spec = .{ .name = "alerts sweep", .part = .skillqueue, .job_tag = 0x0a12, .Claim = watch.Claim, .judges = true };
/// Alerts' planet extractors (src/alerts/planets_watch.zig).
pub const planets_spec: Spec = .{ .name = "planet alerts sweep", .part = .planets, .job_tag = 0x0a13, .Claim = planets_watch.Claim, .judges = true };
/// Alerts' contracts, a character's own (src/alerts/contracts_watch.zig).
pub const contracts_spec: Spec = .{ .name = "contract alerts sweep", .part = .contracts, .job_tag = 0x0a14, .Claim = contracts_watch.ClaimOwn, .judges = true };
/// Alerts' contracts, a corporation's, each read once however many watch it.
pub const corp_contracts_spec: Spec = .{ .name = "corporation contract alerts sweep", .part = .corp_contracts, .job_tag = 0x0a15, .Claim = contracts_watch.ClaimCorp, .judges = true };
/// Alerts' corporation projects, each corporation read once however many watch it
/// (src/alerts/projects_watch.zig).
pub const projects_spec: Spec = .{ .name = "corporation project alerts sweep", .part = .corp_projects, .job_tag = 0x0a16, .Claim = projects_watch.Claim, .judges = true };
/// Alerts' industry jobs (src/alerts/industry_watch.zig).
pub const industry_spec: Spec = .{ .name = "industry job alerts sweep", .part = .industry_jobs, .job_tag = 0x0a17, .Claim = industry_watch.Claim, .judges = true };
/// Alerts' mercenary dens (src/alerts/dens_watch.zig).
pub const dens_spec: Spec = .{ .name = "mercenary den alerts sweep", .part = .dens, .job_tag = 0x0a18, .Claim = dens_watch.Claim, .judges = true };
/// Alerts' stockpiles (src/alerts/stockpiles_watch.zig): it only judges, on the
/// inventory's own reads, and claims nothing to read.
pub const stockpiles_spec: Spec = .{ .name = "stockpile alerts sweep", .part = .inventory, .job_tag = 0x0a19, .Claim = stockpiles_watch.Claim, .judges = true, .reads = false };
/// The online claim's tag, as before.
pub const job_tag: u64 = online_spec.job_tag;

comptime {
    for (.{ online_spec, alerts_spec, planets_spec, contracts_spec, corp_contracts_spec, projects_spec, industry_spec, dens_spec, stockpiles_spec }) |spec| {
        assert(spec.job_tag < 1 << 16);
        assert(spec.Claim.column_types.len == @as(usize, if (spec.judges) 3 else 2));
        assert(spec.reads or spec.judges);
        assert(spec.reads == character_reads.isSweepPart(spec.part));
        for (.{
            @import("../tokens/sweep.zig").job_tag,
            @import("../mail/sender.zig").job_tag,
            @import("affiliation_store.zig").job_tag,
            @import("names_store.zig").job_tag,
        }) |tag| assert(tag != spec.job_tag);
        const reads_base = @import("character_reads_store.zig").job_tag_base;
        assert(spec.job_tag < reads_base or spec.job_tag >= reads_base + constants.character_reads_running_max);
    }
    assert(online_spec.job_tag != alerts_spec.job_tag and online_spec.part != alerts_spec.part);
    assert(planets_spec.job_tag != alerts_spec.job_tag and planets_spec.job_tag != online_spec.job_tag and planets_spec.part != alerts_spec.part);
}

pub const StoreError = error{StoreFailed};

pub const Error = query.Error || online.RowError || watch.RowError || error{
    /// More rows than the claim asked for, or a second count of those judged.
    RowsTooMany,
    /// A judging claim's rows lacked their count of those judged.
    JudgedMissing,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

/// A claim's outcome: the rows claimed, and whether it came back full, so the next one
/// should go as soon as there is room.
pub const Claimed = struct { rows: u8, full: bool };

/// The claim's store on the driver: one job at a time, under the spec's tag.
pub fn Store(comptime Storage: type, comptime spec: Spec) type {
    return struct {
        const Self = @This();
        pub const sweep_spec = spec;

        storage: *Storage,
        out: ?*[claim_max]online.Claimed,
        limit: u8,
        query: query.Query,
        rows: u8,
        /// The judging claim's count of rows judged, once its last row is in.
        judged: ?u8,
        failure: ?Error,
        sqlstate: ?[5]u8,

        pub fn init(self: *Self, storage: *Storage) void {
            self.* = .{ .storage = storage, .out = null, .limit = 0, .query = undefined, .rows = 0, .judged = null, .failure = null, .sqlstate = null };
            assert(!storage.stopping);
            assert(self.out == null);
        }

        /// Claims up to `limit` rows into `out`, or refuses while a claim is out or the
        /// driver can't take it.
        pub fn submit(self: *Self, out: *[claim_max]online.Claimed, limit: u8, now: u64) error{Busy}!void {
            assert(limit <= claim_max);
            assert(limit >= 1 or spec.judges);
            if (self.out != null or self.storage.stopping) return error.Busy;
            self.* = .{ .storage = self.storage, .out = out, .limit = limit, .query = undefined, .rows = 0, .judged = null, .failure = null, .sqlstate = null };
            self.storage.submit(spec.job_tag, .{ .context = self, .start = start, .receive = receive }, now) catch {
                self.out = null;
                return error.Busy;
            };
            assert(self.out != null);
        }

        /// The driver ended the claim: the rows claimed, or why it failed.
        pub fn onDone(self: *Self, done: driver.Done) StoreError!Claimed {
            assert(done.tag == spec.job_tag);
            assert(self.out != null);
            self.out = null;
            done.result catch |err| {
                if (err == error.ExchangeFailed) {
                    if (self.sqlstate) |state| {
                        std.log.warn("{s}: refused, SQLSTATE {s}", .{ spec.name, &state });
                    } else std.log.warn("{s}: {t}", .{ spec.name, self.failure.? });
                }
                return error.StoreFailed;
            };
            assert(self.failure == null and self.rows <= self.limit);
            if (spec.judges and self.judged == null) {
                std.log.warn("{s}: {t}", .{ spec.name, error.JudgedMissing });
                return error.StoreFailed;
            }
            const judged_full = spec.judges and self.judged.? == watch.judge_max;
            const claimed: Claimed = .{ .rows = self.rows, .full = (self.limit > 0 and self.rows == self.limit) or judged_full };
            assert(claimed.rows <= claim_max);
            return claimed;
        }

        fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.rows == 0 and self.out != null);
            const parameters: spec.Claim.Parameters = .{.{ .int8 = self.limit }};
            self.query = query.startExtended(writer, spec.Claim, &parameters) catch |err| return self.fail(err);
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
            assert(row.columns == spec.Claim.column_types.len);
            const character = try row.field();
            const user = try row.field();
            if (!spec.judges) {
                if (self.rows == self.limit) return error.RowsTooMany;
                self.out.?[self.rows] = try online.decodeClaimed(character, user);
                self.rows += 1;
                assert(self.rows <= self.limit);
                return;
            }
            // The count of those judged comes once, among the rows claimed in any order.
            switch (try watch.decodeClaimRow(character, user, try row.field())) {
                .judged => |count| {
                    if (self.judged != null) return error.RowsTooMany;
                    self.judged = count;
                },
                .read => |read| {
                    if (self.rows == self.limit) return error.RowsTooMany;
                    self.out.?[self.rows] = .{ .character_id = read.character_id, .user_id = read.user_id };
                    self.rows += 1;
                },
            }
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
    /// Claimed, but its job couldn't start: read when it comes due again.
    skipped: u64 = 0,
    /// Claims that came back full, so the next went at once.
    full: u64 = 0,
};

pub fn Sweep(comptime TheStore: type, comptime Reads: type) type {
    return struct {
        const Self = @This();
        const spec: Spec = TheStore.sweep_spec;

        store: *TheStore,
        reads: *Reads,
        /// The claim is out, for `limit` jobs.
        claiming: bool,
        limit: u8,
        /// When the next claim may go, on the monotonic clock.
        next_ns: u64,
        claimed: [claim_max]online.Claimed,
        counts: Counts,

        /// The first look comes `interval_ns` after `now`.
        pub fn init(self: *Self, store: *TheStore, reads: *Reads, now: u64) void {
            self.* = .{ .store = store, .reads = reads, .claiming = false, .limit = 0, .next_ns = now +| interval_ns, .claimed = undefined, .counts = .{} };
            assert(!self.claiming);
            assert(self.next_ns >= now);
        }

        /// Claims due characters when the interval has passed and some sweep job could
        /// start; a judging claim goes without room too, claiming none.
        pub fn tick(self: *Self, now: u64) void {
            assert(self.counts.started + self.counts.skipped == self.counts.claimed);
            if (self.claiming or now < self.next_ns) return;
            const room: u32 = if (spec.reads) self.reads.sweepRoom(spec.part) else 0;
            assert(room <= claim_max);
            if (room == 0 and !spec.judges) return;
            self.store.submit(&self.claimed, @intCast(room), now) catch |err| switch (err) {
                error.Busy => return,
            };
            if (spec.reads) self.reads.sweepClaiming(spec.part, room);
            self.limit = @intCast(room);
            self.claiming = true;
            self.counts.claims += 1;
        }

        /// The claim ended: a sweep job for each row claimed. After a full claim the next
        /// one goes at the next tick with room.
        pub fn onClaimed(self: *Self, result: StoreError!Claimed, now: u64, wall: i64) void {
            assert(self.claiming);
            self.claiming = false;
            self.next_ns = now +| interval_ns;
            // The room the claim held is free again: its jobs start now or never.
            if (spec.reads) self.reads.sweepClaimed(spec.part, self.limit);
            const claim = result catch {
                self.counts.claim_failed += 1;
                return;
            };
            const rows = claim.rows;
            assert(rows <= claim_max);
            if (claim.full) {
                self.next_ns = now;
                self.counts.full += 1;
            }
            self.counts.claimed += rows;
            for (self.claimed[0..rows]) |claimed| {
                self.reads.requestSweep(spec.part, claimed.character_id, claimed.user_id, now, wall) catch |err| switch (err) {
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

fn FakeStore(comptime spec: Spec) type {
    return struct {
        const Self = @This();
        pub const sweep_spec = spec;
        out: ?*[claim_max]online.Claimed = null,
        limit: u8 = 0,
        submits: u32 = 0,
        busy: bool = false,

        pub fn submit(self: *Self, out: *[claim_max]online.Claimed, limit: u8, now: u64) error{Busy}!void {
            assert(now > 0 and limit <= claim_max);
            if (self.busy or self.out != null) return error.Busy;
            self.out = out;
            self.limit = limit;
            self.submits += 1;
        }
    };
}

const FakeReads = struct {
    room: u32 = claim_max,
    started: [8]u32 = @splat(0),
    count: u32 = 0,
    refuse: u32 = 0,
    part: Part = .online,
    claiming: u32 = 0,
    claimed: u32 = 0,

    pub fn sweepRoom(self: *FakeReads, part: Part) u32 {
        assert(part == self.part);
        return self.room;
    }

    pub fn sweepClaiming(self: *FakeReads, part: Part, limit: u32) void {
        assert(part == self.part and limit <= self.room);
        self.claiming += 1;
    }

    pub fn sweepClaimed(self: *FakeReads, part: Part, limit: u32) void {
        assert(part == self.part and limit <= claim_max);
        self.claimed += 1;
    }

    pub fn requestSweep(self: *FakeReads, part: Part, character_id: u32, user_id: u64, now: u64, wall: i64) error{ Busy, CharacterIdInvalid, UserIdInvalid }!void {
        assert(part == self.part);
        assert(user_id > 0 and now > 0 and wall > 0);
        if (character_id == self.refuse) return error.Busy;
        self.started[self.count] = character_id;
        self.count += 1;
    }
};

test "online sweep: claims as many as could start, once an interval, and starts each" {
    var store: FakeStore(online_spec) = .{};
    var reads: FakeReads = .{ .room = 3, .refuse = 12 };
    var sweep: Sweep(FakeStore(online_spec), FakeReads) = undefined;
    sweep.init(&store, &reads, 1);
    sweep.tick(1 + interval_ns - 1);
    try testing.expectEqual(@as(?*[claim_max]online.Claimed, null), store.out);
    sweep.tick(1 + interval_ns);
    try testing.expectEqual(@as(u8, 3), store.limit);
    try testing.expectEqual(@as(u32, 1), reads.claiming);
    // Out already: no second claim.
    store.limit = 0;
    sweep.tick(2 * interval_ns);
    try testing.expectEqual(@as(u8, 0), store.limit);
    store.out.?[0] = .{ .character_id = 11, .user_id = 1 };
    store.out.?[1] = .{ .character_id = 12, .user_id = 1 };
    store.out.?[2] = .{ .character_id = 13, .user_id = 2 };
    store.out = null;
    sweep.onClaimed(.{ .rows = 3, .full = false }, 2 * interval_ns, 100);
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
    try testing.expectEqual(@as(u32, 1), reads.claiming);
    store.busy = false;
    sweep.tick(3 * interval_ns);
    try testing.expectEqual(@as(u8, 1), store.limit);
    store.out = null;
    sweep.onClaimed(error.StoreFailed, 3 * interval_ns, 100);
    try testing.expectEqual(@as(u64, 1), sweep.counts.claim_failed);
    try testing.expectEqual(@as(u32, 2), reads.count);
}

test "online sweep: one that never reads judges with a limit of 0 and leaves the room alone" {
    var store: FakeStore(stockpiles_spec) = .{};
    // The fake's part is another sweep's: any call for the room would fail its assertion.
    var reads: FakeReads = .{ .room = 4, .part = .online };
    var sweep: Sweep(FakeStore(stockpiles_spec), FakeReads) = undefined;
    sweep.init(&store, &reads, 1);
    sweep.tick(1 + interval_ns);
    try testing.expectEqual(@as(u32, 1), store.submits);
    try testing.expectEqual(@as(u8, 0), store.limit);
    store.out = null;
    sweep.onClaimed(.{ .rows = 0, .full = true }, 2 * interval_ns, 100);
    try testing.expectEqual(@as(u64, 1), sweep.counts.full);
    sweep.tick(2 * interval_ns);
    try testing.expectEqual(@as(u32, 2), store.submits);
    store.out = null;
    sweep.onClaimed(error.StoreFailed, 2 * interval_ns, 100);
    try testing.expectEqual(@as(u32, 0), reads.claiming + reads.claimed + reads.count);
    try testing.expect(!character_reads.isSweepPart(stockpiles_spec.part) and !stockpiles_spec.reads);
}

test "online sweep: a full claim makes the next go at once, and a judging one goes without room" {
    var store: FakeStore(alerts_spec) = .{};
    var reads: FakeReads = .{ .room = 0, .part = .skillqueue };
    var sweep: Sweep(FakeStore(alerts_spec), FakeReads) = undefined;
    sweep.init(&store, &reads, 1);
    sweep.tick(1 + interval_ns);
    // No room: the claim judges and claims none.
    try testing.expectEqual(@as(u32, 1), store.submits);
    try testing.expectEqual(@as(u8, 0), store.limit);
    store.out = null;
    sweep.onClaimed(.{ .rows = 0, .full = true }, 2 * interval_ns, 100);
    try testing.expectEqual(@as(u64, 1), sweep.counts.full);
    reads.room = 2;
    sweep.tick(2 * interval_ns);
    try testing.expectEqual(@as(u32, 2), store.submits);
    store.out.?[0] = .{ .character_id = 21, .user_id = 3 };
    store.out = null;
    sweep.onClaimed(.{ .rows = 1, .full = false }, 2 * interval_ns, 100);
    try testing.expectEqualSlices(u32, &.{21}, reads.started[0..reads.count]);
    // Not full: the next waits an interval.
    sweep.tick(3 * interval_ns - 1);
    try testing.expectEqual(@as(u32, 2), store.submits);
    sweep.tick(3 * interval_ns);
    try testing.expectEqual(@as(u32, 3), store.submits);
}
