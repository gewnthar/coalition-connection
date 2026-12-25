//! The store of prices and cost indexes (roadmap core 83): runs the price read's jobs on
//! Postgres, one statement each (src/esi/industry.zig holds them).
//!
//! Inputs:
//!   The read's jobs; the driver's frames; rows read back (untrusted, checked).
//!
//! Outputs:
//!   Driver jobs, and each one's result through `onDone`.

const std = @import("std");
const assert = std.debug.assert;
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const industry = @import("industry.zig");
const route = @import("route.zig");

const Kind = industry.Kind;

/// The tag the store's jobs carry: below 16 bits, and none of the other stores'.
pub const job_tag: u64 = 0x1d58;

comptime {
    assert(job_tag < 1 << 16);
    assert(job_tag != @import("names_store.zig").job_tag);
    assert(job_tag != @import("affiliation_store.zig").job_tag);
    assert(job_tag != @import("../sde/store.zig").job_tag);
    assert(job_tag != @import("../tokens/sweep.zig").job_tag);
    assert(job_tag != @import("../mail/sender.zig").job_tag);
    assert(job_tag != @import("online_sweep.zig").online_spec.job_tag);
    assert(job_tag != @import("online_sweep.zig").alerts_spec.job_tag);
    assert(job_tag != @import("../alerts/hook_sweep.zig").job_tag);
    assert(job_tag != @import("../alerts/mail_sweep.zig").job_tag);
    assert(!@import("character_reads_store.zig").isJobTag(job_tag));
}

