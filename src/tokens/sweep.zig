//! The re-encrypt sweep (roadmap core 38): after a key rotation, moves every token row, then
//! every contact address, from the previous key to the current one, a bounded batch at a
//! time.
//!
//! Job:
//!   While serving, once every `token_sweep_interval_ns`, submit one job to the Postgres
//!   driver: read up to `token_sweep_rows_max` token rows sealed under the previous key,
//!   after the last character the sweep read (`SweepBatch`, in character order), reseal
//!   each under the current key, and write each back
//!   (`Reseal`) only while it still holds the nonce it was read with, so a token stored
//!   meanwhile is never overwritten with the older one. The plaintext lives only inside
//!   `seal.reseal`, which wipes it.
//!
//!   A row that doesn't open is left as it is and counted; the cursor passes it, so it never
//!   holds up the rows after it. A batch that finds no row ends the sweep, with a warning
//!   when some rows didn't open; otherwise every token is under the current key, and the
//!   previous key can be retired from the key file.
//!
//!   The tokens come first, then the pending contact addresses, then the confirmed ones
//!   (src/users/contact.zig): confirming moves a pending address into the confirmed
//!   column, so once the pending pass is done every address that can still move there is
//!   under the current key, and the confirmed pass finds them all. Each pass with its own cursor by user and the same batch size
//!   and pace (`ContactSweepBatch`, `ContactReseal`), each address written back only while
//!   its column still holds the nonce it was read with. Last come the Discord webhooks
//!   (src/alerts/hook.zig), by user, the same way (`HookSweepBatch`, `HookReseal`). Only once
//!   all four passes are done does the log say the previous key can be retired. A job that fails (Postgres down, slow,
//!   or refusing) is tried again after the interval from the same cursor. A key file with
//!   one key has nothing to move, so the sweep is finished from the start.
//!
//! Inputs:
//!   The keys; random bytes from the I/O boundary for the new nonces; the driver's results;
//!   the monotonic time; rows read back (untrusted, parsed with named errors).
//!
//! Outputs:
//!   Driver jobs; a log line when a sweep that moved rows finishes, or leaves rows that don't
//!   open, or when a batch fails.
//!
//! Limits (src/constants.zig):
//!   token_sweep_rows_max rows per job, token_sweep_interval_ns between jobs.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const io = @import("../io/root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const keys_file = @import("keys.zig");
const seal = @import("seal.zig");
const store = @import("store.zig");

const Keys = keys_file.Keys;
const rows_max = store.sweep_rows_max;
const interval_ns = constants.token_sweep_interval_ns;

/// The tag the sweep's jobs carry: below 16 bits, so it is never one of the login's
/// (src/live/login.zig), the only other jobs submitted while serving.
pub const job_tag: u64 = 0x5eeb;

