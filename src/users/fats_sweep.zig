//! The fleet records' sweep (roadmap core 93): records past `fats.kept_months` are
//! deleted, as the privacy page says, with the asks, claims and links past their use.
//!
//! Job:
//!   `fleet_sweep_first_wait_ns` after the start and every `fleet_sweep_gap_ns` after, one
//!   job runs `fats.Sweep` at the wall clock's second. A sweep that deleted a whole batch
//!   runs again at the next tick, until one deletes fewer. A failed or refused one is logged
//!   and waits the usual gap. Nothing is held across a restart.
//!
//!   Generic over the storage (`submit(tag, exchange, now)`, `stopping`), whose end is
//!   handed back through `onDone`, so the tests drive the same code.
//!
//! Limits (src/constants.zig): fleet_sweep_gap_ns, fleet_sweep_first_wait_ns.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const driver = @import("../pg/driver.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const fats = @import("fats.zig");

pub const gap_ns = constants.fleet_sweep_gap_ns;
pub const first_wait_ns = constants.fleet_sweep_first_wait_ns;
/// The tag the sweep's jobs carry: below 16 bits, so never one of the login's.
pub const job_tag: u64 = 0x1f47;

comptime {
    assert(job_tag < 1 << 16);
    assert(gap_ns > 0 and first_wait_ns > 0);
}

/// One run of `fats.Sweep`: its count of records deleted once it ends well.
pub const Job = struct {
    wall: i64 = 0,
    query: query.Query = undefined,
    deleted: ?i64 = null,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    pub fn exchange(job: *Job) driver.Exchange {
        assert(!job.done and job.deleted == null);
        assert(job.wall > 0);
        return .{ .context = job, .start = start, .receive = receive };
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done);
        job.query = query.startExtended(writer, fats.Sweep, &.{.{ .int8 = job.wall }}) catch |err| return job.fail(err);
        assert(writer.written().len > 0);
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.failure == null);
        _ = writer;
        const step = job.query.receive(frame) catch |err| return job.fail(err);
        switch (step) {
            .pending => return .pending,
            .row => |row| {
                var fields = row;
                if (job.deleted != null) return job.fail(error.ValueInvalid);
                const bytes = (fields.field() catch |err| return job.fail(err)) orelse return job.fail(error.ValueInvalid);
                const count = query.decodeInt(i64, bytes) catch |err| return job.fail(err);
                if (count < 0 or count > fats.sweep_batch_max) return job.fail(error.ValueInvalid);
                job.deleted = count;
                return .pending;
            },
            .done => |outcome| {
                assert(job.deleted == null or job.deleted.? >= 0);
                job.done = true;
                job.sqlstate = outcome.sqlstate;
                return .{ .done = outcome.status };
            },
        }
    }

    fn fail(job: *Job, err: Error) error{ExchangeFailed} {
        assert(job.failure == null);
        assert(!job.done);
        job.failure = err;
        job.done = true;
        return error.ExchangeFailed;
    }
};

pub const Error = query.Error || query.DecodeError || error{
    /// A second row, or a count outside 0 to `fats.sweep_batch_max`.
    ValueInvalid,
};

pub const Counts = struct { runs: u64 = 0, deleted: u64 = 0, failures: u64 = 0 };

