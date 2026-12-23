//! The affiliation sweep's store on Postgres (roadmap core 26): runs each job the sweep
//! (src/esi/affiliation_sweep.zig) gives it as one statement on the driver.
//!
//! Job:
//!   A read runs `DueBatch` and copies each character ID into the sweep's batch; a store
//!   runs `Store` with the answer's four lists written as text; a postpone runs `Defer`.
//!   One job at a time, under `job_tag`; a job the driver can't take now is refused with
//!   `error.Busy`, and the sweep tries again later.
//!
//! Inputs:
//!   The sweep's jobs; the driver's frames; rows read back (untrusted, parsed with named
//!   errors).
//!
//! Outputs:
//!   Driver jobs; each job's result, through `onDone`.
//!
//! Limits (src/constants.zig):
//!   esi_affiliation_ids_max rows per read.

const std = @import("std");
const assert = std.debug.assert;
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const affiliation = @import("affiliation.zig");
const sweep = @import("affiliation_sweep.zig");

const ids_max = affiliation.ids_max;
const text_size = affiliation.ids_text_size_max;

/// The tag the store's jobs carry: below 16 bits, so never one of the login's, and none
/// of the other sweeps'.
pub const job_tag: u64 = 0xaf12;

comptime {
    assert(job_tag < 1 << 16);
    assert(job_tag != @import("../tokens/sweep.zig").job_tag);
    assert(job_tag != @import("../mail/sender.zig").job_tag);
}

pub const Error = query.Error || error{
    /// A row held no ID, or one outside 1 to 2^31 - 1.
    RowInvalid,
    /// A read returned more rows than its LIMIT.
    RowsTooMany,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

/// Generic over `Storage`: the driver, or a test's stand-in with its `stopping` and
/// `submit`.
pub fn Store(comptime Storage: type) type {
    return struct {
        const Self = @This();

        storage: *Storage,
        job: ?sweep.Job,
        query: query.Query,
        rows: u32,
        failure: ?Error,
        sqlstate: ?[5]u8,
        texts: [4][text_size]u8,
        failed_total: u64,

        pub fn init(self: *Self, storage: *Storage) void {
            self.storage = storage;
            self.job = null;
            self.rows = 0;
            self.failure = null;
            self.sqlstate = null;
            self.failed_total = 0;
            assert(!storage.stopping);
            assert(@intFromPtr(self.storage) == @intFromPtr(storage));
        }

        /// Hands `job` to the driver, or refuses it while one is out or the driver can't
        /// take it.
        pub fn submit(self: *Self, job: sweep.Job, now: u64) error{Busy}!void {
            assert(self.rows <= ids_max);
            if (self.job != null or self.storage.stopping) return error.Busy;
            self.rows = 0;
            self.failure = null;
            self.sqlstate = null;
            self.job = job;
            self.storage.submit(job_tag, .{ .context = self, .start = start, .receive = receive }, now) catch {
                self.job = null;
                return error.Busy;
            };
            assert(!self.storage.stopping);
        }

        /// The driver ended the job under `job_tag`: its row count, or why it failed.
        pub fn onDone(self: *Self, done: driver.Done) sweep.StoreError!u32 {
            assert(done.tag == job_tag);
            assert(self.job != null);
            self.job = null;
            done.result catch |err| {
                self.failed_total += 1;
                if (err == error.ExchangeFailed) {
                    if (self.sqlstate) |state| {
                        std.log.warn("affiliation store: refused, SQLSTATE {s}", .{&state});
                    } else std.log.warn("affiliation store: {t}", .{self.failure.?});
                }
                return error.StoreFailed;
            };
            assert(self.failure == null);
            return self.rows;
        }

        fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.rows == 0);
            self.query = self.startQuery(writer) catch |err| return self.fail(err);
            assert(writer.written().len > 0);
        }

        fn startQuery(self: *Self, writer: *wire.Writer) Error!query.Query {
            assert(self.job != null);
            switch (self.job.?) {
                .read => return query.startExtended(writer, affiliation.DueBatch, &.{}),
                .store => |answer| {
                    const list = answer.affiliations;
                    assert(list.len >= 1 and list.len <= ids_max);
                    var parameters: affiliation.Store.Parameters = undefined;
                    inline for (.{ "character_id", "corporation_id", "alliance_id", "faction_id" }, 0..) |name, column| {
                        const length = affiliation.writeColumn(&self.texts[column], list, name);
                        parameters[column] = .{ .text = self.texts[column][0..length] };
                    }
                    parameters[4] = if (answer.expires) |at| .{ .int8 = at } else null;
                    return query.startExtended(writer, affiliation.Store, &parameters);
                },
                .postpone => |ids| {
                    const length = affiliation.writeList(&self.texts[0], ids);
                    const parameters: affiliation.Defer.Parameters = .{.{ .text = self.texts[0][0..length] }};
                    return query.startExtended(writer, affiliation.Defer, &parameters);
                },
            }
        }

        fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.job != null);
            assert(self.rows <= ids_max);
            // Each job is one statement: nothing more is written after `start`.
            _ = writer;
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
            const batch = switch (self.job.?) {
                .read => |batch| batch,
                .store, .postpone => return error.RowsTooMany,
            };
            assert(row.columns == 1);
            if (self.rows == ids_max) return error.RowsTooMany;
            const bytes = (try row.field()) orelse return error.RowInvalid;
            const value = query.decodeInt(i64, bytes) catch return error.RowInvalid;
            if (value < 1 or value > affiliation.id_max) return error.RowInvalid;
            batch[self.rows] = @intCast(value);
            self.rows += 1;
            assert(self.rows <= ids_max);
        }

        fn fail(self: *Self, err: Error) error{ExchangeFailed} {
            assert(self.failure == null);
            assert(self.job != null);
            self.failure = err;
            return error.ExchangeFailed;
        }
    };
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const Backend = @import("../tokens/test_backend.zig").Backend;