pub const Error = store.RowError || query.Error || io.RandomError || error{
    /// A read returned more rows than its LIMIT, or a write more than its one row.
    RowsTooMany,
    /// Postgres refused a query (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

pub const State = enum(u8) {
    /// Waiting for `next_at` to submit the next batch.
    idle,
    /// A batch is with the driver.
    running,
    /// Nothing left under the previous key but rows that don't open.
    finished,
};

const Phase = enum(u8) { reading, writing, done };

/// What the sweep moves now, in this order: token rows by character, then the pending and
/// the confirmed contact addresses by user.
pub const Pass = enum(u8) { tokens, pending, confirmed, hooks };

/// One row read, and what it becomes.
const Row = struct {
    /// The character for a token, the user for a contact address.
    character_id: u64,
    old_nonce: [seal.nonce_length]u8,
    /// Null when the row didn't open: it stays as it is.
    sealed: ?seal.Sealed,
};

pub fn Sweep(comptime IO: type) type {
    return struct {
        const Self = @This();
        const Storage = driver.Driver(IO);

        io: *IO,
        keys: *const Keys,
        state: State,
        next_at: u64,
        phase: Phase,
        pass: Pass,
        query: query.Query,
        rows: [rows_max]Row,
        rows_count: u32,
        /// The next row to write, and the rows the batch moved.
        write_index: u32,
        moved: u32,
        /// Rows that didn't open in the current batch.
        unopened: u32,
        failure: ?Error,
        sqlstate: ?[5]u8,
        moved_total: u64,
        unopened_total: u64,
        batches_failed: u64,
        /// The last character (or user) a finished batch of this pass read: the next batch
        /// starts after it.
        after: u64,

        pub fn init(io_instance: *IO, keys: *const Keys, now: u64) Self {
            assert(keys.count >= 1 and keys.count <= keys_file.keys_max);
            assert(now <= std.math.maxInt(u64) - interval_ns);
            return .{
                .io = io_instance,
                .keys = keys,
                // With only the current key, no row can be under another.
                .state = if (keys.count == 1) .finished else .idle,
                .next_at = now,
                .phase = .done,
                .pass = .tokens,
                .query = undefined,
                .rows = undefined,
                .rows_count = 0,
                .write_index = 0,
                .moved = 0,
                .unopened = 0,
                .failure = null,
                .sqlstate = null,
                .moved_total = 0,
                .unopened_total = 0,
                .batches_failed = 0,
                .after = 0,
            };
        }

        /// The hooks the server loop calls (`Server.attachStorageJobs`).
        pub fn jobs(self: *Self) driver.Jobs(IO) {
            assert(self.state != .running);
            assert(self.keys.count >= 1);
            return .{ .context = self, .tick = tickHook, .done = doneHook };
        }

        fn tickHook(context: *anyopaque, storage: *Storage, now: u64) void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.keys.count >= 1);
            assert(storage.io == self.io);
            self.tick(storage, now);
        }

        fn doneHook(context: *anyopaque, done: driver.Done, now: u64) void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(done.tag == job_tag);
            assert(self.state == .running);
            self.onDone(done, now);
        }

        /// Submits the next batch once its time has come. `storage` is the driver, or a
        /// test's stand-in for it with the same `stopping` and `submit`.
        pub fn tick(self: *Self, storage: anytype, now: u64) void {
            assert(self.keys.count >= 1);
            assert(self.state != .idle or self.phase == .done);
            if (self.state != .idle or storage.stopping or now < self.next_at) return;
            self.phase = .reading;
            self.rows_count = 0;
            self.write_index = 0;
            self.moved = 0;
            self.unopened = 0;
            self.failure = null;
            self.sqlstate = null;
            storage.submit(job_tag, .{ .context = self, .start = start, .receive = receive }, now) catch |err| {
                // Only a full line refuses a job: try again after the interval.
                assert(err == error.QueueFull);
                self.phase = .done;
                self.next_at = now + interval_ns;
                return;
            };
            self.state = .running;
        }

        /// Takes the batch's result: moves on, finishes, or waits to try again.
        pub fn onDone(self: *Self, done: driver.Done, now: u64) void {
            assert(done.tag == job_tag);
            assert(self.state == .running);
            self.phase = .done;
            self.next_at = now + interval_ns;
            self.moved_total += self.moved;
            self.state = .idle;
            if (done.result) |_| {
                self.unopened_total += self.unopened;
                if (self.rows_count > 0) {
                    self.after = self.rows[self.rows_count - 1].character_id;
                } else if (self.pass != .hooks) {
                    // This pass is done: the next starts from its first row.
                    self.pass = switch (self.pass) {
                        .tokens => .pending,
                        .pending => .confirmed,
                        .confirmed, .hooks => .hooks,
                    };
                    self.after = 0;
                } else if (self.unopened_total == 0) {
                    self.state = .finished;
                    // Silent when there was nothing to move, as on every start between rotations.
                    if (self.moved_total > 0) {
                        std.log.info("token sweep: every token, contact address and webhook is under key {d}; moved {d}; " ++
                            "the previous key can be retired", .{ self.keys.current(), self.moved_total });
                    }
                } else {
                    self.state = .finished;
                    std.log.warn("token sweep: done; moved {d}, left {d} rows that don't open under key {d}", .{
                        self.moved_total, self.unopened_total, self.keys.ids[1],
                    });
                }
            } else |err| {
                self.batches_failed += 1;
                if (err == error.ExchangeFailed) {
                    std.log.warn("token sweep: batch failed: {t}", .{self.failure.?});
                }
            }
            assert(self.next_at > now);
        }

        fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.phase == .reading and self.state == .running);
            assert(self.keys.count == 2 and self.after <= std.math.maxInt(i64));
            // Key 1 in the file is the previous key.
            const parameters: store.SweepBatch.Parameters = .{ .{ .int2 = self.keys.ids[1] }, .{ .int8 = @intCast(self.after) } };
            self.query = switch (self.pass) {
                .tokens => query.startExtended(writer, store.SweepBatch, &parameters),
                .confirmed => query.startExtended(writer, store.ContactSweepBatch(.confirmed), &parameters),
                .hooks => query.startExtended(writer, store.HookSweepBatch, &parameters),
                .pending => query.startExtended(writer, store.ContactSweepBatch(.pending), &parameters),
            } catch |err| return self.fail(err);
            assert(writer.written().len > 0);
        }

        fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.phase != .done and self.state == .running);
            const step = self.query.receive(frame) catch |err| return self.fail(err);
            switch (step) {
                .pending => return .pending,
                .row => |row| {
                    var fields = row;
                    self.takeRow(&fields) catch |err| return self.fail(err);
                    return .pending;
                },
                .done => |outcome| {
                    if (outcome.sqlstate) |sqlstate| {
                        self.sqlstate = sqlstate;
                        return self.fail(error.QueryRefused);
                    }
                    return self.advance(outcome.rows, writer) catch |err| return self.fail(err);
                },
            }
        }

        fn takeRow(self: *Self, row: *query.Row) Error!void {
            assert(self.rows_count <= rows_max);
            if (self.phase == .writing) {
                // `Reseal` returns the character's ID when its row moved.
                assert(row.columns == 1);
                _ = try store.decodeCharacterId(try row.field());
                return;
            }
            assert(self.phase == .reading and row.columns == 6);
            if (self.rows_count == rows_max) return error.RowsTooMany;
            const character_id = try store.decodeCharacterId(try row.field());
            // Rows come in character order after the cursor; any other order would lose rows.
            const previous = if (self.rows_count == 0) self.after else self.rows[self.rows_count - 1].character_id;
            if (character_id <= previous) return error.RowInvalid;
            var fields: [5]?[]const u8 = undefined;
            for (&fields) |*field| field.* = try row.field();
            const stored = try store.decodeSealed(fields);
            const entry = &self.rows[self.rows_count];
            self.rows_count += 1;
            entry.* = .{ .character_id = character_id, .old_nonce = @splat(0), .sealed = null };
            if (stored.nonce.len != seal.nonce_length) {
                self.unopened += 1;
                return;
            }
            entry.old_nonce = stored.nonce[0..seal.nonce_length].*;
            var sealed: seal.Sealed = undefined;
            // A token is bound to its character, an address and a webhook to its user.
            const kind: seal.Kind = switch (self.pass) {
                .tokens => .esi_refresh,
                .pending, .confirmed => .contact_address,
                .hooks => .alert_hook,
            };
            seal.reseal(IO, self.io, self.keys, stored, kind, character_id, &sealed) catch |err| switch (err) {
                error.RandomUnavailable => return error.RandomUnavailable,
                else => {
                    self.unopened += 1;
                    return;
                },
            };
            entry.sealed = sealed;
        }

        /// Starts the next row's write once a query has ended, or ends the job.
        fn advance(self: *Self, rows: u64, writer: *wire.Writer) Error!driver.Exchange.Step {
            assert(self.phase == .reading or self.phase == .writing);
            assert(self.write_index <= self.rows_count);
            if (self.phase == .writing) {
                if (rows > 1) return error.RowsTooMany;
                self.moved += @intCast(rows);
            }
            self.phase = .writing;
            while (self.write_index < self.rows_count) {
                const entry = &self.rows[self.write_index];
                self.write_index += 1;
                const sealed = if (entry.sealed) |*sealed| sealed else continue;
                const parameters = store.resealParameters(entry.character_id, sealed, &entry.old_nonce);
                self.query = try switch (self.pass) {
                    .tokens => query.startExtended(writer, store.Reseal, &parameters),
                    .confirmed => query.startExtended(writer, store.ContactReseal(.confirmed), &parameters),
                    .hooks => query.startExtended(writer, store.HookReseal, &parameters),
                    .pending => query.startExtended(writer, store.ContactReseal(.pending), &parameters),
                };
                return .pending;
            }
            assert(self.moved + self.unopened <= self.rows_count);
            self.phase = .done;
            return .{ .done = .idle };
        }

        fn fail(self: *Self, err: Error) error{ExchangeFailed} {
            assert(self.failure == null);
            assert(self.phase != .done);
            self.failure = err;
            return error.ExchangeFailed;
        }
    };
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const Backend = @import("test_backend.zig").Backend;

