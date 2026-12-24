//! The loop's side of the Postgres pool (roadmap core 11).
//!
//! Job:
//!   Drive the pool's connections (pool.zig) over the I/O boundary: connect each slot to
//!   Postgres's address, log in with SCRAM-SHA-256 (startup.zig), run each job's messages
//!   and read its answers, each under the pool's deadline, and connect a closed slot again
//!   once its retry wait has passed. Jobs wait in a bounded line for a logged-in
//!   connection; one that finds none free within `Settings.wait_ns` ends with
//!   `error.ConnectionUnavailable`, so nothing waits unbounded while Postgres is down or
//!   restarting.
//!
//! A job is an `Exchange`: something that writes its first messages, then takes the
//! server's answers one message at a time, writing more when it needs to, until the
//! ReadyForQuery that ends it. A query (query.zig) and the migrator (migrate.zig) are both
//! exchanges. Its rows are handed to it as they arrive, as slices of the connection's
//! receive buffer valid only during that call.
//!
//! Generic over the I/O type (`comptime IO: type`), so the simulator drives this code and
//! the server the real ring, exactly as the Valkey driver (src/valkey/driver.zig): the loop
//! polls the I/O type and hands each completion whose id `owns` to `onCompletion`, then
//! calls `tick` once a tick. Operation ids are a serial above 16 bits that hold
//! `id_index_first` plus the slot, an index no connection table reaches.
//!
//! Each logged-in connection keeps a receive in flight, so Postgres closing it while it
//! idles (a restart, an admin ending the session) is seen at once and the slot connects
//! again. A slot has at most that receive and one connect or send in flight, plus one
//! cancel while it drains. A slot whose deadline passes, or whose connection fails, is
//! dropped (a cancel once its drops run out) and its entry released once its operations
//! are back. Bytes nothing asked for (while idle) break the protocol: the connection is
//! closed. So does a job left inside a transaction (pool.zig), and any error a job's
//! exchange returns, since the connection's place in the protocol is then unknown.
//!
//! Stopping: `stop` ends every job still waiting for a connection, closes every slot (a
//! job on one ends with `error.ConnectionLost`) and connects none again; `finished` says
//! when every operation is back, every entry released and every result taken.
//!
//! Inputs:
//!   Settings at startup; jobs with the caller's tags; completions; the monotonic time.
//!
//! Outputs:
//!   Each job ends exactly once, taken from `nextDone` in the order they ended: done, or
//!   why not.
//!
//! Limits (src/constants.zig):
//!   postgres_connections_max, postgres_message_size_max, postgres_send_size_max,
//!   postgres_jobs_max, postgres_connection_wait_ns, and the pool's timeouts.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const io = @import("../io/root.zig");
const connections = @import("../live/connections.zig");
const wire = @import("wire.zig");
const scram = @import("scram.zig");
const startup_type = @import("startup.zig");
const query = @import("query.zig");
const pool_type = @import("pool.zig");
const migrate = @import("migrate.zig");
const StartupAllocator = @import("../startup_allocator.zig").StartupAllocator;

pub const slots_max: u32 = pool_type.slots_max;
pub const jobs_max: u32 = constants.postgres_jobs_max;
const receive_size = constants.postgres_message_size_max;
const send_size = constants.postgres_send_size_max;
/// The most one receive may name: what the I/O types take (`io.real`).
const receive_chunk_max: u32 = constants.http_request_size_max;
/// The most frames one receive can complete: each is at least a header long.
const frames_per_receive_max: u32 = receive_chunk_max / wire.header_size + 1;

/// The index an operation id carries for slot 0; slot n carries this plus n. Above the
/// Valkey driver's, which starts at 0xff00 (src/live/server.zig checks they never meet).
pub const id_index_first: u32 = 0xff40;
const index_mask: io.OperationId = std.math.maxInt(u16);
const serial_max: u64 = std.math.maxInt(u48);

comptime {
    assert(constants.connection_table_size_max <= id_index_first);
    assert(id_index_first + slots_max < std.math.maxInt(u16));
    assert(jobs_max > 0 and slots_max > 0);
    assert(send_size <= constants.http_response_size_max);
    assert(receive_chunk_max < receive_size);
}

pub const Settings = struct {
    address: io.Address,
    user: []const u8,
    database: []const u8,
    password: []const u8,
    /// Connections, 1 to `slots_max`.
    size: u32 = slots_max,
    timeouts: pool_type.Timeouts = .{},
    wait_ns: u64 = constants.postgres_connection_wait_ns,
};

