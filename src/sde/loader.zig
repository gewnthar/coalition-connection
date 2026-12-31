//! The static data loader (roadmap core 70): the loop's side of keeping EVE's static data.
//!
//! Job:
//!   A minute after startup and then once a day, ask latest/ where the current release
//!   is, follow its redirect (only to a path under /tranquility/ on the same host), and
//!   read that release's index with the ETag of the last index fully loaded. Then read
//!   each table's stored version and load, one table at a time, every table whose version
//!   changed, from the file its address redirects to (once, on the same host): one stream
//!   (src/sde/stream.zig) at a time on the outgoing pool, its batches stored one
//!   statement at a time (src/sde/store.zig), the last with the delete of rows the
//!   release doesn't have and the note of the version. A failure ends the look, and the
//!   next comes an hour later; a table left half loaded is loaded whole then.
//!
//! Generic over `Out` (`submitStream(tag, tls.Request) !void`, `nextStreamDone() ?Done`)
//! and `Store` (`submit(store.Job, now) error{Busy}!void`, `busy() bool`), so tests and
//! the simulator drive it with scripted ones and the server with the real ones.
//!
//! Inputs:
//!   The monotonic time; stream completions; store results (`onStored`).
//!
//! Outputs:
//!   Stream requests, store jobs, and log lines: each load, each failure, and each field
//!   the tables list names that a whole table never held.
//!
//! Limits (src/constants.zig):
//!   sde_first_wait_ns, sde_interval_ns, sde_failure_wait_ns.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const tls = @import("../net/tls.zig");
const tables = @import("tables.zig");
const records = @import("records.zig");
const index = @import("index.zig");
const stream_type = @import("stream.zig");
const store = @import("store.zig");

const Table = tables.Table;
const Stream = stream_type.Stream;
pub const first_wait_ns = constants.sde_first_wait_ns;
pub const interval_ns = constants.sde_interval_ns;
pub const failure_wait_ns = constants.sde_failure_wait_ns;

/// The tag the loader's stream carries on the outgoing pool.
pub const stream_tag: u64 = 0x4a51;

pub const request_size_max: u32 = 512 + index.path_size_max + index.token_size_max;

pub const Phase = enum {
    /// Waiting for `next_at`.
    idle,
    /// Reading latest/.
    latest,
    /// Reading the release's own index.
    release,
    /// Reading the stored versions.
    versions,
    /// Loading `table`.
    table,
    /// The look failed: waiting for the stream and the store to end before the next.
    draining,
};

pub const Counts = struct {
    looks: u64 = 0,
    unchanged: u64 = 0,
    tables_loaded: u64 = 0,
    rows_stored: u64 = 0,
    failures: u64 = 0,
};

