//! Tests for driver.zig, against a hand-driven I/O type and the stand-in Postgres
//! (stand_in.zig): each test submits through the driver, then completes the operations it
//! chose, one by one, in the order it chose.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const constants = @import("../constants.zig");
const io = @import("../io/root.zig");
const connections = @import("../live/connections.zig");
const wire = @import("wire.zig");
const query = @import("query.zig");
const migrate = @import("migrate.zig");
const roles = @import("roles.zig");
const stand_in = @import("stand_in.zig");
const driver_type = @import("driver.zig");
const StartupAllocator = @import("../startup_allocator.zig").StartupAllocator;

const address = io.Address.ipv4(.{ 127, 0, 0, 1 }, 5432);
const timeouts: @import("pool.zig").Timeouts = .{ .login_ns = 100, .query_ns = 10, .retry_ns = 50 };
const password = "madeUpPostgresPassword0123456789";
const server_options: stand_in.Options = .{ .user = "app", .database = "coalition", .password = password };

/// An I/O type the test completes by hand. Peer operations are counted on the table, as
/// the real types count them.
const Hand = struct {
    table: *connections.Table,
    pending: [pending_max]io.Submission = undefined,
    pending_count: u32 = 0,
    drops: u32 = 0,
    drops_exhausted: bool = false,
    random_refused: bool = false,
    sockets: io.Socket = 100,

    const pending_max = 16;

    pub fn submit(self: *Hand, submission: io.Submission) io.SubmitError!void {
        assert(self.pending_count < pending_max);
        io.real.assertOperationBytes(submission.operation);
        if (io.operationPeer(submission.operation)) |peer| self.table.assertRoomFor(peer, submission.operation);
        self.table.operationSubmitted(submission.operation);
        self.pending[self.pending_count] = submission;
        self.pending_count += 1;
    }

    pub fn randomBytes(self: *Hand, buffer: []u8) io.RandomError!void {
        if (self.random_refused) return error.RandomUnavailable;
        @memset(buffer, 0x5a);
    }

    pub fn drop(self: *Hand, peer: io.PeerId) io.DropError!void {
        assert(self.table.lookup(peer) != null);
        try self.table.dropAdmit(peer);
        self.drops += 1;
        // Every drop fails while set, counted as the real types count them.
        if (self.drops_exhausted) try self.table.dropFailed(peer);
    }

    pub fn release(self: *Hand, peer: io.PeerId) io.ReleaseError!void {
        assert(self.table.lookup(peer) != null);
        _ = try self.table.release(peer);
    }

    /// Takes the oldest pending operation of `kind`.
    fn take(self: *Hand, kind: io.Kind) io.Submission {
        var found: ?u32 = null;
        for (self.pending[0..self.pending_count], 0..) |each, index| {
            if (each.operation == kind and found == null) found = @intCast(index);
        }
        const index = found.?;
        const submission = self.pending[index];
        var at = index;
        while (at + 1 < self.pending_count) : (at += 1) self.pending[at] = self.pending[at + 1];
        self.pending_count -= 1;
        assert(submission.operation == kind);
        return submission;
    }

    /// The new connection's entry, as a connect that worked takes one.
    fn connected(self: *Hand) io.PeerId {
        self.sockets += 1;
        return self.table.acquireConnected(self.sockets) catch unreachable;
    }
};

const Driver = driver_type.Driver(Hand);