/// Takes the one job a test's store submits, or refuses it as a full line.
const TestStorage = struct {
    stopping: bool = false,
    full: bool = false,
    exchange: ?driver.Exchange = null,

    pub fn submit(self: *TestStorage, tag: u64, exchange: driver.Exchange, now: u64) driver.SubmitError!void {
        assert(tag == job_tag and now > 0);
        if (self.full) return error.QueueFull;
        assert(self.exchange == null);
        self.exchange = exchange;
    }
};

const TestStore = Store(TestStorage);

const Run = struct {
    storage: TestStorage = .{},
    store: TestStore = undefined,
    buffer: [32 * 1024]u8 = undefined,
    writer: wire.Writer = undefined,

    fn begin(run: *Run, job: sweep.Job) !void {
        try run.store.submit(job, 1);
        const exchange = run.storage.exchange.?;
        run.writer = .init(&run.buffer);
        try exchange.start(exchange.context, &run.writer);
    }

    fn feed(run: *Run, backend: *const Backend) error{ExchangeFailed}!driver.Exchange.Step {
        const exchange = run.storage.exchange.?;
        return backend.feed(exchange.context, exchange.receive, &run.writer);
    }

    fn done(run: *Run, result: driver.JobError!void) sweep.StoreError!u32 {
        run.storage.exchange = null;
        return run.store.onDone(.{ .tag = job_tag, .result = result });
    }
};

fn written(run: *const Run, text: []const u8) bool {
    return std.mem.find(u8, run.writer.written(), text) != null;
}

fn writeAnswer(backend: *Backend, tag: []const u8) void {
    backend.message('1', "");
    backend.message('2', "");
    backend.message('n', "");
    backend.end(tag);
}