pub fn Loader(comptime Out: type, comptime Store: type) type {
    return struct {
        const Self = @This();

        out: *Out,
        store: *Store,
        stream: *Stream,
        phase: Phase,
        next_at: u64,
        /// The stream is out on the pool; a store job is out on the driver.
        stream_open: bool,
        job_open: bool,
        /// While loading `table`: its stream ended whole, and its last batch is stored.
        stream_ended: bool,
        last_sent: bool,
        last_stored: bool,
        /// `table`'s address redirected to its file: a second redirect isn't followed.
        redirected: bool,
        table: Table,
        /// The path last asked for, and the index read from one.
        base: index.Path,
        index: index.Index,
        /// The ETag of the last index whose tables all loaded, and of the one now loading.
        etag: index.Token,
        etag_next: index.Token,
        versions: [tables.count]index.Token,
        request: [request_size_max]u8,
        request_len: u32,
        /// Rows in the batch the store has out.
        batch_rows: u32,
        /// `stop` ran: no look and no stream starts again.
        stopped: bool,
        counts: Counts,

        pub fn init(self: *Self, out: *Out, store_job: *Store, stream: *Stream, now: u64) void {
            assert(now > 0);
            self.* = .{
                .out = out,
                .store = store_job,
                .stream = stream,
                .phase = .idle,
                .next_at = now + first_wait_ns,
                .stream_open = false,
                .job_open = false,
                .stream_ended = false,
                .last_sent = false,
                .last_stored = false,
                .redirected = false,
                .table = .types,
                .base = .{},
                .index = .{},
                .etag = .{},
                .etag_next = .{},
                .versions = @splat(.{}),
                .request = undefined,
                .request_len = 0,
                .batch_rows = 0,
                .stopped = false,
                .counts = .{},
            };
            assert(self.next_at > now);
        }

        /// One tick: take the stream's result if it ended, then move the look on.
        pub fn tick(self: *Self, now: u64) void {
            assert(now > 0);
            assert(!self.job_open or self.phase != .idle);
            if (self.out.nextStreamDone()) |done| {
                assert(done.tag == stream_tag);
                assert(self.stream_open);
                self.stream_open = false;
                self.onStreamDone(done.result, now);
            }
            switch (self.phase) {
                .idle => if (now >= self.next_at and !self.stopped) self.startIndex(.latest, index.latest_path, now),
                .versions => if (!self.job_open) self.submitJob(.{ .versions = &self.versions }, now),
                .table => self.storeBatch(now),
                .latest, .release => {},
                .draining => self.drained(now),
            }
        }

        /// Gives the stream up at shutdown, so its worker stops at its next batch, and starts
        /// no look or stream again.
        pub fn stop(self: *Self) void {
            assert(self.phase != .idle or !self.stream_open);
            self.stopped = true;
            if (self.stream_open) self.stream.cancel();
            assert(!self.stream_open or self.stream.state.load(.acquire) == .cancelled);
        }

        /// The store ended the job the loader submitted: rows read or written, or failed.
        pub fn onStored(self: *Self, result: store.StoreError!u32, now: u64) void {
            assert(self.job_open);
            assert(self.phase == .versions or self.phase == .table or self.phase == .draining);
            self.job_open = false;
            const rows = result catch {
                self.fail("storing failed", now);
                return;
            };
            switch (self.phase) {
                .versions => self.startTables(now),
                .table => {
                    // The store answers a batch with one row of counts.
                    if (rows != 1) return self.fail("the store's answer to a batch isn't one row", now);
                    self.counts.rows_stored += self.batch_rows;
                    if (self.last_sent) {
                        self.last_stored = true;
                        self.tableEnded(now);
                    }
                },
                .draining => self.drained(now),
                else => unreachable,
            }
        }

        fn onStreamDone(self: *Self, result: tls.FetchError!u32, now: u64) void {
            assert(!self.stream_open);
            assert(self.phase != .idle and self.phase != .versions);
            if (self.phase == .draining) return self.drained(now);
            _ = result catch |err| {
                if (self.stream.failure) |failure| {
                    std.log.warn("static data: {s} {t}: {t}", .{ self.base.slice(), err, failure });
                }
                return self.fail("the download failed", now);
            };
            switch (self.phase) {
                .latest, .release => self.onIndex(now),
                .table => {
                    const status = self.stream.head.status;
                    if (redirects(status) and !self.redirected) return self.followTable(now);
                    if (status != 200) return self.refused("a table's status isn't 200", now);
                    // A whole body hands its last batch over before the stream ends.
                    assert(self.last_sent or self.stream.batch() != null);
                    self.stream_ended = true;
                    self.tableEnded(now);
                },
                else => unreachable,
            }
        }

        fn onIndex(self: *Self, now: u64) void {
            assert(self.phase == .latest or self.phase == .release);
            const head = &self.stream.head;
            assert(head.status >= 100);
            if (self.phase == .latest and redirects(head.status)) {
                var path: index.Path = .{};
                index.resolve(index.latest_path, head.location[0..head.location_len], &path) catch
                    return self.fail("latest/ redirects outside /tranquility/", now);
                return self.startIndex(.release, path.slice(), now);
            }
            if (head.status == 304 and self.phase == .release) {
                // The index whose tables all loaded is still the one: its ETag stays.
                self.etag_next = self.etag;
                self.counts.unchanged += 1;
                return self.succeed(now);
            }
            if (head.status != 200) return self.refused("the index's status isn't 200", now);
            self.etag_next = head.etag;
            const base = baseOf(self.base.slice());
            index.parse(self.stream.index_text[0..self.stream.index_len], base, &self.index) catch |err| {
                std.log.warn("static data: index {s}: {t}", .{ self.base.slice(), err });
                return self.fail("the index is bad", now);
            };
            self.phase = .versions;
            self.versions = @splat(.{});
            self.submitJob(.{ .versions = &self.versions }, now);
        }

        fn startIndex(self: *Self, phase: Phase, path: []const u8, now: u64) void {
            assert(phase == .latest or phase == .release);
            assert(!self.stream_open and !self.job_open);
            if (phase == .latest) self.counts.looks += 1;
            @memcpy(self.base.bytes[0..path.len], path);
            self.base.len = @intCast(path.len);
            self.phase = phase;
            const etag: ?[]const u8 = if (phase == .release and self.etag.len > 0) self.etag.slice() else null;
            self.startStream(.index, .types, etag, now);
        }

        /// Logs the tables the index lacks, then starts the first table to load.
        fn startTables(self: *Self, now: u64) void {
            assert(self.phase == .versions);
            assert(!self.job_open);
            for (std.enums.values(Table)) |table| {
                if (!self.index.entries[@backingInt(table)].found) {
                    std.log.warn("static data: the index lists no table {s}", .{table.file()});
                }
            }
            self.nextTable(0, now);
        }

        /// Starts the first table from `from` on whose version changed, or ends the look.
        fn nextTable(self: *Self, from: u32, now: u64) void {
            assert(from <= tables.count);
            assert(!self.stream_open and !self.job_open);
            if (self.stopped) return self.fail("the server is stopping", now);
            for (std.enums.values(Table)[from..]) |table| {
                const entry = &self.index.entries[@backingInt(table)];
                if (!entry.found or entry.version.eql(&self.versions[@backingInt(table)])) continue;
                self.phase = .table;
                self.redirected = false;
                self.table = table;
                self.stream_ended = false;
                self.last_sent = false;
                self.last_stored = false;
                @memcpy(self.base.bytes[0..entry.path.len], entry.path.slice());
                self.base.len = entry.path.len;
                self.startStream(.table, table, null, now);
                return;
            }
            self.succeed(now);
        }

        /// Reads the table from the file its address redirects to.
        fn followTable(self: *Self, now: u64) void {
            assert(self.phase == .table and !self.redirected);
            assert(self.stream.records == 0 and !self.last_sent);
            const head = &self.stream.head;
            var path: index.Path = .{};
            index.resolveFile(baseOf(self.base.slice()), head.location[0..head.location_len], &path) catch
                return self.fail("a table redirects outside /tranquility/ and /blobs/", now);
            self.redirected = true;
            self.base = path;
            self.startStream(.table, self.table, null, now);
        }

        /// Hands a waiting batch to the store, then back to the worker.
        fn storeBatch(self: *Self, now: u64) void {
            assert(self.phase == .table);
            if (self.job_open or self.last_sent) return;
            const rows = self.stream.batch() orelse return;
            const last = self.stream.last;
            const entry = &self.index.entries[@backingInt(self.table)];
            assert(entry.found);
            self.submitJob(.{ .batch = .{
                .table = self.table,
                .rows = rows,
                .last = last,
                .release = self.index.release.slice(),
                .version = entry.version.slice(),
            } }, now);
            if (!self.job_open) return;
            self.batch_rows = @intCast(rows.len);
            // The store copied the rows: the worker may refill the batch.
            self.last_sent = last;
            self.stream.taken();
        }

        fn tableEnded(self: *Self, now: u64) void {
            assert(self.phase == .table);
            if (!self.stream_ended or !self.last_stored) return;
            assert(!self.stream_open and !self.job_open);
            const table = self.table;
            for (table.fields()) |field| {
                if (!self.stream.seen.contains(field)) {
                    std.log.warn("static data: no record of {s} has {s}", .{ table.file(), field.names()[0] });
                }
            }
            for (0..self.stream.unknown_activities_len) |at| {
                const name = self.stream.unknownActivity(@intCast(at));
                std.log.warn("static data: skipped blueprint activity {s}, which the app doesn't know", .{name});
            }
            std.log.info("static data: loaded {s}, {d} records, release {s}", .{ table.file(), self.stream.records, self.index.release.slice() });
            self.counts.tables_loaded += 1;
            self.versions[@backingInt(table)] = self.index.entries[@backingInt(table)].version;
            self.nextTable(@backingInt(table) + 1, now);
        }

        fn submitJob(self: *Self, job: store.Job, now: u64) void {
            assert(!self.job_open);
            assert(self.phase == .versions or self.phase == .table);
            self.store.submit(job, now) catch |err| switch (err) {
                // The driver is full: the next tick tries again.
                error.Busy => return,
            };
            self.job_open = true;
        }

        fn startStream(self: *Self, mode: stream_type.Mode, table: Table, etag: ?[]const u8, now: u64) void {
            assert(!self.stream_open);
            assert(self.base.len > 0);
            // A redirect's answer may come after `stop`: it isn't followed.
            if (self.stopped) return self.fail("the server is stopping", now);
            var writer: std.Io.Writer = .fixed(&self.request);
            // The fixed text, the host, the agent, a path and an ETag at their longest.
            comptime assert(("GET  HTTP/1.1\r\nHost: \r\nUser-Agent: \r\nAccept-Encoding: gzip\r\n" ++
                "If-None-Match: \r\nConnection: close\r\n\r\n").len + index.host.len + constants.esi_user_agent.len +
                index.path_size_max + index.token_size_max <= self.request.len);
            assert(self.base.slice().len <= index.path_size_max and (if (etag) |text| text.len else 0) <= index.token_size_max);
            writer.print("GET {s} HTTP/1.1\r\nHost: {s}\r\nUser-Agent: {s}\r\nAccept-Encoding: gzip\r\n", .{
                self.base.slice(), index.host, constants.esi_user_agent,
            }) catch unreachable;
            if (etag) |text| writer.print("If-None-Match: {s}\r\n", .{text}) catch unreachable;
            writer.writeAll("Connection: close\r\n\r\n") catch unreachable;
            self.request_len = @intCast(writer.end);
            self.stream.begin(mode, table, now);
            const request: tls.Request = .{ .host = .sde, .bytes = self.request[0..self.request_len], .response = &.{}, .sink = self.stream.sink() };
            self.out.submitStream(stream_tag, request) catch |err| switch (err) {
                error.PoolFull => return self.fail("the outgoing pool is full", now),
            };
            self.stream_open = true;
        }

        /// Fails the look on an answer the app can't use, naming the path and the status.
        fn refused(self: *Self, reason: []const u8, now: u64) void {
            assert(self.stream.head.status >= 100);
            assert(self.base.len > 0);
            std.log.warn("static data: {s} answered {d}", .{ self.base.slice(), self.stream.head.status });
            self.fail(reason, now);
        }

        fn fail(self: *Self, reason: []const u8, now: u64) void {
            assert(self.phase != .idle);
            assert(reason.len > 0);
            std.log.warn("static data: {s}; the next look is in an hour", .{reason});
            self.counts.failures += 1;
            if (self.stream_open) self.stream.cancel();
            self.phase = .draining;
            self.next_at = now + failure_wait_ns;
            self.drained(now);
        }

        /// Ends a failed look once nothing of it is out.
        fn drained(self: *Self, now: u64) void {
            assert(self.phase == .draining);
            assert(now > 0);
            // A batch the worker handed over after the cancel is never taken: give it back.
            if (self.stream_open and self.stream.batch() != null) self.stream.cancel();
            if (self.stream_open or self.job_open) return;
            self.phase = .idle;
        }

        fn succeed(self: *Self, now: u64) void {
            assert(!self.stream_open and !self.job_open);
            assert(self.phase != .idle and self.phase != .draining);
            self.etag = self.etag_next;
            self.phase = .idle;
            self.next_at = now + interval_ns;
        }

        pub fn checkInvariants(self: *const Self) void {
            assert(self.phase != .idle or (!self.stream_open and !self.job_open));
            assert(!self.last_stored or self.last_sent);
            assert(self.request_len <= request_size_max);
        }
    };
}