/// A job running `SELECT 1`, or failing at its start when told to.
const SelectOne = struct {
    query: query.Query = undefined,
    rows: u32 = 0,
    sqlstate: ?[5]u8 = null,
    fail_start: bool = false,

    fn exchange(self: *SelectOne) driver_type.Exchange {
        return .{ .context = self, .start = start, .receive = receive };
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const self: *SelectOne = @ptrCast(@alignCast(context));
        if (self.fail_start) return error.ExchangeFailed;
        self.query = query.startSimple(writer, "SELECT 1") catch return error.ExchangeFailed;
    }

    fn receive(context: *anyopaque, frame: wire.Frame, _: *wire.Writer) error{ExchangeFailed}!driver_type.Exchange.Step {
        const self: *SelectOne = @ptrCast(@alignCast(context));
        switch (self.query.receive(frame) catch return error.ExchangeFailed) {
            .pending => return .pending,
            .row => {
                self.rows += 1;
                return .pending;
            },
            .done => |outcome| {
                self.sqlstate = outcome.sqlstate;
                return .{ .done = outcome.status };
            },
        }
    }
};

const Fixture = struct {
    startup: StartupAllocator,
    gpa: std.mem.Allocator,
    table: connections.Table,
    hand: Hand,
    driver: Driver,
    schema: u32,
    server: stand_in.StandIn,
    out: [4096]u8,

    fn setUp(self: *Fixture, size: u32) !void {
        const buffers: u64 = @as(u64, size) * (constants.postgres_message_size_max + constants.postgres_send_size_max);
        self.startup = .init(testing.allocator, buffers + 8 * connections.entry_bytes);
        self.gpa = self.startup.allocator();
        self.table = try connections.Table.initReserved(self.gpa, 8, 4);
        self.hand = .{ .table = &self.table };
        self.driver = try Driver.init(&self.startup, &self.hand, &self.table, .{
            .address = address,
            .user = "app",
            .database = "coalition",
            .password = password,
            .size = size,
            .timeouts = timeouts,
            .wait_ns = 30,
        });
        self.startup.finishStartup();
        self.schema = 0;
        self.server = .init(server_options, &self.schema);
    }

    /// Stops the driver if the test left it running, and hands back whatever it still has
    /// out, so every test ends with every slot closed.
    fn tearDown(self: *Fixture) void {
        if (!self.driver.stopping) self.driver.stop(1_000_000);
        var rounds: u32 = 0;
        while (self.hand.pending_count > 0 and rounds < Hand.pending_max) : (rounds += 1) {
            const submission = self.hand.take(self.hand.pending[0].operation);
            const result: io.Result = switch (submission.operation) {
                .connect => .{ .connect = error.Refused },
                .send => .{ .send = error.Canceled },
                .receive => .{ .receive = error.Canceled },
                .cancel => .{ .cancel = 1 },
                .accept, .execute => unreachable, // The driver submits neither.
            };
            self.complete(submission, result, 1_000_000);
        }
        while (self.driver.nextDone()) |_| {}
        assert(self.driver.finished());
        self.startup.beginShutdown();
        self.driver.deinit(self.gpa);
        self.table.deinit(self.gpa);
    }

    fn complete(self: *Fixture, submission: io.Submission, result: io.Result, now: u64) void {
        if (io.operationPeer(submission.operation) != null) self.table.operationCompleted(submission.operation);
        self.driver.onCompletion(.{ .id = submission.id, .result = result }, now);
    }

    /// Completes the pending send whole, has the stand-in answer it, and hands its answer
    /// to the pending receive. Returns the answer's length.
    fn serve(self: *Fixture, now: u64) !u32 {
        const send = self.hand.take(.send);
        const bytes = send.operation.send.bytes;
        var output: stand_in.Output = .{ .buffer = &self.out };
        try testing.expectEqual(@as(u32, @intCast(bytes.len)), try self.server.feed(bytes, &output));
        self.complete(send, .{ .send = @intCast(bytes.len) }, now);
        self.reply(self.out[0..output.length], now);
        return output.length;
    }

    /// Hands `bytes` to the pending receive.
    fn reply(self: *Fixture, bytes: []const u8, now: u64) void {
        const receive = self.hand.take(.receive);
        assert(bytes.len <= receive.operation.receive.buffer.len);
        @memcpy(receive.operation.receive.buffer[0..bytes.len], bytes);
        self.complete(receive, .{ .receive = @intCast(bytes.len) }, now);
    }

    /// Connects and logs in slot 0 at `now`: the startup message, SCRAM's two rounds.
    fn logIn(self: *Fixture, now: u64) !void {
        self.driver.tick(now);
        const connect = self.hand.take(.connect);
        try testing.expectEqual(@as(u64, 100), connect.operation.connect.timeout_ns);
        self.complete(connect, .{ .connect = self.hand.connected() }, now);
        self.server = .init(server_options, &self.schema);
        for (0..3) |_| _ = try self.serve(now);
        try testing.expectEqual(driver_type.Phase.ready, self.driver.phase(0));
        try testing.expectEqual(@as(u32, 1), self.server.logins);
    }
};