const TestRandom = struct {
    prng: std.Random.DefaultPrng = .init(0x5eed),
    refused: bool = false,

    pub fn randomBytes(self: *TestRandom, buffer: []u8) io.RandomError!void {
        assert(buffer.len > 0);
        if (self.refused) return error.RandomUnavailable;
        self.prng.random().bytes(buffer);
    }
};

/// Takes the one job a test's sweep submits, or refuses it as a full line.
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

const TestSweep = Sweep(TestRandom);
const character_a: i64 = 90000001;
const character_b: i64 = 90000002;

/// A token sealed under key 1 for `character`, with keys 2 (current) and 1 in the file.
fn sealedUnderPrevious(random: *TestRandom, character: i64) !seal.Sealed {
    var previous: Keys = undefined;
    const file = keys_file.testFile(1, 1);
    try Keys.parse(&file, &previous);
    var sealed: seal.Sealed = undefined;
    try seal.seal(TestRandom, random, &previous, .esi_refresh, @intCast(character), "refresh-token", &sealed);
    return sealed;
}

/// A file whose current key is 2 and previous key 1, as after a rotation.
fn rotatedKeys(out: *Keys) !void {
    var file: [2 * keys_file.record_size]u8 = undefined;
    const one = keys_file.testFile(1, 1);
    const two = keys_file.testFile(1, 2);
    @memcpy(file[0..keys_file.record_size], &two);
    @memcpy(file[keys_file.record_size..], &one);
    try Keys.parse(&file, out);
}