pub const Error = query.Error || error{
    /// A row read back isn't a kind, an ETag and a fetch within bounds, or the counts
    /// aren't the batch's.
    RowInvalid,
    /// A read returned more rows than it may.
    RowsTooMany,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

pub const StoreError = error{StoreFailed};

/// What one kind holds: its ETag (empty for none) and the fetch number its next answer
/// is stored under.
pub const Stored = struct {
    etag: [route.etag_size_max]u8 = undefined,
    etag_len: u32 = 0,
    next_fetch: u64 = 0,

    pub fn etagSlice(stored: *const Stored) ?[]const u8 {
        assert(stored.etag_len <= stored.etag.len);
        assert(stored.next_fetch <= std.math.maxInt(i64));
        return if (stored.etag_len == 0) null else stored.etag[0..stored.etag_len];
    }
};

pub const Job = union(enum) {
    /// Reads each kind's ETag and next fetch into the array, by `Kind`.
    state: *[industry.kind_count]Stored,
    batch: Batch,
};

pub const Batch = struct {
    kind: Kind,
    rows: []const industry.Row,
    fetch: u64,
    /// The answer's ETag, stored with the last batch.
    etag: ?[]const u8,
    /// The answer's row count.
    total: u32,
    last: bool,
};

/// Generic over `Storage`: the driver, or a test's stand-in with `stopping` and `submit`.
pub fn Store(comptime Storage: type) type {
    return struct {
        const Self = @This();

        storage: *Storage,
        job: ?Job,
        query: query.Query,
        rows: u32,
        failure: ?Error,
        sqlstate: ?[5]u8,
        ids: [industry.column_size_max]u8,
        firsts: [industry.column_size_max]u8,
        seconds: [industry.column_size_max]u8,

        pub fn init(self: *Self, storage: *Storage) void {
            self.storage = storage;
            self.job = null;
            self.rows = 0;
            self.failure = null;
            self.sqlstate = null;
            assert(!storage.stopping);
            assert(@intFromPtr(self.storage) == @intFromPtr(storage));
        }

        /// Hands `job` to the driver, or refuses it while one is out or the driver can't
        /// take it.
        pub fn submit(self: *Self, job: Job, now: u64) error{Busy}!void {
            assert(job != .batch or (job.batch.rows.len >= 1 and job.batch.rows.len <= industry.batch_rows_max));
            assert(job != .batch or job.batch.fetch >= 1);
            if (self.job != null or self.storage.stopping) return error.Busy;
            self.rows = 0;
            self.failure = null;
            self.sqlstate = null;
            self.job = job;
            self.storage.submit(job_tag, .{ .context = self, .start = start, .receive = receive }, now) catch {
                self.job = null;
                return error.Busy;
            };
        }

        /// The driver ended the job under `job_tag`: its row count, or why it failed.
        pub fn onDone(self: *Self, done: driver.Done) StoreError!u32 {
            assert(done.tag == job_tag);
            assert(self.job != null);
            self.job = null;
            done.result catch |err| {
                if (err == error.ExchangeFailed) {
                    if (self.sqlstate) |state| {
                        std.log.warn("price store: refused, SQLSTATE {s}", .{&state});
                    } else std.log.warn("price store: {t}", .{self.failure.?});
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
            assert(self.rows == 0);
            switch (self.job.?) {
                .state => return query.startExtended(writer, industry.State, &.{}),
                .batch => |batch| {
                    const lengths = industry.writeColumns(batch.rows, &self.ids, &self.firsts, &self.seconds);
                    const parameters: industry.StorePrices.Parameters = .{
                        .{ .text = self.ids[0..lengths[0]] },
                        .{ .text = self.firsts[0..lengths[1]] },
                        .{ .text = self.seconds[0..lengths[2]] },
                        .{ .int8 = @intCast(batch.fetch) },
                        if (batch.etag) |etag| .{ .text = etag } else null,
                        .{ .int4 = @intCast(batch.total) },
                        .{ .bool = batch.last },
                    };
                    return switch (batch.kind) {
                        .prices => query.startExtended(writer, industry.StorePrices, &parameters),
                        .systems => query.startExtended(writer, industry.StoreSystems, &parameters),
                    };
                },
            }
        }

        fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.job != null);
            assert(self.rows <= industry.kind_count);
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
                    if (self.rows != 1 and self.job.? == .batch) return self.fail(error.RowInvalid);
                    if (self.rows != industry.kind_count and self.job.? == .state) return self.fail(error.RowInvalid);
                    return .{ .done = outcome.status };
                },
            }
        }

        fn takeRow(self: *Self, row: *query.Row) Error!void {
            assert(self.job != null);
            assert(self.rows <= industry.kind_count);
            switch (self.job.?) {
                .state => |states| try takeState(states, self.rows, row),
                .batch => |batch| {
                    if (self.rows == 1) return error.RowsTooMany;
                    try takeCounts(batch, row);
                },
            }
            self.rows += 1;
        }

        fn fail(self: *Self, err: Error) error{ExchangeFailed} {
            assert(self.failure == null);
            assert(self.job != null);
            self.failure = err;
            return error.ExchangeFailed;
        }
    };
}

/// One kind's row of `State`: its name, its ETag or NULL, its next fetch.
fn takeState(states: *[industry.kind_count]Stored, at: u32, row: *query.Row) Error!void {
    assert(row.columns == 3);
    assert(at <= industry.kind_count);
    if (at == industry.kind_count) return error.RowsTooMany;
    const name = (try row.field()) orelse return error.RowInvalid;
    const kind = std.meta.stringToEnum(Kind, name) orelse return error.RowInvalid;
    const stored = &states[@backingInt(kind)];
    // The read resets every kind before the job: a kind read twice is refused.
    if (stored.next_fetch != 0) return error.RowInvalid;
    stored.etag_len = 0;
    if (try row.field()) |etag| {
        if (!route.etagValid(etag)) return error.RowInvalid;
        @memcpy(stored.etag[0..etag.len], etag);
        stored.etag_len = @intCast(etag.len);
    }
    const fetch_bytes = (try row.field()) orelse return error.RowInvalid;
    const fetch = query.decodeInt(i64, fetch_bytes) catch return error.RowInvalid;
    if (fetch < 1) return error.RowInvalid;
    stored.next_fetch = @intCast(fetch);
}

