//! The startup check of the token rows against the key file (roadmap core 38).
//!
//! Job:
//!   Before the server takes a request, read which keys token rows are sealed under and
//!   every key's check value, and refuse to start when the key file can't open what is
//!   stored: a key some token row uses that the file doesn't hold (`KeyInUseMissing`), a
//!   key in the file whose check value doesn't open under it (`KeyCheckFailed`), or a key
//!   in the file that has no check value (`KeyCheckMissing`).
//!
//!   One case writes check values instead of refusing: a database with no check value at
//!   all and no token row, which is a fresh install's first start. Each key in the file
//!   gets its check value, so every later start checks it. Once any check value exists, a
//!   missing one is always refused, whether or not token rows use its key; the rotation
//!   step that adds a key writes that key's check value. A check value whose key the file
//!   no longer holds belongs to a retired key and is not checked.
//!
//!   The job is a driver exchange (pg/driver.zig) of up to four extended queries in turn:
//!   `KeysInUse`, `Checks`, then on a fresh install one `InsertCheck` per key, each of
//!   which must write its row: one that finds a row already there (another start won the
//!   race) is refused, so no key starts unchecked. The check values it may write are sealed
//!   before it is submitted, since sealing draws random bytes from the I/O boundary and an
//!   exchange has none.
//!
//! Inputs:
//!   The keys; the rows Postgres returns (untrusted, parsed with named errors).
//!
//! Outputs:
//!   The job ends done, or with `error.ExchangeFailed` and `failure` naming why.
//!
//! Limits: at most 256 rows from each read, one per key ID; `token_keys_max` inserts.