/// An answer that sends the app to another address.
fn redirects(status: u16) bool {
    assert(status >= 100);
    assert(status <= 599);
    return switch (status) {
        301, 302, 307, 308 => true,
        else => false,
    };
}

/// The directory a path names: itself when it ends in '/', else up to its last '/'.
fn baseOf(path: []const u8) []const u8 {
    assert(path.len > 0 and path[0] == '/');
    const slash = std.mem.findScalarLast(u8, path, '/').?;
    assert(slash < path.len);
    return path[0 .. slash + 1];
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// Holds the one stream submitted; a test answers it by running it on a fixed reply.
const TestOut = struct {
    request: ?tls.Request = null,
    done: ?tls.FetchError!u32 = null,
    full: bool = false,

    pub fn submitStream(self: *TestOut, tag: u64, request: tls.Request) error{PoolFull}!void {
        assert(tag == stream_tag);
        if (self.full) return error.PoolFull;
        assert(self.request == null);
        self.request = request;
    }

    pub fn nextStreamDone(self: *TestOut) ?struct { tag: u64, result: tls.FetchError!u32 } {
        const result = self.done orelse return null;
        self.done = null;
        self.request = null;
        return .{ .tag = stream_tag, .result = result };
    }

    /// Runs the request's sink on `reply`, as a worker would.
    fn answer(self: *TestOut, text: []const u8) void {
        const sink = self.request.?.sink.?;
        var reader: std.Io.Reader = .fixed(text);
        self.done = sink.consume(sink.context, &reader);
    }
};

const TestStore = struct {
    job: ?store.Job = null,
    jobs: u32 = 0,
    rows: u32 = 0,
    last: bool = false,

    pub fn submit(self: *TestStore, job: store.Job, now: u64) error{Busy}!void {
        assert(now > 0);
        assert(job != .batch or job.batch.rows.len <= stream_type.batch_rows_max);
        if (self.job != null) return error.Busy;
        self.job = job;
        self.jobs += 1;
        if (job == .batch) {
            self.rows += @intCast(job.batch.rows.len);
            self.last = job.batch.last;
        }
    }
};

/// Marks the batch full and returns at once: the test's loop takes it after.
fn markFull(stream: *Stream) stream_type.Error!void {
    if (stream.state.cmpxchgStrong(.filling, .full, .acq_rel, .acquire)) |_| return error.Cancelled;
}

const Harness = struct {
    out: TestOut = .{},
    job: TestStore = .{},
    stream: Stream = .{ .handoff = markFull },
    loader: Loader(TestOut, TestStore) = undefined,
};

var harness: Harness = .{};

const index_text =
    \\{"release":"9","tables":{"categories":{"version":"c1","jsonl":{"url":"categories.jsonl"}}}}
;

fn reply(comptime head: []const u8, comptime body: []const u8) []const u8 {
    return head ++ "\r\n\r\n" ++ body;
}

/// Runs a look up to its versions read, answered with `stored` as categories' version.
fn lookToVersions(h: *Harness, now: u64, stored: []const u8) !void {
    h.loader.tick(now);
    try testing.expectEqual(Phase.latest, h.loader.phase);
    try testing.expect(std.mem.startsWith(u8, h.out.request.?.bytes, "GET /tranquility/latest/ HTTP/1.1\r\nHost: sde.evetech.net\r\n"));
    h.out.answer(reply("HTTP/1.1 302 Found\r\nLocation: https://sde.evetech.net/tranquility/9/", ""));
    h.loader.tick(now);
    try testing.expectEqual(Phase.release, h.loader.phase);
    try testing.expect(std.mem.startsWith(u8, h.out.request.?.bytes, "GET /tranquility/9/ HTTP/1.1"));
    h.out.answer(reply("HTTP/1.1 200 OK\r\nETag: \"e9\"", index_text));
    h.loader.tick(now);
    try testing.expectEqual(Phase.versions, h.loader.phase);
    const versions = h.job.job.?.versions;
    if (stored.len > 0) try versions[@backingInt(Table.categories)].set(stored);
    h.job.job = null;
    h.loader.onStored(0, now);
}

test "loader: a look follows the redirect, loads a changed table whole, and notes its ETag" {
    const h = &harness;
    h.* = .{};
    h.loader.init(&h.out, &h.job, &h.stream, 1);
    h.loader.tick(first_wait_ns);
    try testing.expectEqual(Phase.idle, h.loader.phase);
    const now = first_wait_ns + 1;
    try lookToVersions(h, now, "c0");
    try testing.expectEqual(Phase.table, h.loader.phase);
    try testing.expect(std.mem.startsWith(u8, h.out.request.?.bytes, "GET /tranquility/9/categories.jsonl HTTP/1.1"));
    h.out.answer(reply("HTTP/1.1 200 OK", "{\"_key\":1,\"name\":\"A\"}\n{\"_key\":2,\"name\":\"B\"}\n"));
    h.loader.tick(now);
    // The batch went to the store as the table's last.
    try testing.expectEqual(@as(u32, 2), h.job.rows);
    try testing.expect(h.job.last);
    try testing.expectEqual(Phase.table, h.loader.phase);
    h.job.job = null;
    h.loader.onStored(1, now);
    try testing.expectEqual(@as(u64, 2), h.loader.counts.rows_stored);
    h.loader.checkInvariants();
    try testing.expectEqual(Phase.idle, h.loader.phase);
    try testing.expectEqual(@as(u64, 1), h.loader.counts.tables_loaded);
    try testing.expectEqual(now + interval_ns, h.loader.next_at);
    try testing.expectEqualStrings("\"e9\"", h.loader.etag.slice());
    // The next look sends the ETag; a 304 ends it with nothing loaded.
    h.loader.tick(h.loader.next_at);
    h.out.answer(reply("HTTP/1.1 302 Found\r\nLocation: /tranquility/9/", ""));
    h.loader.tick(h.loader.next_at);
    try testing.expect(std.mem.find(u8, h.out.request.?.bytes, "If-None-Match: \"e9\"\r\n") != null);
    h.out.answer(reply("HTTP/1.1 304 Not Modified", ""));
    h.loader.tick(h.loader.next_at);
    try testing.expectEqual(@as(u64, 1), h.loader.counts.unchanged);
    try testing.expectEqual(Phase.idle, h.loader.phase);
}

test "loader: an unchanged version isn't loaded again" {
    const h = &harness;
    h.* = .{};
    h.loader.init(&h.out, &h.job, &h.stream, 1);
    try lookToVersions(h, first_wait_ns + 1, "c1");
    try testing.expectEqual(Phase.idle, h.loader.phase);
    try testing.expectEqual(@as(?tls.Request, null), h.out.request);
    try testing.expectEqual(@as(u64, 0), h.loader.counts.tables_loaded);
}

test "loader: a bad record or a cut body fails the look, keeps the old ETag, and waits an hour" {
    const h = &harness;
    const bodies = [_][]const u8{
        reply("HTTP/1.1 200 OK", "{\"_key\":1}\n{\"name\":\"no key\"}\n"),
        reply("HTTP/1.1 200 OK", "\x1f\x8b\x08\x00\x00\x00\x00\x00"),
    };
    for (bodies) |body| {
        h.* = .{};
        h.loader.init(&h.out, &h.job, &h.stream, 1);
        try lookToVersions(h, first_wait_ns + 1, "");
        h.out.answer(body);
        h.loader.tick(first_wait_ns + 1);
        h.loader.checkInvariants();
        try testing.expectEqual(Phase.idle, h.loader.phase);
        try testing.expectEqual(@as(u64, 1), h.loader.counts.failures);
        try testing.expect(!h.job.last);
        try testing.expectEqual(@as(u32, 0), h.loader.etag.len);
        try testing.expectEqual(first_wait_ns + 1 + failure_wait_ns, h.loader.next_at);
    }
}

test "loader: a redirect outside /tranquility/ or a failed store fails the look" {
    const h = &harness;
    h.* = .{};
    h.loader.init(&h.out, &h.job, &h.stream, 1);
    h.loader.tick(first_wait_ns + 1);
    h.out.answer(reply("HTTP/1.1 302 Found\r\nLocation: https://elsewhere.example/tranquility/9/", ""));
    h.loader.tick(first_wait_ns + 1);
    try testing.expectEqual(Phase.idle, h.loader.phase);
    try testing.expectEqual(@as(u64, 1), h.loader.counts.failures);
    h.* = .{};
    h.loader.init(&h.out, &h.job, &h.stream, 1);
    try lookToVersions(h, first_wait_ns + 1, "");
    h.out.answer(reply("HTTP/1.1 200 OK", "{\"_key\":1}\n"));
    h.loader.tick(first_wait_ns + 1);
    h.job.job = null;
    h.loader.onStored(error.StoreFailed, first_wait_ns + 1);
    h.loader.tick(first_wait_ns + 1);
    try testing.expectEqual(Phase.idle, h.loader.phase);
    try testing.expectEqual(@as(u64, 1), h.loader.counts.failures);
    try testing.expectEqual(@as(u64, 0), h.loader.counts.tables_loaded);
}

test "loader: a table whose status isn't 200 fails the look" {
    const h = &harness;
    h.* = .{};
    h.loader.init(&h.out, &h.job, &h.stream, 1);
    try lookToVersions(h, first_wait_ns + 1, "");
    h.out.answer(reply("HTTP/1.1 404 Not Found", "gone"));
    h.loader.tick(first_wait_ns + 1);
    h.loader.checkInvariants();
    try testing.expectEqual(Phase.idle, h.loader.phase);
    try testing.expectEqual(@as(u64, 1), h.loader.counts.failures);
    try testing.expectEqual(@as(u32, 0), h.job.rows);
}

test "loader: a table is read from the file its address redirects to" {
    const h = &harness;
    h.* = .{};
    h.loader.init(&h.out, &h.job, &h.stream, 1);
    try lookToVersions(h, first_wait_ns + 1, "");
    h.out.answer(reply("HTTP/1.1 302 Moved Temporarily\r\nLocation: /blobs/d186.jsonl", ""));
    h.loader.tick(first_wait_ns + 1);
    try testing.expectEqual(Phase.table, h.loader.phase);
    try testing.expect(std.mem.startsWith(u8, h.out.request.?.bytes, "GET /blobs/d186.jsonl HTTP/1.1\r\nHost: sde.evetech.net\r\n"));
    h.out.answer(reply("HTTP/1.1 200 OK", "{\"_key\":1,\"name\":\"A\"}\n"));
    h.loader.tick(first_wait_ns + 1);
    try testing.expect(h.job.last);
    h.job.job = null;
    h.loader.onStored(1, first_wait_ns + 1);
    h.loader.checkInvariants();
    try testing.expectEqual(Phase.idle, h.loader.phase);
    try testing.expectEqual(@as(u64, 1), h.loader.counts.tables_loaded);
    try testing.expectEqual(@as(u64, 0), h.loader.counts.failures);
}

test "loader: a table's second redirect, or one that leaves the export, fails the look" {
    const h = &harness;
    const answers = [_][2][]const u8{
        .{ "/blobs/a.jsonl", "/blobs/b.jsonl" },
        .{ "https://elsewhere.example/blobs/a.jsonl", "" },
        .{ "/elsewhere/a.jsonl", "" },
    };
    for (answers) |answer| {
        h.* = .{};
        h.loader.init(&h.out, &h.job, &h.stream, 1);
        try lookToVersions(h, first_wait_ns + 1, "");
        for (answer) |location| {
            if (location.len == 0) break;
            var text: [256]u8 = undefined;
            h.out.answer(try std.fmt.bufPrint(&text, "HTTP/1.1 302 Found\r\nLocation: {s}\r\n\r\n", .{location}));
            h.loader.tick(first_wait_ns + 1);
        }
        h.loader.checkInvariants();
        try testing.expectEqual(Phase.idle, h.loader.phase);
        try testing.expectEqual(@as(u64, 1), h.loader.counts.failures);
        try testing.expectEqual(@as(?tls.Request, null), h.out.request);
        try testing.expectEqual(@as(u32, 0), h.job.rows);
    }
}

test "loader: a redirect that comes after stop isn't followed" {
    const h = &harness;
    h.* = .{};
    h.loader.init(&h.out, &h.job, &h.stream, 1);
    h.loader.tick(first_wait_ns + 1);
    h.out.answer(reply("HTTP/1.1 302 Found\r\nLocation: /tranquility/9/", ""));
    h.loader.stop();
    h.loader.tick(first_wait_ns + 1);
    try testing.expectEqual(Phase.idle, h.loader.phase);
    try testing.expectEqual(@as(?tls.Request, null), h.out.request);
}

test "loader: after stop no look starts, and a load in progress ends at its table" {
    const h = &harness;
    h.* = .{};
    h.loader.init(&h.out, &h.job, &h.stream, 1);
    try lookToVersions(h, first_wait_ns + 1, "");
    h.loader.stop();
    try testing.expectEqual(stream_type.State.cancelled, h.stream.state.load(.acquire));
    h.out.answer(reply("HTTP/1.1 200 OK", "{\"_key\":1}\n"));
    h.loader.tick(first_wait_ns + 1);
    try testing.expectEqual(Phase.idle, h.loader.phase);
    h.loader.tick(h.loader.next_at + interval_ns);
    try testing.expectEqual(Phase.idle, h.loader.phase);
    try testing.expectEqual(@as(?tls.Request, null), h.out.request);
}

test "loader: a table is loaded only once its stream has ended too, whatever comes first" {
    const h = &harness;
    h.* = .{};
    h.loader.init(&h.out, &h.job, &h.stream, 1);
    try lookToVersions(h, first_wait_ns + 1, "");
    // The worker hands its last batch over; its stream hasn't ended yet.
    var seen: records.Seen = .empty;
    try records.parse(.categories, "{\"_key\":7}", &h.stream.rows[0], &seen);
    h.stream.head.status = 200;
    h.stream.handed = 1;
    h.stream.last = true;
    h.stream.state.store(.full, .release);
    h.loader.tick(first_wait_ns + 1);
    try testing.expect(h.job.last);
    h.job.job = null;
    h.loader.onStored(1, first_wait_ns + 1);
    try testing.expectEqual(Phase.table, h.loader.phase);
    try testing.expectEqual(@as(u64, 0), h.loader.counts.tables_loaded);
    // Then it ends: now the table is loaded.
    h.out.done = 1;
    h.loader.tick(first_wait_ns + 1);
    try testing.expectEqual(Phase.idle, h.loader.phase);
    try testing.expectEqual(@as(u64, 1), h.loader.counts.tables_loaded);
}

test "loader: baseOf keeps a directory and cuts a file" {
    try testing.expectEqualStrings("/tranquility/9/", baseOf("/tranquility/9/"));
    try testing.expectEqualStrings("/tranquility/9/", baseOf("/tranquility/9/index.json"));
}