/// The batch's read: its description and `rows`, then its end.
fn batchRead(rows: []const struct { id: i64, sealed: seal.Sealed }) Backend {
    var backend: Backend = .{};
    backend.head(&.{ 20, 21, 21, 17, 17, 17 });
    for (rows) |*row| backend.tokenRow(row.id, &row.sealed);
    backend.end("SELECT\x00");
    return backend;
}

/// One `Reseal`'s answer: the row moved (`moved`) or was stored again since the read.
fn resealAnswer(id: i64, moved: bool) Backend {
    var backend: Backend = .{};
    backend.head(&.{20});
    if (moved) backend.idRow(id);
    backend.end(if (moved) "UPDATE 1\x00" else "UPDATE 0\x00");
    return backend;
}

/// Runs one batch that finds nothing, from the tick to its end at `now`.
fn emptyBatch(sweep: *TestSweep, storage: *TestStorage, now: u64) !void {
    assert(sweep.state == .idle);
    storage.exchange = null;
    sweep.tick(storage, now);
    const exchange = storage.exchange.?;
    var buffer: [4096]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    try exchange.start(exchange.context, &writer);
    var empty = batchRead(&.{});
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try empty.feed(exchange.context, exchange.receive, &writer));
    sweep.onDone(.{ .tag = job_tag, .result = {} }, now + 1);
}