test "postgres driver: logs in with SCRAM-SHA-256 and runs a job under its tag" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    try testing.expectEqual(@as(u64, 1), f.driver.counts.logins);
    var job: SelectOne = .{};
    try f.driver.submit(7, job.exchange(), 1);
    f.driver.tick(1);
    try testing.expectEqual(@as(u32, 0), f.driver.waitingCount());
    _ = try f.serve(2);
    const done = f.driver.nextDone().?;
    try testing.expectEqual(@as(u64, 7), done.tag);
    try done.result;
    try testing.expectEqual(@as(u32, 1), job.rows);
    try testing.expectEqual(@as(?[5]u8, null), job.sqlstate);
    try testing.expectEqual(driver_type.Phase.ready, f.driver.phase(0));
    try testing.expectEqual(@as(?driver_type.Done, null), f.driver.nextDone());
}

test "postgres driver: the migrator runs as a job and brings the schema to the binary's version" {
    const Migrator = migrate.Migrator(&migrate.schema);
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    var job: driver_type.MigrationExchange(Migrator) = .{};
    try f.driver.submitTimed(1, job.exchange(), 0, 40);
    f.driver.tick(0);
    // The migration's own timeout, not the query timeout of 10, sets its deadline.
    try testing.expectEqual(@as(u64, 40), f.driver.pool.deadline(0));
    // The table's creation, the read, then one step per migration, each its own round.
    var rounds: u32 = 0;
    while (f.driver.nextDone() == null and rounds < 2 + Migrator.version_latest) : (rounds += 1) _ = try f.serve(1);
    try testing.expectEqual(@as(u32, 2 + Migrator.version_latest), rounds);
    try testing.expectEqual(@as(?u32, Migrator.version_latest), job.version);
    try testing.expectEqual(Migrator.version_latest, f.schema);
    // Again on the migrated database: the read finds the version, and no step runs.
    var again: driver_type.MigrationExchange(Migrator) = .{};
    try f.driver.submit(2, again.exchange(), 2);
    f.driver.tick(2);
    _ = try f.serve(3);
    _ = try f.serve(3);
    try (f.driver.nextDone().?).result;
    try testing.expectEqual(@as(?u32, Migrator.version_latest), again.version);
    try testing.expectEqual(Migrator.version_latest, f.schema);
}

test "postgres driver: the grants run as a job after the migration, as the migrate command runs them" {
    const Migrator = migrate.Migrator(&migrate.schema);
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    f.schema = Migrator.version_latest;
    var job: roles.GrantExchange = .{};
    try f.driver.submit(1, job.exchange(), 0);
    f.driver.tick(0);
    _ = try f.serve(1);
    try (f.driver.nextDone().?).result;
    try testing.expect(job.done);
    try testing.expectEqual(@as(?roles.Error, null), job.failure);
    // The grants change no version.
    try testing.expectEqual(Migrator.version_latest, f.schema);
}