const std = @import("std");
const assert = std.debug.assert;
const io = @import("../io/root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const keys_file = @import("keys.zig");
const seal = @import("seal.zig");
const store = @import("store.zig");

const Keys = keys_file.Keys;
const keys_max = keys_file.keys_max;

/// One bit per key ID.
pub const KeySet = std.bit_set.Static(256);

/// Rows either read may return: one per key ID the tables' checks allow.
pub const rows_max: u32 = 256;

pub const Error = store.RowError || query.Error || error{
    /// A token row or a queued email is sealed under a key the key file doesn't hold.
    KeyInUseMissing,
    /// A key the file holds has no check value, on a database that isn't a fresh install.
    KeyCheckMissing,
    /// A check value written on a fresh install found one already there.
    KeyCheckRaced,
    /// A key's check value doesn't open under the key the file holds with its ID.
    KeyCheckFailed,
    /// A read returned more rows than there are key IDs, or an insert other than one.
    RowsTooMany,
    /// Postgres refused a query (its SQLSTATE in `Job.sqlstate`).
    QueryRefused,
};

/// What the two reads found, and the verdict on them. No I/O: the job feeds it rows.
pub const Audit = struct {
    in_use: KeySet = .empty,
    checked: KeySet = .empty,
    in_use_rows: u32 = 0,
    check_rows: u32 = 0,

    /// One row of `KeysInUse`.
    pub fn keyInUse(audit: *Audit, field: ?[]const u8) Error!void {
        assert(audit.in_use_rows <= rows_max);
        if (audit.in_use_rows == rows_max) return error.RowsTooMany;
        audit.in_use_rows += 1;
        const id = try store.decodeKeyId(field);
        audit.in_use.set(id);
        assert(audit.in_use.count() <= audit.in_use_rows);
    }

    /// One row of `Checks`: opened when the file holds its key, kept unchecked when not.
    pub fn checkRow(audit: *Audit, keys: *const Keys, fields: [5]?[]const u8) Error!void {
        assert(audit.check_rows <= rows_max);
        assert(keys.count >= 1);
        if (audit.check_rows == rows_max) return error.RowsTooMany;
        audit.check_rows += 1;
        const stored = try store.decodeSealed(fields);
        if (keys.find(stored.key_id) == null) return; // A retired key's check value.
        seal.openCheck(keys, stored) catch return error.KeyCheckFailed;
        audit.checked.set(stored.key_id);
    }

    /// The keys in the file that need a check value written (every key on a fresh
    /// install, none otherwise), or why the start is refused. A key in use missing is
    /// named before a check value missing.
    pub fn verdict(audit: *const Audit, keys: *const Keys) Error!KeySet {
        assert(keys.count >= 1 and keys.count <= keys_max);
        assert(audit.checked.count() <= audit.check_rows);
        var used = audit.in_use.iterator(.{});
        var visited: u32 = 0;
        while (used.next()) |id| : (visited += 1) {
            if (keys.find(@intCast(id)) == null) return error.KeyInUseMissing;
        }
        assert(visited == audit.in_use.count());
        const fresh = audit.check_rows == 0 and audit.in_use_rows == 0;
        var missing: KeySet = .empty;
        for (keys.ids[0..keys.count]) |id| {
            if (audit.checked.isSet(id)) continue;
            if (!fresh) return error.KeyCheckMissing;
            missing.set(id);
        }
        assert(!fresh or missing.count() == keys.count);
        return missing;
    }
};

const Phase = enum(u8) { in_use, checks, insert, done };

/// The check as one driver job. Fill it with `init`, submit `exchange()`, and read
/// `failure` when the job ends with `error.ExchangeFailed`.
pub const Job = struct {
    keys: *const Keys,
    /// A check value for each key in the file, by its index there, sealed by `init`.
    fresh: [keys_max]seal.Sealed,
    audit: Audit,
    phase: Phase,
    query: query.Query,
    /// Keys needing a check value, once the reads are in; and the next index to look at.
    missing: KeySet,
    next_index: u8,
    inserted: u8,
    failure: ?Error,
    sqlstate: ?[5]u8,

    /// Seals a check value for each key in the file, ready for the job to write the ones
    /// that turn out to be new.
    pub fn init(comptime IO: type, io_instance: *IO, keys: *const Keys, out: *Job) seal.SealError!void {
        assert(keys.count >= 1 and keys.count <= keys_max);
        out.* = .{
            .keys = keys,
            .fresh = undefined,
            .audit = .{},
            .phase = .in_use,
            .query = undefined,
            .missing = .empty,
            .next_index = 0,
            .inserted = 0,
            .failure = null,
            .sqlstate = null,
        };
        for (keys.ids[0..keys.count], out.fresh[0..keys.count]) |id, *fresh| {
            try seal.sealCheck(IO, io_instance, keys, id, fresh);
        }
        assert(out.fresh[0].key_id == keys.current());
    }

    pub fn exchange(self: *Job) driver.Exchange {
        assert(self.phase == .in_use);
        assert(self.failure == null);
        return .{ .context = self, .start = start, .receive = receive };
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(self.phase == .in_use and self.failure == null);
        self.query = query.startExtended(writer, store.KeysInUse, &.{}) catch |err| return self.fail(err);
        assert(writer.written().len > 0);
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const self: *Job = @ptrCast(@alignCast(context));
        assert(self.phase != .done and self.failure == null);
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

    /// One row of the current query. Its column count is the statement's: query.zig
    /// refuses any other description, so only the insert's returned key ID is read back.
    fn takeRow(self: *Job, row: *query.Row) Error!void {
        assert(self.phase != .done);
        assert(row.taken == 0);
        switch (self.phase) {
            .in_use => try self.audit.keyInUse(try row.field()),
            .checks => {
                var fields: [5]?[]const u8 = undefined;
                for (&fields) |*field| field.* = try row.field();
                try self.audit.checkRow(self.keys, fields);
            },
            .insert => {
                const index = self.next_index - 1;
                if (try store.decodeKeyId(try row.field()) != self.keys.ids[index]) return error.RowInvalid;
            },
            .done => unreachable,
        }
    }

    /// Starts the next query once one has ended with `rows` rows, or ends the job.
    fn advance(self: *Job, rows: u64, writer: *wire.Writer) Error!driver.Exchange.Step {
        assert(self.phase != .done);
        assert(self.next_index <= self.keys.count);
        switch (self.phase) {
            .in_use => {
                self.phase = .checks;
                self.query = try query.startExtended(writer, store.Checks, &.{});
                return .pending;
            },
            .checks => {
                self.missing = try self.audit.verdict(self.keys);
                self.phase = .insert;
            },
            .insert => {
                // `ON CONFLICT DO NOTHING` returns no row when the key's row was there.
                if (rows == 0) return error.KeyCheckRaced;
                if (rows != 1) return error.RowsTooMany;
                self.inserted += 1;
            },
            .done => unreachable,
        }
        while (self.next_index < self.keys.count) {
            const index = self.next_index;
            self.next_index += 1;
            if (!self.missing.isSet(self.keys.ids[index])) continue;
            const parameters = store.insertCheckParameters(&self.fresh[index]);
            self.query = try query.startExtended(writer, store.InsertCheck, &parameters);
            return .pending;
        }
        assert(self.inserted == self.missing.count());
        self.phase = .done;
        return .{ .done = .idle };
    }

    fn fail(self: *Job, err: Error) error{ExchangeFailed} {
        assert(self.failure == null);
        assert(self.phase != .done);
        self.failure = err;
        return error.ExchangeFailed;
    }
};

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const TestRandom = struct {
    prng: std.Random.DefaultPrng = .init(0x5eed),

    pub fn randomBytes(self: *TestRandom, buffer: []u8) io.RandomError!void {
        assert(buffer.len > 0);
        self.prng.random().bytes(buffer);
    }
};

const Backend = @import("test_backend.zig").Backend;

fn testKeys(comptime count: u8, first_id: u8, out: *Keys) !void {
    const file = keys_file.testFile(count, first_id);
    try Keys.parse(&file, out);
}

/// Runs the job through both reads with `in_use` and `checks` as the rows, and returns the
/// step the second read's end gives, with the job's writer left holding what it wrote.
fn runReads(job: *Job, writer: *wire.Writer, in_use: []const i16, checks: []const seal.Sealed) error{ExchangeFailed}!driver.Exchange.Step {
    try Job.start(job, writer);
    var reads: Backend = .{};
    reads.head(&.{21});
    for (in_use) |id| reads.keyRow(id);
    reads.end("SELECT\x00");
    reads.head(&.{ 21, 21, 17, 17, 17 });
    for (checks) |*check| reads.checkRow(check);
    reads.end("SELECT\x00");
    return reads.feed(job, Job.receive, writer);
}

/// One `InsertCheck`'s answer: the key ID it wrote, or no row when one was there.
fn insertAnswer(key_id: ?i16) Backend {
    var backend: Backend = .{};
    backend.head(&.{21});
    if (key_id) |id| backend.keyRow(id);
    backend.end(if (key_id == null) "INSERT 0 0\x00" else "INSERT 0 1\x00");
    return backend;
}

test "check: a fresh install's first start writes every key's check value" {
    var keys: Keys = undefined;
    try testKeys(2, 4, &keys);
    var random: TestRandom = .{};
    var job: Job = undefined;
    try Job.init(TestRandom, &random, &keys, &job);
    var buffer: [4096]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    try testing.expectEqual(driver.Exchange.Step.pending, try runReads(&job, &writer, &.{}, &.{}));
    try testing.expectEqual(Phase.insert, job.phase);
    try testing.expect(job.missing.isSet(4) and job.missing.isSet(5));
    var first = insertAnswer(4);
    try testing.expectEqual(driver.Exchange.Step.pending, try first.feed(&job, Job.receive, &writer));
    var second = insertAnswer(5);
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try second.feed(&job, Job.receive, &writer));
    try testing.expectEqual(@as(u8, 2), job.inserted);
}

test "check: an insert that finds a check value already there, or names another key, is refused" {
    var keys: Keys = undefined;
    try testKeys(1, 4, &keys);
    var random: TestRandom = .{};
    var buffer: [4096]u8 = undefined;
    const answers = [_]struct { key_id: ?i16, expected: Error }{
        .{ .key_id = null, .expected = error.KeyCheckRaced },
        .{ .key_id = 9, .expected = error.RowInvalid },
    };
    for (answers) |answer| {
        var job: Job = undefined;
        try Job.init(TestRandom, &random, &keys, &job);
        var writer: wire.Writer = .init(&buffer);
        try testing.expectEqual(driver.Exchange.Step.pending, try runReads(&job, &writer, &.{}, &.{}));
        var inserted = insertAnswer(answer.key_id);
        try testing.expectError(error.ExchangeFailed, inserted.feed(&job, Job.receive, &writer));
        try testing.expectEqual(@as(?Error, answer.expected), job.failure);
    }
}

test "check: a database whose keys all check out starts with nothing written" {
    // Key IDs other than the row version, so a column read in the wrong order fails.
    var keys: Keys = undefined;
    try testKeys(2, 4, &keys);
    var random: TestRandom = .{};
    var job: Job = undefined;
    try Job.init(TestRandom, &random, &keys, &job);
    var buffer: [4096]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    const checks = [_]seal.Sealed{ job.fresh[0], job.fresh[1] };
    const step = try runReads(&job, &writer, &.{ 4, 5 }, &checks);
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, step);
    try testing.expectEqual(@as(u8, 0), job.inserted);
}