test "sweep: pending, then confirmed contact addresses move after the tokens, bound to their user" {
    var random: TestRandom = .{};
    var keys: Keys = undefined;
    try rotatedKeys(&keys);
    var sweep = TestSweep.init(&random, &keys, 1);
    var storage: TestStorage = .{};
    try emptyBatch(&sweep, &storage, 1);
    try testing.expectEqual(Pass.pending, sweep.pass);
    storage.exchange = null;
    sweep.tick(&storage, 2 + interval_ns);
    const exchange = storage.exchange.?;
    var buffer: [4096]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    try exchange.start(exchange.context, &writer);
    try testing.expect(std.mem.find(u8, writer.written(), "FROM contact_addresses WHERE pending_key_id = $1") != null);
    var previous: Keys = undefined;
    const file = keys_file.testFile(1, 1);
    try Keys.parse(&file, &previous);
    const user: i64 = 7;
    var address: seal.Sealed = undefined;
    try seal.seal(TestRandom, &random, &previous, .contact_address, @intCast(user), "pilot@example.com", &address);
    // A token's seal under the same number doesn't open as an address: it is passed.
    var token: seal.Sealed = undefined;
    try seal.seal(TestRandom, &random, &previous, .esi_refresh, 8, "refresh-token", &token);
    var read = batchRead(&.{ .{ .id = user, .sealed = address }, .{ .id = 8, .sealed = token } });
    writer = .init(&buffer);
    try testing.expectEqual(driver.Exchange.Step.pending, try read.feed(exchange.context, exchange.receive, &writer));
    try testing.expect(std.mem.find(u8, writer.written(), "UPDATE contact_addresses SET pending_version = $2") != null);
    try testing.expectEqual(@as(u32, 1), sweep.unopened);
    var plain: seal.Plain = .{};
    defer plain.wipe();
    try seal.open(&keys, sweep.rows[0].sealed.?.stored(), .contact_address, @intCast(user), &plain);
    try testing.expectEqualStrings("pilot@example.com", plain.slice());
    var moved = resealAnswer(user, true);
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try moved.feed(exchange.context, exchange.receive, &writer));
    sweep.onDone(.{ .tag = job_tag, .result = {} }, 3 + interval_ns);
    try testing.expectEqual(@as(u64, 8), sweep.after);
    try testing.expectEqual(@as(u64, 1), sweep.moved_total);
    // The pending pass ends; the confirmed one reads its own column from the start.
    try emptyBatch(&sweep, &storage, 3 + 2 * interval_ns);
    try testing.expectEqual(Pass.confirmed, sweep.pass);
    try testing.expectEqual(@as(u64, 0), sweep.after);
    storage.exchange = null;
    sweep.tick(&storage, 4 + 3 * interval_ns);
    const last = storage.exchange.?;
    writer = .init(&buffer);
    try last.start(last.context, &writer);
    try testing.expect(std.mem.find(u8, writer.written(), "FROM contact_addresses WHERE confirmed_key_id = $1") != null);
    var empty = batchRead(&.{});
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try empty.feed(last.context, last.receive, &writer));
    sweep.onDone(.{ .tag = job_tag, .result = {} }, 5 + 3 * interval_ns);
    // Then the webhooks, sealed to their users as the addresses are.
    try testing.expectEqual(Pass.hooks, sweep.pass);
    storage.exchange = null;
    sweep.tick(&storage, 6 + 4 * interval_ns);
    const hooks = storage.exchange.?;
    writer = .init(&buffer);
    try hooks.start(hooks.context, &writer);
    try testing.expect(std.mem.find(u8, writer.written(), "FROM alert_hooks WHERE key_id = $1 AND user_id > $2") != null);
    var webhook: [24]u8 = undefined;
    @memcpy(&webhook, "123456789012345678/token");
    var sealed_hook: seal.Sealed = undefined;
    try seal.seal(TestRandom, &random, &previous, .alert_hook, @intCast(user), &webhook, &sealed_hook);
    var hook_read = batchRead(&.{.{ .id = user, .sealed = sealed_hook }});
    try testing.expectEqual(driver.Exchange.Step.pending, try hook_read.feed(hooks.context, hooks.receive, &writer));
    try testing.expect(std.mem.find(u8, writer.written(), "UPDATE alert_hooks SET version = $2") != null);
    var hook_plain: seal.Plain = .{};
    defer hook_plain.wipe();
    try seal.open(&keys, sweep.rows[0].sealed.?.stored(), .alert_hook, @intCast(user), &hook_plain);
    try testing.expectEqualStrings(&webhook, hook_plain.slice());
    var hook_moved = resealAnswer(user, true);
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try hook_moved.feed(hooks.context, hooks.receive, &writer));
    sweep.onDone(.{ .tag = job_tag, .result = {} }, 7 + 4 * interval_ns);
    try emptyBatch(&sweep, &storage, 8 + 5 * interval_ns);
    try testing.expectEqual(State.finished, sweep.state);
    try testing.expectEqual(@as(u64, 1), sweep.unopened_total);
}

test "sweep: one key in the file leaves nothing to move" {
    var random: TestRandom = .{};
    var keys: Keys = undefined;
    const file = keys_file.testFile(1, 1);
    try Keys.parse(&file, &keys);
    var sweep = TestSweep.init(&random, &keys, 1);
    var storage: TestStorage = .{};
    sweep.tick(&storage, 10);
    try testing.expectEqual(State.finished, sweep.state);
    try testing.expect(storage.exchange == null);
}