test "postgres driver: the grants fail, naming the SQLSTATE, when the app's own role runs them" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    // Signed in, the stand-in answers as the app's role would: the grants' first statement raises.
    f.server.options.user = constants.postgres_username;
    var job: roles.GrantExchange = .{};
    try f.driver.submit(1, job.exchange(), 0);
    f.driver.tick(0);
    _ = try f.serve(1);
    try testing.expectError(error.ExchangeFailed, (f.driver.nextDone().?).result);
    try testing.expect(!job.done);
    try testing.expectEqual(@as(?roles.Error, error.RoleQueryFailed), job.failure);
    try testing.expectEqual(@as(?[5]u8, "P0001".*), job.failed);
}

/// Runs the server's role check once, on a fresh fixture's logged-in slot, at the
/// stand-in's schema `schema` with the audit log as `audit`, and returns the job. Each
/// check has its own fixture: a failed exchange closes its connection.
fn roleCheck(schema: u32, audit: stand_in.Audit) !roles.CheckExchange(migrate.schema.len) {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    f.schema = schema;
    f.server.options.audit = audit;
    var job: roles.CheckExchange(migrate.schema.len) = .{};
    try f.driver.submit(1, job.exchange(), 0);
    f.driver.tick(0);
    _ = try f.serve(1);
    const done = f.driver.nextDone().?;
    try testing.expectEqual(@as(u64, 1), done.tag);
    done.result catch |err| {
        try testing.expectEqual(error.ExchangeFailed, err);
        try testing.expect(job.failure != null and job.found == null);
        return job;
    };
    try testing.expect(job.found != null and job.failure == null);
    // The check reads; it never changes the version.
    try testing.expectEqual(schema, f.schema);
    return job;
}

test "postgres driver: the server's role check waits for its version and refuses a role that could change the audit log" {
    const latest: u32 = migrate.schema.len;
    // No schema_migrations table yet, then an older schema: wait for the migrate unit.
    try testing.expectEqual(@as(?roles.Found, .older), (try roleCheck(0, .kept_apart)).found);
    try testing.expectEqual(@as(?roles.Found, .older), (try roleCheck(latest - 1, .kept_apart)).found);
    try testing.expectEqual(@as(?roles.Found, .ready), (try roleCheck(latest, .kept_apart)).found);
    try testing.expectEqual(@as(?roles.Error, error.SchemaNewer), (try roleCheck(latest + 1, .kept_apart)).failure);
    try testing.expectEqual(@as(?roles.Error, error.AuditLogOwned), (try roleCheck(latest, .owned)).failure);
    try testing.expectEqual(@as(?roles.Error, error.AuditLogWritable), (try roleCheck(latest, .writable)).failure);
    // An older schema is waited for even when the role could change the log: the check
    // that matters runs on the binary's own version.
    try testing.expectEqual(@as(?roles.Found, .older), (try roleCheck(latest - 1, .owned)).found);
    // A newer schema is refused before the role is looked at.
    try testing.expectEqual(@as(?roles.Error, error.SchemaNewer), (try roleCheck(latest + 1, .owned)).failure);
}

test "postgres driver: a schema one step behind, as the names step left it, runs only the last-seen step" {
    const Migrator = migrate.Migrator(&migrate.schema);
    // The newest step adds the two indexes the speed test's plans asked for, on top of 19,
    // which added the last login and last time in game, and the check-ins.
    const newest = migrate.schema[migrate.schema.len - 1];
    try testing.expectEqual(@as(u32, 20), newest.version);
    try testing.expect(std.mem.startsWith(u8, newest.sql, @import("../admin/group_reads.zig").name_index_sql));
    try testing.expect(std.mem.endsWith(u8, newest.sql, @import("../admin/leave_list.zig").leave_index_sql));
    const before = migrate.schema[migrate.schema.len - 2].sql;
    try testing.expect(std.mem.startsWith(u8, before, @import("../esi/online.zig").schema_sql));
    try testing.expect(std.mem.endsWith(u8, before, @import("../admin/checkin.zig").schema_sql));
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    f.schema = newest.version - 1;
    var job: driver_type.MigrationExchange(Migrator) = .{};
    try f.driver.submitTimed(1, job.exchange(), 0, 40);
    f.driver.tick(0);
    // The table's creation, the read, then the one step left.
    var rounds: u32 = 0;
    while (f.driver.nextDone() == null and rounds < 2 + Migrator.version_latest) : (rounds += 1) _ = try f.serve(1);
    try testing.expectEqual(@as(u32, 3), rounds);
    try testing.expectEqual(@as(?u32, newest.version), job.version);
    try testing.expectEqual(newest.version, f.schema);
}

