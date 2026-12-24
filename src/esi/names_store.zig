//! The name sweep's store on Postgres (roadmap core 59): runs each job the sweep
//! (src/esi/names_sweep.zig) gives it as one statement on the driver.
//!
//! Job:
//!   A read runs `DueBatch` and copies each ID into the sweep's batch; a store runs `Store`
//!   with the answer's three columns written as text; a postpone runs `Defer`.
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
//!   names_ids_max rows per read.

const std = @import("std");
const assert = std.debug.assert;
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const names = @import("names.zig");
const sweep = @import("names_sweep.zig");

const ids_max = names.ids_max;

/// The tag the store's jobs carry: below 16 bits, so never one of the login's, and none
/// of the other sweeps'.
pub const job_tag: u64 = 0x4a3f;

comptime {
    assert(job_tag < 1 << 16);
    assert(job_tag != @import("affiliation_store.zig").job_tag);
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
        ids_text: [names.ids_text_size_max]u8,
        categories_text: [names.categories_text_size_max]u8,
        names_text: [names.names_text_size_max]u8,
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
                        std.log.warn("name store: refused, SQLSTATE {s}", .{&state});
                    } else std.log.warn("name store: {t}", .{self.failure.?});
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
                .read => return query.startExtended(writer, names.DueBatch, &.{}),
                .store => |answer| {
                    // The answer's Expires is not used: a name is read again `names.due_s` on.
                    const list = answer.items;
                    assert(list.len >= 1 and list.len <= ids_max);
                    const lengths = names.writeColumns(&self.ids_text, &self.categories_text, &self.names_text, list);
                    const parameters: names.Store.Parameters = .{
                        .{ .text = self.ids_text[0..lengths[0]] },
                        .{ .text = self.categories_text[0..lengths[1]] },
                        .{ .text = self.names_text[0..lengths[2]] },
                    };
                    return query.startExtended(writer, names.Store, &parameters);
                },
                .postpone => |ids| {
                    const length = names.writeIds(&self.ids_text, ids);
                    const parameters: names.Defer.Parameters = .{.{ .text = self.ids_text[0..length] }};
                    return query.startExtended(writer, names.Defer, &parameters);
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
            if (value < 1 or value > names.id_max) return error.RowInvalid;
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
    buffer: [64 * 1024]u8 = undefined,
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

const static = struct {
    var run: Run = .{};
    var batch: [ids_max]u32 = undefined;
};

fn written(run: *const Run, text: []const u8) bool {
    return std.mem.find(u8, run.writer.written(), text) != null;
}

test "name store: a read copies each due ID into the batch, and refuses one outside ESI's" {
    const run = &static.run;
    run.* = .{};
    run.store.init(&run.storage);
    try run.begin(.{ .read = &static.batch });
    try testing.expect(written(run, "FROM eve_names WHERE due_at <= now()"));
    var backend: Backend = .{};
    backend.head(&.{@backingInt(query.Type.int8)});
    backend.idRow(30000142);
    backend.idRow(3300);
    backend.end("SELECT 2\x00");
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&backend));
    try testing.expectEqual(@as(u32, 2), try run.done({}));
    try testing.expectEqualSlices(u32, &.{ 30000142, 3300 }, static.batch[0..2]);
    for ([_]i64{ 0, names.id_max + 1 }) |bad| {
        try run.begin(.{ .read = &static.batch });
        var refused: Backend = .{};
        refused.head(&.{@backingInt(query.Type.int8)});
        refused.idRow(bad);
        try testing.expectError(error.ExchangeFailed, run.feed(&refused));
        try testing.expectEqual(@as(?Error, error.RowInvalid), run.store.failure);
        try testing.expectError(error.StoreFailed, run.done(error.ExchangeFailed));
    }
    try testing.expectEqual(@as(u64, 2), run.store.failed_total);
}

test "name store: an answer goes as three columns, and a postpone as its IDs" {
    const run = &static.run;
    run.* = .{};
    run.store.init(&run.storage);
    var list: [2]names.Name = undefined;
    list[0] = .{ .id = 30000142, .category = .solar_system, .len = 4, .bytes = undefined };
    @memcpy(list[0].bytes[0..4], "Jita");
    list[1] = .{ .id = 3300, .category = .inventory_type, .len = 7, .bytes = undefined };
    @memcpy(list[1].bytes[0..7], "Gunnery");
    try run.begin(.{ .store = .{ .items = &list, .expires = null } });
    try testing.expect(written(run, "ON CONFLICT (id)"));
    try testing.expect(written(run, "30000142,3300"));
    try testing.expect(written(run, "solar_system,inventory_type"));
    try testing.expect(written(run, "Jita\x1fGunnery"));
    var backend: Backend = .{};
    backend.message('1', "");
    backend.message('2', "");
    backend.message('n', "");
    backend.end("INSERT 0 2\x00");
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try run.feed(&backend));
    try testing.expectEqual(@as(u32, 0), try run.done({}));
    try run.begin(.{ .postpone = &.{ 11, 12 } });
    try testing.expect(written(run, "86400 seconds"));
    try testing.expect(written(run, "11,12"));
    try testing.expectError(error.StoreFailed, run.done(error.ConnectionLost));
}

test "name store: busy while a job is out, while stopping, or with the line full" {
    const run = &static.run;
    run.* = .{};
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