test "sweep: a batch moves its rows, and an empty batch finishes the sweep" {
    var random: TestRandom = .{};
    var keys: Keys = undefined;
    try rotatedKeys(&keys);
    var sweep = TestSweep.init(&random, &keys, 1);
    var storage: TestStorage = .{};
    sweep.tick(&storage, 1);
    try testing.expectEqual(State.running, sweep.state);
    const exchange = storage.exchange.?;
    var buffer: [4096]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    try exchange.start(exchange.context, &writer);
    const a = try sealedUnderPrevious(&random, character_a);
    const b = try sealedUnderPrevious(&random, character_b);
    var read = batchRead(&.{ .{ .id = character_a, .sealed = a }, .{ .id = character_b, .sealed = b } });
    try testing.expectEqual(driver.Exchange.Step.pending, try read.feed(exchange.context, exchange.receive, &writer));
    // Each row was resealed under the current key, and opens there as the same token.
    for (sweep.rows[0..2], [_]i64{ character_a, character_b }) |*row, id| {
        const resealed = &row.sealed.?;
        try testing.expectEqual(@as(u8, 2), resealed.key_id);
        var plain: seal.Plain = .{};
        defer plain.wipe();
        try seal.open(&keys, resealed.stored(), .esi_refresh, @intCast(id), &plain);
        try testing.expectEqualStrings("refresh-token", plain.slice());
    }
    try testing.expectEqualSlices(u8, &a.nonce, &sweep.rows[0].old_nonce);
    var first = resealAnswer(character_a, true);
    try testing.expectEqual(driver.Exchange.Step.pending, try first.feed(exchange.context, exchange.receive, &writer));
    // B was stored again since the read, so its row is left as it is.
    var second = resealAnswer(character_b, false);
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try second.feed(exchange.context, exchange.receive, &writer));
    sweep.onDone(.{ .tag = job_tag, .result = {} }, 5);
    try testing.expectEqual(State.idle, sweep.state);
    try testing.expectEqual(@as(u64, 1), sweep.moved_total);
    try testing.expectEqual(@as(u64, character_b), sweep.after);

    // Not before the interval; then a batch that finds nothing finishes the sweep.
    storage.exchange = null;
    sweep.tick(&storage, 5 + interval_ns - 1);
    try testing.expect(storage.exchange == null);
    sweep.tick(&storage, 5 + interval_ns);
    const next = storage.exchange.?;
    writer = .init(&buffer);
    try next.start(next.context, &writer);
    var empty = batchRead(&.{});
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try empty.feed(next.context, next.receive, &writer));
    sweep.onDone(.{ .tag = job_tag, .result = {} }, 6 + interval_ns);
    // The tokens are done; the contact addresses come next, and only then is it finished.
    try testing.expectEqual(State.idle, sweep.state);
    try testing.expectEqual(Pass.pending, sweep.pass);
    try testing.expectEqual(@as(u64, 0), sweep.after);
    try emptyBatch(&sweep, &storage, 6 + 2 * interval_ns);
    try testing.expectEqual(Pass.confirmed, sweep.pass);
    try testing.expectEqual(State.idle, sweep.state);
    try emptyBatch(&sweep, &storage, 7 + 3 * interval_ns);
    try testing.expectEqual(Pass.hooks, sweep.pass);
    try testing.expectEqual(State.idle, sweep.state);
    try emptyBatch(&sweep, &storage, 8 + 4 * interval_ns);
    try testing.expectEqual(State.finished, sweep.state);
}

test "sweep: a row that doesn't open is passed, never read again, and named at the end" {
    var random: TestRandom = .{};
    var keys: Keys = undefined;
    try rotatedKeys(&keys);
    var sweep = TestSweep.init(&random, &keys, 1);
    var storage: TestStorage = .{};
    sweep.tick(&storage, 1);
    const exchange = storage.exchange.?;
    var buffer: [4096]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    try exchange.start(exchange.context, &writer);
    // Sealed for A, but stored in B's row: its associated data doesn't match.
    const moved_row = try sealedUnderPrevious(&random, character_a);
    var read = batchRead(&.{.{ .id = character_b, .sealed = moved_row }});
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try read.feed(exchange.context, exchange.receive, &writer));
    try testing.expectEqual(@as(u32, 1), sweep.unopened);
    sweep.onDone(.{ .tag = job_tag, .result = {} }, 2);
    // The cursor is past B, so the next batch starts after it.
    try testing.expectEqual(State.idle, sweep.state);
    try testing.expectEqual(@as(u64, character_b), sweep.after);
    storage.exchange = null;
    sweep.tick(&storage, 2 + interval_ns);
    const next = storage.exchange.?;
    writer = .init(&buffer);
    try next.start(next.context, &writer);
    var empty = batchRead(&.{});
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try empty.feed(next.context, next.receive, &writer));
    sweep.onDone(.{ .tag = job_tag, .result = {} }, 3 + interval_ns);
    try emptyBatch(&sweep, &storage, 3 + 2 * interval_ns);
    try emptyBatch(&sweep, &storage, 4 + 3 * interval_ns);
    try emptyBatch(&sweep, &storage, 5 + 4 * interval_ns);
    try testing.expectEqual(State.finished, sweep.state);
    try testing.expectEqual(@as(u64, 1), sweep.unopened_total);
}