/// A batch's one row: rows inserted, rows deleted, and whether the read was noted. Only
/// the last batch deletes or notes.
fn takeCounts(batch: Batch, row: *query.Row) Error!void {
    assert(row.columns == 3);
    assert(batch.rows.len >= 1);
    var counts: [3]i64 = undefined;
    for (&counts) |*count| {
        const bytes = (try row.field()) orelse return error.RowInvalid;
        count.* = query.decodeInt(i64, bytes) catch return error.RowInvalid;
    }
    if (counts[0] != batch.rows.len or counts[1] < 0) return error.RowInvalid;
    if (counts[2] != @intFromBool(batch.last)) return error.RowInvalid;
    if (!batch.last and counts[1] != 0) return error.RowInvalid;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const Backend = @import("../tokens/test_backend.zig").Backend;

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

const Run = struct {
    storage: TestStorage = .{},
    store: Store(TestStorage) = undefined,
    buffer: [128 * 1024]u8 = undefined,
    writer: wire.Writer = undefined,

    fn begin(run: *Run, job: Job) !void {
        try run.store.submit(job, 1);
        const exchange = run.storage.exchange.?;
        run.writer = .init(&run.buffer);
        try exchange.start(exchange.context, &run.writer);
    }

    fn feed(run: *Run, backend: *const Backend) error{ExchangeFailed}!driver.Exchange.Step {
        const exchange = run.storage.exchange.?;
        return backend.feed(exchange.context, exchange.receive, &run.writer);
    }

    fn done(run: *Run, result: driver.JobError!void) StoreError!u32 {
        run.storage.exchange = null;
        return run.store.onDone(.{ .tag = job_tag, .result = result });
    }
};

const static = struct {
    var run: Run = .{};
};

fn written(run: *const Run, text: []const u8) bool {
    return std.mem.find(u8, run.writer.written(), text) != null;
}

fn countsRow(backend: *Backend, values: [3]i64) void {
    var body: [2 + 3 * 12]u8 = undefined;
    std.mem.writeInt(i16, body[0..2], 3, .big);
    for (values, 0..) |value, at| {
        std.mem.writeInt(i32, body[2 + at * 12 ..][0..4], 8, .big);
        std.mem.writeInt(i64, body[6 + at * 12 ..][0..8], value, .big);
    }
    backend.message('D', &body);
}

/// A `State` row: a name, an ETag or NULL, and a fetch, in binary.
fn stateRow(backend: *Backend, name: []const u8, etag: ?[]const u8, fetch: i64) void {
    assert(name.len <= 64);
    assert(etag == null or etag.?.len <= 128);
    var body: [256]u8 = undefined;
    var at: usize = 2;
    std.mem.writeInt(i16, body[0..2], 3, .big);
    std.mem.writeInt(i32, body[at..][0..4], @intCast(name.len), .big);
    @memcpy(body[at + 4 ..][0..name.len], name);
    at += 4 + name.len;
    if (etag) |text| {
        std.mem.writeInt(i32, body[at..][0..4], @intCast(text.len), .big);
        @memcpy(body[at + 4 ..][0..text.len], text);
        at += 4 + text.len;
    } else {
        std.mem.writeInt(i32, body[at..][0..4], -1, .big);
        at += 4;
    }
    std.mem.writeInt(i32, body[at..][0..4], 8, .big);
    std.mem.writeInt(i64, body[at + 4 ..][0..8], fetch, .big);
    backend.message('D', body[0 .. at + 12]);
}

const counts_head = [_]i32{ @backingInt(query.Type.int8), @backingInt(query.Type.int8), @backingInt(query.Type.int8) };
const state_head = [_]i32{ @backingInt(query.Type.text), @backingInt(query.Type.text), @backingInt(query.Type.int8) };

test "price store: the state gives each kind its ETag and next fetch, and refuses a stranger" {
    const run = &static.run;
    run.* = .{};
    run.store.init(&run.storage);
    var states: [industry.kind_count]Stored = @splat(.{});
    try run.begin(.{ .state = &states });
    try testing.expect(written(run, "LEFT JOIN industry_reads r ON r.name = k.name"));
    var backend: Backend = .{};
    backend.head(&state_head);
    stateRow(&backend, "systems", null, 1);
    stateRow(&backend, "prices", "\"abc\"", 8);
    backend.end("SELECT 2\x00");
    _ = try run.feed(&backend);
    try testing.expectEqual(@as(u32, 2), try run.done({}));
    try testing.expectEqualStrings("\"abc\"", states[0].etagSlice().?);
    try testing.expectEqual(@as(u64, 8), states[0].next_fetch);
    try testing.expectEqual(@as(?[]const u8, null), states[1].etagSlice());
    try testing.expectEqual(@as(u64, 1), states[1].next_fetch);
    const bad = [_]struct { name: []const u8, etag: ?[]const u8, fetch: i64 }{
        .{ .name = "wallets", .etag = null, .fetch = 1 },
        .{ .name = "prices", .etag = "a b", .fetch = 1 },
        .{ .name = "prices", .etag = null, .fetch = 0 },
    };
    for (bad) |case| {
        states = @splat(.{});
        try run.begin(.{ .state = &states });
        backend = .{};
        backend.head(&state_head);
        stateRow(&backend, case.name, case.etag, case.fetch);
        try testing.expectError(error.ExchangeFailed, run.feed(&backend));
        try testing.expectEqual(error.RowInvalid, run.store.failure.?);
        try testing.expectError(error.StoreFailed, run.done(error.ExchangeFailed));
    }
}

test "price store: a batch writes its columns, fetch and flag, and checks the counts" {
    const run = &static.run;
    run.* = .{};
    run.store.init(&run.storage);
    const rows = [_]industry.Row{ .{ .id = 34, .first = 12.5 }, .{ .id = 35, .second = 1 } };
    const batch: Batch = .{ .kind = .prices, .rows = &rows, .fetch = 9, .etag = "\"e\"", .total = 2, .last = true };
    try run.begin(.{ .batch = batch });
    try testing.expect(written(run, "34\x1f35"));
    try testing.expect(written(run, "1.25e1\x1f"));
    try testing.expect(written(run, "INSERT INTO eve_prices"));
    var backend: Backend = .{};
    backend.head(&counts_head);
    countsRow(&backend, .{ 2, 7, 1 });
    backend.end("SELECT 1\x00");
    _ = try run.feed(&backend);
    try testing.expectEqual(@as(u32, 1), try run.done({}));
    // Not the last: nothing may be deleted or noted.
    var middle = batch;
    middle.last = false;
    middle.kind = .systems;
    try run.begin(.{ .batch = middle });
    try testing.expect(written(run, "INSERT INTO eve_cost_indexes"));
    backend = .{};
    backend.head(&counts_head);
    countsRow(&backend, .{ 2, 1, 0 });
    try testing.expectError(error.ExchangeFailed, run.feed(&backend));
    try testing.expectError(error.StoreFailed, run.done(error.ExchangeFailed));
    // Nor may a batch that isn't the last note the read.
    try run.begin(.{ .batch = middle });
    backend = .{};
    backend.head(&counts_head);
    countsRow(&backend, .{ 2, 0, 1 });
    try testing.expectError(error.ExchangeFailed, run.feed(&backend));
    try testing.expectError(error.StoreFailed, run.done(error.ExchangeFailed));
    // A count that isn't the batch's is refused.
    try run.begin(.{ .batch = batch });
    backend = .{};
    backend.head(&counts_head);
    countsRow(&backend, .{ 1, 0, 1 });
    try testing.expectError(error.ExchangeFailed, run.feed(&backend));
    try testing.expectError(error.StoreFailed, run.done(error.ExchangeFailed));
}