test "check: a retired key's check value is kept and not checked" {
    var keys: Keys = undefined;
    try testKeys(2, 1, &keys);
    var other: Keys = undefined;
    try testKeys(1, 9, &other);
    var random: TestRandom = .{};
    var retired: seal.Sealed = undefined;
    try seal.sealCheck(TestRandom, &random, &other, 9, &retired);
    var job: Job = undefined;
    try Job.init(TestRandom, &random, &keys, &job);
    var buffer: [4096]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    const checks = [_]seal.Sealed{ job.fresh[0], retired, job.fresh[1] };
    try testing.expectEqual(driver.Exchange.Step{ .done = .idle }, try runReads(&job, &writer, &.{1}, &checks));
    try testing.expectEqual(@as(u8, 0), job.inserted);
}

test "check: each way the key file and the rows disagree is refused by name" {
    var keys: Keys = undefined;
    try testKeys(2, 1, &keys);
    var other: Keys = undefined;
    try testKeys(1, 1, &other);
    other.bytes[0][0] ^= 0xff; // Key ID 1, but other bytes.
    var random: TestRandom = .{};
    var wrong: seal.Sealed = undefined;
    try seal.sealCheck(TestRandom, &random, &other, 1, &wrong);
    var buffer: [4096]u8 = undefined;
    var job: Job = undefined;
    const Case = struct { in_use: []const i16, checks: []const seal.Sealed, expected: Error };
    try Job.init(TestRandom, &random, &keys, &job);
    const good = job.fresh;
    const cases = [_]Case{
        // Rows under key 3, which the file lacks.
        .{ .in_use = &.{ 1, 3 }, .checks = &.{ good[0], good[1] }, .expected = error.KeyInUseMissing },
        // Key 1's check value was made with other bytes.
        .{ .in_use = &.{}, .checks = &.{ wrong, good[1] }, .expected = error.KeyCheckFailed },
        // Rows under key 2, which has no check value.
        .{ .in_use = &.{2}, .checks = &.{good[0]}, .expected = error.KeyCheckMissing },
        // A deleted check row, for the current key no token row uses yet.
        .{ .in_use = &.{}, .checks = &.{good[1]}, .expected = error.KeyCheckMissing },
        // Every check row deleted while token rows remain: no fresh install.
        .{ .in_use = &.{1}, .checks = &.{}, .expected = error.KeyCheckMissing },
        // Both: a key in use missing is named before a check value missing.
        .{ .in_use = &.{ 2, 7 }, .checks = &.{good[0]}, .expected = error.KeyInUseMissing },
        // A key ID outside a byte.
        .{ .in_use = &.{300}, .checks = &.{}, .expected = error.KeyIdInvalid },
    };
    for (cases) |case| {
        try Job.init(TestRandom, &random, &keys, &job);
        var writer: wire.Writer = .init(&buffer);
        try testing.expectError(error.ExchangeFailed, runReads(&job, &writer, case.in_use, case.checks));
        try testing.expectEqual(@as(?Error, case.expected), job.failure);
    }
}

test "check: a refused query and too many rows fail the job" {
    var keys: Keys = undefined;
    try testKeys(1, 1, &keys);
    var random: TestRandom = .{};
    var job: Job = undefined;
    try Job.init(TestRandom, &random, &keys, &job);
    var buffer: [4096]u8 = undefined;
    var writer: wire.Writer = .init(&buffer);
    try Job.start(&job, &writer);
    var refused: Backend = .{};
    refused.message('E', "SERROR\x00C42P01\x00Mrelation does not exist\x00\x00");
    refused.message('Z', "I");
    try testing.expectError(error.ExchangeFailed, refused.feed(&job, Job.receive, &writer));
    try testing.expectEqual(@as(?Error, error.QueryRefused), job.failure);
    try testing.expectEqualStrings("42P01", &job.sqlstate.?);

    var audit: Audit = .{};
    var id: i16 = 0;
    while (id < rows_max) : (id += 1) try audit.keyInUse(&int2(@intCast(@mod(id, 256))));
    try testing.expectError(error.RowsTooMany, audit.keyInUse(&int2(0)));
}

fn int2(value: i16) [2]u8 {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(i16, &bytes, value, .big);
    return bytes;
}