test "sweep: rows out of character order, or a write that returns two rows, fail the job" {
    var random: TestRandom = .{};
    var keys: Keys = undefined;
    try rotatedKeys(&keys);
    var sweep = TestSweep.init(&random, &keys, 1);
    var storage: TestStorage = .{};
    sweep.tick(&storage, 1);
    var exchange = storage.exchange.?;
    var buffer: [4096]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    try exchange.start(exchange.context, &writer);
    const a = try sealedUnderPrevious(&random, character_a);
    const b = try sealedUnderPrevious(&random, character_b);
    var backwards = batchRead(&.{ .{ .id = character_b, .sealed = b }, .{ .id = character_a, .sealed = a } });
    try testing.expectError(error.ExchangeFailed, backwards.feed(exchange.context, exchange.receive, &writer));
    try testing.expectEqual(@as(?Error, error.RowInvalid), sweep.failure);
    sweep.onDone(.{ .tag = job_tag, .result = error.ExchangeFailed }, 2);
    try testing.expectEqual(@as(u64, 0), sweep.after);

    storage = .{};
    sweep.tick(&storage, 2 + interval_ns);
    exchange = storage.exchange.?;
    writer = .init(&buffer);
    try exchange.start(exchange.context, &writer);
    var read = batchRead(&.{.{ .id = character_a, .sealed = a }});
    try testing.expectEqual(driver.Exchange.Step.pending, try read.feed(exchange.context, exchange.receive, &writer));
    var twice: Backend = .{};
    twice.head(&.{20});
    twice.idRow(character_a);
    twice.idRow(character_a);
    twice.end("UPDATE 2\x00");
    try testing.expectError(error.ExchangeFailed, twice.feed(exchange.context, exchange.receive, &writer));
    try testing.expectEqual(@as(?Error, error.RowsTooMany), sweep.failure);
}

test "sweep: a failed job, a full line and a stopping driver each wait for the next try" {
    var random: TestRandom = .{};
    var keys: Keys = undefined;
    try rotatedKeys(&keys);
    var sweep = TestSweep.init(&random, &keys, 1);
    var storage: TestStorage = .{ .full = true };
    sweep.tick(&storage, 1);
    try testing.expectEqual(State.idle, sweep.state);
    try testing.expectEqual(@as(u64, 1 + interval_ns), sweep.next_at);
    storage = .{ .stopping = true };
    sweep.tick(&storage, 1 + interval_ns);
    try testing.expect(storage.exchange == null);
    storage = .{};
    sweep.tick(&storage, 1 + interval_ns);
    sweep.onDone(.{ .tag = job_tag, .result = error.ConnectionUnavailable }, 2 + interval_ns);
    try testing.expectEqual(State.idle, sweep.state);
    try testing.expectEqual(@as(u64, 1), sweep.batches_failed);

    // No random bytes for a new nonce: the job fails, and the row is tried again later.
    storage = .{};
    sweep.tick(&storage, 2 + 2 * interval_ns);
    const exchange = storage.exchange.?;
    var buffer: [4096]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    try exchange.start(exchange.context, &writer);
    const row = try sealedUnderPrevious(&random, character_a);
    random.refused = true;
    var read = batchRead(&.{.{ .id = character_a, .sealed = row }});
    try testing.expectError(error.ExchangeFailed, read.feed(exchange.context, exchange.receive, &writer));
    try testing.expectEqual(@as(?Error, error.RandomUnavailable), sweep.failure);
    sweep.onDone(.{ .tag = job_tag, .result = error.ExchangeFailed }, 3 + 2 * interval_ns);
    try testing.expectEqual(State.idle, sweep.state);
}