test "postgres driver: a migration that finds an applied step changed fails, naming the step" {
    const Migrator = migrate.Migrator(&migrate.schema);
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    f.schema = Migrator.version_latest;
    f.server.options.changed = 1;
    var job: driver_type.MigrationExchange(Migrator) = .{};
    try f.driver.submitTimed(1, job.exchange(), 0, 40);
    f.driver.tick(0);
    // The table's creation, then the read, which names the changed step.
    _ = try f.serve(1);
    _ = try f.serve(1);
    try testing.expectError(error.ExchangeFailed, (f.driver.nextDone().?).result);
    try testing.expectEqual(@as(?migrate.Error, error.StepChanged), job.failure);
    try testing.expectEqual(@as(?u32, 1), job.changed);
    try testing.expectEqual(@as(?u32, null), job.version);
    try testing.expectEqual(@as(?[5]u8, null), job.sqlstate);
    // Nothing was applied.
    try testing.expectEqual(Migrator.version_latest, f.schema);
}

test "postgres driver: a refused login closes the slot, which connects again a retry wait later" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    f.driver.tick(0);
    f.complete(f.hand.take(.connect), .{ .connect = f.hand.connected() }, 0);
    var wrong = server_options;
    wrong.password = "anotherPasswordEntirely0123456789";
    f.server = .init(wrong, &f.schema);
    _ = try f.serve(0);
    _ = try f.serve(0);
    _ = try f.serve(0); // The proof is wrong: Postgres answers FATAL.
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    try testing.expectEqual(@as(u64, 1), f.driver.counts.login_failures);
    try testing.expectEqual(@as(u32, 0), f.table.count());
    f.driver.tick(49);
    try testing.expectEqual(@as(u32, 0), f.hand.pending_count);
    f.driver.tick(50);
    try testing.expectEqual(driver_type.Phase.connecting, f.driver.phase(0));
    // No random bytes for the nonce: the login can't start, and the slot waits again.
    f.hand.random_refused = true;
    f.complete(f.hand.take(.connect), .{ .connect = f.hand.connected() }, 51);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    try testing.expectEqual(@as(u64, 2), f.driver.counts.login_failures);
    try testing.expectEqual(@as(u32, 0), f.hand.pending_count);
}

test "postgres driver: a job with no connection free within the wait ends as unavailable" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    var job: SelectOne = .{};
    try f.driver.submit(3, job.exchange(), 0);
    f.driver.tick(0);
    const connect = f.hand.take(.connect);
    f.driver.tick(29);
    try testing.expectEqual(@as(?driver_type.Done, null), f.driver.nextDone());
    f.driver.tick(30);
    try testing.expectError(error.ConnectionUnavailable, f.driver.nextDone().?.result);
    try testing.expectEqual(@as(u64, 1), f.driver.counts.unavailable);
    f.complete(connect, .{ .connect = error.Refused }, 31);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    try testing.expectEqual(@as(u64, 1), f.driver.counts.connect_failures);
}