test "affiliation store: a read copies each due character into the batch" {
    var run: Run = .{};
    run.store.init(&run.storage);
    var batch: [ids_max]u32 = undefined;
    try run.begin(.{ .read = &batch });
    try testing.expect(written(&run, "ORDER BY affiliation_due_at"));
    var backend: Backend = .{};
    backend.head(&.{@backingInt(query.Type.int8)});
    backend.idRow(30);
    backend.idRow(10);
    backend.end("SELECT 2\x00");
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&backend));
    try testing.expectEqual(@as(u32, 2), try run.done({}));
    try testing.expectEqualSlices(u32, &.{ 30, 10 }, batch[0..2]);
}

test "affiliation store: a row outside ESI's IDs fails the read" {
    var run: Run = .{};
    run.store.init(&run.storage);
    var batch: [ids_max]u32 = undefined;
    for ([_]i64{ 0, affiliation.id_max + 1 }) |bad| {
        try run.begin(.{ .read = &batch });
        var backend: Backend = .{};
        backend.head(&.{@backingInt(query.Type.int8)});
        backend.idRow(bad);
        try testing.expectError(error.ExchangeFailed, run.feed(&backend));
        try testing.expectEqual(@as(?Error, error.RowInvalid), run.store.failure);
        try testing.expectError(error.StoreFailed, run.done(error.ExchangeFailed));
    }
    try testing.expectEqual(@as(u64, 2), run.store.failed_total);
}

test "affiliation store: an answer goes as four lists and its Expires" {
    var run: Run = .{};
    run.store.init(&run.storage);
    const list = [_]affiliation.Affiliation{
        .{ .character_id = 5, .corporation_id = 6, .faction_id = 9 },
        .{ .character_id = 7, .corporation_id = 8, .alliance_id = 3 },
    };
    try run.begin(.{ .store = .{ .affiliations = &list, .expires = 1_800_000_000 } });
    try testing.expect(written(&run, "IS DISTINCT FROM"));
    try testing.expect(written(&run, "5,7"));
    try testing.expect(written(&run, "6,8"));
    try testing.expect(written(&run, ",3"));
    try testing.expect(written(&run, "9,"));
    var expires: [8]u8 = undefined;
    std.mem.writeInt(i64, &expires, 1_800_000_000, .big);
    try testing.expect(written(&run, &expires));
    var backend: Backend = .{};
    writeAnswer(&backend, "UPDATE 2\x00");
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&backend));
    try testing.expectEqual(@as(u32, 0), try run.done({}));
}

test "affiliation store: a postpone names its characters, and a refusal is kept by SQLSTATE" {
    var run: Run = .{};
    run.store.init(&run.storage);
    try run.begin(.{ .postpone = &.{ 11, 12 } });
    try testing.expect(written(&run, "86400 seconds"));
    try testing.expect(written(&run, "11,12"));
    var backend: Backend = .{};
    backend.message('1', "");
    backend.message('2', "");
    backend.message('n', "");
    backend.message('E', "SERROR\x00C57014\x00Mcanceled\x00\x00");
    backend.message('Z', "I");
    try testing.expectError(error.ExchangeFailed, run.feed(&backend));
    try testing.expectEqualSlices(u8, "57014", &run.store.sqlstate.?);
    try testing.expectError(error.StoreFailed, run.done(error.ExchangeFailed));
}

test "affiliation store: busy while a job is out, while stopping, or with the line full" {
    var run: Run = .{};
    run.store.init(&run.storage);
    try run.begin(.{ .postpone = &.{1} });
    try testing.expectError(error.Busy, run.store.submit(.{ .postpone = &.{2} }, 2));
    try testing.expectError(error.StoreFailed, run.done(error.ConnectionLost));
    run.storage.full = true;
    try testing.expectError(error.Busy, run.store.submit(.{ .postpone = &.{2} }, 3));
    try testing.expect(run.store.job == null);
    run.storage.full = false;
    run.storage.stopping = true;
    try testing.expectError(error.Busy, run.store.submit(.{ .postpone = &.{2} }, 4));
}