/// What the driver needs of a job. `start` writes its first messages; `receive` takes one
/// backend message and may write more. Either returning an error ends the job with
/// `error.ExchangeFailed`: the exchange keeps why. `receive` returns `.done` with the
/// transaction status of the ReadyForQuery that ended the job.
pub const Exchange = struct {
    context: *anyopaque,
    start: *const fn (context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void,
    receive: *const fn (context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!Step,

    pub const Step = union(enum) { pending, done: query.TransactionStatus };
};

/// Why a job didn't finish. `ConnectionUnavailable`: no logged-in connection came free
/// within the wait. `TimedOut`: its answer didn't end within the query timeout; the
/// connection was closed. `ConnectionLost`: the connection failed, closed or broke the
/// protocol while the job was on it. `ExchangeFailed`: the job's own exchange returned an
/// error, and keeps why.
pub const JobError = error{ ConnectionUnavailable, TimedOut, ConnectionLost, ExchangeFailed };

pub const SubmitError = error{QueueFull};

pub const PasswordError = error{
    /// Shorter than `postgres_password_size_min`, which deploy/postgres/app-role.sh refuses.
    PasswordTooShort,
    /// Longer than `postgres_credential_size_max`.
    PasswordTooLong,
    /// Holds a byte other than a letter or a digit, as deploy/postgres/app-role.sh requires.
    PasswordInvalid,
};

/// Checks a password read at startup against the rules the role's script applies, so a
/// password the role could never have been given is refused by name at once instead of
/// failing every login.
pub fn checkPassword(password: []const u8) PasswordError!void {
    if (password.len < constants.postgres_password_size_min) return error.PasswordTooShort;
    if (password.len > constants.postgres_credential_size_max) return error.PasswordTooLong;
    for (password) |byte| if (!std.ascii.isAlphanumeric(byte)) return error.PasswordInvalid;
    // SCRAM takes it as it is: printable ASCII needs no SASLprep.
    assert(scram.passwordSupported(password));
    assert(password.len > 0);
}

test "driver: checkPassword takes letters and digits within the length limits only" {
    const shortest: [constants.postgres_password_size_min]u8 = @splat('a');
    const longest: [constants.postgres_credential_size_max]u8 = @splat('Z');
    try checkPassword(&shortest);
    try checkPassword(&longest);
    try std.testing.expectError(error.PasswordTooShort, checkPassword(shortest[1..]));
    try std.testing.expectError(error.PasswordTooShort, checkPassword(""));
    const too_long: [constants.postgres_credential_size_max + 1]u8 = @splat('a');
    try std.testing.expectError(error.PasswordTooLong, checkPassword(&too_long));
    var bad = shortest;
    for ([_]u8{ ' ', '-', '\n', 0, 0xff }) |byte| {
        bad[7] = byte;
        try std.testing.expectError(error.PasswordInvalid, checkPassword(&bad));
    }
}

pub const Done = struct {
    tag: u64,
    result: JobError!void,
};

/// What submits jobs while the server serves: the loop calls `tick` once a tick, before
/// the driver's own, and hands `done` each job the driver ended. The token sweep is the
/// one such owner (tokens/sweep.zig).
pub fn Jobs(comptime IO: type) type {
    return struct {
        context: *anyopaque,
        tick: *const fn (context: *anyopaque, storage: *Driver(IO), now: u64) void,
        done: *const fn (context: *anyopaque, done: Done, now: u64) void,
    };
}

pub const Phase = enum(u8) {
    /// No socket: connects again once the pool's retry time has come.
    closed,
    connecting,
    /// The startup message and SCRAM being exchanged.
    login,
    /// Logged in, no job on it, a receive waiting.
    ready,
    /// A job's messages being sent and its answers read.
    job,
    /// Closed in the pool; waits for its operations and cancel to come back, then releases.
    draining,
};

const Slot = struct {
    phase: Phase = .closed,
    peer: ?io.PeerId = null,
    /// The connect or send in flight.
    outbound: ?io.OperationId = null,
    /// The receive in flight.
    inbound: ?io.OperationId = null,
    cancel: ?io.OperationId = null,
    /// Bytes written to send, and how many have gone.
    send_len: u32 = 0,
    sent: u32 = 0,
    /// Bytes read and not yet taken as whole messages.
    received: u32 = 0,
    /// The login, while logging in.
    startup: startup_type.Startup = undefined,
    /// The job on it: its tag and exchange.
    tag: u64 = 0,
    exchange: ?Exchange = null,

    fn busy(slot: *const Slot) bool {
        assert(slot.inbound == null or slot.peer != null);
        assert(slot.cancel == null or slot.phase == .draining);
        return slot.outbound != null or slot.inbound != null;
    }
};

const Waiting = struct {
    tag: u64,
    exchange: Exchange,
    deadline: u64,
    /// How long it may run once on a connection.
    timeout_ns: u64,
};

pub const Counts = struct {
    connects: u64 = 0,
    connect_failures: u64 = 0,
    logins: u64 = 0,
    login_failures: u64 = 0,
    done: u64 = 0,
    unavailable: u64 = 0,
    timeouts: u64 = 0,
    lost: u64 = 0,
    failed: u64 = 0,
    /// Slots closed with an operation in flight, and cancels sent once drops ran out.
    drains: u64 = 0,
    cancels: u64 = 0,
    /// Submissions the I/O type refused; each closes its slot, which connects again later.
    submit_refused: u64 = 0,
};

pub fn Driver(comptime IO: type) type {
    return struct {
        const Self = @This();

        io: *IO,
        table: *connections.Table,
        settings: Settings,
        pool: pool_type.Pool,
        slots: [slots_max]Slot = @splat(.{}),
        send_buffers: []u8,
        receive_buffers: []u8,
        waiting: [jobs_max]Waiting = undefined,
        waiting_head: u32 = 0,
        waiting_count: u32 = 0,
        ready: [jobs_max]Done = undefined,
        ready_head: u32 = 0,
        ready_count: u32 = 0,
        /// Jobs submitted and not yet taken from `nextDone`.
        open: u32 = 0,
        serial: u64 = 0,
        /// `stop` ran: no slot connects again, and nothing new is submitted.
        stopping: bool = false,
        counts: Counts = .{},

        /// Takes each slot's send and receive buffers, during startup.
        pub fn init(startup: *StartupAllocator, io_type: *IO, table: *connections.Table, settings: Settings) error{OutOfMemory}!Self {
            assert(startup.allocationAllowed());
            assert(settings.user.len > 0 and settings.database.len > 0 and settings.password.len > 0);
            assert(settings.wait_ns > 0);
            // A connect can't outlive the login it starts.
            assert(settings.timeouts.login_ns <= constants.io_connect_timeout_max_ns);
            settings.address.assertValid();
            const gpa = startup.allocator();
            const send_buffers = try gpa.alloc(u8, @as(usize, settings.size) * send_size);
            errdefer gpa.free(send_buffers);
            const receive_buffers = try gpa.alloc(u8, @as(usize, settings.size) * receive_size);
            return .{
                .io = io_type,
                .table = table,
                .settings = settings,
                .pool = .init(settings.size, settings.timeouts),
                .send_buffers = send_buffers,
                .receive_buffers = receive_buffers,
            };
        }

        /// Frees the buffers, during shutdown, once every slot is closed.
        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            for (self.slots[0..self.settings.size]) |slot| assert(slot.phase == .closed);
            assert(self.open == 0);
            gpa.free(self.receive_buffers);
            gpa.free(self.send_buffers);
            self.* = undefined;
        }

        /// Whether `id` is one of the driver's operations, for the loop to hand it over.
        pub fn owns(id: io.OperationId) bool {
            const index: u32 = @intCast(id & index_mask);
            const result = index >= id_index_first and index < id_index_first + slots_max;
            // `nextId` starts its serial at 1 and never passes serial_max.
            assert(!result or (id >> 16) > 0);
            assert(!result or (id >> 16) <= serial_max);
            return result;
        }

        /// Queues a job to run on the next logged-in connection free, under the query
        /// timeout; it ends from `nextDone` under `tag`. The exchange's context must stay
        /// valid until then. Refused at once with `error.QueueFull` while `jobs_max` are
        /// open.
        pub fn submit(self: *Self, tag: u64, exchange: Exchange, now: u64) SubmitError!void {
            assert(self.settings.timeouts.query_ns > 0);
            return self.submitTimed(tag, exchange, now, self.settings.timeouts.query_ns);
        }

        /// As `submit`, with the job allowed `timeout_ns` on its connection, for a job of
        /// several statements, such as a migration.
        pub fn submitTimed(self: *Self, tag: u64, exchange: Exchange, now: u64, timeout_ns: u64) SubmitError!void {
            assert(timeout_ns > 0 and timeout_ns <= constants.postgres_migration_timeout_ns);
            assert(!self.stopping); // The caller stops submitting before it stops the driver.
            assert(now <= std.math.maxInt(u64) - self.settings.wait_ns);
            self.assertOpen();
            if (self.open == jobs_max) return error.QueueFull;
            const at = (self.waiting_head + self.waiting_count) % jobs_max;
            // `endWaits` stops at the first wait not yet over, so waits queue in deadline
            // order: the caller's clock never runs backwards.
            if (self.waiting_count > 0) {
                const last = (at + jobs_max - 1) % jobs_max;
                assert(self.waiting[last].deadline <= now + self.settings.wait_ns);
            }
            self.waiting[at] = .{ .tag = tag, .exchange = exchange, .deadline = now + self.settings.wait_ns, .timeout_ns = timeout_ns };
            self.waiting_count += 1;
            self.open += 1;
            self.assertOpen();
        }

        /// Takes the oldest job ended, or null when none is.
        pub fn nextDone(self: *Self) ?Done {
            self.assertOpen();
            if (self.ready_count == 0) return null;
            const done = self.ready[self.ready_head];
            self.ready_head = (self.ready_head + 1) % jobs_max;
            self.ready_count -= 1;
            self.open -= 1;
            self.assertOpen();
            return done;
        }

        /// One tick: close slots whose deadline passed, push drains on, hand waiting jobs
        /// to free connections, end those that waited too long, and connect closed slots
        /// whose retry time has come.
        pub fn tick(self: *Self, now: u64) void {
            self.assertOpen();
            assert(now <= std.math.maxInt(u64) - self.settings.timeouts.login_ns);
            // Drops again for slots already draining, before the expired ones get their
            // first drop, so no slot is dropped twice in one tick.
            var index: u32 = 0;
            while (index < self.settings.size) : (index += 1) {
                if (self.slots[index].phase == .draining) self.pushDrain(index);
            }
            var expired: [pool_type.slots_max]pool_type.Slot = undefined;
            const count = self.pool.expire(now, &expired);
            for (expired[0..count]) |each| self.onExpired(each);
            self.dispatch(now);
            self.endWaits(now);
            index = 0;
            while (index < self.settings.size) : (index += 1) {
                if (self.slots[index].phase == .closed and !self.stopping) self.connectSlot(index, now);
            }
            assert(self.ready_count <= self.open);
            self.assertOpen();
        }

        /// Takes back one of the driver's operations (`owns`) at `now`.
        pub fn onCompletion(self: *Self, completion: io.Completion, now: u64) void {
            assert(owns(completion.id));
            assert((completion.id >> 16) <= self.serial);
            const index: u32 = @as(u32, @intCast(completion.id & index_mask)) - id_index_first;
            assert(index < self.settings.size);
            const slot = &self.slots[index];
            if (slot.cancel == completion.id) {
                assert(completion.result == .cancel and slot.phase == .draining);
                slot.cancel = null;
                return self.finishDrain(index);
            }
            if (completion.result == .receive) {
                assert(slot.inbound == completion.id);
                slot.inbound = null;
                return self.onReceived(index, completion.result.receive, now);
            }
            assert(slot.outbound == completion.id);
            slot.outbound = null;
            switch (completion.result) {
                .connect => |result| self.onConnected(index, result, now),
                .send => |result| self.onSent(index, result, now),
                .receive, .cancel, .accept, .execute => unreachable, // Taken above, or never sent.
            }
        }

        /// Stops the driver (see the file comment). Jobs it ends are still taken from
        /// `nextDone`, and `tick` and completions still run until `finished`.
        pub fn stop(self: *Self, now: u64) void {
            assert(!self.stopping);
            self.assertOpen();
            self.stopping = true;
            var ended: u32 = 0;
            while (self.waiting_count > 0) : (ended += 1) {
                assert(ended < jobs_max);
                const waiting = self.waiting[self.waiting_head];
                self.waiting_head = (self.waiting_head + 1) % jobs_max;
                self.waiting_count -= 1;
                self.counts.unavailable += 1;
                self.finish(waiting.tag, error.ConnectionUnavailable);
            }
            var index: u32 = 0;
            while (index < self.settings.size) : (index += 1) {
                const slot_phase = self.slots[index].phase;
                if (slot_phase != .closed and slot_phase != .draining) self.closeSlot(index, now, error.ConnectionLost);
            }
            assert(self.waiting_count == 0);
            self.assertOpen();
        }

        /// Whether the driver has stopped and nothing of it is left: every slot closed with
        /// nothing in flight, and every job taken.
        pub fn finished(self: *const Self) bool {
            self.assertOpen();
            assert(self.settings.size <= slots_max);
            if (!self.stopping or self.open > 0) return false;
            for (self.slots[0..self.settings.size]) |slot| {
                if (slot.phase != .closed) return false;
            }
            assert(self.waiting_count == 0 and self.ready_count == 0);
            return true;
        }

        pub fn phase(self: *const Self, index: u32) Phase {
            assert(index < self.settings.size);
            assert(self.settings.size <= slots_max);
            return self.slots[index].phase;
        }

        /// Jobs waiting for a connection.
        pub fn waitingCount(self: *const Self) u32 {
            assert(self.waiting_count <= self.open);
            assert(self.open <= jobs_max);
            return self.waiting_count;
        }

        fn assertOpen(self: *const Self) void {
            assert(self.open <= jobs_max);
            var on_slots: u32 = 0;
            for (self.slots[0..self.settings.size]) |slot| on_slots += @intFromBool(slot.phase == .job);
            assert(self.open == self.waiting_count + on_slots + self.ready_count);
        }

        fn nextId(self: *Self, index: u32) io.OperationId {
            assert(index < self.settings.size);
            assert(self.serial < serial_max); // About 2^48 operations: centuries of traffic.
            self.serial += 1;
            const id: io.OperationId = (self.serial << 16) | (id_index_first + index);
            assert(owns(id));
            return id;
        }

        fn sendBuffer(self: *Self, index: u32) []u8 {
            assert(index < self.settings.size);
            assert(self.send_buffers.len == @as(usize, self.settings.size) * send_size);
            return self.send_buffers[index * send_size ..][0..send_size];
        }

        fn receiveBuffer(self: *Self, index: u32) []u8 {
            assert(index < self.settings.size);
            assert(self.receive_buffers.len == @as(usize, self.settings.size) * receive_size);
            return self.receive_buffers[index * receive_size ..][0..receive_size];
        }

        /// Submits `operation` on the slot: a connect or a send as its outbound operation,
        /// a receive as its inbound one.
        fn submitOperation(self: *Self, index: u32, operation: io.Operation) io.SubmitError!void {
            const slot = &self.slots[index];
            assert(slot.cancel == null);
            const inbound = operation == .receive;
            assert(if (inbound) slot.inbound == null else slot.outbound == null);
            const id = self.nextId(index);
            self.io.submit(.{ .id = id, .operation = operation }) catch |err| {
                self.counts.submit_refused += 1;
                return err;
            };
            if (inbound) slot.inbound = id else slot.outbound = id;
        }

        fn connectSlot(self: *Self, index: u32, now: u64) void {
            const slot = &self.slots[index];
            assert(slot.phase == .closed and slot.peer == null and !slot.busy());
            self.pool.connectSlot(index, now) catch return; // Not yet its retry time.
            const connect: io.Connect = .{
                .address = self.settings.address,
                .timeout_ns = self.settings.timeouts.login_ns,
            };
            self.submitOperation(index, .{ .connect = connect }) catch {
                // Tried again a retry wait from now, as after any failed login.
                self.pool.close(index, now);
                return;
            };
            slot.phase = .connecting;
            self.counts.connects += 1;
            assert(self.pool.states[index] == .connecting);
        }

        fn onConnected(self: *Self, index: u32, result: io.ConnectError!io.PeerId, now: u64) void {
            const slot = &self.slots[index];
            assert(slot.peer == null and !slot.busy());
            assert(slot.phase == .connecting or slot.phase == .draining);
            const peer = result catch {
                self.counts.connect_failures += 1;
                if (slot.phase == .draining) return self.finishDrain(index);
                return self.closeSlot(index, now, error.ConnectionLost);
            };
            slot.peer = peer;
            if (slot.phase == .draining) return self.finishDrain(index);
            slot.phase = .login;
            slot.send_len = 0;
            slot.sent = 0;
            self.beginLogin(index) catch {
                // No random bytes for the nonce, or options the startup refuses.
                self.counts.login_failures += 1;
                return self.closeSlot(index, now, error.ConnectionLost);
            };
            slot.received = 0;
            self.receiveRest(index, now);
            if (slot.phase == .login) self.flush(index, now);
        }

        /// Makes the SCRAM nonce from fresh random bytes and writes the startup message.
        fn beginLogin(self: *Self, index: u32) (io.RandomError || startup_type.Error)!void {
            const slot = &self.slots[index];
            assert(slot.phase == .login and slot.send_len == 0);
            var random: [scram.nonce_random_size]u8 = undefined;
            try self.io.randomBytes(&random);
            const nonce = scram.nonceFromRandom(&random);
            slot.startup = try .init(.{
                .user = self.settings.user,
                .database = self.settings.database,
                .password = self.settings.password,
            }, &nonce);
            var writer = self.writerFor(index);
            try slot.startup.begin(&writer);
            self.wrote(index, &writer);
            assert(slot.send_len > 0);
        }

        /// A writer after whatever the slot still has to send, which starts the buffer
        /// over when everything has gone.
        fn writerFor(self: *Self, index: u32) wire.Writer {
            const slot = &self.slots[index];
            assert(slot.sent <= slot.send_len);
            if (slot.outbound == null and slot.sent == slot.send_len) {
                slot.sent = 0;
                slot.send_len = 0;
            }
            return .init(self.sendBuffer(index)[slot.send_len..]);
        }

        /// Counts what `writer` wrote as the slot's to send.
        fn wrote(self: *Self, index: u32, writer: *const wire.Writer) void {
            const slot = &self.slots[index];
            assert(!writer.open);
            const length: u32 = @intCast(writer.written().len);
            assert(slot.send_len + length <= send_size);
            slot.send_len += length;
        }

        /// Starts sending what the slot has written, unless a send is already going: that
        /// one sends the rest when it completes.
        fn flush(self: *Self, index: u32, now: u64) void {
            const slot = &self.slots[index];
            assert(slot.phase == .login or slot.phase == .job or slot.phase == .ready);
            if (slot.outbound != null or slot.sent == slot.send_len) return;
            assert(slot.sent < slot.send_len);
            self.sendRest(index, now);
        }

        fn sendRest(self: *Self, index: u32, now: u64) void {
            const slot = &self.slots[index];
            assert(slot.sent < slot.send_len and slot.outbound == null);
            const bytes = self.sendBuffer(index)[slot.sent..slot.send_len];
            self.submitOperation(index, .{ .send = .{ .peer = slot.peer.?, .bytes = bytes } }) catch {
                return self.closeSlot(index, now, error.ConnectionLost);
            };
            assert(slot.outbound != null);
        }

        fn onSent(self: *Self, index: u32, result: io.SendError!u32, now: u64) void {
            const slot = &self.slots[index];
            assert(slot.peer != null and slot.outbound == null);
            if (slot.phase == .draining) return self.finishDrain(index);
            const sent = result catch return self.closeSlot(index, now, error.ConnectionLost);
            assert(sent > 0 and sent <= slot.send_len - slot.sent);
            slot.sent += sent;
            if (slot.sent == slot.send_len) return;
            // The answer ended before the whole of what asked for it went: nothing sent
            // asked for it.
            if (slot.phase != .login and slot.phase != .job) return self.closeSlot(index, now, error.ConnectionLost);
            self.sendRest(index, now);
        }

        fn receiveRest(self: *Self, index: u32, now: u64) void {
            const slot = &self.slots[index];
            assert(slot.received < receive_size and slot.inbound == null);
            const room = receive_size - slot.received;
            const buffer = self.receiveBuffer(index)[slot.received..][0..@min(room, receive_chunk_max)];
            self.submitOperation(index, .{ .receive = .{ .peer = slot.peer.?, .buffer = buffer } }) catch {
                return self.closeSlot(index, now, error.ConnectionLost);
            };
            assert(slot.inbound != null);
        }

        fn onReceived(self: *Self, index: u32, result: io.ReceiveError!u32, now: u64) void {
            const slot = &self.slots[index];
            assert(slot.peer != null and slot.inbound == null);
            if (slot.phase == .draining) return self.finishDrain(index);
            const read = result catch return self.closeSlot(index, now, error.ConnectionLost);
            // End of stream, or bytes while idle that nothing asked for: Postgres closed
            // the connection (a restart sends a FATAL first), or broke the protocol.
            if (read == 0 or slot.phase == .ready) return self.closeSlot(index, now, error.ConnectionLost);
            assert(slot.phase == .login or slot.phase == .job);
            assert(read <= receive_size - slot.received);
            slot.received += read;
            const taken = self.takeFrames(index, now) orelse return; // The slot closed.
            const buffer = self.receiveBuffer(index);
            @memmove(buffer[0 .. slot.received - taken], buffer[taken..slot.received]);
            slot.received -= taken;
            // A message longer than the buffer is refused by its length word first.
            assert(slot.received < receive_size);
            if (slot.phase == .ready and slot.received > 0) return self.closeSlot(index, now, error.ConnectionLost);
            self.receiveRest(index, now);
            if (slot.phase != .draining) self.flush(index, now);
        }

        /// Hands each whole message read to the login or the job, and returns how many bytes
        /// they took; null when one of them closed the slot.
        fn takeFrames(self: *Self, index: u32, now: u64) ?u32 {
            const slot = &self.slots[index];
            assert(slot.received > 0);
            var taken: u32 = 0;
            var frames: u32 = 0;
            while (frames < frames_per_receive_max and slot.phase != .ready) : (frames += 1) {
                const input = self.receiveBuffer(index)[taken..slot.received];
                const frame = wire.decodeFrame(input) catch |err| switch (err) {
                    error.Incomplete => break,
                    else => {
                        self.closeSlot(index, now, error.ConnectionLost);
                        return null;
                    },
                };
                taken += frame.consumed;
                if (!self.onFrame(index, frame, now)) return null;
            }
            assert(taken <= slot.received);
            return taken;
        }

        /// Takes one message; returns false when the slot closed.
        fn onFrame(self: *Self, index: u32, frame: wire.Frame, now: u64) bool {
            const slot = &self.slots[index];
            assert(slot.phase == .login or slot.phase == .job);
            var writer = self.writerFor(index);
            if (slot.phase == .login) {
                const step = slot.startup.receive(frame, &writer) catch {
                    self.counts.login_failures += 1;
                    self.closeSlot(index, now, error.ConnectionLost);
                    return false;
                };
                self.wrote(index, &writer);
                if (step == .pending) return true;
                self.pool.connected(index);
                slot.phase = .ready;
                self.counts.logins += 1;
                return true;
            }
            const exchange = slot.exchange.?;
            const step = exchange.receive(exchange.context, frame, &writer) catch {
                self.closeSlot(index, now, error.ExchangeFailed);
                return false;
            };
            self.wrote(index, &writer);
            switch (step) {
                .pending => return true,
                .done => |status| return self.endJob(index, status, now),
            }
        }

        /// The job's ReadyForQuery came: it is done, and the connection idles again unless
        /// the job left it inside a transaction.
        fn endJob(self: *Self, index: u32, status: query.TransactionStatus, now: u64) bool {
            const slot = &self.slots[index];
            assert(slot.phase == .job and self.pool.states[index] == .busy);
            const kept = self.pool.release(index, status);
            slot.phase = .ready;
            slot.exchange = null;
            self.counts.done += 1;
            self.finish(slot.tag, {});
            if (kept) return true;
            // Closed in the pool already: the slot drains, then connects again at once.
            self.closeSlot(index, now, error.ConnectionLost);
            return false;
        }

        /// Queues a job's end for `nextDone`.
        fn finish(self: *Self, tag: u64, result: JobError!void) void {
            assert(self.ready_count < self.open);
            assert(self.ready_count < jobs_max);
            const at = (self.ready_head + self.ready_count) % jobs_max;
            self.ready[at] = .{ .tag = tag, .result = result };
            self.ready_count += 1;
        }

        /// Ends the slot's connection after a failure: the job on it, if any, ends with
        /// `reason`, and the slot drains whatever is still in flight, then connects again
        /// once the pool's retry time has come.
        fn closeSlot(self: *Self, index: u32, now: u64, reason: JobError) void {
            const slot = &self.slots[index];
            assert(slot.cancel == null);
            assert(slot.phase != .closed and slot.phase != .draining);
            if (slot.phase == .job) self.endJobWith(index, reason);
            if (self.pool.states[index] != .closed) self.pool.close(index, now);
            slot.phase = .draining;
            if (slot.busy()) self.counts.drains += 1;
            self.pushDrain(index);
            self.finishDrain(index);
        }

        /// The pool closed the slot at its deadline: its job times out, and the operations
        /// in flight are ended through a drop.
        fn onExpired(self: *Self, index: u32) void {
            const slot = &self.slots[index];
            assert(self.pool.states[index] == .closed);
            assert(slot.phase == .connecting or slot.phase == .login or slot.phase == .job);
            // Every phase the pool times keeps an operation in flight between completions.
            assert(slot.busy());
            if (slot.phase == .job) self.endJobWith(index, error.TimedOut);
            slot.phase = .draining;
            self.counts.drains += 1;
            self.pushDrain(index);
        }

        fn endJobWith(self: *Self, index: u32, reason: JobError) void {
            const slot = &self.slots[index];
            assert(slot.phase == .job);
            switch (reason) {
                error.TimedOut => self.counts.timeouts += 1,
                error.ConnectionLost => self.counts.lost += 1,
                error.ExchangeFailed => self.counts.failed += 1,
                error.ConnectionUnavailable => unreachable, // Only a waiting job ends so.
            }
            slot.phase = .draining; // Off the job count before its end is queued.
            slot.exchange = null;
            self.finish(slot.tag, reason);
        }

        /// Drops the draining slot's connection so its operations come back, and cancels
        /// them once drops have run out. A connect in flight ends by its own deadline.
        fn pushDrain(self: *Self, index: u32) void {
            const slot = &self.slots[index];
            assert(slot.phase == .draining);
            if (!slot.busy() or slot.peer == null or slot.cancel != null) return;
            self.io.drop(slot.peer.?) catch |err| switch (err) {
                error.DropsExhausted => {
                    const id = self.nextId(index);
                    const cancel: io.Operation = .{ .cancel = .{ .peer = slot.peer.? } };
                    // Refused: the next tick tries again.
                    self.io.submit(.{ .id = id, .operation = cancel }) catch {
                        self.counts.submit_refused += 1;
                        return;
                    };
                    slot.cancel = id;
                    self.counts.cancels += 1;
                },
            };
            assert(slot.phase == .draining);
        }

        /// Once nothing is in flight on a draining slot, releases its entry: it is closed.
        fn finishDrain(self: *Self, index: u32) void {
            const slot = &self.slots[index];
            assert(slot.phase == .draining);
            assert(self.pool.states[index] == .closed);
            if (slot.busy() or slot.cancel != null) return;
            if (slot.peer) |peer| {
                // An entry the I/O type took for a connect starts idle and stays there.
                self.table.setState(peer, .closing);
                self.io.release(peer) catch |err| switch (err) {
                    // Every operation on it is back, and the table counts no other.
                    error.OperationsInFlight => unreachable,
                };
                assert(self.table.lookup(peer) == null); // Its id is stale now.
            }
            slot.* = .{};
            assert(slot.phase == .closed);
        }

        /// Hands waiting jobs, oldest first, to logged-in connections with nothing on them:
        /// a receive armed and no send still going.
        fn dispatch(self: *Self, now: u64) void {
            assert(self.waiting_count <= jobs_max);
            var index: u32 = 0;
            while (index < self.settings.size and self.waiting_count > 0) : (index += 1) {
                const slot = &self.slots[index];
                if (slot.phase != .ready or slot.inbound == null or slot.outbound != null) continue;
                const waiting = self.waiting[self.waiting_head];
                // Ready means idle, so the pool can't refuse the slot.
                assert(self.pool.states[index] == .idle);
                self.pool.acquireSlot(index, now, waiting.timeout_ns) catch unreachable;
                self.waiting_head = (self.waiting_head + 1) % jobs_max;
                self.waiting_count -= 1;
                slot.phase = .job;
                slot.tag = waiting.tag;
                slot.exchange = waiting.exchange;
                self.startJob(index, now);
            }
            assert(index <= self.settings.size);
        }

        fn startJob(self: *Self, index: u32, now: u64) void {
            const slot = &self.slots[index];
            assert(slot.phase == .job and slot.inbound != null);
            assert(self.pool.states[index] == .busy);
            var writer = self.writerFor(index);
            const exchange = slot.exchange.?;
            exchange.start(exchange.context, &writer) catch {
                // Nothing whole was counted as sent: the connection stays as it was, its
                // receive still armed.
                _ = self.pool.release(index, .idle);
                slot.phase = .ready;
                slot.exchange = null;
                self.counts.failed += 1;
                return self.finish(slot.tag, error.ExchangeFailed);
            };
            self.wrote(index, &writer);
            assert(slot.send_len > slot.sent);
            self.flush(index, now);
        }

        /// Ends every waiting job whose wait has run out, oldest first: they were queued
        /// in deadline order.
        fn endWaits(self: *Self, now: u64) void {
            assert(self.waiting_count <= jobs_max);
            var ended: u32 = 0;
            while (ended < jobs_max and self.waiting_count > 0) : (ended += 1) {
                const waiting = self.waiting[self.waiting_head];
                if (waiting.deadline > now) break;
                self.waiting_head = (self.waiting_head + 1) % jobs_max;
                self.waiting_count -= 1;
                self.counts.unavailable += 1;
                self.finish(waiting.tag, error.ConnectionUnavailable);
            }
            assert(ended <= jobs_max);
        }
    };
}

/// The migrator (migrate.zig) as a driver job: the schema's version once done, or why it
/// stopped. The driver reports only that the exchange failed; `failure` keeps the reason.
pub fn MigrationExchange(comptime Migrator: type) type {
    return struct {
        const Self = @This();

        migrator: Migrator = undefined,
        /// The schema's version once the migration is done.
        version: ?u32 = null,
        failure: ?migrate.Error = null,
        /// The SQLSTATE of the query Postgres refused, when that was the failure.
        sqlstate: ?[5]u8 = null,
        /// The applied version whose SQL changed, when that was the failure.
        changed: ?u32 = null,

        pub fn exchange(self: *Self) Exchange {
            assert(self.version == null);
            assert(self.failure == null);
            return .{ .context = self, .start = start, .receive = receive };
        }

        fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.version == null and self.failure == null);
            self.migrator = Migrator.start(writer) catch |err| {
                self.failure = err;
                return error.ExchangeFailed;
            };
            assert(writer.written().len > 0);
        }

        fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!Exchange.Step {
            const self: *Self = @ptrCast(@alignCast(context));
            assert(self.version == null and self.failure == null);
            const step = self.migrator.receive(frame, writer) catch |err| {
                self.failure = err;
                self.sqlstate = self.migrator.failed;
                self.changed = self.migrator.changed;
                return error.ExchangeFailed;
            };
            switch (step) {
                .pending => return .pending,
                .done => |version| {
                    assert(version == Migrator.version_latest);
                    self.version = version;
                    // The migrator refuses a step that leaves a transaction open.
                    return .{ .done = .idle };
                },
            }
        }
    };
}

test {
    _ = @import("driver_test.zig");
}