test "postgres driver: a job past its deadline times out, its connection drains and connects again" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    var job: SelectOne = .{};
    try f.driver.submit(4, job.exchange(), 0);
    f.driver.tick(0);
    const send = f.hand.take(.send);
    f.complete(send, .{ .send = @intCast(send.operation.send.bytes.len) }, 1);
    f.driver.tick(9);
    try testing.expectEqual(@as(?driver_type.Done, null), f.driver.nextDone());
    f.hand.drops_exhausted = true; // Every drop fails, so once they run out a cancel goes.
    f.driver.tick(10);
    try testing.expectError(error.TimedOut, f.driver.nextDone().?.result);
    try testing.expectEqual(driver_type.Phase.draining, f.driver.phase(0));
    var tick: u64 = 11;
    while (tick < 10 + constants.io_drop_attempts_max) : (tick += 1) f.driver.tick(tick);
    try testing.expectEqual(constants.io_drop_attempts_max, f.hand.drops);
    try testing.expectEqual(@as(u64, 1), f.driver.counts.cancels);
    const cancel = f.hand.take(.cancel);
    f.complete(f.hand.take(.receive), .{ .receive = error.Canceled }, 11);
    try testing.expectEqual(@as(u32, 1), f.table.count()); // The cancel is still out.
    f.complete(cancel, .{ .cancel = 1 }, 11);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    try testing.expectEqual(@as(u32, 0), f.table.count());
    // Expired at 10: it connects again at 60, not before.
    f.driver.tick(59);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    f.driver.tick(60);
    try testing.expectEqual(driver_type.Phase.connecting, f.driver.phase(0));
    f.complete(f.hand.take(.connect), .{ .connect = error.TimedOut }, 61);
}

test "postgres driver: bytes while idle, or Postgres closing the connection, close the slot" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    // A FATAL from an admin ending the session, nothing having asked for it.
    f.reply("E\x00\x00\x00\x05\x00", 1);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    try testing.expectEqual(@as(u64, 0), f.driver.counts.lost);
    try f.logIn(60);
    f.reply("", 61); // End of stream.
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    try testing.expectEqual(@as(u32, 0), f.table.count());
}

test "postgres driver: an exchange that fails at its start keeps the connection, one failing later loses it" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    var refused: SelectOne = .{ .fail_start = true };
    try f.driver.submit(1, refused.exchange(), 0);
    f.driver.tick(0);
    try testing.expectError(error.ExchangeFailed, f.driver.nextDone().?.result);
    try testing.expectEqual(driver_type.Phase.ready, f.driver.phase(0));
    try testing.expectEqual(@as(u32, 1), f.hand.pending_count); // Only the receive.
    var broken: SelectOne = .{};
    try f.driver.submit(2, broken.exchange(), 1);
    f.driver.tick(1);
    const send = f.hand.take(.send);
    f.complete(send, .{ .send = @intCast(send.operation.send.bytes.len) }, 1);
    // A data row with no row description before it: the query refuses it.
    f.reply("D\x00\x00\x00\x06\x00\x00", 2);
    try testing.expectError(error.ExchangeFailed, f.driver.nextDone().?.result);
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    try testing.expectEqual(@as(u64, 2), f.driver.counts.failed);
}

test "postgres driver: a job left inside a transaction is done, and its connection is closed" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    var job: SelectOne = .{};
    try f.driver.submit(1, job.exchange(), 0);
    f.driver.tick(0);
    const send = f.hand.take(.send);
    f.complete(send, .{ .send = @intCast(send.operation.send.bytes.len) }, 1);
    f.reply("C\x00\x00\x00\x0aBEGIN\x00Z\x00\x00\x00\x05T", 1);
    try (f.driver.nextDone().?).result;
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
    // Closed by the pool, not by a failure: it connects again on the next tick.
    f.driver.tick(2);
    try testing.expectEqual(driver_type.Phase.connecting, f.driver.phase(0));
    f.complete(f.hand.take(.connect), .{ .connect = error.Refused }, 3);
}