pub fn Sweeper(comptime Storage: type) type {
    return struct {
        const Self = @This();

        storage: *Storage,
        out: bool,
        due_ns: u64,
        job: Job,
        counts: Counts,

        pub fn init(self: *Self, storage: *Storage, now: u64) void {
            self.* = .{ .storage = storage, .out = false, .due_ns = now + first_wait_ns, .job = .{}, .counts = .{} };
            assert(!self.out);
            assert(self.due_ns > now);
        }

        /// Starts a sweep at Unix second `wall` when one is due and none is out.
        pub fn tick(self: *Self, now: u64, wall: i64) void {
            assert(self.due_ns <= now + @max(gap_ns, first_wait_ns) or self.out);
            if (self.out or now < self.due_ns or self.storage.stopping) return;
            assert(wall > 0);
            self.job = .{ .wall = wall };
            self.storage.submit(job_tag, self.job.exchange(), now) catch {
                // The driver's line is full: sweep again after the gap.
                self.due_ns = now + gap_ns;
                return;
            };
            self.out = true;
        }

        /// The driver ended the sweep: again at once after a whole batch, else after the gap.
        pub fn onDone(self: *Self, done: driver.Done, now: u64) void {
            assert(done.tag == job_tag);
            assert(self.out);
            self.out = false;
            self.due_ns = now + gap_ns;
            const ended_well = if (done.result) |_| self.job.done and self.job.failure == null and self.job.sqlstate == null else |_| false;
            const deleted = self.job.deleted orelse 0;
            if (!ended_well or self.job.deleted == null) {
                self.counts.failures += 1;
                if (self.job.sqlstate) |state| {
                    std.log.warn("fleet sweep: refused, SQLSTATE {s}", .{&state});
                } else std.log.warn("fleet sweep: the sweep didn't end well", .{});
                return;
            }
            self.counts.runs += 1;
            self.counts.deleted += @intCast(deleted);
            if (deleted == fats.sweep_batch_max) self.due_ns = now;
        }
    };
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const Backend = @import("../tokens/test_backend.zig").Backend;

const TestStorage = struct {
    stopping: bool = false,
    full: bool = false,
    exchange: ?driver.Exchange = null,

    pub fn submit(storage: *TestStorage, tag: u64, exchange: driver.Exchange, now: u64) driver.SubmitError!void {
        assert(tag == job_tag);
        assert(now < std.math.maxInt(u64));
        if (storage.full) return error.QueueFull;
        assert(storage.exchange == null);
        storage.exchange = exchange;
    }
};

test "fleet sweep: waits, runs at the wall clock, again at once after a whole batch, and logs a failure" {
    var storage: TestStorage = .{};
    var sweeper: Sweeper(TestStorage) = undefined;
    sweeper.init(&storage, 1);
    sweeper.tick(first_wait_ns, 1_800_000_000);
    try testing.expect(storage.exchange == null);
    const t0 = 1 + first_wait_ns;
    sweeper.tick(t0, 1_800_000_000);
    try testing.expect(sweeper.out and storage.exchange != null);
    try testing.expectEqual(@as(i64, 1_800_000_000), sweeper.job.wall);
    // A whole batch: due again at once.
    sweeper.job.done = true;
    sweeper.job.deleted = fats.sweep_batch_max;
    storage.exchange = null;
    sweeper.onDone(.{ .tag = job_tag, .result = {} }, t0 + 5);
    try testing.expectEqual(t0 + 5, sweeper.due_ns);
    sweeper.tick(t0 + 5, 1_800_000_005);
    try testing.expect(sweeper.out);
    // Fewer: the usual gap.
    sweeper.job.done = true;
    sweeper.job.deleted = 3;
    storage.exchange = null;
    sweeper.onDone(.{ .tag = job_tag, .result = {} }, t0 + 6);
    try testing.expectEqual(t0 + 6 + gap_ns, sweeper.due_ns);
    try testing.expectEqual(@as(u64, fats.sweep_batch_max + 3), sweeper.counts.deleted);
    // A full driver line waits the gap; a refused sweep counts as a failure.
    storage.full = true;
    sweeper.tick(t0 + 6 + gap_ns, 1_800_100_000);
    try testing.expect(!sweeper.out);
    try testing.expectEqual(t0 + 6 + 2 * gap_ns, sweeper.due_ns);
    storage.full = false;
    sweeper.tick(t0 + 6 + 2 * gap_ns, 1_800_200_000);
    sweeper.job.done = true;
    sweeper.job.sqlstate = "42P01".*;
    storage.exchange = null;
    sweeper.onDone(.{ .tag = job_tag, .result = {} }, t0 + 7 + 2 * gap_ns);
    try testing.expectEqual(@as(u64, 1), sweeper.counts.failures);
    try testing.expectEqual(@as(u64, 2), sweeper.counts.runs);
}