test "postgres driver: an answer split byte by byte, a short send finished, and bytes past it close" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    try f.logIn(0);
    var job: SelectOne = .{};
    try f.driver.submit(1, job.exchange(), 0);
    f.driver.tick(0);
    const first = f.hand.take(.send);
    const bytes = first.operation.send.bytes;
    f.complete(first, .{ .send = 3 }, 1);
    const rest = f.hand.take(.send);
    try testing.expectEqual(bytes.len - 3, rest.operation.send.bytes.len);
    var output: stand_in.Output = .{ .buffer = &f.out };
    try testing.expectEqual(@as(u32, @intCast(bytes.len)), try f.server.feed(bytes, &output));
    f.complete(rest, .{ .send = @intCast(rest.operation.send.bytes.len) }, 1);
    for (f.out[0..output.length]) |byte| f.reply(&.{byte}, 2);
    try (f.driver.nextDone().?).result;
    try testing.expectEqual(@as(u32, 1), job.rows);
    try testing.expectEqual(driver_type.Phase.ready, f.driver.phase(0));
    // A second answer with a byte past its ReadyForQuery: nothing asked for that byte.
    try f.driver.submit(2, job.exchange(), 3);
    f.driver.tick(3);
    output = .{ .buffer = &f.out };
    const again = f.hand.take(.send);
    _ = try f.server.feed(again.operation.send.bytes, &output);
    f.complete(again, .{ .send = @intCast(again.operation.send.bytes.len) }, 3);
    f.out[output.length] = 'Z';
    f.reply(f.out[0 .. output.length + 1], 3);
    try (f.driver.nextDone().?).result;
    try testing.expectEqual(driver_type.Phase.closed, f.driver.phase(0));
}

test "postgres driver: stop ends waiting and running jobs, closes every slot and connects none again" {
    var f: Fixture = undefined;
    try f.setUp(2);
    defer f.tearDown();
    try f.logIn(0);
    // Slot 1 is still connecting when the stop comes.
    const connecting = f.hand.take(.connect);
    var running: SelectOne = .{};
    var waiting: SelectOne = .{};
    try f.driver.submit(1, running.exchange(), 1);
    f.driver.tick(1);
    try f.driver.submit(2, waiting.exchange(), 1);
    try testing.expect(!f.driver.finished());
    f.driver.stop(2);
    try testing.expectError(error.ConnectionUnavailable, f.driver.nextDone().?.result);
    try testing.expectError(error.ConnectionLost, f.driver.nextDone().?.result);
    try testing.expectEqual(driver_type.Phase.draining, f.driver.phase(0));
    try testing.expectEqual(driver_type.Phase.draining, f.driver.phase(1));
    try testing.expect(!f.driver.finished());
    f.complete(f.hand.take(.send), .{ .send = error.Canceled }, 3);
    f.complete(f.hand.take(.receive), .{ .receive = error.Canceled }, 3);
    f.complete(connecting, .{ .connect = f.hand.connected() }, 3);
    try testing.expect(f.driver.finished());
    try testing.expectEqual(@as(u32, 0), f.table.count());
    f.driver.tick(1_000);
    try testing.expectEqual(@as(u32, 0), f.hand.pending_count);
    try testing.expect(f.driver.finished());
}

test "postgres driver: a full line refuses at once, and only the driver's ids are its own" {
    var f: Fixture = undefined;
    try f.setUp(1);
    defer f.tearDown();
    var job: SelectOne = .{};
    for (0..driver_type.jobs_max) |tag| try f.driver.submit(tag, job.exchange(), 0);
    try testing.expectError(error.QueueFull, f.driver.submit(0, job.exchange(), 0));
    f.driver.stop(0);
    var taken: u32 = 0;
    while (f.driver.nextDone()) |_| taken += 1;
    try testing.expectEqual(driver_type.jobs_max, taken);
    try testing.expect(f.driver.finished());
    try testing.expect(!Driver.owns(5));
    try testing.expect(!Driver.owns((1 << 16) | 0xff00));
    try testing.expect(Driver.owns((1 << 16) | driver_type.id_index_first));
    try testing.expect(!Driver.owns((1 << 16) | (driver_type.id_index_first + driver_type.slots_max)));
}
